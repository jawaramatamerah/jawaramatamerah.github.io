-- =====================================================================
-- ABSENSI DRIVER
-- Tabel lokasi absen, akun driver, catatan absen, fungsi absen masuk/pulang,
-- aturan akses (RLS) dan bucket foto selfie.
--
-- Cara pakai: salin seluruh isi file ini ke Supabase > SQL Editor, lalu Run.
-- Aman dijalankan ulang. Tidak mengubah atau menghapus data yang sudah ada.
--
-- Prinsip keamanan:
-- * Akun driver TIDAK dimasukkan ke tabel profiles. Bagi dashboard, akun driver
--   bukan pengguna (app.is_active() = false), jadi tidak bisa membaca data apa pun.
-- * Driver tidak menulis langsung ke tabel. Absen hanya lewat fungsi
--   absen_masuk() / absen_pulang() yang memakai jam server, menghitung jarak,
--   dan menolak absen ganda.
-- * Semua jam memakai WIB (Asia/Jakarta).
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. Menu baru 'absensi' di daftar izin (sama seperti sebelumnya + 'absensi')
-- ---------------------------------------------------------------------
create or replace function app.all_tabs()
 returns text[]
 language sql
 immutable
as $function$
  select array['dailyLogs','timesheet','absensi','proforma','invoice','bast','slip','rekapgaji','pengeluaran',
               'ccf','units','drivers','identitas','clients','po','penawaran','kontrak','pemasukan',
               'kategori','matrix','backup','pengaturan','users']
$function$;

-- ---------------------------------------------------------------------
-- 2. Tabel
-- ---------------------------------------------------------------------

-- Titik lokasi tempat driver absen (satu klien bisa punya beberapa titik).
create table if not exists public.lokasi_absen (
  id              text primary key default 'LOK-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8),
  client          text not null,
  nama            text not null,
  lat             double precision not null check (lat between -90 and 90),
  lng             double precision not null check (lng between -180 and 180),
  radius_m        integer not null default 300 check (radius_m between 50 and 5000),
  jam_siang       time not null default '07:00',   -- jam masuk shift siang
  jam_malam       time not null default '19:00',   -- jam masuk shift malam
  toleransi_menit integer not null default 15 check (toleransi_menit between 0 and 240),
  jam_kerja       numeric not null default 8 check (jam_kerja > 0 and jam_kerja <= 24), -- di atas ini dihitung lembur
  aktif           boolean not null default true,
  ts              timestamptz not null default now()
);

-- Akun login absen milik driver. Dibuat oleh Edge Function "akun-driver".
create table if not exists public.driver_akun (
  id          text primary key default 'AKD-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8),
  driver_id   text not null unique,                 -- drivers.id
  user_id     uuid not null unique references auth.users(id) on delete cascade,
  login       text not null unique,                 -- nomor HP yang dinormalkan, contoh 6281234567890
  lokasi_id   text references public.lokasi_absen(id) on delete set null,
  aktif       boolean not null default true,
  pin_diubah  timestamptz,
  ts          timestamptz not null default now()
);

-- Catatan absen: satu baris per driver per tanggal kerja.
create table if not exists public.absensi (
  id             text primary key default 'ABS-' || substr(md5(random()::text || clock_timestamp()::text), 1, 10),
  driver_id      text not null,                      -- drivers.id
  driver         text not null,                      -- nama driver (menu lain menautkan driver lewat nama)
  client         text,
  lokasi_id      text references public.lokasi_absen(id) on delete set null,
  tanggal        date not null,                      -- tanggal kerja (shift malam ikut tanggal masuk)
  shift          text check (shift in ('Siang','Malam')),
  status         text not null default 'Hadir' check (status in ('Hadir','Izin','Sakit','Cuti','Alpa')),
  masuk          timestamptz,
  masuk_lat      double precision,
  masuk_lng      double precision,
  masuk_akurasi  real,
  masuk_jarak    integer,                            -- meter dari titik lokasi
  masuk_luar     boolean not null default false,     -- di luar radius lokasi
  masuk_alasan   text,
  masuk_foto     text,                               -- path di bucket absensi-foto
  pulang         timestamptz,
  pulang_lat     double precision,
  pulang_lng     double precision,
  pulang_akurasi real,
  pulang_jarak   integer,
  pulang_luar    boolean not null default false,
  pulang_alasan  text,
  pulang_foto    text,
  telat_menit    integer not null default 0,
  manual         boolean not null default false,     -- pernah diisi/dikoreksi admin
  catatan        text,                               -- alasan koreksi admin
  ts             timestamptz not null default now(),
  unique (driver_id, tanggal)
);

create index if not exists absensi_tanggal_idx on public.absensi (tanggal);
create index if not exists absensi_terbuka_idx on public.absensi (driver_id, masuk) where pulang is null;

-- ---------------------------------------------------------------------
-- 3. Fungsi bantu
-- ---------------------------------------------------------------------

-- Jarak dua titik GPS dalam meter (rumus haversine).
create or replace function app.jarak_m(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
 returns integer
 language sql
 immutable
as $function$
  select round(2 * 6371000 * asin(sqrt(
           power(sin(radians(lat2 - lat1) / 2), 2) +
           cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2))))::integer
$function$;

-- drivers.id milik akun driver yang sedang login (null bila bukan driver / nonaktif).
create or replace function app.driver_id_saya()
 returns text
 language sql
 stable security definer
 set search_path to ''
as $function$
  select driver_id from public.driver_akun where user_id = auth.uid() and aktif
$function$;

-- Koreksi oleh admin wajib beralasan dan ditandai manual.
-- (Absen dari HP driver lewat fungsi absen_*, di situ app.is_active() = false.)
create or replace function app.absensi_bi()
 returns trigger
 language plpgsql
 set search_path to ''
as $function$
begin
  if app.is_active() then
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

drop trigger if exists absensi_bi on public.absensi;
create trigger absensi_bi before insert or update on public.absensi
  for each row execute function app.absensi_bi();

-- Catat perubahan ke audit_log (pola yang sama dengan tabel lain).
drop trigger if exists audit_absensi on public.absensi;
create trigger audit_absensi after insert or update or delete on public.absensi
  for each row execute function app.audit();
drop trigger if exists audit_lokasi_absen on public.lokasi_absen;
create trigger audit_lokasi_absen after insert or update or delete on public.lokasi_absen
  for each row execute function app.audit();
drop trigger if exists audit_driver_akun on public.driver_akun;
create trigger audit_driver_akun after insert or update or delete on public.driver_akun
  for each row execute function app.audit();

-- ---------------------------------------------------------------------
-- 4. Fungsi untuk halaman absen driver
-- ---------------------------------------------------------------------

-- Data awal halaman absen: identitas driver, lokasi, absen yang sedang berjalan, riwayat 7 hari.
create or replace function public.absen_status()
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen; r public.absensi;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then return null; end if;
  select * into d from public.drivers where id = a.driver_id;
  select * into l from public.lokasi_absen where id = a.lokasi_id and aktif;
  -- absen hari ini, atau shift (malam) yang belum ditutup
  select * into r from public.absensi
   where driver_id = a.driver_id and masuk is not null
     and (tanggal = (now() at time zone 'Asia/Jakarta')::date
          or (pulang is null and masuk > now() - interval '20 hours'))
   order by masuk desc limit 1;
  return jsonb_build_object(
    'driver_id', a.driver_id,
    'nama', d.name,
    'client', d.client,
    'sekarang', now(),
    'lokasi', case when l.id is null then null else jsonb_build_object(
                'nama', l.nama, 'lat', l.lat, 'lng', l.lng, 'radius', l.radius_m) end,
    'absen', case when r.id is null then null else jsonb_build_object(
                'tanggal', r.tanggal, 'shift', r.shift, 'masuk', r.masuk, 'pulang', r.pulang,
                'telat', r.telat_menit, 'luar', r.masuk_luar) end,
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'tanggal', x.tanggal, 'status', x.status, 'masuk', x.masuk, 'pulang', x.pulang, 'telat', x.telat_menit)
                  order by x.tanggal desc)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= (now() at time zone 'Asia/Jakarta')::date - 6), '[]'::jsonb));
end $function$;

-- Absen masuk. Lokasi dan foto wajib; di luar radius wajib alasan.
create or replace function public.absen_masuk(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_alasan text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen;
  v_now timestamptz := now();
  v_jam time := (now() at time zone 'Asia/Jakarta')::time;
  v_tgl date := (now() at time zone 'Asia/Jakarta')::date;
  v_shift text; v_target time; v_selisih integer; v_telat integer := 0;
  v_jarak integer; v_luar boolean := false; v_id text;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib aktif untuk absen.'; end if;
  if coalesce(p_foto, '') not like a.driver_id || '/%'
     or not exists (select 1 from storage.objects o where o.bucket_id = 'absensi-foto' and o.name = p_foto) then
    raise exception 'Foto selfie wajib. Ulangi ambil foto.';
  end if;

  if exists (select 1 from public.absensi
             where driver_id = a.driver_id and masuk is not null and pulang is null
               and masuk > v_now - interval '20 hours') then
    raise exception 'Kamu masih tercatat sudah masuk. Absen pulang dulu.';
  end if;

  select * into d from public.drivers where id = a.driver_id;
  select * into l from public.lokasi_absen where id = a.lokasi_id and aktif;

  -- Shift diambil dari Data Driver (Siang/Malam). Bila kosong atau campuran,
  -- ditentukan dari jam masuk: 03.00–14.59 siang, selain itu malam.
  v_shift := case
    when d.shift ~* '^\s*siang\s*$' then 'Siang'
    when d.shift ~* '^\s*malam\s*$' then 'Malam'
    when v_jam >= '03:00' and v_jam < '15:00' then 'Siang'
    else 'Malam' end;
  -- Masuk shift malam lewat tengah malam tetap dihitung tanggal kemarin.
  if v_shift = 'Malam' and v_jam < '12:00' then v_tgl := v_tgl - 1; end if;

  if exists (select 1 from public.absensi where driver_id = a.driver_id and tanggal = v_tgl and masuk is not null) then
    raise exception 'Kamu sudah absen masuk untuk tanggal ini.';
  end if;

  if l.id is not null then
    v_jarak := app.jarak_m(p_lat, p_lng, l.lat, l.lng);
    v_luar := v_jarak > l.radius_m;
    v_target := case when v_shift = 'Siang' then l.jam_siang else l.jam_malam end;
    v_selisih := (extract(epoch from (v_jam - v_target)) / 60)::integer;
    if v_selisih < -720 then v_selisih := v_selisih + 1440; end if;   -- lewat tengah malam
    if v_selisih > 720 then v_selisih := v_selisih - 1440; end if;
    if v_selisih > l.toleransi_menit then v_telat := v_selisih; end if;
  end if;

  if v_luar and coalesce(trim(p_alasan), '') = '' then
    raise exception 'Kamu di luar lokasi (% m dari %). Isi alasannya.', v_jarak, l.nama;
  end if;

  perform set_config('app.no_audit', '1', true);  -- absen asli driver tidak perlu dicatat di audit_log
  insert into public.absensi(driver_id, driver, client, lokasi_id, tanggal, shift, status,
                             masuk, masuk_lat, masuk_lng, masuk_akurasi, masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit)
  values (a.driver_id, coalesce(d.name, a.driver_id), coalesce(l.client, d.client), l.id, v_tgl, v_shift, 'Hadir',
          v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar, nullif(trim(p_alasan), ''), p_foto, v_telat)
  on conflict (driver_id, tanggal) do update      -- baris Izin/Sakit/Cuti/Alpa dari admin ditimpa absen asli
    set driver = excluded.driver, client = excluded.client, lokasi_id = excluded.lokasi_id, shift = excluded.shift,
        status = 'Hadir', masuk = excluded.masuk, masuk_lat = excluded.masuk_lat, masuk_lng = excluded.masuk_lng,
        masuk_akurasi = excluded.masuk_akurasi, masuk_jarak = excluded.masuk_jarak, masuk_luar = excluded.masuk_luar,
        masuk_alasan = excluded.masuk_alasan, masuk_foto = excluded.masuk_foto, telat_menit = excluded.telat_menit
  returning id into v_id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', v_shift, 'masuk', v_now,
                            'telat', v_telat, 'luar', v_luar, 'jarak', v_jarak);
end $function$;

-- Absen pulang untuk absen masuk yang masih terbuka (maks. 20 jam ke belakang).
create or replace function public.absen_pulang(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_alasan text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  a public.driver_akun; r public.absensi; l public.lokasi_absen;
  v_now timestamptz := now(); v_jarak integer; v_luar boolean := false;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib aktif untuk absen.'; end if;
  if coalesce(p_foto, '') not like a.driver_id || '/%'
     or not exists (select 1 from storage.objects o where o.bucket_id = 'absensi-foto' and o.name = p_foto) then
    raise exception 'Foto selfie wajib. Ulangi ambil foto.';
  end if;

  select * into r from public.absensi
   where driver_id = a.driver_id and masuk is not null and pulang is null and masuk > v_now - interval '20 hours'
   order by masuk desc limit 1
   for update;
  if not found then raise exception 'Belum ada absen masuk yang bisa ditutup.'; end if;

  select * into l from public.lokasi_absen where id = coalesce(r.lokasi_id, a.lokasi_id) and aktif;
  if l.id is not null then
    v_jarak := app.jarak_m(p_lat, p_lng, l.lat, l.lng);
    v_luar := v_jarak > l.radius_m;
  end if;
  if v_luar and coalesce(trim(p_alasan), '') = '' then
    raise exception 'Kamu di luar lokasi (% m dari %). Isi alasannya.', v_jarak, l.nama;
  end if;

  perform set_config('app.no_audit', '1', true);
  update public.absensi
     set pulang = v_now, pulang_lat = p_lat, pulang_lng = p_lng, pulang_akurasi = p_akurasi,
         pulang_jarak = v_jarak, pulang_luar = v_luar, pulang_alasan = nullif(trim(p_alasan), ''), pulang_foto = p_foto
   where id = r.id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'masuk', r.masuk, 'pulang', v_now,
                            'jam', round(extract(epoch from (v_now - r.masuk)) / 3600, 2), 'luar', v_luar, 'jarak', v_jarak);
end $function$;

revoke all on function public.absen_status() from public, anon;
revoke all on function public.absen_masuk(double precision, double precision, real, text, text) from public, anon;
revoke all on function public.absen_pulang(double precision, double precision, real, text, text) from public, anon;
grant execute on function public.absen_status() to authenticated;
grant execute on function public.absen_masuk(double precision, double precision, real, text, text) to authenticated;
grant execute on function public.absen_pulang(double precision, double precision, real, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 5. Aturan akses (RLS)
-- ---------------------------------------------------------------------
alter table public.lokasi_absen enable row level security;
alter table public.driver_akun  enable row level security;
alter table public.absensi      enable row level security;

-- lokasi_absen: hanya pengguna dashboard dengan menu absensi
drop policy if exists lokasi_absen_sel on public.lokasi_absen;
drop policy if exists lokasi_absen_ins on public.lokasi_absen;
drop policy if exists lokasi_absen_upd on public.lokasi_absen;
drop policy if exists lokasi_absen_del on public.lokasi_absen;
create policy lokasi_absen_sel on public.lokasi_absen for select to authenticated using ((select app.can_tab('absensi')));
create policy lokasi_absen_ins on public.lokasi_absen for insert to authenticated with check ((select app.can_tab('absensi')));
create policy lokasi_absen_upd on public.lokasi_absen for update to authenticated using ((select app.can_tab('absensi'))) with check ((select app.can_tab('absensi')));
create policy lokasi_absen_del on public.lokasi_absen for delete to authenticated using ((select app.can_del('absensi')));

-- driver_akun: admin bisa lihat/ubah (aktif, lokasi); pembuatan akun hanya lewat Edge Function
drop policy if exists driver_akun_sel on public.driver_akun;
drop policy if exists driver_akun_upd on public.driver_akun;
create policy driver_akun_sel on public.driver_akun for select to authenticated using ((select app.can_tab('absensi')));
create policy driver_akun_upd on public.driver_akun for update to authenticated using ((select app.can_tab('absensi'))) with check ((select app.can_tab('absensi')));

-- absensi: admin baca/tulis; driver hanya lewat fungsi absen_* (tidak ada izin langsung)
drop policy if exists absensi_sel on public.absensi;
drop policy if exists absensi_ins on public.absensi;
drop policy if exists absensi_upd on public.absensi;
drop policy if exists absensi_del on public.absensi;
create policy absensi_sel on public.absensi for select to authenticated using ((select app.can_tab('absensi')));
create policy absensi_ins on public.absensi for insert to authenticated with check ((select app.can_tab('absensi')));
create policy absensi_upd on public.absensi for update to authenticated using ((select app.can_tab('absensi'))) with check ((select app.can_tab('absensi')));
create policy absensi_del on public.absensi for delete to authenticated using ((select app.can_del('absensi')));

-- ---------------------------------------------------------------------
-- 6. Bucket foto selfie (private, maks. 1 MB per foto, JPEG/WebP)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('absensi-foto', 'absensi-foto', false, 1048576, array['image/jpeg','image/webp'])
on conflict (id) do update set public = false, file_size_limit = 1048576, allowed_mime_types = array['image/jpeg','image/webp'];

drop policy if exists absensi_foto_unggah on storage.objects;
drop policy if exists absensi_foto_baca on storage.objects;
drop policy if exists absensi_foto_hapus on storage.objects;
-- Driver hanya boleh mengunggah ke foldernya sendiri: <drivers.id>/...
create policy absensi_foto_unggah on storage.objects for insert to authenticated
  with check (bucket_id = 'absensi-foto' and (storage.foldername(name))[1] = (select app.driver_id_saya()));
-- Driver tidak bisa membaca foto; admin dengan menu absensi bisa (lewat signed URL).
create policy absensi_foto_baca on storage.objects for select to authenticated
  using (bucket_id = 'absensi-foto' and (select app.can_tab('absensi')));
create policy absensi_foto_hapus on storage.objects for delete to authenticated
  using (bucket_id = 'absensi-foto' and (select app.can_del('absensi')));

commit;
