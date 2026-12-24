-- Step 6, part B: everything the staff page needs.
-- Run in Supabase after step 6a: SQL Editor > New query > paste > Run. Safe to run twice.
-- Don't run steps 2 to 5 again after this: the staff page replaces what they were for.

-- A different bus for one day
create table if not exists public.swaps (
  route_id bigint not null references public.routes (id) on delete cascade,
  day date not null,
  bus_id bigint not null references public.buses (id) on delete cascade,
  primary key (route_id, day)
);
alter table public.swaps enable row level security;
revoke all on public.swaps from anon, authenticated;
grant select on public.swaps to authenticated;
drop policy if exists "Staff can look" on public.swaps;
create policy "Staff can look" on public.swaps for select to authenticated using ((select public.is_staff()));

-- Today's date where the route is, and the bus driving it today
create or replace function public.route_day(p_route_id bigint) returns date
language sql stable security definer set search_path = '' as $$
  select (now() at time zone time_zone)::date from public.routes where id = p_route_id
$$;
create or replace function public.bus_today(p_route_id bigint) returns bigint
language sql stable security definer set search_path = '' as $$
  select coalesce((select bus_id from public.swaps where route_id = r.id and day = public.route_day(r.id)), r.bus_id)
  from public.routes r where r.id = p_route_id
$$;
revoke execute on function public.route_day(bigint), public.bus_today(bigint) from public, anon;
grant execute on function public.route_day(bigint), public.bus_today(bigint) to authenticated;

-- Same as step 3, but it checks today's bus instead of the usual one
create or replace function public.start_trip(p_key text, p_route_id bigint)
returns table (trip_id bigint, server_time timestamptz)
language plpgsql security definer set search_path = '' as $$
declare this_bus bigint := public.bus_for_key(p_key);
begin
  if public.bus_today(p_route_id) is distinct from this_bus then
    raise exception 'This bus does not drive that route today' using errcode = '22023';
  end if;
  update public.trips t set ended_at = now() where t.bus_id = this_bus and t.ended_at is null;
  return query insert into public.trips as t (route_id, bus_id) values (p_route_id, this_bus)
    returning t.id, clock_timestamp();
end $$;

-- Same as step 5, but it follows today's bus, so a swapped-out bus is ignored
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
  cross join lateral (select public.route_day(r.id) as today, public.bus_today(r.id) as bus_id) d
  left join public.buses b on b.id = d.bus_id
  left join lateral (select * from public.trips where route_id = r.id and bus_id = d.bus_id and not is_test
    and (started_at at time zone r.time_zone)::date = d.today order by started_at desc, id desc limit 1) t on true
  left join public.arrivals a on a.trip_id = t.id and a.stop_id = s.id
  left join lateral (select * from public.locations where trip_id = t.id order by recorded_at desc limit 1) l on true
  left join lateral (select * from public.predictions where trip_id = t.id and stop_id = s.id order by made_at desc limit 1) p on true;

-- What a family sees, now with the name of today's bus. Replaces my_board().
create or replace function public.my_bus()
returns table (student_id bigint, student text, stop text, route text, bus text, is_substitute boolean, is_sample boolean,
  scheduled_time time, starts_at time, cancelled boolean, started_at timestamptz, ended_at timestamptz, arrived_at timestamptz,
  located_at timestamptz, on_route boolean, arrives_at timestamptz, server_time timestamptz)
language sql stable security definer set search_path = '' as $$
  select st.id, st.name, b.stop, b.route, b.bus, public.bus_today(r.id) is distinct from r.bus_id, r.is_sample,
    b.scheduled_time, b.starts_at, b.cancelled, b.started_at, b.ended_at, b.arrived_at,
    b.located_at, b.on_route, b.arrives_at, b.server_time
  from public.members m
  join public.students st on st.id = m.student_id
  join public.stops s on s.id = st.stop_id
  join public.routes r on r.id = s.route_id
  join public.student_board b on b.stop_id = st.stop_id
  where m.user_id = (select auth.uid())
  order by st.name, st.id
$$;

-- ---------- Staff only ----------
create or replace function public.staff_only() returns void
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_staff() then raise exception 'Only staff can do that' using errcode = '42501'; end if;
end $$;

-- Everything on the staff page, in one go
create or replace function public.staff_overview() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.staff_only();
  return jsonb_build_object(
    'server_time', now(),
    'me', auth.uid(),
    'buses', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'name', b.name,
        'has_key', exists (select 1 from public.bus_keys k where k.bus_id = b.id)) order by b.name), '[]') from public.buses b),
    'routes', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'bus_id', r.bus_id, 'time_zone', r.time_zone,
        'is_sample', r.is_sample, 'bus_today', public.bus_today(r.id),
        'cancelled', exists (select 1 from public.cancellations c where c.route_id = r.id and c.day = public.route_day(r.id)),
        'started_at', t.started_at, 'ended_at', t.ended_at, 'located_at', l.recorded_at, 'on_route', coalesce(l.side_m <= 200, false),
        'stops', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'lat', s.lat, 'lng', s.lng,
            'time', to_char(s.scheduled_time, 'HH24:MI')) order by s.stop_order), '[]') from public.stops s where s.route_id = r.id)
      ) order by r.name), '[]')
      from public.routes r
      left join lateral (select * from public.trips where route_id = r.id and bus_id = public.bus_today(r.id) and not is_test
        and (started_at at time zone r.time_zone)::date = public.route_day(r.id) order by started_at desc, id desc limit 1) t on true
      left join lateral (select * from public.locations where trip_id = t.id order by recorded_at desc limit 1) l on true),
    'students', (select coalesce(jsonb_agg(jsonb_build_object('id', st.id, 'name', st.name, 'stop_id', st.stop_id,
        'accounts', (select coalesce(jsonb_agg(jsonb_build_object('user_id', m.user_id, 'role', m.role, 'email', u.email) order by m.joined_at), '[]')
          from public.members m join auth.users u on u.id = m.user_id where m.student_id = st.id),
        'passkeys', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'role', p.role, 'expires_at', p.expires_at) order by p.id), '[]')
          from public.passkeys p where p.student_id = st.id and p.used_at is null and p.cancelled_at is null and p.expires_at > now())
      ) order by st.name, st.id), '[]') from public.students st),
    'staff', (select coalesce(jsonb_agg(jsonb_build_object('user_id', f.user_id, 'email', u.email) order by f.joined_at), '[]')
      from public.staff f join auth.users u on u.id = f.user_id),
    'staff_passkeys', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'expires_at', p.expires_at) order by p.id), '[]')
      from public.passkeys p where p.role = 'staff' and p.used_at is null and p.cancelled_at is null and p.expires_at > now())
  );
end $$;

create or replace function public.staff_save_bus(p_id bigint, p_name text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  if trim(coalesce(p_name, '')) = '' then raise exception 'Give the bus a name' using errcode = '22023'; end if;
  if p_id is null then insert into public.buses (name) values (trim(p_name));
  else update public.buses set name = trim(p_name) where id = p_id; end if;
exception when unique_violation then raise exception 'Another bus already has that name' using errcode = '22023';
end $$;

-- A new secret key for a bus. The old one stops working.
create or replace function public.staff_new_bus_key(p_bus_id bigint) returns text
language plpgsql security definer set search_path = '' as $$
declare new_key text := encode(extensions.gen_random_bytes(16), 'hex');
begin
  perform public.staff_only();
  insert into public.bus_keys (bus_id, key_hash) values (p_bus_id, sha256(convert_to(new_key, 'UTF8')))
    on conflict (bus_id) do update set key_hash = excluded.key_hash;
  return new_key;
end $$;

-- Saves a route with all its stops, in driving order. Each stop: {id or null, name, lat, lng, time}
create or replace function public.staff_save_route(p_id bigint, p_name text, p_bus_id bigint, p_time_zone text, p_is_sample boolean, p_stops jsonb)
returns bigint language plpgsql security definer set search_path = '' as $$
declare
  this_route bigint := p_id;
  item jsonb;
  place int := 0;
  before time;
begin
  perform public.staff_only();
  if trim(coalesce(p_name, '')) = '' then raise exception 'Give the route a name' using errcode = '22023'; end if;
  if jsonb_array_length(p_stops) < 2 then raise exception 'A route needs at least 2 stops' using errcode = '22023'; end if;
  if jsonb_array_length(p_stops) > 100 then raise exception 'A route can have up to 100 stops' using errcode = '22023'; end if;
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = p_time_zone) then
    raise exception 'Choose a time zone from the list' using errcode = '22023';
  end if;
  if this_route is null then
    insert into public.routes (name, bus_id, time_zone, is_sample) values (trim(p_name), p_bus_id, p_time_zone, p_is_sample) returning id into this_route;
  else
    update public.routes set name = trim(p_name), bus_id = p_bus_id, time_zone = p_time_zone, is_sample = p_is_sample where id = this_route;
  end if;
  -- Stops taken off the route, unless a student still uses one
  if exists (select 1 from public.stops s join public.students st on st.stop_id = s.id where s.route_id = this_route
      and s.id not in (select (x ->> 'id')::bigint from jsonb_array_elements(p_stops) x where x ->> 'id' is not null)) then
    raise exception 'A student still uses a stop you removed. Move them to another stop first' using errcode = '22023';
  end if;
  delete from public.stops s where s.route_id = this_route
    and s.id not in (select (x ->> 'id')::bigint from jsonb_array_elements(p_stops) x where x ->> 'id' is not null);
  update public.stops set stop_order = stop_order + 1000 where route_id = this_route; -- makes room to change the order
  for item in select * from jsonb_array_elements(p_stops) loop
    place := place + 1;
    if trim(coalesce(item ->> 'name', '')) = '' then raise exception 'Stop % needs a name', place using errcode = '22023'; end if;
    if (item ->> 'time')::time <= before then raise exception 'Stop % must be later than the stop before it', place using errcode = '22023'; end if;
    before := (item ->> 'time')::time;
    if item ->> 'id' is null then
      insert into public.stops (route_id, stop_order, name, lat, lng, scheduled_time)
        values (this_route, place, trim(item ->> 'name'), (item ->> 'lat')::double precision, (item ->> 'lng')::double precision, before);
    else
      update public.stops set stop_order = place, name = trim(item ->> 'name'), lat = (item ->> 'lat')::double precision,
        lng = (item ->> 'lng')::double precision, scheduled_time = before where id = (item ->> 'id')::bigint and route_id = this_route;
    end if;
  end loop;
  update public.trips set ended_at = now() where route_id = this_route and ended_at is null and bus_id is distinct from public.bus_today(this_route);
  return this_route;
exception
  when unique_violation then raise exception 'Another route already has that name' using errcode = '22023';
  when check_violation then raise exception 'A map position is not a real place. Use latitude, longitude' using errcode = '22023';
end $$;

create or replace function public.staff_delete_route(p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  if exists (select 1 from public.students st join public.stops s on s.id = st.stop_id where s.route_id = p_id) then
    raise exception 'Students still use this route. Move or remove them first' using errcode = '22023';
  end if;
  delete from public.routes where id = p_id;
end $$;

-- Which bus drives a route today
create or replace function public.staff_swap_bus(p_route_id bigint, p_bus_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  if p_bus_id is not distinct from (select bus_id from public.routes where id = p_route_id) then
    delete from public.swaps where route_id = p_route_id and day = public.route_day(p_route_id);
  else
    insert into public.swaps (route_id, day, bus_id) values (p_route_id, public.route_day(p_route_id), p_bus_id)
      on conflict (route_id, day) do update set bus_id = excluded.bus_id;
  end if;
  update public.trips set ended_at = now() where route_id = p_route_id and ended_at is null and bus_id is distinct from p_bus_id;
end $$;

create or replace function public.staff_set_cancelled(p_route_id bigint, p_cancelled boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  if p_cancelled then
    insert into public.cancellations (route_id, day) values (p_route_id, public.route_day(p_route_id)) on conflict do nothing;
  else
    delete from public.cancellations where route_id = p_route_id and day = public.route_day(p_route_id);
  end if;
end $$;

create or replace function public.staff_save_student(p_id bigint, p_name text, p_stop_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  if length(trim(coalesce(p_name, ''))) not between 1 and 80 then raise exception 'Give the student a name' using errcode = '22023'; end if;
  if p_id is null then insert into public.students (name, stop_id) values (trim(p_name), p_stop_id);
  else update public.students set name = trim(p_name), stop_id = p_stop_id where id = p_id; end if;
end $$;

-- Removes the student, their passkeys and everyone's access to them
create or replace function public.staff_delete_student(p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  delete from public.students where id = p_id;
end $$;

create or replace function public.staff_make_passkey(p_role text, p_student_id bigint) returns text
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  return public.make_passkey(p_role, p_student_id);
end $$;

create or replace function public.staff_cancel_passkey(p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  update public.passkeys set cancelled_at = now() where id = p_id and used_at is null and cancelled_at is null;
end $$;

create or replace function public.staff_remove_access(p_user_id uuid, p_student_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  delete from public.members where user_id = p_user_id and student_id = p_student_id;
end $$;

create or replace function public.staff_remove_staff(p_user_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.staff_only();
  if p_user_id = auth.uid() then raise exception 'You can’t remove yourself. Ask another staff member' using errcode = '22023'; end if;
  delete from public.staff where user_id = p_user_id;
end $$;

-- The staff page cancels routes now, so the bus key no longer needs to
drop function if exists public.set_cancelled(text, bigint, boolean);

-- Signed-in people may call these. Each one checks for staff itself.
do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace and (p.proname like 'staff\_%' or p.proname = 'my_bus') loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
revoke execute on function public.staff_only() from authenticated;
revoke execute on function public.my_board() from authenticated;

select 'Step 6 is ready' as result;
