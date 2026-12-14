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
