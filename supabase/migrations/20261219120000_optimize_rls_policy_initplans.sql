-- Cache auth.uid() once per statement in the affected RLS policies.
-- This preserves each policy's existing ownership, friendship, and block checks.
-- It lets Postgres evaluate auth.uid() as an initPlan instead of per row.

ALTER POLICY "Users manage their own AI conversations"
ON public.ai_conversations
USING ((SELECT auth.uid()) = user_id)
WITH CHECK ((SELECT auth.uid()) = user_id);

ALTER POLICY "Users manage their own AI messages"
ON public.ai_messages
USING (
  (SELECT auth.uid()) = user_id
  AND EXISTS (
    SELECT 1
    FROM public.ai_conversations AS c
    WHERE c.id = ai_messages.conversation_id
      AND c.user_id = (SELECT auth.uid())
  )
)
WITH CHECK (
  (SELECT auth.uid()) = user_id
  AND EXISTS (
    SELECT 1
    FROM public.ai_conversations AS c
    WHERE c.id = ai_messages.conversation_id
      AND c.user_id = (SELECT auth.uid())
  )
);

ALTER POLICY "friends can receive call signals"
ON public.arcade_call_signals
USING (
  recipient_id = (SELECT auth.uid())
  AND EXISTS (
    SELECT 1
    FROM public.arcade_friendships AS f
    WHERE f.user_low = LEAST(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
      AND f.user_high = GREATEST(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.arcade_user_blocks AS b
    WHERE (b.blocker_id = arcade_call_signals.sender_id AND b.blocked_id = arcade_call_signals.recipient_id)
       OR (b.blocker_id = arcade_call_signals.recipient_id AND b.blocked_id = arcade_call_signals.sender_id)
  )
);

ALTER POLICY "friends can send call signals"
ON public.arcade_call_signals
WITH CHECK (
  sender_id = (SELECT auth.uid())
  AND EXISTS (
    SELECT 1
    FROM public.arcade_friendships AS f
    WHERE f.user_low = LEAST(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
      AND f.user_high = GREATEST(arcade_call_signals.sender_id, arcade_call_signals.recipient_id)
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.arcade_user_blocks AS b
    WHERE (b.blocker_id = arcade_call_signals.sender_id AND b.blocked_id = arcade_call_signals.recipient_id)
       OR (b.blocker_id = arcade_call_signals.recipient_id AND b.blocked_id = arcade_call_signals.sender_id)
  )
);

ALTER POLICY "friends can read their chat messages"
ON public.arcade_chat_messages
USING (
  (
    sender_id = (SELECT auth.uid())
    OR recipient_id = (SELECT auth.uid())
  )
  AND EXISTS (
    SELECT 1
    FROM public.arcade_friendships AS f
    WHERE f.user_low = LEAST(arcade_chat_messages.sender_id, arcade_chat_messages.recipient_id)
      AND f.user_high = GREATEST(arcade_chat_messages.sender_id, arcade_chat_messages.recipient_id)
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.arcade_user_blocks AS b
    WHERE (b.blocker_id = arcade_chat_messages.sender_id AND b.blocked_id = arcade_chat_messages.recipient_id)
       OR (b.blocker_id = arcade_chat_messages.recipient_id AND b.blocked_id = arcade_chat_messages.sender_id)
  )
);

ALTER POLICY "chat participants can read friendship rows"
ON public.arcade_friendships
USING (
  (SELECT auth.uid()) = user_low
  OR (SELECT auth.uid()) = user_high
);

ALTER POLICY "chat participants can read relevant blocks"
ON public.arcade_user_blocks
USING (
  (SELECT auth.uid()) = blocker_id
  OR (SELECT auth.uid()) = blocked_id
);

ALTER POLICY "Players can read their own profile"
ON public.profiles
USING ((SELECT auth.uid()) = id);
