-- Record ownership as part of the same atomic server-side purchase.
create table if not exists public.arcade_inventory (
  user_id uuid not null references auth.users(id) on delete cascade,
  item_id text not null references public.arcade_shop_catalog(item_id) on delete restrict,
  acquired_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
alter table public.arcade_inventory enable row level security;
revoke all on public.arcade_inventory from public, anon, authenticated;
grant all on public.arcade_inventory to service_role;

create or replace function public.purchase_arcade_item(p_user_id uuid,p_item_id text,p_request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_price bigint; v_name text; v_balance bigint; v_existing public.arcade_wallet_transactions%rowtype;
begin
 if p_user_id is null or p_item_id is null or p_request_id is null then
  return jsonb_build_object('success',false,'error','Missing purchase details');
 end if;
 select * into v_existing from public.arcade_wallet_transactions where user_id=p_user_id and request_id=p_request_id;
 if found then
  if v_existing.reason<>'purchase' or v_existing.item_id<>p_item_id then
   return jsonb_build_object('success',false,'error','Request ID already used');
  end if;
  select balance into v_balance from public.arcade_wallets where user_id=p_user_id;
  return jsonb_build_object('success',true,'already_processed',true,'item_id',p_item_id,'balance',coalesce(v_balance,0));
 end if;
 select price,display_name into v_price,v_name from public.arcade_shop_catalog where item_id=p_item_id and active=true;
 if not found then return jsonb_build_object('success',false,'error','Item unavailable'); end if;
 if exists(select 1 from public.arcade_inventory where user_id=p_user_id and item_id=p_item_id) then
  return jsonb_build_object('success',false,'error','Item already owned');
 end if;
 update public.arcade_wallets set balance=balance-v_price,updated_at=now()
 where user_id=p_user_id and balance>=v_price returning balance into v_balance;
 if not found then return jsonb_build_object('success',false,'error','Insufficient coins'); end if;
 insert into public.arcade_wallet_transactions(user_id,request_id,amount,reason,item_id)
 values(p_user_id,p_request_id,-v_price,'purchase',p_item_id);
 insert into public.arcade_inventory(user_id,item_id) values(p_user_id,p_item_id);
 update public.profiles set coins=v_balance,updated_at=now() where id=p_user_id;
 return jsonb_build_object('success',true,'already_processed',false,'item_id',p_item_id,
  'item_name',v_name,'price',v_price,'balance',v_balance);
end; $$;
revoke all on function public.purchase_arcade_item(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.purchase_arcade_item(uuid,text,uuid) to service_role;
