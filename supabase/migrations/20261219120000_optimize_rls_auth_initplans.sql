-- Improve RLS policy planning by evaluating auth.uid() once per statement.
-- This preserves the existing policy roles, commands, and access conditions.
-- No tables, data, or RLS enablement settings are changed.

drop policy if exists "Users manage their own AI conversations" on public.ai_conversations;
create policy "Users manage their own AI conversations"
on public.ai_conversations
as permissive
for all
to public
using (user_id = (select auth.uid()))
with check (user_id = (select auth.uid()));

drop policy if exists "Users manage their own AI messages" on public.ai_messages;
create policy "Users manage their own AI messages"
on public.ai_messages
as permissive
for all
to public
using (
  user_id = (select auth.uid())
  and exists (
    select 1
    from public.ai_conversations c
    where c.id = ai_messages.conversation_id
      and c.user_id = (select auth.uid())
  )
)
with check (
  user_id = (select auth.uid())
  and exists (
    select 1
    from public.ai_conversations c
    where c.id = ai_messages.conversation_id
      and c.user_id = (select auth.uid())
  )
);

drop policy if exists "friends can receive call signals" on public.arcade_call_signals;
create policy "friends can receive call signals"
on public.arcade_call_signals
as permissive
for select
to authenticated
using (
  recipient_id = (select auth.uid())
  and exists (
    select 1
    from public.arcade_friendships f
    where f.user_low = least(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
      and f.user_high = greatest(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
  )
  and not exists (
    select 1
    from public.arcade_user_blocks b
    where (b.blocker_id = arcade_call_signals.sender_id and b.blocked_id = arcade_call_signals.recipient_id)
       or (b.blocker_id = arcade_call_signals.recipient_id and b.blocked_id = arcade_call_signals.sender_id)
  )
);

drop policy if exists "friends can send call signals" on public.arcade_call_signals;
create policy "friends can send call signals"
on public.arcade_call_signals
as permissive
for insert
to authenticated
with check (
  sender_id = (select auth.uid())
  and exists (
    select 1
    from public.arcade_friendships f
    where f.user_low = least(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
      and f.user_high = greatest(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
  )
  and not exists (
    select 1
    from public.arcade_user_blocks b
    where (b.blocker_id = arcade_call_signals.sender_id and b.blocked_id = arcade_call_signals.recipient_id)
       or (b.blocker_id = arcade_call_signals.recipient_id and b.blocked_id = arcade_call_signals.sender_id)
  )
);

drop policy if exists "friends can read their chat messages" on public.arcade_chat_messages;
create policy "friends can read their chat messages"
on public.arcade_chat_messages
as permissive
for select
to authenticated
using (
  ((sender_id = (select auth.uid())) or (recipient_id = (select auth.uid())))
  and exists (
    select 1
    from public.arcade_friendships f
    where f.user_low = least(arcade_chat_messages.sender_id, arcade_chat_messages.recipient_id)
      and f.user_high = greatest(arcade_chat_messages.sender_id, arcade_chat_messages.recipient_id)
  )
  and not exists (
    select 1
    from public.arcade_user_blocks b
    where (b.blocker_id = arcade_chat_messages.sender_id and b.blocked_id = arcade_chat_messages.recipient_id)
       or (b.blocker_id = arcade_chat_messages.recipient_id and b.blocked_id = arcade_chat_messages.sender_id)
  )
);

drop policy if exists "chat participants can read friendship rows" on public.arcade_friendships;
create policy "chat participants can read friendship rows"
on public.arcade_friendships
as permissive
for select
to authenticated
using (
  (select auth.uid()) = user_low
  or (select auth.uid()) = user_high
);

drop policy if exists "chat participants can read relevant blocks" on public.arcade_user_blocks;
create policy "chat participants can read relevant blocks"
on public.arcade_user_blocks
as permissive
for select
to authenticated
using (
  (select auth.uid()) = blocker_id
  or (select auth.uid()) = blocked_id
);

drop policy if exists "Players can read their own profile" on public.profiles;
create policy "Players can read their own profile"
on public.profiles
as permissive
for select
to authenticated
using ((select auth.uid()) = id);
