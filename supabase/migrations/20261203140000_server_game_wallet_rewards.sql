-- Bounded server-authoritative rewards for the rest of the arcade games.
create table if not exists private.arcade_game_reward_daily (
  user_id uuid not null references auth.users(id) on delete cascade,
  claim_date date not null,
  total_amount bigint not null default 0 check (total_amount >= 0),
  primary key (user_id, claim_date)
);
create table if not exists private.arcade_game_reward_claims (
  user_id uuid not null references auth.users(id) on delete cascade,
  request_id uuid not null,
  source text not null,
  amount bigint not null check (amount > 0),
  created_at timestamptz not null default now(),
  primary key (user_id, request_id)
);
alter table private.arcade_game_reward_daily enable row level security;
alter table private.arcade_game_reward_claims enable row level security;
revoke all on private.arcade_game_reward_daily from public, anon, authenticated;
revoke all on private.arcade_game_reward_claims from public, anon, authenticated;

create or replace function public.grant_arcade_game_reward(
  p_user_id uuid, p_source text, p_amount bigint, p_request_id uuid
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_today date := (now() at time zone 'utc')::date;
  v_total bigint;
  v_grant bigint;
  v_balance bigint;
begin
  if p_user_id is null or p_request_id is null
    or p_source not in ('arcade','space','boss','race','nitro','dig','block','tsunami','mini','farm','fish','pen','signal','timing','voidrunner','missions','daily','chest','login','ach')
    or p_amount is null or p_amount < 1 or p_amount > 100000 then
    return jsonb_build_object('success',false,'error','Invalid game reward request');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 72));
  if exists(select 1 from private.arcade_game_reward_claims
    where user_id=p_user_id and request_id=p_request_id) then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'duplicate',true,'coins_awarded',0,'balance',coalesce(v_balance,0));
  end if;
  insert into private.arcade_game_reward_daily(user_id,claim_date,total_amount)
  values(p_user_id,v_today,0) on conflict(user_id,claim_date) do nothing;
  select total_amount into v_total from private.arcade_game_reward_daily
  where user_id=p_user_id and claim_date=v_today for update;
  v_grant := least(p_amount,greatest(0,250000-v_total));
  if v_grant <= 0 then
    return jsonb_build_object('success',false,'error','Daily arcade reward limit reached. Your other game rewards remain available tomorrow.');
  end if;
  insert into private.arcade_game_reward_claims(user_id,request_id,source,amount)
  values(p_user_id,p_request_id,p_source,v_grant);
  update private.arcade_game_reward_daily set total_amount=total_amount+v_grant
  where user_id=p_user_id and claim_date=v_today;
  insert into public.arcade_wallets(user_id,balance)
  values(p_user_id,v_grant)
  on conflict(user_id) do update
    set balance=public.arcade_wallets.balance+excluded.balance,updated_at=now()
  returning balance into v_balance;
  update public.profiles set coins=v_balance,updated_at=now() where id=p_user_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
  values(p_user_id,p_request_id,v_grant,'Game reward: '||p_source,p_source);
  return jsonb_build_object('success',true,'coins_awarded',v_grant,'balance',v_balance,'daily_limit',250000);
end; $$;
revoke all on function public.grant_arcade_game_reward(uuid,text,bigint,uuid) from public, anon, authenticated;
grant execute on function public.grant_arcade_game_reward(uuid,text,bigint,uuid) to service_role;
