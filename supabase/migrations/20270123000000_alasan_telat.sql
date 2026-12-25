-- Absen masuk telat wajib isi alasan telat. Aman dijalankan ulang.
alter table public.absensi add column if not exists telat_alasan text;

drop function if exists public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text, bigint, bigint, bigint, text[]);
create or replace function public.absen_masuk(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_foto_km text, p_plat text, p_shift text, p_km numeric, p_alasan text DEFAULT NULL::text, p_waktu_hp bigint DEFAULT NULL::bigint, p_hp_kirim bigint DEFAULT NULL::bigint, p_selisih_lama bigint DEFAULT NULL::bigint, p_dir text[] DEFAULT NULL::text[], p_alasan_telat text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen; t record;
  v_now timestamptz := now();
  v_jam time; v_tgl date; o record;
  v_plat text; v_shift text; v_shift_hitung text; v_beda boolean := false;
  v_target time; v_selisih integer; v_telat integer := 0;
  v_jarak integer; v_luar boolean := false; v_id text; v_km_akhir numeric; v_dobel boolean := false; v_ada text; v_pakai record; v_dir text[]; v_serah timestamptz;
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
  v_dir := app.dir_foto_cek(a.driver_id, p_dir);   -- foto Daily Inspection Report (opsional)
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

  -- Satu unit hanya boleh dipakai satu driver: tolak bila unit ini masih tercatat masuk oleh driver lain
  -- dan belum absen pulang (batas 20 jam, sama dengan aturan di atas). Absen offline yang baru terkirim
  -- tidak ditolak, supaya absen yang benar-benar terjadi tidak hilang.
  if o.waktu is null then
    select x.driver, x.masuk into v_pakai from public.absensi x
     where app.plat_kunci(x.plat) = app.plat_kunci(v_plat) and x.driver_id <> a.driver_id
       and x.masuk is not null and x.pulang is null and x.masuk > v_now - interval '20 hours'
     order by x.masuk desc limit 1;
    if found then
      raise exception 'Unit % masih dipakai % (masuk % WIB) dan belum absen pulang. Minta dia absen pulang dulu, atau hubungi admin.',
        v_plat, coalesce(v_pakai.driver, 'driver lain'), to_char(v_pakai.masuk at time zone 'Asia/Jakarta', 'DD/MM HH24:MI');
    end if;
  end if;

  select * into d from public.drivers where id = a.driver_id;
  -- Lokasi dipilih otomatis dari GPS: lokasi aktif mana pun yang radiusnya memuat posisi driver.
  -- Bila bertumpuk (satu tempat dipakai beberapa client, mis. Rebon Jaro: RSK dan Bukaka), yang dipakai:
  -- client yang sama dengan unit yang dibawa, lalu lokasi akun, lalu yang terdekat. Di luar semua radius: lokasi akun.
  -- Lokasi uji coba hanya berlaku untuk akun yang memang memakainya.
  select x.* into l from public.lokasi_absen x
   where x.aktif and (x.client is distinct from 'UJI COBA' or x.id = a.lokasi_id)
     and app.jarak_m(p_lat, p_lng, x.lat, x.lng) <= x.radius_m
   order by (x.client = (select u.client from public.units u where u.plat = v_plat limit 1)) desc nulls last,
            (x.id = a.lokasi_id) desc, app.jarak_m(p_lat, p_lng, x.lat, x.lng)
   limit 1;
  if not found then
    select * into l from public.lokasi_absen where id = a.lokasi_id and aktif;
  end if;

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
  if t.plat is not null and not app.plat_pilih_sendiri(d.client)
     and app.plat_kunci(t.plat) <> app.plat_kunci(v_plat) then v_beda := true; end if;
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
  -- Serah terima unit terlambat: driver sebelumnya baru absen pulang dari unit ini sesudah jam mulai shift
  -- (mis. driver siang perjalanan jauh, pulang 22.00). Telat dihitung dari jam serah terima itu, bukan dari jam shift.
  if v_telat > 0 and coalesce(v_plat, '') <> '' then
    select max(x.pulang) into v_serah from public.absensi x
     where app.plat_kunci(x.plat) = app.plat_kunci(v_plat) and x.driver_id <> a.driver_id
       and x.pulang is not null and x.pulang <= v_now and x.pulang > v_now - make_interval(mins => v_selisih);
    if v_serah is not null then
      v_selisih := floor(extract(epoch from (v_now - v_serah)) / 60)::integer;
      v_telat := case when v_selisih > coalesce(l.toleransi_menit, 15) then v_selisih else 0 end;
    end if;
  end if;

  -- Telat wajib isi alasan (aplikasi baru selalu mengirim p_alasan_telat; absen offline tidak ditolak)
  if v_telat > 0 and p_alasan_telat is not null and trim(p_alasan_telat) = '' and o.waktu is null then
    raise exception 'TELAT:% Kamu telat % menit. Isi alasan telat dulu.', v_telat, v_telat;
  end if;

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
           offline_cek = nullif(concat_ws('; ', offline_cek, o.cek), ''), dir_foto = coalesce(dir_foto, '{}') || v_dir,
           telat_alasan = case when v_telat > 0 then nullif(trim(p_alasan_telat), '') end
     where id = v_ada
    returning id into v_id;
  else
    insert into public.absensi(driver_id, driver, client, lokasi_id, tanggal, shift, status,
                               masuk, masuk_lat, masuk_lng, masuk_akurasi, masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit,
                               plat, plat_rencana, shift_rencana, beda_rencana, km_masuk, km_mundur, masuk_foto_km,
                               masuk_offline, masuk_terkirim, offline_cek, dir_foto, telat_alasan)
    values (a.driver_id, coalesce(d.name, a.driver_id), coalesce(l.client, d.client), l.id, v_tgl, v_shift, 'Hadir',
            v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar, nullif(trim(p_alasan), ''), p_foto, v_telat,
            v_plat, t.plat, t.shift, v_beda, p_km, coalesce(p_km < v_km_akhir, false), p_foto_km,
            o.waktu is not null, case when o.waktu is not null then now() end, o.cek, v_dir,
            case when v_telat > 0 then nullif(trim(p_alasan_telat), '') end)
    returning id into v_id;
  end if;
  perform set_config('app.sistem', '0', true);
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', v_shift, 'masuk', v_now, 'plat', v_plat,
                            'telat', v_telat, 'luar', v_luar, 'jarak', v_jarak, 'beda', v_beda,
                            'plat_rencana', t.plat, 'shift_rencana', t.shift, 'dobel', v_dobel, 'offline', o.waktu is not null, 'dir', coalesce(array_length(v_dir, 1), 0),
                            'lokasi', l.nama, 'client', coalesce(l.client, d.client));
end $function$;
grant execute on function public.absen_masuk(double precision, double precision, real, text, text, text, text, numeric, text, bigint, bigint, bigint, text[], text) to authenticated, service_role;

-- toleransi telat per lokasi dikirim ke aplikasi
create or replace function public.absen_status()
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
    -- jam lembur bulan ini yang sudah disetujui/tercatat (sama dengan dasar slip)
    'lembur_bulan', (select coalesce(sum(lb.jam), 0) from public.lembur lb
                      where lower(regexp_replace(btrim(coalesce(lb.driver, '')), '\s+', ' ', 'g')) = lower(regexp_replace(btrim(coalesce(d.name, '')), '\s+', ' ', 'g'))
                        and to_char(lb.tanggal, 'YYYY-MM') = to_char(now() at time zone 'Asia/Jakarta', 'YYYY-MM')),
    'client', d.client,
    'sekarang', now(),
    'lokasi', case when l.id is null then null else jsonb_build_object(
                'id', l.id, 'nama', l.nama, 'client', l.client, 'lat', l.lat, 'lng', l.lng, 'radius', l.radius_m) end,
    -- semua lokasi aktif: halaman driver memilih lokasi otomatis dari GPS (sama dengan absen_masuk)
    'lokasi_list', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'nama', x.nama, 'client', x.client, 'lat', x.lat, 'lng', x.lng, 'radius', x.radius_m, 'toleransi', coalesce(x.toleransi_menit, 15),
                  'jam_kerja', x.jam_kerja, 'lembur_min', x.lembur_min_menit,
                  'jam_siang', to_char(x.jam_siang, 'HH24:MI'), 'jam_malam', to_char(x.jam_malam, 'HH24:MI')))
                from public.lokasi_absen x
               where x.aktif and (x.client is distinct from 'UJI COBA' or x.id = a.lokasi_id)), '[]'::jsonb),
    'jam_kerja', coalesce(l.jam_kerja, 12),
    'lembur_min', coalesce(l.lembur_min_menit, 30),
    'jam_siang', to_char(coalesce(l.jam_siang, '06:00'::time), 'HH24:MI'),
    'jam_malam', to_char(coalesce(l.jam_malam, '18:00'::time), 'HH24:MI'),
    -- Roster x/20 di laporan WA (uji coba: hanya driver di app.roster_uji)
    'roster', case when d.id = any(app.roster_uji())
                   then jsonb_build_object('hari', app.roster_hari_absen(d.id, (now() at time zone 'Asia/Jakarta')::date),
                          'total', coalesce((select nullif(s.value, '')::numeric::int from public.settings s where s.key = 'ROSTER_ON_DAYS'), 20)) end,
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
                  'lembur_mulai', x.lembur_mulai, 'lembur_menit_ajuan', x.lembur_menit, 'lembur_tugas', x.lembur_tugas, 'tanpa_lembur', (app.client_tanpa_lembur(x.client) and not app.lembur_malam_dobel(x.id)), 'tanpa_malam', app.client_tanpa_malam(x.client), 'dobel_lembur', x.dobel_lembur, 'lembur_auto', app.lembur_otomatis(x.id))
                  order by x.tanggal desc, x.masuk desc nulls last)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= least(date_trunc('month', now() at time zone 'Asia/Jakarta')::date, (now() at time zone 'Asia/Jakarta')::date - 6)), '[]'::jsonb));
end $function$;

insert into app.migrasi(nama) values ('20270123000000_alasan_telat.sql') on conflict do nothing;
