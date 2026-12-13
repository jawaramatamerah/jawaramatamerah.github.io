-- Backup otomatis seminggu sekali: Minggu 03.00 WIB (Sabtu 20.00 UTC). Nama job tetap 'backup-harian'.
select cron.alter_job(jobid, schedule := '0 20 * * 6') from cron.job where jobname = 'backup-harian';

insert into app.migrasi(nama) values ('20270104000000_backup_mingguan.sql') on conflict do nothing;
