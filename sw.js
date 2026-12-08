// Service worker JMM: cukup untuk memenuhi syarat pemasangan aplikasi.
// Halaman selalu diambil dari jaringan lebih dulu (supaya versi baru langsung terpakai); cadangan lokal hanya bila offline.
// Permintaan ke Supabase dan CDN tidak disentuh sama sekali.
// Halaman absen driver (/absen/) memakai service worker yang sama; cadangan offline-nya halaman absen, bukan dashboard.
const CACHE = 'jmm-shell-v10';
const SHELL = ['./', 'index.html', 'manifest.webmanifest', 'icon-192.png', 'icon-512.png'];
self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL).catch(() => {})).then(() => self.skipWaiting())); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim())); });
self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url);
  if (r.method !== 'GET' || u.origin !== self.location.origin) return; // Supabase / CDN: biarkan langsung
  e.respondWith(
    fetch(r, { cache: 'no-cache' }).then(res => {
      if (res && res.ok) { const copy = res.clone(); caches.open(CACHE).then(c => c.put(r, copy)).catch(() => {}); }
      return res;
    }).catch(() => caches.match(r).then(m => m || caches.match(u.pathname.indexOf('/absen/') >= 0 ? 'absen/' : 'index.html')))
  );
});
