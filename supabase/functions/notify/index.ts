// Family Xmas notifications. Deployed as the Supabase Edge Function "notify", with "Verify JWT" off: calling it
// only ever sends what is due anyway, so it needs no secret.
//   GET  ?public          the public key phones subscribe with (made, and kept in the database, the first time)
//   POST {hello:{...}}    "Notifications are on" to the one phone that just turned them on
//   POST (anything else)  every sheet quiet for ten minutes with new things: "Kyle added 3 new things"
//                         to the family and the sheet's guests who turned notifications on, never its owners.
//                         Also: "Someone has a question about …" to a sheet's owner, and "… answered your
//                         question" to whoever asked. The page calls this right after asking or answering.
// Run every five minutes by pg_cron (supabase.sql).
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const PAGE = "https://kylowin95.github.io/christmas-cheat-sheet/";
const PUSH_HOSTS = /^https:\/\/([a-z0-9-]+\.)*(push\.apple\.com|fcm\.googleapis\.com|push\.services\.mozilla\.com|notify\.windows\.com)\//;
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "content-type, apikey, authorization" };
const b64u = (b: ArrayBuffer | Uint8Array) => btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const fromB64u = (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

async function keys(): Promise<{ public: string; private: string }> {
  const { data } = await db.from("app_keys").select("value").eq("name", "vapid").maybeSingle();
  if (data) return data.value;
  const k = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const jwk = await crypto.subtle.exportKey("jwk", k.privateKey);
  const pub = new Uint8Array([4, ...fromB64u(jwk.x!), ...fromB64u(jwk.y!)]);
  const value = { public: b64u(pub), private: jwk.d! };
  await db.from("app_keys").upsert({ name: "vapid", value }, { onConflict: "name", ignoreDuplicates: true });
  const again = await db.from("app_keys").select("value").eq("name", "vapid").single();
  return again.data!.value;
}

async function send(sub: { endpoint: string; p256dh: string; auth: string }, msg: unknown) {
  try {
    await webpush.sendNotification({ endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } }, JSON.stringify(msg), { TTL: 86400, urgency: "normal" });
    return "sent";
  } catch (e) {
    const code = (e as { statusCode?: number }).statusCode;
    if (code === 404 || code === 410) { await db.from("push_subs").delete().eq("endpoint", sub.endpoint); return "gone"; }
    console.error("push failed", code, String((e as Error).message).slice(0, 200));
    return "failed";
  }
}

const words = (n: number) => n === 1 ? "1 new thing" : n + " new things";
const listOf = (a: string[]) => a.length < 2 ? a.join("") : a.slice(0, -1).join(", ") + " and " + a[a.length - 1];

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  const k = await keys();
  const url = new URL(req.url);
  if (req.method === "GET" && url.searchParams.has("public")) return Response.json({ public: k.public }, { headers: cors });
  webpush.setVapidDetails(PAGE, k.public, k.private);
  const body = await req.json().catch(() => ({}));

  if (body && body.hello) {
    const h = body.hello;
    if (typeof h.endpoint !== "string" || !PUSH_HOSTS.test(h.endpoint)) return Response.json({ ok: false }, { status: 400, headers: cors });
    const r = await send(h, { title: "Family Xmas", body: "Notifications are on. You’ll hear when someone adds to their list. 🎄", tag: "hello" });
    return Response.json({ ok: r === "sent", r }, { headers: cors });
  }

  const { data: due, error } = await db.rpc("sheets_to_announce");
  if (error) { console.error(error); return Response.json({ ok: false }, { status: 500, headers: cors }); }
  const out: Record<string, unknown> = {};
  for (const s of due ?? []) {
    const items: [string, string][] = s.items ?? [];
    const before = new Set<string>(s.notified ?? []);
    const fresh = items.filter(([id]) => !before.has(id));
    let sent = 0;
    if (fresh.length && s.name) {
      const { data: subs } = await db.rpc("push_targets", { sid: s.id });
      const names = fresh.slice(0, 2).map(([, t]) => String(t).slice(0, 60));
      const more = fresh.length - names.length;
      const msg = {
        title: s.name + " added " + words(fresh.length),
        body: listOf(more ? [...names, more + " more"] : names),
        tag: "sheet-" + s.id,
        url: PAGE + "#family",
        sheet: s.id,
      };
      for (const sub of subs ?? []) if ((await send(sub, msg)) === "sent") sent++;
    }
    await db.rpc("announced", { sid: s.id, ids: items.map(([id]) => id) });
    out[s.id] = { fresh: fresh.length, sent };
  }

  // Questions about a thing on a sheet: the sheet's owner hears there is one (never who asked);
  // the asker hears when it is answered.
  const { data: qs } = await db.rpc("questions_to_tell");
  let asked = 0, answered = 0;
  for (const q of qs ?? []) {
    const title = String(q.title ?? "").slice(0, 60);
    let subs, msg;
    if (q.kind === "asked") {
      subs = (await db.rpc("owner_push", { sid: q.sheet_id })).data;
      msg = { title: "Someone has a question about " + (title ? "“" + title + "”" : "your list"), body: q.body, tag: "q-" + q.id, url: PAGE, go: "edit" };
      asked++;
    } else {
      subs = (await db.rpc("uid_push", { u: q.asker })).data;
      msg = { title: (q.sheet_name || "Someone") + " answered your question", body: (title ? title + ": " : "") + q.answer, tag: "a-" + q.id, url: PAGE + "#family", go: "family" };
      answered++;
    }
    for (const sub of subs ?? []) await send(sub, msg);
    await db.rpc("question_told", { qid: q.id, k: q.kind });
  }
  return Response.json({ ok: true, out, asked, answered }, { headers: cors });
});
