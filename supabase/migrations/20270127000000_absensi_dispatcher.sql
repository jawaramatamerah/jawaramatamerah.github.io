-- Absen dispatcher (catatan kehadiran saja; tidak masuk Rekap Harian, timesheet, slip, atau invoice).
-- Jam shift dan toleransi telat sama dengan lokasi absen driver di client dispatcher; teguran telat SP sama dengan driver.
-- Aman dijalankan ulang.

create table if not exists public.absensi_dispatcher (
  id text primary key default ('ABD-' || substr(md5(random()::text || clock_timestamp()::text), 1, 10)),
  dispatcher_id text not null, nama text, client text, lokasi_id text,
  tanggal date not null, shift text not null,
  masuk timestamptz, masuk_lat double precision, masuk_lng double precision, masuk_akurasi real,
  masuk_jarak integer, masuk_luar boolean default false, masuk_alasan text, masuk_foto text,
  telat_menit integer not null default 0, telat_alasan text,
  pulang timestamptz, pulang_lat double precision, pulang_lng double precision, pulang_akurasi real,
  pulang_jarak integer, pulang_luar boolean default false, pulang_alasan text, pulang_foto text,
  ts timestamptz not null default now()
);
create index if not exists absensi_dispatcher_tgl on public.absensi_dispatcher(tanggal);
create index if not exists absensi_dispatcher_disp on public.absensi_dispatcher(dispatcher_id, masuk desc);
alter table public.absensi_dispatcher enable row level security;
drop policy if exists absensi_dispatcher_baca on public.absensi_dispatcher;
create policy absensi_dispatcher_baca on public.absensi_dispatcher for select to authenticated using (app.can_tab('absensi'));
drop policy if exists absensi_dispatcher_hapus on public.absensi_dispatcher;
create policy absensi_dispatcher_hapus on public.absensi_dispatcher for delete to authenticated using (app.can_del('absensi'));
grant select, delete on public.absensi_dispatcher to authenticated;

-- lokasi absen untuk dispatcher: lokasi aktif client-nya yang paling dekat (atau yang pertama bila tanpa GPS)
create or replace function app.pl_lokasi(p_client text, p_lat double precision, p_lng double precision)
returns public.lokasi_absen language sql stable security definer set search_path to '' as $$
  select l.* from public.lokasi_absen l
   where l.aktif and btrim(l.client) = btrim(p_client)
   order by case when p_lat is null then 0 else app.jarak_m(p_lat, p_lng, l.lat, l.lng) end, l.id
   limit 1
$$;

create or replace function app.pl_absen_info(p_id text, p_client text)
returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare r public.absensi_dispatcher; l public.lokasi_absen; v_bln text := to_char(now() at time zone 'Asia/Jakarta', 'YYYY-MM');
begin
  select * into r from public.absensi_dispatcher
   where dispatcher_id = p_id and masuk is not null
     and (tanggal = (now() at time zone 'Asia/Jakarta')::date or (pulang is null and masuk > now() - interval '20 hours'))
   order by masuk desc limit 1;
  l := app.pl_lokasi(p_client, null, null);
  return jsonb_build_object(
    'hari_ini', case when r.id is null then null else jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'shift', r.shift,
                 'masuk', r.masuk, 'pulang', r.pulang, 'telat', r.telat_menit, 'lokasi', (select x.nama from public.lokasi_absen x where x.id = r.lokasi_id)) end,
    'lokasi_list', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'nama', x.nama, 'lat', x.lat, 'lng', x.lng, 'radius', x.radius_m))
                     from public.lokasi_absen x where x.aktif and btrim(x.client) = btrim(p_client)), '[]'::jsonb),
    'jam_siang', to_char(coalesce(l.jam_siang, '06:00'::time), 'HH24:MI'), 'jam_malam', to_char(coalesce(l.jam_malam, '18:00'::time), 'HH24:MI'),
    'toleransi', coalesce(l.toleransi_menit, 15),
    'telat_jumlah', (select count(*) from public.absensi_dispatcher x where x.dispatcher_id = p_id and x.telat_menit > 0 and x.tanggal >= app.telat_mulai()),
    'hadir_bulan', (select count(distinct x.tanggal) from public.absensi_dispatcher x where x.dispatcher_id = p_id and x.masuk is not null and to_char(x.tanggal, 'YYYY-MM') = v_bln),
    'telat_bulan', (select count(*) from public.absensi_dispatcher x where x.dispatcher_id = p_id and x.telat_menit > 0 and to_char(x.tanggal, 'YYYY-MM') = v_bln));
end $function$;

create or replace function public.pl_absen_masuk(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text,
  p_shift text, p_alasan text default null, p_alasan_telat text default null)
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare a public.dispatcher_akun; l public.lokasi_absen; v_now timestamptz := now(); v_jam time; v_tgl date;
  v_target time; v_sel integer; v_telat integer := 0; v_jarak integer; v_luar boolean := false; v_id text;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun dispatcher tidak aktif.'; end if;
  if p_shift not in ('Siang', 'Malam') then raise exception 'Pilih shift.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib. Aktifkan GPS lalu coba lagi.'; end if;
  if coalesce(p_foto, '') not like a.id || '/%'
     or not exists (select 1 from storage.objects o where o.bucket_id = 'pengeluaran-foto' and o.name = p_foto) then
    raise exception 'Foto selfie wajib. Ulangi ambil foto.';
  end if;
  if exists (select 1 from public.absensi_dispatcher where dispatcher_id = a.id and masuk is not null and pulang is null and masuk > v_now - interval '20 hours') then
    raise exception 'Kamu masih tercatat masuk. Absen pulang dulu.';
  end if;
  v_jam := (v_now at time zone 'Asia/Jakarta')::time;
  v_tgl := (v_now at time zone 'Asia/Jakarta')::date - case when p_shift = 'Malam' and v_jam < '12:00' then 1 else 0 end;
  if exists (select 1 from public.absensi_dispatcher where dispatcher_id = a.id and tanggal = v_tgl and shift = p_shift and masuk is not null) then
    raise exception 'Kamu sudah absen masuk shift % hari ini.', p_shift;
  end if;
  l := app.pl_lokasi(a.client, p_lat, p_lng);
  if l.id is not null then v_jarak := app.jarak_m(p_lat, p_lng, l.lat, l.lng); v_luar := v_jarak > l.radius_m; end if;
  if v_luar and length(coalesce(trim(p_alasan), '')) < 5 then
    raise exception 'Kamu di luar lokasi (% m dari %). Isi alasannya.', v_jarak, l.nama;
  end if;
  v_target := case when p_shift = 'Siang' then coalesce(l.jam_siang, '06:00') else coalesce(l.jam_malam, '18:00') end;
  v_sel := (extract(epoch from (v_jam - v_target)) / 60)::integer;
  if v_sel < -720 then v_sel := v_sel + 1440; end if;
  if v_sel > 720 then v_sel := v_sel - 1440; end if;
  if v_sel > coalesce(l.toleransi_menit, 15) then v_telat := v_sel; end if;
  if v_telat > 0 and length(coalesce(trim(p_alasan_telat), '')) < 5 then
    raise exception 'TELAT:% Kamu telat % menit. Isi alasan telat dulu.', v_telat, v_telat;
  end if;
  insert into public.absensi_dispatcher(dispatcher_id, nama, client, lokasi_id, tanggal, shift, masuk, masuk_lat, masuk_lng, masuk_akurasi,
                                        masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit, telat_alasan)
  values (a.id, a.nama, a.client, l.id, v_tgl, p_shift, v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar,
          case when v_luar then app.rapikan_teks(p_alasan) end, p_foto, v_telat, case when v_telat > 0 then app.rapikan_teks(p_alasan_telat) end)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', p_shift, 'masuk', v_now, 'telat', v_telat, 'luar', v_luar,
                            'jarak', v_jarak, 'lokasi', l.nama);
end $function$;

create or replace function public.pl_absen_pulang(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_alasan text default null)
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare a public.dispatcher_akun; r public.absensi_dispatcher; l public.lokasi_absen; v_now timestamptz := now(); v_jarak integer; v_luar boolean := false;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun dispatcher tidak aktif.'; end if;
  if p_lat is null or p_lng is null then raise exception 'Lokasi GPS wajib. Aktifkan GPS lalu coba lagi.'; end if;
  if coalesce(p_foto, '') not like a.id || '/%'
     or not exists (select 1 from storage.objects o where o.bucket_id = 'pengeluaran-foto' and o.name = p_foto) then
    raise exception 'Foto selfie wajib. Ulangi ambil foto.';
  end if;
  select * into r from public.absensi_dispatcher
   where dispatcher_id = a.id and masuk is not null and pulang is null and masuk > v_now - interval '20 hours'
   order by masuk desc limit 1;
  if r.id is null then raise exception 'Belum ada absen masuk yang terbuka.'; end if;
  select * into l from public.lokasi_absen where id = r.lokasi_id;
  if l.id is not null then v_jarak := app.jarak_m(p_lat, p_lng, l.lat, l.lng); v_luar := v_jarak > l.radius_m; end if;
  if v_luar and length(coalesce(trim(p_alasan), '')) < 5 then
    raise exception 'Kamu di luar lokasi (% m dari %). Isi alasannya.', v_jarak, l.nama;
  end if;
  update public.absensi_dispatcher
     set pulang = v_now, pulang_lat = p_lat, pulang_lng = p_lng, pulang_akurasi = p_akurasi, pulang_jarak = v_jarak,
         pulang_luar = v_luar, pulang_alasan = case when v_luar then app.rapikan_teks(p_alasan) end, pulang_foto = p_foto
   where id = r.id;
  return jsonb_build_object('id', r.id, 'tanggal', r.tanggal, 'shift', r.shift, 'masuk', r.masuk, 'pulang', v_now,
                            'jam', round(extract(epoch from (v_now - r.masuk)) / 3600.0, 1), 'luar', v_luar, 'jarak', v_jarak, 'lokasi', l.nama);
end $function$;

grant execute on function public.pl_absen_masuk(double precision, double precision, real, text, text, text, text) to authenticated;
grant execute on function public.pl_absen_pulang(double precision, double precision, real, text, text) to authenticated;

-- status aplikasi pengeluaran: tambah info absen
create or replace function public.pl_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a public.dispatcher_akun;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then return null; end if;
  return jsonb_build_object(
    'id', a.id, 'nama', a.nama, 'client', a.client, 'sekarang', now(),
    'jenis', jsonb_build_array('Tol & Parkir', 'Bandara', 'BBM', 'Servis', 'Cuci Mobil', 'Sparepart & Ban', 'Makan', 'Lain-lain'),
    'plat_list', coalesce((select jsonb_agg(u.plat order by u.plat) from public.units u
                            where u.client = a.client and coalesce(u.status, 'Aktif') ~* '^\s*aktif\s*$'
                              and coalesce(trim(u.plat), '') <> ''), '[]'::jsonb),
    'driver_list', coalesce((select jsonb_agg(d.name order by d.name) from public.drivers d
                              where d.client = a.client and coalesce(trim(d.name), '') <> ''), '[]'::jsonb),
    'saldo', app.pl_saldo(a.id),
    'absen', app.pl_absen_info(a.id, a.client),
    'saldo_list', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'tanggal', s.tanggal, 'nominal', s.nominal, 'keterangan', s.keterangan, 'ts', s.ts)
                  order by s.tanggal desc, s.ts desc)
                from (select * from public.pengeluaran_saldo where dispatcher_id = a.id order by tanggal desc, ts desc limit 30) s), '[]'::jsonb),
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'tanggal', x.tanggal, 'jenis', x.jenis, 'plat', x.plat, 'nominal', x.nominal,
                  'keperluan', x.keperluan, 'driver', x.driver, 'status', x.status, 'alasan_tolak', x.alasan_tolak, 'ts', x.ts,
                  'n_foto', 1 + coalesce(array_length(x.foto_lain, 1), 0), 'foto', x.foto, 'foto_lain', x.foto_lain)
                  order by x.ts desc)
                from (select * from public.pengeluaran_lapangan
                       where dispatcher_id = a.id and tanggal >= (now() at time zone 'Asia/Jakarta')::date - 30
                       order by ts desc limit 50) x), '[]'::jsonb));
end $function$;

notify pgrst, 'reload schema';
insert into app.migrasi(nama) values ('20270127000000_absensi_dispatcher.sql') on conflict do nothing;
