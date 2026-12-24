-- Step 2: buses, routes and stops, with one made-up route.
-- Run in Supabase: SQL Editor > New query > paste > Run. Safe to run twice.
-- It does not touch the waitlist table.
begin;

create table if not exists public.buses (
  id bigint generated always as identity primary key,
  name text not null unique
);

create table if not exists public.routes (
  id bigint generated always as identity primary key,
  name text not null unique,
  bus_id bigint references public.buses (id),
  time_zone text not null,
  is_sample boolean not null default false
);

create table if not exists public.stops (
  id bigint generated always as identity primary key,
  route_id bigint not null references public.routes (id) on delete cascade,
  stop_order int not null check (stop_order > 0),
  name text not null,
  lat double precision not null check (lat between -90 and 90),
  lng double precision not null check (lng between -180 and 180),
  scheduled_time time not null,
  unique (route_id, stop_order)
);

-- Visitors can only look, and only at the made-up route.
-- Real routes stay hidden until passkeys are added in Step 6.
alter table public.buses enable row level security;
alter table public.routes enable row level security;
alter table public.stops enable row level security;
revoke all on public.buses, public.routes, public.stops from anon, authenticated;
grant select on public.buses, public.routes, public.stops to anon;

drop policy if exists "See the sample route" on public.routes;
create policy "See the sample route" on public.routes
  for select to anon using (is_sample);

drop policy if exists "See sample stops" on public.stops;
create policy "See sample stops" on public.stops
  for select to anon using (exists (select 1 from public.routes r where r.id = route_id and r.is_sample));

drop policy if exists "See the sample bus" on public.buses;
create policy "See the sample bus" on public.buses
  for select to anon using (exists (select 1 from public.routes r where r.bus_id = buses.id and r.is_sample));

-- The made-up route
insert into public.buses (name) values ('Sample bus 12') on conflict do nothing;

insert into public.routes (name, bus_id, time_zone, is_sample)
select 'Sample route A', id, 'America/New_York', true from public.buses where name = 'Sample bus 12'
on conflict do nothing;

insert into public.stops (route_id, stop_order, name, lat, lng, scheduled_time)
select r.id, s.* from public.routes r, (values
  (1, 'Maple Street',   40.0000, -83.0500, time '07:24'),
  (2, 'Oak Avenue',     40.0120, -83.0410, time '07:30'),
  (3, 'River Road',     40.0230, -83.0290, time '07:36'),
  (4, 'Hill Lane',      40.0350, -83.0200, time '07:42'),
  (5, 'Sample School',  40.0480, -83.0080, time '07:50')
) as s (stop_order, name, lat, lng, scheduled_time)
where r.name = 'Sample route A'
on conflict do nothing;

commit;
