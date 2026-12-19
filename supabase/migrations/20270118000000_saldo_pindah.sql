-- Pindah saldo antar dispatcher (hanya admin dengan hak hapus menu Pengeluaran).
-- Dicatat sebagai dua baris saldo berpasangan (pindah_id sama): minus di pengirim, plus di penerima.
-- Bukan pengeluaran, jadi tidak masuk Pengeluaran perusahaan / laba.
alter table public.pengeluaran_saldo add column if not exists pindah_id text;
alter table public.pengeluaran_saldo drop constraint if exists pengeluaran_saldo_nominal_check;
alter table public.pengeluaran_saldo add constraint pengeluaran_saldo_nominal_check
  check (nominal > 0 or (nominal < 0 and pindah_id is not null));
create index if not exists pengeluaran_saldo_pindah_idx on public.pengeluaran_saldo(pindah_id);

create or replace function public.pl_saldo_pindah(p_dari text, p_ke text, p_nominal numeric, p_tanggal date default null, p_keterangan text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a public.dispatcher_akun; b public.dispatcher_akun; v_hari date := (now() at time zone 'Asia/Jakarta')::date;
  v_tgl date := coalesce(p_tanggal, (now() at time zone 'Asia/Jakarta')::date); v_sisa numeric; v_pid text; v_ket text;
begin
  if not app.can_del('pengeluaran') then raise exception 'Hanya admin (dengan hak hapus menu Pengeluaran) yang bisa memindah saldo.'; end if;
  if p_dari is null or p_ke is null or p_dari = p_ke then raise exception 'Pilih dispatcher asal dan tujuan yang berbeda.'; end if;
  select * into a from public.dispatcher_akun where id = p_dari; if not found then raise exception 'Dispatcher asal tidak ditemukan.'; end if;
  select * into b from public.dispatcher_akun where id = p_ke; if not found then raise exception 'Dispatcher tujuan tidak ditemukan.'; end if;
  if not b.aktif then raise exception 'Akun tujuan (%) nonaktif.', b.nama; end if;
  if v_tgl > v_hari then raise exception 'Tanggal tidak boleh di masa depan.'; end if;
  if p_nominal is null or p_nominal < 1000 or p_nominal <> trunc(p_nominal) then raise exception 'Nominal minimal Rp 1.000, tanpa koma.'; end if;
  v_sisa := coalesce((app.pl_saldo(a.id)->>'sisa')::numeric, 0);
  if p_nominal > v_sisa then raise exception 'Sisa saldo % hanya Rp %.', a.nama, to_char(v_sisa, 'FM999G999G999G999'); end if;
  v_pid := 'PSD-' || substr(md5(random()::text || clock_timestamp()::text), 1, 8);
  v_ket := nullif(trim(coalesce(p_keterangan, '')), '');
  insert into public.pengeluaran_saldo(dispatcher_id, dispatcher, client, tanggal, nominal, keterangan, pindah_id)
  values (a.id, a.nama, a.client, v_tgl, -p_nominal, 'Dipindah ke ' || b.nama || coalesce(' · ' || v_ket, ''), v_pid),
         (b.id, b.nama, b.client, v_tgl, p_nominal, 'Pindahan saldo dari ' || a.nama || coalesce(' · ' || v_ket, ''), v_pid);
  return jsonb_build_object('pindah_id', v_pid, 'dari', app.pl_saldo(a.id), 'ke', app.pl_saldo(b.id));
end $$;
revoke all on function public.pl_saldo_pindah(text, text, numeric, date, text) from public, anon;
grant execute on function public.pl_saldo_pindah(text, text, numeric, date, text) to authenticated;

insert into app.migrasi(nama) values ('20270118000000_saldo_pindah.sql') on conflict do nothing;
