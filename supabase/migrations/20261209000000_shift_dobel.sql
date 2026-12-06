-- =====================================================================
-- ABSENSI DRIVER - SHIFT DOBEL
-- Driver boleh absen dua shift di tanggal kerja yang sama (Siang lalu Malam).
-- Tiap shift adalah satu catatan absen sendiri dan dihitung satu hari kerja.
-- Lembur shift kedua dihitung dari jam mulai shift yang diambil.
-- Aman dijalankan ulang.
-- =====================================================================

begin;

-- 1. Kunci unik: satu catatan per driver per tanggal per shift
alter table public.absensi drop constraint if exists absensi_driver_id_tanggal_key;
create unique index if not exists absensi_driver_tgl_shift_uq on public.absensi (driver_id, tanggal, (coalesce(shift, '')));

-- 2. Absen masuk
create or replace function public.absen_masuk(
  p_lat double precision, p_lng double precision, p_akurasi real,
  p_foto text, p_foto_km text, p_plat text, p_shift text, p_km numeric,
  p_alasan text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen; t record;
  v_now timestamptz := now();
  v_jam time := (now() at time zone 'Asia/Jakarta')::time;
  v_tgl date := (now() at time zone 'Asia/Jakarta')::date;
  v_plat text; v_shift text; v_shift_hitung text; v_beda boolean := false;
  v_target time; v_selisih integer; v_telat integer := 0;
  v_jarak integer; v_luar boolean := false; v_id text; v_km_akhir numeric; v_dobel boolean := false; v_ada text;
begin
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
           km_masuk = p_km, km_mundur = coalesce(p_km < v_km_akhir, false), masuk_foto_km = p_foto_km
     where id = v_ada
    returning id into v_id;
  else
    insert into public.absensi(driver_id, driver, client, lokasi_id, tanggal, shift, status,
                               masuk, masuk_lat, masuk_lng, masuk_akurasi, masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit,
                               plat, plat_rencana, shift_rencana, beda_rencana, km_masuk, km_mundur, masuk_foto_km)
    values (a.driver_id, coalesce(d.name, a.driver_id), coalesce(l.client, d.client), l.id, v_tgl, v_shift, 'Hadir',
            v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar, nullif(trim(p_alasan), ''), p_foto, v_telat,
            v_plat, t.plat, t.shift, v_beda, p_km, coalesce(p_km < v_km_akhir, false), p_foto_km)
    returning id into v_id;
  end if;
  perform set_config('app.sistem', '0', true);
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', v_shift, 'masuk', v_now, 'plat', v_plat,
                            'telat', v_telat, 'luar', v_luar, 'jarak', v_jarak, 'beda', v_beda,
                            'plat_rencana', t.plat, 'shift_rencana', t.shift, 'dobel', v_dobel);
end $function$;

-- 3. Absen pulang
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
    ((r.tanggal + case when (case when exists (select 1 from public.absensi x where x.driver_id = r.driver_id and x.tanggal = r.tanggal
                                                    and x.id <> r.id and x.masuk is not null and x.shift is distinct from r.shift)
                                  then r.shift else coalesce(r.shift_rencana, r.shift) end) = 'Siang' then coalesce(l.jam_siang, '06:00'::time)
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

-- 4. Status untuk halaman absen HP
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
                'lembur_status', r.lembur_status,
                'shift_dipakai', (select coalesce(jsonb_agg(x.shift), '[]'::jsonb) from public.absensi x
                                   where x.driver_id = r.driver_id and x.tanggal = r.tanggal and x.masuk is not null)) end,
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'tanggal', x.tanggal, 'shift', x.shift, 'status', x.status, 'masuk', x.masuk, 'pulang', x.pulang, 'telat', x.telat_menit,
                  'plat', x.plat, 'lembur_status', x.lembur_status,
                  'lembur_menit', coalesce(x.lembur_menit_setuju, x.lembur_menit), 'lembur_alasan', x.lembur_alasan)
                  order by x.tanggal desc, x.masuk desc nulls last)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= (now() at time zone 'Asia/Jakarta')::date - 6), '[]'::jsonb));
end $function$;

commit;
