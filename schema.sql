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

-- ---------- Starter unit types (edit them in Table Editor) -------------

insert into unit_types (name, sort_order) values
  ('Main Battle Tank', 10),
  ('Light Tank', 20),
  ('Tank Destroyer', 30),
  ('Super Heavy', 40),
  ('Howitzer', 50),
  ('Rocket Launcher', 60),
  ('Anti-Tank Gun', 70),
  ('Infantry', 80),
  ('Fighter', 90),
  ('Bomber', 100),
  ('Destroyer', 110),
  ('Submarine', 120),
  ('Aircraft Carrier', 130)
on conflict (name) do nothing;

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
-- p_units format: [{"unit_type_id": 1, "power": 123456}, ...]

create or replace function _save_units(p_player uuid, p_units jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare u jsonb; i int := 0;
begin
  if p_units is null or jsonb_typeof(p_units) <> 'array' or jsonb_array_length(p_units) = 0 then
    raise exception 'Add at least one unit';
  end if;
  if jsonb_array_length(p_units) > 30 then
    raise exception 'Too many units (max 30)';
  end if;
  delete from player_units where player_id = p_player;
  for u in select * from jsonb_array_elements(p_units) loop
    insert into player_units(player_id, unit_type_id, power, position)
    values (p_player,
            (u->>'unit_type_id')::int,
            nullif(u->>'power','')::bigint,
            i);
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
    'units', coalesce((select jsonb_agg(jsonb_build_object('unit_type_id', pu.unit_type_id, 'power', pu.power) order by pu.position)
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
