# ZaveDown

Aplikasi Android **downloader serbaguna**. Tempel satu link, ZaveDown ambil
videonya (tanpa watermark kalau platform mengizinkan) lalu unduh ke HP.

Bukan website — ini aplikasi Android native (Flutter/Dart).

**Resolusi jalan di HP.** Nggak ada server Zavedya di tengah: aplikasi memanggil
langsung sumber scrape-nya (API scrape untuk TikTok/IG/X/Facebook, InnerTube +
Invidious untuk YouTube), lalu mengunduh URL media mentahnya. Tanpa API key,
tanpa login. Tiap platform punya beberapa jalur cadangan.

**Update tidak nyangkut lagi.** Pembanding versi memakai `versionName` (bukan
cuma `versionCode`), karena `--split-per-abi` memberi tiap APK kode sendiri
(base + offset ABI). Ada juga cache-buster + fallback ke GitHub Releases API,
jadi manifes basi tidak lagi bikin app bilang "sudah versi terbaru".

## Tampilan

UI neo-brutalist — sudut tajam, border hitam 2px, hard offset shadow, accent
merah `#F02719`, font Anton + DM Mono + Nunito. Ada mode terang & gelap.

Beranda berbentuk landing page: hero + status "System Status: Active", kartu
input link, marquee daftar platform, section **How to Use** (4 langkah bergambar
doodle), grid fitur, kartu Tentang, dan footer.

Animasi: logo beranimasi (panah naik-turun), headline muncul kata per kata,
angka statistik menghitung naik, tombol & kartu "tekan ke dalam shadow",
pergantian halaman fade + naik, loader kotak-berputar, pulsing dot, marquee
berjalan, chip "ada link di clipboard" yang muncul sendiri saat app dibuka lagi.

Logo: monogram **ZD** bersambung (angular, huruf Z dan D menyatu) dengan palet
biru — dipakai sebagai ikon launcher (legacy + adaptive Android 8+, backing
putih) sekaligus logo in-app, jadi ikon dan header pakai mark yang sama.
Digenerate oleh `tool/gen_icon.py`.

## Fitur

- **Cari di dalam app** — ketik kata kunci, pilih tab Video / Foto / Audio.
  TikTok dicari **tanpa WebView**: hasil dari tikwm + tautan mesin pencari yang
  dilengkapi judul/cover lewat oEmbed, jadi ketuk hasil → langsung unduh, tidak
  pernah dilempar ke web TikTok yang menyuruh install app. Video lain dari
  YouTube (Invidious) dan Pinterest (pin video), audio dari Audius + YouTube,
  foto dari Pinterest, Wikimedia Commons, dan Openverse (lisensi ikut
  ditampilkan). Instagram & Facebook belum punya pencarian tanpa login —
  link-nya tetap didukung.
- **Simpan ke folder publik** — hasil unduhan masuk
  `/storage/emulated/0/Download/ZaveDown`, bukan `Android/data/...`, jadi
  kelihatan di pengelola file dan tidak hilang walau app di-uninstall. Isinya
  dipisah otomatis per jenis: `image/` (JPG/PNG/WEBP), `video/` (MP4/MKV),
  `audio/` (MP3/M4A), dan `files/` (ZIP dan sisanya). Izin "akses semua file"
  diminta sekali (tombolnya juga ada di Pengaturan), dan kalau ditolak app
  tetap menyimpan di folder privat dengan struktur yang sama.
- **Video player lengkap** — kotak preview otomatis mengikuti rasio videonya
  (9:16 portrait, 16:9 landscape, 1:1), play/pause (tap video atau tombol),
  geser timeline, maju/mundur 10 detik, slider volume + mute, dan mode isi
  layar.
- **Postingan slide** — semua foto disimpan sebagai **ZIP** (plus `caption.txt`),
  atau dirender jadi **video MP4** di HP (MediaCodec, tanpa ffmpeg), durasi per
  foto diatur di Pengaturan.
- **TeraBox** — link share dibaca langsung (judul, daftar file, ukuran,
  thumbnail). TeraBox sekarang menolak unduhan anonim, jadi download butuh
  cookie akun (`ndus`) yang ditempel di Pengaturan; tanpa itu app menjelaskan
  alasannya alih-alih gagal diam-diam.
- **Status HD** — upload video di app, cek dulu preview-nya, pilih 1080p 60fps
  / 720p 60fps, lalu lihat angka persen render yang bergerak di bawah video.
  Render jalan di server ZaveDown sendiri (`zavedown.zavedya.id/statushd`,
  ffmpeg), dan tombol **Kirim kode ke bot** membuka chat WhatsApp dengan
  `.statushd <KODE>` sudah terisi — bot membalas videonya plus langkah biar
  status tidak kekompres.
- **Link media langsung** — URL `.mp4/.mp3/.jpg` dari host apa pun tetap bisa
  diunduh.
- **Preview lengkap** — begitu link berhasil, tampil cover / video (tap to
  play), slideshow foto yang bisa di-slide, caption + tombol *Salin Caption*,
  kartu author (foto profil + username — termasuk **foto profil Instagram**
  lewat embed / web profile info), statistik (Views / Likes / Comments /
  Shares), dan **komentar teratas** beserta foto profil & jumlah like
  (Instagram ikut, dari embed + endpoint komentar publik).
- **Pilih format & kualitas** — Video HD tanpa watermark, Video Standard
  (watermarked), atau Audio MP3. Pilih salah satu, tekan Download. Kualitas
  awal mengikuti setelan **Kualitas default** (Otomatis / Terbaik / HD / SD /
  Audio), semua URL unduhan bisa **disalin sekaligus**, dan tiap opsi punya
  pintasan **Buka di browser**.
- **Download priority** — Low / Medium / High.
- **Schedule download** — jadwalkan unduhan pada jam tertentu.
- **Antrian unduhan** — semua unduhan (satu link, pilih kualitas, atau batch)
  masuk ke satu antrian; progres, jeda/lanjut, batal, ulangi, buka/bagikan
  dari layar Unduhan. Ringkasan menunjukkan jumlah antri/selesai/gagal dan
  perkiraan ukuran, task yang masih antri bisa **digeser urutannya**, dan
  tombol **Ulangi gagal** / **Hapus gagal** membersihkan banyak task sekaligus.
  Antrian yang belum mulai, jadwal, dan status jeda tersimpan, jadi tidak
  hilang saat app ditutup. Unduhan yang terputus melanjutkan dari byte
  terakhir (`.part` + `Range`), bukan mengulang dari nol.
- **Batch / multi-link** — tempel banyak link sekaligus (satu per baris),
  ZaveDown selesaikan semuanya lalu masukkan ke antrian otomatis (kualitas
  terbaik non-watermark). Link dobel dan link yang sudah pernah diunduh
  dilewati. Tombol **Tempel semua** mengambil setiap link dari clipboard dan
  langsung mengantrinya, kolom input menampilkan **platform yang terdeteksi**
  secara langsung, dan chip tautan terakhir bisa diulang sekali ketuk.
- **Galeri riwayat** — semua file yang tersimpan tampil sebagai grid thumbnail
  yang **dikelompokkan per tanggal** (Hari ini / Kemarin / tanggal); cari
  (judul / author / platform), filter Video / Foto / Audio / Favorit dan
  **platform**, urutkan terbaru / terlama / terbesar / nama, bintang favorit,
  **pilih semua** hasil filter, **ganti nama file**, **salin path**, pilih
  banyak file untuk dibagikan atau dihapus, buka folder, dan lompat ke
  postingan aslinya. Header menampilkan ringkasan jumlah & ukuran per jenis.
- **Kirim ke PC** — HP menyalakan server HTTP kecil di Wi-Fi yang sama; buka
  alamatnya di browser PC lalu klik file untuk mengunduh, tanpa kabel/cloud.
- **Perkakas** — ekstrak semua link dari teks panjang lalu antri sekaligus,
  bersihkan tautan dari parameter pelacak (`utm_*`, `fbclid`, `igshid`, `si`),
  estimasi ukuran dari durasi + bitrate, preview nama file yang aman, dan
  ringkasan galeri per platform. Semua jalan di HP.
- **Alat gambar** — **Kompres** (kualitas + sisi terpanjang), **Konversi**
  JPG↔PNG, **GIF** dari foto galeri (urutan pilih = frame, jeda diatur), dan
  **Slide Studio** yang merender foto jadi MP4 lewat encoder HP.
- **Pembersih galeri** — temukan file yang sudah hilang, salinan ganda
  (ukuran + nama sama), dan file besar; hapus sekaligus dengan ringkasan
  ukuran yang bisa dibebaskan.
- **Ganti nama massal** — pola `{n}`, `{n:3}`, `{name}`, `{date}`, `{ext}`
  dengan pratinjau sebelum dijalankan; ekstensi asli dijaga.
- **Backup** — setelan, kata kunci pencarian, dan bintang favorit diekspor
  sebagai JSON ke clipboard, lalu bisa dipulihkan di HP lain.
- **Galeri** — mode daftar (bukan cuma grid), filter **file hilang**, favorit
  massal untuk file terpilih, bagikan daftar galeri sebagai teks, dan resolusi
  foto tampil di detail.
- **Antrian** — filter Semua/Aktif/Selesai/Gagal, perkiraan sisa waktu (ETA),
  batalkan semua yang masih antri, dan hitung mundur untuk task terjadwal.
- **Beranda** — banner progres unduhan aktif, kartu statistik galeri +
  pintasan folder, grid 7 alat, dan tombol bersihkan kolom link.
- **Hasil** — salin judul dan bagikan link sumber langsung dari layar hasil.
- **Pengaturan** — reset semua preferensi ke default dan hapus riwayat
  pencarian terpisah dari riwayat link.
- **Pengaturan unduhan** — deteksi link clipboard bisa dimatikan, kualitas
  awal dipilih, dan unduhan paralel 1–3 (default 1).
- **Cek sistem** — satu layar mengetes mirror, manifes update, pencarian
  Pinterest, Invidious, resolver scrape, izin penyimpanan dan DNS; laporannya
  bisa disalin untuk laporan bug.
- **Halaman "How to Use"** — 4 langkah bergambar (doodle tangan) + kartu fitur
  di beranda, plus marquee daftar platform.
- **Tentang** — info aplikasi + pembuat.
- **Notifikasi pengembangan** — popup maksimal sekali per 24 jam (bukan tiap
  app dibuka).
- **Chip clipboard** — begitu app dibuka lagi, link yang ada di clipboard
  langsung ditawarkan sebagai chip sekali-tap di atas kolom input.
- **Auto update** — cek versi baru saat dibuka (throttled), unduh + verifikasi
  SHA-256, lalu serahkan ke installer Android. Manual lewat Pengaturan >
  Periksa update.
- Mode terang & gelap (Sistem / Terang / Gelap di Pengaturan).

## Cara ambil link (engine)

Resolusi jalan **di HP**, langsung ke sumber scrape-nya — tidak lewat
`api.zavedya.id` dan tidak pakai API key:

- TikTok / Instagram / X / Facebook → API scrape `api.siputzx.my.id`
  (`/api/d/tiktok`, `/api/d/sssinstagram`, `/api/d/twitter`,
  `/api/d/facebook`), satu GET `?url=` per link.
- YouTube → InnerTube `ANDROID_VR` on-device (progressive MP4 + audio), lalu
  instance Invidious (`yt.chocolatemoo53.com`, stream di-proxy `?local=true`)
  sebagai cadangan.
- Pinterest → halaman pin publik (state React-nya memuat `videoUrls`).
- Instagram → mirror `zavedown.zavedya.id/ig/resolve` (halaman post versi
  crawler Googlebot + cache 10 menit; resolve kedua ~0,2 detik), lalu crawler
  yang sama di HP, lalu halaman embed. CDN yang menolak IP HP (403) otomatis
  diulang lewat `/stream` yang meneruskan Range.
- Reddit → `www.reddit.com/comments/<id>.json` (video v.redd.it, galeri, gambar).
- Dailymotion → metadata player publik (`qualities` MP4 progresif).

Tiap platform punya rantai cadangan; provider pertama yang berhasil menang, jadi
satu sumber down tidak bikin link gagal.

### Pencarian

YouTube, Pinterest, Audius, dan Openverse punya endpoint anonim yang bisa
dipanggil `http` langsung dari HP. TikTok tidak: API web-nya ditandatangani dan
tikwm dijaga challenge JavaScript Cloudflare, jadi klien non-browser selalu
kena 403 — di jaringan mana pun, bukan cuma IP server. Karena itu pencarian
TikTok memakai halaman tiktok.com di **WebView dalam app**
(`lib/screens/tiktok_browse_screen.dart`): hasil yang tampil adalah hasil asli
TikTok, dan klik pada video dicegat lalu diteruskan ke mesin unduh (bukan
dibuka di player TikTok).

| Platform | Status |
|---|---|
| TikTok, Instagram, X/Twitter, Facebook | langsung jalan (API scrape) |
| YouTube (video + audio) | langsung jalan (InnerTube, cadangan Invidious) |
| Pinterest | langsung jalan |
| Reddit | langsung jalan (post `.json` publik: video, galeri, gambar) |
| Dailymotion | sebagian — video dengan MP4 progresif; yang HLS saja ditolak dengan pesan jelas |

Situs lain yang dulu ditangani `downloader/aio` (vk, streamable, dll) **tidak
lagi didukung**: jalur itu butuh `yt-dlp` di server, dan aplikasi ini sekarang
tidak punya server di tengah.

Tambah jalur baru: buat class di `lib/services/providers/` yang implement
`DownloadProvider`, lalu daftarkan di `lib/services/engine.dart`. Tidak ada
bagian lain yang perlu diubah.

## Auto update

Halaman unduh utama ada di **https://zavedown.zavedya.id** (server sendiri,
`server/index.js`): versi terbaru, changelog, tombol APK per ABI, dan manifest
`latest.json` yang URL-nya sudah diarahkan ke server itu. APK-nya tetap
dipublikasikan di release GitHub (public) — server cuma mencerminkan manifest
dan menyajikan file (di-cache di disk) supaya unduhan dari Indonesia tidak lewat
CDN GitHub yang lambat.

Aplikasi membandingkan `versionCode` terpasang dengan manifest rilis, dicoba
berurutan: mirror sendiri dulu, lalu release GitHub kalau mirror mati:

```
https://zavedown.zavedya.id/latest.json
https://github.com/zavedyaid/zavedown/releases/latest/download/latest.json
```

Rilis sekarang dipecah **per ABI** (`--split-per-abi`), jadi HP cuma mengunduh
APK yang memuat native library miliknya — jauh lebih kecil dari APK penuh.
Manifest memuat URL + `sha256` + `versionCode` untuk tiap ABI:

```json
{
  "versionCode": 10500,
  "versionName": "1.5.0",
  "apkUrl": "…/zavedown.apk",
  "sha256": "…",
  "abis": {
    "arm64-v8a":   { "url": "…/zavedown-arm64-v8a.apk",   "sha256": "…", "versionCode": 12500 },
    "armeabi-v7a": { "url": "…/zavedown-armeabi-v7a.apk", "sha256": "…", "versionCode": 11500 },
    "x86_64":      { "url": "…/zavedown-x86_64.apk",      "sha256": "…", "versionCode": 14500 }
  }
}
```

`--split-per-abi` memberi tiap APK `versionCode = base + offset ABI` (arm64
+2000, x86_64 +4000). Karena itu app membandingkan **versionCode milik ABI-nya**
(`abis[<abi>].versionCode`), bukan angka di root manifest — kalau salah, app
mengira dirinya lebih baru dari rilis dan update-nya tidak pernah muncul.
`zavedown.apk` (nama tetap, varian arm64) tetap diterbitkan untuk klien lama
yang belum mengenal `abis`.

### Delta (update ±2 MB)

Tiap rilis juga menerbitkan `bsdiff` per ABI **untuk beberapa versi sebelumnya**
(maksimal enam rilis terakhir, dan CI memverifikasi tiap delta dengan
`bspatch` — delta yang tidak menghasilkan APK identik langsung dibuang). App
mengunduh delta yang `fromVersionCode`-nya sama dengan APK yang sedang
terpasang, menyusun ulang APK baru di HP (`lib/services/bs_patch.dart`, tanpa
native library), memverifikasi SHA-256, lalu memasangnya. Kalau tidak ada delta
yang cocok (versi terlalu lama) atau hasilnya beda, app otomatis unduh APK penuh.

```json
"abis": {
  "arm64-v8a": {
    "url": "…/zavedown-arm64-v8a.apk", "sha256": "…", "versionCode": 12806,
    "patches": [
      { "url": "…/zavedown-arm64-v8a.from-12805.bsdiff", "sha256": "…", "size": 2062080, "fromVersionCode": 12805 },
      { "url": "…/zavedown-arm64-v8a.from-12804.bsdiff", "sha256": "…", "size": 2187184, "fromVersionCode": 12804 }
    ]
  }
}
```

Entri `patch` (tunggal) tetap ikut ditulis untuk klien lama ≤ 1.8.5 — isinya
entri pertama dari `patches`.

Jumlah basis diatur lewat env `DELTA_BASES` di workflow (default 3).

APK diverifikasi SHA-256 sebelum diserahkan ke installer Android. Signing
release pakai keystore tetap (secret `KEYSTORE_BASE64`) — kalau keystore
berubah, update in-place gagal.

### Update wajib

Begitu cek update menemukan versi lebih baru, app memasang gate di seluruh
entry point unduhan: tombol Download di beranda dan di layar hasil berubah jadi
"Update dulu" dan tidak bisa ditekan sampai app-nya di-update. Alasannya:
scraper yang ketinggalan versi adalah sumber kegagalan download yang paling
sering, jadi lebih baik memaksa update daripada membiarkan unduhan gagal.

## Build

APK dibangun otomatis oleh GitHub Actions (`.github/workflows/build-apk.yml`):

- push ke `main` -> artifact `zavedown-apk`
- push tag `v*` -> GitHub Release berisi `zavedown.apk`, `latest.json`, dan
  `ZaveDown-<versi>.apk`

Build lokal:

```bash
flutter pub get
flutter build apk --release
# hasil: build/app/outputs/flutter-apk/app-release.apk
```

Untuk release lokal yang ter-sign, set env `ZAVEDOWN_KEYSTORE`,
`ZAVEDOWN_KEYSTORE_PASSWORD`, `ZAVEDOWN_KEY_ALIAS`, `ZAVEDOWN_KEY_PASSWORD`.

## Struktur

```
lib/
  core/            theme + widget neo-brutalist (NeoCard, NeoButton, ...)
                   anim.dart  animasi (loader, pulsing dot, marquee, enter-fade)
  models/          MediaResult, DownloadOption, MediaStats, MediaComment
  widgets/         howto.dart  section "How to Use" + kartu fitur
  services/
    engine.dart    rantai provider (satu sumber per platform + cadangan)
    platform.dart  deteksi platform dari URL
    downloader.dart simpan file + progress (+ cancel)
    download_manager.dart  antrian unduhan (satu slot, FIFO) + schedule
    history_store.dart     riwayat unduhan persisten (galeri)
    updater.dart           cek + unduh + verifikasi APK update
    providers/     scrape.dart (API scrape) + youtube/invidious + scraper platform
  screens/         home, result, queue (Unduhan), gallery (Galeri), settings,
                   update, about
assets/howto/      ilustrasi langkah (doodle tangan, di-generate)
assets/brand/      logo aplikasi (di-generate)
tool/              probe_api.dart (uji rantai provider di host),
                   probe.dart + probe_platforms.dart (uji scraper),
                   gen_howto.py, gen_icon.py
```

Regenerate aset: `python3 tool/gen_howto.py` (ilustrasi langkah),
`python3 tool/gen_icon.py` (ikon launcher + logo brand).
Uji provider tanpa emulator: `dart run tool/probe_api.dart` (rantai provider),
`dart run tool/probe.dart` (TikTok + Twitter/X),
`dart run tool/probe_platforms.dart` (YouTube, Facebook, Pinterest, Instagram).
