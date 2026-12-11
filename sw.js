/* Keeps a copy of the page (and its handwriting fonts) so the cheat sheet opens with no signal.
   Optional: index.html works without this file, it just needs a connection to load. */
const CACHE = 'cheat-sheet-v5';

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.add('./')).then(() => self.skipWaiting()));
});

self.addEventListener('activate', e => {
  e.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  const ours = url.origin === location.origin;
  const font = /^fonts\.(googleapis|gstatic)\.com$/.test(url.hostname);
  if (!ours && !font) return;
  e.respondWith(caches.open(CACHE).then(async cache => {
    const key = ours && req.mode === 'navigate' ? './' : req;
    const hit = await cache.match(key, { ignoreSearch: ours });
    const fresh = fetch(req).then(res => {
      if (res && (res.ok || res.type === 'opaque')) cache.put(key, res.clone());
      return res;
    }).catch(() => hit);
    /* the page itself: the newest copy when there is signal (so a change reaches everyone at once),
       the kept copy when there is none or it is slow */
    if (ours && req.mode === 'navigate' && hit) {
      const slow = new Promise(r => setTimeout(() => r(hit), 4000));
      return Promise.race([fresh.then(res => res || hit), slow]);
    }
    return hit || fresh;
  }));
});

/* Notifications (only on a phone that turned them on): "Kyle added 3 new things". The red number on the
   home-screen icon is how many are waiting; opening the app clears both. */
self.addEventListener('push', e => {
  let m = {};
  try { m = e.data ? e.data.json() : {}; } catch (x) { m = { title: 'Family Xmas', body: e.data ? e.data.text() : '' }; }
  e.waitUntil((async () => {
    await self.registration.showNotification(m.title || 'Family Xmas', {
      body: m.body || '', tag: m.tag || 'family-xmas', icon: 'icon-180.png', badge: 'icon-180.png',
      data: { url: m.url || self.registration.scope, go: m.go || 'family' }
    });
    const n = (await self.registration.getNotifications()).length;
    if (self.navigator.setAppBadge) await self.navigator.setAppBadge(n).catch(() => {});
  })());
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = (e.notification.data && e.notification.data.url) || self.registration.scope;
  e.waitUntil((async () => {
    const open = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of open) if (c.url.startsWith(self.registration.scope)) { await c.focus(); c.postMessage({ go: (e.notification.data && e.notification.data.go) || 'family' }); return; }
    await self.clients.openWindow(url);
  })());
});
