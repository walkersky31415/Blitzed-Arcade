import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST" && req.method !== "GET") {
    return json({ error: "Method not allowed" }, 405);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) return json({ error: "Sign-in required" }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    console.error("Missing Supabase runtime configuration");
    return json({ error: "Server configuration unavailable" }, 500);
  }

  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: { user }, error: authError } = await userClient.auth.getUser();
  if (authError || !user) return json({ error: "Invalid or expired session" }, 401);

  // Service-role access stays inside this Edge Function and is never returned to the browser.
  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  let payload: Record<string, unknown> = {};
  if (req.method === "POST") {
    try {
      const raw = await req.text();
      if (raw.length > 300_000) return json({ error: "Request too large" }, 413);
      payload = JSON.parse(raw);
      if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
        return json({ error: "JSON object required" }, 400);
      }
    } catch {
      return json({ error: "Invalid JSON" }, 400);
    }
  }

  const action = req.method === "GET"
    ? new URL(req.url).searchParams.get("action") || "profile"
    : String(payload.action || "");

  if (action === "admin_status") {
    const { data, error } = await admin.rpc("is_arcade_coin_admin", { p_user_id: user.id });
    if (error) {
      console.error("Admin status lookup failed", error.message);
      return json({ error: "Could not verify admin permissions" }, 500);
    }
    return json({ is_admin: data === true });
  }

  if (action === "admin_players" || action === "admin_adjust_coins") {
    const { data: allowed, error: permissionError } = await admin.rpc(
      "is_arcade_coin_admin",
      { p_user_id: user.id },
    );
    if (permissionError || allowed !== true) {
      return json({ error: "Admin permission required" }, 403);
    }

    if (action === "admin_players") {
      const search = typeof payload.search === "string" ? payload.search.trim().slice(0, 60) : "";
      let playersQuery = admin.from("profiles")
        .select("id, username, coins")
        .order("username", { ascending: true })
        .limit(100);
      if (search) playersQuery = playersQuery.ilike("username", `%${search.replace(/[,%_]/g, "")}%`);
      const { data: players, error: playersError } = await playersQuery;
      if (playersError) {
        console.error("Admin player lookup failed", playersError.message);
        return json({ error: "Could not load player accounts" }, 500);
      }
      const ids = (players || []).map((p) => p.id);
      const { data: wallets, error: walletsError } = ids.length
        ? await admin.from("arcade_wallets").select("user_id, balance").in("user_id", ids)
        : { data: [], error: null };
      if (walletsError) {
        console.error("Admin wallet lookup failed", walletsError.message);
        return json({ error: "Could not load player balances" }, 500);
      }
      const balances = new Map((wallets || []).map((w) => [w.user_id, Number(w.balance)]));
      return json({
        players: (players || []).map((p) => ({
          user_id: p.id,
          username: p.username || "Pilot",
          balance: balances.get(p.id) ?? Number(p.coins || 0),
        })),
      });
    }

    const targetUserId = typeof payload.target_user_id === "string" ? payload.target_user_id : "";
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    const delta = Number(payload.delta);
    const reason = typeof payload.reason === "string" ? payload.reason.trim() : "";
    if (!UUID_RE.test(targetUserId) || !UUID_RE.test(requestId) ||
        !Number.isSafeInteger(delta) || delta === 0 || Math.abs(delta) > 1000000 ||
        reason.length < 3 || reason.length > 160) {
      return json({ error: "Provide a player, a coin adjustment from 1 to 1,000,000, and a 3–160 character reason" }, 400);
    }
    const { data, error } = await admin.rpc("admin_adjust_arcade_coins", {
      p_actor_user_id: user.id,
      p_target_user_id: targetUserId,
      p_delta: delta,
      p_reason: reason,
      p_request_id: requestId,
    });
    if (error) {
      console.error("Admin coin adjustment failed", error.message);
      return json({ error: "Coin adjustment could not be completed" }, 500);
    }
    if (!data?.success) return json({ error: data?.error || "Coin adjustment declined" }, 409);
    return json(data);
  }

  if (action === "profile") {
    const [{ data: profile, error: profileError }, { data: wallet, error: walletError }] = await Promise.all([
      admin.from("profiles").select("id, username, coins, level, is_admin").eq("id", user.id).maybeSingle(),
      admin.from("arcade_wallets").select("balance").eq("user_id", user.id).maybeSingle(),
    ]);
    if (profileError || walletError) {
      console.error("Profile lookup failed", profileError?.message, walletError?.message);
      return json({ error: "Could not load player profile" }, 500);
    }
    if (profile && wallet) profile.coins = wallet.balance;
    return json({ user_id: user.id, profile });
  }

  if (action === "wallet") {
    const [{ data: wallet, error: walletError }, { data: transactions, error: txError }] = await Promise.all([
      admin.from("arcade_wallets").select("balance, updated_at").eq("user_id", user.id).maybeSingle(),
      admin.from("arcade_wallet_transactions").select("amount, reason, item_id, created_at")
        .eq("user_id", user.id).order("created_at", { ascending: false }).limit(20),
    ]);
    if (walletError || txError) {
      console.error("Wallet lookup failed", walletError?.message, txError?.message);
      return json({ error: "Could not load wallet" }, 500);
    }
    return json({ wallet, transactions: transactions || [] });
  }

  if (action === "wallet_prestige_reset") {
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!UUID_RE.test(requestId)) return json({ error: "A valid prestige reset request is required" }, 400);
    const { data, error } = await admin.rpc("prestige_reset_arcade_wallet", {
      p_user_id: user.id,
      p_request_id: requestId,
    });
    if (error) {
      console.error("Prestige wallet reset failed", error.message);
      return json({ error: "Prestige reset could not be completed" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  if (action === "wallet_spend") {
    const amount = Number(payload.amount);
    const itemId = typeof payload.item_id === "string" ? payload.item_id : "";
    const reason = typeof payload.reason === "string" ? payload.reason.trim() : "";
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!Number.isSafeInteger(amount) || amount < 1 || amount > 1000000000000 ||
        !/^[a-z0-9_]{1,64}$/.test(itemId) || !UUID_RE.test(requestId) ||
        reason.length < 3 || reason.length > 60) {
      return json({ error: "A valid wallet purchase is required" }, 400);
    }
    const { data, error } = await admin.rpc("spend_arcade_coins", {
      p_user_id: user.id,
      p_amount: amount,
      p_item_id: itemId,
      p_reason: reason,
      p_request_id: requestId,
    });
    if (error) {
      console.error("Wallet purchase failed", error.message);
      return json({ error: "Wallet purchase could not be completed" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  if (action === "inventory") {
    const { data, error } = await admin.from("arcade_inventory")
      .select("item_id, acquired_at").eq("user_id", user.id).order("acquired_at", { ascending: true });
    if (error) {
      console.error("Inventory lookup failed", error.message);
      return json({ error: "Could not load inventory" }, 500);
    }
    return json({ items: data || [] });
  }

  if (action === "shop_catalog") {
    const { data, error } = await admin.from("arcade_shop_catalog")
      .select("item_id, display_name, category, price").eq("active", true)
      .order("category").order("price");
    if (error) {
      console.error("Shop catalog lookup failed", error.message);
      return json({ error: "Could not load shop catalog" }, 500);
    }
    return json({ items: data || [] });
  }

  if (action === "math_question") {
    const { data, error } = await admin.rpc("issue_arcade_math_question", {
      p_user_id: user.id,
    });
    if (error) {
      console.error("Math question issue failed", error.message);
      return json({ error: "Could not create a Math Quiz question" }, 500);
    }
    if (!data?.success) return json(data, 429);
    return json(data);
  }

  if (action === "math_answer") {
    const challengeId = typeof payload.challenge_id === "string" ? payload.challenge_id : "";
    const answer = typeof payload.answer === "string" ? payload.answer.trim() : "";
    if (!UUID_RE.test(challengeId) || !/^-?\d{1,6}$/.test(answer)) {
      return json({ error: "A valid challenge_id and numeric answer are required" }, 400);
    }
    const { data, error } = await admin.rpc("answer_arcade_math_question", {
      p_user_id: user.id,
      p_challenge_id: challengeId,
      p_answer: answer,
    });
    if (error) {
      console.error("Math answer validation failed", error.message);
      return json({ error: "Could not validate the Math Quiz answer" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  if (action === "score_start") {
    const gameId = typeof payload.game_id === "string" ? payload.game_id : "";
    if (!["space_dodger", "meteor_mayhem"].includes(gameId) && !/^boss_(?:[0-9]|1[0-5])$/.test(gameId) && !/^new_world_(?:[0-9]|10|11)$/.test(gameId)) return json({ error: "This game is not enabled for ranked scores yet" }, 400);
    const { data, error } = await admin.rpc("issue_arcade_score_session", { p_user_id: user.id, p_game_id: gameId });
    if (error) {
      console.error("Score session issue failed", error.message);
      return json({ error: "Could not start a ranked score session" }, 500);
    }
    if (!data?.success) return json(data, 429);
    return json(data);
  }

  if (action === "score_submit") {
    const sessionId = typeof payload.session_id === "string" ? payload.session_id : "";
    const score = Number(payload.score);
    if (!UUID_RE.test(sessionId) || !Number.isSafeInteger(score) || score < 0 || score > 10000000) {
      return json({ error: "A valid session_id and whole-number score are required" }, 400);
    }
    const { data, error } = await admin.rpc("submit_arcade_score", {
      p_user_id: user.id,
      p_session_id: sessionId,
      p_score: score,
    });
    if (error) {
      console.error("Score submission failed", error.message);
      return json({ error: "Could not validate this score" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  if (action === "new_world_score_submit") {
    const sessionId = typeof payload.session_id === "string" ? payload.session_id : "";
    const score = Number(payload.score);
    if (!UUID_RE.test(sessionId) || !Number.isSafeInteger(score) || score < 0 || score > 10000000) {
      return json({ error: "A valid new-world session and whole-number score are required" }, 400);
    }
    const { data, error } = await admin.rpc("submit_new_world_score", {
      p_user_id: user.id,
      p_session_id: sessionId,
      p_score: score,
    });
    if (error) {
      console.error("New-world score submission failed", error.message);
      return json({ error: "Could not validate this new-world score" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  if (action === "wallet_reward") {
    const source = typeof payload.source === "string" ? payload.source : "";
    const amount = Number(payload.amount);
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!/^[a-z_]{1,24}$/.test(source) || !UUID_RE.test(requestId) ||
        !Number.isSafeInteger(amount) || amount < 1 || amount > 100000) {
      return json({ error: "A valid game reward request is required" }, 400);
    }
    const { data, error } = await admin.rpc("grant_arcade_game_reward", {
      p_user_id: user.id,
      p_source: source,
      p_amount: amount,
      p_request_id: requestId,
    });
    if (error) {
      console.error("Game wallet reward failed", error.message);
      return json({ error: "Could not credit this game reward" }, 500);
    }
    if (!data?.success) return json(data, 429);
    return json(data);
  }

  if (action === "purchase_item") {
    const itemId = typeof payload.item_id === "string" ? payload.item_id : "";
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!/^[a-z0-9_]{1,64}$/.test(itemId) || !UUID_RE.test(requestId)) {
      return json({ error: "A valid item_id and unique request_id are required" }, 400);
    }
    const { data, error } = await admin.rpc("purchase_arcade_item", {
      p_user_id: user.id,
      p_item_id: itemId,
      p_request_id: requestId,
    });
    if (error) {
      console.error("Purchase transaction failed", error.message);
      return json({ error: "Purchase could not be completed" }, 500);
    }
    if (!data?.success) return json({ error: data?.error || "Purchase declined" }, 409);
    return json(data);
  }

  if (action === "leaderboard") {
    const gameId = req.method === "GET"
      ? new URL(req.url).searchParams.get("game_id")
      : (typeof payload.game_id === "string" ? payload.game_id : null);
    if (gameId && !/^[a-z0-9_-]{1,48}$/i.test(gameId)) {
      return json({ error: "Invalid game_id" }, 400);
    }
    let query = admin.from("arcade_verified_scores")
      .select("user_id, game_id, score, achieved_at")
      .order("score", { ascending: false }).order("achieved_at", { ascending: true }).limit(50);
    if (gameId) query = query.eq("game_id", gameId);
    const { data: scores, error } = await query;
    if (error) {
      console.error("Leaderboard lookup failed", error.message);
      return json({ error: "Could not load leaderboard" }, 500);
    }
    // Keep only each pilot's best score for the selected game.
    const bestByUser = new Map();
    for (const row of scores || []) {
      const previous = bestByUser.get(row.user_id);
      if (!previous || Number(row.score) > Number(previous.score)) bestByUser.set(row.user_id, row);
    }
    const bestScores = [...bestByUser.values()]
      .sort((a, b) => Number(b.score) - Number(a.score))
      .slice(0, 50);
    const ids = bestScores.map((row) => row.user_id);
    const { data: profiles, error: namesError } = ids.length
      ? await admin.from("profiles").select("id, username").in("id", ids)
      : { data: [], error: null };
    if (namesError) {
      console.error("Leaderboard player lookup failed", namesError.message);
      return json({ error: "Could not load leaderboard players" }, 500);
    }
    const names = new Map((profiles || []).map((p) => [p.id, p.username || "Pilot"]));
    return json({ game_id: gameId || "all", scores: bestScores.map((row) => ({
      username: names.get(row.user_id) || "Pilot",
      game_id: row.game_id,
      score: row.score,
      achieved_at: row.achieved_at,
    })) });
  }

  if (action === "save_game") {
    const saveData = payload.save_data;
    if (saveData === undefined || saveData === null ||
        typeof saveData !== "object" || Array.isArray(saveData)) {
      return json({ error: "save_data must be a JSON object" }, 400);
    }
    const { error } = await userClient.from("game_saves").upsert({
      user_id: user.id,
      save_data: saveData,
      updated_at: new Date().toISOString(),
    }, { onConflict: "user_id" });
    if (error) {
      console.error("Game save failed:", error.message);
      return json({ error: "Could not save game progress" }, 500);
    }
    return json({
      success: true,
      message: "Game progress saved",
      note: "Save data is player-controlled; wallet balances and verified leaderboard scores are stored separately.",
    });
  }

  return json({ error: "Unknown action" }, 400);
});
