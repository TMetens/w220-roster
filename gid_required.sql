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
