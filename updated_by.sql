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
