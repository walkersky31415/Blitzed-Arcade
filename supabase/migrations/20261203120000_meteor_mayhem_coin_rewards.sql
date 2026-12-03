-- Enable Meteor Mayhem server-validated score sessions and shared-wallet coin rewards.
alter table public.arcade_score_sessions
  drop constraint if exists arcade_score_sessions_game_id_check;
alter table public.arcade_score_sessions
  add constraint arcade_score_sessions_game_id_check
  check (game_id in ('space_dodger', 'meteor_mayhem'));

create or replace function public.issue_arcade_score_session(p_user_id uuid, p_game_id text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_count integer; v_id uuid;
begin
  if p_user_id is null or p_game_id not in ('space_dodger', 'meteor_mayhem') then
    return jsonb_build_object('success', false, 'error', 'Game not enabled for ranked scores');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 41));
  select count(*)::integer into v_count from public.arcade_score_sessions
  where user_id = p_user_id and started_at > now() - interval '10 minutes';
  if v_count >= 10 then return jsonb_build_object('success', false, 'error', 'Too many ranked runs. Try again later.'); end if;
  insert into public.arcade_score_sessions(user_id, game_id) values (p_user_id, p_game_id) returning id into v_id;
  return jsonb_build_object('success', true, 'session_id', v_id, 'expires_in_seconds', 1800);
end; $$;

create or replace function public.submit_arcade_score(p_user_id uuid, p_session_id uuid, p_score bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_session public.arcade_score_sessions%rowtype;
  v_elapsed numeric;
  v_max_score bigint;
  v_reward bigint := 0;
  v_balance bigint;
begin
  if p_user_id is null or p_session_id is null or p_score is null or p_score < 0 or p_score > 10000000 then
    return jsonb_build_object('success', false, 'error', 'Invalid score submission');
  end if;
  select * into v_session from public.arcade_score_sessions
  where id = p_session_id and user_id = p_user_id for update;
  if not found or v_session.submitted_at is not null or v_session.expires_at < now() then
    return jsonb_build_object('success', false, 'error', 'Ranked run expired or already submitted');
  end if;
  v_elapsed := extract(epoch from (now() - v_session.started_at));
  if v_elapsed < 10 then
    update public.arcade_score_sessions set submitted_at = now() where id = p_session_id;
    return jsonb_build_object('success', false, 'error', 'A ranked run must last at least 10 seconds');
  end if;
  if v_elapsed > 1800 then
    update public.arcade_score_sessions set submitted_at = now() where id = p_session_id;
    return jsonb_build_object('success', false, 'error', 'Ranked run exceeded the time limit');
  end if;
  if v_session.game_id = 'space_dodger' then v_max_score := floor(v_elapsed * 120 + 250)::bigint;
  else v_max_score := floor(v_elapsed * 100 + 200)::bigint; end if;
  if p_score > v_max_score then
    update public.arcade_score_sessions set submitted_at = now() where id = p_session_id;
    return jsonb_build_object('success', false, 'error', 'Score exceeded the allowed score for this run duration');
  end if;
  update public.arcade_score_sessions set submitted_at = now() where id = p_session_id;
  insert into public.arcade_verified_scores(user_id, game_id, score)
  values (p_user_id, v_session.game_id, p_score)
  on conflict (user_id, game_id) do update set score = excluded.score, achieved_at = excluded.achieved_at
  where excluded.score > public.arcade_verified_scores.score;

  if v_session.game_id = 'meteor_mayhem' then
    v_reward := least(floor(p_score / 100.0)::bigint, 500);
    insert into public.arcade_wallets(user_id, balance) values (p_user_id, 0) on conflict (user_id) do nothing;
    if v_reward > 0 then
      update public.arcade_wallets set balance = balance + v_reward, updated_at = now()
      where user_id = p_user_id returning balance into v_balance;
      update public.profiles set coins = v_balance, updated_at = now() where id = p_user_id;
      insert into public.arcade_wallet_transactions(user_id, request_id, amount, reason, item_id)
      values (p_user_id, p_session_id, v_reward, 'Meteor Mayhem reward', 'meteor_mayhem');
    else
      select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    end if;
  end if;
  return jsonb_build_object('success', true, 'game_id', v_session.game_id, 'score', p_score,
    'elapsed_seconds', floor(v_elapsed), 'max_allowed_score', v_max_score,
    'coins_earned', v_reward, 'balance', v_balance);
end; $$;

revoke all on function public.issue_arcade_score_session(uuid, text) from public, anon, authenticated;
revoke all on function public.submit_arcade_score(uuid, uuid, bigint) from public, anon, authenticated;
grant execute on function public.issue_arcade_score_session(uuid, text) to service_role;
grant execute on function public.submit_arcade_score(uuid, uuid, bigint) to service_role;
