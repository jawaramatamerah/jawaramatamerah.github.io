-- 1) Client tanpa lembur (Devi Mandiri, RSK): shift ke-2 < 12 jam tetap dihitung 1 shift.
--    RSK tidak punya shift malam: absen shift Malam di RSK tidak dihitung shift (ditandai dobel_lembur = tidak dihitung).
-- 2) Client lain: shift ke-2 < 12 jam tetap tidak dihitung shift, tetapi TIDAK lagi diajukan lembur otomatis.
-- 3) Pengajuan lembur: driver hanya mengisi alasan/tugas; jam lembur dihitung otomatis (app.lembur_otomatis).

create or replace function app.client_tanpa_malam(p_client text)
 returns boolean language sql immutable set search_path to ''
as $$ select coalesce(p_client, '') ~* 'rekayasa sarana konstruksi' $$;
grant execute on function app.client_tanpa_malam(text) to authenticated, service_role;

create or replace function app.absensi_dobel_lembur()
 returns trigger language plpgsql security definer set search_path to ''
as $function$
declare
  v_jam numeric; v_tdk boolean;
  c_tugas constant text := 'Shift dobel kurang dari 12 jam (otomatis)';
begin
  select coalesce(l.jam_kerja, 12) into v_jam from public.lokasi_absen l where l.id = new.lokasi_id;
  v_jam := coalesce(v_jam, 12);
  if app.client_tanpa_lembur(new.client) then
    -- Devi Mandiri / RSK: semua shift dihitung, kecuali shift Malam di client yang tidak punya shift malam (RSK)
    v_tdk := new.status = 'Hadir' and new.shift = 'Malam' and app.client_tanpa_malam(new.client);
  else
    v_tdk := new.status = 'Hadir' and new.masuk is not null and new.pulang is not null and new.pulang > new.masuk
      and new.pulang - new.masuk < make_interval(mins => (v_jam * 60)::integer)
      and exists (select 1 from public.absensi x where x.driver_id = new.driver_id and x.tanggal = new.tanggal
                  and x.id <> new.id and x.status = 'Hadir' and x.masuk is not null and x.masuk < new.masuk);
  end if;
  new.dobel_lembur := coalesce(v_tdk, false);
  -- pengajuan otomatis lama (belum diputuskan) dibuang bila tidak lagi berlaku untuk client ini
  if app.client_tanpa_lembur(new.client) or not new.dobel_lembur then
    if new.lembur_status = 'Menunggu' and new.lembur_tugas = c_tugas then
      new.lembur_mulai := null; new.lembur_menit := null; new.lembur_tugas := null; new.lembur_status := null;
    end if;
  end if;
  return new;
end $function$;

drop trigger if exists absensi_dobel_lembur on public.absensi;
create trigger absensi_dobel_lembur before insert or update of masuk, pulang, status, tanggal, driver_id, shift, client
  on public.absensi for each row execute function app.absensi_dobel_lembur();

-- Jam lembur otomatis satu absen: shift ke-2 < 12 jam = jam masuk s/d pulang;
-- selain itu = dari batas jam kerja (mulai shift + jam kerja) s/d jam pulang. null bila tidak ada lembur.
create or replace function app.lembur_otomatis(p_id text)
 returns jsonb language plpgsql stable security definer set search_path to ''
as $function$
declare r public.absensi; l public.lokasi_absen; v_mulai timestamptz; v_selesai timestamptz; v_menit integer;
begin
  select * into r from public.absensi where id = p_id;
  if not found or r.status <> 'Hadir' or r.masuk is null or r.pulang is null or app.client_tanpa_lembur(r.client) then return null; end if;
  select * into l from public.lokasi_absen where id = r.lokasi_id;
  if r.dobel_lembur then
    v_mulai := r.masuk;
  else
    v_mulai := greatest(r.masuk,
      ((r.tanggal + case when (case when exists (select 1 from public.absensi x where x.driver_id = r.driver_id and x.tanggal = r.tanggal
                                                      and x.id <> r.id and x.masuk is not null and x.shift is distinct from r.shift)
                                    then r.shift else coalesce(r.shift_rencana, r.shift) end) = 'Siang' then coalesce(l.jam_siang, '06:00'::time)
                         else coalesce(l.jam_malam, '18:00'::time) end)::timestamp at time zone 'Asia/Jakarta'))
      + make_interval(mins => (coalesce(l.jam_kerja, 12) * 60)::integer);
  end if;
  v_selesai := r.pulang;
  if v_selesai <= v_mulai then return null; end if;
  v_menit := floor(extract(epoch from (v_selesai - v_mulai)) / 60)::integer;
  if v_menit < coalesce(l.lembur_min_menit, 30) then return null; end if;
  return jsonb_build_object('mulai', v_mulai, 'selesai', v_selesai, 'menit', v_menit);
end $function$;
grant execute on function app.lembur_otomatis(text) to authenticated, service_role;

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
  if app.client_tanpa_lembur(r.client) then raise exception 'Client % tidak ada lembur.', r.client; end if;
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
  -- (absen driver lain dengan unit ini yang jam kerjanya bertabrakan; yang belum pulang dihitung sampai sekarang).
  if coalesce(trim(r.plat), '') <> '' then
    select x.driver, x.masuk, x.pulang into o from public.absensi x
     where app.plat_kunci(x.plat) = app.plat_kunci(r.plat) and x.driver_id <> r.driver_id and x.masuk is not null
       and x.masuk < p_selesai and coalesce(x.pulang, now()) > p_mulai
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
  -- Client tertentu (EPI): plat tidak diisi otomatis, driver memilih sendiri unit yang dibawa.
  v_plat := case when app.plat_pilih_sendiri(d.client) then null
                 else coalesce(t.plat, nullif(trim(d.plat_kendaraan), '')) end;
  v_shift := coalesce(t.shift, case when d.shift ~* '^\s*siang\s*$' then 'Siang' when d.shift ~* '^\s*malam\s*$' then 'Malam' end);

  return jsonb_build_object(
    'driver_id', a.driver_id,
    'nama', d.name,
    'client', d.client,
    'sekarang', now(),
    'lokasi', case when l.id is null then null else jsonb_build_object(
                'id', l.id, 'nama', l.nama, 'client', l.client, 'lat', l.lat, 'lng', l.lng, 'radius', l.radius_m) end,
    -- semua lokasi aktif: halaman driver memilih lokasi otomatis dari GPS (sama dengan absen_masuk)
    'lokasi_list', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'nama', x.nama, 'client', x.client, 'lat', x.lat, 'lng', x.lng, 'radius', x.radius_m,
                  'jam_kerja', x.jam_kerja, 'lembur_min', x.lembur_min_menit,
                  'jam_siang', to_char(x.jam_siang, 'HH24:MI'), 'jam_malam', to_char(x.jam_malam, 'HH24:MI')))
                from public.lokasi_absen x
               where x.aktif and (x.client is distinct from 'UJI COBA' or x.id = a.lokasi_id)), '[]'::jsonb),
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
    -- unit yang masih dipakai driver lain (sudah masuk, belum pulang): tidak bisa dipilih untuk absen masuk
    'plat_dipakai', coalesce((select jsonb_agg(jsonb_build_object('plat', x.plat, 'driver', x.driver, 'masuk', x.masuk))
                              from public.absensi x
                             where x.driver_id <> a.driver_id and x.masuk is not null and x.pulang is null
                               and x.masuk > now() - interval '20 hours' and coalesce(trim(x.plat), '') <> ''), '[]'::jsonb),
    'absen', case when r.id is null then null else jsonb_build_object(
                'id', r.id, 'tanggal', r.tanggal, 'shift', r.shift, 'masuk', r.masuk, 'pulang', r.pulang,
                'telat', r.telat_menit, 'luar', r.masuk_luar, 'plat', r.plat, 'km_masuk', r.km_masuk,
                'lokasi_id', r.lokasi_id, 'client', r.client,
                'lembur_status', r.lembur_status,
                'shift_dipakai', (select coalesce(jsonb_agg(x.shift), '[]'::jsonb) from public.absensi x
                                   where x.driver_id = r.driver_id and x.tanggal = r.tanggal and x.masuk is not null)) end,
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'tanggal', x.tanggal, 'shift', x.shift, 'status', x.status, 'masuk', x.masuk, 'pulang', x.pulang, 'telat', x.telat_menit,
                  'plat', x.plat, 'lembur_status', x.lembur_status,
                  'lembur_menit', coalesce(x.lembur_menit_setuju, x.lembur_menit), 'lembur_alasan', x.lembur_alasan,
                  'lembur_mulai', x.lembur_mulai, 'lembur_menit_ajuan', x.lembur_menit, 'lembur_tugas', x.lembur_tugas, 'tanpa_lembur', app.client_tanpa_lembur(x.client), 'tanpa_malam', app.client_tanpa_malam(x.client), 'dobel_lembur', x.dobel_lembur, 'lembur_auto', app.lembur_otomatis(x.id))
                  order by x.tanggal desc, x.masuk desc nulls last)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= (now() at time zone 'Asia/Jakarta')::date - 6), '[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION public.absen_pulang(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_foto_km text, p_km numeric, p_lembur_tugas text DEFAULT NULL::text, p_alasan text DEFAULT NULL::text, p_waktu_hp bigint DEFAULT NULL::bigint, p_hp_kirim bigint DEFAULT NULL::bigint, p_selisih_lama bigint DEFAULT NULL::bigint, p_dir text[] DEFAULT NULL::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; r public.absensi; l public.lokasi_absen;
  v_now timestamptz := now(); v_jarak integer; v_luar boolean := false;
  v_jam_kerja numeric; v_mulai timestamptz; v_batas timestamptz; v_lembur integer := 0; o record; v_dir text[];
begin
  select * into o from app.waktu_offline(p_waktu_hp, p_hp_kirim, p_selisih_lama);
  v_now := coalesce(o.waktu, now());
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun absen tidak aktif. Hubungi admin.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib aktif untuk absen.'; end if;
  if not app.foto_ada(a.driver_id, p_foto) then raise exception 'Foto selfie wajib. Ulangi ambil foto.'; end if;
  if not app.foto_ada(a.driver_id, p_foto_km) then raise exception 'Foto odometer (KM) wajib. Ulangi ambil foto.'; end if;
  v_dir := app.dir_foto_cek(a.driver_id, p_dir);   -- foto Daily Inspection Report (opsional)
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
  -- client tanpa lembur (Devi Mandiri, RSK): tidak ada saran lembur
  if app.client_tanpa_lembur(r.client) then v_lembur := 0; end if;
  -- Lembur tidak lagi dibuat otomatis: driver mengajukan sendiri lewat ajukan_lembur(). Angka ini hanya saran.

  perform set_config('app.no_audit', '1', true);
  update public.absensi
     set pulang = v_now, pulang_lat = p_lat, pulang_lng = p_lng, pulang_akurasi = p_akurasi,
         pulang_jarak = v_jarak, pulang_luar = v_luar, pulang_alasan = nullif(trim(p_alasan), ''), pulang_foto = p_foto,
         km_pulang = p_km, pulang_foto_km = p_foto_km,
         pulang_offline = o.waktu is not null, pulang_terkirim = case when o.waktu is not null then now() end,
         offline_cek = nullif(concat_ws('; ', offline_cek, o.cek), ''), dir_foto = coalesce(dir_foto, '{}') || v_dir
   where id = r.id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'masuk', r.masuk, 'pulang', v_now,
                            'jam', round(extract(epoch from (v_now - r.masuk)) / 3600, 2), 'luar', v_luar, 'jarak', v_jarak,
                            'km', p_km - coalesce(r.km_masuk, p_km), 'lembur_menit', 0,
                            'lembur_saran', case when (select x.dobel_lembur from public.absensi x where x.id = r.id) then 0 else v_lembur end,
                            'dobel_lembur', (select x.dobel_lembur from public.absensi x where x.id = r.id),
                            'dobel_lembur_menit', (select case when x.dobel_lembur then x.lembur_menit end from public.absensi x where x.id = r.id), 'tanpa_lembur', app.client_tanpa_lembur(r.client), 'tanpa_malam', app.client_tanpa_malam(r.client), 'lembur_auto', app.lembur_otomatis(r.id), 'lembur_mulai_saran', case when v_lembur > 0 then v_batas end, 'offline', o.waktu is not null, 'dir', coalesce(array_length(v_dir, 1), 0));
end $function$;

-- data yang sudah ada sejak absensi jadi sumber Rekap Harian: hitung ulang tanda shift untuk Devi Mandiri / RSK
do $$ begin
  perform set_config('app.sistem', '1', true);
  update public.absensi set status = status
   where tanggal >= app.tgl_absensi_utama() and app.client_tanpa_lembur(client);
end $$;

notify pgrst, 'reload schema';

insert into app.migrasi(nama) values ('20270106000000_lembur_jam_otomatis.sql') on conflict do nothing;
