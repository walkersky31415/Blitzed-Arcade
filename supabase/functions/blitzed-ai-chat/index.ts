import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return new Response(JSON.stringify({ error: "Method not allowed" }), {
    status: 405, headers: { ...corsHeaders, "Content-Type": "application/json" }
  });

  const apiKey = Deno.env.get("OPENAI_API_KEY");
  const model = Deno.env.get("OPENAI_MODEL");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY");
  if (!apiKey || !model || !supabaseUrl || !supabaseAnonKey) {
    return new Response(JSON.stringify({ error: "The online AI service has not been configured yet. Ask the project owner to set OPENAI_API_KEY and OPENAI_MODEL in Supabase Edge Function secrets." }), {
      status: 503, headers: { ...corsHeaders, "Content-Type": "application/json" }
    });
  }

  const authHeader = req.headers.get("Authorization") || "";
  const token = /^Bearer\s+(.+)$/i.exec(authHeader)?.[1]?.trim() || "";
  if (!token) return new Response(JSON.stringify({ error: "Please sign in first." }), {
    status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" }
  });

  const supabase = createClient(supabaseUrl, supabaseAnonKey, {
    global: { headers: { Authorization: `Bearer ${token}` } },
    auth: { persistSession: false, autoRefreshToken: false }
  });
  const { data: { user }, error: authError } = await supabase.auth.getUser(token);
  if (authError || !user) return new Response(JSON.stringify({ error: "Your session is invalid or expired. Please sign in again." }), {
    status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" }
  });

  let body: any;
  try { body = await req.json(); } catch {
    return new Response(JSON.stringify({ error: "Invalid JSON request." }), {
      status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" }
    });
  }
  if (!Array.isArray(body.messages) || body.messages.length < 1 || body.messages.length > 30) {
    return new Response(JSON.stringify({ error: "Send between 1 and 30 messages." }), {
      status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" }
    });
  }
  const messages = [];
  for (const item of body.messages) {
    if (!item || !["user", "assistant"].includes(item.role) || typeof item.content !== "string" ||
        item.content.trim().length < 1 || item.content.length > 12000) {
      return new Response(JSON.stringify({ error: "A message has an invalid format or is too long." }), {
        status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" }
      });
    }
    messages.push({ role: item.role, content: item.content.trim() });
  }

  try {
    const upstream = await fetch("https://api.openai.com/v1/chat/completions", {
      method: "POST",
      headers: { "Authorization": `Bearer ${apiKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        model,
        stream: true,
        messages: [
          { role: "system", content: "You are Blitzed AI, a helpful, capable assistant. Be accurate, clear, and age-appropriate. Explain difficult topics simply. If unsure, say so. Never ask for passwords, API keys, or other secrets." },
          ...messages
        ]
      })
    });
    if (!upstream.ok) {
      const detail = await upstream.text();
      console.error("AI provider error:", upstream.status, detail.slice(0, 500));
      return new Response(JSON.stringify({ error: upstream.status === 401 ? "The AI provider key was rejected. Check the Supabase secret." : "The AI provider returned an error. Check the configured model and API usage limits." }), {
        status: 502, headers: { ...corsHeaders, "Content-Type": "application/json" }
      });
    }
    return new Response(upstream.body, {
      status: 200,
      headers: {
        ...corsHeaders,
        "Content-Type": "text/event-stream; charset=utf-8",
        "Cache-Control": "no-cache, no-transform",
        "Connection": "keep-alive"
      }
    });
  } catch (error) {
    console.error("AI request failed:", String(error));
    return new Response(JSON.stringify({ error: "Blitzed AI could not reach the online AI provider." }), {
      status: 502, headers: { ...corsHeaders, "Content-Type": "application/json" }
    });
  }
});
