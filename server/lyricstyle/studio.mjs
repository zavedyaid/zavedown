// Renderer studio lirik berbasis browser (tanpa dependensi npm).
//
// Memakai engine asli dari repo sumber:
//   - lytune      : 90 variant x 30 tema x 8 FX (HTML/CSS/JS)
//   - lyricsenrai : 3D VS Code kinetic typography (WebGL2)
//
// Cara kerja: satu halaman studio disajikan dari server statis kecil, lalu
// beberapa Chrome headless (CDP) men-seek timeline dan menangkap frame JPEG.
// Frame digabung ffmpeg + audio asli. Target: 60 detik 720p ≈ 1-2 menit,
// bukan 15-30 menit seperti render per-frame satu proses.
//
// Pemakaian:
//   node studio.mjs job.json
// job.json: { engine, variant, theme, fx, preset, lines:[{t,text}], duration,
//             fps, width, height, audio, out, title, artist, previewAt? }

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ENGINES = path.join(HERE, 'engines');
const CHROME = process.env.CHROME_BIN || '/root/.cache/ms-playwright/chromium-1255/chrome-linux64/chrome';
const FFMPEG = process.env.FFMPEG || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffmpeg';

const clamp01 = (x) => Math.max(0, Math.min(1, x));
const T0 = Date.now();
const tlog = (...a) => { if (process.env.STUDIO_DEBUG) console.error(`[t+${((Date.now() - T0) / 1000).toFixed(1)}s]`, ...a); };
const pad5 = (n) => String(n).padStart(5, '0');

// ── util ────────────────────────────────────────────────────────────────────
function esc(s) {
  return String(s).replace(/\\/g, '\\\\').replace(/`/g, '\\`').replace(/\$/g, '\\$').replace(/\r?\n/g, ' ');
}
function toCamel(slug) {
  const parts = String(slug).toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim().split(/\s+/);
  return (parts[0] || 'track') + parts.slice(1).map((p) => p[0].toUpperCase() + p.slice(1)).join('');
}
const BAYER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5];

async function copyDir(src, dst) {
  fs.mkdirSync(dst, { recursive: true });
  for (const e of fs.readdirSync(src, { withFileTypes: true })) {
    const s = path.join(src, e.name);
    const d = path.join(dst, e.name);
    if (e.isDirectory()) await copyDir(s, d);
    else fs.copyFileSync(s, d);
  }
}

// ── manifest lytune ─────────────────────────────────────────────────────────
function buildLytuneManifest(job) {
  const themesPath = path.join(ENGINES, 'lytune', 'themes.json');
  const allThemes = JSON.parse(fs.readFileSync(themesPath, 'utf8'));
  const base = allThemes[job.theme] || allThemes[Object.keys(allThemes)[0]] || {};
  const art = { ...base, variant: job.variant };
  if (!art.palette) {
    art.palette = { bg: '#070b10', surface: '#0b1118', text: '#e2e8f0', accent: '#38bdf8', secondary_accent: '#f472b6', muted: '#5c6f84' };
  }
  if (!art.typography) art.typography = { font_family: 'mono', size_scale: 1 };
  if (!art.motion) art.motion = { code_language: 'ts' };
  if (job.fx && job.fx !== 'none') art.fx = job.fx;
  art.theme = job.theme || art.theme || 'vscode-neon-tokyo';

  const total = job.duration || 60;
  const lines = (job.lines || []).map((l, i, arr) => ({
    start: Number(l.t) || 0,
    end: i + 1 < arr.length ? Number(arr[i + 1].t) : total,
    text: String(l.text || ''),
  }));
  const fps = Math.max(12, Math.min(120, Number(job.fps) || 30));
  const env = [];
  const beats = [];
  const bpm = 120;
  // Sampel envelope per frame (bukan 0,1 detik): efek yang memakai `energy`
  // (gimbal-3d, beat punch) jadi halus, tidak "kedut" tiap 100 ms.
  const envStep = 1 / fps;
  for (let t = 0; t <= total + 1; t += envStep) {
    const phase = (t * bpm / 60) % 1;
    env.push({ t: Math.round(t * 1000) / 1000, e: Math.round((0.34 + 0.42 * Math.exp(-phase * 6.5)) * 1000) / 1000 });
  }
  for (let b = 0; b < (total * bpm) / 60; b++) beats.push(Math.round(b * (60 / bpm) * 1000) / 1000);

  return {
    track: {
      title: job.title || 'lirik',
      artist: job.artist || 'ZaveDyaID',
      audio_file: 'song.mp3',
      clip_start: 0,
      clip_end: total,
    },
    lyrics: lines,
    audio_analysis: { bpm, energy_envelope: env, beats },
    art_direction: art,
    fps,
  };
}

// ── choreography lyricsenrai ────────────────────────────────────────────────
const ENRAI_PRESETS = {
  cinematic: { darkFx: 0, darkDesat: 0, camBold: 1.0, blurAmount: 1.4, monitorFx: 1.0, accentCol: '#f472b6' },
  dark: { darkFx: 1, darkDesat: 0, camBold: 1.15, blurAmount: 1.5, monitorFx: 0.8, accentCol: '#8b5cf6' },
  bold: { darkFx: 0.35, darkDesat: 0, camBold: 1.6, blurAmount: 1.25, monitorFx: 1.0, accentCol: '#f59e0b' },
};

const PALETTE_ONE_DARK = {
  kw: '#c678dd', fn: '#61afef', obj: '#e06c75', strGold: '#e5c07b', strGreen: '#98c379',
  teal: '#56b6c2', orange: '#d19a66', danger: '#ff5370', white: '#e6edf3', punct: '#8b949e',
  brGold: '#e5c07b', brViolet: '#c678dd', brCyan: '#56b6c2', comment: '#5c6370',
  backing: '#f472b6', gutter: '#2f3644', gutterAct: '#7d8590',
};

function buildEnraiChoreography(job) {
  const preset = ENRAI_PRESETS[job.preset] || ENRAI_PRESETS.cinematic;
  const duration = Math.max(2, Number(job.duration) || 30);
  // fps choreography = fps render (30/60/120): dt spring kamera = 1/META.fps,
  // jadi kalau di-clamp ke 30 sementara render 60/120, gerak kamera Kedut
  // (satu state simpan dipakai 2-4 frame) dan impulse beat salah peta.
  const fps = Math.max(12, Math.min(120, Number(job.fps) || 30));
  const title = job.title || 'lirik';
  const artist = job.artist || 'ZaveDyaID';
  const author = 'ZaveDyaID';
  const fnName = toCamel(title);
  const slug = String(title).toLowerCase().replace(/[^a-z0-9]+/g, '').slice(0, 18) || 'lirik';
  const lines = (job.lines || []).filter((l) => l && typeof l.text === 'string');
  const total = lines.length;

  const meta = {
    title: `${slug}.ts`, artist, author, brandTab: 'zavedown.ts', fnName,
    width: job.width || 720, height: job.height || 1280, fps,
    duration, totalFrames: Math.round(duration * fps), bpm: 120, beatPhase: 0,
    gitBumpAt: Math.round(duration * 0.6 * 100) / 100, errorTimes: [], clearErrorAt: 9999,
    fileIcon: 'TS', langLabel: 'TypeScript', tabIconCol: '#3178c6', tab2IconCol: '#9d174d',
    accentCol: preset.accentCol, moodShift: [9998, 9999], flareWindow: [9996, 9997, 9998, 9999],
    highlightWord: '', highlightAt: 9999, blurAmount: preset.blurAmount, monitorFx: preset.monitorFx,
    darkFx: preset.darkFx, darkDesat: preset.darkDesat, camBold: preset.camBold,
    scrollKeepRow: 12, seed: 2026,
  };

  // Tiap baris lirik jadi satu baris kode yang "diketik"; dua baris terakhir
  // ditahan lebih lama supaya outro tidak kosong.
  const out = [];
  out.push({ num: '01', indent: 0, tokens: [
    { text: 'export ', color: 'kw', t0: 0.0, t1: 0.12 },
    { text: 'async ', color: 'kw', t0: 0.12, t1: 0.2 },
    { text: 'function ', color: 'kw', t0: 0.2, t1: 0.32 },
    { text: fnName, color: 'fn', t0: 0.32, t1: 0.5 },
    { text: '(', color: 'brGold', t0: 0.5, t1: 0.56 },
    { text: 'you', color: 'obj', t0: 0.56, t1: 0.66 },
    { text: ') ', color: 'brGold', t0: 0.66, t1: 0.72 },
    { text: '{', color: 'brViolet', t0: 0.72, t1: 0.8 },
  ] });

  const starts = [];
  const LINE_MAX = 16;   // karakter lirik per baris editor: 16 char = 144 world unit, muat di 9:16 pada dist 620
  const chunkText = (s) => {
    const words = String(s).split(/\s+/).filter(Boolean);
    const outChunks = [];
    let cur = '';
    for (const w of words) {
      const next = cur ? cur + ' ' + w : w;
      if (next.length > LINE_MAX && cur) { outChunks.push(cur); cur = w; }
      else cur = next;
    }
    if (cur) outChunks.push(cur);
    return outChunks.length ? outChunks : [''];
  };
  lines.forEach((l, i) => {
    const t0 = Number(l.t) || 0;
    const t1 = i + 1 < lines.length ? Number(lines[i + 1].t) : duration;
    const span = Math.max(0.6, t1 - t0);
    // Lirik panjang dipecah jadi beberapa baris editor. Dulu satu baris lirik
    // 40-90 karakter dipaksa jadi satu baris kode, jadi teksnya keluar frame
    // di kanan pada kamera macro — sumber "teks kepotong" yang user keluhkan.
    const chunks = chunkText(String(l.text));
    const per = span / chunks.length;
    chunks.forEach((chunk, k) => {
      const c0 = t0 + k * per;
      const c1 = c0 + per;
      const typingEnd = Math.min(c1 - 0.15, c0 + Math.max(0.7, per * 0.62));
      out.push({
        num: String(out.length).padStart(2, '0'),
        indent: 2,
        reflection: i % 3 === 1 && k === 0,
        tokens: [
          { text: 'await ', color: 'kw', t0: c0, t1: c0 + 0.14 },
          { text: 'say', color: 'fn', t0: c0 + 0.14, t1: c0 + 0.24 },
          { text: '(`', color: 'punct', t0: c0 + 0.24, t1: c0 + 0.3 },
          { text: chunk, color: 'strGold', t0: c0 + 0.3, t1: Math.max(c0 + 0.6, typingEnd), hero: 1.0 },
          { text: '`);', color: 'brGold', t0: Math.max(c0 + 0.62, typingEnd), t1: Math.max(c0 + 0.7, typingEnd) + 0.1 },
        ],
      });
    });
    starts.push(t0);
  });
  out.push({ num: String(out.length).padStart(2, '0'), indent: 0, tokens: [
    { text: '}', color: 'brViolet', t0: Math.max(0, duration - 0.9), t1: Math.max(0.2, duration - 0.5) },
  ] });

  // Kamera: pola bergantian supaya tidak monoton, seed tetap per judul.
  // Jarak dipilih supaya SELURUH monitor (IDE 640x768 world unit) masuk frame
  // dengan margin: d ≈ 768 / (2*tan(fov/2)) ≈ 900-1000. Versi lama memakai
  // 280-480 (macro) sehingga teks di kanan keluar frame dan separuh bawah hitam.
  const seed = crypto.createHash('sha1').update(`${title}|${job.preset || 'cinematic'}`).digest();
  const curvePool = ['snapOut', 'float', 'zolly', 'whip'];
  const bold = clamp01((preset.camBold - 1) / 0.7);          // 0 = kalem, 1 = bold
  // Jarak kamera: jendela editor 640 x 768 world unit, jadi d = 768 / (2*tan(fov/2))
  // ≈ 1025 untuk seluruh monitor. Dipakai 960 (sedikit lebih dekat supaya baris
  // kode masih besar di 9:16) — pada 352 (nilai lama) hanya ~1/4 atas monitor
  // yang kelihatan: teks kepotong kanan + separuh bawah frame hitam.
  // STUDIO_DIST hanya untuk tuning: satu frame preview per nilai, tanpa render penuh.
  const distEnv = Number(process.env.STUDIO_DIST);
  const baseDist = (Number.isFinite(distEnv) && distEnv > 0 ? distEnv : 620) - bold * 40;
  const distJit = 14 + bold * 14;
  // trackX = seberapa jauh kamera ikut kursor. Dulu 0.12-0.34: kamera ikut geser
  // ke ujung baris panjang sehingga awal kalimat keluar frame kiri.
  const trackEnv = Number(process.env.STUDIO_TRACK);
  const trackBase = Number.isFinite(trackEnv) && trackEnv >= 0 ? trackEnv : 0.08;
  const yawAmp = 0.05 + bold * 0.16;
  const pitchAmp = 0.02 + bold * 0.08;
  const rollAmp = 0.012 + bold * 0.05;
  const fovBase = 41 - bold * 4;
  const shots = [{ t: 0, dist: baseDist + 60, yaw: yawAmp * 0.8, pitch: -pitchAmp * 0.5, roll: rollAmp, fov: fovBase + 2, trackX: 0.08, panBiasX: -6, panBiasY: 6, curve: 'snapOut' }];
  const step = Math.max(3.2, duration / Math.max(3, Math.min(10, Math.round(duration / 4.5))));
  let k = 0;
  for (let t = 0.8; t < duration - 0.2; t += step, k++) {
    const r = seed[k % seed.length] / 255;
    const r2 = seed[(k + 5) % seed.length] / 255;
    shots.push({
      t: Math.round(t * 100) / 100,
      dist: Math.round(baseDist + (r - 0.5) * 2 * distJit),
      yaw: Math.round((r2 * 2 - 1) * yawAmp * 100) / 100,
      pitch: Math.round((r * 2 - 1) * pitchAmp * 100) / 100,
      roll: Math.round((r2 * 2 - 1) * rollAmp * 100) / 100,
      fov: Math.round(fovBase + r2 * 3),
      trackX: Math.round((trackBase + r * 0.06) * 100) / 100,
      panBiasX: Math.round((r2 - 0.5) * 10),
      panBiasY: Math.round((r - 0.5) * 8),
      curve: curvePool[k % curvePool.length],
    });
  }
  shots.push({ t: duration, dist: baseDist + 60, yaw: -yawAmp * 0.7, pitch: pitchAmp * 0.4, roll: -rollAmp * 0.6, fov: fovBase + 2, trackX: 0.08, panBiasX: -4, panBiasY: 4, curve: 'float' });

  const impacts = starts.slice(0, 12).map((t, i) => ({ t: Math.max(0.25, t), s: Math.round((0.85 + (i % 3) * 0.15) * 100) / 100 }));

  const logs = [
    { t0: 0.15, t1: 0.6, prefix: 'zavedown@dev ', pCol: '#98c379', text: `~/${slug} (main*) $ bun run ${slug}.ts`, col: '#d1d5db' },
    { t0: Math.max(1.5, duration - 2.6), t1: Math.max(2.0, duration - 2.1), prefix: '✓ ', pCol: '#98c379', text: `compiled · ${total} lyrics · 0 errors`, col: '#98c379' },
  ];

  return `// Dibuat otomatis oleh ZaveDown Studio Lirik (engine lyricsenrai by enraidev).
export const META = ${JSON.stringify(meta, null, 1)};
export const PALETTE = ${JSON.stringify(PALETTE_ONE_DARK, null, 1)};
export const EXPLORER_FILES = ${JSON.stringify([
    { indent: 1, icon: '▾', iconCol: '#9ca3af', name: 'src', col: '#cbd5e1' },
    { indent: 2, icon: 'TS', iconCol: '#3178c6', name: meta.title, col: '#f0f6fc', active: true, git: 'M' },
    { indent: 2, icon: 'TS', iconCol: '#56b6c2', name: meta.brandTab, col: '#9ca3af' },
    { indent: 2, icon: 'TS', iconCol: '#3178c6', name: 'memories.d.ts', col: '#8b949e' },
    { indent: 1, icon: '{}', iconCol: '#e5c07b', name: 'package.json', col: '#8b949e' },
    { indent: 1, icon: 'M↓', iconCol: '#61afef', name: 'README.md', col: '#8b949e' },
  ], null, 1)};
export const TERMINAL_LOGS = ${JSON.stringify(logs, null, 1)};
export const IMPACT_TIMES = ${JSON.stringify(impacts, null, 1)};
export const ERROR_GLITCH_WINDOWS = [];
export const RACK_FOCUS_WINDOWS = ${JSON.stringify([
    { t0: 0.0, t1: 0.48, shift: 56.0, mode: 'intro' },
    { t0: Math.max(0.5, duration - 1.6), t1: duration, shift: 68.0, mode: 'outro' },
  ], null, 1)};
export const CAMERA_SHOTS = ${JSON.stringify(shots, null, 1)};
export const LINES = ${JSON.stringify(out, null, 1)};
`;
}

function buildEnvelopes(job) {
  // Sama seperti choreography: panjang array envelope harus = duration * fps
  // render, karena engine meng-indeks kick/vocal dengan nomor frame (f).
  const fps = Math.max(12, Math.min(120, Number(job.fps) || 30));
  const n = Math.max(120, Math.round((job.duration || 30) * fps));
  const beat = 60 / 120;
  const kick = [];
  for (let f = 0; f < n; f++) {
    const t = f / fps;
    const phase = (((t % beat) + beat) % beat) / beat;
    kick.push(Number(Math.exp(-phase * 6.5).toFixed(4)));
  }
  const vocal = kick.map((v) => Number((v * 0.66).toFixed(4)));
  return { kick_120hz: kick, vocal_120hz: vocal, bass: kick, rms: vocal };
}

// ── static server ───────────────────────────────────────────────────────────
function staticServer(root) {
  const types = {
    '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
    '.mjs': 'text/javascript; charset=utf-8', '.json': 'application/json', '.mp3': 'audio/mpeg', '.m4a': 'audio/mp4',
    '.ttf': 'font/ttf', '.woff2': 'font/woff2', '.png': 'image/png', '.jpg': 'image/jpeg', '.svg': 'image/svg+xml',
  };
  return http.createServer((req, res) => {
    const p = decodeURIComponent(new URL(req.url, 'http://x').pathname);
    const file = path.join(root, p === '/' ? 'index.html' : p.replace(/^\/+/, ''));
    if (!file.startsWith(root) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
      res.writeHead(404).end('not found');
      return;
    }
    res.writeHead(200, { 'Content-Type': types[path.extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
    fs.createReadStream(file).pipe(res);
  });
}

// ── CDP ─────────────────────────────────────────────────────────────────────
class CDP {
  constructor(ws) {
    this.ws = ws; this.id = 0; this.pending = new Map();
    ws.addEventListener('message', (ev) => {
      const m = JSON.parse(ev.data);
      if (m.id && this.pending.has(m.id)) {
        const { resolve, reject } = this.pending.get(m.id);
        this.pending.delete(m.id);
        if (m.error) reject(new Error(JSON.stringify(m.error))); else resolve(m.result);
      }
    });
  }
  send(method, params = {}) {
    const id = ++this.id;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
}

// Port debug dicari bebas tiap render. Sebelumnya dipaku 9600+i: dua render
// yang jalan bersamaan (mis. warm preview + render asli) berebut port yang
// sama, Chrome kedua menempel ke instance pertama, lalu tangkapan layarnya
// jadi milik render lain — itu sebabnya beberapa preview identik.
function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const p = srv.address().port;
      srv.close(() => resolve(p));
    });
  });
}

async function launchChrome(port, profileDir, extraArgs = []) {
  fs.mkdirSync(profileDir, { recursive: true });
  tlog('launch chrome', port);
  const proc = spawn(CHROME, [
    '--headless=new', '--no-sandbox', '--hide-scrollbars', '--mute-audio', '--no-first-run',
    '--disable-dev-shm-usage', '--force-device-scale-factor=1', '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
    // Profil terpisah wajib: profil bawaan dipakai bersama, jadi Chrome kedua
    // hanya jadi tab di instance pertama (prosesnya langsung mati).
    `--user-data-dir=${profileDir}`,
    ...extraArgs, `--remote-debugging-port=${port}`, 'about:blank',
    // Di box ini tidak ada D-Bus/NetworkManager: Chrome menunggu ~25 detik
    // jawaban NetworkManager sebelum request pertama (bukan bug renderer kami).
    // Bus yang tidak bisa dihubungi membuat Chrome langsung lanjut.
  ], { stdio: 'ignore', env: { ...process.env, DBUS_SESSION_BUS_ADDRESS: process.env.STUDIO_DBUS || 'disabled:' } });
  for (let i = 0; i < 150; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/json/version`);
      if (r.ok) { tlog('chrome siap'); return proc; }
    } catch { /* belum siap */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  proc.kill('SIGKILL');
  throw new Error('Chrome headless gagal start');
}

async function openStudio(port, profileDir, url, readyExpr, width, height, extraArgs) {
  const proc = await launchChrome(port, profileDir, extraArgs);
  const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
  const page = list.find((t) => t.type === 'page');
  if (!page) throw new Error('tab Chrome tidak ada');
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((r, j) => { ws.addEventListener('open', r, { once: true }); ws.addEventListener('error', j, { once: true }); });
  const cdp = new CDP(ws);
  await cdp.send('Page.enable');
  await cdp.send('Runtime.enable');
  if (process.env.STUDIO_DEBUG) {
    ws.addEventListener('message', (ev) => {
      const m = JSON.parse(ev.data);
      if (m.method === 'Runtime.consoleAPICalled') {
        const a = (m.params.args || []).map((x) => x.value ?? x.description).join(' ');
        if (m.params.type === 'error' || m.params.type === 'warning') console.error('[page]', m.params.type, a);
      }
      if (m.method === 'Runtime.exceptionThrown') console.error('[page-exc]', JSON.stringify(m.params.exceptionDetails.text), JSON.stringify(m.params.exceptionDetails.exception && m.params.exceptionDetails.exception.description));
    });
  }
  await cdp.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: true });
  tlog('navigate');
  await cdp.send('Page.navigate', { url });
  let ok = false;
  for (let i = 0; i < 300; i++) {
    const r = await cdp.send('Runtime.evaluate', { expression: readyExpr, returnByValue: true });
    if (r.result && r.result.value) { ok = true; tlog('studio siap');  break; }
    await new Promise((r2) => setTimeout(r2, 120));
  }
  if (!ok) {
    const err = await cdp.send('Runtime.evaluate', { expression: 'window.__studioError || document.title', returnByValue: true });
    ws.close(); proc.kill('SIGKILL');
    throw new Error('studio tidak siap: ' + JSON.stringify(err.result && err.result.value));
  }
  return { proc, ws, cdp };
}

async function renderFrames(opts) {
  const { serveDir, query, readyExpr, seekExpr, width, height, fps, total, outDir, workers, extraArgs } = opts;
  fs.rmSync(outDir, { recursive: true, force: true });
  fs.mkdirSync(outDir, { recursive: true });
  const server = staticServer(serveDir);
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const port = server.address().port;
  const W = Math.max(1, Math.min(workers, 4));
  const per = Math.ceil(total / W);
  const started = Date.now();
  const jobs = [];
  for (let i = 0; i < W; i++) {
    const first = i * per;
    const last = Math.min(total, first + per);
    if (first >= last) continue;
    jobs.push((async () => {
      const cdpPort = await freePort();
      const profileDir = path.join(path.dirname(outDir), `chrome-${i}-${crypto.randomBytes(3).toString('hex')}`);
      const { proc, ws, cdp } = await openStudio(cdpPort, profileDir, `http://127.0.0.1:${port}/index.html?${query}`, readyExpr, width, height, extraArgs);
      try {
        for (let f = first; f < last; f++) {
          await cdp.send('Runtime.evaluate', { expression: seekExpr(f / fps) });
          // Tunggu satu frame benar-benar dilukis: tanpa ini tangkapan bisa
          // masih frame lama, jadi preview beda gaya tampak sama.
          await cdp.send('Runtime.evaluate', {
            expression: 'new Promise((r)=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(1))))',
            awaitPromise: true, returnByValue: true,
          });
          const grab = async () => {
            const shot = await cdp.send('Page.captureScreenshot', { format: 'jpeg', quality: 90 });
            return Buffer.from(shot.data, 'base64');
          };
          const t1 = Date.now();
          const buf = await grab();
          tlog('frame', f, (Date.now() - t1) + 'ms');
          fs.writeFileSync(path.join(outDir, `frame_${pad5(f)}.jpg`), buf);
        }
      } finally {
        ws.close(); proc.kill('SIGKILL');
        // Chrome masih menulis profilnya saat SIGKILL; rm langsung bisa
        // ENOTEMPTY dan dulu MEMATIKAN seluruh render (preview Sinema jadi
        // tiga gambar hitam identik). Tunggu exit lalu bersihkan dengan retry,
        // dan kegagalan bersih-bersih tidak boleh menggagalkan hasil render.
        await new Promise((r) => {
          if (proc.exitCode !== null) return r();
          const t = setTimeout(r, 3000);
          if (t.unref) t.unref();
          proc.once('exit', () => { clearTimeout(t); r(); });
        });
        try {
          fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
        } catch { /* sisa profil dihapus saat spool dibersihkan */ }
      }
    })());
  }
  await Promise.all(jobs);
  server.close();
  return { seconds: (Date.now() - started) / 1000, workers: W };
}

// ── main ────────────────────────────────────────────────────────────────────
const jobFile = process.argv[2];
if (!jobFile) { console.error('pakai: node studio.mjs job.json'); process.exit(2); }
const job = JSON.parse(fs.readFileSync(jobFile, 'utf8'));

// Enrai memakai integrator spring kamera yang meledak (NaN -> frame hitam)
// kalau dt terlalu besar: di 12 fps simulasi sudah rusak setelah ~1,4 detik.
// App selalu men-render >= 30 fps, tapi thumbnail dulu diminta 12 fps sehingga
// ketiga preset Sinema tertangkap sebagai JPEG 3 KB yang sama.
const fpsMin = String(job.engine) === 'enrai' ? 30 : 12;
const fps = Math.max(fpsMin, Math.min(120, Number(job.fps) || 30));
const width = Number(job.width) || 720;
const height = Number(job.height) || 1280;
const duration = Math.max(1, Number(job.duration) || 15);
const workers = Math.max(1, Math.min(4, Number(job.workers) || 2));
const previewMode = !!job.preview;
const total = previewMode ? 1 : Math.round(duration * fps);
const previewAt = Number(job.previewAt) || Math.min(5, duration / 2);
const workRoot = path.dirname(job.out);
const serveDir = path.join(workRoot, 'studio');
fs.rmSync(serveDir, { recursive: true, force: true });

const engine = String(job.engine || 'lytune');
const startedAt = Date.now();

if (engine === 'lytune') {
  await copyDir(path.join(ENGINES, 'lytune'), serveDir);
  fs.writeFileSync(path.join(serveDir, 'song_manifest.json'), JSON.stringify(buildLytuneManifest(job)));
  if (job.audio && fs.existsSync(job.audio)) fs.copyFileSync(job.audio, path.join(serveDir, 'song.mp3'));
  const q = new URLSearchParams({
    render: '1', variant: job.variant || 'vscode-cinema', theme: job.theme || 'vscode-neon-tokyo', fx: job.fx || 'none',
  });
  const res = await renderFrames({
    serveDir, query: q.toString(),
    readyExpr: '!!(window.__LYRIC_STUDIO__ && window.__LYRIC_STUDIO__.ready)',
    seekExpr: (t) => `window.__LYRIC_STUDIO__.seekTo(${(previewMode ? previewAt : t).toFixed(5)})`,
    width, height, fps, total, workers,
    outDir: path.join(workRoot, 'frames'),
  });
  console.error(`[lytune] ${total} frame, ${res.workers} worker, ${res.seconds.toFixed(1)}s`);
} else if (engine === 'enrai') {
  await copyDir(path.join(ENGINES, 'enrai'), serveDir);
  fs.mkdirSync(path.join(serveDir, 'assets'), { recursive: true });
  fs.writeFileSync(path.join(serveDir, 'choreography.js'), buildEnraiChoreography({ ...job, fps, width, height, duration }));
  fs.writeFileSync(path.join(serveDir, 'assets', 'edit_envelopes.json'), JSON.stringify(buildEnvelopes({ duration, fps })));
  if (job.audio && fs.existsSync(job.audio)) fs.copyFileSync(job.audio, path.join(serveDir, 'assets', 'edit.mp3'));
  const res = await renderFrames({
    serveDir, query: `capture=1&w=${width}&h=${height}`,
    readyExpr: '!!(window.webContentStudio && window.webContentStudio.ready)',
    seekExpr: (t) => `window.__seek(${(previewMode ? previewAt : t).toFixed(5)})`,
    width, height, fps, total, workers,
    // SwiftShader: WebGL2 tanpa GPU fisik.
    extraArgs: ['--use-gl=angle', '--use-angle=swiftshader', '--enable-unsafe-swiftshader'],
    outDir: path.join(workRoot, 'frames'),
  });
  console.error(`[enrai] ${total} frame, ${res.workers} worker, ${res.seconds.toFixed(1)}s`);
} else {
  throw new Error('engine tidak dikenal: ' + engine);
}

const framesDir = path.join(workRoot, 'frames');
if (previewMode) {
  const src = path.join(framesDir, 'frame_00000.jpg');
  if (!fs.existsSync(src)) { console.error('preview: frame tidak ada'); process.exit(1); }
  fs.mkdirSync(path.dirname(job.preview), { recursive: true });
  fs.copyFileSync(src, job.preview);
  fs.rmSync(framesDir, { recursive: true, force: true });
  fs.rmSync(serveDir, { recursive: true, force: true });
  console.error(`[studio] preview ${job.preview}`);
  process.exit(0);
}
const audioStart = Math.max(0, Number(job.start) || 0);
const audioArgs = job.audio && fs.existsSync(job.audio)
  ? [...(audioStart > 0 ? ['-ss', audioStart.toFixed(3)] : []), '-i', job.audio,
     '-t', duration.toFixed(3), '-map', '0:v', '-map', '1:a', '-c:a', 'aac', '-b:a', '160k', '-shortest']
  : [];
const ff = spawn(FFMPEG, [
  '-y', '-loglevel', 'error', '-framerate', String(fps), '-i', path.join(framesDir, 'frame_%05d.jpg'),
  ...audioArgs, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '20', '-pix_fmt', 'yuv420p',
  '-movflags', '+faststart', job.out,
], { stdio: 'inherit' });
const code = await new Promise((r) => ff.on('close', r));
fs.rmSync(framesDir, { recursive: true, force: true });
fs.rmSync(serveDir, { recursive: true, force: true });
if (code !== 0) { console.error('ffmpeg gagal', code); process.exit(1); }
console.error(`[studio] selesai ${job.out} ${((Date.now() - startedAt) / 1000).toFixed(1)}s`);
