-- Atomic Burger Team: private to-do list. Each person sees only their own items; nobody else can, Owners included.
-- Run in Supabase SQL Editor. Safe to run more than once.

create table if not exists public.my_todos (
  id uuid primary key,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title text not null check (length(btrim(title)) between 1 and 200),
  due_date date,
  done_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists my_todos_user on public.my_todos (user_id, done_at);
alter table public.my_todos enable row level security;

drop policy if exists "own todos" on public.my_todos;
create policy "own todos" on public.my_todos for all to authenticated
  using (user_id = auth.uid() and public.is_approved())
  with check (user_id = auth.uid() and public.is_approved());

grant select, insert, update, delete on public.my_todos to authenticated;
