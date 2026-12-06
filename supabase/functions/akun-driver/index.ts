// Edge Function "akun-driver": membuat akun absen driver, reset PIN, dan hapus akun.
// Dipanggil dari menu Absensi Driver di dashboard. Hanya pengguna dashboard yang
// punya menu 'absensi' yang boleh memakainya.
//
// Login driver = nomor HP + PIN 6 digit. Di Supabase Auth, akunnya berupa email
// buatan <nomorhp>@<DRIVER_EMAIL_DOMAIN> dengan PIN sebagai password. Email ini
// tidak pernah dikirimi surat; hanya dipakai sebagai nama login.

import { createClient } from 'npm:@supabase/supabase-js@2';

const DOMAIN = Deno.env.get('DRIVER_EMAIL_DOMAIN') || 'driver.jmm.invalid';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

// 0812-3456-7890 / +62 812 3456 7890 / 62812... -> 6281234567890
export function normalHp(v: unknown): string {
  let s = String(v ?? '').replace(/\D/g, '');
  if (s.startsWith('0')) s = '62' + s.slice(1);
  else if (s.startsWith('8')) s = '62' + s;
  return /^628\d{7,12}$/.test(s) ? s : '';
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return json({ error: 'Metode tidak didukung.' }, 405);

  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    // kunci publik yang dipakai dashboard (sb_publishable_...); kunci anon lama sebagai cadangan
    const anonKey = req.headers.get('apikey') || Deno.env.get('SUPABASE_ANON_KEY')!;
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

    // 1. Pastikan pemanggil adalah pengguna dashboard dengan menu absensi
    const caller = createClient(url, anonKey, {
      global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
      auth: { persistSession: false },
    });
    const { data: me } = await caller.rpc('app_me');
    if (!me || !Array.isArray(me.tabs) || !me.tabs.includes('absensi')) {
      return json({ error: 'Akses ditolak. Hanya pengguna dashboard dengan menu Absensi Driver.' }, 403);
    }

    const body = await req.json().catch(() => ({}));
    const aksi = String(body.aksi || '');
    const driverId = String(body.driver_id || '');
    const pin = String(body.pin || '');
    if (!driverId) return json({ error: 'Driver belum dipilih.' }, 400);

    const admin = createClient(url, serviceKey, { auth: { persistSession: false } });

    const { data: drv, error: eDrv } = await admin.from('drivers').select('id,name,phone,client').eq('id', driverId).maybeSingle();
    if (eDrv) throw eDrv;
    if (!drv) return json({ error: 'Driver tidak ditemukan.' }, 404);

    const { data: akun, error: eAkun } = await admin.from('driver_akun').select('*').eq('driver_id', driverId).maybeSingle();
    if (eAkun) throw eAkun;

    if (aksi === 'hapus') {
      if (!akun) return json({ ok: true });
      const { error } = await admin.auth.admin.deleteUser(akun.user_id); // baris driver_akun ikut terhapus
      if (error) throw error;
      return json({ ok: true });
    }

    if (!/^\d{6}$/.test(pin)) return json({ error: 'PIN harus 6 angka.' }, 400);
    if (/^(\d)\1{5}$/.test(pin) || '0123456789'.includes(pin) || '9876543210'.includes(pin)) {
      return json({ error: 'PIN terlalu mudah ditebak. Jangan pakai angka kembar atau berurutan.' }, 400);
    }
    let hp = normalHp(drv.phone);
    if (!hp) {
      // No. HP kosong di Data Driver: pakai No. HP dari Input Identitas (nama sama, client sama diutamakan)
      const kunci = (s: unknown) => String(s ?? '').trim().replace(/\s+/g, ' ').toLowerCase();
      const { data: idt } = await admin.from('identitas').select('nama,hp,client');
      const cocok = (idt || []).filter((i) => kunci(i.nama) === kunci(drv.name) && normalHp(i.hp))
        .sort((a, b) => Number(kunci(b.client) === kunci(drv.client)) - Number(kunci(a.client) === kunci(drv.client)));
      if (cocok.length) hp = normalHp(cocok[0].hp);
    }
    if (!hp) return json({ error: `No. HP ${drv.name} belum diisi atau tidak valid. Isi dulu di Data Driver atau Input Identitas.` }, 400);
    const email = `${hp}@${DOMAIN}`;

    const { data: pakai } = await admin.from('driver_akun').select('driver_id').eq('login', hp).maybeSingle();
    if (pakai && pakai.driver_id !== driverId) {
      return json({ error: `No. HP ${hp} sudah dipakai akun driver lain.` }, 409);
    }

    if (aksi === 'buat') {
      if (akun) return json({ error: 'Driver ini sudah punya akun. Pakai Reset PIN.' }, 409);
      const lokasiId = body.lokasi_id ? String(body.lokasi_id) : null;
      const { data: u, error } = await admin.auth.admin.createUser({
        email, password: pin, email_confirm: true,
        app_metadata: { peran: 'driver', driver_id: driverId },
      });
      if (error) throw error;
      const { error: eIns } = await admin.from('driver_akun').insert({
        driver_id: driverId, user_id: u.user.id, login: hp, lokasi_id: lokasiId, pin_diubah: new Date().toISOString(),
      });
      if (eIns) { await admin.auth.admin.deleteUser(u.user.id); throw eIns; }
      return json({ ok: true, login: hp });
    }

    if (aksi === 'reset') {
      if (!akun) return json({ error: 'Driver ini belum punya akun. Buat akun dulu.' }, 404);
      const { error } = await admin.auth.admin.updateUserById(akun.user_id, { email, password: pin, email_confirm: true });
      if (error) throw error;
      const { error: eUpd } = await admin.from('driver_akun')
        .update({ login: hp, pin_diubah: new Date().toISOString() }).eq('driver_id', driverId);
      if (eUpd) throw eUpd;
      return json({ ok: true, login: hp });
    }

    return json({ error: 'Aksi tidak dikenal.' }, 400);
  } catch (e) {
    const msg = e instanceof Error ? e.message : (e as { message?: string })?.message || String(e);
    return json({ error: msg }, 500);
  }
});
