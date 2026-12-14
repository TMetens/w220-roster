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
