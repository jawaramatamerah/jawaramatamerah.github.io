-- Penawaran dengan beberapa item: satu baris = "Uraian | Qty | Satuan | Harga satuan"
alter table public.penawaran add column if not exists rincian text;
insert into app.migrasi(nama) values ('20270112000000_penawaran_rincian.sql') on conflict do nothing;
