create or replace function public.spend_arcade_coins(
  p_user_id uuid,
  p_amount bigint,
  p_item_id text,
  p_reason text,
  p_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_balance bigint;
  v_existing public.arcade_wallet_transactions%rowtype;
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if p_user_id is null or p_request_id is null
    or p_amount is null or p_amount < 1 or p_amount > 1000000000000
    or p_item_id is null or p_item_id !~ '^[a-z0-9_]{1,64}$'
    or char_length(v_reason) < 3 or char_length(v_reason) > 60 then
    return jsonb_build_object('success', false, 'error', 'Invalid wallet purchase request');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 72));

  select * into v_existing
    from public.arcade_wallet_transactions
   where user_id = p_user_id and request_id = p_request_id
   for update;

  if found then
    if v_existing.amount <> -p_amount or v_existing.item_id <> p_item_id
      or left(v_existing.reason, 10) <> 'Purchase: ' then
      return jsonb_build_object('success', false, 'error', 'Request ID already used');
    end if;
    select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    return jsonb_build_object(
      'success', true, 'already_processed', true,
      'amount_spent', p_amount, 'balance', coalesce(v_balance, 0)
    );
  end if;

  insert into public.arcade_wallets(user_id, balance)
  values (p_user_id, 0)
  on conflict (user_id) do nothing;

  update public.arcade_wallets
     set balance = balance - p_amount, updated_at = now()
   where user_id = p_user_id and balance >= p_amount
  returning balance into v_balance;

  if v_balance is null then
    return jsonb_build_object('success', false, 'error', 'Insufficient coins');
  end if;

  update public.profiles
     set coins = v_balance, updated_at = now()
   where id = p_user_id;

  insert into public.arcade_wallet_transactions(user_id, request_id, amount, reason, item_id)
  values (p_user_id, p_request_id, -p_amount, left('Purchase: ' || v_reason, 80), p_item_id);

  return jsonb_build_object(
    'success', true, 'already_processed', false,
    'amount_spent', p_amount, 'balance', v_balance
  );
end;
$function$;

revoke all on function public.spend_arcade_coins(uuid, bigint, text, text, uuid) from public, anon, authenticated;
grant execute on function public.spend_arcade_coins(uuid, bigint, text, text, uuid) to service_role;
