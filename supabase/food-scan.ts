// Evo : fonction Supabase "food-scan"
// Reçoit la photo d'un plat : Gemini reconnaît les aliments et cherche leurs valeurs nutritionnelles
// sur internet (Ciqual en priorité). Renvoie le détail par aliment, le total recalculé et les sources.
// Avec mode "prog" : lit un programme d'entraînement en photo et renvoie
// les séances avec leurs exercices rapprochés de la bibliothèque Evo.
// La clé Gemini reste cachée ici (secret GEMINI_API_KEY), jamais dans index.html.

const KEY = Deno.env.get("GEMINI_API_KEY");
const MODEL = Deno.env.get("GEMINI_MODEL") || "gemini-3.5-flash-lite";
const FALLBACK = "gemini-3.1-flash-lite";
// Recherche Google pendant l'analyse : indisponible sur l'offre gratuite de Gemini (erreur 429).
// Pour l'activer avec un compte Gemini payant : ajouter le secret WEB_SEARCH = 1 dans Supabase.
const WEB_SEARCH = Deno.env.get("WEB_SEARCH") === "1";
// Journal des analyses (compteur « photos restantes » de l'espace admin).
// Clés fournies automatiquement par Supabase dans chaque fonction, jamais visibles côté appli.
const SB_URL = Deno.env.get("SUPABASE_URL");
const SB_SRV = (() => {
  try {
    const o = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}");
    return o.default || Object.values(o)[0];
  } catch {
    return undefined;
  }
})() || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
function logScan(status: number, model: string) {
  if (!SB_URL || !SB_SRV) return Promise.resolve();
  return fetch(`${SB_URL}/rest/v1/scan_log`, {
    method: "POST",
    headers: { apikey: SB_SRV as string, "Content-Type": "application/json", Prefer: "return=minimal" },
    body: JSON.stringify({ status, model }),
  }).then((r) => { if (!r.ok) console.error("scan_log", r.status); }).catch((e) => console.error("scan_log", e));
}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });

// Mode "prog" : lire un programme d'entraînement pris en photo (feuille, carnet, écran…).
const SCHEMA_PROG = {
  type: "OBJECT",
  properties: {
    prog: { type: "BOOLEAN" },
    progs: {
      type: "ARRAY",
      items: {
        type: "OBJECT",
        properties: {
          name: { type: "STRING" },
          ex: {
            type: "ARRAY",
            items: {
              type: "OBJECT",
              properties: { src: { type: "STRING" }, ex: { type: "STRING" } },
              required: ["src", "ex"],
            },
          },
        },
        required: ["name", "ex"],
      },
    },
  },
  required: ["prog", "progs"],
};
const promptProg = (names: string[]) =>
  "Tu es coach de musculation. La photo montre un programme d'entraînement : feuille, carnet manuscrit, tableau blanc, capture d'écran ou affiche. " +
  "Lis chaque séance dans l'ordre (par exemple Jour 1, Push, Haut du corps). Pour chaque séance : name = nom court en français (30 caractères maximum). " +
  "Pour chaque exercice de la séance, dans l'ordre : src = le nom tel qu'il est écrit, ex = le nom EXACT de l'exercice le plus proche dans la liste ci-dessous " +
  "(même mouvement et même matériel si possible), ou une chaîne vide si aucun ne correspond vraiment. Ignore les séries, répétitions, charges et temps de repos. " +
  "Si la photo ne montre pas de programme d'entraînement, mets prog à false et progs à []. Liste : " + names.join(" | ");

// Mode repas : Gemini identifie les aliments, cherche leurs valeurs pour 100 g sur internet
// (Google Search, Ciqual de l'ANSES en priorité), puis la fonction recalcule elle-même les totaux.
const FOOD_JSON =
  '{"food":true,"name":"nom court du plat","items":[{"n":"aliment (état : cuit, cru, frit…)","g":150,"k100":130,"p100":2.7,"c100":28,"l100":0.3,"src":"Ciqual"}],"note":"hypothèses faites"}';
const PROMPT_FOOD =
  "Tu es nutritionniste. Analyse la photo de ce repas. " +
  "1) Identifie chaque aliment visible, avec son état (cuit, cru, frit, en sauce…), et estime sa quantité en grammes d'après la taille de l'assiette et des couverts. " +
  "Compte à part l'huile de cuisson, le beurre et les sauces probables. " +
  "2) Pour chaque aliment, cherche sur internet ses valeurs nutritionnelles pour 100 g dans cet état : kcal (k100), protéines (p100), glucides (c100), lipides (l100). " +
  "Privilégie la table Ciqual de l'ANSES, sinon l'USDA, sinon un site nutritionnel fiable ; indique la source dans src. " +
  "3) note = une phrase courte en français sur les hypothèses faites (quantités incertaines, huile supposée…). " +
  "Noms en français. Réponds UNIQUEMENT avec un objet JSON valide, sans texte autour, exactement de cette forme : " + FOOD_JSON +
  ". Si la photo ne montre pas de nourriture : {\"food\":false,\"name\":\"\",\"items\":[],\"note\":\"\"}.";
const SCHEMA_FOOD = {
  type: "OBJECT",
  properties: {
    food: { type: "BOOLEAN" },
    name: { type: "STRING" },
    items: {
      type: "ARRAY",
      items: {
        type: "OBJECT",
        properties: {
          n: { type: "STRING" }, g: { type: "NUMBER" }, k100: { type: "NUMBER" }, p100: { type: "NUMBER" },
          c100: { type: "NUMBER" }, l100: { type: "NUMBER" }, src: { type: "STRING" },
        },
        required: ["n", "g", "k100", "p100", "c100", "l100"],
      },
    },
    note: { type: "STRING" },
  },
  required: ["food", "name", "items"],
};

type Item = { n?: unknown; g?: unknown; k100?: unknown; p100?: unknown; c100?: unknown; l100?: unknown; src?: unknown };
const num = (x: unknown, max: number) => {
  const v = typeof x === "number" ? x : parseFloat(String(x ?? "").replace(",", "."));
  return Number.isFinite(v) && v >= 0 ? Math.min(v, max) : 0;
};
const r1 = (x: number) => Math.round(x * 10) / 10;
// Recalcule chaque aliment et le total à partir des valeurs pour 100 g (les sommes sont donc toujours justes).
function foodResult(o: { food?: unknown; name?: unknown; items?: unknown; note?: unknown }, sources: { t: string; u: string }[], web: boolean, force?: { n: string; g: number }[]) {
  const raw = (Array.isArray(o.items) ? o.items : []).slice(0, 15);
  // Correction de l'utilisateur : ses noms et quantités priment sur ceux du modèle.
  force && force.length == raw.length && raw.forEach((it: Item, i: number) => (it.n = force[i].n, it.g = force[i].g));
  const items = raw.map((it: Item) => {
    const g = Math.round(num(it.g, 3000)), k100 = Math.round(num(it.k100, 950)), p100 = r1(num(it.p100, 100)), c100 = r1(num(it.c100, 100)), l100 = r1(num(it.l100, 100));
    return {
      n: String(it.n ?? "Aliment").slice(0, 60), g, k100, p100, c100, l100,
      src: String(it.src ?? "").slice(0, 40),
      kcal: Math.round(g * k100 / 100), prot: r1(g * p100 / 100), gluc: r1(g * c100 / 100), lip: r1(g * l100 / 100),
    };
  }).filter((x) => x.g > 0);
  const sum = (k: "kcal" | "prot" | "gluc" | "lip") => items.reduce((a, x) => a + x[k], 0);
  return {
    food: o.food !== false && items.length > 0, name: String(o.name ?? "").slice(0, 60), items,
    note: String(o.note ?? "").slice(0, 300), web, sources,
    kcal: Math.round(sum("kcal")), prot: Math.round(sum("prot")), gluc: Math.round(sum("gluc")), lip: Math.round(sum("lip")),
  };
}
function readJson(text: string) {
  const a = text.indexOf("{"), b = text.lastIndexOf("}");
  if (a < 0 || b <= a) throw new Error("json");
  return JSON.parse(text.slice(a, b + 1));
}

// Appelle Gemini ; s'il est surchargé (503) on réessaie, puis on passe sur un modèle de secours.
async function gemini(payload: string): Promise<Response> {
  const models = [MODEL, MODEL, FALLBACK];
  let r!: Response;
  for (let i = 0; i < models.length; i++) {
    r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${models[i]}:generateContent`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-goog-api-key": KEY as string },
      body: payload,
    });
    await logScan(r.status, models[i]);
    if (![500, 503, 404].includes(r.status) || i === models.length - 1) break;
    console.warn("Gemini", models[i], r.status, "nouvel essai");
    await new Promise((ok) => setTimeout(ok, 1500));
  }
  return r;
}
async function geminiErr(r: Response) {
  if (r.status === 503) return json({ error: "Gemini est surchargé pour le moment. Réessaie dans une minute." }, 503);
  if (r.status === 429) return json({ error: "Limite gratuite atteinte pour le moment. Réessaie un peu plus tard." }, 429);
  console.error("Gemini", r.status, await r.text());
  return json({ error: `Le service d'analyse ne répond pas (${r.status}).` }, 502);
}
const textOf = (d: { candidates?: { content?: { parts?: { thought?: boolean; text?: string }[] } }[] }) =>
  (d?.candidates?.[0]?.content?.parts ?? []).filter((p) => !p.thought).map((p) => p.text ?? "").join("");

// Analyse « repas » : d'abord avec recherche Google (valeurs + sources), sinon sans recherche.
// deno-lint-ignore no-explicit-any
async function analyzeFood(parts: any[], prompt: string, force?: { n: string; g: number }[]): Promise<Response> {
  // 1) Avec recherche Google (si activée) : valeurs trouvées sur internet + sources.
  let r = !WEB_SEARCH ? new Response(null, { status: 429 }) : await gemini(JSON.stringify({
    contents: [{ parts }],
    tools: [{ google_search: {} }],
    generationConfig: { temperature: 0.2 },
  }));
  if (r.ok) {
    const d = await r.json();
    try {
      const gm = d?.candidates?.[0]?.groundingMetadata;
      const seen = new Set<string>();
      const sources = (gm?.groundingChunks ?? [])
        .map((c: { web?: { uri?: string; title?: string } }) => ({ t: String(c.web?.title ?? "").slice(0, 60), u: String(c.web?.uri ?? "") }))
        .filter((x: { t: string; u: string }) => x.t && x.u.startsWith("https://") && !seen.has(x.t) && seen.add(x.t))
        .slice(0, 5);
      const web = sources.length > 0 || (gm?.webSearchQueries ?? []).length > 0;
      return json(foodResult(readJson(textOf(d)), sources, web, force));
    } catch {
      console.warn("Réponse avec recherche illisible, analyse sans recherche");
    }
  } else if (r.status !== 429 && r.status !== 400) {
    return geminiErr(r);
  } else if (WEB_SEARCH) console.warn("Recherche indisponible", r.status, "analyse sans recherche");

  // 2) Secours sans recherche (quota de recherche atteint ou réponse illisible) : valeurs connues du modèle.
  r = await gemini(JSON.stringify({
    contents: [{ parts: parts.map((p) => p.text ? { text: prompt.replace("cherche sur internet", "donne") } : p) }],
    generationConfig: { responseMimeType: "application/json", responseSchema: SCHEMA_FOOD, temperature: 0.2 },
  }));
  if (!r.ok) return geminiErr(r);
  try {
    return json(foodResult(JSON.parse(textOf(await r.json())), [], false, force));
  } catch {
    return json({ error: "Réponse illisible, réessaie avec une autre photo." }, 502);
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Méthode non autorisée" }, 405);
  if (!KEY) return json({ error: "Le service photo n'est pas encore configuré." }, 500);

  let body: { image?: string; mime?: string; mode?: string; names?: unknown; items?: unknown; name?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Requête invalide" }, 400);
  }
  const img = body.image;
  const mime = body.mime === "image/png" ? "image/png" : "image/jpeg";

  // Mode « fix » : l'utilisateur a corrigé la liste des aliments, on recherche leurs valeurs (sans photo).
  if (body.mode === "fix") {
    const L = (Array.isArray(body.items) ? body.items : []).slice(0, 15)
      .map((x: Item) => ({ n: String(x?.n ?? "").trim().slice(0, 60), g: Math.round(num(x?.g, 3000)) }))
      .filter((x) => x.n && x.g > 0);
    if (!L.length) return json({ error: "Ajoute au moins un aliment avec sa quantité." }, 400);
    const list = L.map((x) => `- ${x.n.replace(/[\n\r]/g, " ")} : ${x.g} g`).join("\n");
    const dish = String(body.name ?? "").slice(0, 60);
    const txt = "Tu es nutritionniste. Voici les aliments d'un repas corrigés par l'utilisateur, avec leur quantité :\n" + list + "\n" +
      "Garde exactement ces aliments, dans cet ordre, avec ces quantités (g). " +
      PROMPT_FOOD.slice(PROMPT_FOOD.indexOf("2) ")).replace("note = une phrase courte", "note = une phrase courte (ou vide)") +
      (dish ? ` Nom du plat : « ${dish} » (garde-le s'il correspond encore, sinon propose-en un).` : "");
    return analyzeFood([{ text: txt }], txt, L);
  }

  if (typeof img !== "string" || img.length < 100 || img.length > 4_000_000) {
    return json({ error: "Photo invalide ou trop lourde." }, 400);
  }

  const prog = body.mode === "prog";
  const names = Array.isArray(body.names)
    ? body.names.filter((n): n is string => typeof n === "string" && n.length > 0 && n.length <= 60).slice(0, 400)
    : [];
  if (prog && !names.length) return json({ error: "Liste d'exercices manquante." }, 400);

  const imgPart = { inline_data: { mime_type: mime, data: img } };

  if (prog) {
    const r = await gemini(JSON.stringify({
      contents: [{ parts: [imgPart, { text: promptProg(names) }] }],
      generationConfig: { responseMimeType: "application/json", responseSchema: SCHEMA_PROG, temperature: 0.2 },
    }));
    if (!r.ok) return geminiErr(r);
    try {
      return json(JSON.parse(textOf(await r.json())));
    } catch {
      return json({ error: "Réponse illisible, réessaie avec une autre photo." }, 502);
    }
  }

  return analyzeFood([{ inline_data: { mime_type: mime, data: img } }, { text: PROMPT_FOOD }], PROMPT_FOOD);
});
