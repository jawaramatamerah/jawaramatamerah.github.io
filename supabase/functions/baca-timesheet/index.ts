// Edge Function "baca-timesheet": membaca scan timesheet / form lembur driver
// (PDF, JPG, PNG, WEBP) dengan Claude, lalu mengembalikan hasilnya sebagai JSON
// untuk menu Unggah Timesheet di dashboard. Fungsi ini TIDAK menyimpan apa pun;
// hasilnya masuk sebagai draf dan baru disimpan setelah disetujui di dashboard.
//
// Butuh secret Supabase ANTHROPIC_API_KEY (Edge Functions > Secrets).
// Hanya pengguna dashboard yang punya menu 'timesheet' yang boleh memanggilnya.

import { createClient } from 'npm:@supabase/supabase-js@2';
import Anthropic from 'npm:@anthropic-ai/sdk';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

const MIME_GAMBAR = ['image/jpeg', 'image/png', 'image/webp'];
const MAKS_GAMBAR = 5 * 1024 * 1024; // batas Claude per gambar
const MAKS_PDF = 25 * 1024 * 1024;

const str = { type: 'string' };
const SKEMA = {
  type: 'object',
  additionalProperties: false,
  required: ['nama', 'client_tertulis', 'lokasi', 'bulan', 'tahun', 'hari_kerja', 'lembur', 'catatan'],
  properties: {
    nama: str,
    client_tertulis: str,
    lokasi: str,
    bulan: { type: 'integer' },
    tahun: { type: 'integer' },
    hari_kerja: {
      type: 'array',
      items: {
        type: 'object', additionalProperties: false,
        required: ['tanggal', 'shift', 'unit', 'keterangan'],
        properties: { tanggal: str, shift: str, unit: str, keterangan: str },
      },
    },
    lembur: {
      type: 'array',
      items: {
        type: 'object', additionalProperties: false,
        required: ['tanggal', 'mulai', 'selesai', 'tugas', 'unit', 'ragu', 'alternatif'],
        properties: { tanggal: str, mulai: str, selesai: str, tugas: str, unit: str, ragu: { type: 'boolean' }, alternatif: str },
      },
    },
    catatan: str,
  },
};

const PETUNJUK = `Kamu membaca scan dokumen driver CV. Jawara Mata Merah (JMM): timesheet bulanan driver dan/atau form lembur driver. Tulisan sering tulisan tangan.

Timesheet: blok BULAN, NAMA, JABATAN, LOKASI; tabel NO, TANGGAL, JAM KERJA (06.00-18.00 = siang, 18.00-06.00 = malam), UNIT, KETERANGAN, tanda tangan.
Form lembur: "FORM LEMBUR DRIVER", Tanggal Lembur, tabel Nama, Tugas Lembur, Mulai Lembur, Selesai Lembur, UNIT; tanda tangan Driver / klien / CV. JMM.

Isi JSON sesuai skema:
- nama: nama driver persis seperti tertulis. client_tertulis: nama perusahaan klien jika tertulis (mis. dari kolom tanda tangan), kosong jika tidak ada. lokasi: lokasi kerja jika ada.
- bulan (1-12) dan tahun (4 digit) periode dokumen; 0 jika tidak terbaca.
- hari_kerja: satu baris untuk setiap tanggal yang benar-benar diisi/ditandatangani sebagai hari kerja. tanggal format YYYY-MM-DD. shift "Siang" atau "Malam" (kosong jika tak jelas). Lewati baris kosong.
- lembur: satu baris per lembur (dari form lembur, atau keterangan lembur di timesheet). tanggal YYYY-MM-DD; mulai dan selesai format HH:MM 24 jam. Jika satu angka/tulisan meragukan, isi tebakan terbaik, set ragu=true, dan tulis kemungkinan lain di alternatif. Jika tidak ada lembur, kosongkan array.
- catatan: hal penting yang perlu dicek manusia (coretan, tanda tangan kosong, dokumen terpotong). Kosong jika tidak ada.
Jangan mengarang data yang tidak tertulis; isi string kosong bila tidak terbaca.`;

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return json({ success: false, message: 'Metode tidak didukung.' }, 405);

  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const anonKey = req.headers.get('apikey') || Deno.env.get('SUPABASE_ANON_KEY')!;
    const caller = createClient(url, anonKey, {
      global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
      auth: { persistSession: false },
    });
    const { data: me } = await caller.rpc('app_me');
    if (!me || !Array.isArray(me.tabs) || !me.tabs.includes('timesheet')) {
      return json({ success: false, message: 'Akses ditolak. Hanya pengguna dengan menu Timesheet.' }, 403);
    }

    const apiKey = Deno.env.get('ANTHROPIC_API_KEY');
    if (!apiKey) return json({ success: false, message: 'Kunci API Claude belum dipasang (secret ANTHROPIC_API_KEY).' });

    const body = await req.json().catch(() => ({}));
    const mime = String(body.mime || '');
    const b64 = String(body.b64 || '').replace(/\s/g, '');
    if (!b64) return json({ success: false, message: 'Berkas kosong.' });
    const ukuran = Math.floor(b64.length * 3 / 4);

    let berkas: Anthropic.ContentBlockParam;
    if (mime === 'application/pdf') {
      if (ukuran > MAKS_PDF) return json({ success: false, message: 'PDF terlalu besar (maks 25 MB).' });
      berkas = { type: 'document', source: { type: 'base64', media_type: 'application/pdf', data: b64 } };
    } else if (MIME_GAMBAR.includes(mime)) {
      if (ukuran > MAKS_GAMBAR) return json({ success: false, message: 'Foto lebih dari 5 MB. Perkecil dulu (mis. kirim lewat WA lalu simpan ulang) atau ubah ke PDF.' });
      berkas = { type: 'image', source: { type: 'base64', media_type: mime as 'image/jpeg' | 'image/png' | 'image/webp', data: b64 } };
    } else {
      return json({ success: false, message: 'Jenis berkas tidak didukung. Pakai PDF, JPG, PNG, atau WEBP.' });
    }

    const client = new Anthropic({ apiKey });
    // fallbacks 'default': bila model menolak, server otomatis mengulang dengan model cadangan
    const res = await client.beta.messages.create({
      model: 'claude-opus-5-5',
      betas: ['server-side-fallback-2026-07-01'],
      fallbacks: 'default',
      max_tokens: 16000,
      output_config: { effort: 'medium', format: { type: 'json_schema', schema: SKEMA } },
      system: PETUNJUK,
      messages: [{ role: 'user', content: [berkas, { type: 'text', text: 'Baca dokumen ini. Nama berkas: ' + String(body.nama || '-') }] }],
    } as unknown as Anthropic.Beta.MessageCreateParamsNonStreaming) as unknown as Anthropic.Message;

    if (res.stop_reason === 'refusal') return json({ success: false, message: 'Pembaca menolak dokumen ini. Isi manual atau pakai Impor lembur.' });
    if (res.stop_reason === 'max_tokens') return json({ success: false, message: 'Dokumen terlalu panjang untuk dibaca sekaligus. Pecah per driver.' });
    const teks = res.content.filter((b) => b.type === 'text').map((b) => (b as Anthropic.TextBlock).text).join('');
    let data: Record<string, unknown>;
    try { data = JSON.parse(teks); } catch { return json({ success: false, message: 'Hasil bacaan tidak bisa diolah. Coba lagi.' }); }
    return json({ success: true, data });
  } catch (e) {
    if (e instanceof Anthropic.AuthenticationError) return json({ success: false, message: 'Kunci API Claude ditolak. Periksa secret ANTHROPIC_API_KEY.' });
    if (e instanceof Anthropic.RateLimitError) return json({ success: false, message: 'Pembaca sedang sibuk (batas pemakaian). Coba lagi sebentar.' });
    if (e instanceof Anthropic.BadRequestError) return json({ success: false, message: 'Berkas tidak bisa dibaca: ' + e.message });
    if (e instanceof Anthropic.APIError) return json({ success: false, message: 'Gagal menghubungi Claude (' + e.status + ').' });
    return json({ success: false, message: String((e as Error)?.message || e) });
  }
});
