-- =====================================================================
-- ABSENSI DRIVER - TAHAP 2: PLAT, SHIFT, FOTO ODOMETER (KM), LEMBUR
--
-- Aturan kerja:
-- * Jam kerja 12 jam. Shift Siang 06.00-18.00, shift Malam 18.00-06.00.
-- * Saat absen masuk dan pulang driver wajib: plat, shift (saat masuk),
--   foto selfie, foto odometer, dan angka KM.
-- * Kerja lebih dari 12 jam: driver wajib mengisi tugas lembur, lalu lembur
--   menunggu persetujuan pengguna dashboard yang punya menu Absensi Driver
--   (creator, manager, admin, atau staff). Lembur yang disetujui masuk ke
--   tabel lembur (sumber 'Absensi') dan slip gaji diperbarui.
-- * Plat/shift yang berbeda dari Papan Penugasan (Rekap Harian) hanya
--   DITANDAI, tidak mengubah Rekap Harian.
--
-- Cara pakai: jalankan file 20261206000000_absensi_driver.sql lebih dulu
-- (sudah), lalu salin seluruh isi file ini ke Supabase > SQL Editor > Run.
-- Aman dijalankan ulang. Data absen yang sudah ada tidak hilang.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. Kolom baru
-- ---------------------------------------------------------------------
alter table public.absensi
  add column if not exists plat               text,         -- plat yang dipilih driver
  add column if not exists plat_rencana       text,         -- plat dari Papan Penugasan / Rekap Harian
  add column if not exists shift_rencana      text,         -- shift dari Papan Penugasan / Rekap Harian
  add column if not exists beda_rencana       boolean not null default false,
  add column if not exists km_masuk           numeric,
  add column if not exists km_pulang          numeric,
  add column if not exists km_mundur          boolean not null default false, -- KM masuk lebih kecil dari KM terakhir unit itu
  add column if not exists masuk_foto_km      text,         -- foto odometer (path di bucket absensi-foto)
  add column if not exists pulang_foto_km     text,
  add column if not exists lembur_mulai       timestamptz,  -- jam lembur mulai dihitung
  add column if not exists lembur_menit       integer,      -- lembur yang diajukan (otomatis dari jam)
  add column if not exists lembur_tugas       text,         -- diisi driver
  add column if not exists lembur_status      text,         -- Menunggu / Disetujui / Ditolak
  add column if not exists lembur_menit_setuju integer,
  add column if not exists lembur_oleh        text,         -- email yang menyetujui / menolak
  add column if not exists lembur_waktu       timestamptz,
  add column if not exists lembur_alasan      text,         -- alasan tolak / potong jam
  add column if not exists lembur_id          text;         -- id baris di tabel lembur

do $$ begin
  alter table public.absensi add constraint absensi_lembur_status_chk
    check (lembur_status is null or lembur_status in ('Menunggu','Disetujui','Ditolak'));
exception when duplicate_object then null; end $$;

create index if not exists absensi_lembur_menunggu_idx on public.absensi (tanggal) where lembur_status = 'Menunggu';
create index if not exists absensi_plat_idx on public.absensi (plat, masuk);

-- Jam kerja: 12 jam, Siang 06.00, Malam 18.00
alter table public.lokasi_absen alter column jam_siang set default '06:00';
alter table public.lokasi_absen alter column jam_malam set default '18:00';
alter table public.lokasi_absen alter column jam_kerja set default 12;
update public.lokasi_absen set jam_siang = '06:00', jam_malam = '18:00', jam_kerja = 12
 where jam_siang = '07:00' and jam_malam = '19:00' and jam_kerja = 8;   -- hanya lokasi yang masih memakai angka bawaan lama

-- ---------------------------------------------------------------------
-- 2. Pengubahan oleh sistem (persetujuan lembur) tidak dianggap koreksi
-- ---------------------------------------------------------------------
create or replace function app.absensi_bi()
 returns trigger
 language plpgsql
 set search_path to ''
as $function$
begin
  if app.is_active() and coalesce(current_setting('app.sistem', true), '') <> '1' then
    if coalesce(trim(new.catatan), '') = '' then
      raise exception 'Isi alasan koreksi di kolom catatan.';
    end if;
    if tg_op = 'UPDATE' and new.catatan is not distinct from old.catatan then
      raise exception 'Tulis alasan koreksi yang baru di kolom catatan.';
    end if;
    new.manual := true;
  end if;
  return new;
end $function$;

-- ---------------------------------------------------------------------
-- 3. Fungsi bantu
-- ---------------------------------------------------------------------
-- Plat dibandingkan tanpa spasi/tanda baca, huruf besar: "BG 1234 xy" = "BG1234XY"
create or replace function app.plat_kunci(p text)
 returns text language sql immutable
as $function$ select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g')) $function$;

create or replace function app.nama_kunci(p text)
 returns text language sql immutable
as $function$ select lower(regexp_replace(trim(coalesce(p, '')), '\s+', ' ', 'g')) $function$;

-- Penugasan driver dari Rekap Harian (Papan Penugasan) untuk tanggal kerja yang sedang berjalan.
-- Sebelum jam 12 siang, penugasan shift malam kemarin juga dianggap berjalan.
create or replace function app.penugasan_driver(p_nama text)
 returns table(tanggal date, plat text, shift text)
 language sql stable security definer
 set search_path to ''
as $function$
  select g.tanggal, g.plat,
         case when g.shift ~* 'malam' then 'Malam' when g.shift ~* 'siang' then 'Siang' else null end
    from public.daily_logs g
   where app.nama_kunci(g.driver) = app.nama_kunci(p_nama)
     and (g.tanggal = (now() at time zone 'Asia/Jakarta')::date
          or (g.tanggal = (now() at time zone 'Asia/Jakarta')::date - 1
              and g.shift ~* 'malam' and (now() at time zone 'Asia/Jakarta')::time < '12:00'))
   order by g.tanggal desc
   limit 1
$function$;

-- Foto wajib ada di folder driver sendiri dan sudah terunggah.
create or replace function app.foto_ada(p_driver text, p_path text)
 returns boolean language sql stable security definer
 set search_path to ''
as $function$
  select coalesce(p_path, '') like p_driver || '/%'
     and exists (select 1 from storage.objects o where o.bucket_id = 'absensi-foto' and o.name = p_path)
$function$;

-- ---------------------------------------------------------------------
-- 4. Status untuk halaman absen (ditambah daftar plat, penugasan, KM, lembur)
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 5. Absen masuk: plat, shift, KM, foto selfie + foto odometer
-- ---------------------------------------------------------------------
drop function if exists public.absen_masuk(double precision, double precision, real, text, text);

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
  v_jarak integer; v_luar boolean := false; v_id text; v_km_akhir numeric;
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

  if exists (select 1 from public.absensi where driver_id = a.driver_id and tanggal = v_tgl and masuk is not null) then
    raise exception 'Kamu sudah absen masuk untuk tanggal ini.';
  end if;

  -- Bandingkan dengan penugasan (hanya ditandai)
  select * into t from app.penugasan_driver(d.name);
  if t.plat is not null and app.plat_kunci(t.plat) <> app.plat_kunci(v_plat) then v_beda := true; end if;
  if t.shift is not null and t.shift <> v_shift then v_beda := true; end if;
  v_shift_hitung := coalesce(t.shift, v_shift);   -- telat dihitung dari shift penugasan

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

  perform set_config('app.no_audit', '1', true);
  insert into public.absensi(driver_id, driver, client, lokasi_id, tanggal, shift, status,
                             masuk, masuk_lat, masuk_lng, masuk_akurasi, masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit,
                             plat, plat_rencana, shift_rencana, beda_rencana, km_masuk, km_mundur, masuk_foto_km)
  values (a.driver_id, coalesce(d.name, a.driver_id), coalesce(l.client, d.client), l.id, v_tgl, v_shift, 'Hadir',
          v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar, nullif(trim(p_alasan), ''), p_foto, v_telat,
          v_plat, t.plat, t.shift, v_beda, p_km, coalesce(p_km < v_km_akhir, false), p_foto_km)
  on conflict (driver_id, tanggal) do update      -- baris Izin/Sakit/Cuti/Alpa dari admin ditimpa absen asli
    set driver = excluded.driver, client = excluded.client, lokasi_id = excluded.lokasi_id, shift = excluded.shift,
        status = 'Hadir', masuk = excluded.masuk, masuk_lat = excluded.masuk_lat, masuk_lng = excluded.masuk_lng,
        masuk_akurasi = excluded.masuk_akurasi, masuk_jarak = excluded.masuk_jarak, masuk_luar = excluded.masuk_luar,
        masuk_alasan = excluded.masuk_alasan, masuk_foto = excluded.masuk_foto, telat_menit = excluded.telat_menit,
        plat = excluded.plat, plat_rencana = excluded.plat_rencana, shift_rencana = excluded.shift_rencana,
        beda_rencana = excluded.beda_rencana, km_masuk = excluded.km_masuk, km_mundur = excluded.km_mundur,
        masuk_foto_km = excluded.masuk_foto_km
  returning id into v_id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', v_shift, 'masuk', v_now, 'plat', v_plat,
                            'telat', v_telat, 'luar', v_luar, 'jarak', v_jarak, 'beda', v_beda,
                            'plat_rencana', t.plat, 'shift_rencana', t.shift);
end $function$;

-- ---------------------------------------------------------------------
-- 6. Absen pulang: KM, foto selfie + foto odometer, tugas lembur bila > jam kerja
-- ---------------------------------------------------------------------
drop function if exists public.absen_pulang(double precision, double precision, real, text, text);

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

-- ---------------------------------------------------------------------
-- 7. Persetujuan lembur (pengguna dashboard dengan menu Absensi Driver)
-- ---------------------------------------------------------------------
create or replace function public.absen_lembur_putus(p_id text, p_setuju boolean, p_menit integer default null, p_alasan text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  r public.absensi; v_menit integer; v_email text; v_lid text; v_mulai text; v_selesai text; v_slip boolean := false;
  v_ym text; v_client text;
begin
  if not app.can_tab('absensi') then raise exception 'Akses ditolak. Butuh menu Absensi Driver.'; end if;
  select * into r from public.absensi where id = p_id for update;
  if not found then raise exception 'Data absen tidak ditemukan.'; end if;
  if coalesce(r.lembur_menit, 0) <= 0 then raise exception 'Absen ini tidak punya pengajuan lembur.'; end if;
  select email into v_email from public.profiles where id = auth.uid();
  -- client mengikuti Data Driver supaya cocok dengan nama client di slip gaji
  select coalesce(nullif(btrim(d.client), ''), r.client) into v_client from public.drivers d where d.id = r.driver_id;
  v_client := coalesce(v_client, r.client, '');

  -- keputusan lama dibatalkan dulu (boleh mengubah keputusan)
  if r.lembur_id is not null then delete from public.lembur where id = r.lembur_id; end if;
  v_lid := null;

  if p_setuju then
    v_menit := coalesce(p_menit, r.lembur_menit);
    if v_menit < 1 or v_menit > r.lembur_menit then
      raise exception 'Jam lembur yang disetujui harus antara 1 dan % menit.', r.lembur_menit;
    end if;
    if v_menit < r.lembur_menit and coalesce(trim(p_alasan), '') = '' then
      raise exception 'Tulis alasan memotong jam lembur.';
    end if;
    v_mulai := to_char(r.lembur_mulai at time zone 'Asia/Jakarta', 'HH24:MI');
    v_selesai := to_char((r.lembur_mulai + make_interval(mins => v_menit)) at time zone 'Asia/Jakarta', 'HH24:MI');
    if exists (select 1 from public.lembur x
                where app.nama_kunci(x.driver) = app.nama_kunci(r.driver) and x.tanggal = r.tanggal and x.mulai = v_mulai) then
      raise exception 'Lembur % tanggal % jam % sudah ada (mungkin dari scan form lembur). Hapus salah satunya dulu.', r.driver, to_char(r.tanggal, 'DD/MM/YYYY'), v_mulai;
    end if;
    v_lid := 'LMB-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8);
    insert into public.lembur(id, client, driver, tanggal, mulai, selesai, jam, tugas, unit, sumber, oleh)
    values (v_lid, v_client, r.driver, r.tanggal, v_mulai, v_selesai, round(v_menit / 60.0, 2),
            coalesce(r.lembur_tugas, ''), coalesce(r.plat, ''), 'Absensi', coalesce(v_email, ''));
  else
    if coalesce(trim(p_alasan), '') = '' then raise exception 'Tulis alasan penolakan.'; end if;
  end if;

  perform set_config('app.sistem', '1', true);
  update public.absensi
     set lembur_status = case when p_setuju then 'Disetujui' else 'Ditolak' end,
         lembur_menit_setuju = case when p_setuju then v_menit end,
         lembur_oleh = v_email, lembur_waktu = now(), lembur_alasan = nullif(trim(p_alasan), ''), lembur_id = v_lid
   where id = r.id;
  perform set_config('app.sistem', '0', true);

  -- Perbarui slip gaji bulan itu (sama seperti menu Unggah). Kalau pemanggil tidak punya
  -- izin slip/timesheet, persetujuan tetap tersimpan; slip diperbarui saat lembur diterapkan.
  v_ym := to_char(r.tanggal, 'YYYY-MM');
  begin
    execute 'select public.app_terapkan_lembur($1, $2)' using v_ym, v_client;
    -- tidak ada lembur lagi bulan itu (mis. lembur dibatalkan): kembalikan lembur di slip yang belum terkirim ke 0
    if not exists (select 1 from public.lembur l where to_char(l.tanggal, 'YYYY-MM') = v_ym and btrim(l.client) = btrim(v_client)
                     and app.nama_kunci(l.driver) = app.nama_kunci(r.driver)) then
      update public.slip s set ot_qty = 0
       where btrim(s.client) = btrim(v_client) and app.nama_kunci(s.nama) = app.nama_kunci(r.driver)
         and app.parse_ym(s.periode) = v_ym and coalesce(s.status_kirim, '') <> 'Terkirim' and coalesce(s.ot_qty, 0) <> 0;
    end if;
    v_slip := true;
  exception when others then v_slip := false;
  end;

  return jsonb_build_object('ok', true, 'status', case when p_setuju then 'Disetujui' else 'Ditolak' end,
                            'menit', v_menit, 'ym', v_ym, 'client', v_client, 'slip', v_slip);
end $function$;

revoke all on function public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text) from public, anon;
revoke all on function public.absen_pulang(double precision, double precision, real, text, text, numeric, text, text) from public, anon;
revoke all on function public.absen_lembur_putus(text, boolean, integer, text) from public, anon;
grant execute on function public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text) to authenticated;
grant execute on function public.absen_pulang(double precision, double precision, real, text, text, numeric, text, text) to authenticated;
grant execute on function public.absen_lembur_putus(text, boolean, integer, text) to authenticated;
revoke all on function app.penugasan_driver(text) from public, anon;
revoke all on function app.foto_ada(text, text) from public, anon;

commit;

-- Cek: harus muncul 3 baris
select proname, pg_get_function_identity_arguments(oid) as argumen
  from pg_proc where proname in ('absen_masuk', 'absen_pulang', 'absen_lembur_putus') order by proname;
