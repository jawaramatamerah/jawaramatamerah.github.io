-- Pengeluaran lapangan: saldo (uang operasional) dispatcher.
-- Dispatcher mencatat saldo awal / tambahan saldo yang diterima; sisa saldo =
-- total saldo masuk - pengeluaran (selain Ditolak) sejak tanggal saldo pertama.

begin;

create table if not exists public.pengeluaran_saldo (
  id            text primary key default ('PLS-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
  dispatcher_id text not null references public.dispatcher_akun(id) on delete cascade,
  dispatcher    text,
  client        text,
  tanggal       date not null,
  nominal       numeric not null check (nominal > 0),
  keterangan    text,
  ts            timestamptz not null default now()
);
create index if not exists pengeluaran_saldo_dsp on public.pengeluaran_saldo(dispatcher_id, tanggal);

drop trigger if exists audit_pengeluaran_saldo on public.pengeluaran_saldo;
create trigger audit_pengeluaran_saldo after insert or update or delete on public.pengeluaran_saldo
  for each row execute function app.audit();

alter table public.pengeluaran_saldo enable row level security;
drop policy if exists pengeluaran_saldo_sel on public.pengeluaran_saldo;
drop policy if exists pengeluaran_saldo_del on public.pengeluaran_saldo;
create policy pengeluaran_saldo_sel on public.pengeluaran_saldo for select to authenticated using ((select app.can_tab('pengeluaran')));
create policy pengeluaran_saldo_del on public.pengeluaran_saldo for delete to authenticated using ((select app.can_del('pengeluaran')));
grant select, delete on public.pengeluaran_saldo to authenticated;

-- ringkasan saldo satu dispatcher
create or replace function app.pl_saldo(p_dispatcher text)
 returns jsonb language sql stable security definer set search_path to ''
as $$
  with s as (select min(tanggal) mulai, coalesce(sum(nominal), 0) masuk from public.pengeluaran_saldo where dispatcher_id = p_dispatcher),
       k as (select coalesce(sum(x.nominal), 0) keluar,
                    coalesce(sum(x.nominal) filter (where x.status = 'Menunggu'), 0) menunggu
               from public.pengeluaran_lapangan x, s
              where x.dispatcher_id = p_dispatcher and x.status <> 'Ditolak' and s.mulai is not null and x.tanggal >= s.mulai)
  select jsonb_build_object('mulai', s.mulai, 'masuk', s.masuk, 'keluar', k.keluar, 'menunggu', k.menunggu, 'sisa', s.masuk - k.keluar)
  from s, k
$$;

create or replace function public.pl_saldo_tambah(p_tanggal date, p_nominal numeric, p_keterangan text default null)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare a public.dispatcher_akun; v_hari date := (now() at time zone 'Asia/Jakarta')::date; v_id text;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun tidak aktif. Hubungi admin.'; end if;
  if p_tanggal is null or p_tanggal > v_hari then raise exception 'Tanggal tidak boleh di masa depan.'; end if;
  if p_tanggal < v_hari - 90 then raise exception 'Tanggal terlalu lama (lebih dari 90 hari).'; end if;
  if p_nominal is null or p_nominal < 1000 then raise exception 'Nominal minimal Rp 1.000.'; end if;
  if p_nominal > 500000000 then raise exception 'Nominal terlalu besar. Periksa lagi angkanya.'; end if;
  if p_nominal <> trunc(p_nominal) then raise exception 'Nominal tanpa koma/sen.'; end if;
  insert into public.pengeluaran_saldo(dispatcher_id, dispatcher, client, tanggal, nominal, keterangan)
  values (a.id, a.nama, a.client, p_tanggal, p_nominal, nullif(trim(coalesce(p_keterangan, '')), ''))
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'saldo', app.pl_saldo(a.id));
end $$;

create or replace function public.pl_saldo_hapus(p_id text)
 returns jsonb language plpgsql security definer set search_path to ''
as $$
declare a public.dispatcher_akun;
begin
  select * into a from public.dispatcher_akun where user_id = auth.uid() and aktif;
  if not found then raise exception 'Akun tidak aktif. Hubungi admin.'; end if;
  delete from public.pengeluaran_saldo where id = p_id and dispatcher_id = a.id;
  if not found then raise exception 'Data saldo tidak ditemukan.'; end if;
  return app.pl_saldo(a.id);
end $$;

revoke all on function app.pl_saldo(text) from public, anon;
grant execute on function app.pl_saldo(text) to authenticated;
revoke all on function public.pl_saldo_tambah(date, numeric, text) from public, anon;
revoke all on function public.pl_saldo_hapus(text) from public, anon;
grant execute on function public.pl_saldo_tambah(date, numeric, text) to authenticated;
grant execute on function public.pl_saldo_hapus(text) to authenticated;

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
    'saldo', app.pl_saldo(a.id),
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
end $$;

commit;
