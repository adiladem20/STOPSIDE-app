-- Step 4: work out when the bus will reach each stop, and check how accurate that was.
-- Run in Supabase after step 3: SQL Editor > New query > paste > Run. Safe to run twice.
-- Your bus key stays the same.

alter table public.trips add column if not exists pace double precision not null default 1 check (pace between 0.1 and 100); -- 13 = the fast pretend bus
alter table public.trips add column if not exists is_test boolean not null default false; -- made by the accuracy test
alter table public.locations add column if not exists along_m double precision; -- metres driven along the route
alter table public.locations add column if not exists side_m double precision;  -- metres away from the route

-- When the bus really reached each stop
create table if not exists public.arrivals (
  trip_id bigint not null references public.trips (id) on delete cascade,
  stop_id bigint not null references public.stops (id) on delete cascade,
  arrived_at timestamptz not null,
  is_exact boolean not null, -- false if the bus was silent or off its route as it passed
  primary key (trip_id, stop_id)
);

-- Every estimate we made
create table if not exists public.predictions (
  trip_id bigint not null references public.trips (id) on delete cascade,
  stop_id bigint not null references public.stops (id) on delete cascade,
  made_at timestamptz not null,
  arrives_at timestamptz not null,
  primary key (trip_id, stop_id, made_at)
);

alter table public.arrivals enable row level security;
alter table public.predictions enable row level security;
revoke all on public.arrivals, public.predictions from anon, authenticated;
grant select on public.arrivals, public.predictions to anon;
drop policy if exists "See sample arrivals" on public.arrivals;
create policy "See sample arrivals" on public.arrivals
  for select to anon using (exists (select 1 from public.trips t where t.id = trip_id));
drop policy if exists "See sample predictions" on public.predictions;
create policy "See sample predictions" on public.predictions
  for select to anon using (exists (select 1 from public.trips t where t.id = trip_id));

-- Each stop with its distance from the start of the route, in metres
create or replace function public.route_line(p_route_id bigint)
returns table (stop_id bigint, stop_order int, lat double precision, lng double precision, dist_m double precision, sched_s double precision)
language sql stable security definer set search_path = '' as $$
  select id, stop_order, lat, lng,
    sum(coalesce(sqrt(((lat - lat0) * 111320) ^ 2 + ((lng - lng0) * 111320 * cos(radians(lat))) ^ 2), 0)) over (order by stop_order),
    extract(epoch from scheduled_time - first_value(scheduled_time) over (order by stop_order))::double precision
  from (select s.*, lag(s.lat) over w as lat0, lag(s.lng) over w as lng0
        from public.stops s where s.route_id = p_route_id window w as (order by s.stop_order)) x
$$;

-- Before saving a location: find the nearest point on the route
create or replace function public.locate_on_route() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  this_route bigint;
  reached double precision; -- how far along the bus already was
begin
  select route_id into this_route from public.trips where id = new.trip_id;
  select max(along_m) into reached from public.locations where trip_id = new.trip_id and side_m <= 200;
  select a_m + f * len, sqrt((ax + f * dx) ^ 2 + (ay + f * dy) ^ 2) into new.along_m, new.side_m
  from (
    select *, greatest(0, least(1, -(ax * dx + ay * dy) / nullif(len, 0) ^ 2)) as f
    from (
      select l.dist_m as a_m, lead(l.dist_m) over w - l.dist_m as len,
        (l.lng - new.lng) * wide as ax, (l.lat - new.lat) * 111320 as ay,
        (lead(l.lng) over w - l.lng) * wide as dx, (lead(l.lat) over w - l.lat) * 111320 as dy
      from public.route_line(this_route) l, (select 111320 * cos(radians(new.lat)) as wide) k
      window w as (order by l.stop_order)
    ) seg where len > 0
  ) near
  where a_m + f * len >= coalesce(reached, 0) - 200 -- a bus doesn't drive its route backwards
  order by 2 limit 1;
  return new;
end $$;

-- After saving a location: note any stop reached, then estimate the stops still ahead
create or replace function public.predict_arrivals() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  stop_wait constant double precision := 20;   -- seconds we expect at each stop
  look_back constant double precision := 300;  -- seconds of driving used for "recent speed"
  trust_plan constant double precision := 120; -- seconds of planned driving mixed in, to calm sudden changes
  near_stop constant double precision := 25;   -- metres before a stop that count as arriving
  trip public.trips;
  prev public.locations; -- the last location on the route
  old public.locations;  -- the oldest location inside look_back
  waited double precision;
  plan_speed double precision;
  speed double precision;
begin
  if new.side_m is null or new.side_m > 200 then return null; end if; -- off the route: no estimate
  if exists (select 1 from public.locations where trip_id = new.trip_id and recorded_at > new.recorded_at) then return null; end if; -- arrived late
  select * into trip from public.trips where id = new.trip_id;
  select * into prev from public.locations
    where trip_id = new.trip_id and recorded_at < new.recorded_at and side_m <= 200 order by recorded_at desc limit 1;

  -- The moment the bus reached a stop falls between two locations, so work out where
  insert into public.arrivals (trip_id, stop_id, arrived_at, is_exact)
  select new.trip_id, l.stop_id,
    case when prev.id is null or prev.along_m >= l.dist_m - near_stop then new.recorded_at
      else prev.recorded_at + (new.recorded_at - prev.recorded_at) * ((l.dist_m - near_stop - prev.along_m) / (new.along_m - prev.along_m)) end,
    prev.id is null or new.recorded_at - prev.recorded_at <= interval '30 seconds'
  from public.route_line(trip.route_id) l
  where new.along_m >= l.dist_m - near_stop
  on conflict do nothing;

  -- Recent speed: distance covered, divided by time spent driving (not waiting at stops)
  select * into old from public.locations
    where trip_id = new.trip_id and side_m <= 200 and recorded_at < new.recorded_at
      and recorded_at >= new.recorded_at - make_interval(secs => greatest(look_back / trip.pace, 25))
    order by recorded_at limit 1;
  select coalesce(sum(greatest(0, extract(epoch from
      least(new.recorded_at, a.arrived_at + make_interval(secs => stop_wait / trip.pace)) - greatest(old.recorded_at, a.arrived_at)))), 0)
    into waited
    from public.arrivals a join public.stops s on s.id = a.stop_id
    where a.trip_id = new.trip_id and s.stop_order > 1 and old.id is not null;
  select max(dist_m) / (max(sched_s) - stop_wait * greatest(count(*) - 2, 0)) * trip.pace into plan_speed
    from public.route_line(trip.route_id);
  speed := (greatest(0, coalesce(new.along_m - old.along_m, 0)) + plan_speed * trust_plan / trip.pace)
    / (greatest(0, coalesce(extract(epoch from new.recorded_at - old.recorded_at), 0) - waited) + trust_plan / trip.pace);

  -- Time left = driving time + the rest of this stop's wait + a wait at each stop in between
  insert into public.predictions (trip_id, stop_id, made_at, arrives_at)
  select new.trip_id, l.stop_id, new.recorded_at, new.recorded_at + make_interval(secs =>
      greatest(0, l.dist_m - near_stop - new.along_m) / speed
      + coalesce((select greatest(0, stop_wait / trip.pace - extract(epoch from new.recorded_at - max(a.arrived_at)))
          from public.arrivals a join public.stops s on s.id = a.stop_id where a.trip_id = new.trip_id and s.stop_order > 1), 0)
      + stop_wait / trip.pace * (count(*) over (order by l.stop_order) - 1))
  from public.route_line(trip.route_id) l
  where not exists (select 1 from public.arrivals a where a.trip_id = new.trip_id and a.stop_id = l.stop_id)
  on conflict do nothing;
  return null;
end $$;

drop trigger if exists locate_on_route on public.locations;
create trigger locate_on_route before insert on public.locations for each row execute function public.locate_on_route();
drop trigger if exists predict_arrivals on public.locations;
create trigger predict_arrivals after insert on public.locations for each row execute function public.predict_arrivals();

-- Every prediction beside the actual arrival. Plus means the bus came later than we said.
create or replace view public.prediction_results with (security_invoker = on) as
  select p.trip_id, s.name as stop, p.made_at, p.arrives_at as predicted, a.arrived_at as actual,
    round((extract(epoch from p.arrives_at - p.made_at) / 60)::numeric, 1) as minutes_ahead,
    round((extract(epoch from a.arrived_at - p.arrives_at) / 60)::numeric, 1) as minutes_off
  from public.predictions p join public.stops s on s.id = p.stop_id
  join public.arrivals a on a.trip_id = p.trip_id and a.stop_id = p.stop_id and a.is_exact;

-- The latest answer for each stop on each trip
create or replace view public.arrival_board with (security_invoker = on) as
  select t.id as trip_id, s.id as stop_id, s.stop_order, s.name, a.arrived_at, p.arrives_at,
    l.recorded_at as located_at, coalesce(l.side_m <= 200, false) as on_route
  from public.trips t join public.stops s on s.route_id = t.route_id
  left join public.arrivals a on a.trip_id = t.id and a.stop_id = s.id
  left join lateral (select * from public.locations where trip_id = t.id order by recorded_at desc limit 1) l on true
  left join lateral (select * from public.predictions where trip_id = t.id and stop_id = s.id order by made_at desc limit 1) p on true;

-- One prediction per stop per test trip: the one that said closest to "10 minutes"
create or replace view public.accuracy with (security_invoker = on) as
  select count(distinct trip_id)::int as trips, count(*)::int as checked,
    (count(*) filter (where abs(off) <= 120))::int as within_2_min,
    (count(*) filter (where off < -120))::int as came_early
  from (
    select distinct on (p.trip_id, p.stop_id) p.trip_id, extract(epoch from a.arrived_at - p.arrives_at) as off
    from public.predictions p
    join public.trips t on t.id = p.trip_id and t.is_test
    join public.arrivals a on a.trip_id = p.trip_id and a.stop_id = p.stop_id and a.is_exact
    where p.arrives_at - p.made_at between interval '9 minutes 30 seconds' and interval '10 minutes 30 seconds'
    order by p.trip_id, p.stop_id, abs(extract(epoch from p.arrives_at - p.made_at) - 600)
  ) x;
revoke all on public.prediction_results, public.arrival_board, public.accuracy from anon, authenticated;
grant select on public.prediction_results, public.arrival_board, public.accuracy to anon;

-- Start a trip at a chosen pace
create or replace function public.start_trip(p_key text, p_route_id bigint, p_pace double precision)
returns table (trip_id bigint, server_time timestamptz)
language plpgsql security definer set search_path = '' as $$
begin
  select s.trip_id, s.server_time into trip_id, server_time from public.start_trip(p_key, p_route_id) s;
  update public.trips t set pace = p_pace where t.id = start_trip.trip_id;
  return next;
end $$;

-- Save one whole test trip. Points are [seconds since the start, lat, lng].
create or replace function public.test_trip(p_key text, p_route_id bigint, p_points jsonb, p_first boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare
  this_bus bigint := public.bus_for_key(p_key);
  began timestamptz := now() - interval '3 hours';
  this_trip bigint;
  point jsonb;
begin
  if not exists (select 1 from public.routes r where r.id = p_route_id and r.bus_id = this_bus and r.is_sample) then
    raise exception 'Test trips only run on the made-up route' using errcode = '22023';
  end if;
  if jsonb_array_length(p_points) > 600 then
    raise exception 'That test trip is too long' using errcode = '22023';
  end if;
  if p_first then delete from public.trips where is_test and bus_id = this_bus; end if; -- clear the last test
  insert into public.trips (route_id, bus_id, started_at, ended_at, is_test) values (p_route_id, this_bus, began, now(), true) returning id into this_trip;
  for point in select * from jsonb_array_elements(p_points) loop -- in order, one at a time, like a real bus
    insert into public.locations (trip_id, recorded_at, lat, lng)
      values (this_trip, began + make_interval(secs => (point ->> 0)::double precision), (point ->> 1)::double precision, (point ->> 2)::double precision);
  end loop;
end $$;

revoke execute on function public.route_line(bigint), public.locate_on_route(), public.predict_arrivals() from public, anon, authenticated;
revoke execute on function public.start_trip(text, bigint, double precision), public.test_trip(text, bigint, jsonb, boolean) from public, authenticated;
grant execute on function public.start_trip(text, bigint, double precision), public.test_trip(text, bigint, jsonb, boolean) to anon;

select 'Step 4 is ready' as result;
