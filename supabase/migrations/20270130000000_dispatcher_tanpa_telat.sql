-- Dispatcher kerja fleksibel: absen masuk tidak menghitung telat, tidak wajib alasan telat, tanpa teguran/SP. Aman dijalankan ulang.
create or replace function public.pl_absen_masuk(p_lat double precision, p_lng double precision, p_akurasi real, p_foto text, p_shift text, p_alasan text DEFAULT NULL::text, p_alasan_telat text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- dispatcher kerja fleksibel: tidak ada telat, teguran, atau SP (v_telat tetap 0)
  insert into public.absensi_dispatcher(dispatcher_id, nama, client, lokasi_id, tanggal, shift, masuk, masuk_lat, masuk_lng, masuk_akurasi,
                                        masuk_jarak, masuk_luar, masuk_alasan, masuk_foto, telat_menit, telat_alasan)
  values (a.id, a.nama, a.client, l.id, v_tgl, p_shift, v_now, p_lat, p_lng, p_akurasi, v_jarak, v_luar,
          case when v_luar then app.rapikan_teks(p_alasan) end, p_foto, v_telat, case when v_telat > 0 then app.rapikan_teks(p_alasan_telat) end)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'tanggal', v_tgl, 'shift', p_shift, 'masuk', v_now, 'telat', v_telat, 'luar', v_luar,
                            'jarak', v_jarak, 'lokasi', l.nama);
end $function$;

notify pgrst, 'reload schema';
insert into app.migrasi(nama) values ('20270130000000_dispatcher_tanpa_telat.sql') on conflict do nothing;
