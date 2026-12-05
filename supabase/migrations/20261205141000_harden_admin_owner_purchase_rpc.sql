-- The purchase RPC is only called by the authenticated Edge Function using service_role.
revoke all on function public.purchase_arcade_admin_tier_once(uuid,text,uuid) from public, anon, authenticated;
grant execute on function public.purchase_arcade_admin_tier_once(uuid,text,uuid) to service_role;
