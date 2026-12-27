# Catatan kerja: Dashboard CV. Jawara Mata Merah (JMM)

Baca ini dulu di setiap sesi baru. Repo ini PUBLIK: jangan menulis password, PIN,
token, email akun, nomor HP, atau data pribadi driver di repo (termasuk file ini).

## Cara berkomunikasi
- Semua balasan, teks UI, pesan commit, dan isi PR dalam Bahasa Indonesia, singkat dan jelas.
- Pemilik bukan programmer: jelaskan hasil, bukan detail teknis. Beri link (PR, halaman, Supabase).

## Aturan wajib
- Jangan menghapus atau mengubah data asli (baris tabel, akun, foto) sebelum pemilik bilang "ya".
  Tunjukkan dulu apa yang akan berubah.
- Jangan mengubah atau menyembunyikan menu/fitur yang ada tanpa ditanya dulu.
- Jangan pernah meminta atau menerima password, PIN driver/dispatcher, atau kunci API di chat.
  Password diisi pemilik sendiri; kunci API diisi lewat form aman atau secret Supabase.
- Preview dan produksi memakai SATU database: semua SQL harus aman dijalankan ulang
  (`if not exists`, `create or replace`, `on conflict do nothing`) dan tidak merusak data.
- Jangan memasukkan shift/hari kerja yang tidak benar-benar dikerjakan ke timesheet, Rekap Harian,
  atau invoice. Timesheet adalah dasar tagihan ke client.

## Struktur
- `index.html` - dashboard admin (satu file besar: lapisan data `API`, tabel `TBL`, menu `MENUS`, render per menu).
- `absen/` - aplikasi absen driver di HP (login No. HP + PIN, GPS, foto).
- `pengeluaran/` - aplikasi dispatcher untuk pengeluaran lapangan dan saldo.
- `checklist/` - checklist harian admin driver (login akun dashboard; centangan di `checklist_centang`, tugas tambahan per akun di
  `checklist_tugas`; riwayat dengan filter periode (termasuk Kustom) & akun, export PDF/Excel format tabel dashboard, tombol 🗑 di riwayat untuk membatalkan centang milik sendiri; creator/manager melihat semua akun; reset harian/mingguan/bulanan per periode; bagian Akhir bulan selalu terlihat tapi tertutup, dihitung di kemajuan hanya tgl 25-5).
- `monitor/` - halaman link cepat "Monitor": Ceklis (`/checklist/`), Absensi Driver (`/absen/`), Pengeluaran Lapangan (`/pengeluaran/`), Papan Penugasan (`/#menu=papan`; menu Tagihan dihapus), Dashboard JMM (`/`). Dashboard membuka menu dari `#menu=<tab>` setelah login (`MENU_TUJU`).
- `supabase/migrations/*.sql` - perubahan database, berurutan menurut nama file.
- `supabase/functions/*` - Edge Function: `kirim-slip`, `akun-driver`, `akun-dispatcher`, `pindah-akun`
  (fungsi `backup-data` aktif di Supabase tapi sumbernya belum ada di repo).
- Situs (isi sama, keduanya otomatis tayang dari branch `main`):
  - GitHub Pages: https://jawaramatamerah.github.io/
  - Cloudflare Pages, project `jmm-dashboard`: https://jmm-dashboard.pages.dev/
    (`/absen/`, `/pengeluaran/`). Header Cloudflare diatur di `_headers`.
    Pengaturan: dash.cloudflare.com, menu Compute, Workers & Pages, jmm-dashboard.

## Supabase
- Project ref: `vszschqmkpxezoyyrqio`.
- Di sesi cloud Claude, token Supabase tersimpan di environment sebagai network secret untuk
  `api.supabase.com` (disisipkan proxy). Jangan menulis token asli; pakai token palsu bila CLI memintanya:
  isi `SUPABASE_ACCESS_TOKEN` dengan `sbp_` diikuti 40 angka nol (token palsu; proxy menggantinya dengan yang asli).
- Menjalankan SQL langsung: POST `https://api.supabase.com/v1/projects/vszschqmkpxezoyyrqio/database/query`
  dengan body `{"query": "..."}`. Hasil yang panjang: bungkus dengan `json_agg` atau ambil per potongan (`substr`).
- Uji di produksi tanpa efek: `do $$ ... raise exception 'HASIL %', <json>; $$` (transaksi dibatalkan).
- Pasang Edge Function: `npx -y supabase@latest functions deploy <nama> --project-ref vszschqmkpxezoyyrqio --no-verify-jwt --use-api --yes`.
  Semua fungsi memakai verify_jwt mati dan memeriksa pemanggil sendiri lewat RPC `app_me`.
- Workflow `.github/workflows/supabase.yml` berjalan saat push ke `main` atau `claude/**`:
  menjalankan file SQL yang belum tercatat di `app.migrasi`, lalu memasang semua Edge Function di repo.
  Saat ini secret GitHub `SUPABASE_DB_URL` belum diisi, jadi SQL TIDAK dijalankan otomatis:
  jalankan sendiri lewat API di atas, lalu catat di akhir file SQL-nya
  `insert into app.migrasi(nama) values ('<nama file lengkap dengan .sql>') on conflict do nothing;`
  (workflow mencocokkan nama file lengkap dengan `.sql`; catatan lama sejak 20261214 ditulis tanpa `.sql`).
- Menghapus fungsi dari repo tidak menghapusnya di Supabase; hapus juga dengan `functions delete`.
- Perubahan yang hanya di database/Edge Function langsung berlaku tanpa merge; perubahan `index.html`,
  `absen/`, `pengeluaran/` baru tampil setelah PR di-merge ke `main`.

## Akses dan peran
- Peran `profiles.role`: creator, manager, admin, staff. Creator memegang semua menu.
- Menu yang terlihat: `app.my_tabs()`; untuk peran selain creator, kolom `profiles.akses` (text[]) dipakai
  bila diisi, kalau kosong semua menu yang bisa diberikan (`app.assignable_tabs()`).
- `can_tab(k)` dipakai RLS. Hak hapus: `profiles.boleh_hapus` ('Ya'/'Tidak'/null).
- Menu gabungan (`MENU_GABUNG` di index.html): Rekap BAST tampil sebagai tab di halaman Master Unit (sidebar hanya induknya;
  akun tanpa akses Master Unit tetap melihat BAST sendiri).
- Grup sidebar "Daily Checker" (di atas Operasional): CCF Medco, Absensi Driver, Papan Penugasan, Driver Spare, Timesheet.
- Driver Spare (`spare`, `renderSpare`): hanya tampilan, otomatis berisi driver berstatus OFF di Driver Master (tanpa client UJI COBA, tanpa nama yang sedang ON di client lain); urutan: siap (SIMPER berlaku) dulu, yang > 30 hari tidak kerja/belum pernah kerja di bawah; filter client: dropdown (Semua / per client / Kustom centang beberapa); ikut akses Driver Master.
- Grup Operasional: Rekap Harian, Rekap Gaji, Slip, Matrix Roster.
- Service Order (`so`, tabel `service_order`): menu sendiri di Administrasi, di bawah Purchase Order; SO untuk Vendor bisa dicetak (`poPdfDoc` + `SO_OPT`). Ikut akses Purchase Order: `app.my_tabs()` menambahkan 'so' bila akun punya 'po' (tidak ada centang terpisah).
- Menu turunan di klien: 'rekaplaba' butuh invoice+pengeluaran+slip; 'papan' butuh dailyLogs+units+drivers.
- Pindah akun (`pindah-akun`): aturan di `RULES` dan pengecualian per akun di `BLOCK`.

## Logika penting
- Alur data (sejak 12 Des 2026): CCF hanya mengisi Matrix Roster (status ON/OFF dan hari roster, dihitung di
  dashboard `rosterFromCcf_`; tidak mengisi kolom kendaraan driver). `app.sync_daily` (CCF -> Rekap Harian) tidak aktif.
  Absensi driver mengisi Rekap Harian lewat trigger `absensi_ke_rekap` mulai `app.tgl_absensi_utama()` (= `TGL_ABSENSI_UTAMA`
  di index.html); papan penugasan, timesheet, dan slip (`app.sync_slip`) membaca Rekap Harian.
- Papan Penugasan per client menampilkan baris Rekap Harian milik client itu + baris client lain yang membawa unit aktif client itu (`ppRowsOn`); baris dengan unit milik client lain tidak tampil di papan client asalnya.
- Absen: driver memilih plat sendiri dari Master Unit (tidak terisi otomatis, `app.plat_pilih_sendiri`); pilihan plat hanya unit client driver (`app.plat_grup`:
  Devi Mandiri+RSK+Bukaka satu grup, GDAP+MMP satu grup, client lain sendiri-sendiri); unit yang masih
  dipakai driver lain (belum pulang, < 20 jam) ditolak; lembur ditolak bila unit dibawa driver lain di jam itu.
  Shift ke-2 di tanggal yang sama < jam kerja (12 jam) tidak dihitung shift (`dobel_lembur`); driver bisa mengajukan lembur.
  Kecuali pulang sudah sampai jam akhir shift (Siang 18.00, Malam 06.00 besok): tetap dihitung 1 shift walau < 12 jam.
  Telat (`absen_masuk`): bila driver sebelumnya baru pulang dari unit yang sama lewat jam mulai shift, telat dihitung dari jam serah terima itu.
- Pengajuan lembur: driver hanya mengisi alasan/tugas; jam lembur otomatis (`app.lembur_otomatis`): shift ke-2 = masuk s/d pulang,
  selain itu = batas jam kerja (mulai shift + 12 jam) s/d pulang, minimal `lembur_min_menit`.
- Lembur wajib didukung absen (`app.lembur_cek_absen`, trigger `lembur_wajib_absen` di tabel `lembur`): mulai `app.tgl_absensi_utama()`,
  baris lembur manual (form/rekap/input admin, sumber selain 'Absensi') hanya diterima bila jamnya di dalam jendela `app.lembur_otomatis`
  absen driver itu (toleransi 10 menit). Tidak absen pulang, lembur di jam shift/call out, atau lewat jam pulang = ditolak.
  Daftar lembur manual lama yang tidak didukung: RPC `lembur_tidak_didukung(ym)`.
- Tab "Kejanggalan" di menu Absensi Driver (`abJanggalHtml`): per bulan, tidak absen pulang (>14 jam), unit bentrok, absen < 1 jam,
  telat >= 30 menit, KM mundur / > 800 km, absen diisi admin, lembur manual tidak didukung absen.
- Keperluan trip (`absensi.keperluan`, `absen_masuk(p_keperluan)`): wajib di absen masuk (min. 5 huruf), aturan sama dengan alasan telat.
- Alasan telat (`absensi.telat_alasan`): aplikasi absen mewajibkan alasan bila perkiraan telat > toleransi lokasi; `absen_masuk(p_alasan_telat)` menolak
  telat tanpa alasan bila aplikasi mengirim parameter itu (string kosong) dan absen tidak offline. Tampil di Harian, laporan WA, dan Kejanggalan.
- Tulisan driver dirapikan otomatis (`app.rapikan_teks`, trigger `absensi_rapikan`; sama dengan `rapikanTeks` di absen/index.html, harus sama):
  keperluan, telat_alasan, masuk/pulang_alasan, lembur_tugas. Kapital hanya awal kalimat, kamus singkatan (yg->yang), plat/kode & singkatan resmi huruf besar.
- Teguran telat di aplikasi absen (`teguranTelat`): jumlah telat sejak `app.telat_mulai()` (26 Des 2026, `absen_status.telat_jumlah`):
  3x SP 1, 6x SP 2, 9x SP 3 dan PHK. Tampil di layar utama, kotak alasan telat, dan layar sukses.
- `absen_status` dibuat ulang beberapa kali: SELALU ambil definisi terbaru dari database sebelum mengubahnya (jangan dari file lama).
- Aplikasi absen: lewat 13 jam sejak masuk tanpa absen pulang = peringatan merah; riwayat menandai "tidak absen pulang".
- Bukaka dan RSK (`app.client_malam_dobel_lembur`, `app.lembur_malam_dobel`): shift Malam yang jadi shift ke-2 di hari yang sama otomatis dicatat lembur Menunggu (masuk s/d pulang);
  RSK tetap client tanpa lembur untuk kasus lain
  oleh trigger `absensi_dobel_lembur`, tugas "... (otomatis)"; driver mengisi alasannya lewat Ajukan lembur.
- Client tanpa lembur (`app.client_tanpa_lembur`): PT. Devi Mandiri dan PT. Rekayasa Sarana Konstruksi (RSK). Tidak bisa
  mengajukan lembur; shift ke-2 < 12 jam tetap dihitung 1 shift. Keduanya tidak punya shift malam (`app.client_tanpa_malam`):
  absen shift Malam di Devi Mandiri / RSK tidak dihitung shift (ditandai `dobel_lembur`).
- Roster dari absensi (sejak 26 Des 2026 SEMUA driver dengan akun absen aktif: `app.roster_uji()`; dashboard mengisi `ROSTER_ABSEN_IDS`
  dari RPC `roster_absen_ids`): hari ke-1 = absen pertama setelah OFF, naik per hari kalender; 3+ hari tanpa absen = OFF, belum pernah absen = OFF;
  hari roster semua driver mulai ulang hari ke-1 pada 1 Jan 2027 (`app.roster_mulai()` = `ROSTER_MULAI` di index.html) (`app.roster_hari_absen`, `app.roster_absen_sync`, trigger
  `absensi_roster`, cron `roster-absensi` 00.20 WIB). CCF tidak mengubah roster driver ini. Laporan WA absen menampilkan
  "Roster x/20" (20 = ROSTER_ON_DAYS).
- Slip gaji (`app.sync_slip`): satu slip per driver per bulan di client asal; hari spare di client lain
  digabung. Shift Malam dihitung sebagai Call Out. Slip yang diubah manual atau sudah terkirim tidak ditimpa.
- Komponen slip: Gaji Hari, Reguler Shift, Call Out, Overtime, Uang Makan (`um_qty`, `um_nom`), Gaji Dispatcher (`dsp_qty`, `dsp_nom`), potongan.
  Perhitungan ada di `hitungSlip_` (index.html) dan di `kirim-slip` (harus sama).
- Gaji Dispatcher: `app.sync_slip_dispatcher` (dipanggil di akhir `app.sync_slip`) = hari hadir absen dispatcher x `settings.TARIF_DISPATCHER` (350.000),
  di slip orang itu bulan itu (client mana pun), atau slip baru posisi Dispatcher. Slip terkirim tidak diubah.
  Nama di `dispatcher_akun`: Gaji Hari & Call Out = 0, hari dari Rekap Harian + absen dispatcher (siang+malam satu tanggal = 1 hari) masuk Gaji Dispatcher.
- Absensi: tabel `absensi`, akun di `driver_akun`, lokasi di `lokasi_absen` (lat/lng, radius_m).
  Jarak dan tanda "di luar lokasi" dihitung saat absen.
- Menu Penawaran tampil dengan nama "Quotation" (kunci tetap `penawaran`). Form memakai tabel "Item Quotation" (#pnItemBox, + Tambah baris)
  yang menulis ke kolom `rincian`; isian qty/satuan/harga/nilai disembunyikan. Penawaran beberapa item: kolom `rincian` (satu baris = Uraian | Qty | Satuan | Harga | Total opsional, mis. 2 unit x 4 bulan), `pnItems_`; nilai = total item; PDF menampilkan semua baris + TOTAL.
- Absen dispatcher (tidak masuk Rekap Harian/timesheet/invoice; dipakai untuk Gaji Dispatcher di slip): tabel `absensi_dispatcher`, RPC `pl_absen_masuk`/`pl_absen_pulang`,
  info di `pl_status().absen` (`app.pl_absen_info`); selfie di bucket `pengeluaran-foto` folder dispatcher. Lokasi dari lokasi absen client dispatcher.
  Kerja fleksibel: tanpa telat, alasan telat, teguran, atau SP (`pl_absen_masuk` selalu telat 0). Dashboard: tab "Dispatcher" di Absensi Driver (`abDispatcherHtml`).
- Pengeluaran lapangan dispatcher: `pengeluaran_lapangan` (Menunggu/Disetujui/Ditolak), saldo di
  `pengeluaran_saldo`; disetujui admin di dashboard menjadi baris `pengeluaran`.
  Top up saldo tidak bisa dihapus dispatcher (`pl_saldo_hapus` selalu menolak); admin dengan hak hapus Pengeluaran menghapusnya di Akun dispatcher.
  Pindah saldo antar dispatcher: tombol "Pindah saldo" di Akun dispatcher (hak hapus Pengeluaran), RPC `pl_saldo_pindah`;
  dua baris berpasangan (`pindah_id`): minus di pengirim, plus di penerima; bukan pengeluaran. Hapus salah satu = batalkan keduanya.

## Alur kerja Git
- Kerjakan di branch kerja sesi, push, lalu buat PR ke `main`; pemilik yang merge.
- Setiap pesan commit di branch kerja diawali `[CF-Pages-Skip]` supaya Cloudflare Pages tidak membuat preview dan
  tidak berkomentar di PR (notifikasi terlalu banyak). Merge ke `main` tetap pakai "Create a merge commit"
  (bukan squash), karena pesan merge tidak memuat kode itu sehingga produksi tetap dipasang.
- Sebelum membangun ulang branch dari `origin/main`, cek dulu apakah PR sebelumnya sudah di-merge;
  kalau belum, jangan buang commit-nya.
- Cek sintaks sebelum commit: ambil isi `<script>` dari HTML lalu `node --check`; untuk Edge Function
  bundel dengan esbuild.
