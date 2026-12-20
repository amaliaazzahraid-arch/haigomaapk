# HAI GOMA PWA — Setup & Deployment

## Paket ini
- `index.html` — aplikasi pasien, terapis, dan admin dalam satu frontend responsif.
- `manifest.webmanifest`, `sw.js`, `icon.svg` — instalasi PWA dan cache offline dasar.
- `supabase_schema.sql` — tabel, trigger profil, RLS, dan fungsi atomic claim booking.

## 1. Buat project Supabase
1. Buat project di https://supabase.com/.
2. Buka **Project Settings → API** dan salin Project URL serta anon/publishable key.
3. Buka `index.html`, cari `SUPABASE_URL` dan `SUPABASE_ANON_KEY`, lalu isi nilainya.
4. Jangan pernah memakai `service_role` key di frontend atau GitHub.

## 2. Aktifkan Phone Auth
1. Di Supabase **Authentication → Providers → Phone**, aktifkan Phone provider.
2. Untuk produksi, gunakan verifikasi OTP via SMS atau provider yang didukung Supabase. Jika OTP diaktifkan, proses pendaftaran akan meminta verifikasi sesuai pengaturan Auth.
3. Supabase Phone Auth tidak otomatis mengirim OTP WhatsApp. Integrasi WhatsApp OTP memerlukan penyedia/API terpisah.
4. Jika ingin uji awal tanpa OTP, Supabase menyediakan pengaturan phone confirmation; pahami bahwa nomor belum terbukti dimiliki pengguna. Jangan gunakan konfigurasi tanpa verifikasi untuk peluncuran publik.

## 3. Jalankan SQL
1. Buka **SQL Editor** di Supabase.
2. Jalankan seluruh isi `supabase_schema.sql`.
3. Daftarkan akun admin seperti pengguna biasa (boleh daftar sebagai pasien).
4. Promosikan akun tersebut lewat SQL Editor, ganti nomor dengan nomor E.164 yang tersimpan:
   ```sql
   update public.profiles set role='admin' where phone='+6281234567890';
   ```
   Role admin jangan diberikan melalui form publik.

## 4. Deploy melalui GitHub + Cloudflare Pages
1. Buat repository GitHub baru, misalnya `haigoma-pwa`.
2. Upload semua file dalam folder ini ke root repository.
3. Cloudflare Dashboard → **Workers & Pages → Create → Pages → Connect to Git**.
4. Pilih repository. Framework preset: **None**; Build command kosong; Build output directory `/` (root).
5. Deploy. Pastikan URL menggunakan HTTPS.
6. Setelah deploy, buka URL dari Chrome Android atau Safari iPhone. Pilih **Add to Home Screen / Install app**.

## 5. Cara kerja order
- Pasien membuat booking dengan domisili, alamat, jadwal, treatment, dan gender terapis.
- RLS hanya memperlihatkan booking pending kepada terapis yang telah disetujui, sedang tersedia, gender cocok, dan kota tercakup.
- `claim_booking()` mengunci penugasan secara atomik di database. Jika dua terapis menekan tombol hampir bersamaan, hanya satu yang akan berhasil.
- Admin menyelesaikan pesanan melalui RPC `admin_complete_booking` pada versi produksi. Fungsi ini menaikkan stamp dalam transaksi yang sama.

## Catatan penting sebelum go-live
- Frontend starter ini menggunakan Supabase Auth phone/password dan database terproteksi RLS. Uji seluruh kebijakan RLS di project staging sebelum menerima data pelanggan.
- Tombol selesai pada dashboard perlu diarahkan ke RPC `admin_complete_booking` untuk menambah stamp secara aman. Jangan mengizinkan client mengubah `stamps` langsung.
- Notifikasi realtime dalam aplikasi bekerja ketika aplikasi sedang terbuka/terhubung. Push notification saat aplikasi tertutup memerlukan Web Push VAPID + server-side sender (Supabase Edge Function) dan penyimpanan subscription; service worker sudah menyiapkan handler `push`.
- Pemetaan kota, gender, kualifikasi, jadwal, zona layanan, biaya transport, promo, pembatalan, dan refund perlu disesuaikan SOP operasional HAI GOMA.
- Nominal treatment di `index.html` adalah daftar awal dari prototype dan wajib dikonfirmasi oleh admin HAI GOMA sebelum digunakan secara komersial.
- Gunakan kebijakan privasi, syarat layanan, persetujuan pemrosesan lokasi, rate limiting/CAPTCHA, backup, monitoring, dan prosedur pemulihan akun sebelum launch.

## 6. Login terapis & pemulihan password
- Login pasien dan login terapis dipisahkan pada layar masuk. Akun terapis hanya dapat masuk dari tautan **Masuk sebagai terapis** dan akun pasien tidak dapat menggunakan portal terapis.
- Pada layar lupa password, pemohon mengisi nomor WhatsApp. Sistem membuat kode acak 6 digit yang berlaku 5 menit; kode hanya tampil pada dashboard admin → **Kode Reset Password**.
- Admin mencocokkan nama dan nomor WA, lalu memberikan kode melalui WhatsApp. Kode hanya dapat digunakan sekali.
- Di `index.html`, ganti `GANTI_DENGAN_NOMOR_WA_ADMIN` dengan nomor WhatsApp admin format internasional tanpa tanda `+`.
- Jalankan ulang seluruh SQL schema yang sudah diperbarui di project Supabase (untuk project yang sudah memiliki tabel lama, jalankan migrasi tambahan yang sesuai atau reset schema pada project uji). Fungsi recovery mengubah password Supabase Auth di sisi database; uji dulu pada project staging.
