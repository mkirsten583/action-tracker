-- Action Tracker: run once in Supabase > SQL Editor (safe to run again).
-- Use the same Supabase project and the same sign-in user as the Exercise Tool ("Browser Tools").
-- Each signed-in user can only see and change their own rows and their own files.

-- The actions themselves: one row per user and document ("main"). `data` is the whole tracker
-- ({schema, savedAt, actions:[...]}); `rev` goes up on every save so two devices cannot
-- silently overwrite each other.
create table if not exists public.action_docs (
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  key         text not null,
  data        jsonb not null,
  rev         integer not null default 1,
  updated_at  timestamptz not null default now(),
  primary key (user_id, key)
);

alter table public.action_docs enable row level security;
drop policy if exists "own actions" on public.action_docs;
create policy "own actions" on public.action_docs
  for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

revoke all on public.action_docs from anon;
grant select, insert, update, delete on public.action_docs to authenticated;

-- A safety net inside the database: the first version of each day is kept for 30 days, so a bad
-- save can be rolled back even without a backup. Read-only for the user; written only by the trigger.
create table if not exists public.action_history (
  user_id   uuid not null references auth.users(id) on delete cascade,
  key       text not null,
  day       date not null,
  rev       integer not null,
  data      jsonb not null,
  saved_at  timestamptz not null default now(),
  primary key (user_id, key, day)
);

alter table public.action_history enable row level security;
drop policy if exists "own action history" on public.action_history;
create policy "own action history" on public.action_history
  for select to authenticated
  using (user_id = (select auth.uid()));

revoke all on public.action_history from anon;
revoke all on public.action_history from authenticated;
grant select on public.action_history to authenticated;

create or replace function public.keep_action_history() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.action_history (user_id, key, day, rev, data)
  values (old.user_id, old.key, (now() at time zone 'Australia/Brisbane')::date, old.rev, old.data)
  on conflict (user_id, key, day) do nothing;
  delete from public.action_history
   where user_id = old.user_id and key = old.key
     and day < (now() at time zone 'Australia/Brisbane')::date - 30;
  return new;
end $$;

drop trigger if exists action_docs_history on public.action_docs;
create trigger action_docs_history before update on public.action_docs
  for each row execute function public.keep_action_history();

-- Attachments listed one per row, for the Windows backup script.
create or replace view public.action_file_records with (security_invoker = true) as
  select d.user_id, f.value as files
  from public.action_docs d
  cross join lateral jsonb_array_elements(case when jsonb_typeof(d.data -> 'actions') = 'array' then d.data -> 'actions' else '[]'::jsonb end) as a(value)
  cross join lateral jsonb_array_elements(case when jsonb_typeof(a.value -> 'attachments') = 'array' then a.value -> 'attachments' else '[]'::jsonb end) as f(value)
  where d.key = 'main' and f.value ->> 'sb' = 'true';

revoke all on public.action_file_records from anon;
grant select on public.action_file_records to authenticated;

-- File storage: a private bucket for files and screenshots attached to actions.
insert into storage.buckets (id, name, public, file_size_limit)
values ('action-files', 'action-files', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists "own action files: read" on storage.objects;
create policy "own action files: read" on storage.objects for select to authenticated
  using (bucket_id = 'action-files' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists "own action files: add" on storage.objects;
create policy "own action files: add" on storage.objects for insert to authenticated
  with check (bucket_id = 'action-files' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists "own action files: replace" on storage.objects;
create policy "own action files: replace" on storage.objects for update to authenticated
  using (bucket_id = 'action-files' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'action-files' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists "own action files: delete" on storage.objects;
create policy "own action files: delete" on storage.objects for delete to authenticated
  using (bucket_id = 'action-files' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- To roll the tracker back to the start of an earlier day (run by hand in the SQL Editor):
--   select day, rev, jsonb_array_length(data -> 'actions') as actions from public.action_history order by day desc;
--   update public.action_docs set data = (select data from public.action_history where day = '2026-12-04' and key = 'main'),
--          rev = rev + 1 where key = 'main';
