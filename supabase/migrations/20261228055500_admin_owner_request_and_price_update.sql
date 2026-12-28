-- Raise Admin Owner permanent pricing to 5 trillion coins and remove the
-- arbitrary 1-trillion cap from Owner-approved coin requests.
alter table public.arcade_admin_coin_requests
  drop constraint if exists arcade_admin_coin_requests_amount_check;
alter table public.arcade_admin_coin_requests
  add constraint arcade_admin_coin_requests_amount_check
  check (amount > 0 and amount <= 9007199254740991);

create or replace function public.purchase_arcade_admin_tier_once(
  p_user_id uuid,
  p_tier text,
  p_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_price bigint;
  v_rank integer;
  v_current_tier text;
  v_current_rank integer := 0;
  v_current_billing text;
  v_current_status text;
  v_amount_due bigint;
  v_balance bigint;
  v_existing public.arcade_admin_tier_purchases%rowtype;
begin
  if p_user_id is null or p_request_id is null or p_tier is null
     or p_tier not in ('lite','pro','ultimate','admin_owner') then
    return jsonb_build_object('success',false,'error','Invalid one-time admin purchase');
  end if;

  v_price := case p_tier
    when 'lite' then 1990000000
    when 'pro' then 4990000000
    when 'ultimate' then 9990000000
    else 5000000000000
  end;
  v_rank := case p_tier when 'lite' then 1 when 'pro' then 2 when 'ultimate' then 3 else 4 end;

  if exists(select 1 from private.arcade_admins a where a.user_id=p_user_id) then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'is_owner',true,'tier','ultimate','balance',coalesce(v_balance,0),'amount_spent',0);
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,921));
  select * into v_existing
    from public.arcade_admin_tier_purchases
    where user_id=p_user_id and request_id=p_request_id;
  if found then
    select tier,status,billing_type into v_current_tier,v_current_status,v_current_billing
      from public.arcade_admin_tiers where user_id=p_user_id;
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'already_processed',true,'tier',v_current_tier,
      'status',v_current_status,'billing_type',v_current_billing,
      'amount_spent',v_existing.amount_spent,'balance',coalesce(v_balance,0));
  end if;

  select tier,status,billing_type into v_current_tier,v_current_status,v_current_billing
    from public.arcade_admin_tiers where user_id=p_user_id for update;
  v_current_rank := case v_current_tier
    when 'lite' then 1 when 'pro' then 2 when 'ultimate' then 3 when 'admin_owner' then 4 else 0
  end;

  if v_current_status='active' and v_current_billing='one_time' and v_current_rank>=v_rank then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'already_owned',true,'tier',v_current_tier,
      'status','active','billing_type','one_time','amount_spent',0,'balance',coalesce(v_balance,0));
  end if;

  v_amount_due := case
    when v_current_status='active' and v_current_billing='one_time'
    then v_price - case v_current_tier
      when 'lite' then 1990000000
      when 'pro' then 4990000000
      when 'ultimate' then 9990000000
      when 'admin_owner' then 5000000000000
      else 0
    end
    else v_price
  end;
  if v_amount_due <= 0 then
    return jsonb_build_object('success',false,'error','Invalid upgrade amount');
  end if;

  insert into public.arcade_wallets(user_id,balance)
    values(p_user_id,0) on conflict(user_id) do nothing;
  update public.arcade_wallets
    set balance=balance-v_amount_due,updated_at=now()
    where user_id=p_user_id and balance>=v_amount_due
    returning balance into v_balance;
  if v_balance is null then
    return jsonb_build_object('success',false,'error','Insufficient coins for this one-time purchase','required',v_amount_due);
  end if;

  update public.profiles set coins=v_balance,updated_at=now() where id=p_user_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_user_id,p_request_id,-v_amount_due,'One-time Admin purchase: '||initcap(p_tier),'admin_tier_once_'||p_tier);
  insert into public.arcade_admin_tier_purchases(user_id,request_id,tier,amount_spent)
    values(p_user_id,p_request_id,p_tier,v_amount_due);
  insert into public.arcade_admin_tiers(user_id,tier,status,acquired_at,updated_at,next_billing_at,last_billed_at,expired_at,billing_type)
    values(p_user_id,p_tier,'active',now(),now(),null,null,null,'one_time')
  on conflict(user_id) do update set tier=excluded.tier,status='active',updated_at=now(),
    next_billing_at=null,last_billed_at=null,expired_at=null,billing_type='one_time';

  return jsonb_build_object('success',true,'tier',p_tier,'status','active','billing_type','one_time',
    'amount_spent',v_amount_due,'next_billing_at',null,'balance',v_balance);
end;
$$;

-- Enforce the same safe-integer wallet ceiling when the true Owner approves a request.
create or replace function public.decide_arcade_admin_coin_request(
  p_request_id uuid,
  p_owner_id uuid,
  p_decision text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  r public.arcade_admin_coin_requests%rowtype;
  v_balance bigint;
  v_delta bigint;
begin
  if p_decision not in ('approve','deny') then
    raise exception 'Invalid decision';
  end if;
  if not exists(select 1 from private.arcade_admins a where a.user_id=p_owner_id) then
    raise exception 'Only the true owner can decide coin requests';
  end if;

  select * into r from public.arcade_admin_coin_requests where id=p_request_id for update;
  if not found or r.status <> 'pending' then
    raise exception 'This request is no longer pending';
  end if;

  if p_decision='deny' then
    update public.arcade_admin_coin_requests
      set status='denied',decided_by=p_owner_id,decided_at=now()
      where id=r.id;
    return jsonb_build_object('success',true,'status','denied');
  end if;

  insert into public.arcade_wallets(user_id,balance)
    values(r.target_user_id,0) on conflict(user_id) do nothing;
  v_delta := case when r.direction='add' then r.amount else -r.amount end;
  update public.arcade_wallets
    set balance=(balance::numeric+v_delta::numeric)::bigint,updated_at=now()
    where user_id=r.target_user_id
      and balance::numeric+v_delta::numeric between 0 and 9007199254740991
    returning balance into v_balance;
  if v_balance is null then
    raise exception 'This change would make the wallet negative or exceed the supported wallet limit';
  end if;

  update public.profiles set coins=v_balance,updated_at=now() where id=r.target_user_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(r.target_user_id,r.id,v_delta,'Owner-approved Admin Owner request: '||r.reason,'admin_owner_request_'||r.direction);
  update public.arcade_admin_coin_requests
    set status='approved',decided_by=p_owner_id,decided_at=now()
    where id=r.id;
  return jsonb_build_object('success',true,'status','approved','balance',v_balance);
end;
$$;

revoke all on function public.purchase_arcade_admin_tier_once(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.purchase_arcade_admin_tier_once(uuid,text,uuid) to service_role;
revoke all on function public.decide_arcade_admin_coin_request(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.decide_arcade_admin_coin_request(uuid,uuid,text) to service_role;
