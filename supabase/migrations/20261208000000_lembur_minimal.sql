-- =====================================================================
-- ABSENSI DRIVER - LEMBUR MINIMAL
-- Lewat jam kerja kurang dari batas minimal (bawaan 30 menit) tidak dihitung lembur
-- dan driver tidak diminta mengisi tugas lembur. Batas bisa diatur per lokasi.
-- Kalau lewat batas, seluruh menit di atas jam kerja dihitung lembur.
-- Aman dijalankan ulang.
-- =====================================================================

begin;

alter table public.lokasi_absen
  add column if not exists lembur_min_menit integer not null default 30;
do $$ begin
  alter table public.lokasi_absen add constraint lokasi_absen_lembur_min_chk check (lembur_min_menit between 0 and 240);
exception when duplicate_object then null; end $$;

create or replace function public.absen_status()
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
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
                'tanggal', r.tanggal, 'shift', r.shift, 'masuk', r.masuk, 'pulang', r.pulang,
                'telat', r.telat_menit, 'luar', r.masuk_luar, 'plat', r.plat, 'km_masuk', r.km_masuk,
                'lembur_status', r.lembur_status) end,
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'tanggal', x.tanggal, 'status', x.status, 'masuk', x.masuk, 'pulang', x.pulang, 'telat', x.telat_menit,
                  'plat', x.plat, 'lembur_status', x.lembur_status,
                  'lembur_menit', coalesce(x.lembur_menit_setuju, x.lembur_menit), 'lembur_alasan', x.lembur_alasan)
                  order by x.tanggal desc)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= (now() at time zone 'Asia/Jakarta')::date - 6), '[]'::jsonb));
end $function$;

create or replace function public.absen_pulang(
  p_lat double precision, p_lng double precision, p_akurasi real,
  p_foto text, p_foto_km text, p_km numeric,
  p_lembur_tugas text default null, p_alasan text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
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
    ((r.tanggal + case when coalesce(r.shift_rencana, r.shift) = 'Siang' then coalesce(l.jam_siang, '06:00'::time)
                       else coalesce(l.jam_malam, '18:00'::time) end)::timestamp at time zone 'Asia/Jakarta'));
  v_batas := v_mulai + make_interval(mins => (v_jam_kerja * 60)::integer);
  if v_now > v_batas then v_lembur := floor(extract(epoch from (v_now - v_batas)) / 60)::integer; end if;
  -- lewat jam kerja kurang dari batas minimal lembur: tidak dihitung lembur
  if v_lembur < coalesce(l.lembur_min_menit, 30) then v_lembur := 0; end if;
  if v_lembur > 0 and coalesce(trim(p_lembur_tugas), '') = '' then
    raise exception 'LEMBUR: Kamu bekerja lebih dari % jam (lembur % menit). Isi tugas lemburnya.', v_jam_kerja, v_lembur;
  end if;

  perform set_config('app.no_audit', '1', true);
  update public.absensi
     set pulang = v_now, pulang_lat = p_lat, pulang_lng = p_lng, pulang_akurasi = p_akurasi,
         pulang_jarak = v_jarak, pulang_luar = v_luar, pulang_alasan = nullif(trim(p_alasan), ''), pulang_foto = p_foto,
         km_pulang = p_km, pulang_foto_km = p_foto_km,
         lembur_mulai = case when v_lembur > 0 then v_batas end,
         lembur_menit = nullif(v_lembur, 0),
         lembur_tugas = case when v_lembur > 0 then trim(p_lembur_tugas) end,
         lembur_status = case when v_lembur > 0 then 'Menunggu' end,
         lembur_menit_setuju = null, lembur_oleh = null, lembur_waktu = null, lembur_alasan = null
   where id = r.id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'masuk', r.masuk, 'pulang', v_now,
                            'jam', round(extract(epoch from (v_now - r.masuk)) / 3600, 2), 'luar', v_luar, 'jarak', v_jarak,
                            'km', p_km - coalesce(r.km_masuk, p_km), 'lembur_menit', v_lembur);
end $function$;

commit;
