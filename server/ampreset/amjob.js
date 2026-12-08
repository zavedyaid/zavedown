'use strict';

/**
 * Pekerjaan "Preset AM import": resolve link → parse → unduh media → preview →
 * render MP4 (360p-1080p, 30-60fps) dengan driver `amrender.mjs` (Chrome canvas).
 *
 * Semua artefak disimpan per sumber di spool supaya detect/preview/render kedua
 * kali tidak mengulang unduhan media:
 *   <SPOOL>/am/<id>/project.json   hasil parse
 *   <SPOOL>/am/<id>/media/*        media dari resolver
 *   <SPOOL>/am/<id>/preview-<t>.png
 *   <SPOOL>/am/<id>/out-<w>x<h>-<fps>.mp4
 */

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');

const { resolveXml, parseProject } = require('./amproject');

const ROOT = process.env.AMPRESET_DIR_WORK || path.join(__dirname, '..', '.spool', 'ampreset');
const AM_ROOT = path.join(ROOT, 'am');
const DRIVER = path.join(__dirname, 'amrender.mjs');
const MAX_MEDIA = 120 * 1024 * 1024;
const CHROME = process.env.CHROME_BIN || '/root/.cache/ms-playwright/chromium-1255/chrome-linux64/chrome';

fs.mkdirSync(AM_ROOT, { recursive: true });

// Bersihkan folder kerja yatim (render yang mati di tengah) sekali saat start.
(function cleanupWork() {
  try {
    for (const id of fs.readdirSync(AM_ROOT)) {
      const work = path.join(AM_ROOT, id, 'work');
      if (!fs.existsSync(work)) continue;
      const age = Date.now() - fs.statSync(work).mtimeMs;
      if (age > 6 * 3600 * 1000) fs.rmSync(work, { recursive: true, force: true });
    }
  } catch { /* abaikan */ }
})();

const jobs = new Map();
let queue = Promise.resolve();
const log = (...a) => console.log('[ampreset-am]', ...a);

const idOf = (url) => crypto.createHash('sha1').update(String(url)).digest('hex').slice(0, 12);
const dirOf = (id) => path.join(AM_ROOT, id);

function readJson(file) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; }
}
function writeJson(file, v) {
  fs.writeFileSync(`${file}.tmp`, JSON.stringify(v, null, 1));
  fs.renameSync(`${file}.tmp`, file);
}

function mediaUrlFor(pid, name) {
  return `https://am.zervida.my.id/api/link/${encodeURIComponent(pid)}/media/${encodeURIComponent(name)}`;
}

async function downloadMedia(url, dest) {
  const res = await fetch(url, { headers: { 'User-Agent': 'ZaveDown/1.0' } });
  if (!res.ok) throw new Error(`media ${res.status}`);
  const buf = Buffer.from(await res.arrayBuffer());
  if (buf.length > MAX_MEDIA) throw new Error('media terlalu besar');
  fs.writeFileSync(dest, buf);
  return buf.length;
}

/** Ringkasan yang dikirim ke app setelah "detect". */
function summary(id, project) {
  return {
    id,
    title: project.title,
    width: project.width,
    height: project.height,
    fps: project.fps,
    durationMs: project.durationMs,
    bg: project.bg,
    source: project.source,
    media: project.media.map((m) => ({ name: m.name, type: m.type, durationMs: m.durationMs })),
    audio: !!project.audio,
    layers: project.layers.map((l) => ({
      id: l.id,
      type: l.type,
      name: l.name || layerLabel(l),
      startMs: l.startMs,
      endMs: l.endMs,
      shape: l.shape,
      hasMedia: !!l.fill.media,
      mediaType: (project.media.find((m) => m.name === l.fill.media) || {}).type || null,
      text: l.text ? l.text.value : null,
      effects: l.effects.map((e) => e.id.split('.').pop()),
    })),
  };
}

function layerLabel(l) {
  if (l.text) return l.text.value.slice(0, 28);
  if (l.fill.media) return l.fill.media.split('.').slice(-2).join('.').slice(0, 28);
  if (l.type === 'null') return 'Null (penggerak)';
  return `${l.shape} ${l.fill.kind}`;
}

/** Detect: resolve link/XML lalu siapkan project + media. Idempotent per URL. */
async function detect(source) {
  const id = idOf(source);
  const dir = dirOf(id);
  const cached = readJson(path.join(dir, 'project.json'));
  if (cached) return summary(id, cached);

  const resolved = await resolveXml(source);
  const project = parseProject(resolved.xml, resolved);
  fs.mkdirSync(path.join(dir, 'media'), { recursive: true });
  writeJson(path.join(dir, 'project.json'), project);
  fs.writeFileSync(path.join(dir, 'source.txt'), String(source));

  if (resolved.pid) {
    for (const m of project.media) {
      const dest = path.join(dir, 'media', m.name);
      if (fs.existsSync(dest) && fs.statSync(dest).size > 0) continue;
      try {
        const bytes = await downloadMedia(mediaUrlFor(resolved.pid, m.name), dest);
        log('media', m.name, bytes);
      } catch (error) {
        log('media gagal', m.name, error.message);
      }
    }
  }
  return summary(id, project);
}

function loadProject(id) {
  const dir = dirOf(id);
  const project = readJson(path.join(dir, 'project.json'));
  if (!project) return null;
  return { dir, project };
}

function mediaEntries(project, dir) {
  const out = [];
  for (const m of project.media) {
    const file = m.name;
    if (!fs.existsSync(path.join(dir, 'media', file))) continue;
    out.push({ name: m.name, file, kind: /video/.test(m.type || '') ? 'video' : 'image' });
  }
  return out;
}

function audioFile(project, dir) {
  if (!project.audio) return null;
  const file = path.join(dir, 'media', project.audio.media);
  return fs.existsSync(file) ? file : null;
}

/* ------------------------------------------------------------------ render */

function runDriver(jobPath, job) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [DRIVER, jobPath], {
      stdio: ['ignore', 'ignore', 'pipe'],
      env: { ...process.env, CHROME_BIN: CHROME },
    });
    let stderr = '';
    child.stderr.on('data', (c) => { stderr += String(c); if (stderr.length > 8000) stderr = stderr.slice(-8000); });
    child.on('error', reject);
    child.on('close', (code) => (code === 0 ? resolve() : reject(new Error(stderr.trim().split('\n').pop() || `driver exit ${code}`))));
  });
}

function workDir(id, tag) {
  const dir = path.join(dirOf(id), 'work', tag);
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

/** Preview satu frame (PNG) di waktu tertentu. */
async function preview(id, atMs) {
  const found = loadProject(id);
  if (!found) throw new Error('project tidak dikenal');
  const { dir, project } = found;
  const key = `${Math.round(Math.max(0, atMs) / 100) * 100}`;
  const out = path.join(dir, `preview-${key}.png`);
  if (fs.existsSync(out) && fs.statSync(out).size > 4000) return out;

  const wd = workDir(id, `prev-${key}`);
  const job = {
    project,
    mediaDir: path.join(dir, 'media'),
    media: mediaEntries(project, dir),
    out,
    preview: out,
    previewAt: Number(key),
    width: 900,
    height: Math.round((900 * project.height) / project.width),
    fps: 30,
    durationMs: Math.min(project.durationMs, 1800),
    startMs: 0,
    audio: null,
    edits: {},
    workRoot: wd,
  };
  const jobPath = path.join(wd, 'job.json');
  writeJson(jobPath, job);
  try {
    await runDriver(jobPath, job);
  } finally {
    fs.rmSync(wd, { recursive: true, force: true });
  }
  if (!fs.existsSync(out)) throw new Error('preview gagal dibuat');
  return out;
}

/** Render MP4 penuh (antre satu per satu; CPU-only). */
function render(id, opts) {
  const found = loadProject(id);
  if (!found) return Promise.reject(new Error('project tidak dikenal'));
  const { dir, project } = found;

  const width = Math.round(Math.min(1080, Math.max(360, opts.width || 720)));
  const height = Math.round((width * project.height) / project.width);
  const fps = Math.min(60, Math.max(24, Math.round(opts.fps || 30)));
  const durationMs = Math.min(
    Number(opts.durationMs) || project.durationMs,
    project.durationMs,
    60000,
  );
  const startMs = Math.min(Number(opts.startMs) || 0, Math.max(0, durationMs - 500));
  const out = path.join(dir, `out-${width}x${fps}.mp4`);

  const state = {
    state: 'queued', percent: 0, width, height, fps,
    startMs, durationMs, startedAt: null, finishedAt: null, error: null, result: null, size: 0,
  };
  jobs.set(id, state);
  writeJson(path.join(dir, 'render.json'), state);

  queue = queue.then(async () => {
    const wd = workDir(id, `render-${width}-${fps}`);
    const job = {
      project,
      mediaDir: path.join(dir, 'media'),
      media: mediaEntries(project, dir),
      out,
      width, height, fps, durationMs, startMs,
      audio: audioFile(project, dir),
      edits: opts.edits || {},
      workRoot: wd,
    };
    const jobPath = path.join(wd, 'job.json');
    writeJson(jobPath, job);

    state.state = 'rendering';
    state.startedAt = new Date().toISOString();
    writeJson(path.join(dir, 'render.json'), state);

    const totalFrames = Math.max(1, Math.round(((durationMs - startMs) / 1000) * fps));
    const framesDir = path.join(wd, 'page');  // progress dari folder frame driver
    const tick = setInterval(() => {
      try {
        const fdir = path.join(wd, 'frames');
        const n = fs.existsSync(fdir) ? fs.readdirSync(fdir).length : 0;
        const pct = Math.min(99, Math.round((n / totalFrames) * 100));
        if (pct > state.percent) {
          state.percent = pct;
          writeJson(path.join(dir, 'render.json'), state);
        }
      } catch { /* abaikan */ }
      void framesDir;
    }, 1000);
    tick.unref?.();

    try {
      await runDriver(jobPath, job);
      clearInterval(tick);
      const size = fs.existsSync(out) ? fs.statSync(out).size : 0;
      Object.assign(state, {
        state: size > 2048 ? 'done' : 'error', percent: size > 2048 ? 100 : state.percent,
        finishedAt: new Date().toISOString(), size,
        result: size > 2048 ? `/ampreset/api/am/result?id=${id}` : null,
        error: size > 2048 ? null : 'render kosong',
      });
    } catch (error) {
      clearInterval(tick);
      Object.assign(state, {
        state: 'error', error: error.message, finishedAt: new Date().toISOString(),
      });
    }
    writeJson(path.join(dir, 'render.json'), state);
    fs.rmSync(wd, { recursive: true, force: true });
    log('render', id, width, fps, state.state, state.size);
  }).catch((error) => {
    log('queue error', error.message);
  });

  return Promise.resolve(state);
}

function stateOf(id) {
  const found = loadProject(id);
  if (!found) return null;
  const live = jobs.get(id);
  const persisted = readJson(path.join(found.dir, 'render.json'));
  return live || persisted || { state: 'idle', percent: 0 };
}

module.exports = {
  detect, preview, render, stateOf, loadProject, dirOf, AM_ROOT, idOf,
};
