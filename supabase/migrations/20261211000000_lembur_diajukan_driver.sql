-- =====================================================================
-- ABSENSI DRIVER - LEMBUR DIAJUKAN DRIVER
-- Lembur tidak lagi dibuat otomatis saat absen pulang. Driver mengajukan
-- sendiri (jam mulai, jam selesai, tugas) dari halaman absen, lalu admin
-- menyetujui di tab Persetujuan Lembur seperti biasa.
-- Aman dijalankan ulang.
-- =====================================================================

begin;

-- 1. Absen pulang: hanya mencatat pulang; perkiraan lembur dikembalikan sebagai saran
CREATE OR REPLACE FUNCTION public.absen_pulang(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_foto_km text, p_km numeric, p_lembur_tugas text DEFAULT NULL::text, p_alasan text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; r public.absensi; l public.lokasi_absen;
  v_now timestamptz := now(); v_jarak integer; v_luar boolean := false;
  v_jam_kerja numeric; v_mulai timestamptz; v_batas timestamptz; v_lembur integer := 0;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib aktif untuk absen.'; end if;
  if not app.foto_ada(a.driver_id, p_foto) then raise exception 'Foto selfie wajib. Ulangi ambil foto.'; end if;
  if not app.foto_ada(a.driver_id, p_foto_km) then raise exception 'Foto odometer (KM) wajib. Ulangi ambil foto.'; end if;
  if p_km is null or p_km < 0 or p_km > 9999999 then raise exception 'Isi angka KM sesuai odometer.'; end if;

  select * into r from public.absensi
   where driver_id = a.driver_id and masuk is not null and pulang is null and masuk > v_now - interval '20 hours'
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
         km_pulang = p_km, pulang_foto_km = p_foto_km
   where id = r.id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'masuk', r.masuk, 'pulang', v_now,
                            'jam', round(extract(epoch from (v_now - r.masuk)) / 3600, 2), 'luar', v_luar, 'jarak', v_jarak,
                            'km', p_km - coalesce(r.km_masuk, p_km), 'lembur_menit', 0,
                            'lembur_saran', v_lembur, 'lembur_mulai_saran', case when v_lembur > 0 then v_batas end);
end $function$;

-- 2. Status driver: riwayat membawa id dan detail lembur
CREATE OR REPLACE FUNCTION public.absen_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen; r public.absensi;
  v_plat text; v_shift text; t record;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then return null; end if;
  select * into d from public.drivers where id = a.driver_id;
  select * into l from public.lokasi_absen where id = a.lokasi_id and aktif;
  select * into r from public.absensi
   where driver_id = a.driver_id and masuk is not null
     and (tanggal = (now() at time zone 'Asia/Jakarta')::date
          or (pulang is null and masuk > now() - interval '20 hours'))
   order by masuk desc limit 1;

  select * into t from app.penugasan_driver(d.name);
  v_plat := coalesce(t.plat, nullif(trim(d.plat_kendaraan), ''));
  v_shift := coalesce(t.shift, case when d.shift ~* '^\s*siang\s*$' then 'Siang' when d.shift ~* '^\s*malam\s*$' then 'Malam' end);

  return jsonb_build_object(
    'driver_id', a.driver_id,
    'nama', d.name,
    'client', d.client,
    'sekarang', now(),
    'lokasi', case when l.id is null then null else jsonb_build_object(
                'nama', l.nama, 'lat', l.lat, 'lng', l.lng, 'radius', l.radius_m) end,
    'jam_kerja', coalesce(l.jam_kerja, 12),
    'lembur_min', coalesce(l.lembur_min_menit, 30),
    'jam_siang', to_char(coalesce(l.jam_siang, '06:00'::time), 'HH24:MI'),
    'jam_malam', to_char(coalesce(l.jam_malam, '18:00'::time), 'HH24:MI'),
    'usul', jsonb_build_object('plat', v_plat, 'shift', v_shift, 'dari_papan', t.plat is not null),
    -- unit aktif: milik client driver dulu, lalu client lain (driver kadang membawa unit client lain)
    'plat_list', coalesce((select jsonb_agg(jsonb_build_object('plat', u.plat, 'client', u.client)
                            order by (u.client is distinct from d.client), u.client, u.plat)
                           from public.units u
                          where coalesce(u.status, 'Aktif') ~* '^\s*aktif\s*$' and coalesce(trim(u.plat), '') <> ''), '[]'::jsonb),
    'absen', case when r.id is null then null else jsonb_build_object(
                'id', r.id, 'tanggal', r.tanggal, 'shift', r.shift, 'masuk', r.masuk, 'pulang', r.pulang,
                'telat', r.telat_menit, 'luar', r.masuk_luar, 'plat', r.plat, 'km_masuk', r.km_masuk,
                'lembur_status', r.lembur_status,
                'shift_dipakai', (select coalesce(jsonb_agg(x.shift), '[]'::jsonb) from public.absensi x
                                   where x.driver_id = r.driver_id and x.tanggal = r.tanggal and x.masuk is not null)) end,
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'tanggal', x.tanggal, 'shift', x.shift, 'status', x.status, 'masuk', x.masuk, 'pulang', x.pulang, 'telat', x.telat_menit,
                  'plat', x.plat, 'lembur_status', x.lembur_status,
                  'lembur_menit', coalesce(x.lembur_menit_setuju, x.lembur_menit), 'lembur_alasan', x.lembur_alasan,
                  'lembur_mulai', x.lembur_mulai, 'lembur_menit_ajuan', x.lembur_menit, 'lembur_tugas', x.lembur_tugas)
                  order by x.tanggal desc, x.masuk desc nulls last)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= (now() at time zone 'Asia/Jakarta')::date - 6), '[]'::jsonb));
end $function$;

-- 3. Ajukan / ubah lembur (driver)
create or replace function public.ajukan_lembur(p_id text, p_mulai timestamptz, p_selesai timestamptz, p_tugas text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  a public.driver_akun; r public.absensi; l public.lokasi_absen; v_menit integer; v_min integer;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  select * into r from public.absensi where id = p_id and driver_id = a.driver_id for update;
  if not found then raise exception 'Data absen tidak ditemukan.'; end if;
  if r.status <> 'Hadir' or r.masuk is null then raise exception 'Lembur hanya bisa diajukan untuk hari kamu hadir.'; end if;
  if r.pulang is null then raise exception 'Absen pulang dulu, baru ajukan lembur.'; end if;
  if r.tanggal < (now() at time zone 'Asia/Jakarta')::date - 6 then
    raise exception 'Pengajuan lembur paling lambat 7 hari. Hubungi admin.';
  end if;
  if r.lembur_status in ('Disetujui', 'Ditolak') then
    raise exception 'Lembur tanggal ini sudah % admin. Hubungi admin kalau perlu diubah.', lower(r.lembur_status);
  end if;
  if coalesce(length(trim(p_tugas)), 0) < 5 then raise exception 'Isi tugas lembur dengan jelas.'; end if;
  if p_mulai is null or p_selesai is null or p_selesai <= p_mulai then
    raise exception 'Jam selesai lembur harus setelah jam mulai.';
  end if;
  if p_mulai < r.masuk or p_selesai > r.pulang then
    raise exception 'Jam lembur harus di antara jam masuk (%) dan jam pulang (%).',
      to_char(r.masuk at time zone 'Asia/Jakarta', 'DD/MM HH24:MI'), to_char(r.pulang at time zone 'Asia/Jakarta', 'DD/MM HH24:MI');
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
end $$;

-- 4. Batalkan pengajuan lembur yang masih menunggu (driver)
create or replace function public.batal_lembur(p_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare a public.driver_akun; r public.absensi;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  select * into r from public.absensi where id = p_id and driver_id = a.driver_id for update;
  if not found then raise exception 'Data absen tidak ditemukan.'; end if;
  if r.lembur_status is distinct from 'Menunggu' then raise exception 'Hanya pengajuan yang masih menunggu yang bisa dibatalkan.'; end if;
  perform set_config('app.no_audit', '1', true);
  update public.absensi set lembur_mulai = null, lembur_menit = null, lembur_tugas = null, lembur_status = null where id = r.id;
  perform set_config('app.no_audit', '0', true);
end $$;

revoke all on function public.ajukan_lembur(text, timestamptz, timestamptz, text) from public, anon;
revoke all on function public.batal_lembur(text) from public, anon;
grant execute on function public.ajukan_lembur(text, timestamptz, timestamptz, text) to authenticated;
grant execute on function public.batal_lembur(text) to authenticated;

commit;
