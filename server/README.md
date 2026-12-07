# zavedown-web — situs unduh + update mirror

Satu proses Node tanpa dependency (`node:http` + `fetch` bawaan Node 22) di
belakang nginx. Isinya:

| Route | Isi |
|---|---|
| `GET /` | halaman unduh: versi terbaru, changelog, tombol per ABI, ukuran delta |
| `GET /latest.json` | manifest rilis, URL ditulis ulang ke domain mirror ini |
| `GET /apk/<abi>` | APK penuh (`arm64-v8a`, `armeabi-v7a`, `x86_64`, atau `zavedown.apk`), di-stream |
| `GET /patch/<file>.bsdiff` | delta update, di-stream |
| `GET /healthz` | `{"ok":true,"version":"1.8.8"}` |
| `GET /statushd` | halaman Status HD (preview + progress render) |
| `POST /statushd/api/upload` | upload video mentah, body = file (≤90 MB), balas kode |
| `POST /statushd/api/render` | `{code, quality}` → antre render 1080p60/720p60 |
| `GET /statushd/api/status` | progress + hasil render |
| `GET /statushd/api/source` / `result` | stream video asli / hasil (Range) |
| `GET /pinterest/search?q=&kind=` | hasil pencarian Pinterest (`photo`/`video`) sebagai JSON kecil |
| `GET /lyricstyle/` | Studio Lirik (web): pilih lagu, tempel lirik, pilih gaya, render |
| `GET /lyricstyle/api/catalog` | katalog 3 engine: `kode` (90 varian + 40 tema + 8 fx), `sinema` (3 preset), `cepat` (36 gaya) |
| `GET /lyricstyle/api/styles` | katalog `cepat` versi lama (`palet × layout × efek`) |
| `POST /lyricstyle/api/audio` | upload audio, body = file (≤32 MB) → `{audio, duration}` |
| `POST /lyricstyle/api/youtube` | `{url}` → unduh audio + caption/lirik YouTube → `{audio,title,duration,lines}` |
| `POST /lyricstyle/api/transcribe` | `{audio,start,duration}` → lirik hasil faster-whisper `{lines}` |
| `POST /lyricstyle/api/render` | `{engine, variant, theme, fx, lines:[{t,text}], start, duration, quality, fps, audio}` → `{code}` (fps 30/60/120) |
| `GET /lyricstyle/api/status` / `result` | progres render (`progress` 0..1 dari jumlah frame) / MP4 hasil |
| `GET /lyricstyle/previews/<engine>/<variant>.jpg?theme=` | thumbnail still tiap variant/style |

IP per menit. Render paralel 4 worker (360p ±1× realtime, 720p ±3× realtime) dan
antrean global satu render sekaligus supaya 4 core tidak rebutan.

Pencarian Pinterest: halaman `pinterest.com/search/pins/` membawa seluruh hasil
di `__PWS_INITIAL_PROPS__` (~1,4 MB). Server memangkasnya jadi JSON ~2–8 KB
(cache 10 menit), karena di data seluler request 1,4 MB sering timeout dan
sebagian jaringan memblokir pinterest.com. Halaman yang terbaca tapi tidak punya
pin jenis itu dijawab `200 {count:0}` — **jangan** 502, karena Cloudflare
mengganti body 5xx dengan halaman error HTML dan app mengira Pinterest mati.

Status HD memakai spool yang sama dengan bot WhatsApp
(`/root/bot/data/statushd/<KODE>/`), jadi `.statushd <KODE>` di chat langsung
mengirim hasil render. Batas 90 MB karena Cloudflare menolak body >100 MB.

APK **tetap** dipublikasikan di release GitHub (public) — server ini hanya
mencerminkan `latest.json` dan menyajikan file-nya dari cache lokal, supaya
unduhan dari Indonesia tidak lewat CDN GitHub yang lambat. File pertama kali
diambil dari GitHub lalu disimpan di `CACHE_DIR`; permintaan berikutnya dilayani
dari disk (0,1 s untuk APK 20 MB).

## Deploy (host ini)

```bash
install -m 644 zavedown-web.service /etc/systemd/system/
install -m 644 zavedown.conf /etc/nginx/sites-available/zavedown.conf
ln -sf /etc/nginx/sites-available/zavedown.conf /etc/nginx/sites-enabled/zavedown.conf
mkdir -p /var/lib/zavedown-web/cache
systemctl daemon-reload && systemctl enable --now zavedown-web
certbot --nginx -d zavedown.zavedya.id --non-interactive --agree-tos -m dev@zavedya.id --redirect
nginx -t && systemctl reload nginx
```

Cloudflare: A `zavedown.zavedya.id` → IP host (proxied) + WAF skip rule untuk
hostname ini, kalau tidak Managed Challenge memblokir app (klien non-browser).

## Cek cepat

```bash
curl -s https://zavedown.zavedya.id/healthz
curl -s https://zavedown.zavedya.id/latest.json | python3 -m json.tool | head
curl -sI https://zavedown.zavedya.id/apk/arm64-v8a | head -5
curl -s -o p.bsdiff https://zavedown.zavedya.id/patch/zavedown-arm64-v8a.from-12807.bsdiff
sha256sum p.bsdiff   # harus sama dengan "sha256" di latest.json
```

## Konfigurasi (env service)

| Env | Default |
|---|---|
| `PORT` / `HOST` | `3500` / `127.0.0.1` |
| `REPO` | `zavedyaid/zavedown` |
| `SELF` | `https://zavedown.zavedya.id` (dipakai untuk menulis ulang URL manifest) |
| `CACHE_DIR` | `/var/lib/zavedown-web/cache` |
| `ASSETS_DIR` | `../assets` (logo + font buat halaman) |
