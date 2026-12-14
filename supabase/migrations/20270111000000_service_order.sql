-- Service Order (SO): fitur baru di bawah Purchase Order. Hak akses mengikuti PO:
-- akun yang punya akses 'po' otomatis juga mendapat 'so' (lewat app.my_tabs), jadi tidak perlu dicentang terpisah.
create table if not exists public.service_order (
  id text primary key,
  client text,
  jenis text,
  no_so text,
  tanggal date,
  periode text,
  perihal text,
  plat text,
  qty numeric default 0,
  satuan text,
  harga numeric default 0,
  nilai numeric default 0,
  ppn text,
  pph text,
  status text default 'Diajukan',
  alamat text,
  pic text,
  telp text,
  keterangan text,
  ts timestamptz default now()
);
create index if not exists service_order_tanggal on public.service_order (tanggal);

create or replace function app.my_tabs()
 returns text[]
 language plpgsql
 stable security definer
 set search_path to ''
as $function$
declare p public.profiles; t text[];
begin
  select * into p from public.profiles where id = auth.uid() and aktif;
  if not found then return '{}'; end if;
  if p.role = 'creator' then t := app.all_tabs();
  elsif p.akses is not null then t := array(select k from unnest(app.assignable_tabs()) k where k = any(p.akses));
  else t := app.assignable_tabs();
  end if;
  -- Service Order ikut akses Purchase Order
  if 'po' = any(t) and not ('so' = any(t)) then t := t || 'so'::text; end if;
  return t;
end $function$;

alter table public.service_order enable row level security;
drop policy if exists service_order_sel on public.service_order;
drop policy if exists service_order_ins on public.service_order;
drop policy if exists service_order_upd on public.service_order;
drop policy if exists service_order_del on public.service_order;
create policy service_order_sel on public.service_order for select to authenticated using ((select app.can_tab('so')));
create policy service_order_ins on public.service_order for insert to authenticated with check ((select app.can_tab('so')));
create policy service_order_upd on public.service_order for update to authenticated using ((select app.can_tab('so'))) with check ((select app.can_tab('so')));
create policy service_order_del on public.service_order for delete to authenticated using ((select app.can_del('so')));
revoke all on public.service_order from anon;
grant select, insert, update, delete on public.service_order to authenticated;

drop trigger if exists service_order_audit on public.service_order;
create trigger service_order_audit after insert or delete or update on public.service_order for each row execute function app.audit();

insert into app.migrasi(nama) values ('20270111000000_service_order.sql') on conflict do nothing;
