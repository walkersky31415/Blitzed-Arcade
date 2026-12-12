-- Align every Admin Shop coin charge with the Coin Shop's standard ~10M coins/INR rate.
-- Permanent tiers: ₹199 / ₹499 / ₹999 / ₹1,500.
-- Monthly tiers: ₹29 / ₹79 / ₹149.

create or replace function public.purchase_arcade_admin_tier_once(p_user_id uuid, p_tier text, p_request_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare
  v_price bigint; v_rank integer; v_current_tier text; v_current_rank integer := 0;
  v_current_billing text; v_current_status text; v_amount_due bigint; v_balance bigint;
  v_existing public.arcade_admin_tier_purchases%rowtype;
begin
  if p_user_id is null or p_request_id is null or p_tier is null
     or p_tier not in ('lite','pro','ultimate','admin_owner') then
    return jsonb_build_object('success',false,'error','Invalid one-time admin purchase');
  end if;
  v_price := case p_tier when 'lite' then 1990000000 when 'pro' then 19900000000
    when 'ultimate' then 9990000000 else 15000000000 end;
  v_rank := case p_tier when 'lite' then 1 when 'pro' then 2 when 'ultimate' then 3 else 4 end;
  if exists(select 1 from private.arcade_admins a where a.user_id=p_user_id) then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'is_owner',true,'tier','ultimate','balance',coalesce(v_balance,0),'amount_spent',0);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,921));
  select * into v_existing from public.arcade_admin_tier_purchases where user_id=p_user_id and request_id=p_request_id;
  if found then
    select tier,status,billing_type into v_current_tier,v_current_status,v_current_billing
      from public.arcade_admin_tiers where user_id=p_user_id;
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'already_processed',true,'tier',v_current_tier,
      'status',v_current_status,'billing_type',v_current_billing,'amount_spent',v_existing.amount_spent,'balance',coalesce(v_balance,0));
  end if;
  select tier,status,billing_type into v_current_tier,v_current_status,v_current_billing
    from public.arcade_admin_tiers where user_id=p_user_id for update;
  v_current_rank := case v_current_tier when 'lite' then 1 when 'pro' then 2 when 'ultimate' then 3 when 'admin_owner' then 4 else 0 end;
  if v_current_status='active' and v_current_billing='one_time' and v_current_rank>=v_rank then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'already_owned',true,'tier',v_current_tier,
      'status','active','billing_type','one_time','amount_spent',0,'balance',coalesce(v_balance,0));
  end if;
  v_amount_due := case when v_current_status='active' and v_current_billing='one_time'
    then v_price - case v_current_tier when 'lite' then 1990000000 when 'pro' then 19900000000
      when 'ultimate' then 9990000000 when 'admin_owner' then 15000000000 else 0 end
    else v_price end;
  if v_amount_due <= 0 then return jsonb_build_object('success',false,'error','Invalid upgrade amount'); end if;
  insert into public.arcade_wallets(user_id,balance) values(p_user_id,0) on conflict(user_id) do nothing;
  update public.arcade_wallets set balance=balance-v_amount_due,updated_at=now()
    where user_id=p_user_id and balance>=v_amount_due returning balance into v_balance;
  if v_balance is null then return jsonb_build_object('success',false,'error','Insufficient coins for this one-time purchase','required',v_amount_due); end if;
  update public.profiles set coins=v_balance,updated_at=now() where id=p_user_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_user_id,p_request_id,-v_amount_due,'One-time Admin purchase: '||initcap(p_tier),'admin_tier_once_'||p_tier);
  insert into public.arcade_admin_tier_purchases(user_id,request_id,tier,amount_spent) values(p_user_id,p_request_id,p_tier,v_amount_due);
  insert into public.arcade_admin_tiers(user_id,tier,status,acquired_at,updated_at,next_billing_at,last_billed_at,expired_at,billing_type)
    values(p_user_id,p_tier,'active',now(),now(),null,null,null,'one_time')
  on conflict(user_id) do update set tier=excluded.tier,status='active',updated_at=now(),
    next_billing_at=null,last_billed_at=null,expired_at=null,billing_type='one_time';
  return jsonb_build_object('success',true,'tier',p_tier,'status','active','billing_type','one_time',
    'amount_spent',v_amount_due,'next_billing_at',null,'balance',v_balance);
end; $$;

create or replace function public.purchase_arcade_admin_tier(
  p_user_id uuid,
  p_tier text,
  p_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_price bigint;
  v_rank integer;
  v_current_tier text;
  v_current_rank integer := 0;
  v_current_price bigint := 0;
  v_current_status text;
  v_next_billing_at timestamptz;
  v_amount_due bigint;
  v_balance bigint;
  v_existing public.arcade_admin_tier_purchases%rowtype;
begin
  if p_user_id is null or p_request_id is null or p_tier is null
     or p_tier not in ('lite','pro','ultimate') then
    return jsonb_build_object('success',false,'error','Invalid admin subscription');
  end if;

  if p_tier='lite' then v_price:=290000000; v_rank:=1;
  elsif p_tier='pro' then v_price:=790000000; v_rank:=2;
  else v_price:=1490000000; v_rank:=3;
  end if;

  if exists(select 1 from private.arcade_admins a where a.user_id=p_user_id) then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'is_owner',true,'tier','ultimate','balance',coalesce(v_balance,0),'amount_spent',0);
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,921));

  select * into v_existing
  from public.arcade_admin_tier_purchases
  where user_id=p_user_id and request_id=p_request_id;

  if found then
    if v_existing.tier<>p_tier then
      return jsonb_build_object('success',false,'error','Request ID already used');
    end if;
    select tier,status,next_billing_at
      into v_current_tier,v_current_status,v_next_billing_at
      from public.arcade_admin_tiers where user_id=p_user_id;
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object(
      'success',true,'already_processed',true,
      'tier',case when v_current_status='active' and v_next_billing_at>now() then v_current_tier else null end,
      'status',v_current_status,'next_billing_at',v_next_billing_at,
      'amount_spent',v_existing.amount_spent,'balance',coalesce(v_balance,0)
    );
  end if;

  select tier,status,next_billing_at
    into v_current_tier,v_current_status,v_next_billing_at
    from public.arcade_admin_tiers
    where user_id=p_user_id
    for update;

  if v_current_tier='lite' then v_current_rank:=1; v_current_price:=290000000;
  elsif v_current_tier='pro' then v_current_rank:=2; v_current_price:=790000000;
  elsif v_current_tier='ultimate' then v_current_rank:=3; v_current_price:=1490000000;
  end if;

  if v_current_status='active' and v_next_billing_at>now() then
    if v_current_rank>=v_rank then
      select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
      return jsonb_build_object('success',true,'already_owned',true,'tier',v_current_tier,
        'status','active','next_billing_at',v_next_billing_at,
        'monthly_fee',v_current_price,'amount_spent',0,'balance',coalesce(v_balance,0));
    end if;
    -- Upgrade costs only the monthly price difference until the existing renewal date.
    v_amount_due:=v_price-v_current_price;
  else
    -- New subscriptions and expired subscriptions pay the full first month immediately.
    v_amount_due:=v_price;
    v_next_billing_at:=now()+interval '1 month';
  end if;

  insert into public.arcade_wallets(user_id,balance)
  values(p_user_id,0) on conflict(user_id) do nothing;

  update public.arcade_wallets
     set balance=balance-v_amount_due,updated_at=now()
   where user_id=p_user_id and balance>=v_amount_due
   returning balance into v_balance;

  if v_balance is null then
    return jsonb_build_object('success',false,'error','Insufficient coins for the first monthly payment','required',v_amount_due);
  end if;

  update public.profiles set coins=v_balance,updated_at=now() where id=p_user_id;

  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
  values(p_user_id,p_request_id,-v_amount_due,
    'Admin subscription: '||initcap(p_tier),'admin_subscription_'||p_tier);

  insert into public.arcade_admin_tier_purchases(user_id,request_id,tier,amount_spent)
  values(p_user_id,p_request_id,p_tier,v_amount_due);

  insert into public.arcade_admin_tiers(user_id,tier,status,acquired_at,updated_at,next_billing_at,last_billed_at,expired_at)
  values(p_user_id,p_tier,'active',now(),now(),v_next_billing_at,now(),null)
  on conflict(user_id) do update
    set tier=excluded.tier,status='active',updated_at=now(),
        next_billing_at=excluded.next_billing_at,last_billed_at=now(),expired_at=null;

  return jsonb_build_object('success',true,'tier',p_tier,'status','active',
    'monthly_fee',v_price,'amount_spent',v_amount_due,
    'next_billing_at',v_next_billing_at,'balance',v_balance);
end;
$function$;

revoke all on function public.purchase_arcade_admin_tier(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.purchase_arcade_admin_tier(uuid,text,uuid) to service_role;

create or replace function private.process_arcade_admin_tier_renewals()
returns jsonb language plpgsql security definer set search_path = ''
as $function$
declare
  v_row record;
  v_fee bigint;
  v_balance bigint;
  v_request_id uuid;
  v_charged integer:=0;
  v_expired integer:=0;
  v_signals_deleted integer:=0;
begin
  for v_row in
    select user_id,tier,next_billing_at
    from public.arcade_admin_tiers
    where status='active' and billing_type='monthly' and next_billing_at<=now()
    order by next_billing_at for update skip locked
  loop
    if v_row.tier='lite' then v_fee:=290000000;
    elsif v_row.tier='pro' then v_fee:=790000000;
    else v_fee:=1490000000;
    end if;
    v_balance:=null;
    update public.arcade_wallets set balance=balance-v_fee,updated_at=now()
      where user_id=v_row.user_id and balance>=v_fee returning balance into v_balance;
    if v_balance is null then
      update public.arcade_admin_tiers set status='expired',expired_at=now(),updated_at=now()
        where user_id=v_row.user_id;
      v_expired:=v_expired+1;
    else
      update public.profiles set coins=v_balance,updated_at=now() where id=v_row.user_id;
      v_request_id:=gen_random_uuid();
      insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
        values(v_row.user_id,v_request_id,-v_fee,'Monthly renewal: Admin '||initcap(v_row.tier),'admin_tier_renewal_'||v_row.tier);
      update public.arcade_admin_tiers set next_billing_at=next_billing_at+interval '1 month',
        last_billed_at=now(),updated_at=now() where user_id=v_row.user_id;
      v_charged:=v_charged+1;
    end if;
  end loop;
  delete from public.arcade_call_signals where created_at<now()-interval '1 day';
  get diagnostics v_signals_deleted=row_count;
  return jsonb_build_object('renewed',v_charged,'expired',v_expired,'old_call_signals_deleted',v_signals_deleted);
end;
$function$;
revoke all on function private.process_arcade_admin_tier_renewals() from public,anon,authenticated;
grant execute on function private.process_arcade_admin_tier_renewals() to postgres,service_role;
