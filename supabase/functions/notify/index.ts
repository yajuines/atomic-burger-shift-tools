// Atomic Burger Team: sends phone notifications and copies upcoming shifts from Homebase.
// Paste this whole file into the Supabase Edge Function (yours is at /functions/v1/clever-handler).
// For shifts, add a secret named HOMEBASE_API_KEY under Edge Functions > Secrets.
// The "Verify JWT" setting can stay on: the database calls it with the project key plus its own secret.
import { createClient } from "npm:@supabase/supabase-js@2.119.2";
import * as webpush from "jsr:@negrel/webpush@0.5.0";

const SITE = "https://atomicburgerteam.com/";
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

// ---------- Homebase: copy the next 14 days of shifts ----------
const HB_BASES = Deno.env.get("HOMEBASE_BASE_URL") ? [Deno.env.get("HOMEBASE_BASE_URL")!] : ["https://app.joinhomebase.com/api/public", "https://api.joinhomebase.com"];
const HB_DAYS_BACK = 1, HB_DAYS_AHEAD = 14;

async function setConfig(key: string, value: string | null) {
  if (value === null) await db.from("push_config").delete().eq("key", key);
  else await db.from("push_config").upsert([{ key, value }], { onConflict: "key" });
}

function asList(d: unknown, ...keys: string[]): Record<string, unknown>[] {
  if (Array.isArray(d)) return d as Record<string, unknown>[];
  const o = (d ?? {}) as Record<string, unknown>;
  for (const k of [...keys, "data", "results"]) if (Array.isArray(o[k])) return o[k] as Record<string, unknown>[];
  return [];
}

let hbBase = "";
async function hbGetAll(path: string, params: Record<string, string>, key: string, listKey: string) {
  const out: Record<string, unknown>[] = [];
  for (let page = 1; page <= 40; page++) {
    const q = new URLSearchParams({ ...params, page: String(page), per_page: "100" });
    let res: Response | null = null;
    for (const base of hbBase ? [hbBase] : HB_BASES) {
      res = await fetch(`${base}${path}?${q}`, {
        headers: { Authorization: `Bearer ${key}`, Accept: "application/vnd.homebase-v1+json" },
      });
      if (res.ok) { hbBase = base; break; }
      if (hbBase || ![401, 403, 404].includes(res.status)) break;   // otherwise try the other address
    }
    if (!res) throw new Error("Homebase did not answer");
    if (res.status === 401 || res.status === 403) throw new Error(`Homebase refused the API key (${res.status})`);
    if (res.status === 404) throw new Error(`Homebase couldn't find ${path} (check the location ID)`);
    if (res.status === 429) throw new Error("Homebase rate limit hit; it will try again later");
    if (!res.ok) throw new Error(`Homebase error ${res.status}`);
    const items = asList(await res.json(), listKey);
    out.push(...items);
    const link = res.headers.get("Link") ?? res.headers.get("link") ?? "";
    if (items.length < 100 && !/rel="next"/.test(link)) break;
    if (!items.length) break;
  }
  return out;
}

async function homebaseSync() {
  const key = (Deno.env.get("HOMEBASE_API_KEY") ?? "").trim().replace(/^Bearer\s+/i, "");
  if (!key) throw new Error("The HOMEBASE_API_KEY secret isn't set in Supabase yet");
  const { data: locs, error } = await db.from("homebase_locations").select("store, location_uuid");
  if (error) throw new Error("homebase_locations: " + error.message);

  const { data: people } = await db.from("profiles").select("id, email");
  const byEmail = new Map((people ?? []).filter((p) => p.email).map((p) => [String(p.email).toLowerCase().trim(), p.id]));

  const from = new Date(Date.now() - HB_DAYS_BACK * 864e5), to = new Date(Date.now() + HB_DAYS_AHEAD * 864e5);
  let total = 0;
  for (const loc of locs ?? []) {
    const base = `/locations/${loc.location_uuid}`;
    const emps = await hbGetAll(`${base}/employees`, {}, key, "employees");
    const emp = new Map(emps.map((e) => [String(e.id), e]));
    const shifts = await hbGetAll(`${base}/shifts`,
      { start_date: from.toISOString(), end_date: to.toISOString(), date_filter: "start_at" }, key, "shifts");

    const rows = shifts.filter((s) => s.id && s.start_at && s.end_at && s.published !== false).map((s) => {
      const e = s.user_id != null ? emp.get(String(s.user_id)) : undefined;
      const first = String(e?.first_name ?? s.first_name ?? ""), last = String(e?.last_name ?? s.last_name ?? "");
      const email = String(e?.email ?? s.email ?? "").toLowerCase().trim();
      const open = s.open === true || s.user_id == null;
      return {
        id: Number(s.id), store: loc.store,
        hb_user_id: s.user_id != null ? Number(s.user_id) : null,
        user_id: email ? byEmail.get(email) ?? null : null,
        employee_name: open ? "Open shift" : `${first} ${last}`.trim().slice(0, 80),
        role: String(s.role ?? s.job_role ?? (e?.job as Record<string, unknown> | undefined)?.default_role ?? "").slice(0, 60),
        start_at: String(s.start_at), end_at: String(s.end_at), is_open: open,
        synced_at: new Date().toISOString(),
      };
    });
    if (rows.length) {
      const { error: upErr } = await db.from("shifts").upsert(rows, { onConflict: "id" });
      if (upErr) throw new Error("shifts: " + upErr.message);
    }
    // Shifts Homebase no longer has in this window were deleted or unpublished there.
    const keep = rows.map((r) => r.id);
    let del = db.from("shifts").delete().eq("store", loc.store)
      .gte("start_at", from.toISOString()).lte("start_at", to.toISOString());
    if (keep.length) del = del.not("id", "in", `(${keep.join(",")})`);
    await del;
    total += rows.length;
  }
  // Keep only the last 7 days of history.
  await db.from("shifts").delete().lt("end_at", new Date(Date.now() - 7 * 864e5).toISOString());
  return total;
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

    if (body.action === "homebase_sync") {
      try {
        const n = await homebaseSync();
        await setConfig("homebase_synced", new Date().toISOString());
        await setConfig("homebase_error", null);
        return json({ shifts: n });
      } catch (e) {
        const msg = String((e as Error)?.message ?? e).slice(0, 200);
        console.error("homebase sync", msg);
        await setConfig("homebase_error", msg);
        return json({ error: msg }, 502);
      }
    }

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
