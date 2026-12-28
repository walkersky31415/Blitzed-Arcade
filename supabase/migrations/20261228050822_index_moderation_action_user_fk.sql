-- The existing user_id index is partial (revoked_at IS NULL), so it
-- cannot cover every row for foreign-key maintenance.
CREATE INDEX IF NOT EXISTS arcade_moderation_actions_user_id_fk_idx
  ON public.arcade_moderation_actions (user_id);