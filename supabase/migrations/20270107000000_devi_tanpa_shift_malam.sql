-- PT. Devi Mandiri juga tidak punya shift malam (seperti RSK): absen shift Malam tidak dihitung shift.
create or replace function app.client_tanpa_malam(p_client text)
 returns boolean language sql immutable set search_path to ''
as $$ select coalesce(p_client, '') ~* '(devi mandiri|rekayasa sarana konstruksi)' $$;

do $$ begin
  perform set_config('app.sistem', '1', true);
  update public.absensi set status = status
   where tanggal >= app.tgl_absensi_utama() and shift = 'Malam' and app.client_tanpa_malam(client);
end $$;

insert into app.migrasi(nama) values ('20270107000000_devi_tanpa_shift_malam.sql') on conflict do nothing;
