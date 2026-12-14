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
