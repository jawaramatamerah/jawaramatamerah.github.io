-- Roster dari absensi untuk SEMUA driver yang punya akun absen aktif (bukan lagi uji coba 2 akun).
-- 3 hari penuh tanpa absen = OFF; hari ke-1 = absen pertama setelah OFF. Belum pernah absen = OFF.
-- CCF tidak lagi mengubah roster driver ini (dashboard: ROSTER_ABSEN_IDS diisi dari roster_absen_ids()). Aman dijalankan ulang.
create or replace function app.roster_uji() returns text[] language sql stable security definer set search_path to '' as $$
  select coalesce(array_agg(distinct a.driver_id), '{}'::text[]) from public.driver_akun a where a.aktif and a.driver_id is not null
$$;

create or replace function public.roster_absen_ids() returns text[] language sql stable security definer set search_path to '' as $$
  select case when auth.uid() is null then '{}'::text[] else app.roster_uji() end
$$;
grant execute on function public.roster_absen_ids() to authenticated;

create or replace function app.roster_absen_sync(p_driver text default null)
returns void language plpgsql security definer set search_path to '' as $function$
declare d record; v_last date; v_hari date := (now() at time zone 'Asia/Jakarta')::date; v_st text; v_day integer;
begin
  for d in select x.id from public.drivers x where x.id = any(app.roster_uji()) and (p_driver is null or x.id = p_driver) loop
    select max(a.tanggal) into v_last from public.absensi a
     where a.driver_id = d.id and a.status = 'Hadir' and a.masuk is not null and a.tanggal <= v_hari;
    if v_last is null then v_st := 'OFF_ROSTER'; v_day := greatest(v_hari - app.tgl_absensi_utama(), 0);   -- belum pernah absen
    elsif v_hari - v_last > 3 then v_st := 'OFF_ROSTER'; v_day := v_hari - v_last;                         -- hari OFF sejak absen terakhir
    else v_st := 'ON_ROSTER'; v_day := app.roster_hari_absen(d.id, v_hari); end if;
    update public.drivers set status = v_st, roster_day = v_day
     where id = d.id and (status is distinct from v_st or roster_day is distinct from v_day);
  end loop;
end $function$;

notify pgrst, 'reload schema';
insert into app.migrasi(nama) values ('20270201000000_roster_absensi_semua_driver.sql') on conflict do nothing;
