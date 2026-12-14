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
