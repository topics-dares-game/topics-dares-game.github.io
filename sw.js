/* أسئلة وأحكام — Service Worker
   Caches the game shell so the installed app opens fast and works offline.
   Live game state always comes from Supabase: cross-origin requests are
   never intercepted, so sync is untouched. */
var CACHE = "asaela-ahkam-v13"; /* v13: round r40 (layout audit: rose bouquet, hero art and game tiles shown whole with contain/aspect-ratio, tile art cream margins, fixed-bar safe padding, 320px wrapping; interface and logic otherwise unchanged); v12: round r39 (Round 1b: remaining game families on the apply_intent floor with server guards and shared scoring, wheel result generated server-side, dare index bound 0..99; interface unchanged); v11: round r38 (Round 1a state floor: apply_intent RPC with guards for cards/dares/compat/invites/roses/starring, ledger + equal XP + night cutoff, closeness spacing, presence table, version-first polling, AI approval gate; interface unchanged); v10 was round r37 (in-game room adoption: a player already standing inside a game adopts its «invited» room through the confirmed accept; presence now carries the current game so either side can confirm the flip; invited rooms older than 15 minutes are closed via a server-verified explicit close); v9 was round r36 «رواقان» (custom calm art set; compat rounds 7 questions, rapid rounds 12 questions); old caches are deleted on activate */
var SHELL = [
  "./",
  "./index.html",
  "./manifest.webmanifest",
  "./icon-192.png",
  "./icon-512.png",
  "./icon-maskable.png",
  "./apple-touch-icon.png",
  "assets/logo.webp",
  "assets/icon-192.png",
  "assets/icon-512.png",
  "assets/icon-maskable.png",
  "assets/apple-touch-icon.png",
  "assets/art-hero.webp",
  "assets/art-cardback.webp",
  "assets/art-roses.webp",
  "assets/tile-cards.webp",
  "assets/tile-who.webp",
  "assets/tile-xo.webp",
  "assets/tile-would.webp",
  "assets/tile-rps.webp",
  "assets/tile-complete.webp",
  "assets/tile-wheel.webp",
  "assets/tile-guess.webp",
  "assets/tile-memory.webp",
  "assets/tile-draw.webp",
  "assets/tile-letter.webp",
  "assets/tile-tf.webp",
  "assets/tile-word.webp",
  "assets/tile-deep.webp",
  "assets/tile-treasure.webp",
  "assets/tile-ifwe.webp",
  "assets/tile-compat.webp",
  "assets/tile-song.webp",
  "assets/tile-story.webp",
  "assets/tile-rank.webp",
  "assets/tile-rapid.webp",
  "assets/tile-chess.webp",
  "assets/tile-album.webp",
  "assets/tile-rose.webp",
  "assets/tile-coffee.webp"
];

self.addEventListener("install", function (event) {
  event.waitUntil(
    caches.open(CACHE).then(function (cache) {
      return Promise.all(SHELL.map(function (url) {
        return cache.add(url).catch(function () { /* one missing file never blocks install */ });
      }));
    }).then(function () { return self.skipWaiting(); })
  );
});

self.addEventListener("activate", function (event) {
  event.waitUntil(
    caches.keys().then(function (keys) {
      return Promise.all(keys.map(function (key) {
        return key === CACHE ? null : caches.delete(key);
      }));
    }).then(function () { return self.clients.claim(); })
  );
});

self.addEventListener("fetch", function (event) {
  var req = event.request;
  if (req.method !== "GET") return;
  var url;
  try { url = new URL(req.url); } catch (e) { return; }
  if (url.origin !== self.location.origin) return; /* Supabase, fonts, CDN: straight to network */

  if (req.mode === "navigate") {
    /* Page: network first so new versions arrive, cache fallback offline */
    event.respondWith(
      fetch(req).then(function (res) {
        var copy = res.clone();
        caches.open(CACHE).then(function (cache) { cache.put("./index.html", copy); });
        return res;
      }).catch(function () {
        return caches.match("./index.html").then(function (hit) { return hit || caches.match("./"); });
      })
    );
    return;
  }

  /* The page itself is ALWAYS network-first, whatever mode asks for it,
     so no client can keep running an old cached build. */
  if (url.pathname.endsWith("/index.html") || url.pathname.endsWith("/")) {
    event.respondWith(
      fetch(req).then(function (res) {
        var copy = res.clone();
        caches.open(CACHE).then(function (cache) { cache.put("./index.html", copy); });
        return res;
      }).catch(function () {
        return caches.match("./index.html").then(function (hit) { return hit || caches.match("./"); });
      })
    );
    return;
  }

  /* Same-origin files: cache first, refresh in the background */
  event.respondWith(
    caches.match(req).then(function (hit) {
      var network = fetch(req).then(function (res) {
        if (res && res.ok) {
          var copy = res.clone();
          caches.open(CACHE).then(function (cache) { cache.put(req, copy); });
        }
        return res;
      }).catch(function () { return hit; });
      return hit || network;
    })
  );
});
