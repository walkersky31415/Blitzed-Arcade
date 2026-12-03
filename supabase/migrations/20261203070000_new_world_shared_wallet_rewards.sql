
alter table public.arcade_score_sessions
  drop constraint if exists arcade_score_sessions_game_id_check;
alter table public.arcade_score_sessions
  add constraint arcade_score_sessions_game_id_check
  check (
    game_id = any (array['space_dodger'::text, 'meteor_mayhem'::text])
    or game_id ~ '^boss_(0|[1-9]|1[0-5])$'
    or game_id ~ '^new_world_(0|[1-9]|10|11)$'
  );

create or replace function public.issue_arcade_score_session(p_user_id uuid, p_game_id text)
returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare v_count integer; v_id uuid;
begin
  if p_user_id is null or not (
    p_game_id in ('space_dodger','meteor_mayhem')
    or p_game_id ~ '^boss_(0|[1-9]|1[0-5])$'
    or p_game_id ~ '^new_world_(0|[1-9]|10|11)$'
  ) then return jsonb_build_object('success',false,'error','Game not enabled for ranked scores'); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,41));
  select count(*)::integer into v_count from public.arcade_score_sessions
    where user_id=p_user_id and started_at>now()-interval '10 minutes';
  if v_count>=10 then return jsonb_build_object('success',false,'error','Too many ranked runs. Try again later.'); end if;
  insert into public.arcade_score_sessions(user_id,game_id) values(p_user_id,p_game_id) returning id into v_id;
  return jsonb_build_object('success',true,'session_id',v_id,'expires_in_seconds',1800);
end;
$function$;

create or replace function public.grant_arcade_game_reward(
  p_user_id uuid,p_source text,p_amount bigint,p_request_id uuid
)
returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare v_today date := (now() at time zone 'utc')::date; v_total bigint; v_grant bigint; v_balance bigint;
begin
  if p_user_id is null or p_request_id is null
    or p_source not in (
      'arcade','space','boss','race','nitro','dig','block','tsunami','mini','farm','fish',
      'pen','signal','timing','voidrunner','missions','daily','chest','login','ach',
      'new_world_0','new_world_1','new_world_2','new_world_3','new_world_4','new_world_5',
      'new_world_6','new_world_7','new_world_8','new_world_9','new_world_10','new_world_11'
    )
    or p_amount is null or p_amount<1 or p_amount>100000 then
    return jsonb_build_object('success',false,'error','Invalid game reward request');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text,72));
  if exists(select 1 from private.arcade_game_reward_claims where user_id=p_user_id and request_id=p_request_id) then
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
    return jsonb_build_object('success',true,'duplicate',true,'coins_awarded',0,'balance',coalesce(v_balance,0));
  end if;
  insert into private.arcade_game_reward_daily(user_id,claim_date,total_amount)
    values(p_user_id,v_today,0) on conflict(user_id,claim_date) do nothing;
  select total_amount into v_total from private.arcade_game_reward_daily
    where user_id=p_user_id and claim_date=v_today for update;
  v_grant:=least(p_amount,greatest(0,250000-v_total));
  if v_grant<=0 then return jsonb_build_object('success',false,'error','Daily arcade reward limit reached. Try again tomorrow.'); end if;
  insert into private.arcade_game_reward_claims(user_id,request_id,source,amount)
    values(p_user_id,p_request_id,p_source,v_grant);
  update private.arcade_game_reward_daily set total_amount=total_amount+v_grant
    where user_id=p_user_id and claim_date=v_today;
  insert into public.arcade_wallets(user_id,balance) values(p_user_id,v_grant)
    on conflict(user_id) do update set balance=public.arcade_wallets.balance+excluded.balance,updated_at=now()
    returning balance into v_balance;
  update public.profiles set coins=v_balance,updated_at=now() where id=p_user_id;
  insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
    values(p_user_id,p_request_id,v_grant,'Game reward: '||p_source,p_source);
  return jsonb_build_object('success',true,'coins_awarded',v_grant,'balance',v_balance,'daily_limit',250000);
end;
$function$;

create or replace function public.submit_new_world_score(p_user_id uuid,p_session_id uuid,p_score bigint)
returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare
  v_session public.arcade_score_sessions%rowtype;
  v_elapsed numeric;
  v_max_score bigint;
  v_reward bigint;
  v_reward_result jsonb;
  v_balance bigint;
begin
  if p_user_id is null or p_session_id is null or p_score is null or p_score<0 or p_score>10000000 then
    return jsonb_build_object('success',false,'error','Invalid score submission');
  end if;
  select * into v_session from public.arcade_score_sessions
    where id=p_session_id and user_id=p_user_id for update;
  if not found or v_session.submitted_at is not null or v_session.expires_at<now()
    or v_session.game_id !~ '^new_world_(0|[1-9]|10|11)$' then
    return jsonb_build_object('success',false,'error','Ranked run expired or already submitted');
  end if;
  v_elapsed:=extract(epoch from (now()-v_session.started_at));
  if v_elapsed<10 then
    update public.arcade_score_sessions set submitted_at=now() where id=p_session_id;
    return jsonb_build_object('success',false,'error','A ranked run must last at least 10 seconds');
  end if;
  if v_elapsed>1800 then
    update public.arcade_score_sessions set submitted_at=now() where id=p_session_id;
    return jsonb_build_object('success',false,'error','Ranked run exceeded the time limit');
  end if;
  v_max_score:=floor(v_elapsed*120+250)::bigint;
  if p_score>v_max_score then
    update public.arcade_score_sessions set submitted_at=now() where id=p_session_id;
    return jsonb_build_object('success',false,'error','Score exceeded the allowed score for this run duration');
  end if;
  update public.arcade_score_sessions set submitted_at=now() where id=p_session_id;
  insert into public.arcade_verified_scores(user_id,game_id,score)
    values(p_user_id,v_session.game_id,p_score)
    on conflict(user_id,game_id) do update set score=excluded.score,achieved_at=excluded.achieved_at
    where excluded.score>public.arcade_verified_scores.score;
  -- Ten score points per pickup; two shared coins per pickup, capped at 100 per run.
  v_reward:=least(floor(p_score/5.0)::bigint,100);
  if v_reward>0 then
    v_reward_result:=public.grant_arcade_game_reward(p_user_id,v_session.game_id,v_reward,p_session_id);
    if coalesce((v_reward_result->>'success')::boolean,false) then
      v_balance:=coalesce((v_reward_result->>'balance')::bigint,0);
      v_reward:=coalesce((v_reward_result->>'coins_awarded')::bigint,0);
    else
      select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
      v_reward:=0;
    end if;
  else
    select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
  end if;
  return jsonb_build_object('success',true,'game_id',v_session.game_id,'score',p_score,
    'elapsed_seconds',floor(v_elapsed),'max_allowed_score',v_max_score,
    'coins_earned',v_reward,'balance',coalesce(v_balance,0));
end;
$function$;

revoke all on function public.submit_new_world_score(uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function public.submit_new_world_score(uuid,uuid,bigint) to service_role;
