-- Remove the old one-million-coin cap from owner coin adjustments.
-- Keep exact integer handling aligned with the Arcade UI's JavaScript safe-integer wallet model.

alter table private.arcade_coin_admin_audit
  drop constraint if exists arcade_coin_admin_audit_amount_check;

alter table private.arcade_coin_admin_audit
  add constraint arcade_coin_admin_audit_amount_check
  check (
    amount <> 0
    and amount between -9007199254740991 and 9007199254740991
  );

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
  if p_delta is null or p_delta = 0 or abs(p_delta::numeric) > 9007199254740991 then
    return jsonb_build_object('success', false, 'error', 'Adjustment must be a supported whole-number coin amount');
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
     set balance = (balance::numeric + p_delta::numeric)::bigint, updated_at = now()
   where user_id = p_target_user_id
     and balance::numeric + p_delta::numeric between 0 and 9007199254740991
  returning balance into v_balance;

  if v_balance is null then
    return jsonb_build_object('success', false, 'error', 'Adjustment would make the balance negative or exceed the supported wallet limit');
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
