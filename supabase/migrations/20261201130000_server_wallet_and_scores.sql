-- Server-owned wallet, catalog, and verified-score storage for Blitzed Arcade.
-- Existing coin balances are copied once and never overwritten by this migration.

create table if not exists public.arcade_wallets (
  user_id uuid primary key references auth.users(id) on delete cascade,
  balance bigint not null default 0 check (balance >= 0),
  updated_at timestamptz not null default now()
);

create table if not exists public.arcade_wallet_transactions (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  request_id uuid not null,
  amount bigint not null check (amount <> 0),
  reason text not null check (char_length(reason) between 1 and 80),
  item_id text,
  created_at timestamptz not null default now(),
  unique (user_id, request_id)
);

create index if not exists arcade_wallet_transactions_user_created_idx
  on public.arcade_wallet_transactions(user_id, created_at desc);

create table if not exists public.arcade_shop_catalog (
  item_id text primary key,
  display_name text not null,
  category text not null,
  price bigint not null check (price >= 0),
  active boolean not null default true
);

insert into public.arcade_shop_catalog(item_id, display_name, category, price)
values
  ('skin_ember', 'EMBER skin', 'skin', 300),
  ('skin_phantom', 'PHANTOM skin', 'skin', 700),
  ('skin_golden', 'GOLDEN skin', 'skin', 1500),
  ('skin_void', 'VOID skin', 'skin', 3000),
  ('skin_galaxy', 'GALAXY skin', 'skin', 5000),
  ('skin_aurora', 'AURORA skin', 'skin', 8000),
  ('skin_solar', 'SOLAR skin', 'skin', 12000),
  ('skin_eclipse', 'ECLIPSE skin', 'skin', 20000)
on conflict (item_id) do update
set display_name = excluded.display_name,
    category = excluded.category,
    price = excluded.price;

-- Preserve balances currently stored in profiles when creating wallets.
insert into public.arcade_wallets(user_id, balance)
select id, greatest(coins, 0)
from public.profiles
on conflict (user_id) do nothing;

create or replace function public.initialize_arcade_wallet()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.arcade_wallets(user_id, balance)
  values (new.id, greatest(new.coins, 0))
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_profile_created_wallet on public.profiles;
create trigger on_profile_created_wallet
after insert on public.profiles
for each row execute function public.initialize_arcade_wallet();

revoke all on function public.initialize_arcade_wallet() from public, anon, authenticated;

alter table public.arcade_wallets enable row level security;
alter table public.arcade_wallet_transactions enable row level security;
alter table public.arcade_shop_catalog enable row level security;

revoke all on public.arcade_wallets from public, anon, authenticated;
revoke all on public.arcade_wallet_transactions from public, anon, authenticated;
revoke all on public.arcade_shop_catalog from public, anon, authenticated;
grant all on public.arcade_wallets to service_role;
grant all on public.arcade_wallet_transactions to service_role;
grant all on public.arcade_shop_catalog to service_role;
grant usage, select on sequence public.arcade_wallet_transactions_id_seq to service_role;

-- The service-role-only function checks the catalog price and performs a
-- balance deduction + ledger insert atomically. The browser never supplies a price.
create or replace function public.purchase_arcade_item(
  p_user_id uuid,
  p_item_id text,
  p_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_price bigint;
  v_name text;
  v_balance bigint;
  v_existing public.arcade_wallet_transactions%rowtype;
begin
  if p_user_id is null or p_item_id is null or p_request_id is null then
    return jsonb_build_object('success', false, 'error', 'Missing purchase details');
  end if;

  select * into v_existing
  from public.arcade_wallet_transactions
  where user_id = p_user_id and request_id = p_request_id;

  if found then
    if v_existing.reason <> 'purchase' or v_existing.item_id <> p_item_id then
      return jsonb_build_object('success', false, 'error', 'Request ID already used');
    end if;
    select balance into v_balance from public.arcade_wallets where user_id = p_user_id;
    return jsonb_build_object('success', true, 'already_processed', true,
      'item_id', p_item_id, 'balance', coalesce(v_balance, 0));
  end if;

  select price, display_name into v_price, v_name
  from public.arcade_shop_catalog
  where item_id = p_item_id and active = true;

  if not found then
    return jsonb_build_object('success', false, 'error', 'Item unavailable');
  end if;

  update public.arcade_wallets
  set balance = balance - v_price, updated_at = now()
  where user_id = p_user_id and balance >= v_price
  returning balance into v_balance;

  if not found then
    return jsonb_build_object('success', false, 'error', 'Insufficient coins');
  end if;

  insert into public.arcade_wallet_transactions(user_id, request_id, amount, reason, item_id)
  values (p_user_id, p_request_id, -v_price, 'purchase', p_item_id);

  update public.profiles
  set coins = v_balance, updated_at = now()
  where id = p_user_id;

  return jsonb_build_object('success', true, 'already_processed', false,
    'item_id', p_item_id, 'item_name', v_name, 'price', v_price, 'balance', v_balance);
end;
$$;

revoke all on function public.purchase_arcade_item(uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.purchase_arcade_item(uuid, text, uuid) to service_role;

-- Only trusted server processes may insert verified scores. The leaderboard
-- endpoint reads verified rows only; client-submitted scores are not trusted.
create table if not exists public.arcade_verified_scores (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  game_id text not null,
  score bigint not null check (score >= 0),
  achieved_at timestamptz not null default now()
);
create index if not exists arcade_verified_scores_game_score_idx
  on public.arcade_verified_scores(game_id, score desc, achieved_at asc);
alter table public.arcade_verified_scores enable row level security;
revoke all on public.arcade_verified_scores from public, anon, authenticated;
grant select, insert, update, delete on public.arcade_verified_scores to service_role;
grant usage, select on sequence public.arcade_verified_scores_id_seq to service_role;
