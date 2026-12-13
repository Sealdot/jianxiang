/* Vite fills these constants with this build's public shell files. */
const files = __JX_PUBLIC_FILES__;
const cachePrefix = "jianxiang-shell:" + self.registration.scope + ":";
const cacheName = cachePrefix + "__JX_BUILD_ID__";
const urls = new Set(files.map(file => new URL(file, self.registration.scope).href));
const entry = new URL("index.html", self.registration.scope).href;

self.addEventListener("install", event => {
  event.waitUntil((async () => {
    const cache = await caches.open(cacheName);
    await cache.addAll([...urls].map(url => new Request(url, {
      credentials: "omit",
      cache: "reload",
    })));
  })());
});

self.addEventListener("activate", event => {
  event.waitUntil((async () => {
    for (const name of await caches.keys()) {
      if (name.startsWith(cachePrefix) && name !== cacheName) await caches.delete(name);
    }
    await self.clients.claim();
  })());
});

self.addEventListener("fetch", event => {
  const request = event.request;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  const isHome = request.mode === "navigate" &&
    (url.origin + url.pathname === self.registration.scope || url.origin + url.pathname === entry);
  if (!isHome && !urls.has(url.href)) return;
  event.respondWith((async () => {
    const cache = await caches.open(cacheName);
    const saved = await cache.match(isHome ? entry : url.href);
    return saved || fetch(request);
  })());
});
