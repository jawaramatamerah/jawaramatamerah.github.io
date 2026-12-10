-- Titik lokasi absen dipindah ke mess, sesuai absen "Absen di mes(s)" para driver
-- (rata-rata koordinat GPS absen di mess, 7-10 Des 2026).
update public.lokasi_absen set lat = -2.207534, lng = 103.880120 where id = 'LOK-x7eze2e2'; -- PT. Devi Mandiri (mess Sulaiman Dimas)
update public.lokasi_absen set lat = -2.343311, lng = 103.830465 where id = 'LOK-44g3c5b9'; -- RSK (mess Andrian Saputra)
insert into app.migrasi(nama) values ('20261224000000_lokasi_mess') on conflict do nothing;
