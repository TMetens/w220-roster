-- =====================================================================
-- [W] W220 ROSTER — Supabase schema
-- Paste this whole file into Supabase > SQL Editor > New query > Run
-- =====================================================================

-- ---------- Tables ----------------------------------------------------

create table if not exists unit_types (
  id          serial primary key,
  name        text not null unique,
  sort_order  int  not null default 100
);

create table if not exists players (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  game_id      text,                         -- optional in-game ID
  total_power  bigint check (total_power is null or total_power >= 0),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create unique index if not exists players_name_unique on players (lower(name));

-- Secret edit links live in their own table, never readable by the public
create table if not exists player_secrets (
  player_id   uuid primary key references players(id) on delete cascade,
  edit_token  uuid not null unique default gen_random_uuid()
);

create table if not exists player_units (
  id            bigserial primary key,
  player_id     uuid not null references players(id) on delete cascade,
  unit_type_id  int  not null references unit_types(id) on delete restrict,
  power         bigint check (power is null or power >= 0),
  position      int  not null default 0
);
create index if not exists player_units_player on player_units(player_id);

-- ---------- Settings --------------------------------------------------

create table if not exists settings (
  key    text primary key,
  value  text not null
);
insert into settings(key, value) values ('max_players', '180')
  on conflict (key) do nothing;

-- ---------- Factions & unit types --------------------------------------
-- factions = camps allowed for this unit type (one camp = fixed automatically)

alter table unit_types   add column if not exists category text   not null default 'Land';
alter table unit_types   add column if not exists factions text[] not null default '{Liberty,Vanguard,Martyrs}';
alter table player_units add column if not exists faction  text;

-- renames / removals from the first version
update unit_types set name = 'Tank Hunter' where name = 'Tank Destroyer'
  and not exists (select 1 from unit_types where name = 'Tank Hunter');
update unit_types set name = 'Main Battle Tank (M/H)' where name = 'Main Battle Tank'
  and not exists (select 1 from unit_types where name = 'Main Battle Tank (M/H)');
update unit_types set name = 'Tank Hunter (Helicopter)' where name = 'Tank Hunter'
  and not exists (select 1 from unit_types where name = 'Tank Hunter (Helicopter)');
delete from unit_types u where u.name = 'Destroyer'
  and not exists (select 1 from player_units pu where pu.unit_type_id = u.id);

insert into unit_types (name, category, factions, sort_order) values
  ('Main Battle Tank (M/H)',   'Land',  '{Liberty,Vanguard,Martyrs}', 10),
  ('Light Tank',               'Land',  '{Liberty}',                  20),
  ('Tank Hunter (Helicopter)', 'Land',  '{Liberty,Vanguard,Martyrs}', 30),
  ('Super Heavy',              'Land',  '{Vanguard}',                 40),
  ('Howitzer',                 'Land',  '{Liberty,Martyrs}',          50),
  ('Rocket Launcher',          'Land',  '{Martyrs}',                  60),
  ('Anti-Tank Gun',            'Land',  '{Vanguard}',                 70),
  ('Infantry',                 'Land',  '{Liberty,Vanguard,Martyrs}', 80),
  ('Fighter',                  'Air',   '{Liberty,Vanguard,Martyrs}', 90),
  ('Bomber',                   'Air',   '{Liberty,Vanguard,Martyrs}', 100),
  ('Guided Missile Destroyer', 'Naval', '{Liberty}',                  110),
  ('Aircraft Carrier',         'Naval', '{Liberty}',                  120),
  ('Anti-Aircraft Destroyer',  'Naval', '{Vanguard}',                 130),
  ('Anti-Submarine Frigate',   'Naval', '{Vanguard}',                 140),
  ('Armored Destroyer',        'Naval', '{Martyrs}',                  150),
  ('Submarine',                'Naval', '{Martyrs}',                  160)
on conflict (name) do update
  set category = excluded.category, factions = excluded.factions, sort_order = excluded.sort_order;

-- ---------- Security: public can READ, never write directly -----------

alter table unit_types     enable row level security;
alter table players        enable row level security;
alter table player_units   enable row level security;
alter table player_secrets enable row level security;
alter table settings       enable row level security;

drop policy if exists "public read" on unit_types;
drop policy if exists "public read" on players;
drop policy if exists "public read" on player_units;
drop policy if exists "public read" on settings;
create policy "public read" on unit_types   for select using (true);
create policy "public read" on players      for select using (true);
create policy "public read" on player_units for select using (true);
create policy "public read" on settings     for select using (true);
-- player_secrets: no policy at all = nobody can read it from the website

-- ---------- Functions the website calls -------------------------------
-- p_units format: [{"unit_type_id": 1, "faction": "Liberty", "power": 123456}, ...]

create or replace function _save_units(p_player uuid, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare u jsonb; i int := 0; t unit_types%rowtype; f text;
begin
  if p_units is null or jsonb_typeof(p_units) <> 'array' or jsonb_array_length(p_units) = 0 then
    raise exception 'Add at least one unit';
  end if;
  if jsonb_array_length(p_units) > 30 then
    raise exception 'Too many units (max 30)';
  end if;
  delete from player_units where player_id = p_player;
  for u in select * from jsonb_array_elements(p_units) loop
    select * into t from unit_types where id = (u->>'unit_type_id')::int;
    if t.id is null then raise exception 'Unknown unit type'; end if;
    f := nullif(u->>'faction', '');
    if array_length(t.factions, 1) = 1 then
      f := t.factions[1];
    elsif f is null or not (f = any(t.factions)) then
      raise exception 'Choose a faction for %', t.name;
    end if;
    insert into player_units(player_id, unit_type_id, faction, power, position)
    values (p_player, t.id, f, nullif(u->>'power','')::bigint, i);
    i := i + 1;
  end loop;
end $$;

create or replace function create_player(p_name text, p_game_id text, p_total_power bigint, p_units jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_token uuid; v_max int; v_count int;
begin
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 30 then
    raise exception 'Name must be 2 to 30 characters';
  end if;
  select value::int into v_max from settings where key = 'max_players';
  select count(*) into v_count from players;
  if v_count >= coalesce(v_max, 180) then
    raise exception 'The roster is full';
  end if;
  if exists (select 1 from players where lower(name) = lower(p_name)) then
    raise exception 'This name is already taken';
  end if;
  insert into players(name, game_id, total_power)
  values (p_name, nullif(btrim(coalesce(p_game_id,'')),''), p_total_power)
  returning id into v_id;
  perform _save_units(v_id, p_units);
  insert into player_secrets(player_id) values (v_id) returning edit_token into v_token;
  return v_token;
end $$;

create or replace function get_my_profile(p_token uuid)
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object(
    'id', p.id, 'name', p.name, 'game_id', p.game_id, 'total_power', p.total_power,
    'units', coalesce((select jsonb_agg(jsonb_build_object('unit_type_id', pu.unit_type_id, 'faction', pu.faction, 'power', pu.power) order by pu.position)
                       from player_units pu where pu.player_id = p.id), '[]'::jsonb))
  from player_secrets s join players p on p.id = s.player_id
  where s.edit_token = p_token;
$$;

create or replace function update_player(p_token uuid, p_name text, p_game_id text, p_total_power bigint, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 30 then
    raise exception 'Name must be 2 to 30 characters';
  end if;
  if exists (select 1 from players where lower(name) = lower(p_name) and id <> v_id) then
    raise exception 'This name is already taken';
  end if;
  update players set name = p_name,
                     game_id = nullif(btrim(coalesce(p_game_id,'')),''),
                     total_power = p_total_power,
                     updated_at = now()
  where id = v_id;
  perform _save_units(v_id, p_units);
end $$;

create or replace function delete_my_profile(p_token uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  delete from players where id = v_id;
end $$;

-- Only the public functions are callable from the website
revoke all on function _save_units(uuid, jsonb) from public, anon, authenticated;
grant execute on function create_player(text, text, bigint, jsonb)          to anon, authenticated;
grant execute on function get_my_profile(uuid)                              to anon, authenticated;
grant execute on function update_player(uuid, text, text, bigint, jsonb)    to anon, authenticated;
grant execute on function delete_my_profile(uuid)                           to anon, authenticated;

-- Table access for the website: read-only, secrets hidden
grant usage on schema public to anon, authenticated;
grant select on unit_types, players, player_units, settings to anon, authenticated;
revoke insert, update, delete, truncate on unit_types, players, player_units, settings from anon, authenticated;
revoke all on player_secrets from anon, authenticated;

-- =====================================================================
-- ADMIN (no accounts: each admin has a secret admin link)
-- role 'super' = everything ; role 'admin' = manage players
-- =====================================================================
create table if not exists admins (
  id          serial primary key,
  token       uuid not null unique default gen_random_uuid(),
  role        text not null check (role in ('super','admin')),
  player_id   uuid unique references players(id) on delete cascade,
  label       text,
  created_at  timestamptz not null default now()
);
alter table admins enable row level security;
revoke all on admins from anon, authenticated;

create or replace function _admin_role(p_token uuid)
returns text language sql security definer set search_path = public as $$
  select role from admins where token = p_token;
$$;
revoke all on function _admin_role(uuid) from public, anon, authenticated;

create or replace function admin_whoami(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a admins%rowtype;
begin
  select * into a from admins where token = p_token;
  if a.id is null then return null; end if;
  return jsonb_build_object('role', a.role,
    'label', coalesce(a.label, (select name from players where id = a.player_id)));
end $$;

create or replace function admin_list(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token);
begin
  if r is null then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', p.id, 'name', p.name, 'total_power', p.total_power, 'updated_at', p.updated_at,
      'edit_token', s.edit_token,
      'admin_role', a.role,
      'admin_token', case when r = 'super' then a.token end)
    order by lower(p.name))
    from players p
    left join player_secrets s on s.player_id = p.id
    left join admins a on a.player_id = p.id), '[]'::jsonb);
end $$;

create or replace function admin_delete_player(p_token uuid, p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token);
begin
  if r is null then raise exception 'Not allowed'; end if;
  if r <> 'super' and exists (select 1 from admins where player_id = p_player) then
    raise exception 'Only the super admin can remove an admin';
  end if;
  if exists (select 1 from admins where player_id = p_player and token = p_token) then
    raise exception 'You cannot remove yourself';
  end if;
  delete from players where id = p_player;
end $$;

create or replace function admin_reset_link(p_token uuid, p_player uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token); v uuid;
begin
  if r is null then raise exception 'Not allowed'; end if;
  update player_secrets set edit_token = gen_random_uuid() where player_id = p_player returning edit_token into v;
  if v is null then raise exception 'Player not found'; end if;
  return v;
end $$;

create or replace function admin_set_admin(p_token uuid, p_player uuid, p_admin boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if _admin_role(p_token) is distinct from 'super' then raise exception 'Only the super admin can do this'; end if;
  if p_admin then
    insert into admins(role, player_id) values ('admin', p_player)
      on conflict (player_id) do nothing;
    select token into v from admins where player_id = p_player;
    return v;
  else
    delete from admins where player_id = p_player and role = 'admin';
    return null;
  end if;
end $$;

grant execute on function admin_whoami(uuid)                 to anon, authenticated;
grant execute on function admin_list(uuid)                   to anon, authenticated;
grant execute on function admin_delete_player(uuid, uuid)    to anon, authenticated;
grant execute on function admin_reset_link(uuid, uuid)       to anon, authenticated;
grant execute on function admin_set_admin(uuid, uuid, boolean) to anon, authenticated;
-- =====================================================================
-- BLACKLIST (admins only, never public)
-- =====================================================================
create table if not exists blacklist (
  id          serial primary key,
  name        text not null,
  game_id     text,
  reason      text,
  added_by    int references admins(id) on delete set null,
  created_at  timestamptz not null default now()
);
alter table blacklist enable row level security;
revoke all on blacklist from anon, authenticated;

create or replace function _admin_id(p_token uuid)
returns int language sql security definer set search_path = public as $$
  select id from admins where token = p_token;
$$;
revoke all on function _admin_id(uuid) from public, anon, authenticated;

create or replace function admin_blacklist_list(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', b.id, 'name', b.name, 'game_id', b.game_id, 'reason', b.reason, 'created_at', b.created_at,
      'added_by', coalesce(a.label, (select name from players where id = a.player_id)),
      'mine', b.added_by = _admin_id(p_token))
    order by b.created_at desc)
    from blacklist b left join admins a on a.id = b.added_by), '[]'::jsonb);
end $$;

create or replace function admin_blacklist_add(p_token uuid, p_name text, p_game_id text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 1 or length(p_name) > 40 then raise exception 'Name must be 1 to 40 characters'; end if;
  insert into blacklist(name, game_id, reason, added_by)
  values (p_name, nullif(btrim(coalesce(p_game_id,'')),''), nullif(left(btrim(coalesce(p_reason,'')), 500),''), _admin_id(p_token));
end $$;

create or replace function admin_blacklist_remove(p_token uuid, p_id int)
returns void language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token);
begin
  if r is null then raise exception 'Not allowed'; end if;
  if r <> 'super' and not exists (select 1 from blacklist where id = p_id and added_by = _admin_id(p_token)) then
    raise exception 'Only the super admin can remove an entry added by someone else';
  end if;
  delete from blacklist where id = p_id;
end $$;

-- admin_list now flags players who match the blacklist (same name or same in-game ID)
create or replace function admin_list(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token);
begin
  if r is null then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', p.id, 'name', p.name, 'total_power', p.total_power, 'updated_at', p.updated_at,
      'edit_token', s.edit_token,
      'admin_role', a.role,
      'admin_token', case when r = 'super' then a.token end,
      'blacklisted', exists (select 1 from blacklist b where lower(b.name) = lower(p.name)
                              or (b.game_id is not null and b.game_id = p.game_id)))
    order by lower(p.name))
    from players p
    left join player_secrets s on s.player_id = p.id
    left join admins a on a.player_id = p.id), '[]'::jsonb);
end $$;

grant execute on function admin_blacklist_list(uuid)                   to anon, authenticated;
grant execute on function admin_blacklist_add(uuid, text, text, text)  to anon, authenticated;
grant execute on function admin_blacklist_remove(uuid, int)            to anon, authenticated;
-- One in-game ID = one player
create unique index if not exists players_game_id_unique on players (game_id) where game_id is not null;

create or replace function create_player(p_name text, p_game_id text, p_total_power bigint, p_units jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_token uuid; v_max int; v_count int; v_gid text;
begin
  p_name := btrim(coalesce(p_name, ''));
  v_gid := nullif(btrim(coalesce(p_game_id,'')),'');
  if length(p_name) < 2 or length(p_name) > 30 then
    raise exception 'Name must be 2 to 30 characters';
  end if;
  select value::int into v_max from settings where key = 'max_players';
  select count(*) into v_count from players;
  if v_count >= coalesce(v_max, 180) then
    raise exception 'The roster is full';
  end if;
  if exists (select 1 from players where lower(name) = lower(p_name)) then
    raise exception 'This name is already taken';
  end if;
  if v_gid is not null and exists (select 1 from players where game_id = v_gid) then
    raise exception 'This in-game ID is already registered';
  end if;
  insert into players(name, game_id, total_power) values (p_name, v_gid, p_total_power)
  returning id into v_id;
  perform _save_units(v_id, p_units);
  insert into player_secrets(player_id) values (v_id) returning edit_token into v_token;
  return v_token;
end $$;

create or replace function update_player(p_token uuid, p_name text, p_game_id text, p_total_power bigint, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_gid text;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  p_name := btrim(coalesce(p_name, ''));
  v_gid := nullif(btrim(coalesce(p_game_id,'')),'');
  if length(p_name) < 2 or length(p_name) > 30 then
    raise exception 'Name must be 2 to 30 characters';
  end if;
  if exists (select 1 from players where lower(name) = lower(p_name) and id <> v_id) then
    raise exception 'This name is already taken';
  end if;
  if v_gid is not null and exists (select 1 from players where game_id = v_gid and id <> v_id) then
    raise exception 'This in-game ID is already registered';
  end if;
  update players set name = p_name, game_id = v_gid, total_power = p_total_power, updated_at = now()
  where id = v_id;
  perform _save_units(v_id, p_units);
end $$;
-- =====================================================================
-- GAME STATS (daily snapshots imported from afuns.cc by an admin)
-- =====================================================================
create table if not exists game_stats (
  game_id   text   not null,
  day       date   not null,
  nick      text,
  alliance  text,
  power     bigint,
  kills     bigint,
  deaths    bigint,
  score     bigint,
  primary key (game_id, day)
);
alter table game_stats enable row level security;
drop policy if exists "public read" on game_stats;
create policy "public read" on game_stats for select using (true);
grant select on game_stats to anon, authenticated;
revoke insert, update, delete, truncate on game_stats from anon, authenticated;

drop view if exists latest_stats;
create or replace view latest_stats with (security_invoker = true) as
  select distinct on (game_id) game_id, day, nick, alliance, power, kills, deaths, score
  from game_stats order by game_id, day desc;
grant select on latest_stats to anon, authenticated;

-- kills made between two dates (latest snapshot on or before each date)
drop function if exists kills_between(date, date);
create or replace function kills_between(p_from date, p_to date)
returns table(game_id text, kills_from bigint, day_from date, kills_to bigint, day_to date, delta bigint)
language sql stable security invoker set search_path = public as $$
  with a as (select distinct on (game_id) game_id, kills, day from game_stats where day <= p_from order by game_id, day desc),
       b as (select distinct on (game_id) game_id, kills, day from game_stats where day <= p_to   order by game_id, day desc)
  select b.game_id, a.kills, a.day, b.kills, b.day, b.kills - a.kills
  from b join a using (game_id)
  where b.day > a.day;
$$;
grant execute on function kills_between(date, date) to anon, authenticated;

-- rows: [{"game_id":"53361668","day":"2026-12-08","nick":"..","alliance":"..","power":1,"kills":1,"deaths":1,"score":1}, ...]
create or replace function admin_store_stats(p_token uuid, p_rows jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  insert into game_stats(game_id, day, nick, alliance, power, kills, deaths, score)
  select r->>'game_id', (r->>'day')::date, left(r->>'nick', 60), left(r->>'alliance', 20),
         (r->>'power')::bigint, (r->>'kills')::bigint, (r->>'deaths')::bigint, (r->>'score')::bigint
  from jsonb_array_elements(p_rows) r
  where exists (select 1 from players p where p.game_id = r->>'game_id')
  on conflict (game_id, day) do update set nick = excluded.nick, alliance = excluded.alliance,
    power = excluded.power, kills = excluded.kills, deaths = excluded.deaths, score = excluded.score;
  get diagnostics n = row_count;
  insert into settings(key, value) values ('stats_synced_at', now()::text)
    on conflict (key) do update set value = excluded.value;
  return n;
end $$;
grant execute on function admin_store_stats(uuid, jsonb) to anon, authenticated;
-- In-game ID becomes mandatory (digits only) for new sign-ups and profile saves
create or replace function _check_gid(p_gid text)
returns text language plpgsql immutable as $$
declare g text := btrim(coalesce(p_gid, ''));
begin
  if g !~ '^\d{5,12}$' then raise exception 'In-game ID is required (digits only)'; end if;
  return g;
end $$;

create or replace function create_player(p_name text, p_game_id text, p_total_power bigint, p_units jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_token uuid; v_max int; v_count int; v_gid text;
begin
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 30 then raise exception 'Name must be 2 to 30 characters'; end if;
  v_gid := _check_gid(p_game_id);
  select value::int into v_max from settings where key = 'max_players';
  select count(*) into v_count from players;
  if v_count >= coalesce(v_max, 180) then raise exception 'The roster is full'; end if;
  if exists (select 1 from players where lower(name) = lower(p_name)) then raise exception 'This name is already taken'; end if;
  if exists (select 1 from players where game_id = v_gid) then raise exception 'This in-game ID is already registered'; end if;
  insert into players(name, game_id, total_power) values (p_name, v_gid, p_total_power) returning id into v_id;
  perform _save_units(v_id, p_units);
  insert into player_secrets(player_id) values (v_id) returning edit_token into v_token;
  return v_token;
end $$;

create or replace function update_player(p_token uuid, p_name text, p_game_id text, p_total_power bigint, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_gid text;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 30 then raise exception 'Name must be 2 to 30 characters'; end if;
  v_gid := _check_gid(p_game_id);
  if exists (select 1 from players where lower(name) = lower(p_name) and id <> v_id) then raise exception 'This name is already taken'; end if;
  if exists (select 1 from players where game_id = v_gid and id <> v_id) then raise exception 'This in-game ID is already registered'; end if;
  update players set name = p_name, game_id = v_gid, total_power = p_total_power, updated_at = now() where id = v_id;
  perform _save_units(v_id, p_units);
end $$;

-- dedicated admin entry used only by the server for automatic syncs
insert into admins(role, label) select 'admin', 'Auto-sync'
  where not exists (select 1 from admins where label = 'Auto-sync' and player_id is null);
-- =====================================================================
-- SELF-REPORTED STATS (players enter their current kills; one entry per day)
-- =====================================================================
create table if not exists player_reports (
  player_id  uuid not null references players(id) on delete cascade,
  day        date not null default current_date,
  kills      bigint not null check (kills >= 0),
  power      bigint,
  created_at timestamptz not null default now(),
  primary key (player_id, day)
);
alter table player_reports enable row level security;
drop policy if exists "public read" on player_reports;
create policy "public read" on player_reports for select using (true);
grant select on player_reports to anon, authenticated;
revoke insert, update, delete, truncate on player_reports from anon, authenticated;

create or replace function report_stats(p_token uuid, p_kills bigint)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_gid text; v_pow bigint; v_last bigint;
begin
  select s.player_id, p.game_id, p.total_power into v_id, v_gid, v_pow
    from player_secrets s join players p on p.id = s.player_id where s.edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  if p_kills is null or p_kills < 0 then raise exception 'Invalid kills'; end if;
  select max(k) into v_last from (
    select kills k from game_stats where game_id = v_gid and day < current_date
    union all select kills from player_reports where player_id = v_id and day < current_date) x;
  if v_last is not null and p_kills < v_last then raise exception 'Kills lower than last recorded total'; end if;
  insert into player_reports(player_id, day, kills, power) values (v_id, current_date, p_kills, v_pow)
    on conflict (player_id, day) do update set kills = excluded.kills, power = excluded.power, created_at = now();
end $$;
grant execute on function report_stats(uuid, bigint) to anon, authenticated;

-- both sources together (src = 'self' or 'afuns')
create or replace view combined_stats with (security_invoker = true) as
  select game_id, day, kills, power, 'afuns'::text as src from game_stats
  union all
  select p.game_id, r.day, r.kills, r.power, 'self' from player_reports r join players p on p.id = r.player_id
  where p.game_id is not null;
grant select on combined_stats to anon, authenticated;

create or replace view latest_combined with (security_invoker = true) as
  select distinct on (game_id) game_id, day, kills, power, src from combined_stats
  order by game_id, day desc, (src = 'self') desc;
grant select on latest_combined to anon, authenticated;

drop function if exists kills_between(date, date);
create or replace function kills_between(p_from date, p_to date)
returns table(game_id text, kills_from bigint, day_from date, src_from text, kills_to bigint, day_to date, src_to text, delta bigint)
language sql stable security invoker set search_path = public as $$
  with a as (select distinct on (game_id) game_id, kills, day, src from combined_stats where day <= p_from order by game_id, day desc, (src = 'self') desc),
       b as (select distinct on (game_id) game_id, kills, day, src from combined_stats where day <= p_to   order by game_id, day desc, (src = 'self') desc)
  select b.game_id, a.kills, a.day, a.src, b.kills, b.day, b.src, b.kills - a.kills
  from b join a using (game_id)
  where b.day > a.day;
$$;
grant execute on function kills_between(date, date) to anon, authenticated;
-- historical (max) power from the game
alter table game_stats add column if not exists max_power bigint;

create or replace view latest_stats with (security_invoker = true) as
  select distinct on (game_id) game_id, day, nick, alliance, power, kills, deaths, score, max_power
  from game_stats order by game_id, day desc;
grant select on latest_stats to anon, authenticated;

create or replace function admin_store_stats(p_token uuid, p_rows jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  insert into game_stats(game_id, day, nick, alliance, power, kills, deaths, score, max_power)
  select r->>'game_id', (r->>'day')::date, left(r->>'nick', 60), left(r->>'alliance', 20),
         (r->>'power')::bigint, (r->>'kills')::bigint, (r->>'deaths')::bigint, (r->>'score')::bigint, (r->>'max_power')::bigint
  from jsonb_array_elements(p_rows) r
  where exists (select 1 from players p where p.game_id = r->>'game_id')
  on conflict (game_id, day) do update set nick = excluded.nick, alliance = excluded.alliance, power = excluded.power,
    kills = excluded.kills, deaths = excluded.deaths, score = excluded.score, max_power = coalesce(excluded.max_power, game_stats.max_power);
  get diagnostics n = row_count;
  insert into settings(key, value) values ('stats_synced_at', now()::text)
    on conflict (key) do update set value = excluded.value;
  return n;
end $$;
-- who made the last manual update (the player, or an admin using the player's edit link)
alter table players add column if not exists updated_by text;

drop function if exists update_player(uuid, text, text, bigint, jsonb);
create or replace function update_player(p_token uuid, p_name text, p_game_id text, p_total_power bigint, p_units jsonb, p_admin uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_gid text; v_by text;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 30 then raise exception 'Name must be 2 to 30 characters'; end if;
  v_gid := _check_gid(p_game_id);
  if exists (select 1 from players where lower(name) = lower(p_name) and id <> v_id) then raise exception 'This name is already taken'; end if;
  if exists (select 1 from players where game_id = v_gid and id <> v_id) then raise exception 'This in-game ID is already registered'; end if;
  if p_admin is not null then
    select coalesce(a.label, p.name) into v_by from admins a left join players p on p.id = a.player_id
      where a.token = p_admin and (a.player_id is distinct from v_id);
  end if;
  update players set name = p_name, game_id = v_gid, total_power = p_total_power, updated_at = now(),
                     updated_by = coalesce(v_by, p_name)
  where id = v_id;
  perform _save_units(v_id, p_units);
end $$;
grant execute on function update_player(uuid, text, text, bigint, jsonb, uuid) to anon, authenticated;

update players set updated_by = name where updated_by is null;
-- =====================================================================
-- V3: admin log, groups, ToC
-- =====================================================================

-- ---------- Admin action log ----------
create table if not exists admin_log (
  id         bigserial primary key,
  admin_id   int references admins(id) on delete set null,
  action     text not null,
  target     text,
  detail     text,
  created_at timestamptz not null default now()
);
alter table admin_log enable row level security;
revoke all on admin_log from anon, authenticated;

create or replace function _log(p_token uuid, p_action text, p_target text, p_detail text default null)
returns void language sql security definer set search_path = public as $$
  insert into admin_log(admin_id, action, target, detail) select id, p_action, p_target, p_detail from admins where token = p_token;
$$;
revoke all on function _log(uuid, text, text, text) from public, anon, authenticated;

create or replace function admin_log_list(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(x order by x.created_at desc) from (
    select l.action, l.target, l.detail, l.created_at, coalesce(a.label, p.name, '?') as by
    from admin_log l left join admins a on a.id = l.admin_id left join players p on p.id = a.player_id
    order by l.created_at desc limit 300) x), '[]'::jsonb);
end $$;
grant execute on function admin_log_list(uuid) to anon, authenticated;

-- logged versions of admin actions
create or replace function admin_delete_player(p_token uuid, p_player uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token); n text;
begin
  if r is null then raise exception 'Not allowed'; end if;
  if r <> 'super' and exists (select 1 from admins where player_id = p_player) then raise exception 'Only the super admin can remove an admin'; end if;
  if exists (select 1 from admins where player_id = p_player and token = p_token) then raise exception 'You cannot remove yourself'; end if;
  select name into n from players where id = p_player;
  delete from players where id = p_player;
  perform _log(p_token, 'remove_player', n);
end $$;

create or replace function admin_reset_link(p_token uuid, p_player uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  update player_secrets set edit_token = gen_random_uuid() where player_id = p_player returning edit_token into v;
  if v is null then raise exception 'Player not found'; end if;
  perform _log(p_token, 'new_link', (select name from players where id = p_player));
  return v;
end $$;

create or replace function admin_set_admin(p_token uuid, p_player uuid, p_admin boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if _admin_role(p_token) is distinct from 'super' then raise exception 'Only the super admin can do this'; end if;
  if p_admin then
    insert into admins(role, player_id) values ('admin', p_player) on conflict (player_id) do nothing;
    select token into v from admins where player_id = p_player;
    perform _log(p_token, 'make_admin', (select name from players where id = p_player));
    return v;
  else
    delete from admins where player_id = p_player and role = 'admin';
    perform _log(p_token, 'remove_admin', (select name from players where id = p_player));
    return null;
  end if;
end $$;

create or replace function admin_blacklist_add(p_token uuid, p_name text, p_game_id text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 1 or length(p_name) > 40 then raise exception 'Name must be 1 to 40 characters'; end if;
  insert into blacklist(name, game_id, reason, added_by)
  values (p_name, nullif(btrim(coalesce(p_game_id,'')),''), nullif(left(btrim(coalesce(p_reason,'')), 500),''), _admin_id(p_token));
  perform _log(p_token, 'blacklist_add', p_name, nullif(left(btrim(coalesce(p_reason,'')), 200),''));
end $$;

create or replace function admin_blacklist_remove(p_token uuid, p_id int)
returns void language plpgsql security definer set search_path = public as $$
declare r text := _admin_role(p_token); n text;
begin
  if r is null then raise exception 'Not allowed'; end if;
  if r <> 'super' and not exists (select 1 from blacklist where id = p_id and added_by = _admin_id(p_token)) then
    raise exception 'Only the super admin can remove an entry added by someone else';
  end if;
  select name into n from blacklist where id = p_id;
  delete from blacklist where id = p_id;
  perform _log(p_token, 'blacklist_remove', n);
end $$;

create or replace function update_player(p_token uuid, p_name text, p_game_id text, p_total_power bigint, p_units jsonb, p_admin uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_gid text; v_by text;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 2 or length(p_name) > 30 then raise exception 'Name must be 2 to 30 characters'; end if;
  v_gid := _check_gid(p_game_id);
  if exists (select 1 from players where lower(name) = lower(p_name) and id <> v_id) then raise exception 'This name is already taken'; end if;
  if exists (select 1 from players where game_id = v_gid and id <> v_id) then raise exception 'This in-game ID is already registered'; end if;
  if p_admin is not null then
    select coalesce(a.label, p.name) into v_by from admins a left join players p on p.id = a.player_id
      where a.token = p_admin and (a.player_id is distinct from v_id);
  end if;
  update players set name = p_name, game_id = v_gid, total_power = p_total_power, updated_at = now(),
                     updated_by = coalesce(v_by, p_name)
  where id = v_id;
  perform _save_units(v_id, p_units);
  if v_by is not null then perform _log(p_admin, 'edit_profile', p_name); end if;
end $$;

-- ---------- Groups (built by hand by admins, visible to everyone) ----------
create table if not exists groups (
  id         serial primary key,
  name       text not null,
  focus_unit int references unit_types(id) on delete set null,
  note       text,
  position   int not null default 0,
  created_at timestamptz not null default now()
);
create table if not exists group_members (
  group_id  int  not null references groups(id) on delete cascade,
  player_id uuid not null references players(id) on delete cascade,
  added_at  timestamptz not null default now(),
  primary key (group_id, player_id)
);
alter table groups enable row level security;
alter table group_members enable row level security;
drop policy if exists "public read" on groups;
drop policy if exists "public read" on group_members;
create policy "public read" on groups for select using (true);
create policy "public read" on group_members for select using (true);
grant select on groups, group_members to anon, authenticated;
revoke insert, update, delete, truncate on groups, group_members from anon, authenticated;

create or replace function admin_group_save(p_token uuid, p_id int, p_name text, p_focus int, p_note text)
returns int language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 1 or length(p_name) > 40 then raise exception 'Name must be 1 to 40 characters'; end if;
  if p_id is null then
    insert into groups(name, focus_unit, note, position) values (p_name, p_focus, nullif(btrim(coalesce(p_note,'')),''), coalesce((select max(position)+1 from groups),0)) returning id into v;
    perform _log(p_token, 'group_create', p_name);
  else
    update groups set name = p_name, focus_unit = p_focus, note = nullif(btrim(coalesce(p_note,'')),'') where id = p_id returning id into v;
    perform _log(p_token, 'group_edit', p_name);
  end if;
  return v;
end $$;

create or replace function admin_group_delete(p_token uuid, p_id int)
returns void language plpgsql security definer set search_path = public as $$
declare n text;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  select name into n from groups where id = p_id;
  delete from groups where id = p_id;
  perform _log(p_token, 'group_delete', n);
end $$;

create or replace function admin_group_member(p_token uuid, p_group int, p_player uuid, p_add boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  if p_add then insert into group_members(group_id, player_id) values (p_group, p_player) on conflict do nothing;
  else delete from group_members where group_id = p_group and player_id = p_player; end if;
  perform _log(p_token, case when p_add then 'group_add' else 'group_remove' end,
               (select name from players where id = p_player), (select name from groups where id = p_group));
end $$;

grant execute on function admin_group_save(uuid, int, text, int, text) to anon, authenticated;
grant execute on function admin_group_delete(uuid, int) to anon, authenticated;
grant execute on function admin_group_member(uuid, int, uuid, boolean) to anon, authenticated;

-- ---------- ToC (Theatre of Conquest) ----------
create table if not exists tocs (
  id             serial primary key,
  title          text not null,
  start_date     date not null,
  end_date       date not null,
  min_power      bigint,
  min_kills      bigint,
  unit_type_id   int references unit_types(id) on delete set null,
  min_unit_power bigint,
  note           text,
  opponent       text,
  result         text,
  created_at     timestamptz not null default now()
);
create table if not exists toc_entries (
  toc_id    int  not null references tocs(id) on delete cascade,
  player_id uuid not null references players(id) on delete cascade,
  signed    boolean not null default false,
  selected  boolean not null default false,
  signed_at timestamptz not null default now(),
  primary key (toc_id, player_id)
);
alter table tocs enable row level security;
alter table toc_entries enable row level security;
drop policy if exists "public read" on tocs;
drop policy if exists "public read" on toc_entries;
create policy "public read" on tocs for select using (true);
create policy "public read" on toc_entries for select using (true);
grant select on tocs, toc_entries to anon, authenticated;
revoke insert, update, delete, truncate on tocs, toc_entries from anon, authenticated;

-- a player signs up / withdraws with his personal edit link
create or replace function toc_signup(p_token uuid, p_toc int, p_join boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_end date;
begin
  select player_id into v_id from player_secrets where edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  select end_date into v_end from tocs where id = p_toc;
  if v_end is null then raise exception 'ToC not found'; end if;
  if v_end < current_date then raise exception 'This ToC is over'; end if;
  if p_join then
    insert into toc_entries(toc_id, player_id, signed) values (p_toc, v_id, true)
      on conflict (toc_id, player_id) do update set signed = true, signed_at = now();
  else
    update toc_entries set signed = false where toc_id = p_toc and player_id = v_id;
    delete from toc_entries where toc_id = p_toc and player_id = v_id and not selected;
  end if;
end $$;
grant execute on function toc_signup(uuid, int, boolean) to anon, authenticated;

create or replace function admin_toc_save(p_token uuid, p_id int, p_title text, p_start date, p_end date,
  p_min_power bigint, p_min_kills bigint, p_unit int, p_min_unit_power bigint, p_note text, p_opponent text, p_result text)
returns int language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  p_title := btrim(coalesce(p_title, ''));
  if length(p_title) < 1 or length(p_title) > 60 then raise exception 'Title must be 1 to 60 characters'; end if;
  if p_start is null or p_end is null or p_end < p_start then raise exception 'Invalid dates'; end if;
  if p_id is null then
    insert into tocs(title, start_date, end_date, min_power, min_kills, unit_type_id, min_unit_power, note, opponent, result)
    values (p_title, p_start, p_end, p_min_power, p_min_kills, p_unit, p_min_unit_power,
            nullif(btrim(coalesce(p_note,'')),''), nullif(btrim(coalesce(p_opponent,'')),''), nullif(btrim(coalesce(p_result,'')),''))
    returning id into v;
    perform _log(p_token, 'toc_create', p_title);
  else
    update tocs set title = p_title, start_date = p_start, end_date = p_end, min_power = p_min_power, min_kills = p_min_kills,
      unit_type_id = p_unit, min_unit_power = p_min_unit_power, note = nullif(btrim(coalesce(p_note,'')),''),
      opponent = nullif(btrim(coalesce(p_opponent,'')),''), result = nullif(btrim(coalesce(p_result,'')),'')
    where id = p_id returning id into v;
    perform _log(p_token, 'toc_edit', p_title);
  end if;
  return v;
end $$;

create or replace function admin_toc_delete(p_token uuid, p_id int)
returns void language plpgsql security definer set search_path = public as $$
declare n text;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  select title into n from tocs where id = p_id;
  delete from tocs where id = p_id;
  perform _log(p_token, 'toc_delete', n);
end $$;

-- admins pick the line-up (can also add someone who did not sign up)
create or replace function admin_toc_select(p_token uuid, p_toc int, p_player uuid, p_selected boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  if p_selected then
    insert into toc_entries(toc_id, player_id, selected) values (p_toc, p_player, true)
      on conflict (toc_id, player_id) do update set selected = true;
  else
    update toc_entries set selected = false where toc_id = p_toc and player_id = p_player;
    delete from toc_entries where toc_id = p_toc and player_id = p_player and not signed;
  end if;
  perform _log(p_token, case when p_selected then 'toc_select' else 'toc_unselect' end,
               (select name from players where id = p_player), (select title from tocs where id = p_toc));
end $$;

grant execute on function admin_toc_save(uuid, int, text, date, date, bigint, bigint, int, bigint, text, text, text) to anon, authenticated;
grant execute on function admin_toc_delete(uuid, int) to anon, authenticated;
grant execute on function admin_toc_select(uuid, int, uuid, boolean) to anon, authenticated;
-- ToC: city field (unit criterion no longer used in the form)
alter table tocs add column if not exists city text;

drop function if exists admin_toc_save(uuid, int, text, date, date, bigint, bigint, int, bigint, text, text, text);
create or replace function admin_toc_save(p_token uuid, p_id int, p_title text, p_start date, p_end date,
  p_min_power bigint, p_min_kills bigint, p_unit int, p_min_unit_power bigint, p_note text, p_opponent text, p_result text, p_city text default null)
returns int language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  p_title := btrim(coalesce(p_title, ''));
  if length(p_title) < 1 or length(p_title) > 60 then raise exception 'Title must be 1 to 60 characters'; end if;
  if p_start is null or p_end is null or p_end < p_start then raise exception 'Invalid dates'; end if;
  if p_id is null then
    insert into tocs(title, start_date, end_date, min_power, min_kills, unit_type_id, min_unit_power, note, opponent, result, city)
    values (p_title, p_start, p_end, p_min_power, p_min_kills, p_unit, p_min_unit_power,
            nullif(btrim(coalesce(p_note,'')),''), nullif(btrim(coalesce(p_opponent,'')),''), nullif(btrim(coalesce(p_result,'')),''), nullif(btrim(coalesce(p_city,'')),''))
    returning id into v;
    perform _log(p_token, 'toc_create', p_title);
  else
    update tocs set title = p_title, start_date = p_start, end_date = p_end, min_power = p_min_power, min_kills = p_min_kills,
      unit_type_id = p_unit, min_unit_power = p_min_unit_power, note = nullif(btrim(coalesce(p_note,'')),''),
      opponent = nullif(btrim(coalesce(p_opponent,'')),''), result = nullif(btrim(coalesce(p_result,'')),''), city = nullif(btrim(coalesce(p_city,'')),'')
    where id = p_id returning id into v;
    perform _log(p_token, 'toc_edit', p_title);
  end if;
  return v;
end $$;
grant execute on function admin_toc_save(uuid, int, text, date, date, bigint, bigint, int, bigint, text, text, text, text) to anon, authenticated;
-- Groups: several units per group (instead of one optional focus unit)
alter table groups add column if not exists units int[] not null default '{}';
update groups set units = array[focus_unit] where focus_unit is not null and units = '{}';

drop function if exists admin_group_save(uuid, int, text, int, text);
create or replace function admin_group_save(p_token uuid, p_id int, p_name text, p_units int[], p_note text)
returns int language plpgsql security definer set search_path = public as $$
declare v int; u int[];
begin
  if _admin_role(p_token) is null then raise exception 'Not allowed'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if length(p_name) < 1 or length(p_name) > 40 then raise exception 'Name must be 1 to 40 characters'; end if;
  select coalesce(array_agg(distinct x), '{}') into u from unnest(coalesce(p_units, '{}')) x where x in (select id from unit_types);
  if p_id is null then
    insert into groups(name, units, focus_unit, note, position)
    values (p_name, u, u[1], nullif(btrim(coalesce(p_note,'')),''), coalesce((select max(position)+1 from groups),0)) returning id into v;
    perform _log(p_token, 'group_create', p_name);
  else
    update groups set name = p_name, units = u, focus_unit = u[1], note = nullif(btrim(coalesce(p_note,'')),'') where id = p_id returning id into v;
    perform _log(p_token, 'group_edit', p_name);
  end if;
  return v;
end $$;
grant execute on function admin_group_save(uuid, int, text, int[], text) to anon, authenticated;
-- Unit stars (1 to 7)
alter table player_units add column if not exists stars smallint;
alter table player_units drop constraint if exists player_units_stars_check;
alter table player_units add constraint player_units_stars_check check (stars is null or (stars between 10 and 152 and stars % 10 <= 2));

create or replace function _save_units(p_player uuid, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare u jsonb; i int := 0; t unit_types%rowtype; f text; s int;
begin
  if p_units is null or jsonb_typeof(p_units) <> 'array' or jsonb_array_length(p_units) = 0 then
    raise exception 'Add at least one unit';
  end if;
  if jsonb_array_length(p_units) > 30 then
    raise exception 'Too many units (max 30)';
  end if;
  delete from player_units where player_id = p_player;
  for u in select * from jsonb_array_elements(p_units) loop
    select * into t from unit_types where id = (u->>'unit_type_id')::int;
    if t.id is null then raise exception 'Unknown unit type'; end if;
    f := nullif(u->>'faction', '');
    if array_length(t.factions, 1) = 1 then
      f := t.factions[1];
    elsif f is null or not (f = any(t.factions)) then
      raise exception 'Choose a faction for %', t.name;
    end if;
    s := nullif(u->>'stars', '')::int;
    if s is not null and (s < 1 or s > 7) then s := null; end if;
    insert into player_units(player_id, unit_type_id, faction, power, stars, position)
    values (p_player, t.id, f, nullif(u->>'power','')::bigint, s, i);
    i := i + 1;
  end loop;
end $$;
-- Unit stars as in game: silver 1-5, then gold 1-5, each with 0 to 2 chevrons (›)
-- Stored as tier*10 + chevrons: tier 1-5 = silver, 6-10 = gold. Ex: silver 4› = 41, gold 2›› = 72
alter table player_units drop constraint if exists player_units_stars_check;
update player_units set stars = null where stars is not null and (stars < 10 or stars > 152 or stars % 10 > 2);
alter table player_units add constraint player_units_stars_check check (stars is null or (stars between 10 and 152 and stars % 10 <= 2));

create or replace function _save_units(p_player uuid, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare u jsonb; i int := 0; t unit_types%rowtype; f text; s int;
begin
  if p_units is null or jsonb_typeof(p_units) <> 'array' or jsonb_array_length(p_units) = 0 then
    raise exception 'Add at least one unit';
  end if;
  if jsonb_array_length(p_units) > 30 then
    raise exception 'Too many units (max 30)';
  end if;
  delete from player_units where player_id = p_player;
  for u in select * from jsonb_array_elements(p_units) loop
    select * into t from unit_types where id = (u->>'unit_type_id')::int;
    if t.id is null then raise exception 'Unknown unit type'; end if;
    f := nullif(u->>'faction', '');
    if array_length(t.factions, 1) = 1 then
      f := t.factions[1];
    elsif f is null or not (f = any(t.factions)) then
      raise exception 'Choose a faction for %', t.name;
    end if;
    s := nullif(u->>'stars', '')::int;
    if s is not null and not (s between 10 and 102 and s % 10 <= 2) then s := null; end if;
    insert into player_units(player_id, unit_type_id, faction, power, stars, position)
    values (p_player, t.id, f, nullif(u->>'power','')::bigint, s, i);
    i := i + 1;
  end loop;
end $$;
-- Stars: add the blue tier of modern units (tier 11-15)
alter table player_units drop constraint if exists player_units_stars_check;
alter table player_units add constraint player_units_stars_check check (stars is null or (stars between 10 and 152 and stars % 10 <= 2));
create or replace function _save_units(p_player uuid, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare u jsonb; i int := 0; t unit_types%rowtype; f text; s int;
begin
  if p_units is null or jsonb_typeof(p_units) <> 'array' or jsonb_array_length(p_units) = 0 then
    raise exception 'Add at least one unit';
  end if;
  if jsonb_array_length(p_units) > 30 then
    raise exception 'Too many units (max 30)';
  end if;
  delete from player_units where player_id = p_player;
  for u in select * from jsonb_array_elements(p_units) loop
    select * into t from unit_types where id = (u->>'unit_type_id')::int;
    if t.id is null then raise exception 'Unknown unit type'; end if;
    f := nullif(u->>'faction', '');
    if array_length(t.factions, 1) = 1 then
      f := t.factions[1];
    elsif f is null or not (f = any(t.factions)) then
      raise exception 'Choose a faction for %', t.name;
    end if;
    s := nullif(u->>'stars', '')::int;
    if s is not null and not (s between 10 and 152 and s % 10 <= 2) then s := null; end if;
    insert into player_units(player_id, unit_type_id, faction, power, stars, position)
    values (p_player, t.id, f, nullif(u->>'power','')::bigint, s, i);
    i := i + 1;
  end loop;
end $$;
