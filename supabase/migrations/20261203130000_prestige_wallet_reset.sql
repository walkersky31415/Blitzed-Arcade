create or replace function public.prestige_reset_arcade_wallet(
  p_user_id uuid,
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
begin
  if p_user_id is null or p_request_id is null then
    return jsonb_build_object('success', false, 'error', 'Invalid prestige reset request');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 72));

  select * into v_existing
    from public.arcade_wallet_transactions
   where user_id = p_user_id and request_id = p_request_id
   for update;

  if found then
    if v_existing.item_id <> 'prestige_reset' then
      return jsonb_build_object('success', false, 'error', 'Request ID already used');
    end if;
    select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    return jsonb_build_object('success', true, 'already_processed', true, 'balance', coalesce(v_balance, 0));
  end if;

  insert into public.arcade_wallets(user_id, balance)
  values (p_user_id, 0)
  on conflict (user_id) do nothing;

  select balance into v_balance
    from public.arcade_wallets
   where user_id = p_user_id
   for update;

  if v_balance < 100 then
    return jsonb_build_object('success', false, 'error', 'A shared-wallet prestige reset requires at least 100 coins');
  end if;

  update public.arcade_wallets
     set balance = 100, updated_at = now()
   where user_id = p_user_id;

  update public.profiles
     set coins = 100, updated_at = now()
   where id = p_user_id;

  if v_balance <> 100 then
    insert into public.arcade_wallet_transactions(user_id, request_id, amount, reason, item_id)
    values (p_user_id, p_request_id, 100 - v_balance, 'Prestige reset', 'prestige_reset');
  end if;

  return jsonb_build_object('success', true, 'already_processed', false, 'balance', 100);
end;
$function$;

revoke all on function public.prestige_reset_arcade_wallet(uuid, uuid) from public, anon, authenticated;
grant execute on function public.prestige_reset_arcade_wallet(uuid, uuid) to service_role;
