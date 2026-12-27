create table public.reader_marks (
  user_id uuid not null references auth.users(id) on delete cascade,
  id uuid not null,
  updated double precision not null,
  mark jsonb not null check (jsonb_typeof(mark) = 'object'),
  primary key (user_id, id)
);
alter table public.reader_marks enable row level security;
revoke all on public.reader_marks from anon, authenticated;
grant select, insert, update, delete on public.reader_marks to authenticated;
create policy reader_marks_owner on public.reader_marks
  for all to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

create function public.merge_reader_marks(marks jsonb)
returns void language sql security invoker set search_path = '' as $$
  insert into public.reader_marks (user_id, id, updated, mark)
  select distinct on ((item->>'id')::uuid)
    auth.uid(), (item->>'id')::uuid, (item->>'updatedAt')::double precision, item
  from jsonb_array_elements(marks) item
  order by (item->>'id')::uuid, (item->>'updatedAt')::double precision desc
  on conflict (user_id, id) do update
    set updated = excluded.updated, mark = excluded.mark
    where reader_marks.updated < excluded.updated;
$$;
revoke all on function public.merge_reader_marks(jsonb) from public, anon;
grant execute on function public.merge_reader_marks(jsonb) to authenticated;
