-- Shift dobel: bila shift kedua di tanggal kerja yang sama kurang dari jam kerja (12 jam), shift itu
-- otomatis diajukan sebagai lembur (status Menunggu, menunggu persetujuan admin) dan TIDAK dihitung satu shift:
-- baris Rekap Harian dari absen itu tidak dibuat/dihapus, jadi tidak masuk timesheet, slip, dan invoice.
-- Berlaku saat jam pulang diisi (absen pulang di HP atau koreksi admin). Data lama tidak diubah.
-- Aman dijalankan ulang.
alter table public.absensi add column if not exists dobel_lembur boolean not null default false;

create or replace function app.absensi_dobel_lembur()
returns trigger language plpgsql security definer set search_path to '' as $$
declare
  v_jam numeric; v_kurang boolean; v_menit integer;
  c_tugas constant text := 'Shift dobel kurang dari 12 jam (otomatis)';
begin
  select coalesce(l.jam_kerja, 12) into v_jam from public.lokasi_absen l where l.id = new.lokasi_id;
  v_jam := coalesce(v_jam, 12);
  v_kurang := new.status = 'Hadir' and new.masuk is not null and new.pulang is not null and new.pulang > new.masuk
    and new.pulang - new.masuk < make_interval(mins => (v_jam * 60)::integer)
    and exists (select 1 from public.absensi x where x.driver_id = new.driver_id and x.tanggal = new.tanggal
                and x.id <> new.id and x.status = 'Hadir' and x.masuk is not null and x.masuk < new.masuk);
  v_menit := case when v_kurang then floor(extract(epoch from (new.pulang - new.masuk)) / 60)::integer end;

  if v_kurang then
    new.dobel_lembur := true;
    -- ajukan otomatis; pengajuan yang sudah diputuskan admin tidak diubah
    if new.lembur_status is null or (new.lembur_status = 'Menunggu' and new.lembur_tugas = c_tugas) then
      new.lembur_mulai := new.masuk; new.lembur_menit := v_menit; new.lembur_tugas := c_tugas; new.lembur_status := 'Menunggu';
      new.lembur_menit_setuju := null; new.lembur_oleh := null; new.lembur_waktu := null; new.lembur_alasan := null;
    end if;
  elsif new.dobel_lembur then
    -- jam diperbaiki sehingga tidak lagi kurang dari jam kerja: kembali dihitung satu shift
    new.dobel_lembur := false;
    if new.lembur_status = 'Menunggu' and new.lembur_tugas = c_tugas then
      new.lembur_mulai := null; new.lembur_menit := null; new.lembur_tugas := null; new.lembur_status := null;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists absensi_dobel_lembur on public.absensi;
create trigger absensi_dobel_lembur before insert or update of masuk, pulang, status, tanggal, driver_id
  on public.absensi for each row execute function app.absensi_dobel_lembur();

CREATE OR REPLACE FUNCTION app.absensi_ke_rekap()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_id text; v_ket text := 'Dari absen';
begin
  if new.status <> 'Hadir' or new.masuk is null or new.tanggal < app.tgl_absensi_utama() then return new; end if;
  -- Shift kedua kurang dari jam kerja: diajukan sebagai lembur, tidak dihitung satu shift di Rekap Harian
  if new.dobel_lembur then
    delete from public.daily_logs where id = 'LOGA-ABS-' || new.id;
    return new;
  end if;
  -- a. baris yang dulu dibuat dari absen ini
  select id into v_id from public.daily_logs where id = 'LOGA-ABS-' || new.id;
  -- b. jadwal admin untuk driver, tanggal, dan shift yang sama
  if v_id is null then
    select g.id into v_id from public.daily_logs g
     where g.tanggal = new.tanggal and app.nama_kunci(g.driver) = app.nama_kunci(new.driver)
       and g.id not like 'LOGA-ABS-%' and g.shift ~* coalesce(new.shift, '^$')
     order by g.ts limit 1;
  end if;
  -- c. jadwal admin di tanggal itu yang shift-nya belum dipakai absen lain (absen beda shift dari rencana)
  if v_id is null then
    select g.id into v_id from public.daily_logs g
     where g.tanggal = new.tanggal and app.nama_kunci(g.driver) = app.nama_kunci(new.driver)
       and g.id not like 'LOGA-ABS-%'
       and not exists (select 1 from public.absensi x where x.driver_id = new.driver_id and x.tanggal = new.tanggal
                        and x.id <> new.id and x.masuk is not null and g.shift ~* coalesce(x.shift, '^$'))
     order by g.ts limit 1;
  end if;
  if v_id is not null then
    update public.daily_logs
       set client = new.client, plat = coalesce(nullif(new.plat, ''), plat), shift = coalesce(new.shift, shift),
           keterangan = case when coalesce(btrim(keterangan), '') = '' or keterangan ~* '^(otomatis|dari absen)' then v_ket else keterangan end
     where id = v_id;
  else
    insert into public.daily_logs(id, client, tanggal, plat, driver, shift, keterangan)
    values ('LOGA-ABS-' || new.id, new.client, new.tanggal, coalesce(nullif(new.plat, ''), '-'), new.driver, new.shift, v_ket);
  end if;
  return new;
end $function$;

drop trigger if exists absensi_ke_rekap on public.absensi;
create trigger absensi_ke_rekap after insert or update of masuk, pulang, plat, shift, status, client, dobel_lembur
  on public.absensi for each row execute function app.absensi_ke_rekap();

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
                            'dobel_lembur_menit', (select case when x.dobel_lembur then x.lembur_menit end from public.absensi x where x.id = r.id), 'lembur_mulai_saran', case when v_lembur > 0 then v_batas end, 'offline', o.waktu is not null, 'dir', coalesce(array_length(v_dir, 1), 0));
end $function$;

insert into app.migrasi(nama) values ('20270101000000_dobel_kurang_12jam_lembur.sql') on conflict do nothing;
