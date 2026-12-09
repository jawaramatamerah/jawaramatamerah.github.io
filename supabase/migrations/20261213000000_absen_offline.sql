-- =====================================================================
-- ABSENSI DRIVER - MODE OFFLINE
-- Driver bisa absen tanpa sinyal: data dan foto disimpan di HP, lalu
-- dikirim otomatis saat ada sinyal. Waktu absen = jam HP saat menekan
-- kirim, dikoreksi dengan selisih jam HP terhadap jam server saat terkirim.
-- Absen offline ditandai (masuk_offline / pulang_offline, jam terkirim,
-- dan catatan pemeriksaan bila jam HP berubah atau terkirim terlambat).
-- Batas: paling lama 24 jam setelah absen.
-- Aman dijalankan ulang.
-- =====================================================================

begin;

alter table public.absensi
  add column if not exists masuk_offline boolean not null default false,
  add column if not exists masuk_terkirim timestamptz,
  add column if not exists pulang_offline boolean not null default false,
  add column if not exists pulang_terkirim timestamptz,
  add column if not exists offline_cek text;

-- Waktu absen offline (null bila absen online biasa)
--   p_waktu_hp     : jam HP (ms sejak 1970) saat driver menekan kirim
--   p_hp_kirim     : jam HP (ms) saat data benar-benar terkirim
--   p_selisih_lama : selisih jam server - jam HP (ms) saat HP terakhir online
create or replace function app.waktu_offline(p_waktu_hp bigint, p_hp_kirim bigint, p_selisih_lama bigint,
                                             out waktu timestamptz, out cek text)
language plpgsql stable set search_path = '' as $$
declare v_off interval; v_beda integer; v_jeda integer; c text[] := '{}';
begin
  if p_waktu_hp is null then return; end if;
  if p_hp_kirim is null or p_hp_kirim < p_waktu_hp then raise exception 'Data absen offline tidak lengkap. Ulangi absen.'; end if;
  v_off := now() - to_timestamp(p_hp_kirim / 1000.0);
  waktu := to_timestamp(p_waktu_hp / 1000.0) + v_off;
  if waktu > now() + interval '1 minute' then waktu := now(); end if;
  if waktu < now() - interval '24 hours' then
    raise exception 'Absen offline ini sudah lebih dari 24 jam dan tidak bisa dikirim. Hubungi admin untuk diisi manual.';
  end if;
  v_jeda := round(extract(epoch from (now() - waktu)) / 60);
  if v_jeda >= 180 then c := c || ('terkirim ' || round(v_jeda / 60.0, 1) || ' jam setelah absen'); end if;
  if p_selisih_lama is not null then
    v_beda := round(abs(extract(epoch from v_off) * 1000 - p_selisih_lama) / 60000);
    if v_beda >= 3 then c := c || ('jam HP berubah ' || v_beda || ' menit sejak terakhir online'); end if;
  else
    c := c || 'jam HP belum pernah dicocokkan';
  end if;
  cek := nullif(array_to_string(c, '; '), '');
end $$;

-- Ganti fungsi absen dengan versi yang menerima waktu offline (parameter baru opsional; HP versi lama tetap jalan)
drop function if exists public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text);
drop function if exists public.absen_pulang(double precision, double precision, real, text, text, numeric, text, text);

create or replace function public.absen_masuk(
  p_lat double precision, p_lng double precision, p_akurasi real,
  p_foto text, p_foto_km text, p_plat text, p_shift text, p_km numeric,
  p_alasan text default null,
  p_waktu_hp bigint default null, p_hp_kirim bigint default null, p_selisih_lama bigint default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen; t record;
  v_now timestamptz := now();
  v_jam time; v_tgl date; o record;
  v_plat text; v_shift text; v_shift_hitung text; v_beda boolean := false;
  v_target time; v_selisih integer; v_telat integer := 0;
  v_jarak integer; v_luar boolean := false; v_id text; v_km_akhir numeric; v_dobel boolean := false; v_ada text;
begin
  -- Absen offline: waktu dari HP, dikoreksi selisih jam HP saat terkirim
  select * into o from app.waktu_offline(p_waktu_hp, p_hp_kirim, p_selisih_lama);
  v_now := coalesce(o.waktu, now());
  v_jam := (v_now at time zone 'Asia/Jakarta')::time;
  v_tgl := (v_now at time zone 'Asia/Jakarta')::date;
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib aktif untuk absen.'; end if;
  if not app.foto_ada(a.driver_id, p_foto) then raise exception 'Foto selfie wajib. Ulangi ambil foto.'; end if;
  if not app.foto_ada(a.driver_id, p_foto_km) then raise exception 'Foto odometer (KM) wajib. Ulangi ambil foto.'; end if;
  if p_shift is null or p_shift not in ('Siang', 'Malam') then raise exception 'Pilih shift: Siang atau Malam.'; end if;
  if p_km is null or p_km < 0 or p_km > 9999999 then raise exception 'Isi angka KM sesuai odometer.'; end if;

  select u.plat into v_plat from public.units u
   where app.plat_kunci(u.plat) = app.plat_kunci(p_plat) and app.plat_kunci(p_plat) <> ''
   order by (coalesce(u.status, 'Aktif') ~* '^\s*aktif\s*$') desc limit 1;
  if v_plat is null then raise exception 'Plat % tidak ada di Master Unit. Pilih dari daftar.', coalesce(p_plat, ''); end if;

  if exists (select 1 from public.absensi
             where driver_id = a.driver_id and masuk is not null and pulang is null
               and masuk > v_now - interval '20 hours') then
    raise exception 'Kamu masih tercatat sudah masuk. Absen pulang dulu.';
  end if;

  select * into d from public.drivers where id = a.driver_id;
  select * into l from public.lokasi_absen where id = a.lokasi_id and aktif;

  v_shift := p_shift;
  -- Masuk shift malam lewat tengah malam tetap dihitung tanggal kemarin.
  if v_shift = 'Malam' and v_jam < '12:00' then v_tgl := v_tgl - 1; end if;

  -- Satu tanggal boleh dua shift (shift dobel: Siang lalu Malam), tapi tiap shift hanya sekali.
  if exists (select 1 from public.absensi where driver_id = a.driver_id and tanggal = v_tgl and masuk is not null and shift = v_shift) then
    raise exception 'Kamu sudah absen masuk shift % untuk tanggal ini.', v_shift;
  end if;
  v_dobel := exists (select 1 from public.absensi where driver_id = a.driver_id and tanggal = v_tgl and masuk is not null and shift <> v_shift);

  -- Bandingkan dengan penugasan (hanya ditandai)
  select * into t from app.penugasan_driver(d.name);
  if t.plat is not null and app.plat_kunci(t.plat) <> app.plat_kunci(v_plat) then v_beda := true; end if;
  if t.shift is not null and t.shift <> v_shift and not v_dobel then v_beda := true; end if;
  -- telat dihitung dari shift penugasan; shift kedua (dobel) dihitung dari shift yang diambil
  v_shift_hitung := case when v_dobel then v_shift else coalesce(t.shift, v_shift) end;

  -- KM tidak boleh mundur dibanding catatan terakhir unit yang sama (hanya ditandai)
  select greatest(coalesce(x.km_pulang, 0), coalesce(x.km_masuk, 0)) into v_km_akhir
    from public.absensi x
   where app.plat_kunci(x.plat) = app.plat_kunci(v_plat) and x.masuk is not null
   order by x.masuk desc limit 1;

  if l.id is not null then
    v_jarak := app.jarak_m(p_lat, p_lng, l.lat, l.lng);
    v_luar := v_jarak > l.radius_m;
  end if;
  v_target := case when v_shift_hitung = 'Siang' then coalesce(l.jam_siang, '06:00') else coalesce(l.jam_malam, '18:00') end;
  v_selisih := (extract(epoch from (v_jam - v_target)) / 60)::integer;
  if v_selisih < -720 then v_selisih := v_selisih + 1440; end if;   -- lewat tengah malam
  if v_selisih > 720 then v_selisih := v_selisih - 1440; end if;
  if v_selisih > coalesce(l.toleransi_menit, 15) then v_telat := v_selisih; end if;

  if v_luar and coalesce(trim(p_alasan), '') = '' then
    raise exception 'Kamu di luar lokasi (% m dari %). Isi alasannya.', v_jarak, l.nama;
  end if;

  -- Baris Izin/Sakit/Cuti/Alpa dari admin di tanggal (dan shift) yang sama ditimpa absen asli
  select id into v_ada from public.absensi
   where driver_id = a.driver_id and tanggal = v_tgl and masuk is null and (shift is null or shift = v_shift)
   order by (shift is null) limit 1;

  perform set_config('app.no_audit', '1', true);
  perform set_config('app.sistem', '1', true);
  if v_ada is not null then
    update public.absensi
       set driver = coalesce(d.name, a.driver_id), client = coalesce(l.client, d.client), lokasi_id = l.id, shift = v_shift,
           status = 'Hadir', masuk = v_now, masuk_lat = p_lat, masuk_lng = p_lng, masuk_akurasi = p_akurasi,
           masuk_jarak = v_jarak, masuk_luar = v_luar, masuk_alasan = nullif(trim(p_alasan), ''), masuk_foto = p_foto,
           telat_menit = v_telat, plat = v_plat, plat_rencana = t.plat, shift_rencana = t.shift, beda_rencana = v_beda,
           km_masuk = p_km, km_mundur = coalesce(p_km < v_km_akhir, false), masuk_foto_km = p_foto_km,
           masuk_offline = o.waktu is not null, masuk_terkirim = case when o.waktu is not null then now() end,
           offline_cek = nullif(concat_ws('; ', offline_cek, o.cek), '')
     where id = v_ada
    returning id into v_id;
  else
    insert into public.absensi(driver_id, driver, client, lokasi_id, tanggal, shift, status,
                               masuk, masuk_lat, masuk_lng, masuk_akurasi, masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit,
                               plat, plat_rencana, shift_rencana, beda_rencana, km_masuk, km_mundur, masuk_foto_km,
                               masuk_offline, masuk_terkirim, offline_cek)
    values (a.driver_id, coalesce(d.name, a.driver_id), coalesce(l.client, d.client), l.id, v_tgl, v_shift, 'Hadir',
            v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar, nullif(trim(p_alasan), ''), p_foto, v_telat,
            v_plat, t.plat, t.shift, v_beda, p_km, coalesce(p_km < v_km_akhir, false), p_foto_km,
            o.waktu is not null, case when o.waktu is not null then now() end, o.cek)
    returning id into v_id;
  end if;
  perform set_config('app.sistem', '0', true);
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', v_shift, 'masuk', v_now, 'plat', v_plat,
                            'telat', v_telat, 'luar', v_luar, 'jarak', v_jarak, 'beda', v_beda,
                            'plat_rencana', t.plat, 'shift_rencana', t.shift, 'dobel', v_dobel, 'offline', o.waktu is not null);
end $function$;

create or replace function public.absen_pulang(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_foto_km text, p_km numeric, p_lembur_tugas text default null, p_alasan text default null,
  p_waktu_hp bigint default null, p_hp_kirim bigint default null, p_selisih_lama bigint default null)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; r public.absensi; l public.lokasi_absen;
  v_now timestamptz := now(); v_jarak integer; v_luar boolean := false;
  v_jam_kerja numeric; v_mulai timestamptz; v_batas timestamptz; v_lembur integer := 0; o record;
begin
  select * into o from app.waktu_offline(p_waktu_hp, p_hp_kirim, p_selisih_lama);
  v_now := coalesce(o.waktu, now());
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib aktif untuk absen.'; end if;
  if not app.foto_ada(a.driver_id, p_foto) then raise exception 'Foto selfie wajib. Ulangi ambil foto.'; end if;
  if not app.foto_ada(a.driver_id, p_foto_km) then raise exception 'Foto odometer (KM) wajib. Ulangi ambil foto.'; end if;
  if p_km is null or p_km < 0 or p_km > 9999999 then raise exception 'Isi angka KM sesuai odometer.'; end if;

  select * into r from public.absensi
   where driver_id = a.driver_id and masuk is not null and pulang is null and masuk > v_now - interval '20 hours' and masuk < v_now
   order by masuk desc limit 1
   for update;
  if not found then raise exception 'Belum ada absen masuk yang bisa ditutup.'; end if;
  if r.km_masuk is not null and p_km < r.km_masuk then
    raise exception 'KM pulang (%) lebih kecil dari KM masuk (%). Periksa lagi angkanya.', p_km, r.km_masuk;
  end if;

  select * into l from public.lokasi_absen where id = coalesce(r.lokasi_id, a.lokasi_id) and aktif;
  if l.id is not null then
    v_jarak := app.jarak_m(p_lat, p_lng, l.lat, l.lng);
    v_luar := v_jarak > l.radius_m;
  end if;
  if v_luar and coalesce(trim(p_alasan), '') = '' then
    raise exception 'Kamu di luar lokasi (% m dari %). Isi alasannya.', v_jarak, l.nama;
  end if;

  -- Lembur: dihitung dari jam mulai shift (datang lebih awal tidak dihitung) + jam kerja.
  v_jam_kerja := coalesce(l.jam_kerja, 12);
  v_mulai := greatest(r.masuk,
    ((r.tanggal + case when (case when exists (select 1 from public.absensi x where x.driver_id = r.driver_id and x.tanggal = r.tanggal
                                                    and x.id <> r.id and x.masuk is not null and x.shift is distinct from r.shift)
                                  then r.shift else coalesce(r.shift_rencana, r.shift) end) = 'Siang' then coalesce(l.jam_siang, '06:00'::time)
                       else coalesce(l.jam_malam, '18:00'::time) end)::timestamp at time zone 'Asia/Jakarta'));
  v_batas := v_mulai + make_interval(mins => (v_jam_kerja * 60)::integer);
  if v_now > v_batas then v_lembur := floor(extract(epoch from (v_now - v_batas)) / 60)::integer; end if;
  -- lewat jam kerja kurang dari batas minimal lembur: tidak dihitung lembur
  if v_lembur < coalesce(l.lembur_min_menit, 30) then v_lembur := 0; end if;
  -- Lembur tidak lagi dibuat otomatis: driver mengajukan sendiri lewat ajukan_lembur(). Angka ini hanya saran.

  perform set_config('app.no_audit', '1', true);
  update public.absensi
     set pulang = v_now, pulang_lat = p_lat, pulang_lng = p_lng, pulang_akurasi = p_akurasi,
         pulang_jarak = v_jarak, pulang_luar = v_luar, pulang_alasan = nullif(trim(p_alasan), ''), pulang_foto = p_foto,
         km_pulang = p_km, pulang_foto_km = p_foto_km,
         pulang_offline = o.waktu is not null, pulang_terkirim = case when o.waktu is not null then now() end,
         offline_cek = nullif(concat_ws('; ', offline_cek, o.cek), '')
   where id = r.id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'masuk', r.masuk, 'pulang', v_now,
                            'jam', round(extract(epoch from (v_now - r.masuk)) / 3600, 2), 'luar', v_luar, 'jarak', v_jarak,
                            'km', p_km - coalesce(r.km_masuk, p_km), 'lembur_menit', 0,
                            'lembur_saran', v_lembur, 'lembur_mulai_saran', case when v_lembur > 0 then v_batas end, 'offline', o.waktu is not null);
end $function$;

revoke all on function public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text, bigint, bigint, bigint) from public, anon;
revoke all on function public.absen_pulang(double precision, double precision, real, text, text, numeric, text, text, bigint, bigint, bigint) from public, anon;
grant execute on function public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text, bigint, bigint, bigint) to authenticated;
grant execute on function public.absen_pulang(double precision, double precision, real, text, text, numeric, text, text, bigint, bigint, bigint) to authenticated;

commit;
