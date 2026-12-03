-- Monthly Admin Shop subscriptions and friend video-call signaling.
alter table public.arcade_admin_tiers
  add column if not exists status text not null default 'active'
    check (status in ('active','expired')),
  add column if not exists next_billing_at timestamptz,
  add column if not exists last_billed_at timestamptz,
  add column if not exists expired_at timestamptz;

-- The previous one-time shop had no active purchasers. Any future rows must carry a renewal date.
update public.arcade_admin_tiers
set status='expired', expired_at=coalesce(expired_at,now())
where next_billing_at is null;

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

  if p_tier='lite' then v_price:=250000000; v_rank:=1;
  elsif p_tier='pro' then v_price:=750000000; v_rank:=2;
  else v_price:=1500000000; v_rank:=3;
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

  if v_current_tier='lite' then v_current_rank:=1; v_current_price:=250000000;
  elsif v_current_tier='pro' then v_current_rank:=2; v_current_price:=750000000;
  elsif v_current_tier='ultimate' then v_current_rank:=3; v_current_price:=1500000000;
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

-- Only the owner allowlist can use the powerful admin coin controls.
-- Paid tiers cannot send OR receive friend donations, closing the friend-to-admin laundering path.
create or replace function public.transfer_arcade_coins_to_friend(
  p_sender_id uuid,p_receiver_id uuid,p_amount bigint,p_request_id uuid
)
returns jsonb
language plpgsql
set search_path = ''
as $function$
declare
  v_sender_balance bigint;
  v_receiver_balance bigint;
  v_low uuid;
  v_high uuid;
begin
  if p_sender_id is null or p_receiver_id is null or p_sender_id=p_receiver_id
     or p_amount is null or p_amount<1 or p_amount>1000000 or p_request_id is null then
    return jsonb_build_object('success',false,'error','Invalid donation request');
  end if;
  v_low:=least(p_sender_id,p_receiver_id);
  v_high:=greatest(p_sender_id,p_receiver_id);
  if not exists(select 1 from public.arcade_friendships f where f.user_low=v_low and f.user_high=v_high) then
    return jsonb_build_object('success',false,'error','You can donate only to an accepted friend');
  end if;
  if exists(
    select 1 from public.arcade_admin_tiers t
    where t.user_id in (p_sender_id,p_receiver_id)
      and t.status='active' and t.next_billing_at>now()
  ) then
    return jsonb_build_object('success',false,'error','Coin donations are disabled when either player has an active paid admin subscription');
  end if;
  if exists(select 1 from public.arcade_user_blocks b
    where (b.blocker_id=p_sender_id and b.blocked_id=p_receiver_id)
       or (b.blocker_id=p_receiver_id and b.blocked_id=p_sender_id)) then
    return jsonb_build_object('success',false,'error','Coin donations are unavailable for this friendship');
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
  if v_sender_balance<p_amount then
    return jsonb_build_object('success',false,'error','Not enough coins for this donation');
  end if;
  update public.arcade_wallets set balance=balance-p_amount,updated_at=now()
    where user_id=p_sender_id returning balance into v_sender_balance;
  update public.arcade_wallets set balance=balance+p_amount,updated_at=now()
    where user_id=p_receiver_id returning balance into v_receiver_balance;
  update public.profiles set coins=v_sender_balance,updated_at=now() where id=p_sender_id;
  update public.profiles set coins=v_receiver_balance,updated_at=now() where id=p_receiver_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_sender_id,p_request_id,-p_amount,'Coin donation sent','friend_donation');
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_receiver_id,p_request_id,p_amount,'Coin donation received','friend_donation');
  return jsonb_build_object('success',true,'amount',p_amount,'sender_balance',v_sender_balance,'receiver_balance',v_receiver_balance);
end;
$function$;

-- Automatic renewals: debit monthly, or expire the tier if the wallet cannot cover it.
create or replace function private.process_arcade_admin_tier_renewals()
returns jsonb
language plpgsql
security definer
set search_path = ''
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
    where status='active' and next_billing_at<=now()
    order by next_billing_at
    for update skip locked
  loop
    if v_row.tier='lite' then v_fee:=250000000;
    elsif v_row.tier='pro' then v_fee:=750000000;
    else v_fee:=1500000000;
    end if;

    v_balance:=null;
    update public.arcade_wallets
       set balance=balance-v_fee,updated_at=now()
     where user_id=v_row.user_id and balance>=v_fee
     returning balance into v_balance;

    if v_balance is null then
      update public.arcade_admin_tiers
         set status='expired',expired_at=now(),updated_at=now()
       where user_id=v_row.user_id;
      v_expired:=v_expired+1;
    else
      update public.profiles set coins=v_balance,updated_at=now() where id=v_row.user_id;
      v_request_id:=gen_random_uuid();
      insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
      values(v_row.user_id,v_request_id,-v_fee,
        'Monthly renewal: Admin '||initcap(v_row.tier),
        'admin_tier_renewal_'||v_row.tier);
      update public.arcade_admin_tiers
         set next_billing_at=next_billing_at+interval '1 month',
             last_billed_at=now(),updated_at=now()
       where user_id=v_row.user_id;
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

-- Private WebRTC signaling. Media itself travels peer-to-peer; only SDP/ICE setup data is stored.
create table if not exists public.arcade_call_signals(
  id uuid primary key default gen_random_uuid(),
  call_id uuid not null,
  sender_id uuid not null references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  signal_type text not null check(signal_type in ('offer','answer','ice','end','reject')),
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  constraint arcade_call_no_self_signal check(sender_id<>recipient_id),
  constraint arcade_call_payload_size check(octet_length(payload::text)<=20000)
);
create index if not exists arcade_call_signals_recipient_created_idx
  on public.arcade_call_signals(recipient_id,created_at desc);
alter table public.arcade_call_signals enable row level security;
revoke all on public.arcade_call_signals from anon,authenticated;
drop policy if exists "friends can receive call signals" on public.arcade_call_signals;
create policy "friends can receive call signals"
on public.arcade_call_signals for select to authenticated
using(
  recipient_id=auth.uid()
  and exists(select 1 from public.arcade_friendships f
    where f.user_low=least(sender_id,recipient_id) and f.user_high=greatest(sender_id,recipient_id))
  and not exists(select 1 from public.arcade_user_blocks b
    where (b.blocker_id=sender_id and b.blocked_id=recipient_id)
       or (b.blocker_id=recipient_id and b.blocked_id=sender_id))
);
drop policy if exists "friends can send call signals" on public.arcade_call_signals;
create policy "friends can send call signals"
on public.arcade_call_signals for insert to authenticated
with check(
  sender_id=auth.uid()
  and exists(select 1 from public.arcade_friendships f
    where f.user_low=least(sender_id,recipient_id) and f.user_high=greatest(sender_id,recipient_id))
  and not exists(select 1 from public.arcade_user_blocks b
    where (b.blocker_id=sender_id and b.blocked_id=recipient_id)
       or (b.blocker_id=recipient_id and b.blocked_id=sender_id))
);
grant select,insert on public.arcade_call_signals to authenticated;
do $$
begin
  if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime'
    and schemaname='public' and tablename='arcade_call_signals') then
    alter publication supabase_realtime add table public.arcade_call_signals;
  end if;
end $$;

-- Enable recurring jobs and run subscription renewal/expired-call cleanup every 15 minutes.
create extension if not exists pg_cron with schema pg_catalog;
select cron.schedule(
  'blitzed-admin-tier-renewals',
  '*/15 * * * *',
  'select private.process_arcade_admin_tier_renewals();'
);
