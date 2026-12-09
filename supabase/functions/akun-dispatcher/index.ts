// Edge Function "akun-dispatcher": membuat akun input pengeluaran lapangan, reset PIN, dan hapus akun.
// Dipanggil dari menu Pengeluaran di dashboard. Hanya pengguna dashboard yang punya
// menu 'pengeluaran' yang boleh memakainya.
//
// Login dispatcher = nomor HP + PIN 6 digit. Di Supabase Auth, akunnya berupa email
// buatan <nomorhp>@<DISPATCHER_EMAIL_DOMAIN> dengan PIN sebagai password. Domainnya
// berbeda dengan akun driver, jadi satu nomor HP boleh punya akun driver dan dispatcher.

import { createClient } from 'npm:@supabase/supabase-js@2';

const DOMAIN = Deno.env.get('DISPATCHER_EMAIL_DOMAIN') || 'dispatcher.jmm.invalid';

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
    const anonKey = req.headers.get('apikey') || Deno.env.get('SUPABASE_ANON_KEY')!;
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

    // 1. Pastikan pemanggil adalah pengguna dashboard dengan menu pengeluaran
    const caller = createClient(url, anonKey, {
      global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
      auth: { persistSession: false },
    });
    const { data: me } = await caller.rpc('app_me');
    if (!me || !Array.isArray(me.tabs) || !me.tabs.includes('pengeluaran')) {
      return json({ error: 'Akses ditolak. Hanya pengguna dashboard dengan menu Pengeluaran.' }, 403);
    }

    const body = await req.json().catch(() => ({}));
    const aksi = String(body.aksi || '');
    const admin = createClient(url, serviceKey, { auth: { persistSession: false } });

    const cekPin = (pin: string) => {
      if (!/^\d{6}$/.test(pin)) return 'PIN harus 6 angka.';
      if (/^(\d)\1{5}$/.test(pin) || '0123456789'.includes(pin) || '9876543210'.includes(pin)) {
        return 'PIN terlalu mudah ditebak. Jangan pakai angka kembar atau berurutan.';
      }
      return '';
    };

    if (aksi === 'buat') {
      const nama = String(body.nama || '').trim().replace(/\s+/g, ' ');
      const client = String(body.client || '').trim();
      const hp = normalHp(body.hp);
      const pin = String(body.pin || '');
      if (nama.length < 3) return json({ error: 'Isi nama dispatcher.' }, 400);
      if (!client) return json({ error: 'Pilih client.' }, 400);
      if (!hp) return json({ error: 'No. HP tidak valid. Contoh: 081234567890' }, 400);
      const gp = cekPin(pin); if (gp) return json({ error: gp }, 400);
      const { data: ada } = await admin.from('dispatcher_akun').select('id').eq('login', hp).maybeSingle();
      if (ada) return json({ error: `No. HP ${hp} sudah dipakai akun dispatcher lain.` }, 409);

      const { data: u, error } = await admin.auth.admin.createUser({
        email: `${hp}@${DOMAIN}`, password: pin, email_confirm: true,
        app_metadata: { peran: 'dispatcher' },
      });
      if (error) throw error;
      const { data: row, error: eIns } = await admin.from('dispatcher_akun').insert({
        nama, client, login: hp, user_id: u.user.id, pin_diubah: new Date().toISOString(),
      }).select('id').single();
      if (eIns) { await admin.auth.admin.deleteUser(u.user.id); throw eIns; }
      return json({ ok: true, id: row.id, login: hp });
    }

    const id = String(body.id || '');
    if (!id) return json({ error: 'Akun belum dipilih.' }, 400);
    const { data: akun, error: eAkun } = await admin.from('dispatcher_akun').select('*').eq('id', id).maybeSingle();
    if (eAkun) throw eAkun;
    if (!akun) return json({ error: 'Akun tidak ditemukan.' }, 404);

    if (aksi === 'hapus') {
      const { error } = await admin.auth.admin.deleteUser(akun.user_id); // baris dispatcher_akun ikut terhapus
      if (error) throw error;
      return json({ ok: true });
    }

    if (aksi === 'reset') {
      const pin = String(body.pin || '');
      const gp = cekPin(pin); if (gp) return json({ error: gp }, 400);
      const { error } = await admin.auth.admin.updateUserById(akun.user_id, { password: pin });
      if (error) throw error;
      const { error: eUpd } = await admin.from('dispatcher_akun').update({ pin_diubah: new Date().toISOString() }).eq('id', id);
      if (eUpd) throw eUpd;
      return json({ ok: true, login: akun.login });
    }

    return json({ error: 'Aksi tidak dikenal.' }, 400);
  } catch (e) {
    const msg = e instanceof Error ? e.message : (e as { message?: string })?.message || String(e);
    return json({ error: msg }, 500);
  }
});
