-- Move the chat restriction helper out of the exposed public schema.
-- Authenticated users may execute it only to check their own ability to send chat messages.
drop policy if exists "players can message accepted friends" on public.arcade_chat_messages;

create schema if not exists arcade_internal;
revoke all on schema arcade_internal from public, anon;
grant usage on schema arcade_internal to authenticated;

create or replace function arcade_internal.chat_can_send(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (select auth.uid()) is not null
    and (select auth.uid()) = p_user_id
    and not exists (
      select 1
      from public.arcade_moderation_actions a
      where a.user_id = p_user_id
        and a.action_type in ('mute','ban')
        and a.revoked_at is null
        and (a.expires_at is null or a.expires_at > now())
    );
$$;
revoke all on function arcade_internal.chat_can_send(uuid) from public, anon;
grant execute on function arcade_internal.chat_can_send(uuid) to authenticated;
drop function if exists public.arcade_chat_can_send(uuid);

create policy "players can message accepted friends"
on public.arcade_chat_messages for insert to authenticated
with check (
  sender_id = (select auth.uid())
  and (select arcade_internal.chat_can_send((select auth.uid())))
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