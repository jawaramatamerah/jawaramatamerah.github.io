-- Sumber data operasional:
-- - CCF hanya mengisi Matrix Roster (status ON/OFF dan hari roster driver, dihitung di dashboard).
--   CCF TIDAK lagi mengisi Rekap Harian / papan penugasan: app.sync_daily dijadikan tidak aktif permanen
--   (dulu juga menghapus baris "LOGA-%" termasuk baris dari absen). Baris CCF lama di Rekap Harian tetap ada.
-- - Absensi driver mengisi Rekap Harian (trigger absensi_ke_rekap) mulai 12 Desember 2026; papan penugasan,
--   timesheet, dan slip gaji membaca Rekap Harian.
-- Aman dijalankan ulang.

create or replace function app.tgl_absensi_utama() returns date
language sql immutable as $$ select date '2026-12-12' $$;

create or replace function app.sync_daily()
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
begin
  -- CCF hanya untuk Matrix Roster; Rekap Harian diisi dari absensi driver.
  return jsonb_build_object('nonaktif', true, 'tambah', 0, 'ubah', 0, 'hapus', 0,
                            'alasan', 'CCF hanya untuk Matrix Roster. Rekap Harian terisi dari absensi driver.');
end $$;

-- Isi Rekap Harian dari absen yang sudah ada sejak tanggal mulai (memicu trigger absensi_ke_rekap).
do $$ begin
  perform set_config('app.sistem', '1', true);
  perform set_config('app.no_audit', '1', true);
  update public.absensi set status = status
   where tanggal >= app.tgl_absensi_utama() and status = 'Hadir' and masuk is not null;
end $$;

insert into app.migrasi(nama) values ('20270102000000_absensi_sumber_rekap.sql') on conflict do nothing;
