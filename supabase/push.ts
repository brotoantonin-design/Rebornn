// Evo : fonction Supabase "push".
// Réveillée par la base (pg_net) dès qu'une notification est ajoutée à push_queue, et par le rappel d'eau planifié.
// Elle lit la file avec la clé serveur, envoie chaque notification à tous les téléphones abonnés du destinataire
// (Web Push, clés VAPID), supprime les abonnements expirés et vide la file.
// Secrets à créer dans Supabase > Edge Functions > Secrets : VAPID_PUBLIC, VAPID_PRIVATE (et VAPID_SUBJECT, facultatif).
// À déployer SANS « Verify JWT » (la base l'appelle avec la clé publique, comme l'appli pour food-scan).
import webpush from "npm:web-push@3.6.7";

const SB_URL = Deno.env.get("SUPABASE_URL");
const SB_SRV = (() => {
  try {
    const o = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}");
    return o.default || Object.values(o)[0];
  } catch {
    return undefined;
  }
})() || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const PUB = Deno.env.get("VAPID_PUBLIC") || "";
const PRIV = Deno.env.get("VAPID_PRIVATE") || "";
const APP = "https://brotoantonin-design.github.io/Rebornn/";
if (PUB && PRIV) webpush.setVapidDetails(Deno.env.get("VAPID_SUBJECT") || "mailto:contact@evo.app", PUB, PRIV);

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const H = () => ({ apikey: SB_SRV as string, Authorization: `Bearer ${SB_SRV}`, "Content-Type": "application/json" });
const rest = (path: string, init: RequestInit = {}) => fetch(`${SB_URL}/rest/v1/${path}`, { ...init, headers: { ...H(), ...(init.headers || {}) } });

type Q = { id: number; user_id: string; title: string; body: string; url: string; tag: string };
type Sub = { endpoint: string; user_id: string; p256dh: string; auth: string };

let busy = false;
async function drain() {
  let sent = 0, gone = 0;
  for (let round = 0; round < 10; round++) {
    // On prend la file par paquets de 100, puis on supprime ce qu'on a pris (même en cas d'échec d'envoi : pas de doublons).
    const r = await rest("push_queue?select=id,user_id,title,body,url,tag&order=id.asc&limit=100");
    if (!r.ok) throw new Error("push_queue " + r.status);
    const L: Q[] = await r.json();
    if (!L.length) break;
    await rest(`push_queue?id=lte.${L[L.length - 1].id}`, { method: "DELETE" });
    const U = [...new Set(L.map((q) => q.user_id))];
    const s = await rest(`push_subs?select=endpoint,user_id,p256dh,auth&user_id=in.(${U.join(",")})`);
    const S: Sub[] = s.ok ? await s.json() : [];
    const dead: string[] = [];
    await Promise.all(L.flatMap((q) => S.filter((x) => x.user_id == q.user_id).map(async (x) => {
      const payload = JSON.stringify({ title: q.title, body: q.body, url: APP + (q.url || ""), tag: q.tag || undefined });
      try {
        await webpush.sendNotification({ endpoint: x.endpoint, keys: { p256dh: x.p256dh, auth: x.auth } }, payload, { TTL: 60 * 60 * 12, urgency: "normal" });
        sent++;
      } catch (e) {
        const st = (e as { statusCode?: number }).statusCode;
        if (st == 404 || st == 410) dead.push(x.endpoint);
        else console.error("push", st, (e as Error).message);
      }
    })));
    for (const ep of [...new Set(dead)]) {
      await rest(`push_subs?endpoint=eq.${encodeURIComponent(ep)}`, { method: "DELETE" });
      gone++;
    }
  }
  return { sent, gone };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (!SB_URL || !SB_SRV) return json({ error: "Clé serveur indisponible" }, 500);
  if (!PUB || !PRIV) return json({ error: "Secrets VAPID_PUBLIC / VAPID_PRIVATE manquants" }, 500);
  if (busy) return json({ ok: true, busy: true });
  busy = true;
  try {
    return json({ ok: true, ...(await drain()) });
  } catch (e) {
    console.error(e);
    return json({ error: (e as Error).message }, 500);
  } finally {
    busy = false;
  }
});
