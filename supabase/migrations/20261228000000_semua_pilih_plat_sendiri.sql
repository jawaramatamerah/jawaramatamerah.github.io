-- Semua driver (semua client) memilih plat sendiri saat absen masuk:
-- aplikasi absen tidak lagi mengisi plat otomatis dari penugasan harian / kolom kendaraan driver,
-- dan plat yang berbeda dari penugasan tidak ditandai "beda rencana".
-- Unit yang masih dipakai driver lain tetap tidak bisa dipilih (20261225000000_unit_belum_pulang.sql).
-- Untuk kembali ke cara lama per client, ganti isi fungsi ini dengan daftar client (lihat 20261226000000).
-- Aman dijalankan ulang (create or replace, tidak mengubah data).
create or replace function app.plat_pilih_sendiri(p_client text)
returns boolean language sql immutable set search_path to '' as $$
  select true
$$;

insert into app.migrasi(nama) values ('20261228000000_semua_pilih_plat_sendiri.sql') on conflict do nothing;
