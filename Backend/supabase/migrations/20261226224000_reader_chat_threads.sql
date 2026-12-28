create table public.reader_chat_threads (
  user_id uuid not null references auth.users(id) on delete cascade,
  id uuid not null,
  revision integer not null check (revision > 0),
  updated double precision not null,
  snapshot jsonb not null check (
    jsonb_typeof(snapshot) = 'object' and
    jsonb_typeof(snapshot->'messages') = 'array' and
    octet_length(snapshot::text) <= 4100000
  ),
  primary key (user_id, id)
);

alter table public.reader_chat_threads enable row level security;
revoke all on public.reader_chat_threads from anon, authenticated;
grant select, insert, update, delete on public.reader_chat_threads to authenticated;
create policy reader_chat_owner on public.reader_chat_threads
  for all to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);
