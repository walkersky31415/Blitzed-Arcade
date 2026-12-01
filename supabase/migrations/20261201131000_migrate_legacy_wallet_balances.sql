-- One-time preservation of existing cloud-save coin balances during wallet rollout.
-- This does not trust future save payloads; it only migrates the pre-wallet snapshot.
update public.arcade_wallets w
set balance = greatest(
  w.balance,
  coalesce(nullif(gs.save_data->'player'->>'coins', '')::bigint, 0),
  coalesce(p.coins, 0)
),
updated_at = now()
from public.game_saves gs
left join public.profiles p on p.id = gs.user_id
where w.user_id = gs.user_id
  and jsonb_typeof(gs.save_data->'player') = 'object'
  and coalesce(gs.save_data->'player'->>'coins', '') ~ '^[0-9]{1,12}$';

update public.profiles p
set coins = w.balance, updated_at = now()
from public.arcade_wallets w
where p.id = w.user_id
  and p.coins < w.balance;