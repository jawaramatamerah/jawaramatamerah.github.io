-- Slip gaji: komponen pendapatan Uang Makan (qty x nominal), diisi manual di form slip.
alter table public.slip add column if not exists um_qty numeric not null default 0;
alter table public.slip add column if not exists um_nom numeric not null default 0;
