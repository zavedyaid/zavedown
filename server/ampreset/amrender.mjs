// Driver render project Alight Motion: Chrome headless + canvas + ffmpeg.
//
// Pemakaian:
//   node amrender.mjs job.json
// job.json: { project, mediaDir, media:[{name,file,kind}], out, width, height,
//             fps, durationMs, startMs, audio, edits, previewAt, workRoot }
//
// Halaman `amcanvas.html` menggambar frame dari project JSON; driver men-seek
// timeline lalu menangkap screenshot. Audio (kalau ada) di-mux dari file asli.

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CHROME = process.env.CHROME_BIN || '/root/.cache/ms-playwright/chromium-1255/chrome-linux64/chrome';
const FFMPEG = process.env.FFMPEG || '/usr/bin/ffmpeg';
const PAGE = path.join(HERE, 'public', 'amcanvas.html');

const job = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const tlog = (...a) => { if (process.env.AM_DEBUG) console.error('[amrender]', ...a); };
const pad5 = (n) => String(n).padStart(5, '0');

const width = Math.round(job.width);
const height = Math.round(job.height);
const fps = Math.max(12, Math.min(120, Math.round(job.fps || 30)));
const durationMs = Number(job.durationMs) || 5000;
const startMs = Math.max(0, Math.min(Number(job.startMs) || 0, durationMs - 500));
const seconds = (durationMs - startMs) / 1000;
const total = Math.max(1, Math.round(seconds * fps));
const previewMode = Number.isFinite(Number(job.previewAt));

const workRoot = job.workRoot || path.join(path.dirname(job.out), 'work');
const framesDir = path.join(workRoot, 'frames');
const serveDir = path.join(workRoot, 'page');
fs.rmSync(framesDir, { recursive: true, force: true });
fs.rmSync(serveDir, { recursive: true, force: true });
fs.mkdirSync(framesDir, { recursive: true });
fs.mkdirSync(path.join(serveDir, 'media'), { recursive: true });

/* ------------------------------------------------------------ siapkan page */

fs.copyFileSync(PAGE, path.join(serveDir, 'index.html'));
fs.writeFileSync(path.join(serveDir, 'project.json'), JSON.stringify(job.project));

const mediaList = [];
for (const m of job.media || []) {
  const src = path.join(job.mediaDir, m.file);
  if (!fs.existsSync(src)) continue;
  fs.copyFileSync(src, path.join(serveDir, 'media', m.file));
  mediaList.push({ name: m.name, kind: m.kind, url: `media/${encodeURIComponent(m.file)}` });
}

async function initPage(cdp) {
  const expr = `window.__init(${JSON.stringify(job.project)}, ${JSON.stringify(mediaList)}, ${JSON.stringify({ w: width, h: height })}, ${JSON.stringify(job.edits || {})})`;
  const r = await cdp.send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (!r?.result?.value) throw new Error('canvas gagal init: ' + JSON.stringify(r?.exceptionDetails?.text || r?.result));
}

/* --------------------------------------------------------------- cdpserver */

function staticServer(root) {
  const types = {
    '.html': 'text/html; charset=utf-8', '.json': 'application/json',
    '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
    '.mp4': 'video/mp4', '.webm': 'video/webm', '.gif': 'image/gif',
  };
  return http.createServer((req, res) => {
    const p = decodeURIComponent(new URL(req.url, 'http://x').pathname);
    const file = path.join(root, p === '/' ? 'index.html' : p.replace(/^\/+/, ''));
    if (!file.startsWith(root) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
      res.writeHead(404).end('not found');
      return;
    }
    const stat = fs.statSync(file);
    // Range wajib untuk <video>: Chrome menolak seek tanpa dukungan Range.
    const range = req.headers.range;
    const type = types[path.extname(file)] || 'application/octet-stream';
    if (range) {
      const m = /bytes=(\d*)-(\d*)/.exec(range);
      const start = m && m[1] ? Number(m[1]) : 0;
      const end = m && m[2] ? Number(m[2]) : stat.size - 1;
      res.writeHead(206, {
        'Content-Type': type, 'Accept-Ranges': 'bytes',
        'Content-Range': `bytes ${start}-${end}/${stat.size}`,
        'Content-Length': end - start + 1,
      });
      fs.createReadStream(file, { start, end }).pipe(res);
      return;
    }
    res.writeHead(200, { 'Content-Type': type, 'Content-Length': stat.size, 'Accept-Ranges': 'bytes', 'Cache-Control': 'no-store' });
    fs.createReadStream(file).pipe(res);
  });
}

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

async function launchChrome(port, profileDir) {
  fs.mkdirSync(profileDir, { recursive: true });
  const proc = spawn(CHROME, [
    '--headless=new', '--no-sandbox', '--hide-scrollbars', '--mute-audio', '--no-first-run',
    '--disable-dev-shm-usage', '--force-device-scale-factor=1', '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
    '--autoplay-policy=no-user-gesture-required',
    `--user-data-dir=${profileDir}`,
    `--remote-debugging-port=${port}`, 'about:blank',
  ], { stdio: 'ignore', env: { ...process.env, DBUS_SESSION_BUS_ADDRESS: 'disabled:' } });
  for (let i = 0; i < 150; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/json/version`);
      if (r.ok) return proc;
    } catch { /* belum siap */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  proc.kill('SIGKILL');
  throw new Error('Chrome headless gagal start');
}

/* --------------------------------------------------------------- render */

async function main() {
  const server = staticServer(serveDir);
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const pagePort = server.address().port;
  const cdpPort = await freePort();
  const profile = path.join(workRoot, `chrome-${crypto.randomBytes(3).toString('hex')}`);
  const proc = await launchChrome(cdpPort, profile);
  let cdp;
  try {
    const list = await (await fetch(`http://127.0.0.1:${cdpPort}/json/list`)).json();
    const tab = list.find((t) => t.type === 'page');
    if (!tab) throw new Error('tab Chrome tidak ada');
    const ws = new WebSocket(tab.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.addEventListener('open', r, { once: true }); ws.addEventListener('error', j, { once: true }); });
    cdp = new CDP(ws);
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    await cdp.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    await cdp.send('Page.navigate', { url: `http://127.0.0.1:${pagePort}/index.html` });

    let ok = false;
    for (let i = 0; i < 60; i++) {
      try {
        await initPage(cdp);
        ok = true;
        break;
      } catch {
        await new Promise((r) => setTimeout(r, 300));
      }
    }
    if (!ok) throw new Error('canvas tidak siap (init timeout)');

    const frames = previewMode ? 1 : total;
    for (let f = 0; f < frames; f++) {
      const t = previewMode
        ? (startMs + Number(job.previewAt)) / 1000
        : (startMs + (f * 1000) / fps) / 1000;
      await cdp.send('Runtime.evaluate', { expression: `window.__seek(${t.toFixed(5)})`, awaitPromise: true, returnByValue: true });
      if (!previewMode) {
        const shot = await cdp.send('Page.captureScreenshot', { format: 'jpeg', quality: 92, captureBeyondViewport: false });
        fs.writeFileSync(path.join(framesDir, `frame_${pad5(f)}.jpg`), Buffer.from(shot.data, 'base64'));
      } else {
        const shot = await cdp.send('Page.captureScreenshot', { format: 'png' });
        fs.writeFileSync(job.preview, Buffer.from(shot.data, 'base64'));
      }
      if (process.env.AM_DEBUG && f % 25 === 0) tlog('frame', f, '/', frames);
    }
  } finally {
    try { cdp?.ws?.close(); } catch { /* ignore */ }
    proc.kill('SIGKILL');
  }
  server.close();

  if (previewMode) {
    console.error('[amrender] preview selesai', job.preview);
    return;
  }

  const audioArgs = job.audio && fs.existsSync(job.audio)
    ? ['-i', job.audio, '-map', '0:v', '-map', '1:a', '-c:a', 'aac', '-b:a', '192k', '-shortest']
    : [];
  const args = [
    '-y', '-loglevel', 'error', '-framerate', String(fps),
    '-i', path.join(framesDir, 'frame_%05d.jpg'),
    ...audioArgs,
    '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '18', '-pix_fmt', 'yuv420p',
    '-movflags', '+faststart', job.out,
  ];
  const ff = spawn(FFMPEG, args, { stdio: 'inherit' });
  const code = await new Promise((r) => ff.on('close', r));
  if (code !== 0) {
    console.error('[amrender] ffmpeg gagal', code);
    process.exit(1);
  }
  fs.rmSync(framesDir, { recursive: true, force: true });
  console.error('[amrender] selesai', job.out);
}

main().catch((e) => {
  console.error('[amrender] error', e.message);
  process.exit(1);
});
