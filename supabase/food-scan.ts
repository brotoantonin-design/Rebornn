// Evo : fonction Supabase "food-scan"
// Reçoit la photo d'un plat, la fait analyser par Gemini et renvoie
// le nom du plat, les aliments détectés et les kcal / macros estimés.
// Avec mode "prog" : lit un programme d'entraînement en photo et renvoie
// les séances avec leurs exercices rapprochés de la bibliothèque Evo.
// La clé Gemini reste cachée ici (secret GEMINI_API_KEY), jamais dans index.html.

const KEY = Deno.env.get("GEMINI_API_KEY");
const MODEL = Deno.env.get("GEMINI_MODEL") || "gemini-3.5-flash-lite";
const FALLBACK = "gemini-3.1-flash-lite";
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

const SCHEMA = {
  type: "OBJECT",
  properties: {
    food: { type: "BOOLEAN" },
    name: { type: "STRING" },
    items: {
      type: "ARRAY",
      items: {
        type: "OBJECT",
        properties: { n: { type: "STRING" }, g: { type: "NUMBER" } },
        required: ["n", "g"],
      },
    },
    kcal: { type: "NUMBER" },
    prot: { type: "NUMBER" },
    gluc: { type: "NUMBER" },
    lip: { type: "NUMBER" },
  },
  required: ["food", "name", "items", "kcal", "prot", "gluc", "lip"],
};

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

const PROMPT =
  "Tu es nutritionniste. Analyse la photo de ce repas. " +
  "Identifie chaque aliment visible et estime sa quantité en grammes d'après la taille de l'assiette et des couverts. " +
  "Calcule ensuite le total pour le plat entier : kcal, protéines (prot), glucides (gluc) et lipides (lip) en grammes. " +
  "Compte l'huile de cuisson, le beurre et les sauces probables. " +
  "Donne un nom court au plat (name), en français. Pour chaque aliment : n = nom court en français, g = grammes. " +
  "Si la photo ne montre pas de nourriture, mets food à false et tous les nombres à 0.";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Méthode non autorisée" }, 405);
  if (!KEY) return json({ error: "Le service photo n'est pas encore configuré." }, 500);

  let body: { image?: string; mime?: string; mode?: string; names?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "Requête invalide" }, 400);
  }
  const img = body.image;
  const mime = body.mime === "image/png" ? "image/png" : "image/jpeg";
  if (typeof img !== "string" || img.length < 100 || img.length > 4_000_000) {
    return json({ error: "Photo invalide ou trop lourde." }, 400);
  }

  const prog = body.mode === "prog";
  const names = Array.isArray(body.names)
    ? body.names.filter((n): n is string => typeof n === "string" && n.length > 0 && n.length <= 60).slice(0, 400)
    : [];
  if (prog && !names.length) return json({ error: "Liste d'exercices manquante." }, 400);

  const payload = JSON.stringify({
    contents: [{ parts: [{ inline_data: { mime_type: mime, data: img } }, { text: prog ? promptProg(names) : PROMPT }] }],
    generationConfig: { responseMimeType: "application/json", responseSchema: prog ? SCHEMA_PROG : SCHEMA, temperature: 0.2 },
  });
  // Gemini est parfois surchargé (503) : on réessaie, puis on passe sur un modèle de secours.
  const models = [MODEL, MODEL, FALLBACK];
  let r!: Response;
  for (let i = 0; i < models.length; i++) {
    r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${models[i]}:generateContent`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-goog-api-key": KEY },
      body: payload,
    });
    await logScan(r.status, models[i]);
    if (![500, 503, 404].includes(r.status) || i === models.length - 1) break;
    console.warn("Gemini", models[i], r.status, "nouvel essai");
    await new Promise((ok) => setTimeout(ok, 1500));
  }

  if (r.status === 503) {
    return json({ error: "Gemini est surchargé pour le moment. Réessaie dans une minute." }, 503);
  }
  if (r.status === 429) {
    return json({ error: "Limite gratuite atteinte pour le moment. Réessaie un peu plus tard." }, 429);
  }
  if (!r.ok) {
    console.error("Gemini", r.status, await r.text());
    return json({ error: `Le service d'analyse ne répond pas (${r.status}).` }, 502);
  }

  const d = await r.json();
  const parts = d?.candidates?.[0]?.content?.parts ?? [];
  const text = parts.filter((p: { thought?: boolean }) => !p.thought).map((p: { text?: string }) => p.text ?? "").join("");
  try {
    return json(JSON.parse(text));
  } catch {
    return json({ error: "Réponse illisible, réessaie avec une autre photo." }, 502);
  }
});
