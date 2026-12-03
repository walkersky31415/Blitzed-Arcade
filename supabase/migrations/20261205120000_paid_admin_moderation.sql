-- Paid Admin moderation permissions for Blitzed Arcade.
-- All moderation writes are performed by the authenticated Edge Function using the service role.
-- Browser roles receive no direct table privileges; RLS is enabled as defense in depth.

create table if not exists public.arcade_moderation_actions (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  action_type text not null check (action_type in ('warning','mute','ban')),
  reason text not null check (char_length(reason) between 3 and 500),
  actor_user_id uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  expires_at timestamptz,
  revoked_at timestamptz,
  revoked_by uuid references auth.users(id),
  check (expires_at is null or expires_at > created_at)
);
create index if not exists arcade_moderation_actions_user_active_idx
  on public.arcade_moderation_actions(user_id, action_type, expires_at desc)
  where revoked_at is null;

create table if not exists public.arcade_player_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references auth.users(id) on delete cascade,
  target_id uuid not null references auth.users(id) on delete cascade,
  category text not null check (category in ('chat','harassment','cheating','impersonation','other')),
  details text not null check (char_length(details) between 5 and 1000),
  status text not null default 'open' check (status in ('open','reviewing','resolved','dismissed')),
  created_at timestamptz not null default now(),
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  check (reporter_id <> target_id)
);
create index if not exists arcade_player_reports_status_created_idx
  on public.arcade_player_reports(status, created_at desc);

create table if not exists public.arcade_moderation_audit (
  id bigint generated always as identity primary key,
  actor_user_id uuid not null references auth.users(id),
  target_user_id uuid references auth.users(id),
  action_type text not null,
  reason text,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists arcade_moderation_audit_created_idx
  on public.arcade_moderation_audit(created_at desc);

alter table public.arcade_moderation_actions enable row level security;
alter table public.arcade_player_reports enable row level security;
alter table public.arcade_moderation_audit enable row level security;
revoke all on public.arcade_moderation_actions from public, anon, authenticated;
revoke all on public.arcade_player_reports from public, anon, authenticated;
revoke all on public.arcade_moderation_audit from public, anon, authenticated;
grant all on public.arcade_moderation_actions to service_role;
grant all on public.arcade_player_reports to service_role;
grant all on public.arcade_moderation_audit to service_role;
grant usage, select on sequence public.arcade_moderation_actions_id_seq to service_role;
grant usage, select on sequence public.arcade_moderation_audit_id_seq to service_role;

-- Keep chat readable only to signed-in users; the browser can only read and send messages.
alter table public.arcade_chat_messages enable row level security;
revoke all on public.arcade_chat_messages from public, anon, authenticated;
grant select, insert on public.arcade_chat_messages to authenticated;
grant all on public.arcade_chat_messages to service_role;

-- RLS helper: only the signed-in user can ask whether their own account may chat.
create or replace function public.arcade_chat_can_send(p_user_id uuid)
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
revoke all on function public.arcade_chat_can_send(uuid) from public, anon;
grant execute on function public.arcade_chat_can_send(uuid) to authenticated;

-- Preserve friend-only chat rules while enforcing active mutes and bans in the database.
drop policy if exists "players can message accepted friends" on public.arcade_chat_messages;
create policy "players can message accepted friends"
on public.arcade_chat_messages for insert to authenticated
with check (
  sender_id = (select auth.uid())
  and (select public.arcade_chat_can_send((select auth.uid())))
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
