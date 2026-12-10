// Edge Function "pindah-akun": pindah akun satu klik tanpa login ulang.
// Aturan pindah dihitung dari AKUN ASLI (tempat login dengan password), supaya tidak bisa naik pangkat lewat rantai pindah.
// Ubah aturan di RULES di bawah bila perlu.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });

// akun asli (peran) -> peran akun lain yang boleh dituju. Pindah kembali ke akun asli selalu boleh.
const RULES: Record<string, string[]> = {
  creator: ["manager", "admin", "staff"],
  manager: ["staff"],
  admin: ["staff"],
  staff: ["admin"],
};
// akun tertentu yang tetap tidak boleh dituju walau perannya diizinkan RULES.
// Ditulis sebagai SHA-256 dari email (huruf kecil) supaya email tidak tampil di repo publik.
// manager: akun HRD
const BLOCK: Record<string, string[]> = {
  manager: ["b9dbb7d27c9e314ba249048c8043e23b3bbe37f7cce0cbc6152f69ec5122abd9"],
};
const sha256 = async (t: string) =>
  Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(t)))).map((b) => b.toString(16).padStart(2, "0")).join("");
const ROLE_ORDER = ["creator", "manager", "admin", "staff"];
const TTL_MS = 12 * 3600 * 1000;

const enc = new TextEncoder();
const b64u = (u: Uint8Array) => btoa(String.fromCharCode(...u)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64u = (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
async function hmacKey(secret: string) {
  return await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}
async function sign(secret: string, p: { o: string; c: string; e: number }) {
  const body = b64u(enc.encode(JSON.stringify(p)));
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", await hmacKey(secret), enc.encode(body)));
  return body + "." + b64u(sig);
}
async function verify(secret: string, tok: string): Promise<{ o: string; c: string; e: number } | null> {
  try {
    const [body, sig] = String(tok || "").split(".");
    if (!body || !sig) return null;
    const ok = await crypto.subtle.verify("HMAC", await hmacKey(secret), unb64u(sig), enc.encode(body));
    if (!ok) return null;
    const p = JSON.parse(new TextDecoder().decode(unb64u(body)));
    return p && typeof p.o === "string" && typeof p.c === "string" && Number(p.e) > Date.now() ? p : null;
  } catch { return null; }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const url = Deno.env.get("SUPABASE_URL")!, svc = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const sb = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") || "" } } });
    const admin = createClient(url, svc, { auth: { persistSession: false, autoRefreshToken: false } });

    const me = (await sb.rpc("app_me")).data;
    if (!me) return json({ success: false, message: "SESI_HABIS: Sesi berakhir, silakan login lagi." }, 401);
    const meEmail = String(me.email).toLowerCase();

    const body = await req.json().catch(() => ({}));
    // akun asli: dari token bertanda tangan yang terikat ke akun saat ini; jika tidak ada, akun saat ini adalah akun asli
    const tok = await verify(svc, String(body.ot || ""));
    let originEmail = meEmail;
    if (tok && tok.c === meEmail) originEmail = tok.o;
    const org = (await admin.from("profiles").select("email,role,aktif").eq("email", originEmail).maybeSingle()).data;
    if (!org || !org.aktif) return json({ success: false, message: "SESI_HABIS: Akun asli tidak aktif, silakan login lagi." }, 401);
    const allowed = RULES[org.role] || [];

    const profs = (await admin.from("profiles").select("email,role,aktif").eq("aktif", true)).data || [];
    const blok = BLOCK[org.role] || [];
    const hashes = await Promise.all(profs.map((p) => sha256(String(p.email).trim().toLowerCase())));
    const targets = profs.filter((p, i) => p.email === org.email || (allowed.includes(p.role) && !blok.includes(hashes[i])));

    if (body.action === "list") {
      const accounts = targets
        .sort((a, b) => ROLE_ORDER.indexOf(a.role) - ROLE_ORDER.indexOf(b.role) || a.email.localeCompare(b.email))
        .map((p) => ({ email: p.email, role: p.role, self: p.email === org.email }));
      return json({ success: true, origin: org.email, current: meEmail, accounts });
    }

    if (body.action === "switch") {
      const to = String(body.email || "").trim().toLowerCase();
      const t = targets.find((p) => p.email === to);
      if (!t) return json({ success: false, message: "Akses ditolak. Anda tidak boleh pindah ke akun itu." }, 403);
      if (to === meEmail) return json({ success: false, message: "Anda sudah memakai akun itu." });
      const gl = await admin.auth.admin.generateLink({ type: "magiclink", email: to });
      const th = gl.data?.properties?.hashed_token;
      if (gl.error || !th) return json({ success: false, message: "Gagal menyiapkan pindah akun: " + (gl.error?.message || "tanpa token") }, 500);
      await admin.from("audit_log").insert({ user_email: org.email, aksi: "PINDAH_AKUN", tabel: "profiles", id_data: "-", detail: `${meEmail} -> ${to} (akun asli: ${org.email})` });
      const ot = to === org.email ? "" : await sign(svc, { o: org.email, c: to, e: Date.now() + TTL_MS });
      return json({ success: true, token_hash: th, ot, email: to, role: t.role, message: "Sekarang masuk sebagai " + to + " (" + t.role + ")." });
    }
    return json({ success: false, message: "Aksi tidak dikenal." }, 400);
  } catch (e) {
    return json({ success: false, message: "Kesalahan: " + (e as Error).message }, 500);
  }
});