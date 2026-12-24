-- Step 5: what the student page needs, and cancelling today's bus.
-- Run in Supabase after step 4: SQL Editor > New query > paste > Run. Safe to run twice.
-- Your bus key stays the same.

-- Days a route is not running
create table if not exists public.cancellations (
  route_id bigint not null references public.routes (id) on delete cascade,
  day date not null,
  primary key (route_id, day)
);
alter table public.cancellations enable row level security;
revoke all on public.cancellations from anon, authenticated;
grant select on public.cancellations to anon;
drop policy if exists "See sample cancellations" on public.cancellations;
create policy "See sample cancellations" on public.cancellations
  for select to anon using (exists (select 1 from public.routes r where r.id = route_id and r.is_sample));

-- Everything the student page shows for one stop, using today's latest trip.
-- The estimate is left out when it can't be trusted, so an old one never leaves the database.
create or replace view public.student_board with (security_invoker = on) as
  select s.id as stop_id, s.name as stop, s.stop_order, r.name as route, b.name as bus,
    s.scheduled_time,
    (select min(x.scheduled_time) from public.stops x where x.route_id = r.id) as starts_at,
    exists (select 1 from public.cancellations c where c.route_id = r.id and c.day = d.today) as cancelled,
    t.started_at, t.ended_at, a.arrived_at, l.recorded_at as located_at,
    coalesce(l.side_m <= 200, false) as on_route,
    case when l.side_m <= 200 and l.recorded_at >= now() - interval '3 minutes' and t.ended_at is null
      then p.arrives_at end as arrives_at,
    now() as server_time
  from public.stops s
  join public.routes r on r.id = s.route_id
  left join public.buses b on b.id = r.bus_id
  cross join lateral (select (now() at time zone r.time_zone)::date as today) d
  left join lateral (select * from public.trips where route_id = r.id and not is_test
    and (started_at at time zone r.time_zone)::date = d.today order by started_at desc, id desc limit 1) t on true
  left join public.arrivals a on a.trip_id = t.id and a.stop_id = s.id
  left join lateral (select * from public.locations where trip_id = t.id order by recorded_at desc limit 1) l on true
  left join lateral (select * from public.predictions where trip_id = t.id and stop_id = s.id order by made_at desc limit 1) p on true;
revoke all on public.student_board from anon, authenticated;
grant select on public.student_board to anon;

-- Cancel today's bus, or bring it back
create or replace function public.set_cancelled(p_key text, p_route_id bigint, p_cancelled boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare
  this_bus bigint := public.bus_for_key(p_key);
  this_day date;
begin
  select (now() at time zone r.time_zone)::date into this_day from public.routes r where r.id = p_route_id and r.bus_id = this_bus;
  if this_day is null then
    raise exception 'This bus does not drive that route' using errcode = '22023';
  end if;
  if p_cancelled then
    insert into public.cancellations (route_id, day) values (p_route_id, this_day) on conflict do nothing;
  else
    delete from public.cancellations where route_id = p_route_id and day = this_day;
  end if;
end $$;
revoke execute on function public.set_cancelled(text, bigint, boolean) from public, authenticated;
grant execute on function public.set_cancelled(text, bigint, boolean) to anon;

select 'Step 5 is ready' as result;
