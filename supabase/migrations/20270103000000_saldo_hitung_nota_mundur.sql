-- Saldo pengeluaran lapangan: nota bertanggal sebelum saldo awal tetap dihitung keluar
-- bila diinput SETELAH saldo awal dicatat (nota susulan dibayar dari saldo yang sama).
create or replace function app.pl_saldo(p_dispatcher text)
 returns jsonb language sql stable security definer set search_path to ''
as $$
  with s as (select min(tanggal) mulai, min(ts) ts0, coalesce(sum(nominal), 0) masuk
               from public.pengeluaran_saldo where dispatcher_id = p_dispatcher),
       x as (select x.* from public.pengeluaran_lapangan x, s
              where x.dispatcher_id = p_dispatcher and x.status <> 'Ditolak' and s.mulai is not null
                and (x.tanggal >= s.mulai or x.ts >= s.ts0)),
       k as (select coalesce(sum(nominal), 0) keluar,
                    coalesce(sum(nominal) filter (where status = 'Menunggu'), 0) menunggu,
                    min(tanggal) awal
               from x)
  select jsonb_build_object('mulai', least(s.mulai, k.awal), 'masuk', s.masuk, 'keluar', k.keluar,
                            'menunggu', k.menunggu, 'sisa', s.masuk - k.keluar)
  from s, k
$$;

insert into app.migrasi(nama) values ('20270103000000_saldo_hitung_nota_mundur.sql') on conflict do nothing;
