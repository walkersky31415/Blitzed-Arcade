-- Server-wide coin administration for one explicitly allowlisted account.
-- Authorization is stored by immutable Supabase Auth user ID, not browser flags or email claims.

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;

create table if not exists private.arcade_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table private.arcade_admins enable row level security;
revoke all on private.arcade_admins from public, anon, authenticated;
grant all on private.arcade_admins to service_role;

insert into private.arcade_admins(user_id)
values ('892a2499-828b-4822-9b98-58b774873a8d')
on conflict (user_id) do nothing;

create table if not exists private.arcade_coin_admin_audit (
  request_id uuid primary key,
  actor_user_id uuid not null references auth.users(id),
  target_user_id uuid not null references auth.users(id),
  amount bigint not null check (amount <> 0 and abs(amount) <= 1000000),
  reason text not null check (char_length(reason) between 3 and 160),
  balance_after bigint not null check (balance_after >= 0),
  created_at timestamptz not null default now()
);
alter table private.arcade_coin_admin_audit enable row level security;
revoke all on private.arcade_coin_admin_audit from public, anon, authenticated;
grant all on private.arcade_coin_admin_audit to service_role;

create or replace function public.is_arcade_coin_admin(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from private.arcade_admins a where a.user_id = p_user_id
  );
$$;
revoke all on function public.is_arcade_coin_admin(uuid) from public, anon, authenticated;
grant execute on function public.is_arcade_coin_admin(uuid) to service_role;

create or replace function public.admin_adjust_arcade_coins(
  p_actor_user_id uuid,
  p_target_user_id uuid,
  p_delta bigint,
  p_reason text,
  p_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_balance bigint;
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if p_actor_user_id is null or p_target_user_id is null or p_request_id is null then
    return jsonb_build_object('success', false, 'error', 'Missing required identifiers');
  end if;
  if not exists (select 1 from private.arcade_admins a where a.user_id = p_actor_user_id) then
    return jsonb_build_object('success', false, 'error', 'Admin permission required');
  end if;
  if p_delta is null or p_delta = 0 or abs(p_delta) > 1000000 then
    return jsonb_build_object('success', false, 'error', 'Adjustment must be between 1 and 1,000,000 coins');
  end if;
  if char_length(v_reason) < 3 or char_length(v_reason) > 160 then
    return jsonb_build_object('success', false, 'error', 'Reason must be 3 to 160 characters');
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_target_user_id) then
    return jsonb_build_object('success', false, 'error', 'Player account not found');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_request_id::text, 0));
  if exists (select 1 from private.arcade_coin_admin_audit a where a.request_id = p_request_id) then
    return jsonb_build_object('success', false, 'error', 'This adjustment request was already processed');
  end if;

  insert into public.arcade_wallets(user_id, balance)
  values (p_target_user_id, 0)
  on conflict (user_id) do nothing;

  update public.arcade_wallets
     set balance = balance + p_delta, updated_at = now()
   where user_id = p_target_user_id
     and balance + p_delta >= 0
  returning balance into v_balance;

  if v_balance is null then
    return jsonb_build_object('success', false, 'error', 'Removal exceeds the player balance');
  end if;

  update public.profiles
     set coins = v_balance, updated_at = now()
   where id = p_target_user_id;

  insert into public.arcade_wallet_transactions(user_id, request_id, amount, reason, item_id)
  values (
    p_target_user_id,
    p_request_id,
    p_delta,
    left('Admin: ' || v_reason, 80),
    'admin_adjustment'
  );

  insert into private.arcade_coin_admin_audit(
    request_id, actor_user_id, target_user_id, amount, reason, balance_after
  ) values (
    p_request_id, p_actor_user_id, p_target_user_id, p_delta, v_reason, v_balance
  );

  return jsonb_build_object('success', true, 'balance', v_balance, 'amount', p_delta);
end;
$$;
revoke all on function public.admin_adjust_arcade_coins(uuid, uuid, bigint, text, uuid) from public, anon, authenticated;
grant execute on function public.admin_adjust_arcade_coins(uuid, uuid, bigint, text, uuid) to service_role;
