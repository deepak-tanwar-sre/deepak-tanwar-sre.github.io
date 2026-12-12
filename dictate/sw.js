// Service worker for the Dictate PWA.
// 1) Offline: app files are cached, so the app opens with no network.
// 2) Speed: adds COOP/COEP headers (GitHub Pages can't set headers) so the page becomes
//    "cross-origin isolated", which unlocks SharedArrayBuffer -> multi-threaded Whisper.
const VERSION = "v1";
const SHELL = `dictate-shell-${VERSION}`;
const SHELL_FILES = [
  "./",
  "./index.html",
  "./app.js",
  "./style.css",
  "./worker.js",
  "./manifest.webmanifest",
  "./icons/icon-180.png",
  "./icons/icon-192.png",
  "./icons/icon-512.png",
];
const SETTINGS = "dictate-settings";

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(SHELL).then((c) => c.addAll(SHELL_FILES)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", (e) => {
  e.waitUntil(
    (async () => {
      for (const k of await caches.keys()) {
        if (k.startsWith("dictate-shell-") && k !== SHELL) await caches.delete(k);
      }
      await self.clients.claim();
    })()
  );
});

// The page can switch isolation off (escape hatch if a network blocks model downloads under COEP).
self.addEventListener("message", async (e) => {
  if (e.data?.type === "set-coi") {
    const c = await caches.open(SETTINGS);
    await c.put("/__coi", new Response(e.data.enabled ? "on" : "off"));
    e.source?.postMessage({ type: "coi-set" });
  }
});

async function coiEnabled() {
  const r = await (await caches.open(SETTINGS)).match("/__coi");
  return !r || (await r.text()) !== "off";
}

function withIsolation(res) {
  if (!res || res.status === 0 || res.type === "opaque") return res;
  const h = new Headers(res.headers);
  h.set("Cross-Origin-Opener-Policy", "same-origin");
  h.set("Cross-Origin-Embedder-Policy", "require-corp");
  h.set("Cross-Origin-Resource-Policy", "same-origin");
  return new Response(res.body, { status: res.status, statusText: res.statusText, headers: h });
}

self.addEventListener("fetch", (e) => {
  const url = new URL(e.request.url);
  // Cross-origin (model downloads from Hugging Face): let the browser handle it normally.
  if (url.origin !== self.location.origin || e.request.method !== "GET") return;

  e.respondWith(
    (async () => {
      const isVendor = url.pathname.includes("/vendor/");
      let res;
      if (isVendor) {
        // Big WASM runtime: cache-first, stored on first use.
        const cache = await caches.open(SHELL);
        res = await cache.match(e.request);
        if (!res) {
          res = await fetch(e.request);
          if (res.ok) cache.put(e.request, res.clone());
        }
      } else {
        // App shell: network-first so updates arrive, cache fallback for offline.
        try {
          res = await fetch(e.request);
          if (res.ok) (await caches.open(SHELL)).put(e.request, res.clone());
        } catch {
          res = (await caches.match(e.request, { ignoreSearch: true })) ||
            (await caches.match("./index.html"));
        }
      }
      return (await coiEnabled()) ? withIsolation(res) : res;
    })()
  );
});
