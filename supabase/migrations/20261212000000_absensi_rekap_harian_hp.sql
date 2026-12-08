-- =====================================================================
-- RAPIKAN: SUMBER DATA TUNGGAL
-- 1. No. HP driver hanya dari Input Identitas: drivers.phone ikut
--    diperbarui otomatis setiap Identitas diubah (dipakai form CCF).
-- 2. Mulai 1 Januari 2027 absen driver otomatis mengisi Rekap Harian
--    (driver, client, plat, shift). Kalau admin sudah mengisi jadwal di
--    Rekap Harian, baris itu diperbarui sesuai absen (yang benar-benar
--    terjadi); kalau belum ada, baris baru dibuat.
-- Aman dijalankan ulang. Tidak menghapus data apa pun.
-- =====================================================================

begin;

-- ---------- 1. No. HP dari Input Identitas ----------
create or replace function app.identitas_ke_driver()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_hp text := nullif(btrim(new.hp), '');
begin
  if v_hp is null or length(regexp_replace(v_hp, '\D', '', 'g')) < 9 then return new; end if;
  -- driver dengan nama sama; utamakan client yang sama
  update public.drivers d set phone = v_hp
   where app.nama_kunci(d.name) = app.nama_kunci(new.nama)
     and d.phone is distinct from v_hp
     and (btrim(coalesce(d.client, '')) = btrim(coalesce(new.client, ''))
          or not exists (select 1 from public.drivers x where app.nama_kunci(x.name) = app.nama_kunci(new.nama)
                          and btrim(coalesce(x.client, '')) = btrim(coalesce(new.client, ''))));
  return new;
end $$;

drop trigger if exists identitas_ke_driver on public.identitas;
create trigger identitas_ke_driver after insert or update of hp, nama, client on public.identitas
  for each row execute function app.identitas_ke_driver();

-- ---------- 2. Absensi -> Rekap Harian ----------
create or replace function app.tgl_absensi_utama() returns date
language sql immutable as $$ select date '2027-01-01' $$;

create or replace function app.absensi_ke_rekap()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_id text; v_ket text := 'Dari absen';
begin
  if new.status <> 'Hadir' or new.masuk is null or new.tanggal < app.tgl_absensi_utama() then return new; end if;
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
end $$;

drop trigger if exists absensi_ke_rekap on public.absensi;
create trigger absensi_ke_rekap after insert or update of masuk, plat, shift, status, client on public.absensi
  for each row execute function app.absensi_ke_rekap();

commit;
