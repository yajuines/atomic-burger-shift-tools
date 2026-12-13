// Atomic Burger Team: shows phone notifications and opens the right tab when one is tapped.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));

self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch { d = { body: e.data ? e.data.text() : '' }; }
  e.waitUntil(Promise.all([bumpBadge(), self.registration.showNotification(d.title || 'Atomic Burger Team', {
    body: d.body || '',
    icon: 'icon-192.png',
    tag: d.tag || undefined,
    renotify: !!d.tag,
    data: { url: typeof d.url === 'string' && d.url.startsWith('#') ? d.url : '' }
  })]));
});

// App icon number: the app saves its count here; each notification adds one until the app is opened.
async function bumpBadge() {
  try {
    if (!self.navigator.setAppBadge) return;
    const c = await caches.open('ab-badge'), r = await c.match('./__badge');
    const n = (r ? parseInt(await r.text(), 10) || 0 : 0) + 1;
    await c.put('./__badge', new Response(String(n)));
    await self.navigator.setAppBadge(n);
  } catch {}
}

self.addEventListener('notificationclick', e => {
  e.notification.close();
  const hash = (e.notification.data && e.notification.data.url) || '';
  e.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const w of wins) {
      if (w.url.startsWith(self.registration.scope)) {
        await w.focus();
        w.postMessage({ tab: hash.slice(1) });
        return;
      }
    }
    await self.clients.openWindow(new URL('./' + hash, self.registration.scope).href);
  })());
});
