-- Step 6, part A: passkeys, accounts and access limits.
-- Run in Supabase after step 5: SQL Editor > New query > paste > Run.
-- It shows new passkeys at the end. Running it again makes new ones and cancels its old unused ones.
-- If you ever run an older step again, run this one again afterwards: it closes public access.
create extension if not exists pgcrypto with schema extensions;

-- ---------- Tables ----------
-- Only a name and a stop. No home address.
create table if not exists public.students (
  id bigint generated always as identity primary key,
  name text not null check (length(name) between 1 and 80),
  stop_id bigint not null references public.stops (id)
);
create table if not exists public.passkeys (
  id bigint generated always as identity primary key,
  role text not null check (role in ('student', 'guardian', 'staff')),
  student_id bigint references public.students (id) on delete cascade,
  code_hash bytea not null unique, -- scrambled, so nobody can read a passkey here
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz,
  cancelled_at timestamptz,
  from_setup boolean not null default false,
  check ((role = 'staff') = (student_id is null))
);
-- Which accounts may see which student's bus
create table if not exists public.members (
  user_id uuid not null references auth.users (id) on delete cascade,
  student_id bigint not null references public.students (id) on delete cascade,
  role text not null check (role in ('student', 'guardian')),
  joined_at timestamptz not null default now(),
  primary key (user_id, student_id)
);
create table if not exists public.staff (
  user_id uuid primary key references auth.users (id) on delete cascade,
  joined_at timestamptz not null default now()
);
create table if not exists public.passkey_tries (
  user_id uuid not null references auth.users (id) on delete cascade,
  tried_at timestamptz not null default now()
);
create index if not exists passkey_tries_user on public.passkey_tries (user_id, tried_at);

-- ---------- Close everything, then open only what's needed ----------
alter table public.students enable row level security;
alter table public.passkeys enable row level security;
alter table public.members enable row level security;
alter table public.staff enable row level security;
alter table public.passkey_tries enable row level security;
revoke all on public.students, public.passkeys, public.members, public.staff, public.passkey_tries,
  public.buses, public.routes, public.stops, public.trips, public.locations, public.arrivals, public.predictions,
  public.cancellations, public.bus_keys,
  public.prediction_results, public.arrival_board, public.accuracy, public.student_board from anon, authenticated;

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.staff where user_id = (select auth.uid()))
$$;
revoke execute on function public.is_staff() from public, anon;
grant execute on function public.is_staff() to authenticated;

-- Staff can look at the bus tables. Families never read a table directly: they only get my_board() below.
do $$
declare t text;
begin
  foreach t in array array['buses', 'routes', 'stops', 'trips', 'locations', 'arrivals', 'predictions', 'cancellations'] loop
    execute format('drop policy if exists "Staff can look" on public.%I', t);
    execute format('create policy "Staff can look" on public.%I for select to authenticated using ((select public.is_staff()))', t);
    execute format('grant select on public.%I to authenticated', t);
  end loop;
end $$;
grant select on public.prediction_results, public.arrival_board, public.accuracy, public.student_board to authenticated;
drop policy if exists "See the sample route" on public.routes;
drop policy if exists "See sample stops" on public.stops;
drop policy if exists "See the sample bus" on public.buses;
drop policy if exists "See sample trips" on public.trips;
drop policy if exists "See sample locations" on public.locations;
drop policy if exists "See sample arrivals" on public.arrivals;
drop policy if exists "See sample predictions" on public.predictions;
drop policy if exists "See sample cancellations" on public.cancellations;

-- ---------- Passkeys ----------
-- Makes a passkey like K7QM-2XRD-9HFT. No 0, O, 1 or I, because they look alike.
create or replace function public.make_passkey(p_role text, p_student_id bigint, p_from_setup boolean default false) returns text
language plpgsql security definer set search_path = '' as $$
declare
  letters constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  bytes bytea := extensions.gen_random_bytes(12);
  code text := '';
begin
  for i in 0..11 loop code := code || substr(letters, get_byte(bytes, i) % 32 + 1, 1); end loop;
  insert into public.passkeys (role, student_id, code_hash, expires_at, from_setup)
    values (p_role, p_student_id, sha256(convert_to(code, 'UTF8')), now() + interval '14 days', p_from_setup);
  return substr(code, 1, 4) || '-' || substr(code, 5, 4) || '-' || substr(code, 9, 4);
end $$;
revoke execute on function public.make_passkey(text, bigint, boolean) from public, anon, authenticated;

-- A signed-in person uses a passkey. Answers: ok, wrong, used, expired or blocked.
create or replace function public.redeem_passkey(p_code text) returns text
language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  found_key public.passkeys;
begin
  if me is null then raise exception 'Sign in first' using errcode = '28000'; end if;
  perform pg_advisory_xact_lock(hashtextextended(me::text, 0)); -- one try at a time
  if (select count(*) from public.passkey_tries where user_id = me and tried_at > now() - interval '15 minutes') >= 5 then
    return 'blocked';
  end if;
  select * into found_key from public.passkeys
    where code_hash = sha256(convert_to(regexp_replace(upper(p_code), '[^A-Z0-9]', '', 'g'), 'UTF8')) for update;
  if found_key.id is null or found_key.used_at is not null or found_key.cancelled_at is not null or found_key.expires_at < now() then
    insert into public.passkey_tries (user_id) values (me);
    return case when found_key.id is null or found_key.cancelled_at is not null then 'wrong'
      when found_key.used_at is not null then 'used' else 'expired' end;
  end if;
  update public.passkeys set used_at = now() where id = found_key.id;
  if found_key.role = 'staff' then
    insert into public.staff (user_id) values (me) on conflict do nothing;
  else
    insert into public.members (user_id, student_id, role) values (me, found_key.student_id, found_key.role) on conflict do nothing;
  end if;
  delete from public.passkey_tries where user_id = me;
  return 'ok';
end $$;
revoke execute on function public.redeem_passkey(text) from public, anon;
grant execute on function public.redeem_passkey(text) to authenticated;

-- Everything a family may see: the stop of each student linked to their account, and nothing else
create or replace function public.my_board()
returns table (student_id bigint, student text, stop text, route text, is_sample boolean, scheduled_time time, starts_at time,
  cancelled boolean, started_at timestamptz, ended_at timestamptz, arrived_at timestamptz, located_at timestamptz,
  on_route boolean, arrives_at timestamptz, server_time timestamptz)
language sql stable security definer set search_path = '' as $$
  select st.id, st.name, b.stop, b.route, r.is_sample, b.scheduled_time, b.starts_at,
    b.cancelled, b.started_at, b.ended_at, b.arrived_at, b.located_at, b.on_route, b.arrives_at, b.server_time
  from public.members m
  join public.students st on st.id = m.student_id
  join public.stops s on s.id = st.stop_id
  join public.routes r on r.id = s.route_id
  join public.student_board b on b.stop_id = st.stop_id
  where m.user_id = (select auth.uid())
  order by st.name, st.id
$$;
revoke execute on function public.my_board() from public, anon;
grant execute on function public.my_board() to authenticated;

-- ---------- Made-up data for testing ----------
insert into public.buses (name) values ('Sample bus 14') on conflict do nothing;
insert into public.routes (name, bus_id, time_zone, is_sample)
  select 'Sample route B', id, 'America/New_York', true from public.buses where name = 'Sample bus 14' on conflict do nothing;
insert into public.stops (route_id, stop_order, name, lat, lng, scheduled_time)
  select r.id, s.* from public.routes r, (values
    (1, 'Cedar Court',   40.0900, -82.9600, time '07:30'),
    (2, 'Lake View',     40.0760, -82.9750, time '07:38'),
    (3, 'Sample School', 40.0480, -83.0080, time '07:55')
  ) as s (stop_order, name, lat, lng, scheduled_time)
  where r.name = 'Sample route B' on conflict do nothing;
insert into public.students (name, stop_id)
  select x.student, s.id from (values ('Sam Sample', 'Sample route A', 'Hill Lane'), ('Bea Sample', 'Sample route B', 'Lake View')) as x (student, route, stop)
  join public.routes r on r.name = x.route join public.stops s on s.route_id = r.id and s.name = x.stop
  where not exists (select 1 from public.students where name = x.student);

update public.passkeys set cancelled_at = now() where from_setup and used_at is null and cancelled_at is null;

-- Copy these four passkeys now. They can't be shown again.
select 'You (staff)' as who, public.make_passkey('staff', null, true) as passkey
union all select 'Sam, student on route A', public.make_passkey('student', id, true) from public.students where name = 'Sam Sample'
union all select 'Sam''s guardian', public.make_passkey('guardian', id, true) from public.students where name = 'Sam Sample'
union all select 'Bea, student on route B', public.make_passkey('student', id, true) from public.students where name = 'Bea Sample';
