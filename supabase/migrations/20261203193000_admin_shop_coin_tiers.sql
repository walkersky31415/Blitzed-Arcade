-- Permanent, server-verified player-admin tiers purchased with shared arcade coins.
create table if not exists public.arcade_admin_tiers (
  user_id uuid primary key references auth.users(id) on delete cascade,
  tier text not null check (tier in ('lite','pro','ultimate')),
  acquired_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.arcade_admin_tier_purchases (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  request_id uuid not null,
  tier text not null check (tier in ('lite','pro','ultimate')),
  amount_spent bigint not null check (amount_spent > 0),
  created_at timestamptz not null default now(),
  unique (user_id, request_id)
);

alter table public.arcade_admin_tiers enable row level security;
alter table public.arcade_admin_tier_purchases enable row level security;
revoke all on public.arcade_admin_tiers from anon, authenticated;
revoke all on public.arcade_admin_tier_purchases from anon, authenticated;
grant select on public.arcade_admin_tiers to service_role;
grant select, insert on public.arcade_admin_tier_purchases to service_role;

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
  v_amount_due bigint;
  v_balance bigint;
  v_existing public.arcade_admin_tier_purchases%rowtype;
begin
  if p_user_id is null or p_request_id is null or p_tier not in ('lite','pro','ultimate') then
    return jsonb_build_object('success',false,'error','Invalid admin tier purchase');
  end if;

  if p_tier = 'lite' then v_price := 2000000000; v_rank := 1;
  elsif p_tier = 'pro' then v_price := 20000000000; v_rank := 2;
  else v_price := 100000000000; v_rank := 3;
  end if;

  -- Owner/admin allowlist members retain full access without paying.
  if exists (select 1 from private.arcade_admins a where a.user_id = p_user_id) then
    select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    return jsonb_build_object('success',true,'is_owner',true,'tier','ultimate','balance',coalesce(v_balance,0),'amount_spent',0);
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 921));

  select * into v_existing
  from public.arcade_admin_tier_purchases
  where user_id = p_user_id and request_id = p_request_id;

  if found then
    if v_existing.tier <> p_tier then
      return jsonb_build_object('success',false,'error','Request ID already used');
    end if;
    select t.tier into v_current_tier from public.arcade_admin_tiers t where t.user_id = p_user_id;
    select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    return jsonb_build_object('success',true,'already_processed',true,'tier',coalesce(v_current_tier,p_tier),'amount_spent',v_existing.amount_spent,'balance',coalesce(v_balance,0));
  end if;

  select tier into v_current_tier
  from public.arcade_admin_tiers
  where user_id = p_user_id
  for update;

  if v_current_tier = 'lite' then v_current_rank := 1; v_current_price := 2000000000;
  elsif v_current_tier = 'pro' then v_current_rank := 2; v_current_price := 20000000000;
  elsif v_current_tier = 'ultimate' then v_current_rank := 3; v_current_price := 100000000000;
  end if;

  if v_current_rank >= v_rank then
    select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    return jsonb_build_object('success',true,'already_owned',true,'tier',v_current_tier,'amount_spent',0,'balance',coalesce(v_balance,0));
  end if;

  -- Upgrades charge only the difference between the current and selected tier.
  v_amount_due := v_price - v_current_price;

  insert into public.arcade_wallets(user_id,balance)
  values (p_user_id,0)
  on conflict (user_id) do nothing;

  update public.arcade_wallets
     set balance = balance - v_amount_due, updated_at = now()
   where user_id = p_user_id and balance >= v_amount_due
  returning balance into v_balance;

  if v_balance is null then
    return jsonb_build_object('success',false,'error','Insufficient coins','required',v_amount_due);
  end if;

  update public.profiles
     set coins = v_balance, updated_at = now()
   where id = p_user_id;

  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
  values (p_user_id,p_request_id,-v_amount_due,'Purchase: Admin ' || initcap(p_tier),'admin_tier_' || p_tier);

  insert into public.arcade_admin_tier_purchases(user_id,request_id,tier,amount_spent)
  values (p_user_id,p_request_id,p_tier,v_amount_due);

  insert into public.arcade_admin_tiers(user_id,tier)
  values (p_user_id,p_tier)
  on conflict (user_id) do update
    set tier = excluded.tier, updated_at = now();

  return jsonb_build_object('success',true,'already_processed',false,'tier',p_tier,'amount_spent',v_amount_due,'balance',v_balance);
end;
$function$;

revoke all on function public.purchase_arcade_admin_tier(uuid,text,uuid) from public, anon, authenticated;
grant execute on function public.purchase_arcade_admin_tier(uuid,text,uuid) to service_role;
