'use strict';
// Studio Lirik v3 — tiga engine:
//   lytune : 90 variant x 30 tema x 8 FX, dirender di Chrome headless (studio.mjs)
//   enrai  : 3D VS Code kinetic typography (lyricsenrai), WebGL, berat
//   lite   : renderer PIL lama (36 style, paling cepat)
// Job disimpan di spool, render jalan di background, klien polling status.
const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const crypto = require('node:crypto');

const DIR = path.join(__dirname, 'lyricstyle');
const ENGINES_DIR = path.join(DIR, 'engines');
const SPOOL = path.join(__dirname, '.spool', 'lyricstyle');
const PREVIEWS = path.join(SPOOL, '_previews');
const AUDIO_DIR = path.join(SPOOL, '_audio');
const FFMPEG = process.env.FFMPEG || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffmpeg';
const FFPROBE = process.env.FFPROBE || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffprobe';
const PY = process.env.LYRIC_PY || '/root/.hermes/tools/python-3.14.9+20261021-linux-x64/bin/python3';
const PY_SITE = process.env.LYRIC_SITE || '/root/.hermes/installs/8a4017c4cabfe15f/environments/392ac47c1307469b82c471e691a25510/venv/lib/python3.14/site-packages';
const PY_ENV = { ...process.env, PYTHONPATH: PY_SITE, PYTHONNOUSERSITE: '1' };
const NODE = process.env.NODE_BIN || process.execPath;
const STUDIO = path.join(DIR, 'studio.mjs');

const MAX_DUR = { lytune: 120, enrai: 10, lite: 120 };
const MAX_AUDIO = 32 * 1024 * 1024;
const KEEP_MS = 2 * 60 * 60 * 1000;
const jobs = new Map();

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
  { id: 'cinematic', name: 'Cinematic', description: 'Monitor OLED melengkung, kamera kalem, glow tipis — setelan bawaan repo.' },
  { id: 'dark', name: 'Dark aesthetic', description: 'Grade gelap, vignette tebal, kontras dingin.' },
  { id: 'bold', name: 'Bold handheld', description: 'Kamera lebih agresif, punch lebih keras, framing berani.' },
];

function lytuneVariants() {
  return Object.entries(VARIANTS).map(([id, v]) => ({
    id,
    name: v.name || id,
    description: String(v.description || '').slice(0, 220),
    best_for: Array.isArray(v.best_for) ? v.best_for.slice(0, 6) : [],
  }));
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
    { id: 'lytune', label: 'Lytune', variants: lytuneVariants(), themes: lytuneThemes(), fx: FX },
    { id: 'enrai', label: 'Enrai 3D', variants: ENRAI_PRESETS, themes: [], fx: [] },
    { id: 'lite', label: 'Cepat', variants: lite, themes: [], fx: [] },
  ];
}

// ── preview ────────────────────────────────────────────────────────────────
const previewBusy = new Map();
function previewKey(engine, variant, theme) {
  return `${engine}-${variant}${theme ? '-' + theme : ''}`.replace(/[^a-zA-Z0-9._-]/g, '_');
}

async function buildPreview(engine, variant, theme) {
  const key = previewKey(engine, variant, theme);
  const file = path.join(PREVIEWS, key + '.jpg');
  if (fs.existsSync(file)) return file;
  if (previewBusy.has(key)) return previewBusy.get(key);
  const task = (async () => {
    fs.mkdirSync(PREVIEWS, { recursive: true });
    const work = path.join(SPOOL, '_prev-' + key);
    fs.rmSync(work, { recursive: true, force: true });
    fs.mkdirSync(work, { recursive: true });
    const job = {
      engine, variant, theme, fx: 'none', preset: variant,
      title: 'about you', artist: 'the 1975', duration: 12, fps: 12,
      width: 480, height: 854, workers: 1, audio: null,
      lines: [
        { t: 0, text: 'Do you think I have' },
        { t: 4, text: 'forgotten?' },
        { t: 8, text: 'Ohh I wanna know' },
      ],
      out: path.join(work, 'preview.mp4'),
      preview: file,
      previewAt: 5.5,
    };
    if (engine === 'lite') {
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
function startLite(job) {
  const dir = path.join(SPOOL, job.id);
  fs.mkdirSync(dir, { recursive: true });
  const linesPath = path.join(dir, 'lines.json');
  fs.writeFileSync(linesPath, JSON.stringify(job.lines));
  const script = `import sys,json,os;sys.path.insert(0,sys.argv[1]);from render_video import render
lines=json.load(open(sys.argv[2]))
rc=render(lines,sys.argv[3],sys.argv[4],float(sys.argv[5]),fps=int(sys.argv[6]),W=int(sys.argv[7]),H=int(sys.argv[8]),title=sys.argv[9],audio=(sys.argv[10] or None))
sys.exit(rc)`;
  const outPath = path.join(dir, 'out.mp4');
  const args = ['-c', script, DIR, linesPath, job.variant, outPath, String(job.duration), String(job.fps), String(job.w), String(job.h), job.title || 'lirik', job.audio || ''];
  job.state = 'rendering'; job.startedAt = Date.now();
  const p = spawn(PY, args, { env: { ...PY_ENV, FFMPEG } });
  let err = '';
  p.stderr.on('data', (d) => (err += d));
  p.on('close', (code) => finishJob(job, code, outPath, err));
}

function startStudio(job) {
  const dir = path.join(SPOOL, job.id);
  fs.mkdirSync(dir, { recursive: true });
  const outPath = path.join(dir, 'out.mp4');
  const jobFile = path.join(dir, 'studio-job.json');
  fs.writeFileSync(jobFile, JSON.stringify({
    engine: job.engine,
    variant: job.variant,
    theme: job.theme,
    fx: job.fx,
    preset: job.preset || job.variant,
    title: job.title,
    artist: job.artist,
    duration: job.duration,
    fps: job.fps,
    width: job.w,
    height: job.h,
    workers: job.engine === 'enrai' ? 2 : 2,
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

function finishJob(job, code, outPath, err) {
  job.finishedAt = Date.now();
  if (code === 0 && fs.existsSync(outPath)) { job.state = 'done'; job.file = outPath; }
  else { job.state = 'error'; job.error = (err || '').slice(-400) || ('exit ' + code); }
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
    json(res, 200, { engines: await catalog() });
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
    if (!['lytune', 'enrai', 'lite'].includes(engine)) { json(res, 404, { error: 'engine tidak dikenal' }); return true; }
    let file;
    try { file = await buildPreview(engine, variant, theme); } catch { file = null; }
    if (!file || !fs.existsSync(file)) { json(res, 404, { error: 'preview gagal' }); return true; }
    const size = fs.statSync(file).size;
    res.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': size, 'Cache-Control': 'public, max-age=86400', 'Access-Control-Allow-Origin': '*' });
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
    res.writeHead(200, { 'Content-Type': 'audio/mpeg', 'Content-Length': size, 'Accept-Ranges': 'none', 'Access-Control-Allow-Origin': '*' });
    fs.createReadStream(file).pipe(res);
    return true;
  }

  if (p === '/lyricstyle/api/render' && req.method === 'POST') {
    let body;
    try { body = JSON.parse(await readBody(req)); } catch { json(res, 400, { error: 'JSON tidak valid' }); return true; }
    const engine = ['lytune', 'enrai', 'lite'].includes(body.engine) ? body.engine : 'lite';
    const variant = String(body.variant || '');
    const lines = Array.isArray(body.lines) ? body.lines.filter((l) => l && typeof l.t === 'number' && typeof l.text === 'string').slice(0, 200) : [];
    if (!lines.length) { json(res, 400, { error: 'lines kosong' }); return true; }

    let theme = null, fx = 'none', preset = null;
    if (engine === 'lytune') {
      if (!VARIANTS[variant]) { json(res, 400, { error: 'variant tidak dikenal' }); return true; }
      theme = THEMES[String(body.theme || '')] ? String(body.theme) : Object.keys(THEMES)[0];
      fx = FX.some((f) => f.id === body.fx) ? String(body.fx) : 'none';
    } else if (engine === 'enrai') {
      preset = ENRAI_PRESETS.some((x) => x.id === variant) ? variant : 'cinematic';
    } else {
      const lite = await listLiteStyles();
      if (!lite.some((s) => s.id === variant)) { json(res, 400, { error: 'style tidak dikenal' }); return true; }
    }

    const maxDur = MAX_DUR[engine] || 120;
    const duration = Math.min(maxDur, Math.max(1, Number(body.duration) || (lines[lines.length - 1].t + 4)));
    const id = crypto.randomBytes(4).toString('hex').toUpperCase();
    const quality = body.quality === '1080' ? 1080 : 720;
    const job = {
      id, engine, variant, theme, fx, preset,
      lines, duration,
      fps: body.fps === 60 ? 60 : 30,
      w: quality, h: quality === 1080 ? 1920 : 1280,
      title: String(body.title || 'lirik').slice(0, 40),
      artist: String(body.artist || 'ZaveDyaID').slice(0, 40),
      state: 'queued', createdAt: Date.now(),
    };
    // Enrai 3D tanpa GPU: 1080p terlalu mahal, kunci di 720p.
    if (engine === 'enrai') { job.w = 720; job.h = 1280; job.fps = Math.min(job.fps, 30); }
    job.h = job.w === 1080 ? 1920 : 1280;
    const audioPath = audioOf(String(body.audio || ''));
    if (body.audio && !audioPath) { json(res, 400, { error: 'audio tidak dikenal' }); return true; }
    job.audio = audioPath;
    jobs.set(id, job);
    if (engine === 'lite') startLite(job); else startStudio(job);
    json(res, 202, { code: id, engine, status: '/lyricstyle/api/status?code=' + id, result: '/lyricstyle/api/result?code=' + id });
    return true;
  }

  if (p === '/lyricstyle/api/status' && req.method === 'GET') {
    const job = jobs.get(url.searchParams.get('code') || '');
    if (!job) { json(res, 404, { error: 'kode tidak ditemukan' }); return true; }
    json(res, 200, {
      code: job.id, engine: job.engine, state: job.state, error: job.error || null,
      elapsed: Math.round(((job.finishedAt || Date.now()) - (job.startedAt || job.createdAt)) / 1000),
      seconds: job.finishedAt ? Math.round((job.finishedAt - job.startedAt) / 1000) : null,
    });
    return true;
  }

  if (p === '/lyricstyle/api/result' && (req.method === 'GET' || req.method === 'HEAD')) {
    const job = jobs.get(url.searchParams.get('code') || '');
    if (!job || job.state !== 'done') { json(res, 404, { error: 'belum siap' }); return true; }
    const size = fs.statSync(job.file).size;
    res.writeHead(200, { 'Content-Type': 'video/mp4', 'Content-Length': size, 'Content-Disposition': `attachment; filename="${job.title}.mp4"` });
    if (req.method === 'HEAD') return res.end(), true;
    fs.createReadStream(job.file).pipe(res);
    return true;
  }

  json(res, 404, { error: 'tidak ada' });
  return true;
}

module.exports = { handle };
