-- Run once in Supabase: SQL Editor > New query > paste > Run
create table public.waitlist (
  id bigint generated always as identity primary key,
  email text not null unique
    check (email = lower(email) and length(email) <= 254 and email ~ '^[^@\s]+@[^@\s]+$'),
  created_at timestamptz not null default now()
);

-- Visitors may add an email. They can't read, change or delete any.
alter table public.waitlist enable row level security;
revoke all on public.waitlist from anon, authenticated;
grant insert (email) on public.waitlist to anon;
create policy "Anyone can join the waitlist"
  on public.waitlist for insert to anon with check (true);
