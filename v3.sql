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
