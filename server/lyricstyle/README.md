# Studio Lirik (lyricstyle)

Mesin video lirik ZaveDown dengan **tiga engine**:

| Engine | Isi | Renderer |
|---|---|---|
| `lytune` | **90 variant** tulis-kode × **30 tema** × **8 efek kamera** (2.160 kombinasi, 720 kombinasi tanpa efek) | Chrome headless (`studio.mjs`) |
| `enrai` | 3 preset monitor 3D kinetic typography (lyricsenrai) | Chrome headless, WebGL |
| `lite` | 36 style ringan (6 palet × 3 layout × 2 efek) | PIL + ffmpeg, tanpa browser |

Style `lytune` berasal dari [josskixg/lytune], `enrai` dari [enraidev/lyricsenrai]
(dua-duanya MIT, lisensi ikut disalin di `engines/*/LICENSE`).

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

- `GET  /lyricstyle/api/catalog` -> `{engines:[{id,label,variants[],themes[],fx[]}]}`
  (`lytune` 90 variant + 30 tema + 8 fx, `enrai` 3 preset, `lite` 36 style)
- `GET  /lyricstyle/api/styles` -> katalog `lite` versi lama `{styles:[{id,palette,layout,fx}]}`
- `POST /lyricstyle/api/audio` -> upload lagu, body = file (<=32 MB) -> `{audio,duration}`
- `POST /lyricstyle/api/render` -> `{code,status,result}` (202, langsung balik)
  body: `{engine,variant,theme?,fx?,quality:"720"|"1080",fps:30|60,duration,title,audio?,lines:[{t,text}]}`
  (tanpa `engine` = render `lite` gaya lama lewat `style`)
- `GET  /lyricstyle/api/status?code=` -> `{state:queued|rendering|done|error,seconds}`
- `GET  /lyricstyle/api/result?code=` -> MP4 (Content-Disposition attachment)
- `GET  /lyricstyle/previews/<engine>/<variant>.jpg?theme=` -> thumbnail still tiap variant/style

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
