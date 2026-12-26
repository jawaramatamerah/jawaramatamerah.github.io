-- Roster dari absensi: hitungan hari roster semua driver mulai ulang dari hari ke-1 pada 1 Januari 2027.
-- Driver yang sedang ON pada 1 Jan 2027 = hari ke-1 (2 Jan = hari ke-2, dst.). Sebelum tanggal itu hitungan lama tetap. Aman dijalankan ulang.
create or replace function app.roster_mulai() returns date language sql immutable set search_path to '' as $$ select date '2027-01-01' $$;

create or replace function app.roster_hari_absen(p_driver text, p_tgl date)
returns integer language plpgsql stable security definer set search_path to '' as $function$
declare v_mulai date := p_tgl; t date;
begin
  for t in select distinct x.tanggal from public.absensi x
            where x.driver_id = p_driver and x.status = 'Hadir' and x.masuk is not null and x.tanggal < p_tgl
            order by x.tanggal desc loop
    exit when v_mulai - t > 3;   -- ada 3 hari atau lebih tanpa absen: blok roster sebelumnya selesai
    v_mulai := t;
  end loop;
  if p_tgl >= app.roster_mulai() and v_mulai < app.roster_mulai() then v_mulai := app.roster_mulai(); end if;   -- mulai ulang 1 Jan 2027
  return p_tgl - v_mulai + 1;
end $function$;

insert into app.migrasi(nama) values ('20270202000000_roster_mulai_1_jan_2027.sql') on conflict do nothing;
