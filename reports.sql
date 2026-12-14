-- =====================================================================
-- SELF-REPORTED STATS (players enter their current kills; one entry per day)
-- =====================================================================
create table if not exists player_reports (
  player_id  uuid not null references players(id) on delete cascade,
  day        date not null default current_date,
  kills      bigint not null check (kills >= 0),
  power      bigint,
  created_at timestamptz not null default now(),
  primary key (player_id, day)
);
alter table player_reports enable row level security;
drop policy if exists "public read" on player_reports;
create policy "public read" on player_reports for select using (true);
grant select on player_reports to anon, authenticated;
revoke insert, update, delete, truncate on player_reports from anon, authenticated;

create or replace function report_stats(p_token uuid, p_kills bigint)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_gid text; v_pow bigint; v_last bigint;
begin
  select s.player_id, p.game_id, p.total_power into v_id, v_gid, v_pow
    from player_secrets s join players p on p.id = s.player_id where s.edit_token = p_token;
  if v_id is null then raise exception 'Invalid edit link'; end if;
  if p_kills is null or p_kills < 0 then raise exception 'Invalid kills'; end if;
  select max(k) into v_last from (
    select kills k from game_stats where game_id = v_gid and day < current_date
    union all select kills from player_reports where player_id = v_id and day < current_date) x;
  if v_last is not null and p_kills < v_last then raise exception 'Kills lower than last recorded total'; end if;
  insert into player_reports(player_id, day, kills, power) values (v_id, current_date, p_kills, v_pow)
    on conflict (player_id, day) do update set kills = excluded.kills, power = excluded.power, created_at = now();
end $$;
grant execute on function report_stats(uuid, bigint) to anon, authenticated;

-- both sources together (src = 'self' or 'afuns')
create or replace view combined_stats with (security_invoker = true) as
  select game_id, day, kills, power, 'afuns'::text as src from game_stats
  union all
  select p.game_id, r.day, r.kills, r.power, 'self' from player_reports r join players p on p.id = r.player_id
  where p.game_id is not null;
grant select on combined_stats to anon, authenticated;

create or replace view latest_combined with (security_invoker = true) as
  select distinct on (game_id) game_id, day, kills, power, src from combined_stats
  order by game_id, day desc, (src = 'self') desc;
grant select on latest_combined to anon, authenticated;

drop function if exists kills_between(date, date);
create or replace function kills_between(p_from date, p_to date)
returns table(game_id text, kills_from bigint, day_from date, src_from text, kills_to bigint, day_to date, src_to text, delta bigint)
language sql stable security invoker set search_path = public as $$
  with a as (select distinct on (game_id) game_id, kills, day, src from combined_stats where day <= p_from order by game_id, day desc, (src = 'self') desc),
       b as (select distinct on (game_id) game_id, kills, day, src from combined_stats where day <= p_to   order by game_id, day desc, (src = 'self') desc)
  select b.game_id, a.kills, a.day, a.src, b.kills, b.day, b.src, b.kills - a.kills
  from b join a using (game_id)
  where b.day > a.day;
$$;
grant execute on function kills_between(date, date) to anon, authenticated;
