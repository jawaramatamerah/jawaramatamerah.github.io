-- Menu mengikuti isian Akses (profiles.akses) untuk semua peran selain creator, bila diisi.
-- Akun tanpa isian Akses (mis. admin) tetap melihat semua menu kecuali backup, pengaturan, users.
create or replace function app.my_tabs()
 returns text[] language plpgsql stable security definer set search_path to ''
as $function$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid() and aktif;
  if not found then return '{}'; end if;
  if p.role = 'creator' then return app.all_tabs(); end if;
  if p.akses is not null then
    return array(select k from unnest(app.assignable_tabs()) k where k = any(p.akses));
  end if;
  return app.assignable_tabs();
end $function$;

update public.profiles set akses = array['ccf','dailyLogs','timesheet','matrix','drivers','identitas'] where role = 'staff';
