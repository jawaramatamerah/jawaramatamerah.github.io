-- Slip gaji: satu slip per driver per bulan di client asal (Data Driver).
-- Hari spare di client lain ikut dihitung ke slip client asal; slip otomatis di client spare
-- (belum terkirim, tidak diubah manual) dihapus karena harinya sudah digabung.

create or replace function app.sync_slip(p_months text[], p_client text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  g record; r public.slip; own public.slip; cli public.slip; tr public.slip; d public.drivers; nr public.slip;
  mon3 text[] := array['Jan','Feb','Mar','Apr','Mei','Jun','Jul','Agu','Sep','Okt','Nov','Des'];
  v_cl text := nullif(trim(coalesce(p_client, '')), ''); label text; qs numeric; qm numeric; v_x text;
  baru int := 0; ubah int := 0; manual int := 0; tanpa int := 0; hapus int := 0; v_email text; skeleton boolean;
  before_row jsonb; v_c text; v_n int;
begin
  perform set_config('app.no_audit', '1', true);
  -- Satu slip per driver per bulan, di CLIENT ASAL driver (Data Driver). Hari spare di client lain
  -- (mis. driver Devi Mandiri yang spare ke RSK) ikut dihitung di slip client asal.
  -- Client asal bila driver terdaftar di beberapa client: baris yang punya PTS-ID, lalu client dengan hari terbanyak bulan itu.
  create temp table if not exists _slip_lg(client text, k text, driver text, tanggal date, shift text, id text, ym text) on commit drop;
  truncate _slip_lg;
  insert into _slip_lg
    select trim(l.client), lower(regexp_replace(trim(l.driver), '\s+', ' ', 'g')), l.driver, l.tanggal, l.shift, l.id, to_char(l.tanggal, 'YYYY-MM')
    from public.daily_logs l where to_char(l.tanggal, 'YYYY-MM') = any(p_months);
  create temp table if not exists _slip_home(k text, ym text, client text) on commit drop;
  truncate _slip_home;
  insert into _slip_home
    select distinct on (q.k, q.ym) q.k, q.ym, trim(x.client)
    from (select distinct k, ym from _slip_lg) q
    join public.drivers x on lower(regexp_replace(trim(x.name), '\s+', ' ', 'g')) = q.k and coalesce(trim(x.client), '') <> ''
    order by q.k, q.ym, (coalesce(trim(x.pts_id), '') <> '') desc,
             (select count(distinct z.tanggal) from _slip_lg z where z.k = q.k and z.ym = q.ym and z.client = trim(x.client)) desc, x.id;
  for g in
    select coalesce(h.client, l.client) as client, l.k,
           (array_agg(l.driver order by l.tanggal, l.id))[1] as name, l.ym,
           count(distinct l.tanggal) filter (where coalesce(l.shift, '') !~* '^m') as qs,
           count(distinct l.tanggal) filter (where coalesce(l.shift, '') ~* '^m') as qm,
           array_agg(distinct l.client) as cls
    from _slip_lg l left join _slip_home h on h.k = l.k and h.ym = l.ym
    group by coalesce(h.client, l.client), l.k, l.ym
    having v_cl is null or coalesce(h.client, l.client) = v_cl or bool_or(l.client = v_cl)
    order by 1, 2, 4
  loop
    label := mon3[substr(g.ym, 6)::int] || ' ' || substr(g.ym, 1, 4);
    qs := g.qs; qm := g.qm;
    -- Gantungan (hari bulan sebelumnya, masuk Gaji Hari) dan callout tambahan (masuk Call Out) yang diisi di Timesheet
    foreach v_c in array (select array_agg(distinct c) from unnest(g.cls || g.client) c) loop
      v_x := null;
      select value into v_x from public.settings where key = 'TSX|' || g.ym || '|' || v_c || '|' || g.k;
      if v_x ~ '^[0-9.]+;[0-9.]+$' then qs := qs + split_part(v_x, ';', 1)::numeric; qm := qm + split_part(v_x, ';', 2)::numeric; end if;
    end loop;
    -- slip otomatis lama di client spare (belum dikirim, tidak diubah manual) dihapus: harinya sudah masuk slip client asal
    delete from public.slip s
     where trim(s.client) <> g.client and trim(s.client) = any(g.cls) and app.parse_ym(s.periode) = g.ym
       and lower(regexp_replace(trim(s.nama), '\s+', ' ', 'g')) = g.k
       and coalesce(s.sumber, '') in ('Auto', 'Auto2') and coalesce(s.status_kirim, '') <> 'Terkirim';
    get diagnostics v_n = row_count; hapus := hapus + v_n;
    select * into own from public.slip s
      where s.gaji_nom > 0 and trim(s.client) = g.client and lower(regexp_replace(trim(s.nama), '\s+', ' ', 'g')) = g.k
      order by s.ts desc nulls last, s.id desc limit 1;
    if not found then own := null; end if;
    select * into cli from public.slip s where s.gaji_nom > 0 and trim(s.client) = g.client order by s.ts desc nulls last, s.id desc limit 1;
    if not found then cli := null; end if;
    tr := case when own.id is not null then own else cli end;
    select * into d from public.drivers x where lower(regexp_replace(trim(x.name), '\s+', ' ', 'g')) = g.k
      order by (trim(x.client) = g.client) desc, x.id limit 1;
    if not found then d := null; end if;
    select * into r from public.slip s
      where trim(s.client) = g.client and lower(regexp_replace(trim(s.nama), '\s+', ' ', 'g')) = g.k and app.parse_ym(s.periode) = g.ym
      order by s.ts desc nulls last, s.id desc limit 1;
    if not found then
      insert into public.slip(id, client, periode, nama, nomor, lokasi, posisi, departemen,
                              gaji_qty, gaji_nom, reg_qty, reg_nom, co_qty, co_nom, ot_qty, ot_nom,
                              pajak, jht_p, jp_p, kes_p, jht_c, jp_c, kes_c, pot_nom, sumber)
      values ('SLIP-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8), g.client, label, coalesce(d.name, g.name),
              coalesce(nullif(own.nomor, ''), d.pts_id, ''), coalesce(nullif(own.lokasi, ''), 'Suban'),
              coalesce(nullif(own.posisi, ''), 'Driver'), coalesce(nullif(own.departemen, ''), 'Drilling'),
              qs, coalesce(tr.gaji_nom, 00), 0, coalesce(tr.reg_nom, 0), qm, coalesce(tr.co_nom, 0), 0, coalesce(tr.ot_nom, 0),
              coalesce(own.pajak, 0), coalesce(own.jht_p, 0), coalesce(own.jp_p, 0), coalesce(own.kes_p, 0),
              coalesce(own.jht_c, 0), coalesce(own.jp_c, 0), coalesce(own.kes_c, 0), 0, 'Auto2');
      baru := baru + 1;
      if coalesce(tr.gaji_nom, 0) = 0 then tanpa := tanpa + 1; end if;
      continue;
    end if;
    skeleton := coalesce(r.gaji_nom, 0) = 0 and coalesce(r.reg_qty, 0) = 0 and coalesce(r.co_qty, 0) = 0;
    if (coalesce(r.sumber, '') not in ('Auto', 'Auto2') and not skeleton) or coalesce(r.status_kirim, '') = 'Terkirim' then manual := manual + 1; continue; end if; -- diubah manual atau sudah dikirim: tidak ditimpa
    nr := r; before_row := to_jsonb(r);
    if coalesce(r.sumber, '') <> 'Auto2' then nr.ot_qty := 0; end if;
    nr.gaji_qty := qs; nr.co_qty := qm;
    if coalesce(nr.gaji_nom, 0) = 0 and coalesce(tr.gaji_nom, 0) <> 0 then nr.gaji_nom := tr.gaji_nom; end if;
    if coalesce(nr.reg_nom, 0) = 0 and coalesce(tr.reg_nom, 0) <> 0 then nr.reg_nom := tr.reg_nom; end if;
    if coalesce(nr.co_nom, 0) = 0 and coalesce(tr.co_nom, 0) <> 0 then nr.co_nom := tr.co_nom; end if;
    if coalesce(nr.ot_nom, 0) = 0 and coalesce(tr.ot_nom, 0) <> 0 then nr.ot_nom := tr.ot_nom; end if;
    if own.id is not null and coalesce(nr.pajak, 0) = 0 and coalesce(nr.jht_p, 0) = 0 and coalesce(nr.jp_p, 0) = 0 and coalesce(nr.kes_p, 0) = 0 then
      nr.pajak := own.pajak; nr.jht_p := own.jht_p; nr.jp_p := own.jp_p; nr.kes_p := own.kes_p;
      nr.jht_c := own.jht_c; nr.jp_c := own.jp_c; nr.kes_c := own.kes_c;
    end if;
    if coalesce(trim(nr.lokasi), '') in ('', '-') then nr.lokasi := 'Suban'; end if;
    if coalesce(trim(nr.departemen), '') in ('', '-') then nr.departemen := 'Drilling'; end if;
    if coalesce(trim(nr.posisi), '') in ('', '-') then nr.posisi := 'Driver'; end if;
    if coalesce(trim(nr.nomor), '') = '' and coalesce(d.pts_id, '') <> '' then nr.nomor := d.pts_id; end if;
    nr.sumber := 'Auto2';
    if coalesce(nr.gaji_nom, 0) = 0 then tanpa := tanpa + 1; end if;
    if to_jsonb(nr) <> before_row then
      update public.slip set gaji_qty = nr.gaji_qty, co_qty = nr.co_qty, ot_qty = nr.ot_qty, gaji_nom = nr.gaji_nom, reg_nom = nr.reg_nom,
        co_nom = nr.co_nom, ot_nom = nr.ot_nom, pajak = nr.pajak, jht_p = nr.jht_p, jp_p = nr.jp_p, kes_p = nr.kes_p,
        jht_c = nr.jht_c, jp_c = nr.jp_c, kes_c = nr.kes_c, lokasi = nr.lokasi, departemen = nr.departemen, posisi = nr.posisi,
        nomor = nr.nomor, sumber = nr.sumber where id = r.id;
      ubah := ubah + 1;
    end if;
  end loop;
  perform set_config('app.no_audit', '0', true);
  if baru + ubah + hapus > 0 then
    select email into v_email from public.profiles where id = auth.uid();
    insert into public.audit_log(user_email, aksi, tabel, id_data, detail)
    values (coalesce(v_email, 'sistem'), 'SLIP_TIMESHEET', 'slip', '-',
            to_jsonb(array_to_string(p_months, ',') || coalesce(' | ' || v_cl, '') || ': baru ' || baru || ', diperbarui ' || ubah || ', slip spare digabung ' || hapus));
  end if;
  return jsonb_build_object('baru', baru, 'ubah', ubah, 'manual', manual, 'tanpaTarif', tanpa, 'digabung', hapus);
end $function$
;
