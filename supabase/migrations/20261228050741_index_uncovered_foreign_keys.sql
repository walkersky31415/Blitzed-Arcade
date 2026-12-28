-- Add covering indexes for foreign-key columns that are not already
-- the leading column of a valid index. This improves joins and parent-row
-- delete/update checks without changing application access rules.

CREATE INDEX IF NOT EXISTS arcade_coin_admin_audit_actor_user_id_idx
  ON private.arcade_coin_admin_audit (actor_user_id);
CREATE INDEX IF NOT EXISTS arcade_coin_admin_audit_target_user_id_idx
  ON private.arcade_coin_admin_audit (target_user_id);

CREATE INDEX IF NOT EXISTS ai_messages_user_id_idx
  ON public.ai_messages (user_id);

CREATE INDEX IF NOT EXISTS arcade_admin_coin_requests_requester_id_idx
  ON public.arcade_admin_coin_requests (requester_id);
CREATE INDEX IF NOT EXISTS arcade_admin_coin_requests_target_user_id_idx
  ON public.arcade_admin_coin_requests (target_user_id);
CREATE INDEX IF NOT EXISTS arcade_admin_coin_requests_decided_by_idx
  ON public.arcade_admin_coin_requests (decided_by);

CREATE INDEX IF NOT EXISTS arcade_call_signals_sender_id_idx
  ON public.arcade_call_signals (sender_id);

CREATE INDEX IF NOT EXISTS arcade_friend_invites_sender_id_idx
  ON public.arcade_friend_invites (sender_id);

CREATE INDEX IF NOT EXISTS arcade_friendships_user_high_idx
  ON public.arcade_friendships (user_high);

CREATE INDEX IF NOT EXISTS arcade_inventory_item_id_idx
  ON public.arcade_inventory (item_id);

CREATE INDEX IF NOT EXISTS arcade_moderation_actions_revoked_by_idx
  ON public.arcade_moderation_actions (revoked_by);
CREATE INDEX IF NOT EXISTS arcade_moderation_actions_actor_user_id_idx
  ON public.arcade_moderation_actions (actor_user_id);

CREATE INDEX IF NOT EXISTS arcade_moderation_audit_target_user_id_idx
  ON public.arcade_moderation_audit (target_user_id);
CREATE INDEX IF NOT EXISTS arcade_moderation_audit_actor_user_id_idx
  ON public.arcade_moderation_audit (actor_user_id);

CREATE INDEX IF NOT EXISTS arcade_player_reports_reviewed_by_idx
  ON public.arcade_player_reports (reviewed_by);
CREATE INDEX IF NOT EXISTS arcade_player_reports_reporter_id_idx
  ON public.arcade_player_reports (reporter_id);
CREATE INDEX IF NOT EXISTS arcade_player_reports_target_id_idx
  ON public.arcade_player_reports (target_id);

CREATE INDEX IF NOT EXISTS arcade_user_blocks_blocked_id_idx
  ON public.arcade_user_blocks (blocked_id);