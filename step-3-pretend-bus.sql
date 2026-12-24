-- Step 3: trips and bus locations, plus a secret key for the pretend bus.
-- Run in Supabase after step-2-routes.sql: SQL Editor > New query > paste > Run.
-- Copy the bus_key it shows at the end. Running it again keeps your data and makes a NEW key.

-- One drive along a route
create table if not exists public.trips (
  id bigint generated always as identity primary key,
  route_id bigint not null references public.routes (id) on delete cascade,
  bus_id bigint not null references public.buses (id),
  started_at timestamptz not null default now(),
  ended_at timestamptz
);

-- Where the bus was, and when. A real bus will fill this same table in Step 7.
create table if not exists public.locations (
  id bigint generated always as identity primary key,
  trip_id bigint not null references public.trips (id) on delete cascade,
  lat double precision not null check (lat between -90 and 90),
  lng double precision not null check (lng between -180 and 180),
  recorded_at timestamptz not null,
  received_at timestamptz not null default now(),
  unique (trip_id, recorded_at)
);

-- Scrambled copies of the keys. Nobody can read this table from the website.
create table if not exists public.bus_keys (
  bus_id bigint primary key references public.buses (id) on delete cascade,
  key_hash bytea not null
);

alter table public.trips enable row level security;
alter table public.locations enable row level security;
alter table public.bus_keys enable row level security;
revoke all on public.trips, public.locations, public.bus_keys from anon, authenticated;
grant select on public.trips, public.locations to anon;

-- Visitors can only look, and only at the made-up route
drop policy if exists "See sample trips" on public.trips;
create policy "See sample trips" on public.trips
  for select to anon using (exists (select 1 from public.routes r where r.id = route_id and r.is_sample));

drop policy if exists "See sample locations" on public.locations;
create policy "See sample locations" on public.locations
  for select to anon using (exists (select 1 from public.trips t where t.id = trip_id));

-- Which bus does this key belong to? Stops with an error if none.
create or replace function public.bus_for_key(p_key text) returns bigint
language plpgsql stable security definer set search_path = '' as $$
declare found_bus bigint;
begin
  select bus_id into found_bus from public.bus_keys
    where key_hash = sha256(convert_to(trim(p_key), 'UTF8'));
  if found_bus is null then
    raise exception 'Wrong bus key' using errcode = '28000';
  end if;
  return found_bus;
end $$;

create or replace function public.start_trip(p_key text, p_route_id bigint)
returns table (trip_id bigint, server_time timestamptz)
language plpgsql security definer set search_path = '' as $$
declare this_bus bigint := public.bus_for_key(p_key);
begin
  if not exists (select 1 from public.routes r where r.id = p_route_id and r.bus_id = this_bus) then
    raise exception 'This bus does not drive that route' using errcode = '22023';
  end if;
  update public.trips t set ended_at = now() where t.bus_id = this_bus and t.ended_at is null;
  return query insert into public.trips as t (route_id, bus_id) values (p_route_id, this_bus)
    returning t.id, clock_timestamp();
end $$;

create or replace function public.report_location(p_key text, p_trip_id bigint, p_lat double precision, p_lng double precision, p_recorded_at timestamptz)
returns void language plpgsql security definer set search_path = '' as $$
declare this_bus bigint := public.bus_for_key(p_key);
begin
  if not exists (select 1 from public.trips t where t.id = p_trip_id and t.bus_id = this_bus and t.ended_at is null) then
    raise exception 'This trip has ended' using errcode = '22023';
  end if;
  if p_recorded_at > now() + interval '1 minute' then
    raise exception 'Location time is in the future' using errcode = '22023';
  end if;
  insert into public.locations (trip_id, lat, lng, recorded_at)
    values (p_trip_id, p_lat, p_lng, p_recorded_at) on conflict do nothing;
end $$;

create or replace function public.finish_trip(p_key text, p_trip_id bigint)
returns void language plpgsql security definer set search_path = '' as $$
declare this_bus bigint := public.bus_for_key(p_key);
begin
  update public.trips t set ended_at = now() where t.id = p_trip_id and t.bus_id = this_bus and t.ended_at is null;
end $$;

revoke execute on function public.bus_for_key(text) from public, anon, authenticated;
revoke execute on function public.start_trip(text, bigint), public.finish_trip(text, bigint),
  public.report_location(text, bigint, double precision, double precision, timestamptz) from public, authenticated;
grant execute on function public.start_trip(text, bigint), public.finish_trip(text, bigint),
  public.report_location(text, bigint, double precision, double precision, timestamptz) to anon;

-- Make the key and show it once. Copy it from the results below.
with new_key as materialized (
  select replace(gen_random_uuid()::text, '-', '') as bus_key
), saved as (
  insert into public.bus_keys (bus_id, key_hash)
  select b.id, sha256(convert_to(k.bus_key, 'UTF8')) from public.buses b, new_key k where b.name = 'Sample bus 12'
  on conflict (bus_id) do update set key_hash = excluded.key_hash
  returning bus_id
)
select bus_key from new_key where exists (select 1 from saved);
