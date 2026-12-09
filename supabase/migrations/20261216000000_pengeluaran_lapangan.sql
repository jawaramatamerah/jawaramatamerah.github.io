-- =====================================================================
-- PENGELUARAN LAPANGAN (input dispatcher dari HP)
-- Dispatcher login di halaman /pengeluaran/ (No. HP + PIN), mengisi pengeluaran
-- (tol, parkir, bandara, servis, dll.) beserta foto nota. Data masuk ke daftar
-- "Menunggu"; admin di dashboard (menu Pengeluaran) menyetujui atau menolak.
-- Yang disetujui baru masuk ke tabel pengeluaran (dan laporan laba).
--
-- Aman dijalankan ulang. Tidak mengubah data yang sudah ada.
-- Akun dispatcher dibuat lewat Edge Function "akun-dispatcher".
-- =====================================================================

begin;

-- 1. Akun dispatcher -----------------------------------------------------
create table if not exists public.dispatcher_akun (
  id          text primary key default 'DSP-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8),
  nama        text not null,
  login       text not null unique,                 -- No. HP dinormalkan, contoh 6281234567890
  client      text not null,                        -- client yang ditangani (mis. GDAP)
  user_id     uuid not null unique references auth.users(id) on delete cascade,
  aktif       boolean not null default true,
  pin_diubah  timestamptz,
  ts          timestamptz not null default now()
);

-- 2. Pengeluaran yang diinput dispatcher -----------------------------------
create table if not exists public.pengeluaran_lapangan (
  id              text primary key default 'PLP-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8),
  dispatcher_id   text references public.dispatcher_akun(id) on delete set null,
  dispatcher      text,                              -- nama dispatcher saat menginput
  client          text not null,
  tanggal         date not null,
  jenis           text not null,                     -- pilihan di HP: Tol & Parkir, BBM, Servis, ...
  kategori        text not null,                     -- kategori menu Pengeluaran
  plat            text,
  nominal         numeric not null check (nominal > 0),
  keperluan       text not null,                     -- tujuan / untuk apa
  driver          text,                              -- driver / PIC
  foto            text not null,                     -- path foto nota di bucket pengeluaran-foto
  status          text not null default 'Menunggu' check (status in ('Menunggu', 'Disetujui', 'Ditolak')),
  alasan_tolak    text,
  pengeluaran_id  text,                              -- id baris di tabel pengeluaran setelah disetujui
  diputus_oleh    text,
  diputus_ts      timestamptz,
  ts              timestamptz not null default now()
);
create index if not exists pengeluaran_lapangan_status_idx on public.pengeluaran_lapangan (status, tanggal desc);
create index if not exists pengeluaran_lapangan_dispatcher_idx on public.pengeluaran_lapangan (dispatcher_id, tanggal desc);

drop trigger if exists audit_dispatcher_akun on public.dispatcher_akun;
create trigger audit_dispatcher_akun after insert or update or delete on public.dispatcher_akun
  for each row execute function app.audit();
drop trigger if exists audit_pengeluaran_lapangan on public.pengeluaran_lapangan;
create trigger audit_pengeluaran_lapangan after insert or update or delete on public.pengeluaran_lapangan
  for each row execute function app.audit();

-- 3. Akses (RLS): dashboard dengan menu Pengeluaran ------------------------
alter table public.dispatcher_akun enable row level security;
alter table public.pengeluaran_lapangan enable row level security;

drop policy if exists dispatcher_akun_sel on public.dispatcher_akun;
drop policy if exists dispatcher_akun_upd on public.dispatcher_akun;
create policy dispatcher_akun_sel on public.dispatcher_akun for select to authenticated using ((select app.can_tab('pengeluaran')));
create policy dispatcher_akun_upd on public.dispatcher_akun for update to authenticated
  using ((select app.can_tab('pengeluaran'))) with check ((select app.can_tab('pengeluaran')));

drop policy if exists pengeluaran_lapangan_sel on public.pengeluaran_lapangan;
drop policy if exists pengeluaran_lapangan_del on public.pengeluaran_lapangan;
create policy pengeluaran_lapangan_sel on public.pengeluaran_lapangan for select to authenticated using ((select app.can_tab('pengeluaran')));
create policy pengeluaran_lapangan_del on public.pengeluaran_lapangan for delete to authenticated using ((select app.can_del('pengeluaran')));
-- tidak ada policy insert/update: dispatcher dan admin menulis hanya lewat fungsi di bawah

-- 4. Bucket foto nota (private, maks. 1 MB, JPEG/WebP) ---------------------
create or replace function app.dispatcher_id_saya()
 returns text language sql stable security definer set search_path to ''
as $$ select id from public.dispatcher_akun where user_id = auth.uid() and aktif $$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pengeluaran-foto', 'pengeluaran-foto', false, 1048576, array['image/jpeg','image/webp'])
on conflict (id) do update set public = false, file_size_limit = 1048576, allowed_mime_types = array['image/jpeg','image/webp'];

drop policy if exists pengeluaran_foto_unggah on storage.objects;
drop policy if exists pengeluaran_foto_baca on storage.objects;
drop policy if exists pengeluaran_foto_hapus on storage.objects;
create policy pengeluaran_foto_unggah on storage.objects for insert to authenticated
  with check (bucket_id = 'pengeluaran-foto' and (storage.foldername(name))[1] = (select app.dispatcher_id_saya()));
create policy pengeluaran_foto_baca on storage.objects for select to authenticated
  using (bucket_id = 'pengeluaran-foto' and ((select app.can_tab('pengeluaran'))
         or (storage.foldername(name))[1] = (select app.dispatcher_id_saya())));
create policy pengeluaran_foto_hapus on storage.objects for delete to authenticated
  using (bucket_id = 'pengeluaran-foto' and (select app.can_del('pengeluaran')));

-- 5. Pilihan jenis di HP -> kategori menu Pengeluaran ------------------------
create or replace function app.pl_kategori(p_jenis text)
 returns text language sql immutable set search_path to ''
as $$
  select case p_jenis
    when 'Tol & Parkir' then 'Tol & Parkir'
    when 'Bandara'      then 'Tol & Parkir'
    when 'BBM'          then 'Bahan Bakar (BBM)'
    when 'Servis'       then 'Perawatan & Servis Kendaraan'
    when 'Cuci Mobil'   then 'Perawatan & Servis Kendaraan'
    when 'Sparepart & Ban' then 'Sparepart & Ban'
    when 'Makan'        then 'Konsumsi'
    when 'Lain-lain'    then 'Lain-lain'
  end
$$;

-- 6. Fungsi untuk HP dispatcher ---------------------------------------------
create or replace function public.pl_status()
 returns jsonb language plpgsql stable security definer set search_path to ''
as $$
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
    'riwayat', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', x.id, 'tanggal', x.tanggal, 'jenis', x.jenis, 'plat', x.plat, 'nominal', x.nominal,
                  'keperluan', x.keperluan, 'driver', x.driver, 'status', x.status, 'alasan_tolak', x.alasan_tolak, 'ts', x.ts)
                  order by x.ts desc)
                from (select * from public.pengeluaran_lapangan
                       where dispatcher_id = a.id and tanggal >= (now() at time zone 'Asia/Jakarta')::date - 30
                       order by ts desc limit 50) x), '[]'::jsonb));
end $$;

create or replace function public.pl_kirim(
  p_tanggal date, p_jenis text, p_plat text, p_nominal numeric, p_keperluan text, p_driver text, p_foto text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare a public.dispatcher_akun; v_hari date := (now() at time zone 'Asia/Jakarta')::date; v_id text; v_kat text; v_plat text;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun tidak aktif. Hubungi admin.'; end if;
  if p_tanggal is null or p_tanggal > v_hari then raise exception 'Tanggal tidak boleh di masa depan.'; end if;
  if p_tanggal < v_hari - 30 then raise exception 'Nota lebih dari 30 hari. Serahkan ke admin untuk diinput manual.'; end if;
  v_kat := app.pl_kategori(p_jenis);
  if v_kat is null then raise exception 'Pilih jenis pengeluaran.'; end if;
  if p_nominal is null or p_nominal < 1000 then raise exception 'Nominal minimal Rp 1.000. Periksa lagi angkanya.'; end if;
  if p_nominal > 25000000 then raise exception 'Nominal di atas Rp 25 juta. Periksa lagi angkanya, atau serahkan ke admin.'; end if;
  if p_nominal <> trunc(p_nominal) then raise exception 'Nominal tanpa koma/sen. Contoh: 121000'; end if;
  if length(coalesce(trim(p_keperluan), '')) < 5 then raise exception 'Isi keperluan, contoh: antar Pak Tutur (HSE) ke Bandara Jambi.'; end if;
  if coalesce(p_foto, '') not like a.id || '/%'
     or not exists (select 1 from storage.objects o where o.bucket_id = 'pengeluaran-foto' and o.name = p_foto) then
    raise exception 'Foto nota wajib. Ulangi ambil foto.';
  end if;
  if coalesce(trim(p_plat), '') <> '' then
    select u.plat into v_plat from public.units u where u.plat = p_plat limit 1;
    if v_plat is null then raise exception 'Unit % tidak ada di Master Unit. Pilih dari daftar.', p_plat; end if;
  end if;
  -- cegah kirim dobel (tombol ditekan dua kali)
  if exists (select 1 from public.pengeluaran_lapangan where dispatcher_id = a.id and foto = p_foto) then
    raise exception 'Pengeluaran dengan foto nota ini sudah terkirim.';
  end if;

  perform set_config('app.no_audit', '1', true);
  insert into public.pengeluaran_lapangan(dispatcher_id, dispatcher, client, tanggal, jenis, kategori, plat, nominal, keperluan, driver, foto)
  values (a.id, a.nama, a.client, p_tanggal, p_jenis, v_kat, v_plat, p_nominal, trim(p_keperluan), nullif(trim(p_driver), ''), p_foto)
  returning id into v_id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'ts', now(), 'status', 'Menunggu', 'kategori', v_kat,
    'dobel_nominal', exists (select 1 from public.pengeluaran_lapangan x
                              where x.id <> v_id and x.client = a.client and x.tanggal = p_tanggal and x.nominal = p_nominal
                                and x.plat is not distinct from v_plat and x.status <> 'Ditolak'));
end $$;

create or replace function public.pl_batal(p_id text)
 returns void language plpgsql security definer set search_path to ''
as $$
declare a public.dispatcher_akun;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun tidak aktif. Hubungi admin.'; end if;
  perform set_config('app.no_audit', '1', true);
  delete from public.pengeluaran_lapangan where id = p_id and dispatcher_id = a.id and status = 'Menunggu';
  if not found then raise exception 'Hanya pengeluaran yang masih menunggu yang bisa dibatalkan.'; end if;
  perform set_config('app.no_audit', '0', true);
end $$;

-- 7. Fungsi untuk admin (dashboard, menu Pengeluaran) -----------------------
-- Setujui: buat baris di tabel pengeluaran (kategori & nominal boleh dikoreksi admin).
create or replace function public.pl_setujui(p_id text, p_kategori text default null, p_nominal numeric default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare r public.pengeluaran_lapangan; v_exp text; v_oleh text;
begin
  if not app.can_tab('pengeluaran') then raise exception 'Akses ditolak.'; end if;
  select * into r from public.pengeluaran_lapangan where id = p_id for update;
  if not found then raise exception 'Data tidak ditemukan.'; end if;
  if r.status <> 'Menunggu' then raise exception 'Pengeluaran ini sudah %.', lower(r.status); end if;
  if p_nominal is not null and p_nominal <= 0 then raise exception 'Nominal harus lebih dari 0.'; end if;
  select coalesce(email, id::text) into v_oleh from auth.users where id = auth.uid();
  v_exp := 'EXP-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8);
  insert into public.pengeluaran(id, client, tanggal, kategori, uraian, plat, nominal, keterangan)
  values (v_exp, r.client, r.tanggal, coalesce(nullif(trim(p_kategori), ''), r.kategori), r.jenis, r.plat,
          coalesce(p_nominal, r.nominal),
          concat_ws(' | ', r.keperluan, case when r.driver is not null then 'Driver/PIC: ' || r.driver end,
                    'Input lapangan: ' || coalesce(r.dispatcher, '-')));
  update public.pengeluaran_lapangan
     set status = 'Disetujui', pengeluaran_id = v_exp, diputus_oleh = v_oleh, diputus_ts = now(),
         kategori = coalesce(nullif(trim(p_kategori), ''), kategori), nominal = coalesce(p_nominal, nominal)
   where id = p_id;
  return jsonb_build_object('pengeluaran_id', v_exp);
end $$;

create or replace function public.pl_tolak(p_id text, p_alasan text)
 returns void language plpgsql security definer set search_path to ''
as $$
declare v_oleh text;
begin
  if not app.can_tab('pengeluaran') then raise exception 'Akses ditolak.'; end if;
  if length(coalesce(trim(p_alasan), '')) < 3 then raise exception 'Isi alasan penolakan.'; end if;
  select coalesce(email, id::text) into v_oleh from auth.users where id = auth.uid();
  update public.pengeluaran_lapangan
     set status = 'Ditolak', alasan_tolak = trim(p_alasan), diputus_oleh = v_oleh, diputus_ts = now()
   where id = p_id and status = 'Menunggu';
  if not found then raise exception 'Hanya pengeluaran yang masih menunggu yang bisa ditolak.'; end if;
end $$;

revoke all on function public.pl_status() from public, anon;
revoke all on function public.pl_kirim(date, text, text, numeric, text, text, text) from public, anon;
revoke all on function public.pl_batal(text) from public, anon;
revoke all on function public.pl_setujui(text, text, numeric) from public, anon;
revoke all on function public.pl_tolak(text, text) from public, anon;
grant execute on function public.pl_status() to authenticated;
grant execute on function public.pl_kirim(date, text, text, numeric, text, text, text) to authenticated;
grant execute on function public.pl_batal(text) to authenticated;
grant execute on function public.pl_setujui(text, text, numeric) to authenticated;
grant execute on function public.pl_tolak(text, text) to authenticated;

commit;
