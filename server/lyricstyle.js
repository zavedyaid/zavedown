'use strict';
// Studio Lirik v4 — tiga engine dengan nama netral:
//   kode   : 90 varian tulis-kode x 30 tema x 8 fx (Chrome headless, studio.mjs)
//   sinema : 3D kinetic typography (Chrome headless + WebGL, berat, maks 10 detik)
//   cepat  : renderer PIL lama (36 gaya, paling ringan)
// Id lama (lytune/enrai/lite) tetap diterima sebagai alias supaya APK lama jalan.
// Job disimpan di spool, render jalan di background, klien polling status.
const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const crypto = require('node:crypto');

const DIR = path.join(__dirname, 'lyricstyle');
const ENGINES_DIR = path.join(DIR, 'engines');
const SPOOL = path.join(__dirname, '.spool', 'lyricstyle');
const PREVIEWS = path.join(SPOOL, '_previews');
const LYRICS_CACHE = path.join(SPOOL, '_lyrics');
const AUDIO_DIR = path.join(SPOOL, '_audio');
const FFMPEG = process.env.FFMPEG || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffmpeg';
const FFPROBE = process.env.FFPROBE || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffprobe';
const PY = process.env.LYRIC_PY || '/root/.hermes/tools/python-3.14.9+20261021-linux-x64/bin/python3';
const PY_SITE = process.env.LYRIC_SITE || '/root/.hermes/installs/8a4017c4cabfe15f/environments/392ac47c1307469b82c471e691a25510/venv/lib/python3.14/site-packages';
const PY_ENV = { ...process.env, PYTHONPATH: PY_SITE, PYTHONNOUSERSITE: '1', FFMPEG };
const NODE = process.env.NODE_BIN || process.execPath;
const STUDIO = path.join(DIR, 'studio.mjs');
const TRANSCRIBE = path.join(DIR, 'transcribe.py');
const YTDLP = process.env.YTDLP || '/root/.hermes/tools/python-3.14.9+20261021-linux-x64/bin/yt-dlp';
const FFMPEG_DIR = path.dirname(FFMPEG);

// Batas durasi per engine. kode/cepat murah (~75 ms/frame), sinema 3D tanpa
// GPU ~2 s/frame sehingga tetap pendek.
const MAX_DUR = { kode: 300, sinema: 12, cepat: 300 };
const MAX_AUDIO = 32 * 1024 * 1024;
const KEEP_MS = 2 * 60 * 60 * 1000;
const SEARCH_TTL = 10 * 60 * 1000;
const searchCache = new Map();   // "8:sempurna" -> {at, items[]}
const jobs = new Map();

// Nama engine yang tampil di app. Id lama dipertahankan sebagai alias.
const ENGINE_ALIAS = { lytune: 'kode', enrai: 'sinema', lite: 'cepat' };
const engineIsLite = (e) => e === 'cepat' || e === 'lite';
function canonEngine(x) {
  const k = String(x || '').toLowerCase();
  if (ENGINE_ALIAS[k]) return ENGINE_ALIAS[k];
  return ['kode', 'sinema', 'cepat'].includes(k) ? k : 'cepat';
}

// Judul -> nama file yang sama persis (dibersihkan dari karakter terlarang).
function fileSafeName(title) {
  return String(title || 'lirik')
    .replace(/[\r\n\t]+/g, ' ')
    .replace(/[\\/:*?"<>|]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 70)
    .replace(/[. ]+$/, '') || 'lirik';
}

// ── katalog ────────────────────────────────────────────────────────────────
const VARIANTS = JSON.parse(fs.readFileSync(path.join(ENGINES_DIR, 'lytune', 'variants.json'), 'utf8'));
const THEMES = JSON.parse(fs.readFileSync(path.join(ENGINES_DIR, 'lytune', 'themes.json'), 'utf8'));
const FX = [
  { id: 'none', name: 'Tanpa efek' },
  { id: 'typing-zoom', name: 'Typing zoom' },
  { id: 'keystroke-shake', name: 'Keystroke shake' },
  { id: 'beat-punch', name: 'Beat punch' },
  { id: 'gimbal-3d', name: 'Gimbal 3D' },
  { id: 'rec-viewfinder', name: 'Rec viewfinder' },
  { id: 'iphone-frame', name: 'Frame iPhone' },
  { id: 'cinema-239', name: 'Cinema 2.39:1' },
];
const ENRAI_PRESETS = [
  { id: 'cinematic', name: 'Cinematic', description: 'Monitor OLED melengkung, kamera kalem, glow tipis — setelan bawaan.' },
  { id: 'dark', name: 'Dark aesthetic', description: 'Grade gelap, vignette tebal, kontras dingin.' },
  { id: 'bold', name: 'Bold handheld', description: 'Kamera lebih agresif, punch lebih keras, framing berani.' },
];

// Varian lytune yang butuh foto/cover art (Spotify Wrapped, photocard, polaroid,
// poster film, dll). Tanpa foto hasilnya cuma kartu kosong dengan placeholder —
// user menyebutnya "jelek", jadi tidak ditampilkan di app. Kalau nanti studio
// punya unggah foto, id ini tinggal dibuka lagi.
const PHOTO_VARIANTS = new Set([
  'wrapped-aura-photo', 'wrapped-artist-persona', 'ios-lockscreen-player',
  'apple-music-sing-cover', 'vogue-magazine-cover', 'kpop-hologram-photocard',
  'y2k-cyber-digicam', 'kodak-film-contact', 'scrapbook-ransom-collage',
  'newspaper-front-headline', 'vinyl-gatefold-sleeve', 'museum-gallery-plaque',
  'spotify-canvas-loop', 'polaroid-clothesline-drop', 'couple-chat-wallpaper',
  'festival-tour-poster', 'vhs-camcorder-memory', 'cd-jewel-case-insert',
  'pinterest-moodboard-grid', 'cinema-imax-poster',
]);

// Pilihan terbaik untuk lirik: tipografi bersih, gerak kamera sinematik, tanpa
// mockup foto. Tampil paling depan di grid app.
const PICK_VARIANTS = [
  'vscode-cinema', 'cinema-letterbox-sub', 'zen-typewriter-minimal',
  'lyrics-karaoke-glow', 'macro-cursor-zoom-type', 'apple-music-code-stage',
  'terminal-cli-stream', 'git-diff-story', 'sublime-minimap-zoom',
  'typewriter-carriage-zoom', 'cinema-pause-overlay', 'kinetic-crash-zoom',
  'ai-slash-command-zoom', 'google-search-zoom', 'notebook-markdown',
  'spotify-code-card', 'iphone-notes-confession', 'vim-neovim-zen',
];

function lytuneVariants() {
  const list = Object.entries(VARIANTS)
    .filter(([id]) => !PHOTO_VARIANTS.has(id))
    .map(([id, v]) => ({
      id,
      name: v.name || id,
      description: String(v.description || '').slice(0, 220),
      best_for: Array.isArray(v.best_for) ? v.best_for.slice(0, 6) : [],
      pick: PICK_VARIANTS.includes(id),
      rank: PICK_VARIANTS.includes(id) ? PICK_VARIANTS.indexOf(id) : 1000,
    }));
  list.sort((a, b) => a.rank - b.rank);
  return list.map(({ rank, ...v }) => v);
}
function lytuneThemes() {
  return Object.entries(THEMES).map(([id, t]) => {
    const p = t.palette || {};
    return { id, name: String(id).replace(/^vscode-/, '').replace(/-/g, ' ').replace(/\b\w/g, (c) => c.toUpperCase()), bg: p.bg || '#0b0b10', accent: p.accent || '#38bdf8', text: p.text || '#e2e8f0' };
  });
}

function prune() {
  const now = Date.now();
  for (const [id, job] of jobs) {
    if (now - job.createdAt > KEEP_MS) {
      jobs.delete(id);
      try { fs.rmSync(path.join(SPOOL, id), { recursive: true, force: true }); } catch {}
    }
  }
}
setInterval(prune, 10 * 60 * 1000).unref();

function json(res, code, obj) {
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8', 'Access-Control-Allow-Origin': '*' });
  res.end(JSON.stringify(obj));
}
function readBody(req, limit = 256 * 1024) {
  return new Promise((resolve, reject) => {
    let n = 0; const chunks = [];
    req.on('data', (c) => { n += c.length; if (n > limit) { reject(new Error('too large')); req.destroy(); } else chunks.push(c); });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}
function probe(file) {
  return new Promise((resolve) => {
    const dec = spawn(FFMPEG, ['-v', 'error', '-i', file, '-t', '2', '-vn', '-f', 'null', '-']);
    let derr = '';
    dec.stderr.on('data', (d) => (derr += d));
    dec.on('close', (code) => {
      if (code !== 0 || derr.trim()) { resolve(null); return; }
      const p = spawn(FFPROBE, ['-v', 'error', '-show_entries', 'format=duration', '-show_entries', 'stream=codec_type', '-of', 'json', file]);
      let s = ''; p.stdout.on('data', (d) => (s += d));
      p.on('close', () => {
        try {
          const j = JSON.parse(s);
          const dur = Number(j.format && j.format.duration) || 0;
          const streams = (j.streams || []).map((x) => x.codec_type);
          resolve({ duration: dur, hasAudio: streams.includes('audio') });
        } catch { resolve(null); }
      });
    });
  });
}
function audioOf(id) {
  if (!/^[A-Z0-9]{6,12}$/.test(id || '')) return null;
  const dir = path.join(AUDIO_DIR, id);
  if (!fs.existsSync(dir)) return null;
  const f = fs.readdirSync(dir).find((n) => n.startsWith('source.'));
  return f ? path.join(dir, f) : null;
}

// ── yt-dlp + caption + whisper ─────────────────────────────────────────────
function run(cmd, args, { timeout = 180000, env = process.env, cwd } = {}) {
  return new Promise((resolve) => {
    const p = spawn(cmd, args, { env, cwd });
    let out = '', err = '';
    const timer = setTimeout(() => { try { p.kill('SIGKILL'); } catch {} }, timeout);
    p.stdout.on('data', (d) => { if (out.length < 8e6) out += d; });
    p.stderr.on('data', (d) => { if (err.length < 2e5) err += d; });
    p.on('close', (code) => { clearTimeout(timer); resolve({ code, out, err }); });
    p.on('error', (e) => { clearTimeout(timer); resolve({ code: -1, out, err: String(e.message) }); });
  });
}

function isYoutube(u) {
  try {
    const h = new URL(String(u)).hostname.replace(/^www\./, '');
    return ['youtube.com', 'm.youtube.com', 'youtu.be', 'music.youtube.com'].includes(h);
  } catch { return false; }
}

// ID video untuk nama file cache lirik (`youtube.com/watch?v=ID`, `youtu.be/ID`).
function ytKeyOf(u) {
  const s = String(u || '');
  const m = s.match(/[?&]v=([\w-]{6,20})/) || s.match(/youtu\.be\/([\w-]{6,20})/);
  return (m ? m[1] : s.slice(-11)).replace(/[^a-zA-Z0-9_-]/g, '');
}

async function ytInfo(url) {
  const r = await run(YTDLP, ['-J', '--no-warnings', '--skip-download', '--no-playlist', url], { timeout: 120000 });
  if (r.code !== 0) throw new Error('video tidak bisa dibaca');
  try { return JSON.parse(r.out); } catch { throw new Error('metadata tidak valid'); }
}

// json3 (caption YouTube) -> kata bertimestamp -> baris pendek
function captionLines(text) {
  let j;
  try { j = JSON.parse(text); } catch { return []; }
  const words = [];
  for (const e of j.events || []) {
    for (const s of e.segs || []) {
      const raw = String(s.utf8 || '');
      if (!raw.trim() || raw === '\n') continue;
      words.push({ t: (Number(e.tStartMs || 0) + Number(s.tOffsetMs || 0)) / 1000, w: raw });
    }
  }
  words.sort((a, b) => a.t - b.t);
  const clean = [];
  for (const w of words) {
    const prev = clean[clean.length - 1];
    if (prev && Math.abs(prev.t - w.t) < 0.001 && prev.w === w.w) continue;
    clean.push(w);
  }
  const lines = [];
  let cur = null;
  for (let i = 0; i < clean.length; i++) {
    const w = clean[i];
    if (!cur) cur = { t: w.t, text: w.w.trim() };
    else if (/^[ ,.!?:;'"-]/.test(w.w) || /[ -']$/.test(cur.text)) cur.text += w.w;
    else cur.text += ' ' + w.w;
    const nxt = clean[i + 1];
    const gap = nxt ? nxt.t - w.t : 99;
    const txt = cur.text.trim();
    if (!nxt || gap > 1.1 || txt.length > 42 || (txt.length > 16 && /[.,!?]$/.test(txt))) {
      const cleanText = stripCaptionTags(txt);
      if (cleanText) lines.push({ t: Math.round(cur.t * 100) / 100, text: cleanText });
      cur = null;
    }
  }
  return lines;
}

// ── caption YouTube: json3, VTT, atau HLS timedtext ────────────────────────
// yt-dlp memberi beberapa bentuk track:
//   subtitles            -> subtitle "resmi" (kadang sebenarnya auto-translate)
//   automatic_captions   -> ASR (bahasa asli) + puluhan hasil terjemahan (tlang)
// Terjemahan otomatis berbahasa lain itulah yang dulu kepilih lalu liriknya
// ngawur ("He deals a cost"), jadi sekarang trek terjemahan ditandai dan
// TIDAK PERNAH dipilih otomatis — cuma kalau user minta bahasanya eksplisit.

function captionKind(lang, url) {
  const raw = String(url || '');
  const u = raw.replace(/%3D/gi, '=').replace(/%26/gi, '&');
  return {
    // kunci `en-nP7-2PuUl7o` / `tlang=...` = hasil terjemahan mesin
    translated: /[?&]tlang=/.test(u) || /^[a-z]{2,3}-[A-Za-z0-9-]{5,}$/.test(String(lang || '')),
    // caps=asr / kind=asr / hls_timedtext = dibuat otomatis dari audio
    machine: /[?&]caps=asr/.test(u) || /[?&]kind=asr/.test(u) || /hls_timedtext/.test(raw),
    base: String(lang || '').split('-')[0].toLowerCase(),
  };
}

function stripCaptionTags(s) {
  return String(s || '')
    .replace(/<[^>]*>/g, ' ')
    .replace(/[♪♫]/g, ' ')
    .replace(/\[[^\]]*\]/g, ' ')   // [Music], [FOOT STEPS], [Applause]
    .replace(/\s+/g, ' ')
    .trim();
}

// Transkrip ASR YouTube sering ALL CAPS -> "HE DEALS THE CARDS" jadi kalimat biasa.
function sentenceCase(text) {
  const letters = text.replace(/[^A-Za-z]/g, '');
  if (letters.length < 8) return text;
  const upper = (text.match(/[A-Z]/g) || []).length;
  if (upper / letters.length < 0.8) return text;
  const low = text.toLowerCase();
  return low.charAt(0).toUpperCase() + low.slice(1);
}

function dedupeLines(lines) {
  const out = [];
  for (const l of lines) {
    const prev = out[out.length - 1];
    if (prev && Math.abs(prev.t - l.t) < 0.01 && prev.text === l.text) continue;
    out.push(l);
  }
  return out;
}

// WebVTT -> baris bertimestamp (timedtext HLS mengirim VTT, bukan json3).
const VTT_STAMP = /^(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\.(\d{3})\s*-->/;
function vttLines(text) {
  const out = [];
  const body = String(text || '').replace(/\r/g, '');
  if (!/^WEBVTT/.test(body.trim())) return out;
  for (const block of body.split(/\n{2,}/)) {
    const lines = block.split('\n').filter((l) => l.trim());
    let stamp = null;
    let idx = 0;
    for (let i = 0; i < lines.length; i++) {
      const m = VTT_STAMP.exec(lines[i].trim());
      if (!m) continue;
      stamp = Number(m[1] || 0) * 3600 + Number(m[2]) * 60 + Number(m[3]) + Number(m[4]) / 1000;
      idx = i + 1;
      break;
    }
    if (stamp == null) continue;
    const clean = sentenceCase(stripCaptionTags(lines.slice(idx).join(' ')));
    if (!clean) continue;
    out.push({ t: Math.round(stamp * 100) / 100, text: clean });
  }
  return out;
}

async function fetchText(url) {
  try {
    const r = await fetch(url, { headers: { 'User-Agent': 'Mozilla/5.0' }, redirect: 'follow' });
    if (!r.ok) return '';
    return await r.text();
  } catch { return ''; }
}

async function fetchCaption(url) {
  const text = await fetchText(url);
  if (!text) return [];
  // HLS timedtext: playlist -> URL VTT bertanda tangan (biasanya satu segmen).
  if (/^#EXTM3U/.test(text.trim()) || /\.m3u8(\?|$)/.test(url)) {
    const segs = text.split('\n').map((s) => s.trim()).filter((s) => /^https?:\/\//.test(s));
    let out = [];
    for (const seg of segs.slice(0, 60)) out = out.concat(vttLines(await fetchText(seg)));
    return dedupeLines(out);
  }
  if (/^WEBVTT/.test(text.trim()) || /fmt=vtt/.test(url)) return dedupeLines(vttLines(text));
  return captionLines(text);
}

// daftar caption yang tersedia, lengkap dengan penanda terjemahan
function captionOptions(meta) {
  const out = [];
  const seen = new Set();
  const add = (map, fromSubtitles) => {
    for (const [lang, list] of Object.entries(map || {})) {
      const items = (list || []).filter((x) => x && x.url);
      const item = items.find((x) => x.ext === 'json3') || items.find((x) => x.ext === 'vtt')
        || items.find((x) => /hls_timedtext|manifest\.googlevideo|\.m3u8/.test(x.url)) || items[0];
      if (!item) continue;
      const k = captionKind(lang, item.url);
      const manual = Boolean(fromSubtitles) && !k.machine;
      // Satu bahasa cukup sekali (json3 + HLS untuk bahasa yang sama = dobel).
      const key = `${k.base}|${k.translated ? 1 : 0}|${manual ? 1 : 0}`;
      if (seen.has(key)) continue;
      seen.add(key);
      out.push({ lang, base: k.base, manual, translated: k.translated, url: item.url });
    }
  };
  add(meta.subtitles, true);
  add(meta.automatic_captions, false);
  return out;
}

// Bahasa asli video. Metadata YouTube tidak bisa dipercaya (video lagu
// Indonesia sering ditandai "en"), jadi bahasa yang benar-benar terdengar
// (deteksi whisper) yang dipakai; tebakan regional jw/su tetap dipetakan ke id.
function normLang(l) {
  const s = String(l || '').toLowerCase().split('-')[0];
  return s === 'jw' || s === 'su' ? 'id' : s;
}

function originalLangOf(meta, options, audioLang) {
  const heard = normLang(audioLang);
  const declared = normLang(meta.language);
  const natural = [...new Set(options.filter((o) => !o.translated).map((o) => o.base).filter(Boolean))];
  if (heard) return heard;
  if (declared && natural.includes(declared)) return declared;
  if (natural.length === 1) return natural[0];
  return declared || natural[0] || null;
}

// Pilih caption: bahasa asli saja (resmi -> otomatis). Terjemahan mesin cuma
// dipakai kalau user memintanya secara eksplisit lewat `lang`.
function pickCaption(options, wanted, original) {
  if (!options.length) return null;
  const base = (v) => String(v || '').split('-')[0].toLowerCase();
  const rank = (o) => (o.translated ? 4 : 0) + (o.manual ? 0 : 1);
  const w = base(wanted);
  if (w) {
    const same = options.filter((o) => o.base === w);
    if (same.length) return same.sort((a, b) => rank(a) - rank(b))[0];
  }
  const orig = base(original);
  if (orig) {
    const same = options.filter((o) => o.base === orig && !o.translated);
    if (same.length) return same.sort((a, b) => rank(a) - rank(b))[0];
  }
  return null; // tidak ada caption bahasa asli -> whisper dari audionya
}

async function detectLang(file) {
  const r = await run(PY, [TRANSCRIBE, '--detect', file], { env: PY_ENV, timeout: 120000 });
  try { return JSON.parse(r.out).language || null; } catch { return null; }
}

async function transcribe(file, { start = 0, duration = 0, lang = '' } = {}) {
  const args = [TRANSCRIBE, file, String(start || 0), String(duration || 0), lang || ''];
  const r = await run(PY, args, { env: PY_ENV, timeout: 600000 });
  let j;
  try { j = JSON.parse(r.out); } catch { throw new Error((r.err || 'transkripsi gagal').slice(-200)); }
  if (j.error) throw new Error(j.error);
  return j;
}

async function downloadAudio(url, dir) {
  fs.mkdirSync(dir, { recursive: true });
  const args = [
    '-f', 'bestaudio/best', '-x', '--audio-format', 'm4a', '--audio-quality', '4',
    '--concurrent-fragments', '4',
    '--no-playlist', '--no-warnings', '--ffmpeg-location', FFMPEG_DIR,
    '-o', path.join(dir, 'source.%(ext)s'), url];
  // YouTube sesekali menolak permintaan pertama; satu percobaan ulang cukup.
  let r = await run(YTDLP, args, { timeout: 300000 });
  if (r.code !== 0) {
    await new Promise((res) => setTimeout(res, 1200));
    r = await run(YTDLP, args, { timeout: 300000 });
  }
  if (r.code !== 0) throw new Error('audio gagal diunduh: ' + (r.err || 'yt-dlp exit ' + r.code).replace(/\s+/g, ' ').slice(-160));
  const file = fs.readdirSync(dir).find((n) => n.startsWith('source.'));
  if (!file) throw new Error('audio tidak tersimpan');
  return path.join(dir, file);
}

function listLiteStyles() {
  const out = spawn(PY, ['-c', 'import sys,json;sys.path.insert(0,sys.argv[1]);from styles import catalog;print(json.dumps(catalog()))', DIR], { env: PY_ENV });
  return new Promise((resolve) => {
    let s = '';
    out.stdout.on('data', (d) => (s += d));
    out.on('close', () => { try { resolve(JSON.parse(s)); } catch { resolve([]); } });
  });
}

async function catalog() {
  const lite = await listLiteStyles();
  return [
    { id: 'kode', kind: 'code', label: 'Kode', note: `${lytuneVariants().length} gaya tulis kode × ${lytuneThemes().length} tema × ${FX.length} efek`, variants: lytuneVariants(), themes: lytuneThemes(), fx: FX },
    { id: 'sinema', kind: 'cinema', label: 'Sinema 3D', note: `3 preset 3D, maksimal ${MAX_DUR.sinema} detik (render tanpa GPU)`, variants: ENRAI_PRESETS, themes: [], fx: [] },
    { id: 'cepat', kind: 'lite', label: 'Cepat', note: '36 gaya ringan, render paling kilat', variants: lite, themes: [], fx: [] },
  ];
}

// ── pilihan UI studio (data, bukan kode app) ───────────────────────────────
// Dibaca ulang tiap permintaan katalog, jadi mengubah file ini langsung
// mengubah app: kualitas/fps/durasi/outro tanpa rilis APK baru.
const OPTIONS_FILE = path.join(__dirname, 'lyricstyle', 'options.json');
const OPTIONS_DEFAULT = {
  updated: '',
  quality: [
    { value: '360', label: '360p' },
    { value: '720', label: '720p' },
    { value: '1080', label: '1080p' },
  ],
  fps: [30, 60, 120],
  clip: { min: 10, max: 120, default: 30, cinemaMax: 12 },
  outro: '© ZaveDown',
};

function readOptions() {
  let raw = {};
  try {
    raw = JSON.parse(fs.readFileSync(OPTIONS_FILE, 'utf8'));
  } catch {
    raw = {};
  }
  const pick = (v, fb) => (Array.isArray(v) && v.length ? v : fb);
  const clip = { ...OPTIONS_DEFAULT.clip, ...(raw.clip || {}) };
  const num = (v, fb) => (Number.isFinite(Number(v)) ? Number(v) : fb);
  return {
    updated: String(raw.updated || OPTIONS_DEFAULT.updated || ''),
    quality: pick(raw.quality, OPTIONS_DEFAULT.quality),
    fps: pick(raw.fps && raw.fps.map(num).filter(Boolean), OPTIONS_DEFAULT.fps),
    clip: {
      min: num(clip.min, 10),
      max: num(clip.max, 60),
      default: num(clip.default, 30),
      cinemaMax: num(clip.cinemaMax, 10),
    },
    outro: String(raw.outro ?? OPTIONS_DEFAULT.outro),
  };
}


function previewsVersion() {
  try {
    return String(Math.round(fs.statSync(PREVIEWS).mtimeMs));
  } catch {
    return '';
  }
}

// ── segmen lagu: geser + potong lirik ke jendela [start, start+duration) ────
function segmentLines(lines, start, duration) {
  const out = [];
  for (const l of lines) {
    if (l.t < start - 0.05) continue;      // baris sebelum titik potong dibuang
    if (l.t > start + duration) break;
    const t = Math.round((l.t - start) * 100) / 100;
    out.push({ t: Math.max(0, t), text: String(l.text) });
  }
  // buang baris dengan waktu sama (sisakan yang pertama)
  const seen = new Set();
  return out.filter((l) => {
    const k = l.t.toFixed(2);
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
}

// ── preview ────────────────────────────────────────────────────────────────
const previewBusy = new Map();
function previewKey(engine, variant, theme) {
  return `${engine}-${variant}${theme ? '-' + theme : ''}`.replace(/[^a-zA-Z0-9._-]/g, '_');
}

async function buildPreview(engine, variant, theme) {
  const eng = canonEngine(engine);
  const key = previewKey(eng, variant, theme);
  const file = path.join(PREVIEWS, key + '.jpg');
  if (fs.existsSync(file)) return file;
  if (previewBusy.has(key)) return previewBusy.get(key);
  const task = (async () => {
    fs.mkdirSync(PREVIEWS, { recursive: true });
    const work = path.join(SPOOL, '_prev-' + key);
    fs.rmSync(work, { recursive: true, force: true });
    fs.mkdirSync(work, { recursive: true });
    const job = {
      engine: eng === 'sinema' ? 'enrai' : 'lytune',
      variant, theme, fx: 'none', preset: variant,
      title: 'about you', artist: 'the 1975', duration: 12, fps: 12,
      width: 480, height: 854, workers: 1, audio: null,
      lines: [
        { t: 0, text: 'Do you think I have' },
        { t: 4, text: 'forgotten?' },
        { t: 8, text: 'Ohh I wanna know' },
      ],
      out: path.join(work, 'preview.mp4'),
      preview: file,
      // Sinema dulu hitam setelah detik ~1 karena simulasi kamera enrai
      // meledak (NaN) saat fps < 120. Itu sudah diperbaiki di engine
      // (SIM_HZ tetap 120), jadi thumbnail boleh diambil di tengah scene
      // seperti engine lain: tipografi + monitor + lirik terlihat jelas.
      previewAt: 5.5,
    };
    if (eng === 'cepat') {
      // lite: satu frame PIL langsung, paling murah.
      const py = spawn(PY, ['-c', `import sys;sys.path.insert(0,sys.argv[1]);import json;from styles import catalog,render_frame
st=[s for s in catalog() if s["id"]==sys.argv[2]][0]
im=render_frame(st,"Do you think I have\\nforgotten?",title="about-you",W=480,H=854,line_no=3)
im.save(sys.argv[3],quality=85)`, DIR, variant, file], { env: PY_ENV });
      await new Promise((r) => py.on('close', r));
    } else {
      const jobFile = path.join(work, 'job.json');
      fs.writeFileSync(jobFile, JSON.stringify(job));
      const p = spawn(NODE, [STUDIO, jobFile], { stdio: 'ignore' });
      await new Promise((r) => p.on('close', r));
    }
    fs.rmSync(work, { recursive: true, force: true });
    return file;
  })().finally(() => previewBusy.delete(key));
  previewBusy.set(key, task);
  return task;
}

// ── render ─────────────────────────────────────────────────────────────────
// ── antrean: satu render sekaligus (4 vCPU; 2 Chrome bersamaan bikin thrash) ──
const QUEUE = [];
let activeRenders = 0;
const MAX_ACTIVE = Math.max(1, Number(process.env.LYRIC_CONCURRENCY) || 1);

function enqueue(job) {
  QUEUE.push(job);
  pumpQueue();
}

function pumpQueue() {
  while (activeRenders < MAX_ACTIVE && QUEUE.length) {
    const job = QUEUE.shift();
    if (!jobs.has(job.id)) continue;
    activeRenders++;
    if (engineIsLite(job.engine)) startLite(job); else startStudio(job);
  }
}

function startLite(job) {
  const dir = path.join(SPOOL, job.id);
  fs.mkdirSync(dir, { recursive: true });
  const linesPath = path.join(dir, 'lines.json');
  fs.writeFileSync(linesPath, JSON.stringify(job.lines));
  const script = `import sys,json,os;sys.path.insert(0,sys.argv[1]);from render_video import render
lines=json.load(open(sys.argv[2]))
rc=render(lines,sys.argv[3],sys.argv[4],float(sys.argv[5]),fps=int(sys.argv[6]),W=int(sys.argv[7]),H=int(sys.argv[8]),title=sys.argv[9],audio=(sys.argv[10] or None),start=float(sys.argv[11] or 0))
sys.exit(rc)`;
  const outPath = path.join(dir, 'out.mp4');
  const args = ['-c', script, DIR, linesPath, job.variant, outPath, String(job.duration), String(job.fps), String(job.w), String(job.h), job.title || 'lirik', job.audio || '', String(job.start || 0)];
  job.state = 'rendering'; job.startedAt = Date.now();
  const p = spawn(PY, args, { env: { ...PY_ENV, FFMPEG } });
  let err = '';
  p.stderr.on('data', (d) => {
    err += d;
    const m = /progress (\d+)\/(\d+)/g;
    let hit, last = null;
    while ((hit = m.exec(String(d)))) last = hit;
    if (last) { job.framesDone = Number(last[1]); job.framesTotal = Number(last[2]); }
    if (err.length > 8000) err = err.slice(-4000);
  });
  p.on('close', (code) => finishJob(job, code, outPath, err));
}

function startStudio(job) {
  const dir = path.join(SPOOL, job.id);
  fs.mkdirSync(dir, { recursive: true });
  const outPath = path.join(dir, 'out.mp4');
  const jobFile = path.join(dir, 'studio-job.json');
  fs.writeFileSync(jobFile, JSON.stringify({
    engine: job.engine === 'sinema' ? 'enrai' : 'lytune',
    variant: job.variant,
    theme: job.theme,
    fx: job.fx,
    preset: job.preset || job.variant,
    title: job.title,
    artist: job.artist,
    duration: job.duration,
    start: job.start || 0,
    fps: job.fps,
    width: job.w,
    height: job.h,
    // kode/cepat: 4 worker ≈50ms/frame (2 worker 75ms). Sinema WebGL CPU-bound,
    // worker tambahan tidak menolong dan makan RAM.
    workers: job.engine === 'sinema' ? 2 : 4,
    audio: job.audio,
    lines: job.lines,
    out: outPath,
  }));
  job.state = 'rendering'; job.startedAt = Date.now();
  const p = spawn(NODE, [STUDIO, jobFile], { stdio: ['ignore', 'ignore', 'pipe'], env: { ...process.env } });
  let err = '';
  p.stderr.on('data', (d) => { err += d; job.log = err.slice(-600); });
  p.on('close', (code) => finishJob(job, code, outPath, err));
}

// Persen render: engine studio menulis frame satu per satu ke spool/<id>/frames,
// jadi jumlah filenya = progres nyata. Engine `cepat` menulis langsung ke pipe
// ffmpeg (tanpa file), jadi tidak ada angka akurat -> null.
function jobProgress(job) {
  if (job.state === 'done') return 1;
  if (job.state !== 'rendering') return 0;
  // engine `cepat`: render_video.py menulis "progress i/n" ke stderr tiap ~5%.
  if (job.framesTotal) return Math.min(0.99, Math.round((job.framesDone / job.framesTotal) * 100) / 100);
  if (engineIsLite(job.engine)) return null;
  try {
    const total = Math.max(1, Math.round(job.duration * job.fps));
    const files = fs.readdirSync(path.join(SPOOL, job.id, 'frames')).length;
    return Math.min(0.99, Math.round((files / total) * 100) / 100);
  } catch {
    return null;
  }
}

function finishJob(job, code, outPath, err) {
  if (job.finishedAt) return; // jangan hitung slot dua kali
  job.finishedAt = Date.now();
  if (code === 0 && fs.existsSync(outPath)) { job.state = 'done'; job.file = outPath; }
  else { job.state = 'error'; job.error = (err || '').slice(-400) || ('exit ' + code); }
  activeRenders = Math.max(0, activeRenders - 1);
  pumpQueue();
}

async function handle(req, res, url) {
  if (url.pathname !== '/lyricstyle' && !url.pathname.startsWith('/lyricstyle/')) return false;
  const p = url.pathname.replace(/\/+$/, '');
  if (req.method === 'OPTIONS') { res.writeHead(204, { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'Content-Type' }).end(); return true; }

  // halaman studio versi web
  if ((p === '/lyricstyle' || p === '/lyricstyle/index.html') && (req.method === 'GET' || req.method === 'HEAD')) {
    const page = path.join(__dirname, 'public', 'lyricstyle.html');
    if (!fs.existsSync(page)) { res.writeHead(404).end('halaman belum ada'); return true; }
    const html = fs.readFileSync(page);
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': html.length, 'Cache-Control': 'public, max-age=300' });
    if (req.method === 'HEAD') return res.end(), true;
    res.end(html);
    return true;
  }

  if (p === '/lyricstyle/api/catalog' && req.method === 'GET') {
    json(res, 200, { engines: await catalog(), options: readOptions(), previews: previewsVersion() });
    return true;
  }

  // katalog gaya lama (dipakai app versi <= 1.17.0)
  if (p === '/lyricstyle/api/styles' && req.method === 'GET') {
    json(res, 200, { styles: await listLiteStyles() });
    return true;
  }

  // thumbnail: /lyricstyle/previews/<engine>/<variant>.jpg[?theme=...]
  if (p.startsWith('/lyricstyle/previews/') && (req.method === 'GET' || req.method === 'HEAD')) {
    const rest = decodeURIComponent(p.slice('/lyricstyle/previews/'.length));
    const m = rest.match(/^([a-z]+)\/([a-z0-9-]+)\.jpg$/);
    if (!m) { json(res, 400, { error: 'nama tidak valid' }); return true; }
    const engine = m[1];
    const variant = m[2];
    const theme = url.searchParams.get('theme') || '';
    if (engine === 'lyricstyle') { json(res, 404, { error: 'tidak ada' }); return true; }
    if (!['kode', 'sinema', 'cepat', 'lytune', 'enrai', 'lite'].includes(engine)) { json(res, 404, { error: 'engine tidak dikenal' }); return true; }
    let file;
    try { file = await buildPreview(engine, variant, theme); } catch { file = null; }
    if (!file || !fs.existsSync(file)) { json(res, 404, { error: 'preview gagal' }); return true; }
    const size = fs.statSync(file).size;
    res.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': size, 'Cache-Control': 'public, max-age=600', 'Access-Control-Allow-Origin': '*' });
    if (req.method === 'HEAD') return res.end(), true;
    fs.createReadStream(file).pipe(res);
    return true;
  }

  if (p === '/lyricstyle/api/audio' && req.method === 'POST') {
    const declared = Number(req.headers['content-length'] || 0);
    if (declared && declared > MAX_AUDIO) { json(res, 413, { error: `Audio maksimal ${Math.round(MAX_AUDIO / 1048576)} MB` }); return true; }
    const id = crypto.randomBytes(4).toString('hex').toUpperCase();
    const dir = path.join(AUDIO_DIR, id);
    fs.mkdirSync(dir, { recursive: true });
    const ct = String(req.headers['content-type'] || '');
    const ext = ct.includes('wav') ? 'wav' : ct.includes('ogg') ? 'ogg' : ct.includes('mp4') || ct.includes('m4a') ? 'm4a' : 'mp3';
    const dest = path.join(dir, `source.${ext}`);
    let bytes = 0, aborted = false;
    await new Promise((resolve) => {
      const out = fs.createWriteStream(dest);
      req.on('data', (c) => {
        bytes += c.length;
        if (bytes > MAX_AUDIO && !aborted) { aborted = true; out.destroy(); req.unpipe(out); req.resume(); resolve(); }
      });
      req.on('aborted', resolve);
      out.on('finish', resolve);
      req.pipe(out);
    });
    if (aborted) { fs.rmSync(dir, { recursive: true, force: true }); json(res, 413, { error: `Audio maksimal ${Math.round(MAX_AUDIO / 1048576)} MB` }); return true; }
    if (!bytes) { fs.rmSync(dir, { recursive: true, force: true }); json(res, 413, { error: 'Audio kosong' }); return true; }
    const info = await probe(dest);
    if (!info || !info.duration) { fs.rmSync(dir, { recursive: true, force: true }); json(res, 422, { error: 'File bukan audio yang bisa dibaca' }); return true; }
    json(res, 200, { audio: id, duration: Math.round(info.duration * 100) / 100, bytes, stream: '/lyricstyle/api/audio?id=' + id });
    return true;
  }

  if (p === '/lyricstyle/api/audio' && req.method === 'GET') {
    const file = audioOf(url.searchParams.get('id') || '');
    if (!file) { json(res, 404, { error: 'tidak ada' }); return true; }
    const size = fs.statSync(file).size;
    const ext = path.extname(file).slice(1).toLowerCase();
    const type = ext === 'm4a' || ext === 'mp4' ? 'audio/mp4'
      : ext === 'wav' ? 'audio/wav' : ext === 'ogg' ? 'audio/ogg' : ext === 'flac' ? 'audio/flac' : 'audio/mpeg';
    // Range wajib: tanpa ini <audio>/ExoPlayer tidak bisa di-seek, jadi
    // preview lagu (geser awal/akhir) mati di tengah jalan.
    const range = String(req.headers.range || '');
    const m = /^bytes=(\d*)-(\d*)$/.exec(range);
    if (m && size > 0) {
      let from = m[1] === '' ? null : Number(m[1]);
      let to = m[2] === '' ? null : Number(m[2]);
      if (from === null && to === null) { json(res, 416, { error: 'range tidak valid' }); return true; }
      if (from === null) { from = Math.max(0, size - to); to = size - 1; }  // bytes=-500 = ekor
      if (to === null || to >= size) to = size - 1;
      if (from > to || from >= size) {
        res.writeHead(416, { 'Content-Range': `bytes */${size}` });
        res.end();
        return true;
      }
      res.writeHead(206, {
        'Content-Type': type, 'Content-Length': to - from + 1, 'Accept-Ranges': 'bytes',
        'Content-Range': `bytes ${from}-${to}/${size}`, 'Access-Control-Allow-Origin': '*',
      });
      fs.createReadStream(file, { start: from, end: to }).pipe(res);
      return true;
    }
    res.writeHead(200, { 'Content-Type': type, 'Content-Length': size, 'Accept-Ranges': 'bytes', 'Access-Control-Allow-Origin': '*' });
    fs.createReadStream(file).pipe(res);
    return true;
  }

  // cari lagu di YouTube (judul bebas, mis. "sempurna") -> hasil ringkas
  if (p === '/lyricstyle/api/search' && req.method === 'GET') {
    const q = String(url.searchParams.get('q') || '').trim().slice(0, 80);
    const limit = Math.max(1, Math.min(12, Number(url.searchParams.get('limit')) || 8));
    if (q.length < 2) { json(res, 400, { error: 'kata kunci minimal 2 huruf' }); return true; }
    const key = limit + ':' + q.toLowerCase();
    const hit = searchCache.get(key);
    if (hit && Date.now() - hit.at < SEARCH_TTL) { json(res, 200, { query: q, results: hit.items, cached: true }); return true; }
    const r = await run(YTDLP, ['-J', '--flat-playlist', '--no-warnings', '--skip-download', `ytsearch${limit}:${q}`], { timeout: 90000 });
    if (r.code !== 0) { json(res, 422, { error: 'pencarian gagal: ' + (r.err || 'yt-dlp exit ' + r.code).replace(/\s+/g, ' ').slice(-120) }); return true; }
    let items = [];
    try {
      const j = JSON.parse(r.out);
      items = (j.entries || []).filter((e) => e && e.id).map((e) => ({
        id: e.id,
        url: 'https://www.youtube.com/watch?v=' + e.id,
        title: String(e.title || '').slice(0, 120),
        channel: String(e.channel || e.uploader || '').slice(0, 60),
        duration: Number(e.duration) || 0,
        thumb: ((e.thumbnails || []).slice(-1)[0] || {}).url || `https://i.ytimg.com/vi/${e.id}/mqdefault.jpg`,
      }));
    } catch { json(res, 422, { error: 'hasil pencarian tidak valid' }); return true; }
    if (searchCache.size > 200) searchCache.clear();
    searchCache.set(key, { at: Date.now(), items });
    json(res, 200, { query: q, results: items });
    return true;
  }

  // lagu + lirik dari YouTube: unduh audio, ambil caption (atau transkripsi kalau tidak ada)
  if (p === '/lyricstyle/api/youtube' && req.method === 'POST') {
    let body;
    try { body = JSON.parse(await readBody(req, 8 * 1024)); } catch { json(res, 400, { error: 'JSON tidak valid' }); return true; }
    const target = String(body.url || '').trim();
    if (!isYoutube(target)) { json(res, 400, { error: 'link YouTube tidak valid' }); return true; }
    const id = crypto.randomBytes(4).toString('hex').toUpperCase();
    const dir = path.join(AUDIO_DIR, id);
    try {
      // Metadata dan unduhan jalan bersamaan (dua proses yt-dlp yang tidak
      // saling butuh), hemat ~4-8 detik per lagu dibanding berurutan. Metadata
      // boleh gagal: audio + lirik tetap lanjut dengan judul dari nama file.
      const [metaMaybe, file] = await Promise.all([ytInfo(target).catch(() => null), downloadAudio(target, dir)]);
      const meta = metaMaybe || {};
      const info = await probe(file);
      if (!info || !info.duration) { fs.rmSync(dir, { recursive: true, force: true }); json(res, 422, { error: 'audio tidak bisa dibaca' }); return true; }
      const options = captionOptions(meta);
      // Bahasa asli = bahasa yang terdengar di audio (whisper, 30 detik), bukan
      // metadata YouTube yang sering salah. Caption terjemahan bahasa lain
      // tidak pernah dipilih otomatis.
      const audioLang = options.length ? await detectLang(file) : null;
      const origLang = originalLangOf(meta, options, audioLang);
      const wanted = body.lang ? String(body.lang).toLowerCase() : '';
      const guessed = wanted || origLang;
      const chosen = pickCaption(options, wanted, origLang || guessed);
      let lines = [], source = 'none', captionLang = null, translated = false;
      // Bahasa yang benar-benar dipakai lirik ini. `guessed` hanya hint untuk
      // memilih caption; whisper bisa menebak 'ja' padahal lagunya Indonesia,
      // jadi jangan laporkan tebakan itu sebagai hasil.
      let usedLang = null;
      let lyricsWindow = null;
      if (chosen) {
        try { lines = await fetchCaption(chosen.url); } catch { lines = []; }
        if (lines.length) {
          source = chosen.manual ? 'caption' : 'auto-caption';
          captionLang = chosen.base || chosen.lang;
          usedLang = captionLang;
          translated = Boolean(chosen.translated);
        }
      }
      if (!lines.length && body.transcribe !== false) {
        const total = Number(info.duration) || 0;
        // Jendela transkripsi, bukan seluruh lagu: studio hanya me-render klip
        // pendek (maks 60 detik) dan app sendiri mulai dari ~15% durasi. 80
        // detik dari titik itu selesai ~25 detik; seluruh lagu ~100 detik.
        const asked = Number(body.start);
        const winStart = Math.max(0, Math.min(total, asked > 0 ? asked : Math.min(90, Math.round(total * 0.15 * 10) / 10)));
        const winLen = Math.min(120, Math.max(30, Number(body.duration) > 0 ? Number(body.duration) : 80));
        // `v2` + bahasa: entri cache lama (hasil caption terjemahan) tidak dipakai lagi.
        const cacheFile = path.join(LYRICS_CACHE, `${ytKeyOf(target)}-v2-${winStart}-${winLen}-${(body.lang || origLang || 'auto').toLowerCase()}.json`);
        let cached = null;
        try { cached = JSON.parse(fs.readFileSync(cacheFile, 'utf8')); } catch { /* belum ada */ }
        if (cached && Array.isArray(cached.lines) && cached.lines.length) {
          lines = cached.lines;
          captionLang = cached.language || null;
          usedLang = captionLang;
          source = 'cache';
        } else {
          const t = await transcribe(file, { start: winStart, duration: Math.min(winLen, Math.max(5, total - winStart)), lang: body.lang || origLang || '' });
          // whisper mengembalikan waktu relatif ke awal jendela -> geser ke waktu lagu
          lines = (t.lines || []).map((l) => ({ t: Math.round((Number(l.t) + winStart) * 100) / 100, text: String(l.text) }));
          captionLang = t.language || null;
          usedLang = captionLang;
          source = lines.length ? 'whisper' : 'none';
          if (lines.length) {
            try {
              fs.mkdirSync(LYRICS_CACHE, { recursive: true });
              fs.writeFileSync(cacheFile, JSON.stringify({ language: captionLang, lines }));
            } catch { /* cache opsional */ }
          }
        }
        lyricsWindow = { start: winStart, duration: winLen };
      }
      fs.writeFileSync(path.join(dir, 'meta.json'), JSON.stringify({
        ytUrl: target, title: meta.title, duration: info.duration, language: origLang || guessed || null,
        captions: options.map((o) => ({ lang: o.lang, base: o.base, manual: o.manual, translated: o.translated, url: o.url })),
      }));
      json(res, 200, {
        audio: id,
        title: String(meta.title || '').slice(0, 120),
        duration: Math.round(info.duration * 100) / 100,
        lines, source, captionLang, language: usedLang || origLang || null, translated, lyricsWindow,
        captions: options.map((o) => ({ lang: o.lang, base: o.base, manual: o.manual, translated: o.translated, original: !o.translated && o.base === origLang })),
        bytes: fs.statSync(file).size,
        stream: '/lyricstyle/api/audio?id=' + id,
      });
    } catch (e) {
      fs.rmSync(dir, { recursive: true, force: true });
      json(res, 422, { error: String((e && e.message) || e).slice(0, 200) });
    }
    return true;
  }

  // ganti bahasa caption untuk audio YouTube yang sudah tersimpan
  if (p === '/lyricstyle/api/captions' && req.method === 'POST') {
    let body;
    try { body = JSON.parse(await readBody(req, 8 * 1024)); } catch { json(res, 400, { error: 'JSON tidak valid' }); return true; }
    const id = String(body.audio || '');
    const dir = path.join(AUDIO_DIR, id);
    const metaFile = path.join(dir, 'meta.json');
    if (!/^[A-Z0-9]{6,12}$/.test(id) || !fs.existsSync(metaFile)) { json(res, 404, { error: 'audio tidak ada' }); return true; }
    let meta = JSON.parse(fs.readFileSync(metaFile, 'utf8'));
    const wanted = String(body.lang || '').toLowerCase();
    const base = wanted.split('-')[0];
    // Utamakan trek bahasa asli yang tidak diterjemahkan; terjemahan mesin
    // hanya dipakai kalau user memang memilih kode bahasanya.
    const pick = (list) => list.find((c) => String(c.lang).toLowerCase() === wanted && c.manual && !c.translated)
      || list.find((c) => String(c.lang).toLowerCase() === wanted && !c.translated)
      || list.find((c) => String(c.lang).toLowerCase() === wanted)
      || list.find((c) => c.base === base && !c.translated);
    let hit = pick(meta.captions || []);
    let lines = [];
    if (hit) { try { lines = await fetchCaption(hit.url); } catch { lines = []; } }
    if (!lines.length && meta.ytUrl) {
      // URL caption kedaluwarsa -> ambil metadata baru sekali
      try {
        const fresh = await ytInfo(meta.ytUrl);
        meta = { ...meta, captions: captionOptions(fresh).map((o) => ({ lang: o.lang, base: o.base, manual: o.manual, translated: o.translated, url: o.url })) };
        fs.writeFileSync(metaFile, JSON.stringify(meta));
        hit = pick(meta.captions);
        if (hit) lines = await fetchCaption(hit.url);
      } catch { /* biarkan kosong */ }
    }
    if (!lines.length) { json(res, 404, { error: 'caption bahasa itu tidak ada' }); return true; }
    json(res, 200, {
      audio: id, captionLang: hit.base || hit.lang, translated: Boolean(hit.translated), lines,
      source: hit.manual ? 'caption' : 'auto-caption',
    });
    return true;
  }

  // deteksi lirik dari audio yang diunggah user (faster-whisper)
  if (p === '/lyricstyle/api/transcribe' && req.method === 'POST') {
    let body;
    try { body = JSON.parse(await readBody(req, 8 * 1024)); } catch { json(res, 400, { error: 'JSON tidak valid' }); return true; }
    const file = audioOf(String(body.audio || ''));
    if (!file) { json(res, 400, { error: 'audio tidak dikenal' }); return true; }
    try {
      const t = await transcribe(file, {
        start: Math.max(0, Number(body.start) || 0),
        duration: Math.min(300, Math.max(0, Number(body.duration) || 0)),
        lang: String(body.lang || '').slice(0, 8),
      });
      const lines = (t.lines || []).map((l) => ({ t: Math.round((l.t + (Number(body.start) || 0)) * 100) / 100, text: String(l.text) }));
      json(res, 200, { audio: String(body.audio), language: t.language || null, seconds: t.seconds || null, lines });
    } catch (e) {
      json(res, 422, { error: String((e && e.message) || e).slice(0, 200) });
    }
    return true;
  }

  if (p === '/lyricstyle/api/render' && req.method === 'POST') {
    let body;
    try { body = JSON.parse(await readBody(req)); } catch { json(res, 400, { error: 'JSON tidak valid' }); return true; }
    const engine = canonEngine(body.engine ?? body.style_engine);
    const variant = String(body.variant || body.style || '');
    const rawLines = Array.isArray(body.lines) ? body.lines.filter((l) => l && typeof l.t === 'number' && typeof l.text === 'string').sort((a, b) => a.t - b.t).slice(0, 400) : [];
    if (!rawLines.length) { json(res, 400, { error: 'lines kosong' }); return true; }
    // "start" = detik awal lagu yang dipakai; "duration" = panjang video (10-60 detik di app).
    let start = Math.max(0, Math.min(3600, Number(body.start) || 0));
    let asked = Number(body.duration) || 0;
    // alternatif: klien kirim `end` (detik akhir lagu) bukan durasi
    const end = Number(body.end) || 0;
    if (end > start) asked = end - start;
    const maxDur = MAX_DUR[engine] || 120;

    let theme = null, fx = 'none', preset = null;
    if (engine === 'kode') {
      if (!VARIANTS[variant]) { json(res, 400, { error: 'variant tidak dikenal' }); return true; }
      theme = THEMES[String(body.theme || '')] ? String(body.theme) : Object.keys(THEMES)[0];
      fx = FX.some((f) => f.id === body.fx) ? String(body.fx) : 'none';
    } else if (engine === 'sinema') {
      preset = ENRAI_PRESETS.some((x) => x.id === variant) ? variant : 'cinematic';
    } else {
      const lite = await listLiteStyles();
      if (!lite.some((s) => s.id === variant)) { json(res, 400, { error: 'style tidak dikenal' }); return true; }
    }

    // Durasi: kalau lirik yang dikirim lebih panjang dari klip yang diminta,
    // JANGAN dipotong. Video memanjang sampai baris terakhir (dibatasi MAX_DUR)
    // supaya semua lirik yang ditempel benar-benar muncul — dulu klip 30 detik
    // membuat lagu 3 menit cuma tampil 8 baris pertama.
    const firstT = Number(rawLines[0].t) || 0;
    const lastT = Number(rawLines[rawLines.length - 1].t) || 0;
    const secStart = Math.max(start, firstT);
    // Butuh sampai baris terakhir + jeda tahan; ekor penutup kecil saja supaya
    // durasi yang diminta klien tetap dihormati kalau liriknya memang muat.
    const lyricSpan = Math.max(0, lastT - secStart) + 0.9;
    let span = asked > 0 ? asked : (lastT - secStart) + 2.6;
    if (lyricSpan > span) span = lyricSpan;
    let duration = Math.min(maxDur, Math.max(2, Math.round(span * 100) / 100));
    let lines = segmentLines(rawLines, start, duration);
    let adjusted = null;
    // Jendela klip bisa saja tidak berisi satu baris pun (klip digeser ke
    // bagian instrumental, atau waktu lirik beda sumber). Dulu ini tetap
    // dirender → video cuma berisi intro/outro, lirik & judul seolah hilang.
    // Sekarang: pakai lirik dari baris pertama, jangan render video kosong.
    if (!lines.length) {
      const firstLine = rawLines.find((l) => String(l.text).trim());
      if (!firstLine) { json(res, 400, { error: 'lirik kosong' }); return true; }
      start = Math.max(0, Math.round(Number(firstLine.t) * 100) / 100);
      const spanAll = Math.max(0, lastT - start) + 0.9;
      const durAll = Math.min(maxDur, Math.max(2, Math.round(spanAll * 100) / 100));
      duration = durAll;
      lines = segmentLines(rawLines, start, durAll);
      adjusted = { start, duration: durAll, reason: 'tidak ada lirik di klip yang diminta' };
    }
    // Berapa baris yang benar-benar masuk video (dipakai app untuk peringatan).
    const lyricTotal = rawLines.filter((l) => l.t >= start - 0.05).length;
    const truncated = lastT - start > duration + 0.5;
    // opening / ending: teks pembuka di awal segmen, teks penutup 2 detik terakhir.
    const intro = String(body.intro || '').trim().slice(0, 80);
    const outro = String(body.outro || '').trim().slice(0, 80);
    if (intro) lines = [{ t: 0, text: intro }, ...lines.filter((l) => l.t > 1.2)];
    if (outro) lines = [...lines.filter((l) => l.t < duration - 2.4), { t: Math.max(1.5, duration - 2.2), text: outro }];
    if (!lines.length) { json(res, 400, { error: 'tidak ada lirik di segmen itu', hint: 'geser klip ke bagian yang ada liriknya' }); return true; }

    const id = crypto.randomBytes(4).toString('hex').toUpperCase();
    const q = String(body.quality || '720');
    const quality = q === '1080' ? 1080 : q === '360' ? 360 : 720;
    const fpsWanted = [30, 60, 120].includes(Number(body.fps)) ? Number(body.fps) : 30;
    const job = {
      id, engine, variant, theme, fx, preset,
      lines, duration, start,
      lineCount: lines.length, lyricTotal, truncated, adjusted,
      fps: fpsWanted,
      w: quality, h: Math.round(quality * 16 / 9),
      title: String(body.title || 'lirik').slice(0, 40),
      artist: String(body.artist || 'ZaveDown').slice(0, 40),
      state: 'queued', createdAt: Date.now(),
    };
    // Kualitas + fps sekarang bisa dipilih untuk semua engine termasuk sinema
    // (dulu sinema dipaksa 720p30). Render makin mahal di resolusi/fps tinggi,
    // tapi itu pilihan user; tinggi selalu 16:9 dari lebar.
    job.h = Math.round(job.w * 16 / 9);
    const audioPath = audioOf(String(body.audio || ''));
    if (body.audio && !audioPath) { json(res, 400, { error: 'audio tidak dikenal' }); return true; }
    job.audio = audioPath;
    jobs.set(id, job);
    enqueue(job);
    json(res, 202, {
      code: id, engine, duration, lines: lines.length, lyricTotal, truncated, adjusted,
      status: '/lyricstyle/api/status?code=' + id, result: '/lyricstyle/api/result?code=' + id,
      ...(truncated ? { hint: `Sinema 3D dibatasi ${duration} detik; ${lyricTotal - lines.length} baris tidak ikut. Pakai engine Kode untuk lirik penuh.` } : {}),
    });
    return true;
  }

  if (p === '/lyricstyle/api/status' && req.method === 'GET') {
    const job = jobs.get(url.searchParams.get('code') || '');
    if (!job) { json(res, 404, { error: 'kode tidak ditemukan' }); return true; }
    json(res, 200, {
      code: job.id, engine: job.engine, state: job.state, error: job.error || null,
      duration: job.duration, lines: job.lineCount || 0, lyricTotal: job.lyricTotal || 0,
      truncated: !!job.truncated,
      elapsed: Math.round(((job.finishedAt || Date.now()) - (job.startedAt || job.createdAt)) / 1000),
      seconds: job.finishedAt ? Math.round((job.finishedAt - job.startedAt) / 1000) : null,
      progress: jobProgress(job),
    });
    return true;
  }

  if (p === '/lyricstyle/api/result' && (req.method === 'GET' || req.method === 'HEAD')) {
    const job = jobs.get(url.searchParams.get('code') || '');
    if (!job || job.state !== 'done') { json(res, 404, { error: 'belum siap' }); return true; }
    const size = fs.statSync(job.file).size;
    // Nama file = judul video. Karakter yang dilarang di nama file dibuang,
    // dan unicode dikirim lewat filename* supaya HP tidak menyimpan "____.mp4".
    const name = fileSafeName(job.title) + '.mp4';
    const ascii = name.replace(/[^\x20-\x7E]/g, '_').replace(/"/g, '');
    res.writeHead(200, {
      'Content-Type': 'video/mp4', 'Content-Length': size,
      'Content-Disposition': `attachment; filename="${ascii}"; filename*=UTF-8''${encodeURIComponent(name)}`,
    });
    if (req.method === 'HEAD') return res.end(), true;
    fs.createReadStream(job.file).pipe(res);
    return true;
  }

  json(res, 404, { error: 'tidak ada' });
  return true;
}

module.exports = { handle };
