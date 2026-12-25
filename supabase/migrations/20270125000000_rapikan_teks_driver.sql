-- Rapikan otomatis tulisan yang diisi driver di aplikasi absen (keperluan trip, alasan telat,
-- alasan di luar lokasi, tugas lembur): huruf kapital hanya di awal kalimat, singkatan umum ditulis lengkap,
-- spasi dan tanda baca dirapikan. Kata yang mengandung angka (plat, kode unit) dan singkatan resmi
-- (GDAP, HSE, KM, dll.) tetap huruf besar. Hanya berlaku untuk isian baru/yang berubah; data lama tidak diubah.
-- Aturan yang sama ada di absen/index.html (rapikanTeks). Aman dijalankan ulang.

create or replace function app.rapikan_teks(p text)
returns text
language plpgsql
immutable
set search_path to ''
as $function$
declare
  s text; inti text; kecil text; hasil text := ''; m text[]; ks text[]; dp text[] := '{}'; it text[] := '{}'; bl text[] := '{}'; i int;
  v_kamus jsonb := '{"yg":"yang","dgn":"dengan","dg":"dengan","tdk":"tidak","tak":"tidak","gak":"tidak","ga":"tidak","gk":"tidak","nggak":"tidak",
    "sdh":"sudah","udh":"sudah","udah":"sudah","blm":"belum","krn":"karena","karna":"karena","utk":"untuk","untk":"untuk","dr":"dari","dri":"dari",
    "jln":"jalan","jl":"jalan","sy":"saya","sya":"saya","kmrn":"kemarin","bsk":"besok","skrg":"sekarang","skg":"sekarang","lg":"lagi","lgi":"lagi",
    "tp":"tapi","tpi":"tapi","jg":"juga","jga":"juga","bs":"bisa","bsa":"bisa","hrs":"harus","org":"orang","sm":"sama","ama":"sama","trs":"terus",
    "kalo":"kalau","klo":"kalau","kl":"kalau","bgt":"banget","aja":"saja","aj":"saja","sj":"saja","dpn":"depan","blkg":"belakang","sblm":"sebelum",
    "stlh":"setelah","sdg":"sedang","lsg":"langsung","lgsg":"langsung","mnt":"menit","jam2":"jam-jam","antr":"antar","anter":"antar","jemputt":"jemput",
    "bocorr":"bocor","macett":"macet","kesiangn":"kesiangan","nunggu":"menunggu","tunggu2":"menunggu","pck":"pick","pickup":"pick up","otw":"menuju",
    "trus":"terus","dlm":"dalam","pd":"pada","kpd":"kepada","spy":"supaya","dll":"dan lain-lain","dsb":"dan sebagainya","tgl":"tanggal","dijalan":"di jalan","dilokasi":"di lokasi","dirig":"di rig","dimess":"di mess","disite":"di site","pake":"pakai","pakek":"pakai","nyampe":"sampai","nyampai":"sampai","smpe":"sampai","smpai":"sampai"}'::jsonb;
  v_besar text[] := array['JMM','CV','PT','GDAP','MMP','EPI','RSK','BUKK','HSE','MEDCO','KM','LV','HV','BBM','SPBU','WIB','HP','GPS','DIR','P2H',
    'SPK','PO','SO','BAST','STNK','SIM','KTP','ATK','APD','ID','OK','RS','PLN','TBM','AC','SUV','DC','CCF','QHSE','K3','PIC','TL','SPV','GM','ATM'];
begin
  if p is null then return null; end if;
  s := regexp_replace(btrim(p), '\s+', ' ', 'g');
  if s = '' then return null; end if;
  s := regexp_replace(s, '\s+([,.!?;:])', '\1', 'g');          -- tidak ada spasi sebelum tanda baca
  s := regexp_replace(s, '([!?])\1+', '\1', 'g');               -- !!! jadi !
  s := regexp_replace(s, ',{2,}', ',', 'g');
  s := regexp_replace(s, '([,;!?])([[:alpha:]])', '\1 \2', 'g'); -- spasi sesudah tanda baca
  s := regexp_replace(s, '([[:alpha:]]{2,})\.([[:alpha:]]{2,})', '\1. \2', 'g');

  ks := string_to_array(s, ' ');
  for i in 1..coalesce(array_length(ks, 1), 0) loop
    m := regexp_match(ks[i], '^([^[:alnum:]]*)(.*?)([^[:alnum:]]*)$');
    dp := dp || m[1]; it := it || m[2]; bl := bl || m[3];
  end loop;
  for i in 1..coalesce(array_length(it, 1), 0) loop
    inti := it[i]; kecil := lower(inti);
    if v_kamus ? kecil then inti := v_kamus->>kecil;
    elsif inti ~ '\d' then inti := upper(inti);
    elsif upper(inti) = any(v_besar) then inti := upper(inti);
    -- huruf plat yang terpisah dari angkanya (mis. "bg 1521 xl")
    elsif (inti ~ '^[[:alpha:]]{1,2}$' and i < array_length(it, 1) and it[i + 1] ~ '^\d{3,4}$')
       or (inti ~ '^[[:alpha:]]{1,3}$' and i > 2 and it[i - 1] ~ '^\d{3,4}$' and it[i - 2] ~ '^[[:alpha:]]{1,2}$' and upper(it[i - 2]) <> 'KM') then inti := upper(inti);
    else inti := kecil;
    end if;
    hasil := hasil || case when hasil = '' then '' else ' ' end || dp[i] || inti || bl[i];
  end loop;

  -- huruf kapital hanya di awal teks dan di awal kalimat sesudah . ! ?
  declare c text; naik boolean := true; keluar text := '';
  begin
    for i in 1..length(hasil) loop
      c := substr(hasil, i, 1);
      if naik and c ~ '[[:alpha:]]' then c := upper(c); naik := false;
      elsif c ~ '[.!?]' then naik := true;
      elsif c ~ '[[:alnum:]]' then naik := false;
      end if;
      keluar := keluar || c;
    end loop;
    hasil := keluar;
  end;
  return hasil;
end $function$;

create or replace function app.absensi_rapikan()
returns trigger
language plpgsql
set search_path to ''
as $function$
begin
  if tg_op = 'INSERT' or new.keperluan is distinct from old.keperluan then new.keperluan := app.rapikan_teks(new.keperluan); end if;
  if tg_op = 'INSERT' or new.telat_alasan is distinct from old.telat_alasan then new.telat_alasan := app.rapikan_teks(new.telat_alasan); end if;
  if tg_op = 'INSERT' or new.masuk_alasan is distinct from old.masuk_alasan then new.masuk_alasan := app.rapikan_teks(new.masuk_alasan); end if;
  if tg_op = 'INSERT' or new.pulang_alasan is distinct from old.pulang_alasan then new.pulang_alasan := app.rapikan_teks(new.pulang_alasan); end if;
  if tg_op = 'INSERT' or new.lembur_tugas is distinct from old.lembur_tugas then new.lembur_tugas := app.rapikan_teks(new.lembur_tugas); end if;
  return new;
end $function$;

drop trigger if exists absensi_rapikan on public.absensi;
create trigger absensi_rapikan before insert or update of keperluan, telat_alasan, masuk_alasan, pulang_alasan, lembur_tugas
  on public.absensi for each row execute function app.absensi_rapikan();

insert into app.migrasi(nama) values ('20270125000000_rapikan_teks_driver.sql') on conflict do nothing;
