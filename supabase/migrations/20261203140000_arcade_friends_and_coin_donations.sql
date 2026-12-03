-- Blitzed Arcade friends, game invites, presence and safe coin donations
alter table public.profiles add column if not exists last_seen_at timestamptz;

create table if not exists public.arcade_friend_requests (
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references auth.users(id) on delete cascade,
  receiver_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted','declined','cancelled')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint arcade_friend_requests_not_self check (sender_id <> receiver_id),
  constraint arcade_friend_requests_pair_key unique (sender_id, receiver_id)
);
create index if not exists arcade_friend_requests_receiver_status_idx on public.arcade_friend_requests(receiver_id,status,created_at desc);
create index if not exists arcade_friend_requests_sender_status_idx on public.arcade_friend_requests(sender_id,status,created_at desc);

create table if not exists public.arcade_friendships (
  user_low uuid not null references auth.users(id) on delete cascade,
  user_high uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  constraint arcade_friendships_pkey primary key (user_low,user_high),
  constraint arcade_friendships_ordered check (user_low < user_high)
);

create table if not exists public.arcade_user_blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  constraint arcade_user_blocks_pkey primary key (blocker_id,blocked_id),
  constraint arcade_user_blocks_not_self check (blocker_id <> blocked_id)
);

create table if not exists public.arcade_friend_invites (
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references auth.users(id) on delete cascade,
  receiver_id uuid not null references auth.users(id) on delete cascade,
  game_id text not null check (game_id ~ '^[a-zA-Z0-9_-]{1,48}$'),
  status text not null default 'pending' check (status in ('pending','accepted','declined')),
  created_at timestamptz not null default now(),
  constraint arcade_friend_invites_not_self check (sender_id <> receiver_id)
);
create index if not exists arcade_friend_invites_receiver_status_idx on public.arcade_friend_invites(receiver_id,status,created_at desc);

alter table public.arcade_friend_requests enable row level security;
alter table public.arcade_friendships enable row level security;
alter table public.arcade_user_blocks enable row level security;
alter table public.arcade_friend_invites enable row level security;
revoke all on public.arcade_friend_requests, public.arcade_friendships, public.arcade_user_blocks, public.arcade_friend_invites from anon, authenticated;
grant all on public.arcade_friend_requests, public.arcade_friendships, public.arcade_user_blocks, public.arcade_friend_invites to service_role;

create or replace function public.transfer_arcade_coins_to_friend(
  p_sender_id uuid, p_receiver_id uuid, p_amount bigint, p_request_id uuid
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sender_balance bigint;
  v_receiver_balance bigint;
  v_low uuid;
  v_high uuid;
begin
  if p_sender_id is null or p_receiver_id is null or p_sender_id = p_receiver_id
     or p_amount is null or p_amount < 1 or p_amount > 1000000 or p_request_id is null then
    return jsonb_build_object('success',false,'error','Invalid donation request');
  end if;
  v_low := least(p_sender_id,p_receiver_id);
  v_high := greatest(p_sender_id,p_receiver_id);
  if not exists(select 1 from public.arcade_friendships f where f.user_low=v_low and f.user_high=v_high) then
    return jsonb_build_object('success',false,'error','You can donate only to an accepted friend');
  end if;
  if exists(select 1 from public.arcade_wallet_transactions t where t.user_id=p_sender_id and t.request_id=p_request_id) then
    select w.balance into v_sender_balance from public.arcade_wallets w where w.user_id=p_sender_id;
    select w.balance into v_receiver_balance from public.arcade_wallets w where w.user_id=p_receiver_id;
    return jsonb_build_object('success',true,'duplicate',true,'sender_balance',v_sender_balance,'receiver_balance',v_receiver_balance);
  end if;
  perform 1 from public.arcade_wallets w where w.user_id in (v_low,v_high) order by w.user_id for update;
  select w.balance into v_sender_balance from public.arcade_wallets w where w.user_id=p_sender_id;
  select w.balance into v_receiver_balance from public.arcade_wallets w where w.user_id=p_receiver_id;
  if v_sender_balance is null or v_receiver_balance is null then
    return jsonb_build_object('success',false,'error','A wallet is not ready yet');
  end if;
  if v_sender_balance < p_amount then
    return jsonb_build_object('success',false,'error','Not enough coins for this donation');
  end if;
  update public.arcade_wallets set balance=balance-p_amount, updated_at=now() where user_id=p_sender_id returning balance into v_sender_balance;
  update public.arcade_wallets set balance=balance+p_amount, updated_at=now() where user_id=p_receiver_id returning balance into v_receiver_balance;
  update public.profiles set coins=v_sender_balance, updated_at=now() where id=p_sender_id;
  update public.profiles set coins=v_receiver_balance, updated_at=now() where id=p_receiver_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_sender_id,p_request_id,-p_amount,'Coin donation sent','friend_donation');
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_receiver_id,p_request_id,p_amount,'Coin donation received','friend_donation');
  return jsonb_build_object('success',true,'amount',p_amount,'sender_balance',v_sender_balance,'receiver_balance',v_receiver_balance);
end;
$$;

revoke all on function public.transfer_arcade_coins_to_friend(uuid,uuid,bigint,uuid) from public, anon, authenticated;
grant execute on function public.transfer_arcade_coins_to_friend(uuid,uuid,bigint,uuid) to service_role;
