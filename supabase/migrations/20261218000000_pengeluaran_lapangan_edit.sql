-- Pengeluaran lapangan: dispatcher bisa mengedit dan menghapus inputnya sendiri
-- selama belum disetujui admin (status Menunggu atau Ditolak). Edit pengeluaran yang
-- ditolak = kirim ulang (status kembali Menunggu).

begin;

create or replace function public.pl_ubah(
  p_id text, p_tanggal date, p_jenis text, p_plat text, p_nominal numeric, p_keperluan text, p_driver text, p_foto text,
  p_foto_lain text[] default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare a public.dispatcher_akun; v_hari date := (now() at time zone 'Asia/Jakarta')::date; v_id text; v_kat text; v_plat text;
  v_lain text[] := coalesce(p_foto_lain, '{}'); v_manual boolean := false; f text; v_lama public.pengeluaran_lapangan;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun tidak aktif. Hubungi admin.'; end if;
  select * into v_lama from public.pengeluaran_lapangan where id = p_id and dispatcher_id = a.id for update;
  if not found then raise exception 'Pengeluaran tidak ditemukan.'; end if;
  if v_lama.status = 'Disetujui' then raise exception 'Pengeluaran ini sudah disetujui admin, tidak bisa diubah. Hubungi admin bila ada yang salah.'; end if;
  if p_tanggal is null or p_tanggal > v_hari then raise exception 'Tanggal tidak boleh di masa depan.'; end if;
  if p_tanggal < least(v_hari - 30, v_lama.tanggal) then raise exception 'Nota lebih dari 30 hari. Serahkan ke admin untuk diinput manual.'; end if;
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
  -- foto nota tambahan (maks. 4, jadi total 5 per input)
  if array_length(v_lain, 1) > 4 then raise exception 'Maksimal 5 foto nota per input.'; end if;
  foreach f in array v_lain loop
    if coalesce(f, '') not like a.id || '/%' or f = p_foto
       or not exists (select 1 from storage.objects o where o.bucket_id = 'pengeluaran-foto' and o.name = f) then
      raise exception 'Salah satu foto nota belum terunggah. Ulangi ambil foto.';
    end if;
  end loop;
  -- unit: dari Master Unit (dicocokkan tanpa spasi/tanda) atau diketik manual
  if coalesce(trim(p_plat), '') <> '' then
    select u.plat into v_plat from public.units u
     where app.plat_kunci(u.plat) = app.plat_kunci(p_plat) and app.plat_kunci(p_plat) <> ''
     order by (u.client = a.client) desc limit 1;
    if v_plat is null then
      v_plat := upper(regexp_replace(trim(p_plat), '\s+', ' ', 'g'));
      v_manual := true;
      if length(v_plat) > 40 then raise exception 'Unit terlalu panjang. Tulis plat saja, contoh: BG 1044 XI.'; end if;
    end if;
  end if;
  -- cegah kirim dobel (tombol ditekan dua kali)
  if exists (select 1 from public.pengeluaran_lapangan where dispatcher_id = a.id and id <> p_id and (foto = p_foto or p_foto = any(foto_lain) or foto = any(v_lain) or foto_lain && v_lain)) then
    raise exception 'Pengeluaran dengan foto nota ini sudah terkirim.';
  end if;

  perform set_config('app.no_audit', '1', true);
  update public.pengeluaran_lapangan
     set tanggal = p_tanggal, jenis = p_jenis, kategori = v_kat, plat = v_plat, plat_manual = v_manual, nominal = p_nominal,
         keperluan = trim(p_keperluan), driver = nullif(trim(p_driver), ''), foto = p_foto, foto_lain = v_lain,
         status = 'Menunggu', alasan_tolak = null, diputus_oleh = null, diputus_ts = null, ts = now()
   where id = p_id
  returning id into v_id;
  perform set_config('app.no_audit', '0', true);

  return jsonb_build_object('id', v_id, 'ts', now(), 'status', 'Menunggu', 'diubah', true, 'kategori', v_kat, 'plat', v_plat, 'plat_manual', v_manual,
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
  delete from public.pengeluaran_lapangan where id = p_id and dispatcher_id = a.id and status in ('Menunggu', 'Ditolak');
  if not found then raise exception 'Pengeluaran yang sudah disetujui tidak bisa dihapus. Hubungi admin.'; end if;
  perform set_config('app.no_audit', '0', true);
end $$;

revoke all on function public.pl_ubah(text, date, text, text, numeric, text, text, text, text[]) from public, anon;
grant execute on function public.pl_ubah(text, date, text, text, numeric, text, text, text, text[]) to authenticated;

-- riwayat membawa path foto (untuk edit)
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
                  'keperluan', x.keperluan, 'driver', x.driver, 'status', x.status, 'alasan_tolak', x.alasan_tolak, 'ts', x.ts,
                  'n_foto', 1 + coalesce(array_length(x.foto_lain, 1), 0), 'foto', x.foto, 'foto_lain', x.foto_lain)
                  order by x.ts desc)
                from (select * from public.pengeluaran_lapangan
                       where dispatcher_id = a.id and tanggal >= (now() at time zone 'Asia/Jakarta')::date - 30
                       order by ts desc limit 50) x), '[]'::jsonb));
end $$;

commit;
