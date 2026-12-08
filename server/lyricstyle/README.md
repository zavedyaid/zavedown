# Studio Lirik (lyricstyle)

Mesin video lirik ZaveDown dengan **dua engine**:

| Engine (`id`) | Isi | Renderer |
|---|---|---|
| `sinema` | **30 gaya** 3D sinematik monitor kinetic typography (maks 12 detik, tanpa GPU) | Chrome headless, WebGL |
| `cepat` | 36 gaya ringan (6 palet × 3 layout × 2 efek) — tidak berubah | PIL + ffmpeg, tanpa browser |

Engine `kode`/`lytune` (90 varian tulis-kode) sudah **dihapus**; id-nya masih
diterima sebagai alias dan diarahkan ke `sinema` supaya APK lama tidak patah.

Gaya sinema ada di `cinematic-presets.json` (30 entri). Yang membedakan tiap
gaya: **framing kamera** (macro / studio / angle / low / wide / top), **palet
syntax** (one-dark, dracula, nord, solar, mono, cyber), **ambient backdrop**
(warna + kekuatan cahaya di belakang monitor), **grade** (glow, mist, halation,
anamorphic, grain, vignette, exposure), **warna chrome** (bingkai, layar,
titlebar, sidebar) dan aksen. Semua dibaca engine lewat `META.*`, jadi menambah
atau mengubah gaya cukup mengedit JSON — bukan kode shader. Jumlahnya divalidasi
30 di `studio.mjs`, smoke test, dan katalog.

Catatan tuning: jarak kamera `dist` 380 (macro, teks besar) sampai 1080 (wide,
seluruh monitor terlihat). Nilai <400 memotong teks di tepi, >1200 membuat layar
kecil dan banyak ruang hitam.

## Kenapa cepat

Renderer menggambar frame dengan PIL lalu mem-pipe raw RGB ke ffmpeg. Tiap
baris lirik digambar **sekali** lalu di-cache, jadi biaya turun jadi ~1 gambar
per baris, bukan per frame.

Hasil ukur di box ini (4 vCPU, tanpa GPU), video 60 detik:

| Resolusi | fps | Waktu render |
|---|---|---|
| 720x1280 | 30 | ~17 detik |
| 1080x1920 | 30 | ~28 detik |

Jauh di bawah target 15-30 menit. Batas keras durasi 120 detik.

## Endpoint

- `GET  /lyricstyle/api/catalog` -> `{engines:[{id,kind,label,note,variants[],themes[],fx[]}]}`
  (`sinema` 30 gaya, `cepat` 36 gaya)
- `GET  /lyricstyle/api/styles` -> katalog `lite` versi lama `{styles:[{id,palette,layout,fx}]}`
- `POST /lyricstyle/api/audio` -> upload lagu, body = file (<=32 MB) -> `{audio,duration}`
- `POST /lyricstyle/api/youtube` -> ambil lagu + lirik dari link YouTube
  body: `{url, lang?, transcribe?:bool}` ->
  `{audio,title,duration,lines[],source:"caption"|"auto-caption"|"whisper",captionLang,captions[]}`
- `POST /lyricstyle/api/captions` -> `{audio,lang}` ganti bahasa caption
- `POST /lyricstyle/api/transcribe` -> `{audio,start?,duration?,lang?}` deteksi lirik dari audio
  (faster-whisper `small`, 30 detik audio ± 12 detik proses)
- `POST /lyricstyle/api/render` -> `{code,status,result}` (202, langsung balik)
  body: `{engine,variant,theme?,fx?,quality:"720"|"1080",fps:30|60|120,start,duration,title,audio?,lines:[{t,text}]}`
  `start` = detik awal lagu, `duration` = panjang video (app: 10-60 detik); server
  menggeser lirik ke jendela itu dan memotong audionya.
  (tanpa `engine` = render `cepat` gaya lama lewat `style`)
- `GET  /lyricstyle/api/status?code=` -> `{state:queued|rendering|done|error,elapsed,seconds,progress}`
  (`progress` 0..1 dihitung dari jumlah frame yang sudah ditulis; `null` untuk engine `cepat`)
- `GET  /lyricstyle/api/result?code=` -> MP4 (Content-Disposition attachment)
- `GET  /lyricstyle/previews/<engine>/<variant>.jpg?theme=` -> thumbnail still tiap variant/style

Render diantrekan: satu render jalan sekaligus (4 vCPU; dua Chrome headless
bersamaan saling menghambat). Job yang menunggu berstatus `queued` dan mulai
sendiri setelah slot bebas. Ubah batasnya dengan env `LYRIC_CONCURRENCY`.

Render jalan di background; app polling status. Hasil disimpan 2 jam di
`server/.spool/lyricstyle/<KODE>/out.mp4` lalu dibersihkan otomatis.

## Style

`styles.py`: palet `oled, neon, cream, forest, sunset, mono` x layout
`center, code, tag` x efek `none, glow`. Teks otomatis dikecilkan supaya
tidak pernah terpotong (`fit_font`).

`preview.py` merender still 720x1280 semua style ke `previews/` untuk QA.

## Dependensi

- Python 3 + Pillow (di box ini dari site-packages Hermes; service systemd
  tidak mewarisi env sesi, jadi `lyricstyle.js` set `PYTHONPATH` eksplisit
  lewat `LYRIC_SITE`, dan `LYRIC_PY` untuk interpreter).
- ffmpeg + ffprobe di PATH (default `/root/.hermes/tools/ffmpeg-*/bin/ffmpeg`,
  bisa di-override `FFMPEG`).
