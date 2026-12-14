-- Checklist harian admin driver (/checklist/): centangan dan tugas tambahan disimpan per akun dashboard.
-- Pemilik akun melihat miliknya sendiri; creator dan manager melihat semua (riwayat).

create table if not exists public.checklist_centang (
  id bigint generated always as identity primary key,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  email text,
  periode text not null,                    -- dYYYY-MM-DD (harian), wYYYY-MM-DD (minggu, Senin), mYYYY-MM (bulan)
  tanggal date not null default ((now() at time zone 'Asia/Jakarta')::date),
  bagian text not null,
  kunci text not null,
  teks text not null,
  waktu timestamptz not null default now(),
  unique (user_id, periode, bagian, kunci)
);
create index if not exists checklist_centang_tgl on public.checklist_centang (tanggal);

create table if not exists public.checklist_tugas (
  id text primary key,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  bagian text not null,
  teks text not null check (length(trim(teks)) between 1 and 150),
  dibuat timestamptz not null default now()
);

-- email & tanggal diisi server (tidak dari HP)
create or replace function app.checklist_isi()
 returns trigger language plpgsql security definer set search_path to ''
as $$
begin
  new.user_id := auth.uid();
  new.email := (select p.email from public.profiles p where p.id = auth.uid());
  new.tanggal := (now() at time zone 'Asia/Jakarta')::date;
  new.waktu := now();
  return new;
end $$;
drop trigger if exists checklist_isi on public.checklist_centang;
create trigger checklist_isi before insert on public.checklist_centang for each row execute function app.checklist_isi();

create or replace function app.checklist_lihat_semua()
 returns boolean language sql stable security definer set search_path to ''
as $$ select exists (select 1 from public.profiles where id = auth.uid() and aktif and role in ('creator', 'manager')) $$;

alter table public.checklist_centang enable row level security;
alter table public.checklist_tugas enable row level security;

drop policy if exists checklist_centang_sel on public.checklist_centang;
drop policy if exists checklist_centang_ins on public.checklist_centang;
drop policy if exists checklist_centang_del on public.checklist_centang;
create policy checklist_centang_sel on public.checklist_centang for select to authenticated
  using (user_id = (select auth.uid()) or (select app.checklist_lihat_semua()));
create policy checklist_centang_ins on public.checklist_centang for insert to authenticated
  with check ((select app.is_active()));
create policy checklist_centang_del on public.checklist_centang for delete to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists checklist_tugas_sel on public.checklist_tugas;
drop policy if exists checklist_tugas_ins on public.checklist_tugas;
drop policy if exists checklist_tugas_del on public.checklist_tugas;
create policy checklist_tugas_sel on public.checklist_tugas for select to authenticated using (user_id = (select auth.uid()));
create policy checklist_tugas_ins on public.checklist_tugas for insert to authenticated
  with check (user_id = (select auth.uid()) and (select app.is_active()));
create policy checklist_tugas_del on public.checklist_tugas for delete to authenticated using (user_id = (select auth.uid()));

revoke all on public.checklist_centang, public.checklist_tugas from anon;
grant select, insert, delete on public.checklist_centang, public.checklist_tugas to authenticated;
grant execute on function app.checklist_lihat_semua() to authenticated;

notify pgrst, 'reload schema';

insert into app.migrasi(nama) values ('20270110000000_checklist_admin.sql') on conflict do nothing;
