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
