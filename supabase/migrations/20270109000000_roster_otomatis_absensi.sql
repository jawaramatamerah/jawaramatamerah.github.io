-- Roster otomatis dari absensi (uji coba: driver di app.roster_uji()).
-- Hari ke-1 = hari pertama absen setelah OFF; naik 1 per hari kalender.
-- Tidak absen 3 hari berturut-turut atau lebih = OFF; absen berikutnya mulai lagi dari hari ke-1.

-- hari roster pada tanggal p_tgl, dengan anggapan driver bekerja (absen) di tanggal itu
create or replace function app.roster_hari_absen(p_driver text, p_tgl date)
 returns integer language plpgsql stable security definer set search_path to ''
as $function$
declare v_mulai date := p_tgl; t date;
begin
  for t in select distinct x.tanggal from public.absensi x
            where x.driver_id = p_driver and x.status = 'Hadir' and x.masuk is not null and x.tanggal < p_tgl
            order by x.tanggal desc loop
    exit when v_mulai - t > 3;   -- ada 3 hari atau lebih tanpa absen: blok roster sebelumnya selesai
    v_mulai := t;
  end loop;
  return p_tgl - v_mulai + 1;
end $function$;
grant execute on function app.roster_hari_absen(text, date) to authenticated, service_role;

-- perbarui status dan hari roster (Matrix Roster) driver uji coba menurut absensi
create or replace function app.roster_absen_sync(p_driver text default null)
 returns void language plpgsql security definer set search_path to ''
as $function$
declare d record; v_last date; v_hari date := (now() at time zone 'Asia/Jakarta')::date; v_st text; v_day integer;
begin
  for d in select x.id from public.drivers x where x.id = any(app.roster_uji()) and (p_driver is null or x.id = p_driver) loop
    select max(a.tanggal) into v_last from public.absensi a
     where a.driver_id = d.id and a.status = 'Hadir' and a.masuk is not null and a.tanggal <= v_hari;
    continue when v_last is null;
    if v_hari - v_last > 3 then v_st := 'OFF_ROSTER'; v_day := v_hari - v_last;              -- hari OFF sejak absen terakhir
    else v_st := 'ON_ROSTER'; v_day := app.roster_hari_absen(d.id, v_hari); end if;
    update public.drivers set status = v_st, roster_day = v_day
     where id = d.id and (status is distinct from v_st or roster_day is distinct from v_day);
  end loop;
end $function$;
grant execute on function app.roster_absen_sync(text) to service_role;

create or replace function app.absensi_roster()
 returns trigger language plpgsql security definer set search_path to ''
as $function$
begin
  if new.driver_id = any(app.roster_uji()) then perform app.roster_absen_sync(new.driver_id); end if;
  return null;
end $function$;

drop trigger if exists absensi_roster on public.absensi;
create trigger absensi_roster after insert or update of status, tanggal, masuk on public.absensi
  for each row execute function app.absensi_roster();

-- tiap hari 00.20 WIB: hari roster naik / jadi OFF walau belum ada absen baru
select cron.unschedule(jobid) from cron.job where jobname = 'roster-absensi';
select cron.schedule('roster-absensi', '20 17 * * *', 'select app.roster_absen_sync()');

CREATE OR REPLACE FUNCTION public.absen_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a public.driver_akun; d public.drivers; l public.lokasi_absen; r public.absensi;
  v_plat text; v_shift text; t record;
begin
  select * into a from public.driver_akun where user_id = auth.uid() and aktif;
  if not found then return null; end if;
  select * into d from public.drivers where id = a.driver_id;
  select * into l from public.lokasi_absen where id = a.lokasi_id and aktif;
  select * into r from public.absensi
   where driver_id = a.driver_id and masuk is not null
     and (tanggal = (now() at time zone 'Asia/Jakarta')::date
          or (pulang is null and masuk > now() - interval '20 hours'))
   order by masuk desc limit 1;

  select * into t from app.penugasan_driver(d.name);
  -- Client tertentu (EPI): plat tidak diisi otomatis, driver memilih sendiri unit yang dibawa.
  v_plat := case when app.plat_pilih_sendiri(d.client) then null
                 else coalesce(t.plat, nullif(trim(d.plat_kendaraan), '')) end;
  v_shift := coalesce(t.shift, case when d.shift ~* '^\s*siang\s*$' then 'Siang' when d.shift ~* '^\s*malam\s*$' then 'Malam' end);

  return jsonb_build_object(
    'driver_id', a.driver_id,
    'nama', d.name,
    'client', d.client,
    'sekarang', now(),
    'lokasi', case when l.id is null then null else jsonb_build_object(
                'id', l.id, 'nama', l.nama, 'client', l.client, 'lat', l.lat, 'lng', l.lng, 'radius', l.radius_m) end,
    -- semua lokasi aktif: halaman driver memilih lokasi otomatis dari GPS (sama dengan absen_masuk)
    'lokasi_list', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'nama', x.nama, 'client', x.client, 'lat', x.lat, 'lng', x.lng, 'radius', x.radius_m,
                  'jam_kerja', x.jam_kerja, 'lembur_min', x.lembur_min_menit,
                  'jam_siang', to_char(x.jam_siang, 'HH24:MI'), 'jam_malam', to_char(x.jam_malam, 'HH24:MI')))
                from public.lokasi_absen x
               where x.aktif and (x.client is distinct from 'UJI COBA' or x.id = a.lokasi_id)), '[]'::jsonb),
    'jam_kerja', coalesce(l.jam_kerja, 12),
    'lembur_min', coalesce(l.lembur_min_menit, 30),
    'jam_siang', to_char(coalesce(l.jam_siang, '06:00'::time), 'HH24:MI'),
    'jam_malam', to_char(coalesce(l.jam_malam, '18:00'::time), 'HH24:MI'),
    -- Roster x/20 di laporan WA (uji coba: hanya driver di app.roster_uji)
    'roster', case when d.id = any(app.roster_uji())
                   then jsonb_build_object('hari', app.roster_hari_absen(d.id, (now() at time zone 'Asia/Jakarta')::date),
                          'total', coalesce((select nullif(s.value, '')::numeric::int from public.settings s where s.key = 'ROSTER_ON_DAYS'), 20)) end,
    'usul', jsonb_build_object('plat', v_plat, 'shift', v_shift, 'dari_papan', t.plat is not null),
    -- unit aktif: milik client driver dulu, lalu client lain (driver kadang membawa unit client lain)
    'plat_list', coalesce((select jsonb_agg(jsonb_build_object('plat', u.plat, 'client', u.client)
                            order by (u.client is distinct from d.client), u.client, u.plat)
                           from public.units u
                          where coalesce(u.status, 'Aktif') ~* '^\s*aktif\s*$' and coalesce(trim(u.plat), '') <> ''), '[]'::jsonb),
    -- unit yang masih dipakai driver lain (sudah masuk, belum pulang): tidak bisa dipilih untuk absen masuk
    'plat_dipakai', coalesce((select jsonb_agg(jsonb_build_object('plat', x.plat, 'driver', x.driver, 'masuk', x.masuk))
                              from public.absensi x
                             where x.driver_id <> a.driver_id and x.masuk is not null and x.pulang is null
                               and x.masuk > now() - interval '20 hours' and coalesce(trim(x.plat), '') <> ''), '[]'::jsonb),
    'absen', case when r.id is null then null else jsonb_build_object(
                'id', r.id, 'tanggal', r.tanggal, 'shift', r.shift, 'masuk', r.masuk, 'pulang', r.pulang,
                'telat', r.telat_menit, 'luar', r.masuk_luar, 'plat', r.plat, 'km_masuk', r.km_masuk,
                'lokasi_id', r.lokasi_id, 'client', r.client,
                'lembur_status', r.lembur_status,
                'shift_dipakai', (select coalesce(jsonb_agg(x.shift), '[]'::jsonb) from public.absensi x
                                   where x.driver_id = r.driver_id and x.tanggal = r.tanggal and x.masuk is not null)) end,
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'tanggal', x.tanggal, 'shift', x.shift, 'status', x.status, 'masuk', x.masuk, 'pulang', x.pulang, 'telat', x.telat_menit,
                  'plat', x.plat, 'lembur_status', x.lembur_status,
                  'lembur_menit', coalesce(x.lembur_menit_setuju, x.lembur_menit), 'lembur_alasan', x.lembur_alasan,
                  'lembur_mulai', x.lembur_mulai, 'lembur_menit_ajuan', x.lembur_menit, 'lembur_tugas', x.lembur_tugas, 'tanpa_lembur', app.client_tanpa_lembur(x.client), 'tanpa_malam', app.client_tanpa_malam(x.client), 'dobel_lembur', x.dobel_lembur, 'lembur_auto', app.lembur_otomatis(x.id))
                  order by x.tanggal desc, x.masuk desc nulls last)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= (now() at time zone 'Asia/Jakarta')::date - 6), '[]'::jsonb));
end $function$;

select app.roster_absen_sync();

notify pgrst, 'reload schema';

insert into app.migrasi(nama) values ('20270109000000_roster_otomatis_absensi.sql') on conflict do nothing;
