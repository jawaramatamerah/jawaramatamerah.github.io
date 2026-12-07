-- =====================================================================
-- ABSENSI DRIVER - LEMBUR DARI KOREKSI ADMIN
-- Saat admin mengisi atau mengubah jam pulang lewat Koreksi / Isi manual,
-- lembur dihitung dengan aturan yang sama seperti absen pulang dari HP:
-- lewat jam kerja + minimal lembur -> lembur berstatus Menunggu (tugas wajib),
-- lalu disetujui di tab Persetujuan Lembur. Lembur yang sudah Disetujui /
-- Ditolak tidak diubah otomatis.
-- Aman dijalankan ulang.
-- =====================================================================

begin;

create or replace function app.absensi_lembur_koreksi()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  l public.lokasi_absen; v_shift text; v_mulai timestamptz; v_batas timestamptz; v_lembur integer := 0;
begin
  -- hanya untuk perubahan oleh admin (absen dari HP dan proses sistem punya hitungan sendiri)
  if not app.is_active() or coalesce(current_setting('app.sistem', true), '') = '1' then return new; end if;
  if tg_op = 'UPDATE' and new.pulang is not distinct from old.pulang and new.masuk is not distinct from old.masuk
     and new.shift is not distinct from old.shift and new.status is not distinct from old.status
     and new.lembur_tugas is not distinct from old.lembur_tugas then
    return new;
  end if;
  if tg_op = 'UPDATE' and old.lembur_status in ('Disetujui', 'Ditolak') then return new; end if;

  if new.status = 'Hadir' and new.masuk is not null and new.pulang is not null then
    select * into l from public.lokasi_absen where id = new.lokasi_id;
    v_shift := case when exists (select 1 from public.absensi x where x.driver_id = new.driver_id and x.tanggal = new.tanggal
                                   and x.id <> new.id and x.masuk is not null and x.shift is distinct from new.shift)
                    then new.shift else coalesce(new.shift_rencana, new.shift) end;
    v_mulai := greatest(new.masuk,
      ((new.tanggal + case when v_shift = 'Siang' then coalesce(l.jam_siang, '06:00'::time)
                           when v_shift = 'Malam' then coalesce(l.jam_malam, '18:00'::time)
                           else (new.masuk at time zone 'Asia/Jakarta')::time end)::timestamp at time zone 'Asia/Jakarta'));
    v_batas := v_mulai + make_interval(mins => (coalesce(l.jam_kerja, 12) * 60)::integer);
    if new.pulang > v_batas then v_lembur := floor(extract(epoch from (new.pulang - v_batas)) / 60)::integer; end if;
    if v_lembur < coalesce(l.lembur_min_menit, 30) then v_lembur := 0; end if;
  end if;

  if v_lembur > 0 then
    if coalesce(trim(new.lembur_tugas), '') = '' then
      raise exception 'LEMBUR: Jam pulang ini lewat jam kerja (lembur % menit). Isi tugas lembur.', v_lembur;
    end if;
    new.lembur_mulai := v_batas; new.lembur_menit := v_lembur; new.lembur_tugas := trim(new.lembur_tugas);
    new.lembur_status := 'Menunggu';
    new.lembur_menit_setuju := null; new.lembur_oleh := null; new.lembur_waktu := null; new.lembur_alasan := null;
  else
    new.lembur_mulai := null; new.lembur_menit := null; new.lembur_status := null;
    if tg_op = 'INSERT' or old.lembur_status is null then new.lembur_tugas := null; end if;
  end if;
  return new;
end $function$;

drop trigger if exists absensi_lembur_koreksi on public.absensi;
create trigger absensi_lembur_koreksi before insert or update on public.absensi
  for each row execute function app.absensi_lembur_koreksi();

commit;
