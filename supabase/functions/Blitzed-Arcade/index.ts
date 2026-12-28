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

  const authHeader = req.headers.get("Authorization") || "";
  const token = /^Bearer\\s+(.+)$/i.exec(authHeader)?.[1]?.trim() || "";
  if (!token) return json({ error: "Sign-in required" }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    console.error("Missing Supabase runtime configuration");
    return json({ error: "Server configuration unavailable" }, 500);
  }

  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: `Bearer ${token}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: { user }, error: authError } = await userClient.auth.getUser(token);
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

  // Paid-admin authorization is derived from server-owned subscription rows, never browser metadata.
  const getModeratorContext = async () => {
    const { data: owner, error: ownerError } = await admin.rpc("is_arcade_coin_admin", { p_user_id: user.id });
    if (ownerError) throw new Error("Could not verify moderator permissions");
    if (owner === true) return { owner: true, rank: 4, tier: "owner" };
    const { data: row, error } = await admin.from("arcade_admin_tiers")
      .select("tier,status,billing_type,next_billing_at").eq("user_id", user.id).maybeSingle();
    if (error) throw new Error("Could not verify paid admin subscription");
    const active = row?.status === "active" &&
      (row?.billing_type === "one_time" || (!!row?.next_billing_at && Date.parse(row.next_billing_at) > Date.now()));
    const ranks: Record<string, number> = { lite: 1, pro: 2, ultimate: 3 };
    return { owner: false, rank: active ? (row?.tier === "admin_owner" ? 2 : 1) : 0, tier: active ? row?.tier : null };
  };

  const allowedWhileBanned = ["profile", "wallet", "inventory", "admin_status", "admin_tier_status", "moderation_status", "report_player"];
  if (!allowedWhileBanned.includes(action)) {
    const { data: ownerCheck, error: ownerCheckError } = await admin.rpc("is_arcade_coin_admin", { p_user_id: user.id });
    if (ownerCheckError) return json({ error: "Could not verify account status" }, 500);
    if (ownerCheck !== true) {
      const { data: restrictions, error: restrictionError } = await admin.from("arcade_moderation_actions")
        .select("action_type,reason,expires_at,created_at")
        .eq("user_id", user.id).in("action_type", ["mute", "ban"]).is("revoked_at", null)
        .order("created_at", { ascending: false }).limit(20);
      if (restrictionError) return json({ error: "Could not verify account restrictions" }, 500);
      const activeBan = (restrictions || []).find((r) => r.action_type === "ban" && (!r.expires_at || Date.parse(r.expires_at) > Date.now()));
      if (activeBan) return json({ error: "Your account is suspended. " + activeBan.reason, suspended_until: activeBan.expires_at || null }, 403);
    }
  }

  if (action === "moderation_status") {
    const { data: rows, error } = await admin.from("arcade_moderation_actions")
      .select("action_type,reason,created_at,expires_at")
      .eq("user_id", user.id).is("revoked_at", null)
      .order("created_at", { ascending: false }).limit(20);
    if (error) return json({ error: "Could not load moderation status" }, 500);
    const active = (rows || []).filter((r) => !r.expires_at || Date.parse(r.expires_at) > Date.now());
    return json({
      muted: active.some((r) => r.action_type === "mute"),
      banned: active.some((r) => r.action_type === "ban"),
      restrictions: active.filter((r) => ["mute", "ban"].includes(r.action_type)),
      warnings: (rows || []).filter((r) => r.action_type === "warning").slice(0, 5)
    });
  }

  if (action === "report_player") {
    const targetId = typeof payload.target_user_id === "string" ? payload.target_user_id : "";
    const category = typeof payload.category === "string" ? payload.category : "";
    const details = typeof payload.details === "string" ? payload.details.trim() : "";
    if (!UUID_RE.test(targetId) || targetId === user.id ||
        !["chat", "harassment", "cheating", "impersonation", "other"].includes(category) ||
        details.length < 5 || details.length > 1000) {
      return json({ error: "Choose a valid player, report category and 5–1,000 character explanation" }, 400);
    }
    const { count, error: countError } = await admin.from("arcade_player_reports")
      .select("id", { count: "exact", head: true }).eq("reporter_id", user.id)
      .gte("created_at", new Date(Date.now() - 86400000).toISOString());
    if (countError) return json({ error: "Could not check report limit" }, 500);
    if ((count || 0) >= 3) return json({ error: "You can submit up to 3 reports per day" }, 429);
    const { data: target, error: targetError } = await admin.from("profiles").select("id").eq("id", targetId).maybeSingle();
    if (targetError || !target) return json({ error: "Player account not found" }, 404);
    const { data, error } = await admin.from("arcade_player_reports").insert({
      reporter_id: user.id, target_id: targetId, category, details
    }).select("id").single();
    if (error) return json({ error: "Could not submit report" }, 500);
    return json({ success: true, report_id: data.id });
  }

  if (action.startsWith("admin_moderation_") || action === "admin_reports" || action === "admin_report_update") {
    let moderator;
    try { moderator = await getModeratorContext(); }
    catch (e) { return json({ error: e instanceof Error ? e.message : "Could not verify moderator" }, 500); }
    if (moderator.rank < 1) return json({ error: "An active Admin tier is required" }, 403);

    const targetRank = async (targetId: string) => {
      const { data: ownerTarget, error: ownerError } = await admin.rpc("is_arcade_coin_admin", { p_user_id: targetId });
      if (ownerError) throw new Error("Could not verify target permissions");
      if (ownerTarget === true) return 4;
      const { data: row, error } = await admin.from("arcade_admin_tiers")
        .select("tier,status,billing_type,next_billing_at").eq("user_id", targetId).maybeSingle();
      if (error) throw new Error("Could not verify target tier");
      const active = row?.status === "active" &&
        (row?.billing_type === "one_time" || (!!row?.next_billing_at && Date.parse(row.next_billing_at) > Date.now()));
      return active ? (row?.tier === "admin_owner" ? 2 : 1) : 0;
    };

    if (action === "admin_moderation_players") {
      const search = typeof payload.search === "string" ? payload.search.trim().slice(0, 50) : "";
      let query = admin.from("profiles").select("id,username,level,coins,created_at,last_seen_at")
        .order("username", { ascending: true }).limit(100);
      if (search) query = query.ilike("username", `%${search.replace(/[,%_*]/g, "")}%`);
      const { data: players, error } = await query;
      if (error) return json({ error: "Could not load player profiles" }, 500);
      const ids = (players || []).map((p) => p.id);
      const [{ data: tiers }, { data: actions }] = await Promise.all([
        ids.length ? admin.from("arcade_admin_tiers").select("user_id,tier,status,billing_type,next_billing_at").in("user_id", ids) : Promise.resolve({ data: [] }),
        ids.length ? admin.from("arcade_moderation_actions").select("user_id,action_type,reason,expires_at,created_at").in("user_id", ids).is("revoked_at", null).order("created_at", { ascending: false }) : Promise.resolve({ data: [] })
      ]);
      const active = (actions || []).filter((a) => !a.expires_at || Date.parse(a.expires_at) > Date.now());
      const tierById = new Map((tiers || []).map((t) => [t.user_id, t]));
      return json({ tier: moderator.tier, owner: moderator.owner, players: (players || []).map((p) => ({
        user_id: p.id, username: p.username || "Player", level: p.level, coins: Number(p.coins || 0),
        created_at: p.created_at, last_seen_at: p.last_seen_at,
        admin_tier: tierById.get(p.id)?.status === "active" ? tierById.get(p.id)?.tier : null,
        restrictions: active.filter((a) => a.user_id === p.id && ["mute", "ban"].includes(a.action_type))
          .map((a) => ({ type: a.action_type, reason: a.reason, expires_at: a.expires_at })),
        warnings: active.filter((a) => a.user_id === p.id && a.action_type === "warning").length
      })) });
    }

    if (action === "admin_reports") {
      const { data: reports, error } = await admin.from("arcade_player_reports")
        .select("id,reporter_id,target_id,category,details,status,created_at")
        .order("created_at", { ascending: false }).limit(100);
      if (error) return json({ error: "Could not load player reports" }, 500);
      const ids = [...new Set((reports || []).flatMap((r) => [r.reporter_id, r.target_id]))];
      const { data: profiles } = ids.length ? await admin.from("profiles").select("id,username").in("id", ids) : { data: [] };
      const names = new Map((profiles || []).map((p) => [p.id, p.username || "Player"]));
      return json({ reports: (reports || []).map((r) => ({
        ...r, reporter_name: names.get(r.reporter_id) || "Player", target_name: names.get(r.target_id) || "Player"
      })) });
    }

    if (action === "admin_report_update") {
      if (moderator.rank < 1) return json({ error: "An active Admin tier is required to handle reports" }, 403);
      const reportId = typeof payload.report_id === "string" ? payload.report_id : "";
      const status = typeof payload.status === "string" ? payload.status : "";
      if (!UUID_RE.test(reportId) || !["reviewing", "resolved", "dismissed"].includes(status)) return json({ error: "Invalid report update" }, 400);
      const { data, error } = await admin.from("arcade_player_reports").update({
        status, reviewed_by: user.id, reviewed_at: new Date().toISOString()
      }).eq("id", reportId).select("id,status").maybeSingle();
      if (error || !data) return json({ error: "Could not update this report" }, 500);
      await admin.from("arcade_moderation_audit").insert({
        actor_user_id: user.id, action_type: "report_" + status, details: { report_id: reportId }
      });
      return json({ success: true, report: data });
    }

    if (action === "admin_moderation_stats") {
      if (moderator.rank < 1) return json({ error: "An active Admin tier is required for server statistics" }, 403);
      const [{ count: players }, { count: online }, { count: openReports }, { data: banRows }] = await Promise.all([
        admin.from("profiles").select("id", { count: "exact", head: true }),
        admin.from("profiles").select("id", { count: "exact", head: true }).gte("last_seen_at", new Date(Date.now()-180000).toISOString()),
        admin.from("arcade_player_reports").select("id", { count: "exact", head: true }).eq("status", "open"),
        admin.from("arcade_moderation_actions").select("id,expires_at").eq("action_type", "ban").is("revoked_at", null)
      ]);
      const activeBans = (banRows || []).filter((b) => !b.expires_at || Date.parse(b.expires_at) > Date.now()).length;
      return json({ players: players || 0, online: online || 0, open_reports: openReports || 0, active_bans: activeBans });
    }

    if (action === "admin_moderation_transactions") {
      if (moderator.rank < 1) return json({ error: "An active Admin tier is required to view coin transactions" }, 403);
      const targetId = typeof payload.target_user_id === "string" ? payload.target_user_id : "";
      if (!UUID_RE.test(targetId)) return json({ error: "Choose a valid player" }, 400);
      const { data, error } = await admin.from("arcade_wallet_transactions")
        .select("amount,reason,item_id,created_at").eq("user_id", targetId)
        .order("created_at", { ascending: false }).limit(50);
      if (error) return json({ error: "Could not load coin transaction history" }, 500);
      return json({ transactions: data || [] });
    }

    if (action === "admin_moderation_chat") {
      const targetId = typeof payload.target_user_id === "string" ? payload.target_user_id : "";
      if (!UUID_RE.test(targetId)) return json({ error: "Choose a valid player" }, 400);
      const { data, error } = await admin.from("arcade_chat_messages")
        .select("id,sender_id,recipient_id,content,created_at")
        .or(`sender_id.eq.${targetId},recipient_id.eq.${targetId}`)
        .order("created_at", { ascending: false }).limit(100);
      if (error) return json({ error: "Could not load chat history" }, 500);
      return json({ messages: data || [] });
    }

    if (action === "admin_moderation_action") {
      const targetId = typeof payload.target_user_id === "string" ? payload.target_user_id : "";
      const kind = typeof payload.moderation_action === "string" ? payload.moderation_action : "";
      const reason = typeof payload.reason === "string" ? payload.reason.trim() : "";
      const durationHours = Number(payload.duration_hours || 0);
      if (!UUID_RE.test(targetId) || targetId === user.id || reason.length < 3 || reason.length > 500) {
        return json({ error: "Choose another player and enter a 3–500 character reason" }, 400);
      }
      const minimumRank: Record<string, number> = {
        warn: 1, mute: 1, unmute: 1, temp_ban: 1, long_ban: 1, unban: 1, delete_message: 1
      };
      if (!minimumRank[kind] || moderator.rank < minimumRank[kind]) return json({ error: "Your Admin tier does not include this action" }, 403);
      let rankOfTarget = 0;
      try { rankOfTarget = await targetRank(targetId); }
      catch (e) { return json({ error: e instanceof Error ? e.message : "Could not verify target" }, 500); }
      if (rankOfTarget >= moderator.rank) return json({ error: "You can only moderate players with a lower admin tier than yours" }, 403);
      if (kind === "temp_ban" && (!Number.isInteger(durationHours) || durationHours < 1 || durationHours > 168)) return json({ error: "Pro bans must be between 1 hour and 7 days" }, 400);
      if (kind === "long_ban" && (moderator.rank < 2 || !Number.isInteger(durationHours) || durationHours < 169 || durationHours > 2160)) return json({ error: "Only Admin Owner can issue bans longer than 7 days, up to 90 days" }, 403);

      let auditDetails: Record<string, unknown> = { moderation_action: kind };
      if (kind === "delete_message") {
        const messageId = typeof payload.message_id === "string" ? payload.message_id : "";
        if (!UUID_RE.test(messageId)) return json({ error: "Choose a valid chat message" }, 400);
        const { data: msg, error: msgError } = await admin.from("arcade_chat_messages").select("id,sender_id,recipient_id").eq("id", messageId).maybeSingle();
        if (msgError || !msg || (msg.sender_id !== targetId && msg.recipient_id !== targetId)) return json({ error: "Message not found for this player" }, 404);
        const { error } = await admin.from("arcade_chat_messages").delete().eq("id", messageId);
        if (error) return json({ error: "Could not remove chat message" }, 500);
        auditDetails.message_id = messageId;
      } else if (["unmute", "unban"].includes(kind)) {
        const type = kind === "unmute" ? "mute" : "ban";
        const { error } = await admin.from("arcade_moderation_actions").update({
          revoked_at: new Date().toISOString(), revoked_by: user.id
        }).eq("user_id", targetId).eq("action_type", type).is("revoked_at", null);
        if (error) return json({ error: "Could not lift this restriction" }, 500);
      } else {
        const type = kind === "warn" ? "warning" : kind === "mute" ? "mute" : "ban";
        const expiresAt = kind === "mute" ? new Date(Date.now() + 24*3600000).toISOString()
          : kind === "temp_ban" || kind === "long_ban" ? new Date(Date.now() + durationHours*3600000).toISOString() : null;
        const { error } = await admin.from("arcade_moderation_actions").insert({
          user_id: targetId, action_type: type, reason, actor_user_id: user.id, expires_at: expiresAt
        });
        if (error) return json({ error: "Could not apply moderation action" }, 500);
        auditDetails.expires_at = expiresAt;
      }
      const { error: auditError } = await admin.from("arcade_moderation_audit").insert({
        actor_user_id: user.id, target_user_id: targetId, action_type: kind, reason, details: auditDetails
      });
      if (auditError) console.error("Moderation audit insert failed", auditError.message);
      return json({ success: true, action: kind });
    }
  }

  if (action === "admin_moderation_audit") {
    const { data: owner, error } = await admin.rpc("is_arcade_coin_admin", { p_user_id: user.id });
    if (error || owner !== true) return json({ error: "Owner-only audit access" }, 403);
    const { data, error: auditError } = await admin.from("arcade_moderation_audit")
      .select("actor_user_id,target_user_id,action_type,reason,details,created_at")
      .order("created_at", { ascending: false }).limit(200);
    if (auditError) return json({ error: "Could not load moderation audit log" }, 500);
    return json({ entries: data || [] });
  }


  if (action === "admin_owner_coin_request") {
    let moderator;
    try { moderator = await getModeratorContext(); } catch { return json({ error: "Could not verify Admin Owner permissions" }, 500); }
    if (moderator.rank < 2) return json({ error: "Admin Owner tier is required" }, 403);
    const username = typeof payload.target_username === "string" ? payload.target_username.trim() : "";
    const direction = String(payload.direction || "");
    const amount = Number(payload.amount);
    const reason = typeof payload.reason === "string" ? payload.reason.trim() : "";
    if (!username || username.length > 40 || !["add","remove"].includes(direction) ||
        !Number.isSafeInteger(amount) || amount < 1 || amount > 1000000000000 ||
        reason.length < 3 || reason.length > 300) return json({ error: "Enter a player username, valid coin amount and 3–300 character reason" }, 400);
    const { data: target, error: targetError } = await admin.from("profiles").select("id,username")
      .ilike("username", username).limit(2);
    if (targetError || !target?.length) return json({ error: "Player not found. Check the exact username." }, 404);
    if (target.length > 1) return json({ error: "More than one player has that username. Ask the player for their exact unique username." }, 409);
    const targetId = target[0].id;
    const { data: isOwner, error: ownerError } = await admin.rpc("is_arcade_coin_admin", { p_user_id: targetId });
    if (ownerError) return json({ error: "Could not verify target account" }, 500);
    if (isOwner) return json({ error: "Coin requests cannot target the true Owner account" }, 403);
    const { data: request, error } = await admin.from("arcade_admin_coin_requests").insert({
      requester_id: user.id, target_user_id: targetId, direction, amount, reason
    }).select("id").single();
    if (error) return json({ error: "Could not send coin request to the Owner" }, 500);
    return json({ success: true, request_id: request.id, target_username: target[0].username });
  }

  if (action === "owner_coin_requests" || action === "owner_coin_request_decide") {
    const { data: owner, error: ownerError } = await admin.rpc("is_arcade_coin_admin", { p_user_id: user.id });
    if (ownerError || owner !== true) return json({ error: "Only the true Owner can view or decide coin requests" }, 403);
    if (action === "owner_coin_requests") {
      const { data: requests, error } = await admin.from("arcade_admin_coin_requests")
        .select("id,requester_id,target_user_id,direction,amount,reason,status,created_at")
        .eq("status","pending").order("created_at",{ascending:true}).limit(100);
      if (error) return json({ error: "Could not load pending coin requests" }, 500);
      const ids = [...new Set((requests || []).flatMap(r => [r.requester_id,r.target_user_id]))];
      const { data: profiles } = ids.length ? await admin.from("profiles").select("id,username").in("id",ids) : { data: [] };
      const names = new Map((profiles || []).map(p => [p.id,p.username || "Player"]));
      return json({ requests: (requests || []).map(r => ({...r, requester_username:names.get(r.requester_id)||"Admin Owner", target_username:names.get(r.target_user_id)||"Player"})) });
    }
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    const decision = String(payload.decision || "");
    if (!UUID_RE.test(requestId) || !["approve","deny"].includes(decision)) return json({ error: "Invalid coin request decision" }, 400);
    const { data, error } = await admin.rpc("decide_arcade_admin_coin_request", {
      p_request_id: requestId, p_owner_id: user.id, p_decision: decision
    });
    if (error) return json({ error: error.message || "Could not process coin request" }, 409);
    return json(data);
  }

  if (action === "admin_tier_status") {
    const { data: owner, error: ownerError } = await admin.rpc("is_arcade_coin_admin", { p_user_id: user.id });
    if (ownerError) {
      console.error("Admin tier owner lookup failed", ownerError.message);
      return json({ error: "Could not verify admin tier status" }, 500);
    }
    const { data: row, error: tierError } = await admin.from("arcade_admin_tiers")
      .select("tier,status,next_billing_at,billing_type").eq("user_id", user.id).maybeSingle();
    if (tierError) {
      console.error("Admin tier lookup failed", tierError.message);
      return json({ error: "Could not load admin tier" }, 500);
    }
    const active = row?.status === "active" && (row?.billing_type === "one_time" || (!!row?.next_billing_at && Date.parse(row.next_billing_at) > Date.now()));
    const monthlyFees = { lite: 250000000, pro: 750000000, ultimate: 1500000000 };
    return json({
      is_owner: owner === true,
      tier: owner === true ? "ultimate" : (active ? row?.tier : null),
      status: owner === true ? "owner" : (active ? "active" : (row ? "expired" : "none")),
      next_billing_at: active ? row?.next_billing_at : null,
      billing_type: active ? (row?.billing_type || "monthly") : null,
      monthly_fee: active && row?.billing_type !== "one_time" ? monthlyFees[row?.tier as keyof typeof monthlyFees] : 0
    });
  }

  if (action === "admin_tier_purchase_once") {
    const tier = typeof payload.tier === "string" ? payload.tier.toLowerCase() : "";
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!["lite", "pro", "ultimate", "admin_owner"].includes(tier) || !UUID_RE.test(requestId)) {
      return json({ error: "Choose a valid admin tier and try again" }, 400);
    }
    const { data, error } = await admin.rpc("purchase_arcade_admin_tier_once", {
      p_user_id: user.id, p_tier: tier, p_request_id: requestId,
    });
    if (error) {
      console.error("One-time admin tier purchase failed", error.message);
      return json({ error: "One-time admin tier purchase could not be completed" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  if (action === "admin_tier_purchase") {
    const { data: currentTier, error: currentTierError } = await admin.from("arcade_admin_tiers")
      .select("tier,status,billing_type").eq("user_id", user.id).maybeSingle();
    if (currentTierError) return json({ error: "Could not verify your current admin tier" }, 500);
    if (currentTier?.status === "active" && currentTier?.billing_type === "one_time") {
      return json({ error: "You already own a permanent admin tier. Use a one-time coin upgrade instead." }, 409);
    }
    const tier = typeof payload.tier === "string" ? payload.tier.toLowerCase() : "";
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!["lite", "pro", "ultimate"].includes(tier) || !UUID_RE.test(requestId)) {
      return json({ error: "Choose a valid admin tier and try again" }, 400);
    }
    const { data, error } = await admin.rpc("purchase_arcade_admin_tier", {
      p_user_id: user.id,
      p_tier: tier,
      p_request_id: requestId,
    });
    if (error) {
      console.error("Admin tier purchase failed", error.message);
      return json({ error: "Admin tier purchase could not be completed" }, 500);
    }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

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


  if (action === "presence_ping") {
    const { error } = await admin.from("profiles").update({ last_seen_at: new Date().toISOString() }).eq("id", user.id);
    if (error) return json({ error: "Could not update online status" }, 500);
    return json({ success: true });
  }

  if (action === "friend_search") {
    const term = typeof payload.username === "string" ? payload.username.trim().replace(/^@/, "") : "";
    if (term.length < 2 || term.length > 16 || !/^[a-zA-Z0-9_ .-]+$/.test(term)) return json({ error: "Enter a username with 2–16 characters" }, 400);
    const { data: players, error } = await admin.from("profiles").select("id, username, level").ilike("username", `%${term}%`).neq("id", user.id).limit(12);
    if (error) return json({ error: "Player search failed" }, 500);
    const ids = (players || []).map((p) => p.id);
    const { data: existing, error: friendError } = ids.length
      ? await admin.from("arcade_friendships").select("user_low, user_high").or(`user_low.eq.${user.id},user_high.eq.${user.id}`)
      : { data: [], error: null };
    if (friendError) return json({ error: "Could not check existing friendships" }, 500);
    const friendIds = new Set((existing || []).map((f) => f.user_low === user.id ? f.user_high : f.user_low));
    return json({ players: (players || []).map((p) => ({ user_id: p.id, username: p.username, level: p.level, is_friend: friendIds.has(p.id) })) });
  }

  if (action === "friend_send") {
    const username = typeof payload.username === "string" ? payload.username.trim() : "";
    if (username.length < 3 || username.length > 16) return json({ error: "Enter a valid username" }, 400);
    const { data: target, error: targetError } = await admin.from("profiles").select("id, username").ilike("username", username).maybeSingle();
    if (targetError || !target) return json({ error: "No player found with that username" }, 404);
    if (target.id === user.id) return json({ error: "You cannot add yourself" }, 400);
    const low = user.id < target.id ? user.id : target.id, high = user.id < target.id ? target.id : user.id;
    const [{ data: blocked }, { data: friendship }] = await Promise.all([
      admin.from("arcade_user_blocks").select("blocker_id").or(`and(blocker_id.eq.${user.id},blocked_id.eq.${target.id}),and(blocker_id.eq.${target.id},blocked_id.eq.${user.id})`).limit(1),
      admin.from("arcade_friendships").select("user_low").eq("user_low", low).eq("user_high", high).maybeSingle()
    ]);
    if (blocked?.length) return json({ error: "Friend requests are unavailable for this player" }, 409);
    if (friendship) return json({ error: "You are already friends" }, 409);
    const { data: reverse } = await admin.from("arcade_friend_requests").select("id").eq("sender_id", target.id).eq("receiver_id", user.id).eq("status", "pending").maybeSingle();
    if (reverse) return json({ error: "This player has already sent you a request. Accept it in Incoming Requests." }, 409);
    const { error } = await admin.from("arcade_friend_requests").upsert({ sender_id: user.id, receiver_id: target.id, status: "pending", updated_at: new Date().toISOString() }, { onConflict: "sender_id,receiver_id" });
    if (error) return json({ error: "Could not send friend request" }, 500);
    return json({ success: true, username: target.username });
  }

  if (action === "friend_requests") {
    const [{ data: incoming, error: inError }, { data: outgoing, error: outError }] = await Promise.all([
      admin.from("arcade_friend_requests").select("id, sender_id, created_at").eq("receiver_id", user.id).eq("status", "pending").order("created_at", { ascending: false }).limit(50),
      admin.from("arcade_friend_requests").select("id, receiver_id, created_at").eq("sender_id", user.id).eq("status", "pending").order("created_at", { ascending: false }).limit(50)
    ]);
    if (inError || outError) return json({ error: "Could not load friend requests" }, 500);
    const ids = [...(incoming || []).map(x => x.sender_id), ...(outgoing || []).map(x => x.receiver_id)];
    const { data: profiles } = ids.length ? await admin.from("profiles").select("id, username, level").in("id", ids) : { data: [] };
    const byId = new Map((profiles || []).map(p => [p.id, p]));
    return json({
      incoming: (incoming || []).map(x => ({ request_id: x.id, user_id: x.sender_id, ...(byId.get(x.sender_id) || {}) })),
      outgoing: (outgoing || []).map(x => ({ request_id: x.id, user_id: x.receiver_id, ...(byId.get(x.receiver_id) || {}) }))
    });
  }

  if (action === "friend_respond") {
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    const decision = payload.decision;
    if (!UUID_RE.test(requestId) || !["accept", "decline", "cancel"].includes(String(decision))) return json({ error: "Invalid friend request action" }, 400);
    const { data: request, error: lookupError } = await admin.from("arcade_friend_requests").select("*").eq("id", requestId).eq("status", "pending").maybeSingle();
    if (lookupError || !request) return json({ error: "This request is no longer available" }, 404);
    const allowed = decision === "cancel" ? request.sender_id === user.id : request.receiver_id === user.id;
    if (!allowed) return json({ error: "You cannot change this request" }, 403);
    const status = decision === "accept" ? "accepted" : decision === "decline" ? "declined" : "cancelled";
    const { error } = await admin.from("arcade_friend_requests").update({ status, updated_at: new Date().toISOString() }).eq("id", requestId);
    if (error) return json({ error: "Could not update friend request" }, 500);
    if (decision === "accept") {
      const low = request.sender_id < request.receiver_id ? request.sender_id : request.receiver_id;
      const high = request.sender_id < request.receiver_id ? request.receiver_id : request.sender_id;
      const { error: addError } = await admin.from("arcade_friendships").upsert({ user_low: low, user_high: high }, { onConflict: "user_low,user_high" });
      if (addError) return json({ error: "Request accepted, but the friendship could not be created. Please refresh." }, 500);
    }
    return json({ success: true, status });
  }

  if (action === "friends_list") {
    const { data: links, error } = await admin.from("arcade_friendships").select("user_low,user_high,created_at").or(`user_low.eq.${user.id},user_high.eq.${user.id}`).order("created_at", { ascending: false });
    if (error) return json({ error: "Could not load friends" }, 500);
    const ids = (links || []).map(f => f.user_low === user.id ? f.user_high : f.user_low);
    const { data: profiles, error: pError } = ids.length ? await admin.from("profiles").select("id,username,level,last_seen_at").in("id", ids) : { data: [], error: null };
    if (pError) return json({ error: "Could not load friend profiles" }, 500);
    const byId = new Map((profiles || []).map(p => [p.id, p]));
    const friends = ids.map(id => {
      const p = byId.get(id) || {};
      return { user_id: id, username: p.username || "Player", level: p.level || 1, online: !!p.last_seen_at && Date.now() - new Date(p.last_seen_at).getTime() < 180000 };
    });
    return json({ friends });
  }

  if (action === "friend_remove" || action === "friend_block") {
    const targetId = typeof payload.user_id === "string" ? payload.user_id : "";
    if (!UUID_RE.test(targetId) || targetId === user.id) return json({ error: "Invalid player" }, 400);
    const low = user.id < targetId ? user.id : targetId, high = user.id < targetId ? targetId : user.id;
    if (action === "friend_block") {
      const { error } = await admin.from("arcade_user_blocks").upsert({ blocker_id: user.id, blocked_id: targetId }, { onConflict: "blocker_id,blocked_id" });
      if (error) return json({ error: "Could not block this player" }, 500);
      await admin.from("arcade_friend_requests").update({ status: "cancelled", updated_at: new Date().toISOString() }).or(`and(sender_id.eq.${user.id},receiver_id.eq.${targetId}),and(sender_id.eq.${targetId},receiver_id.eq.${user.id})`).eq("status", "pending");
    }
    const { error: removeError } = await admin.from("arcade_friendships").delete().eq("user_low", low).eq("user_high", high);
    if (removeError) return json({ error: "Could not update friendship" }, 500);
    return json({ success: true });
  }

  if (action === "friend_profile") {
    const targetId = typeof payload.user_id === "string" ? payload.user_id : "";
    if (!UUID_RE.test(targetId) || targetId === user.id) return json({ error: "Invalid player" }, 400);
    const low = user.id < targetId ? user.id : targetId, high = user.id < targetId ? targetId : user.id;
    const { data: friendship } = await admin.from("arcade_friendships").select("user_low").eq("user_low", low).eq("user_high", high).maybeSingle();
    if (!friendship) return json({ error: "You can only view profiles of accepted friends" }, 403);
    const [{ data: profile }, { data: scores }, { data: save }] = await Promise.all([
      admin.from("profiles").select("id,username,level").eq("id", targetId).maybeSingle(),
      admin.from("arcade_verified_scores").select("game_id,score").eq("user_id", targetId).order("score", { ascending: false }).limit(50),
      admin.from("game_saves").select("save_data").eq("user_id", targetId).maybeSingle()
    ]);
    const player = save?.save_data?.player || {};
    const bestByGame = new Map();
    for (const row of scores || []) bestByGame.set(row.game_id, Math.max(bestByGame.get(row.game_id) || 0, Number(row.score)));
    return json({ profile: { username: profile?.username || "Player", level: profile?.level || 1, best_score: Number(player.best || 0), total_score: Number(player.total || 0), runs: Number(player.runs || 0), achievements: Array.isArray(player.ach) ? player.ach.length : 0, top_scores: [...bestByGame.entries()].sort((a,b)=>b[1]-a[1]).slice(0,10).map(([game_id,score])=>({game_id,score})) } });
  }

  if (action === "friend_leaderboard") {
    const { data: links, error } = await admin.from("arcade_friendships").select("user_low,user_high").or(`user_low.eq.${user.id},user_high.eq.${user.id}`);
    if (error) return json({ error: "Could not load friend leaderboard" }, 500);
    const ids = [user.id, ...(links || []).map(f => f.user_low === user.id ? f.user_high : f.user_low)];
    const { data: scores, error: scoreError } = await admin.from("arcade_verified_scores").select("user_id,game_id,score").in("user_id", ids).order("score", { ascending: false }).limit(250);
    if (scoreError) return json({ error: "Could not load friend scores" }, 500);
    const { data: profiles } = await admin.from("profiles").select("id,username").in("id", ids);
    const names = new Map((profiles || []).map(p => [p.id, p.username || "Player"]));
    const best = new Map();
    for (const row of scores || []) { const key = row.user_id + ":" + row.game_id; if (!best.has(key)) best.set(key, { username: names.get(row.user_id) || "Player", game_id: row.game_id, score: Number(row.score) }); }
    return json({ scores: [...best.values()].sort((a,b)=>b.score-a.score).slice(0,100) });
  }

  if (action === "friend_invite") {
    const targetId = typeof payload.user_id === "string" ? payload.user_id : "";
    const gameId = typeof payload.game_id === "string" ? payload.game_id : "";
    if (!UUID_RE.test(targetId) || !/^[a-z0-9_-]{1,48}$/i.test(gameId)) return json({ error: "Choose a valid friend and game" }, 400);
    const low = user.id < targetId ? user.id : targetId, high = user.id < targetId ? targetId : user.id;
    const { data: friendship } = await admin.from("arcade_friendships").select("user_low").eq("user_low", low).eq("user_high", high).maybeSingle();
    if (!friendship) return json({ error: "You can only invite accepted friends" }, 403);
    const { error } = await admin.from("arcade_friend_invites").insert({ sender_id: user.id, receiver_id: targetId, game_id: gameId });
    if (error) return json({ error: "Could not send game invite" }, 500);
    return json({ success: true });
  }

  if (action === "friend_invites") {
    const { data: invites, error } = await admin.from("arcade_friend_invites").select("id,sender_id,game_id,created_at").eq("receiver_id", user.id).eq("status", "pending").order("created_at", { ascending: false }).limit(30);
    if (error) return json({ error: "Could not load game invites" }, 500);
    const ids = (invites || []).map(x => x.sender_id);
    const { data: profiles } = ids.length ? await admin.from("profiles").select("id,username").in("id", ids) : { data: [] };
    const names = new Map((profiles || []).map(p => [p.id, p.username || "Player"]));
    return json({ invites: (invites || []).map(x => ({ ...x, username: names.get(x.sender_id) || "Player" })) });
  }

  if (action === "friend_invite_respond") {
    const inviteId = typeof payload.invite_id === "string" ? payload.invite_id : "";
    const decision = payload.decision;
    if (!UUID_RE.test(inviteId) || !["accept","decline"].includes(String(decision))) return json({ error: "Invalid game invite" }, 400);
    const { data, error } = await admin.from("arcade_friend_invites").update({ status: decision }).eq("id", inviteId).eq("receiver_id", user.id).eq("status", "pending").select("id,game_id").maybeSingle();
    if (error || !data) return json({ error: "This invite is no longer available" }, 404);
    return json({ success: true, game_id: data.game_id, accepted: decision === "accept" });
  }

  if (action === "friend_donate") {
    const targetId = typeof payload.user_id === "string" ? payload.user_id : "";
    const amount = Number(payload.amount);
    const requestId = typeof payload.request_id === "string" ? payload.request_id : "";
    if (!UUID_RE.test(targetId) || targetId === user.id || !UUID_RE.test(requestId) || !Number.isSafeInteger(amount) || amount < 1 || amount > 1000000) {
      return json({ error: "Enter a positive whole number from 1 to 1,000,000 coins" }, 400);
    }
    const { data, error } = await admin.rpc("transfer_arcade_coins_to_friend", { p_sender_id: user.id, p_receiver_id: targetId, p_amount: amount, p_request_id: requestId });
    if (error) { console.error("Friend coin transfer failed", error.message); return json({ error: "Coin donation could not be completed" }, 500); }
    if (!data?.success) return json(data, 409);
    return json(data);
  }

  return json({ error: "Unknown action" }, 400);
});
