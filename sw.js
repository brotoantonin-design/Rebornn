// Evo — service worker : l'appli s'ouvre même sans réseau.
// Page : réseau d'abord (4 s max), sinon la copie en cache.
const C = "evo-v2";
self.addEventListener("install", (e) => {
  self.skipWaiting();
  e.waitUntil(caches.open(C).then((c) => c.add("./")).catch(() => {}));
});
self.addEventListener("activate", (e) => {
  e.waitUntil(caches.keys().then((k) => Promise.all(k.filter((x) => x !== C).map((x) => caches.delete(x)))).then(() => self.clients.claim()));
});
self.addEventListener("fetch", (e) => {
  const r = e.request;
  if (r.method !== "GET") return;
  const u = new URL(r.url);
  const font = /(^|\.)fonts\.(googleapis|gstatic)\.com$/.test(u.hostname);
  if (u.origin !== location.origin && !font) return;
  if (u.searchParams.has("evov")) return;
  if (font) {
    e.respondWith(caches.open(C).then((c) => c.match(r).then((m) => m || fetch(r).then((res) => (res.ok && c.put(r, res.clone()), res)))));
    return;
  }
  // Corps 3D (gros fichiers) : copie en cache tout de suite, mise à jour en arrière-plan.
  if (u.pathname.includes("/3d/")) {
    e.respondWith(caches.open(C).then(async (c) => {
      const m = await c.match(r), f = fetch(r).then((res) => (res.ok && c.put(r, res.clone()), res));
      if (m) { e.waitUntil(f.catch(() => {})); return m; }
      return f;
    }));
    return;
  }
  const nav = r.mode === "navigate" || u.pathname.endsWith("/index.html") || u.pathname.endsWith("/");
  const key = nav ? "./" : r;
  e.respondWith((async () => {
    const c = await caches.open(C);
    try {
      const ac = new AbortController(), t = setTimeout(() => ac.abort(), 4000);
      const res = await fetch(nav ? r.url : r, { signal: ac.signal, cache: nav ? "no-cache" : "default" });
      clearTimeout(t);
      if (res.ok) c.put(key, res.clone());
      return res;
    } catch (_) {
      return (await c.match(key)) || (await c.match("./")) || Response.error();
    }
  })());
});

// Notifications push (messages, amis, Evo Social, défis, rappel d'eau).
self.addEventListener("push", (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { body: e.data ? e.data.text() : "" }; }
  e.waitUntil(self.registration.showNotification(d.title || "Evo", {
    body: d.body || "",
    icon: "icon-192.png",
    badge: "icon-192.png",
    tag: d.tag || undefined,
    renotify: !!d.tag,
    data: { url: d.url || "./" },
  }));
});
self.addEventListener("notificationclick", (e) => {
  e.notification.close();
  const url = new URL((e.notification.data && e.notification.data.url) || "./", self.registration.scope).href;
  e.waitUntil((async () => {
    const L = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    const w = L.find((c) => c.url.startsWith(self.registration.scope));
    if (w) { await w.focus(); w.postMessage({ evoNav: url }); return; }
    await self.clients.openWindow(url);
  })());
});
