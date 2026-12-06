'use strict';
// Studio Lirik v2 (proxy render): job disimpan di spool, render jalan di
// background lewat python (lyricstyle/render_video.py). Tanpa dependensi npm.
const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const crypto = require('node:crypto');

const DIR = path.join(__dirname, 'lyricstyle');
const SPOOL = path.join(__dirname, '.spool', 'lyricstyle');
const FFMPEG = process.env.FFMPEG || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffmpeg';
const PY = process.env.LYRIC_PY || '/root/.hermes/tools/python-3.14.9+20261021-linux-x64/bin/python3';
// Service systemd tidak mewarisi PYTHONPATH sesi shell; PIL ada di site-packages venv hermes.
const PY_SITE = process.env.LYRIC_SITE || '/root/.hermes/installs/8a4017c4cabfe15f/environments/392ac47c1307469b82c471e691a25510/venv/lib/python3.14/site-packages';
const PY_ENV = { ...process.env, PYTHONPATH: PY_SITE, PYTHONNOUSERSITE: '1' };
const MAX_DUR = 120;
const KEEP_MS = 2 * 60 * 60 * 1000; // hasil disimpan 2 jam
const jobs = new Map();

// Buang job lama dari memori + disk supaya spool tidak menumpuk.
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
function listStyles() {
  const out = spawn(PY, ['-c', 'import sys,json;sys.path.insert(0,sys.argv[1]);from styles import catalog;print(json.dumps(catalog()))', DIR], { env: PY_ENV });
  return new Promise((resolve) => {
    let s = ''; out.stdout.on('data', (d) => (s += d));
    out.on('close', () => { try { resolve(JSON.parse(s)); } catch { resolve([]); } });
  });
}

function startRender(job) {
  const dir = path.join(SPOOL, job.id);
  fs.mkdirSync(dir, { recursive: true });
  const linesPath = path.join(dir, 'lines.json');
  fs.writeFileSync(linesPath, JSON.stringify(job.lines));
  const script = `import sys,json,os;sys.path.insert(0,sys.argv[1]);from render_video import render
lines=json.load(open(sys.argv[2]))
rc=render(lines,sys.argv[3],sys.argv[4],float(sys.argv[5]),fps=int(sys.argv[6]),W=int(sys.argv[7]),H=int(sys.argv[8]),title=sys.argv[9])
sys.exit(rc)`;
  const outPath = path.join(dir, 'out.mp4');
  const args = ['-c', script, DIR, linesPath, job.style, outPath, String(job.duration), String(job.fps), String(job.w), String(job.h), job.title || 'lirik'];
  job.state = 'rendering'; job.startedAt = Date.now();
  const p = spawn(PY, args, { env: { ...PY_ENV, FFMPEG } });
  let err = '';
  p.stderr.on('data', (d) => (err += d));
  p.on('close', (code) => {
    job.finishedAt = Date.now();
    if (code === 0 && fs.existsSync(outPath)) { job.state = 'done'; job.file = outPath; }
    else { job.state = 'error'; job.error = err.slice(-400) || ('exit ' + code); }
  });
}

async function handle(req, res, url) {
  if (!url.pathname.startsWith('/lyricstyle/')) return false;
  const p = url.pathname.replace(/\/+$/, '');
  if (req.method === 'OPTIONS') { res.writeHead(204, { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'Content-Type' }).end(); return true; }

  if (p === '/lyricstyle/api/styles' && req.method === 'GET') { json(res, 200, { styles: await listStyles() }); return true; }

  if (p === '/lyricstyle/api/render' && req.method === 'POST') {
    let body;
    try { body = JSON.parse(await readBody(req)); } catch { json(res, 400, { error: 'JSON tidak valid' }); return true; }
    const style = String(body.style || '');
    const styles = await listStyles();
    if (!styles.some((s) => s.id === style)) { json(res, 400, { error: 'style tidak dikenal' }); return true; }
    const lines = Array.isArray(body.lines) ? body.lines.filter((l) => l && typeof l.t === 'number' && typeof l.text === 'string').slice(0, 200) : [];
    if (!lines.length) { json(res, 400, { error: 'lines kosong' }); return true; }
    const duration = Math.min(MAX_DUR, Math.max(1, Number(body.duration) || (lines[lines.length - 1].t + 4)));
    const id = crypto.randomBytes(4).toString('hex').toUpperCase();
    const job = { id, style, lines, duration, fps: body.fps === 60 ? 60 : 30, w: body.quality === '1080' ? 1080 : 720, h: body.quality === '1080' ? 1920 : 1280, title: String(body.title || 'lirik').slice(0, 40), state: 'queued', createdAt: Date.now() };
    job.h = job.w === 1080 ? 1920 : 1280;
    jobs.set(id, job);
    startRender(job);
    json(res, 202, { code: id, status: '/lyricstyle/api/status?code=' + id, result: '/lyricstyle/api/result?code=' + id });
    return true;
  }

  if (p === '/lyricstyle/api/status' && req.method === 'GET') {
    const job = jobs.get(url.searchParams.get('code') || '');
    if (!job) { json(res, 404, { error: 'kode tidak ditemukan' }); return true; }
    json(res, 200, { code: job.id, state: job.state, error: job.error || null, seconds: job.finishedAt ? Math.round((job.finishedAt - job.startedAt) / 1000) : null });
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
