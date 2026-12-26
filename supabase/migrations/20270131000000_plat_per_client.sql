-- Pilihan plat di aplikasi absen: hanya unit client driver sendiri.
-- Grup yang boleh saling pakai unit: Devi Mandiri + RSK + Bukaka; GDAP + MMP (MMP tidak punya unit sendiri, memakai unit GDAP).
-- Aman dijalankan ulang.
create or replace function app.plat_grup(p_client text) returns text language sql immutable set search_path to '' as $$
  select case
    when p_client ~* 'devi mandiri|rekayasa sarana|\(rsk\)|bukaka' then 'DEVI-RSK-BUKAKA'
    when p_client ~* 'greatwall|\(gdap\)|mega maju|\(mmp\)' then 'GDAP-MMP'
    else upper(btrim(coalesce(p_client, ''))) end
$$;

create or replace function public.absen_status()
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
    -- jam lembur periode tutup buku berjalan (tgl 26 s/d 25 bulan berikutnya)
    'lembur_periode_mulai', (case when extract(day from now() at time zone 'Asia/Jakarta') >= 26 then date_trunc('month', now() at time zone 'Asia/Jakarta')::date + 25 else (date_trunc('month', now() at time zone 'Asia/Jakarta') - interval '1 month')::date + 25 end),
    'lembur_bulan', (select coalesce(sum(lb.jam), 0) from public.lembur lb
                      where lower(regexp_replace(btrim(coalesce(lb.driver, '')), '\s+', ' ', 'g')) = lower(regexp_replace(btrim(coalesce(d.name, '')), '\s+', ' ', 'g'))
                        and lb.tanggal >= (case when extract(day from now() at time zone 'Asia/Jakarta') >= 26 then date_trunc('month', now() at time zone 'Asia/Jakarta')::date + 25 else (date_trunc('month', now() at time zone 'Asia/Jakarta') - interval '1 month')::date + 25 end)),
    -- jumlah telat sejak aturan teguran berlaku (3 = SP 1, 6 = SP 2, 9 = SP 3)
    'telat_mulai', app.telat_mulai(),
    'telat_jumlah', (select count(*) from public.absensi x where x.driver_id = a.driver_id and x.telat_menit > 0
                      and x.status = 'Hadir' and x.tanggal >= app.telat_mulai()),
    'client', d.client,
    'sekarang', now(),
    'lokasi', case when l.id is null then null else jsonb_build_object(
                'id', l.id, 'nama', l.nama, 'client', l.client, 'lat', l.lat, 'lng', l.lng, 'radius', l.radius_m) end,
    -- semua lokasi aktif: halaman driver memilih lokasi otomatis dari GPS (sama dengan absen_masuk)
    'lokasi_list', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'nama', x.nama, 'client', x.client, 'lat', x.lat, 'lng', x.lng, 'radius', x.radius_m, 'toleransi', coalesce(x.toleransi_menit, 15),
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
                          where coalesce(u.status, 'Aktif') ~* '^\s*aktif\s*$' and coalesce(trim(u.plat), '') <> ''
                            and app.plat_grup(u.client) = app.plat_grup(d.client)), '[]'::jsonb),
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
                  'lembur_mulai', x.lembur_mulai, 'lembur_menit_ajuan', x.lembur_menit, 'lembur_tugas', x.lembur_tugas, 'tanpa_lembur', (app.client_tanpa_lembur(x.client) and not app.lembur_malam_dobel(x.id)), 'tanpa_malam', app.client_tanpa_malam(x.client), 'dobel_lembur', x.dobel_lembur, 'lembur_auto', app.lembur_otomatis(x.id))
                  order by x.tanggal desc, x.masuk desc nulls last)
                from public.absensi x
                where x.driver_id = a.driver_id
                  and x.tanggal >= least(date_trunc('month', now() at time zone 'Asia/Jakarta')::date, (now() at time zone 'Asia/Jakarta')::date - 6)), '[]'::jsonb));
end $function$;

notify pgrst, 'reload schema';
insert into app.migrasi(nama) values ('20270131000000_plat_per_client.sql') on conflict do nothing;
