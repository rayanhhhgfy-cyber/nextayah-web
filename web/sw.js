// Service Worker for Recite Quran (اتلو القران) — v33
// Fast repeat loads: versioned assets (?v=32, canvaskit-v33/) are immutable
// and served cache-first; everything else same-origin is
// stale-while-revalidate; navigations are network-first with cache fallback.
// The 72MB ASR model is never precached — it downloads on tracking start
// (after consent) and lives in IndexedDB, not in this cache.

const CACHE_NAME = 'recite-quran-pwa-v24-1797783233';
const VERSION = '33';

// CanvasKit variant the Flutter loader will pick on this browser, mirroring
// flutter_bootstrap.js: Chromium build only for Blink with ImageDecoder +
// Intl.Segmenter, full build otherwise (Safari/Firefox). Precaching all
// three variants (v29) wasted ~21MB of bandwidth on first load.
function canvasKitVariant() {
  const ua = (self.navigator && self.navigator.userAgent) || '';
  const isBlink = /Chrome|Chromium|Edg\//.test(ua) && !/OPR\//.test(ua);
  const hasImageCodecs = typeof ImageDecoder !== 'undefined' && isBlink;
  const hasSegmenter = typeof Intl !== 'undefined' && 'Segmenter' in Intl;
  return hasImageCodecs && hasSegmenter ? 'chromium/' : '';
}

const CK = 'canvaskit-v' + VERSION + '/' + canvasKitVariant();

// Minimal precache only: the shell needed for an instant repeat load.
// Fonts/assets/pages are runtime-cached (stale-while-revalidate) as the
// app actually uses them, so first load does not fight the precache.
const STATIC_PRECACHE = [
  './',
  'manifest.json?v=' + VERSION,
  'icons/Icon-192.png',
  'flutter_bootstrap.js?v=' + VERSION,
  'main.dart.js?v=' + VERSION,
  CK + 'canvaskit.js',
  CK + 'canvaskit.wasm',
  'js/correction_sound.js?v=' + VERSION,
  'js/phonetic_search_bridge.js?v=' + VERSION,
  'js/pwa_install.js?v=' + VERSION,
  'js/qvp.js?v=' + VERSION,
  'js/sherpa-onnx-asr.js?v=' + VERSION,
  'js/sherpa_official_app.js?v=' + VERSION
];

self.addEventListener('install', (event) => {
  self.skipWaiting();
  event.waitUntil(
    caches.open(CACHE_NAME).then((cache) =>
      Promise.allSettled(
        STATIC_PRECACHE.map((url) =>
          cache.add(url).catch((err) =>
            console.warn('[SW] Precache skipped:', url, err)
          )
        )
      )
    )
  );
});

self.addEventListener('activate', (event) => {
  // Purge every older cache (v31 and before). No forced page reload:
  // index.html is no-cache, so the next navigation already gets v33.
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(
        keys.filter((k) => k !== CACHE_NAME).map((k) => caches.delete(k))
      ))
      .then(() => self.clients.claim())
  );
});

function addCoopCoepHeaders(response) {
  if (!response || response.status !== 200 || response.type === 'opaque' || response.bodyUsed) {
    return response;
  }
  if (response.headers.get('Cross-Origin-Opener-Policy') === 'same-origin') {
    return response;
  }
  try {
    const headers = new Headers(response.headers);
    headers.set('Cross-Origin-Opener-Policy', 'same-origin');
    headers.set('Cross-Origin-Embedder-Policy', 'credentialless');
    headers.set('Cross-Origin-Resource-Policy', 'cross-origin');
    return new Response(response.body, {
      status: response.status,
      statusText: response.statusText,
      headers
    });
  } catch (_) {
    return response;
  }
}

function ensureWasmMime(response, url) {
  if (!response || response.type === 'opaque' || response.bodyUsed) return response;
  if (url.pathname.endsWith('.wasm') &&
      response.headers.get('Content-Type') !== 'application/wasm') {
    try {
      const headers = new Headers(response.headers);
      headers.set('Content-Type', 'application/wasm');
      return new Response(response.body, {
        status: response.status,
        statusText: response.statusText,
        headers
      });
    } catch (_) {
      return response;
    }
  }
  return response;
}

function putInCache(request, response) {
  if (response && response.status === 200 && response.type !== 'opaque') {
    const clone = response.clone();
    caches.open(CACHE_NAME).then((cache) => cache.put(request, clone)).catch(() => {});
  }
}

// Immutable, version-addressed assets: serve from cache, never revalidate.
// A new release uses a new ?v= / canvaskit-vNN/ URL, so this cannot go stale.
function cacheFirst(event, url) {
  event.respondWith(
    caches.match(event.request).then((cached) => {
      if (cached) return ensureWasmMime(cached, url);
      return fetch(event.request).then((res) => {
        putInCache(event.request, res);
        return ensureWasmMime(res, url);
      }).catch(async () => {
        const fallback = await caches.match(event.request, { ignoreSearch: true });
        return fallback ? ensureWasmMime(fallback, url) : Response.error();
      });
    })
  );
}

// Unversioned same-origin assets: instant from cache, refreshed in the
// background so the next load is current without blocking this one.
function staleWhileRevalidate(event, url) {
  event.respondWith(
    caches.match(event.request).then((cached) => {
      const network = fetch(event.request).then((res) => {
        putInCache(event.request, res);
        return res;
      }).catch(() => null);
      if (cached) {
        event.waitUntil(network.catch(() => {}));
        return ensureWasmMime(addCoopCoepHeaders(cached), url);
      }
      return network.then(async (res) => {
        if (res) return ensureWasmMime(addCoopCoepHeaders(res), url);
        const fallback = await caches.match(event.request, { ignoreSearch: true });
        return fallback ? ensureWasmMime(addCoopCoepHeaders(fallback), url) : Response.error();
      });
    })
  );
}

self.addEventListener('fetch', (event) => {
  if (event.request.method !== 'GET') return;

  const url = new URL(event.request.url);

  // Model download is saved directly to IndexedDB by the app; never cache
  // the 72MB payload here and never block it behind the SW.
  if (url.pathname.includes('/download-model')) return;

  // On-demand Mushaf QVP pages are cached directly in IndexedDB.
  if (url.pathname.startsWith('/api/qvp') || url.hostname.includes('cdn.quran.ws')) return;

  // Stream Quran audio directly through the browser range pipeline.
  if (url.hostname.includes('everyayah.com') ||
      url.hostname.includes('mp3quran.net') ||
      url.pathname.endsWith('.mp3')) return;

  // Cross-origin (fonts CDN, etc.): let the browser HTTP cache handle it.
  if (url.origin !== self.location.origin) return;

  // Hard reload: bypass cache, fetch latest, refresh the cache copy.
  if (event.request.cache === 'reload' ||
      (event.request.headers.get('cache-control') || '').includes('no-cache')) {
    event.respondWith(
      fetch(event.request)
        .then((res) => {
          putInCache(event.request, res);
          return ensureWasmMime(addCoopCoepHeaders(res), url);
        })
        .catch(async () => {
          const cached = await caches.match(event.request, { ignoreSearch: true });
          return cached ? ensureWasmMime(addCoopCoepHeaders(cached), url) : Response.error();
        })
    );
    return;
  }

  // Navigations: network-first so a new release is picked up immediately,
  // with the cached shell as the offline fallback.
  if (event.request.mode === 'navigate') {
    event.respondWith(
      fetch(event.request)
        .then((res) => {
          if (res && res.status === 200) {
            const clone = res.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put('./', clone)).catch(() => {});
          }
          return addCoopCoepHeaders(res);
        })
        .catch(async () => {
          const cached = (await caches.match('./')) ||
            (await caches.match('index.html', { ignoreSearch: true }));
          return cached ? addCoopCoepHeaders(cached) : Response.error();
        })
    );
    return;
  }

  // Tiny metadata that must match the running build: network-first.
  if (/\/(version\.json|AssetManifest\.bin\.json|FontManifest\.json)$/.test(url.pathname)) {
    event.respondWith(
      fetch(event.request)
        .then((res) => { putInCache(event.request, res); return res; })
        .catch(async () => (await caches.match(event.request, { ignoreSearch: true })) || Response.error())
    );
    return;
  }

  // Versioned / immutable assets: cache-first, zero network on repeat loads.
  const isVersioned = url.searchParams.has('v') ||
    url.pathname.includes('/canvaskit-v' + VERSION + '/') ||
    url.pathname.endsWith('.wasm');
  if (isVersioned) {
    cacheFirst(event, url);
    return;
  }

  // Everything else same-origin (assets, fonts, unversioned scripts):
  // stale-while-revalidate.
  staleWhileRevalidate(event, url);
});
