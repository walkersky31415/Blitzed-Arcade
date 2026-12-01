-- Keep account-creation trigger functions callable only by trusted database roles.
-- The auth.users trigger continues to invoke handle_new_arcade_user as its owner.
revoke execute on function public.handle_new_arcade_user() from public, anon, authenticated;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- Profile currency, level, and admin status are server-owned.
-- Clients may read their own profile but cannot update protected fields.
drop policy if exists "Players can update their own profile" on public.profiles;
revoke update on table public.profiles from public, anon, authenticated;
