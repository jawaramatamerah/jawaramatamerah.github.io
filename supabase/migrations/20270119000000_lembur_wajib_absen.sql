-- Lembur wajib didukung absen.
-- Mulai tanggal absensi utama, data lembur yang dimasukkan manual (scan form kertas, rekap, input admin)
-- hanya diterima bila jamnya berada di dalam kelebihan jam kerja absen driver itu
-- (jendela yang sama dengan app.lembur_otomatis: setelah 12 jam kerja s/d absen pulang,
-- atau masuk s/d pulang untuk shift ke-2 yang tidak dihitung shift).
-- Akibatnya:
--   * tidak absen pulang = lembur tidak bisa dicatat;
--   * lembur di jam shift malam yang sudah dihitung shift/call out tidak bisa dicatat (bayar dobel);
--   * jam lembur yang lewat dari jam absen pulang tidak bisa dicatat.
-- Lembur dari Persetujuan Lembur (sumber 'Absensi') tidak diperiksa lagi karena jamnya dihitung sistem.
-- Aman dijalankan ulang.

-- Alasan penolakan (null = didukung absen)
create or replace function app.lembur_cek_absen(p_driver text, p_tanggal date, p_mulai text, p_selesai text)
returns text
language plpgsql
stable
security definer
set search_path to ''
as $function$
declare
  v_k text := lower(regexp_replace(btrim(coalesce(p_driver, '')), '\s+', ' ', 'g'));
  v_m timestamptz; v_s timestamptz; r record; w jsonb; v_jendela text := '';
  v_ada boolean := false; v_tanpa_pulang boolean := false;
begin
  if p_tanggal is null or p_mulai !~ '^\d{1,2}:\d{2}' or p_selesai !~ '^\d{1,2}:\d{2}' then
    return 'Jam mulai/selesai lembur tidak lengkap.';
  end if;
  v_m := (p_tanggal + substr(p_mulai, 1, 5)::time)::timestamp at time zone 'Asia/Jakarta';
  v_s := (p_tanggal + substr(p_selesai, 1, 5)::time)::timestamp at time zone 'Asia/Jakarta';
  if v_s <= v_m then v_s := v_s + interval '1 day'; end if;

  for r in
    select a.id, a.masuk, a.pulang from public.absensi a
     where lower(regexp_replace(btrim(coalesce(a.driver, '')), '\s+', ' ', 'g')) = v_k
       and a.tanggal between p_tanggal - 1 and p_tanggal + 1
       and a.status = 'Hadir' and a.masuk is not null
     order by a.masuk
  loop
    if r.masuk < v_s and coalesce(r.pulang, r.masuk + interval '20 hours') > v_m - interval '12 hours' then v_ada := true; end if;
    if r.pulang is null and r.masuk < v_s and r.masuk > v_m - interval '20 hours' then v_tanpa_pulang := true; end if;
    w := app.lembur_otomatis(r.id);
    if w is null then continue; end if;
    -- toleransi 10 menit untuk pembulatan jam di form
    if (w->>'mulai')::timestamptz <= v_m + interval '10 minutes' and (w->>'selesai')::timestamptz >= v_s - interval '10 minutes' then
      return null;
    end if;
    if (w->>'mulai')::timestamptz < v_s + interval '12 hours' and (w->>'selesai')::timestamptz > v_m - interval '12 hours' then
      v_jendela := v_jendela || case when v_jendela = '' then '' else ', ' end
        || to_char((w->>'mulai')::timestamptz at time zone 'Asia/Jakarta', 'DD/MM HH24:MI') || '-'
        || to_char((w->>'selesai')::timestamptz at time zone 'Asia/Jakarta', 'HH24:MI');
    end if;
  end loop;

  if v_jendela <> '' then
    return 'Jam lembur di luar kelebihan jam kerja absen. Lembur yang sah menurut absen: ' || v_jendela || '.';
  elsif v_tanpa_pulang then
    return 'Driver tidak absen pulang, jadi lembur tidak bisa dibuktikan.';
  elsif v_ada then
    return 'Jam kerja di absen belum lewat 12 jam (atau jam itu sudah dihitung sebagai shift/call out), jadi tidak ada lembur.';
  else
    return 'Tidak ada absen driver ini di tanggal tersebut.';
  end if;
end $function$;

create or replace function app.lembur_wajib_absen()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare v_alasan text;
begin
  if coalesce(new.sumber, '') = 'Absensi' or coalesce(new.jam, 0) <= 0 then return new; end if;
  if new.tanggal is null or new.tanggal < app.tgl_absensi_utama() then return new; end if;
  if tg_op = 'UPDATE' and new.driver is not distinct from old.driver and new.tanggal is not distinct from old.tanggal
     and new.mulai is not distinct from old.mulai and new.selesai is not distinct from old.selesai
     and new.jam is not distinct from old.jam then
    return new;
  end if;
  v_alasan := app.lembur_cek_absen(new.driver, new.tanggal, new.mulai, new.selesai);
  if v_alasan is not null then
    raise exception 'Lembur % tanggal % (% - %) ditolak: %', new.driver, to_char(new.tanggal, 'DD/MM/YYYY'), new.mulai, new.selesai, v_alasan;
  end if;
  return new;
end $function$;

drop trigger if exists lembur_wajib_absen on public.lembur;
create trigger lembur_wajib_absen before insert or update on public.lembur
  for each row execute function app.lembur_wajib_absen();

-- Daftar lembur manual (bukan dari Persetujuan Lembur) di satu bulan yang tidak didukung absen,
-- untuk tab Kejanggalan di menu Absensi Driver.
create or replace function public.lembur_tidak_didukung(p_ym text)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $function$
declare v jsonb;
begin
  if not (app.can_tab('absensi') or app.can_tab('timesheet')) then raise exception 'Akses ditolak.'; end if;
  if p_ym !~ '^\d{4}-\d{2}$' then raise exception 'Bulan harus berbentuk YYYY-MM.'; end if;
  select coalesce(jsonb_agg(x order by x->>'driver', x->>'tanggal'), '[]'::jsonb) into v
  from (
    select jsonb_build_object('id', l.id, 'client', l.client, 'driver', l.driver, 'tanggal', l.tanggal, 'mulai', l.mulai,
                              'selesai', l.selesai, 'jam', l.jam, 'tugas', l.tugas, 'sumber', l.sumber,
                              'alasan', app.lembur_cek_absen(l.driver, l.tanggal, l.mulai, l.selesai)) as x
      from public.lembur l
     where to_char(l.tanggal, 'YYYY-MM') = p_ym and coalesce(l.sumber, '') <> 'Absensi'
       and coalesce(l.jam, 0) > 0 and l.tanggal >= app.tgl_absensi_utama()
  ) t
  where t.x->>'alasan' is not null;
  return v;
end $function$;

grant execute on function public.lembur_tidak_didukung(text) to authenticated;

insert into app.migrasi(nama) values ('20270119000000_lembur_wajib_absen.sql') on conflict do nothing;
