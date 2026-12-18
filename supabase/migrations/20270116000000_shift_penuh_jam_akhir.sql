-- Shift ke-2 di hari yang sama tetap dihitung 1 shift bila driver pulang pada/sesudah jam akhir shift
-- (Siang: jam_siang + jam_kerja = 18.00; Malam: jam_malam + jam_kerja = 06.00 besok), walau lama kerjanya kurang dari 12 jam.
CREATE OR REPLACE FUNCTION app.absensi_dobel_lembur()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_jam numeric; v_js time; v_jm time; v_tdk boolean; v_malam boolean; v_min integer; v_menit integer;
  c_tugas constant text := 'Shift dobel kurang dari 12 jam (otomatis)';
  c_malam constant text := 'Shift malam dobel, alasan belum diisi driver (otomatis)';
begin
  select coalesce(l.jam_kerja, 12), coalesce(l.lembur_min_menit, 30), l.jam_siang, l.jam_malam into v_jam, v_min, v_js, v_jm from public.lokasi_absen l where l.id = new.lokasi_id;
  v_jam := coalesce(v_jam, 12); v_min := coalesce(v_min, 30);
  if app.client_tanpa_lembur(new.client) then
    -- Devi Mandiri / RSK: semua shift dihitung, kecuali shift Malam di client yang tidak punya shift malam (RSK)
    v_tdk := new.status = 'Hadir' and new.shift = 'Malam' and app.client_tanpa_malam(new.client);
  else
    v_tdk := new.status = 'Hadir' and new.masuk is not null and new.pulang is not null and new.pulang > new.masuk
      and new.pulang - new.masuk < make_interval(mins => (v_jam * 60)::integer)
      -- sudah sampai jam akhir shift (Siang: 18.00, Malam: 06.00 besok) = tetap dihitung 1 shift walau kurang dari 12 jam kerja
      and new.pulang < ((new.tanggal + case when new.shift = 'Malam' then coalesce(v_jm, '18:00'::time) else coalesce(v_js, '06:00'::time) end)::timestamp
                         at time zone 'Asia/Jakarta') + make_interval(mins => (v_jam * 60)::integer)
      and exists (select 1 from public.absensi x where x.driver_id = new.driver_id and x.tanggal = new.tanggal
                  and x.id <> new.id and x.status = 'Hadir' and x.masuk is not null and x.masuk < new.masuk);
  end if;
  new.dobel_lembur := coalesce(v_tdk, false);
  -- pengajuan otomatis lama (belum diputuskan) dibuang bila tidak lagi berlaku untuk client ini
  v_malam := new.status = 'Hadir' and new.shift = 'Malam' and new.masuk is not null and new.pulang is not null and new.pulang > new.masuk
    and app.client_malam_dobel_lembur(new.client) and new.dobel_lembur
    and exists (select 1 from public.absensi x where x.driver_id = new.driver_id and x.tanggal = new.tanggal
                and x.id <> new.id and x.status = 'Hadir' and x.masuk is not null and x.masuk < new.masuk);
  if (app.client_tanpa_lembur(new.client) or not new.dobel_lembur) and not coalesce(v_malam, false) then
    if new.lembur_status = 'Menunggu' and new.lembur_tugas in (c_tugas, c_malam) then
      new.lembur_mulai := null; new.lembur_menit := null; new.lembur_tugas := null; new.lembur_status := null;
    end if;
  end if;
  -- Bukaka: shift malam dobel otomatis menjadi pengajuan lembur; driver mengisi alasannya sendiri
  if coalesce(v_malam, false) then
    v_menit := floor(extract(epoch from (new.pulang - new.masuk)) / 60)::integer;
    if v_menit >= v_min and (new.lembur_status is null or (new.lembur_status = 'Menunggu' and new.lembur_tugas = c_malam)) then
      new.lembur_mulai := new.masuk; new.lembur_menit := v_menit; new.lembur_tugas := c_malam; new.lembur_status := 'Menunggu';
      new.lembur_menit_setuju := null; new.lembur_oleh := null; new.lembur_waktu := null; new.lembur_alasan := null;
    end if;
  end if;
  return new;
end $function$;

insert into app.migrasi(nama) values ('20270116000000_shift_penuh_jam_akhir.sql') on conflict do nothing;
