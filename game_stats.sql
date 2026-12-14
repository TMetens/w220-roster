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

create or replace view latest_stats with (security_invoker = true) as
  select distinct on (game_id) game_id, day, nick, alliance, power, kills, deaths, score
  from game_stats order by game_id, day desc;
grant select on latest_stats to anon, authenticated;

-- kills made between two dates (latest snapshot on or before each date)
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
