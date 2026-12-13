// Atomic Burger Team: sends phone notifications.
// Paste this whole file into a Supabase Edge Function named "notify",
// The "Verify JWT" setting can stay on: the database calls it with the project key plus its own secret.
import { createClient } from "npm:@supabase/supabase-js@2.119.2";
import * as webpush from "jsr:@negrel/webpush@0.5.0";

const SITE = "https://yajuines.github.io/atomic-burger-shift-tools/";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { ...CORS, "Content-Type": "application/json" } });

function adminKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    if (keys.default) return keys.default;
  } catch { /* fall through to the older key */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}
const db = createClient(Deno.env.get("SUPABASE_URL")!, adminKey(), { auth: { persistSession: false } });

async function getConfig(key: string): Promise<string | null> {
  const { data, error } = await db.from("push_config").select("value").eq("key", key).maybeSingle();
  if (error) throw new Error("push_config: " + error.message);
  return data?.value ?? null;
}

// The sender's keys are made once, on first use, and kept in push_config.
async function vapid(): Promise<{ keys: CryptoKeyPair; publicKey: string }> {
  let stored = await getConfig("vapid_keys");
  if (!stored) {
    const made = await webpush.generateVapidKeys({ extractable: true });
    const exported = await webpush.exportVapidKeys(made);
    const publicKey = await webpush.exportApplicationServerKey(made);
    // If two calls race, the first one written wins and both read it back.
    await db.from("push_config").upsert(
      [{ key: "vapid_keys", value: JSON.stringify(exported) }],
      { onConflict: "key", ignoreDuplicates: true },
    );
    stored = await getConfig("vapid_keys");
    if (stored === JSON.stringify(exported)) {
      await db.from("push_config").upsert([{ key: "vapid_public", value: publicKey }], { onConflict: "key" });
    }
  }
  const keys = await webpush.importVapidKeys(JSON.parse(stored!), { extractable: false });
  const publicKey = await webpush.exportApplicationServerKey(keys);
  return { keys, publicKey };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return json({ error: "bad request" }, 400); }

  try {
    // The site asks for the public key once; nothing secret is returned.
    if (body.action === "init") {
      const { publicKey } = await vapid();
      return json({ publicKey });
    }

    const secret = await getConfig("webhook_secret");
    if (!secret || req.headers.get("x-notify-secret") !== secret) return json({ error: "not allowed" }, 401);

    const recipients = Array.isArray(body.recipients) ? body.recipients.map(String).slice(0, 500) : [];
    if (!recipients.length) return json({ sent: 0 });
    const message = JSON.stringify({
      title: String(body.title ?? "Atomic Burger Team").slice(0, 120),
      body: String(body.body ?? "").slice(0, 240),
      url: String(body.url ?? "#").slice(0, 100),
      tag: String(body.tag ?? "ab").slice(0, 40),
    });

    const { data: subs, error } = await db.from("push_subscriptions")
      .select("endpoint, p256dh, auth").in("user_id", recipients);
    if (error) throw new Error("push_subscriptions: " + error.message);

    const { keys } = await vapid();
    let sent = 0, removed = 0, failed = 0;
    await Promise.all((subs ?? []).map(async (s) => {
      try {
        // A fresh server key for every message, as the Web Push standard asks.
        const server = await webpush.ApplicationServer.new({ contactInformation: SITE, vapidKeys: keys });
        await server.subscribe({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } })
          .pushTextMessage(message, { ttl: 86400, urgency: webpush.Urgency.High });
        sent++;
      } catch (e) {
        const status = e instanceof webpush.PushMessageError ? e.response.status : 0;
        if (status === 404 || status === 410) {
          // That phone turned notifications off or uninstalled the app.
          await db.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
          removed++;
        } else {
          failed++;
          console.error("push failed", status, String(e));
        }
      }
    }));
    return json({ sent, removed, failed });
  } catch (e) {
    console.error(e);
    return json({ error: "server error" }, 500);
  }
});
