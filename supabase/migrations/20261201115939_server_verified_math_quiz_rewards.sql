create table public.arcade_math_challenges (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  question text not null,
  correct_answer text not null,
  reward integer not null default 40 check (reward between 1 and 1000),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  answered_at timestamptz
);

create index arcade_math_challenges_user_created_idx
  on public.arcade_math_challenges (user_id, created_at desc);

alter table public.arcade_math_challenges enable row level security;
revoke all on table public.arcade_math_challenges from public, anon, authenticated;
grant all on table public.arcade_math_challenges to service_role;

create or replace function public.issue_arcade_math_question(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
  v_a integer;
  v_b integer;
  v_op integer;
  v_answer integer;
  v_question text;
  v_challenge_id uuid;
begin
  if p_user_id is null then
    return jsonb_build_object('success', false, 'error', 'Sign-in required');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0));

  select count(*)::integer into v_count
  from public.arcade_math_challenges
  where user_id = p_user_id
    and created_at >= date_trunc('day', now());

  if v_count >= 5 then
    return jsonb_build_object('success', false, 'error', 'Daily Math Quiz limit reached', 'remaining', 0);
  end if;

  v_op := floor(random() * 3)::integer;
  v_a := floor(random() * 20)::integer + 1;
  v_b := floor(random() * 20)::integer + 1;

  if v_op = 0 then
    v_answer := v_a + v_b;
    v_question := format('What is %s + %s?', v_a, v_b);
  elsif v_op = 1 then
    if v_b > v_a then
      v_a := v_a + v_b;
      v_b := v_a - v_b;
      v_a := v_a - v_b;
    end if;
    v_answer := v_a - v_b;
    v_question := format('What is %s - %s?', v_a, v_b);
  else
    v_a := floor(random() * 12)::integer + 2;
    v_b := floor(random() * 12)::integer + 2;
    v_answer := v_a * v_b;
    v_question := format('What is %s × %s?', v_a, v_b);
  end if;

  insert into public.arcade_math_challenges
    (user_id, question, correct_answer, reward, expires_at)
  values
    (p_user_id, v_question, v_answer::text, 40, now() + interval '5 minutes')
  returning id into v_challenge_id;

  return jsonb_build_object(
    'success', true,
    'challenge_id', v_challenge_id,
    'question', v_question,
    'reward', 40,
    'remaining', 4 - v_count
  );
end;
$$;

create or replace function public.answer_arcade_math_question(
  p_user_id uuid,
  p_challenge_id uuid,
  p_answer text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_challenge public.arcade_math_challenges%rowtype;
  v_balance bigint;
  v_new_balance bigint;
begin
  if p_user_id is null or p_challenge_id is null or p_answer is null then
    return jsonb_build_object('success', false, 'error', 'Invalid answer request');
  end if;

  select * into v_challenge
  from public.arcade_math_challenges
  where id = p_challenge_id and user_id = p_user_id
  for update;

  if not found or v_challenge.answered_at is not null or v_challenge.expires_at < now() then
    return jsonb_build_object('success', false, 'error', 'Question expired or already used');
  end if;

  update public.arcade_math_challenges
  set answered_at = now()
  where id = p_challenge_id;

  if lower(btrim(p_answer)) <> lower(v_challenge.correct_answer) then
    return jsonb_build_object('success', true, 'correct', false, 'reward', 0);
  end if;

  select balance into v_balance
  from public.arcade_wallets
  where user_id = p_user_id
  for update;

  if not found then
    return jsonb_build_object('success', false, 'error', 'Wallet unavailable');
  end if;

  v_new_balance := v_balance + v_challenge.reward;

  update public.arcade_wallets
  set balance = v_new_balance, updated_at = now()
  where user_id = p_user_id;

  update public.profiles
  set coins = v_new_balance
  where id = p_user_id;

  insert into public.arcade_wallet_transactions
    (user_id, request_id, amount, reason, item_id)
  values
    (p_user_id, p_challenge_id, v_challenge.reward, 'math_quiz', null)
  on conflict (user_id, request_id) do nothing;

  return jsonb_build_object(
    'success', true,
    'correct', true,
    'reward', v_challenge.reward,
    'balance', v_new_balance
  );
end;
$$;

revoke all on function public.issue_arcade_math_question(uuid) from public, anon, authenticated;
revoke all on function public.answer_arcade_math_question(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.issue_arcade_math_question(uuid) to service_role;
grant execute on function public.answer_arcade_math_question(uuid, uuid, text) to service_role;
