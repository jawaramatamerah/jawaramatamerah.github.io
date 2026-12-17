-- Client Bukaka: shift Malam yang menjadi shift dobel (shift ke-2 di tanggal yang sama, < jam kerja) otomatis dicatat
-- sebagai pengajuan lembur (status Menunggu, jam = masuk s/d pulang shift malam itu). Alasan/tugas diisi driver sendiri
-- lewat aplikasi absen (ajukan_lembur); penanda "(otomatis)" membuat kotak alasan di aplikasi tetap kosong.
create or replace function app.client_malam_dobel_lembur(p_client text)
returns boolean language sql immutable as $$
  select coalesce(p_client, '') ~* 'bukaka';
$$;

create or replace function app.absensi_dobel_lembur()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_jam numeric; v_tdk boolean; v_min integer; v_menit integer;
  c_tugas constant text := 'Shift dobel kurang dari 12 jam (otomatis)';
  c_malam constant text := 'Shift malam dobel, alasan belum diisi driver (otomatis)';
begin
  select coalesce(l.jam_kerja, 12), coalesce(l.lembur_min_menit, 30) into v_jam, v_min from public.lokasi_absen l where l.id = new.lokasi_id;
  v_jam := coalesce(v_jam, 12); v_min := coalesce(v_min, 30);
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
    if new.lembur_status = 'Menunggu' and new.lembur_tugas in (c_tugas, c_malam) then
      new.lembur_mulai := null; new.lembur_menit := null; new.lembur_tugas := null; new.lembur_status := null;
    end if;
  end if;
  -- Bukaka: shift malam dobel otomatis menjadi pengajuan lembur; driver mengisi alasannya sendiri
  if new.dobel_lembur and new.shift = 'Malam' and app.client_malam_dobel_lembur(new.client)
     and not app.client_tanpa_lembur(new.client) then
    v_menit := floor(extract(epoch from (new.pulang - new.masuk)) / 60)::integer;
    if v_menit >= v_min and (new.lembur_status is null or (new.lembur_status = 'Menunggu' and new.lembur_tugas = c_malam)) then
      new.lembur_mulai := new.masuk; new.lembur_menit := v_menit; new.lembur_tugas := c_malam; new.lembur_status := 'Menunggu';
      new.lembur_menit_setuju := null; new.lembur_oleh := null; new.lembur_waktu := null; new.lembur_alasan := null;
    end if;
  end if;
  return new;
end $$;

insert into app.migrasi(nama) values ('20270114000000_bukaka_malam_dobel_lembur.sql') on conflict do nothing;
