-- Admin Owner: permanent 5T coin tier and Owner-approved coin change requests.
alter table public.arcade_admin_tiers drop constraint if exists arcade_admin_tiers_tier_check;
alter table public.arcade_admin_tiers add constraint arcade_admin_tiers_tier_check
  check (tier = any (array['lite','pro','ultimate','admin_owner']::text[]));
alter table public.arcade_admin_tier_purchases drop constraint if exists arcade_admin_tier_purchases_tier_check;
alter table public.arcade_admin_tier_purchases add constraint arcade_admin_tier_purchases_tier_check
  check (tier = any (array['lite','pro','ultimate','admin_owner']::text[]));

create table if not exists public.arcade_admin_coin_requests (
  id uuid primary key default gen_random_uuid(),
  requester_id uuid not null references auth.users(id) on delete cascade,
  target_user_id uuid not null references auth.users(id) on delete cascade,
  direction text not null check (direction in ('add','remove')),
  amount bigint not null check (amount > 0 and amount <= 1000000000000),
  reason text not null check (char_length(reason) between 3 and 300),
  status text not null default 'pending' check (status in ('pending','approved','denied')),
  decided_by uuid references auth.users(id), decided_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists arcade_admin_coin_requests_status_created_idx
  on public.arcade_admin_coin_requests(status, created_at desc);
alter table public.arcade_admin_coin_requests enable row level security;
revoke all on public.arcade_admin_coin_requests from anon, authenticated;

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
  v_price := case p_tier when 'lite' then 2000000000 when 'pro' then 20000000000
    when 'ultimate' then 100000000000 else 5000000000000 end;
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
    then v_price - case v_current_tier when 'lite' then 2000000000 when 'pro' then 20000000000
      when 'ultimate' then 100000000000 when 'admin_owner' then 5000000000000 else 0 end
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

create or replace function public.decide_arcade_admin_coin_request(p_request_id uuid,p_owner_id uuid,p_decision text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare r public.arcade_admin_coin_requests%rowtype; v_balance bigint; v_delta bigint;
begin
  if p_decision not in ('approve','deny') then raise exception 'Invalid decision'; end if;
  if not exists(select 1 from private.arcade_admins a where a.user_id=p_owner_id) then
    raise exception 'Only the true owner can decide coin requests';
  end if;
  select * into r from public.arcade_admin_coin_requests where id=p_request_id for update;
  if not found or r.status <> 'pending' then raise exception 'This request is no longer pending'; end if;
  if p_decision='deny' then
    update public.arcade_admin_coin_requests set status='denied',decided_by=p_owner_id,decided_at=now() where id=r.id;
    return jsonb_build_object('success',true,'status','denied');
  end if;
  insert into public.arcade_wallets(user_id,balance) values(r.target_user_id,0) on conflict(user_id) do nothing;
  v_delta := case when r.direction='add' then r.amount else -r.amount end;
  update public.arcade_wallets set balance=balance+v_delta,updated_at=now()
    where user_id=r.target_user_id and balance+v_delta>=0 returning balance into v_balance;
  if v_balance is null then raise exception 'Target player does not have enough coins for this removal'; end if;
  update public.profiles set coins=v_balance,updated_at=now() where id=r.target_user_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(r.target_user_id,r.id,v_delta,'Owner-approved Admin Owner request: '||r.reason,'admin_owner_request_'||r.direction);
  update public.arcade_admin_coin_requests set status='approved',decided_by=p_owner_id,decided_at=now() where id=r.id;
  return jsonb_build_object('success',true,'status','approved','balance',v_balance);
end; $$;
revoke all on function public.decide_arcade_admin_coin_request(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.decide_arcade_admin_coin_request(uuid,uuid,text) to service_role;
