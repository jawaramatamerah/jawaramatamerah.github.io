// Edge Function "kirim-slip": kirim slip gaji ke email pekerja lewat Brevo.
// Hanya creator yang boleh memanggil. Rahasia yang dibutuhkan (Edge Functions > Secrets):
//   BREVO_API_KEY      kunci API Brevo (diawali xkeysib-)
//   BREVO_FROM_EMAIL   alamat pengirim yang sudah diverifikasi di Brevo
//   BREVO_FROM_NAME    (opsional) nama pengirim; bawaan: nama perusahaan di Pengaturan
import { createClient } from "npm:@supabase/supabase-js@2";
import { PDFDocument, StandardFonts, rgb } from "npm:pdf-lib@1.17.1";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const esc = (s: unknown) => String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" } as Record<string, string>)[c]);
const rp = (n: unknown) => "Rp " + String(Math.round(Number(n) || 0)).replace(/\B(?=(\d{3})+(?!\d))/g, ".");
const norm = (s: unknown) => String(s || "").trim().toLowerCase().replace(/\s+/g, " ");
const EMAIL_RE = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
const todayJkt = () => new Date(Date.now() + 7 * 36e5).toISOString().slice(0, 10);

// deno-lint-ignore no-explicit-any
type Row = Record<string, any>;

function hitung(s: Row, cfg: Row) {
  const co = Number(s.co_nom) || cfg.TARIF_CALLOUT, ot = Number(s.ot_nom) || cfg.TARIF_OVERTIME;
  const kotor = s.gaji_qty * s.gaji_nom + s.reg_qty * s.reg_nom + s.co_qty * co + s.ot_qty * ot + (Number(s.um_qty) || 0) * (Number(s.um_nom) || 0) + (Number(s.dsp_qty) || 0) * (Number(s.dsp_nom) || 0);
  const potongan = Number(s.pajak) + Number(s.jht_p) + Number(s.jp_p) + Number(s.kes_p) + (Number(s.pot_nom) || 0);
  return { kotor, potongan, bersih: kotor - potongan, co, ot };
}
function pickId(slip: Row, list: Row[], ok: (x: Row) => boolean) {
  const n = norm(slip.nama); if (!n) return null;
  const cand = list.filter((x) => norm(x.nama) === n && ok(x)); if (!cand.length) return null;
  return cand.find((x) => String(x.client).trim() === String(slip.client).trim()) || cand[0];
}
function slipHtml(s: Row, cfg: Row, pts: string) {
  const c = hitung(s, cfg);
  const td = "padding:5px 8px;border-bottom:1px solid #e2e8f0;font-size:12px;";
  const earn = [["Gaji Hari", s.gaji_qty, s.gaji_nom], ["Reguler Shift", s.reg_qty, s.reg_nom], ["Call Out", s.co_qty, c.co], ["Overtime", s.ot_qty, c.ot], ["Uang Makan", s.um_qty, s.um_nom], ["Gaji Dispatcher", s.dsp_qty, s.dsp_nom]].filter((r) => Number(r[1]) > 0);
  const ded = [["Pajak", s.pajak], ["BPJS JHT", s.jht_p], ["BPJS Pensiun", s.jp_p], ["BPJS Kesehatan", s.kes_p], [esc(s.pot_label) || "Potongan lain", s.pot_nom]].filter((r) => Number(r[1]) > 0);
  const earnRows = earn.length ? earn.map((r) => `<tr><td style="${td}">${r[0]}</td><td style="${td}text-align:center">${r[1]}</td><td style="${td}text-align:right">${rp(r[2])}</td><td style="${td}text-align:right">${rp(Number(r[1]) * Number(r[2]))}</td></tr>`).join("") : `<tr><td colspan="4" style="${td}color:#64748b">Tidak ada komponen pendapatan.</td></tr>`;
  const dedRows = ded.length ? ded.map((r) => `<tr><td style="${td}" colspan="3">${r[0]}</td><td style="${td}text-align:right">${rp(r[1])}</td></tr>`).join("") : `<tr><td colspan="4" style="${td}color:#64748b">Tidak ada potongan.</td></tr>`;
  const bpjsC = Number(s.jht_c) + Number(s.jp_c) + Number(s.kes_c);
  const info = (a: string, b: unknown) => `<tr><td style="padding:3px 8px;font-size:12px;width:110px;color:#475569">${a}</td><td style="padding:3px 8px;font-size:12px"><b>: ${esc(b || "-")}</b></td></tr>`;
  const th = "padding:6px 8px;background:#1e293b;color:#ffffff;font-size:11px;text-align:";
  return `<div style="font-family:Arial,Helvetica,sans-serif;color:#0f172a;max-width:640px;margin:auto;padding:16px;border:1px solid #cbd5e1;border-radius:8px">`
    + `<div style="text-align:center;border-bottom:3px solid #b91c1c;padding-bottom:8px"><div style="font-size:20px;font-weight:bold;color:#b91c1c">${esc(cfg.COMPANY_NAME)}</div><div style="font-size:10px;color:#475569">${esc(cfg.COMPANY_ADDRESS)}</div></div>`
    + `<p style="font-size:13px">Halo <b>${esc(s.nama)}</b>, berikut slip gaji periode <b>${esc(s.periode)}</b> (PDF terlampir).</p>`
    + `<div style="text-align:center;font-size:15px;font-weight:bold;margin:10px 0 2px">SLIP GAJI</div><div style="text-align:center;font-size:12px;color:#475569;margin-bottom:10px">Periode: ${esc(s.periode)}</div>`
    + `<table style="width:100%;border-collapse:collapse;margin-bottom:10px"><tr><td style="vertical-align:top;width:50%"><table style="border-collapse:collapse">${info("Nama", s.nama)}${info("No. Pekerja", pts || s.nomor)}${info("Posisi", s.posisi)}</table></td><td style="vertical-align:top"><table style="border-collapse:collapse">${info("Departemen", s.departemen)}${info("Lokasi Kerja", s.lokasi)}${info("Client", s.client)}</table></td></tr></table>`
    + `<table style="width:100%;border-collapse:collapse;border:1px solid #cbd5e1"><tr><th style="${th}left">PENDAPATAN</th><th style="${th}center">Qty</th><th style="${th}right">Tarif</th><th style="${th}right">Jumlah</th></tr>${earnRows}`
    + `<tr><td colspan="3" style="${td}font-weight:bold;background:#f1f5f9">Total Pendapatan Kotor</td><td style="${td}text-align:right;font-weight:bold;background:#f1f5f9">${rp(c.kotor)}</td></tr>`
    + `<tr><th style="${th}left" colspan="3">POTONGAN</th><th style="${th}right">Jumlah</th></tr>${dedRows}`
    + `<tr><td colspan="3" style="${td}font-weight:bold;background:#f1f5f9">Total Potongan</td><td style="${td}text-align:right;font-weight:bold;background:#f1f5f9;color:#dc2626">${rp(c.potongan)}</td></tr>`
    + `<tr><td colspan="3" style="padding:9px 8px;font-size:14px;font-weight:bold;background:#ecfdf5">TAKE HOME PAY</td><td style="padding:9px 8px;font-size:14px;font-weight:bold;text-align:right;background:#ecfdf5;color:#059669">${rp(c.bersih)}</td></tr></table>`
    + (bpjsC > 0 ? `<p style="font-size:11px;color:#475569;margin:10px 0 0">Informasi: BPJS ditanggung perusahaan ${rp(bpjsC)} (tidak dipotong dari gaji).</p>` : "")
    + `<p style="font-size:10px;color:#94a3b8;margin-top:16px">Email otomatis dari Dashboard Operasional. Dokumen ini bersifat rahasia.</p></div>`;
}

// PDF slip (A4) digambar langsung dengan pdf-lib; mengembalikan base64
async function slipPdf(s: Row, cfg: Row, pts: string): Promise<string> {
  const c = hitung(s, cfg);
  const doc = await PDFDocument.create();
  const page = doc.addPage([595, 842]);
  const F = await doc.embedFont(StandardFonts.Helvetica), B = await doc.embedFont(StandardFonts.HelveticaBold);
  const ink = rgb(0.06, 0.09, 0.16), grey = rgb(0.28, 0.33, 0.41), red = rgb(0.72, 0.11, 0.11), dark = rgb(0.12, 0.16, 0.23), line = rgb(0.8, 0.84, 0.88), soft = rgb(0.95, 0.96, 0.98);
  const L = 40, R = 555, W = R - L;
  const clean = (t: unknown) => String(t == null ? "" : t).replace(/[^\x20-\x7E\u00A0-\u00FF]/g, "?");
  const txt = (t: unknown, x: number, y: number, size = 10, font = F, color = ink) => page.drawText(clean(t), { x, y, size, font, color });
  const txtR = (t: unknown, xr: number, y: number, size = 10, font = F, color = ink) => { const s2 = clean(t); page.drawText(s2, { x: xr - font.widthOfTextAtSize(s2, size), y, size, font, color }); };
  const txtC = (t: unknown, xc: number, y: number, size = 10, font = F, color = ink) => { const s2 = clean(t); page.drawText(s2, { x: xc - font.widthOfTextAtSize(s2, size) / 2, y, size, font, color }); };
  let y = 800;
  txtC(cfg.COMPANY_NAME, 297.5, y, 20, B, red); y -= 15;
  txtC(cfg.COMPANY_ADDRESS, 297.5, y, 9, F, grey); y -= 8;
  page.drawRectangle({ x: L, y, width: W, height: 2.5, color: red }); y -= 30;
  txtC("SLIP GAJI", 297.5, y, 15, B); y -= 15;
  txtC("Periode: " + s.periode, 297.5, y, 10, F, grey); y -= 26;
  const info = (a: string, b: unknown, x: number, yy: number) => { txt(a, x, yy, 9.5, F, grey); txt(": " + (b || "-"), x + 82, yy, 9.5, B); };
  info("Nama", s.nama, L, y); info("Departemen", s.departemen, 300, y); y -= 15;
  info("No. Pekerja", pts || s.nomor, L, y); info("Lokasi Kerja", s.lokasi, 300, y); y -= 15;
  info("Posisi", s.posisi, L, y); info("Client", s.client, 300, y); y -= 28;
  const cx = { q: 300, t: 365, j: R - 8 };
  const head = (a: string, withCols: boolean) => {
    page.drawRectangle({ x: L, y: y - 5, width: W, height: 18, color: dark });
    txt(a, L + 8, y, 9, B, rgb(1, 1, 1));
    if (withCols) { txtC("Qty", cx.q, y, 9, B, rgb(1, 1, 1)); txtR("Tarif", cx.t + 40, y, 9, B, rgb(1, 1, 1)); }
    txtR("Jumlah", cx.j, y, 9, B, rgb(1, 1, 1)); y -= 22;
  };
  const row = (a: string, q: unknown, t: unknown, j: unknown) => {
    txt(a, L + 8, y, 10);
    if (q !== null) { txtC(q, cx.q, y, 10); txtR(rp(t), cx.t + 40, y, 10); }
    txtR(rp(j), cx.j, y, 10);
    page.drawLine({ start: { x: L, y: y - 6 }, end: { x: R, y: y - 6 }, thickness: 0.5, color: line }); y -= 20;
  };
  const total = (a: string, v: number, color = ink, big = false) => {
    page.drawRectangle({ x: L, y: y - 7, width: W, height: big ? 24 : 20, color: soft });
    txt(a, L + 8, y, big ? 12 : 10, B); txtR(rp(v), cx.j, y, big ? 12 : 10, B, color); y -= big ? 30 : 26;
  };
  head("PENDAPATAN", true);
  const earn = [["Gaji Hari", s.gaji_qty, s.gaji_nom], ["Reguler Shift", s.reg_qty, s.reg_nom], ["Call Out", s.co_qty, c.co], ["Overtime", s.ot_qty, c.ot], ["Uang Makan", s.um_qty, s.um_nom], ["Gaji Dispatcher", s.dsp_qty, s.dsp_nom]].filter((r) => Number(r[1]) > 0);
  if (!earn.length) { txt("Tidak ada komponen pendapatan.", L + 8, y, 10, F, grey); y -= 20; }
  earn.forEach((r) => row(String(r[0]), r[1], r[2], Number(r[1]) * Number(r[2])));
  total("Total Pendapatan Kotor", c.kotor); y -= 4;
  head("POTONGAN", false);
  const ded = [["Pajak", s.pajak], ["BPJS JHT", s.jht_p], ["BPJS Pensiun", s.jp_p], ["BPJS Kesehatan", s.kes_p], [s.pot_label || "Potongan lain", s.pot_nom]].filter((r) => Number(r[1]) > 0);
  if (!ded.length) { txt("Tidak ada potongan.", L + 8, y, 10, F, grey); y -= 20; }
  ded.forEach((r) => row(String(r[0]), null, null, r[1]));
  total("Total Potongan", c.potongan, rgb(0.86, 0.15, 0.15)); y -= 4;
  page.drawRectangle({ x: L, y: y - 9, width: W, height: 28, color: rgb(0.93, 0.99, 0.96) });
  txt("TAKE HOME PAY", L + 8, y, 13, B); txtR(rp(c.bersih), cx.j, y, 13, B, rgb(0.02, 0.59, 0.41)); y -= 40;
  const bpjsC = Number(s.jht_c) + Number(s.jp_c) + Number(s.kes_c);
  if (bpjsC > 0) { txt("Informasi: BPJS ditanggung perusahaan " + rp(bpjsC) + " (tidak dipotong dari gaji).", L, y, 9, F, grey); y -= 20; }
  txt("Dokumen ini dibuat otomatis oleh Dashboard Operasional dan bersifat rahasia.", L, 40, 8, F, rgb(0.58, 0.64, 0.72));
  return await doc.saveAsBase64();
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const key = Deno.env.get("BREVO_API_KEY"), from = Deno.env.get("BREVO_FROM_EMAIL");
    if (!key || !from) return json({ success: false, message: "Pengiriman email belum dikonfigurasi (BREVO_API_KEY / BREVO_FROM_EMAIL belum diisi di Supabase)." });

    const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
      global: { headers: { Authorization: req.headers.get("Authorization") || "" } },
    });
    const me = (await sb.rpc("app_me")).data;
    if (!me) return json({ success: false, message: "SESI_HABIS: Sesi berakhir, silakan login lagi." }, 401);
    if (me.role !== "creator") return json({ success: false, message: "Akses ditolak. Hanya creator yang boleh mengirim slip." }, 403);

    const body = await req.json().catch(() => ({}));
    const ids: string[] = Array.isArray(body.ids) ? body.ids.map(String).slice(0, 8) : [];
    const force = !!body.force;
    if (!ids.length) return json({ success: false, message: "Tidak ada slip yang dipilih." });

    const cfg: Row = { COMPANY_NAME: "CV. Jawara Mata Merah", COMPANY_ADDRESS: "", TARIF_CALLOUT: 250000, TARIF_OVERTIME: 20000 };
    ((await sb.from("settings").select("key,value")).data || []).forEach((r: Row) => {
      if (r.key in cfg && r.value !== "" && r.value != null) cfg[r.key] = typeof cfg[r.key] === "number" ? Number(r.value) : String(r.value);
    });
    const idn: Row[] = (await sb.from("identitas").select("client,nama,email")).data || [];
    const drv: Row[] = (await sb.from("drivers").select("client,name,pts_id")).data || [];
    const slips: Row[] = (await sb.from("slip").select("*").in("id", ids)).data || [];

    const results: Row[] = [];
    for (const id of ids) {
      const s = slips.find((x) => x.id === id);
      if (!s) { results.push({ id, nama: "?", status: "gagal", msg: "Slip tidak ditemukan." }); continue; }
      if (s.status_kirim === "Terkirim" && !force) {
        results.push({ id, nama: s.nama, status: "dilewati", dup: true, msg: "Slip sudah dikirim pada " + (s.tgl_kirim || "-") + ". Kirim ulang?" });
        continue;
      }
      const idr = pickId(s, idn, (i) => EMAIL_RE.test(String(i.email || "").trim()));
      if (!idr) { results.push({ id, nama: s.nama, status: "gagal", msg: `Email "${s.nama}" belum ada atau belum valid di menu Input Identitas (nama harus sama persis).` }); continue; }
      const to = String(idr.email).trim();
      const cand = drv.filter((d) => norm(d.name) === norm(s.nama) && String(d.pts_id || "").trim());
      const d = cand.find((x) => String(x.client).trim() === String(s.client).trim()) || cand[0];
      const html = slipHtml(s, cfg, d ? String(d.pts_id).trim() : "");
      let attachment: Row[] | undefined, pdfNote = "";
      try {
        attachment = [{ name: ("Slip Gaji " + s.periode + " - " + s.nama).replace(/[^A-Za-z0-9 ._-]/g, "").trim() + ".pdf", content: await slipPdf(s, cfg, d ? String(d.pts_id).trim() : "") }];
      } catch (e) { pdfNote = " (PDF gagal dibuat: " + (e as Error).message.slice(0, 80) + ")"; }
      try {
        const r = await fetch("https://api.brevo.com/v3/smtp/email", {
          method: "POST",
          headers: { "api-key": key, "Content-Type": "application/json", accept: "application/json" },
          body: JSON.stringify({
            sender: { name: Deno.env.get("BREVO_FROM_NAME") || cfg.COMPANY_NAME, email: from },
            to: [{ email: to, name: s.nama }],
            subject: `Slip Gaji ${s.periode} | ${cfg.COMPANY_NAME}`,
            htmlContent: html,
            ...(attachment ? { attachment } : {}),
          }),
        });
        if (!r.ok) {
          const t = await r.text();
          results.push({ id, nama: s.nama, status: "gagal", msg: "Gagal kirim email (" + r.status + "): " + t.slice(0, 160) });
          continue;
        }
      } catch (e) {
        results.push({ id, nama: s.nama, status: "gagal", msg: "Gagal kirim email: " + (e as Error).message });
        continue;
      }
      await sb.from("slip").update({ status_kirim: "Terkirim", tgl_kirim: todayJkt() }).eq("id", id);
      results.push({ id, nama: s.nama, status: "terkirim", msg: "Slip terkirim ke " + to + (attachment ? " (PDF terlampir)" : pdfNote) });
    }
    return json({ success: true, results });
  } catch (e) {
    return json({ success: false, message: "Kesalahan: " + (e as Error).message }, 500);
  }
});