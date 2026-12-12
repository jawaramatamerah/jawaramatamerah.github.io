-- Driver boleh menulis sendiri plat yang tidak ada di Master Unit saat absen masuk.
-- Absen seperti itu ditandai absensi.plat_luar = true supaya dicek admin (unit perlu ditambahkan ke Master Unit).
-- Aman dijalankan ulang (if not exists / create or replace, tidak mengubah data lama).
alter table public.absensi add column if not exists plat_luar boolean not null default false;

CREATE OR REPLACE FUNCTION public.absen_masuk(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_foto_km text, p_plat text, p_shift text, p_km numeric, p_alasan text DEFAULT NULL::text, p_waktu_hp bigint DEFAULT NULL::bigint, p_hp_kirim bigint DEFAULT NULL::bigint, p_selisih_lama bigint DEFAULT NULL::bigint)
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
  v_jarak integer; v_luar boolean := false; v_id text; v_km_akhir numeric; v_dobel boolean := false; v_ada text; v_pakai record; v_plat_luar boolean := false;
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
  -- Plat yang tidak ada di Master Unit boleh ditulis sendiri oleh driver; ditandai plat_luar untuk dicek admin.
  if v_plat is null then
    v_plat := upper(regexp_replace(trim(coalesce(p_plat, '')), '\s+', ' ', 'g'));
    if length(app.plat_kunci(v_plat)) < 4 or length(v_plat) > 30 then
      raise exception 'Tulis plat kendaraan dengan benar, contoh: BG 1234 AB.';
    end if;
    v_plat_luar := true;
  end if;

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
           offline_cek = nullif(concat_ws('; ', offline_cek, o.cek), ''), plat_luar = v_plat_luar
     where id = v_ada
    returning id into v_id;
  else
    insert into public.absensi(driver_id, driver, client, lokasi_id, tanggal, shift, status,
                               masuk, masuk_lat, masuk_lng, masuk_akurasi, masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit,
                               plat, plat_rencana, shift_rencana, beda_rencana, km_masuk, km_mundur, masuk_foto_km,
                               masuk_offline, masuk_terkirim, offline_cek, plat_luar)
    values (a.driver_id, coalesce(d.name, a.driver_id), coalesce(l.client, d.client), l.id, v_tgl, v_shift, 'Hadir',
            v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar, nullif(trim(p_alasan), ''), p_foto, v_telat,
            v_plat, t.plat, t.shift, v_beda, p_km, coalesce(p_km < v_km_akhir, false), p_foto_km,
            o.waktu is not null, case when o.waktu is not null then now() end, o.cek, v_plat_luar)
    returning id into v_id;
  end if;
  perform set_config('app.sistem', '0', true);
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', v_shift, 'masuk', v_now, 'plat', v_plat, 'plat_luar', v_plat_luar,
                            'telat', v_telat, 'luar', v_luar, 'jarak', v_jarak, 'beda', v_beda,
                            'plat_rencana', t.plat, 'shift_rencana', t.shift, 'dobel', v_dobel, 'offline', o.waktu is not null,
                            'lokasi', l.nama, 'client', coalesce(l.client, d.client));
end $function$;

insert into app.migrasi(nama) values ('20261229000000_plat_tulis_sendiri.sql') on conflict do nothing;
