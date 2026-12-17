-- Saldo (top up) yang sudah diinput dispatcher tidak bisa dihapus dari aplikasi dispatcher.
-- Penghapusan hanya oleh admin di dashboard (tabel pengeluaran_saldo, RLS can_del('pengeluaran')).
create or replace function public.pl_saldo_hapus(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  raise exception 'Saldo yang sudah diinput hanya bisa dihapus oleh admin. Hubungi admin bila salah input.';
end $$;
revoke all on function public.pl_saldo_hapus(text) from public, anon;
grant execute on function public.pl_saldo_hapus(text) to authenticated;

insert into app.migrasi(nama) values ('20270113000000_saldo_hapus_admin.sql') on conflict do nothing;
