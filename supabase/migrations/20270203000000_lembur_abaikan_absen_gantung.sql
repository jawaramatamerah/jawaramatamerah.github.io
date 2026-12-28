-- Cek "unit dibawa driver lain" di pengajuan lembur: absen tanpa absen pulang (gantung) tidak lagi dianggap
-- membawa unit selamanya. Absen itu dianggap selesai saat driver itu atau unit itu absen masuk lagi.
-- Contoh: Aldi Saputra 21/12 tanpa pulang memblokir lembur Zulkarnain 28/12 di BG 1534 BX.
CREATE OR REPLACE FUNCTION public.ajukan_lembur(p_id text, p_mulai timestamp with time zone, p_selesai timestamp with time zone, p_tugas text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; r public.absensi; l public.lokasi_absen; v_menit integer; v_min integer; o record; v_auto jsonb;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  select * into r from public.absensi where id = p_id and driver_id = a.driver_id for update;
  if not found then raise exception 'Data absen tidak ditemukan.'; end if;
  if app.client_tanpa_lembur(r.client) and not app.lembur_malam_dobel(r.id) then raise exception 'Client % tidak ada lembur.', r.client; end if;
  if r.status <> 'Hadir' or r.masuk is null then raise exception 'Lembur hanya bisa diajukan untuk hari kamu hadir.'; end if;
  if r.pulang is null then raise exception 'Absen pulang dulu, baru ajukan lembur.'; end if;
  if r.tanggal < (now() at time zone 'Asia/Jakarta')::date - 6 then
    raise exception 'Pengajuan lembur paling lambat 7 hari. Hubungi admin.';
  end if;
  if r.lembur_status in ('Disetujui', 'Ditolak') then
    raise exception 'Lembur tanggal ini sudah % admin. Hubungi admin kalau perlu diubah.', lower(r.lembur_status);
  end if;
  if coalesce(length(trim(p_tugas)), 0) < 5 then raise exception 'Isi tugas lembur dengan jelas.'; end if;
  -- jam lembur dihitung otomatis oleh sistem; jam kiriman HP diabaikan
  v_auto := app.lembur_otomatis(r.id);
  if v_auto is null then raise exception 'Tidak ada kelebihan jam kerja di absen ini, jadi lembur tidak bisa diajukan.'; end if;
  p_mulai := (v_auto->>'mulai')::timestamptz; p_selesai := (v_auto->>'selesai')::timestamptz;
  if p_mulai is null or p_selesai is null or p_selesai <= p_mulai then
    raise exception 'Jam selesai lembur harus setelah jam mulai.';
  end if;
  if p_mulai < r.masuk or p_selesai > r.pulang then
    raise exception 'Jam lembur harus di antara jam masuk (%) dan jam pulang (%).',
      to_char(r.masuk at time zone 'Asia/Jakarta', 'DD/MM HH24:MI'), to_char(r.pulang at time zone 'Asia/Jakarta', 'DD/MM HH24:MI');
  end if;
  -- Unit yang sama tidak boleh dibawa driver lain pada jam lembur yang diajukan
  -- (absen driver lain dengan unit ini yang jam kerjanya bertabrakan; yang belum pulang dihitung sampai absen berikutnya
  -- di unit itu / driver itu, atau sampai sekarang bila belum ada).
  if coalesce(trim(r.plat), '') <> '' then
    select x.driver, x.masuk, x.pulang into o from public.absensi x
     where app.plat_kunci(x.plat) = app.plat_kunci(r.plat) and x.driver_id <> r.driver_id and x.masuk is not null
       and x.masuk < p_selesai
       and coalesce(x.pulang,
                    -- absen tanpa pulang dianggap selesai saat unit/driver itu absen masuk lagi (absen gantung)
                    (select min(y.masuk) from public.absensi y where y.masuk > x.masuk
                       and (y.driver_id = x.driver_id or app.plat_kunci(y.plat) = app.plat_kunci(x.plat))),
                    now()) > p_mulai
     order by x.masuk limit 1;
    if found then
      raise exception 'Unit % dibawa % pada jam itu (% - %). Lembur dengan unit ini tidak bisa diajukan di jam tersebut.',
        r.plat, coalesce(o.driver, 'driver lain'), to_char(o.masuk at time zone 'Asia/Jakarta', 'DD/MM HH24:MI'),
        coalesce(to_char(o.pulang at time zone 'Asia/Jakarta', 'DD/MM HH24:MI'), 'belum pulang');
    end if;
  end if;
  select * into l from public.lokasi_absen where id = r.lokasi_id;
  v_min := coalesce(l.lembur_min_menit, 30);
  v_menit := floor(extract(epoch from (p_selesai - p_mulai)) / 60)::integer;
  if v_menit < v_min then raise exception 'Lembur minimal % menit.', v_min; end if;

  perform set_config('app.no_audit', '1', true);
  update public.absensi
     set lembur_mulai = p_mulai, lembur_menit = v_menit, lembur_tugas = trim(p_tugas), lembur_status = 'Menunggu',
         lembur_menit_setuju = null, lembur_oleh = null, lembur_waktu = null, lembur_alasan = null
   where id = r.id;
  perform set_config('app.no_audit', '0', true);
  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'shift', r.shift, 'mulai', p_mulai, 'selesai', p_selesai,
                            'menit', v_menit, 'tugas', trim(p_tugas), 'plat', r.plat);
end $function$;
