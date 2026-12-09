// Service worker JMM: cukup untuk memenuhi syarat pemasangan aplikasi.
// Halaman selalu diambil dari jaringan lebih dulu (supaya versi baru langsung terpakai); cadangan lokal hanya bila offline.
// Permintaan ke Supabase tidak disentuh sama sekali. Dari CDN hanya pustaka supabase-js yang disimpan,
// supaya halaman absen driver tetap terbuka saat tidak ada sinyal (mode offline).
// Halaman absen driver (/absen/) dan pengeluaran lapangan (/pengeluaran/) memakai service worker yang sama;
// cadangan offline-nya halaman masing-masing, bukan dashboard.
const CACHE = 'jmm-shell-v12';
const SHELL = ['./', 'index.html', 'absen/', 'pengeluaran/', 'manifest.webmanifest', 'icon-192.png', 'icon-512.png'];
const SB_JS = 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2';
self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => Promise.all([
    c.addAll(SHELL).catch(() => {}),
    fetch(new Request(SB_JS, { mode: 'no-cors' })).then(r => c.put(SB_JS, r)).catch(() => {})
  ])).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim())); });
self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url);
  if (r.method !== 'GET') return;
  if (r.url === SB_JS) { // pustaka supabase-js: jaringan dulu, cadangan lokal bila offline
    e.respondWith(fetch(r).then(res => { const copy = res.clone(); caches.open(CACHE).then(c => c.put(SB_JS, copy)).catch(() => {}); return res; })
      .catch(() => caches.match(SB_JS).then(m => m || Response.error())));
    return;
  }
  if (u.origin !== self.location.origin) return; // Supabase / CDN lain: biarkan langsung
  e.respondWith(
    fetch(r, { cache: 'no-cache' }).then(res => {
      if (res && res.ok) { const copy = res.clone(); caches.open(CACHE).then(c => c.put(r, copy)).catch(() => {}); }
      return res;
    }).catch(() => caches.match(r, { ignoreSearch: true }).then(m => m || caches.match(u.pathname.indexOf('/absen/') >= 0 ? 'absen/' : u.pathname.indexOf('/pengeluaran/') >= 0 ? 'pengeluaran/' : 'index.html')))
  );
});
