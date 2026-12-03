create table if not exists public.arcade_chat_messages (
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  content text not null check (char_length(content) between 1 and 1000),
  created_at timestamptz not null default now(),
  constraint arcade_chat_no_self_message check (sender_id <> recipient_id)
);
create index if not exists arcade_chat_pair_created_idx
  on public.arcade_chat_messages (sender_id, recipient_id, created_at desc);
create index if not exists arcade_chat_recipient_created_idx
  on public.arcade_chat_messages (recipient_id, created_at desc);
alter table public.arcade_chat_messages enable row level security;
drop policy if exists "friends can read their chat messages" on public.arcade_chat_messages;
create policy "friends can read their chat messages"
on public.arcade_chat_messages for select to authenticated
using (
  (sender_id = auth.uid() or recipient_id = auth.uid())
  and exists (
    select 1 from public.arcade_friendships f
    where f.user_low = least(sender_id, recipient_id)
      and f.user_high = greatest(sender_id, recipient_id)
  )
  and not exists (
    select 1 from public.arcade_user_blocks b
    where (b.blocker_id = sender_id and b.blocked_id = recipient_id)
       or (b.blocker_id = recipient_id and b.blocked_id = sender_id)
  )
);
drop policy if exists "players can message accepted friends" on public.arcade_chat_messages;
create policy "players can message accepted friends"
on public.arcade_chat_messages for insert to authenticated
with check (
  sender_id = auth.uid()
  and exists (
    select 1 from public.arcade_friendships f
    where f.user_low = least(sender_id, recipient_id)
      and f.user_high = greatest(sender_id, recipient_id)
  )
  and not exists (
    select 1 from public.arcade_user_blocks b
    where (b.blocker_id = sender_id and b.blocked_id = recipient_id)
       or (b.blocker_id = recipient_id and b.blocked_id = sender_id)
  )
);
grant select, insert on public.arcade_chat_messages to authenticated;
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'arcade_chat_messages'
  ) then
    alter publication supabase_realtime add table public.arcade_chat_messages;
  end if;
end $$;
