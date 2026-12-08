'use strict';

/**
 * Import preset Alight Motion.
 *
 * Dua backend yang saling melengkapi:
 *
 *  - `engine` (am-render asli, `engine-service.mjs`): hasil identik dengan AM.
 *    Dipakai untuk deteksi project (paket share bisa berisi >1 project, mis.
 *    1:1 dan 9:16), pratinjau satu frame, ganti foto/video, edit teks, dan
 *    render "akurat". CPU-only: ±3,5 detik per frame di 360p.
 *  - `fast` (canvas sendiri, `amrender.mjs`): cepat (detik), dipakai untuk klip
 *    pratinjau yang bisa diputar dan ekspor panjang 360-1080p 30/60fps.
 *
 * Artefak per sumber:
 *   <SPOOL>/am/<id>/summary.json   hasil deteksi (engine)
 *   <SPOOL>/am/<id>/project.json   hasil parse XML (canvas)
 *   <SPOOL>/am/<id>/media/*        media asli
 *   <SPOOL>/am/<id>/frame-*.png    pratinjau (engine)
 *   <SPOOL>/am/<id>/clip-*.mp4     klip putar (canvas)
 *   <SPOOL>/am/<id>/out-*.mp4      ekspor cepat (canvas)
 *   <SPOOL>/am/<id>/am-*.mp4       ekspor akurat (engine)
 */

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');

const { resolveXml, parseProject } = require('./amproject');

const ROOT = process.env.AMPRESET_DIR_WORK || path.join(__dirname, '..', '.spool', 'ampreset');
const AM_ROOT = path.join(ROOT, 'am');
const DRIVER = path.join(__dirname, 'amrender.mjs');
const ENGINE_URL = (process.env.AM_ENGINE_URL || 'http://127.0.0.1:3560').replace(/\/+$/, '');
const MAX_MEDIA = 120 * 1024 * 1024;
// Render akurat dipecah paralel; satu instance engine ≈ 1 core.
const ENGINE_PARALLEL = Math.max(1, Math.min(4, Number(process.env.AM_ENGINE_PARALLEL || 3)));
const ENGINE_MAX_MS = Number(process.env.AMPRESET_ENGINE_MAX_MS || 20000);
const FRAME_360P_MS = Number(process.env.AM_ENGINE_FRAME_MS || 4500);
const ENGINE_MAX_WAIT_MS = Number(process.env.AM_ENGINE_MAX_WAIT_MS || 20 * 60 * 1000);

/**
 * Berapa klon engine yang muat di RAM sekarang. Satu instance ±1 GB.
 */
function memSlots() {
  try {
    const mb = Number(/MemAvailable:\s+(\d+)/.exec(fs.readFileSync('/proc/meminfo', 'utf8'))[1]) / 1024;
    return Math.max(1, Math.min(ENGINE_PARALLEL, Math.floor(mb / 900)));
  } catch { return ENGINE_PARALLEL; }
}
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
const pkey = () => crypto.randomBytes(4).toString('hex');

function readJson(file) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; }
}
function writeJson(file, v) {
  fs.writeFileSync(`${file}.tmp`, JSON.stringify(v, null, 1));
  fs.renameSync(`${file}.tmp`, file);
}

async function engineCall(p, body) {
  const res = await fetch(`${ENGINE_URL}${p}`, {
    method: body === undefined ? 'GET' : 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let json = {};
  try { json = JSON.parse(text); } catch { /* bukan JSON */ }
  if (!res.ok) throw new Error(json.error || `engine ${res.status}`);
  return json;
}

/**
 * Pastikan instance preset masih hidup di engine. Engine bisa restart (systemd)
 * atau membuang instance idle, jadi setiap panggilan frame/render/edit harus
 * siap memuat ulang dari `source.txt` yang tersimpan waktu deteksi.
 */
async function engineReady(id) {
  try {
    await engineCall(`/state?id=${encodeURIComponent(id)}`);
    return;
  } catch (error) {
    if (!/belum dimuat/.test(error.message)) throw error;
  }
  const file = path.join(dirOf(id), 'source.txt');
  const source = fs.existsSync(file) ? fs.readFileSync(file, 'utf8').trim() : '';
  if (!source) throw new Error('preset belum dimuat — deteksi ulang dulu');
  await engineCall('/load', { id, source });
}

const mediaUrlFor = (pid, name) =>
  `https://am.zervida.my.id/api/link/${encodeURIComponent(pid)}/media/${encodeURIComponent(name)}`;

async function downloadMedia(url, dest) {
  const res = await fetch(url, { headers: { 'User-Agent': 'ZaveDown/1.0' } });
  if (!res.ok) throw new Error(`media ${res.status}`);
  const buf = Buffer.from(await res.arrayBuffer());
  if (buf.length > MAX_MEDIA) throw new Error('media terlalu besar');
  fs.writeFileSync(dest, buf);
  return buf.length;
}

/* ------------------------------------------------------------------ detect */

const mediaKind = (type) => {
  const t = String(type || '');
  if (/video/i.test(t)) return 'video';
  if (/image|photo|png|jpe?g|webp/i.test(t)) return 'image';
  return 'other';
};

function layerKind(l) {
  const t = String(l.type || '');
  if (t === 'text' || t === 'text_old') return 'teks';
  if (t === 'nullobj' || t === 'null') return 'null';
  if (l.slotId != null || l.media || l.mediaName) return 'media';
  return 'shape';
}

/** Data canvas (parse XML + media) dipakai backend `fast`. */
async function prepareCanvas(id, source) {
  const dir = dirOf(id);
  if (readJson(path.join(dir, 'project.json'))) return;
  try {
    const resolved = await resolveXml(source);
    const project = parseProject(resolved.xml, resolved);
    fs.mkdirSync(path.join(dir, 'media'), { recursive: true });
    writeJson(path.join(dir, 'project.json'), project);
    if (!resolved.pid) return;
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
  } catch (error) {
    log('canvas prepare gagal', error.message);
  }
}

async function detect(source) {
  const id = idOf(source);
  const dir = dirOf(id);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'source.txt'), String(source));

  const cached = readJson(path.join(dir, 'summary.json'));
  if (cached) return cached;

  const snap = await engineCall('/load', { id, source });
  const state = snap.state || {};
  const projects = (snap.projects || []).map((p) => ({ name: p.name, title: p.title, selected: !!p.selected }));
  const layers = (snap.layers || []).map((l, i) => ({
    key: l.key || String(i),
    id: l.id || String(i),
    name: l.name || l.text || `${layerKind(l)} ${i + 1}`,
    kind: layerKind(l),
    startMs: l.startMs ?? 0,
    endMs: l.endMs ?? state.durationMs ?? 0,
    visible: l.visible !== false,
    text: l.text ?? null,
    slotId: l.slotId ?? null,
    media: l.media ?? l.mediaName ?? null,
    effects: (l.effects || []).length,
  }));
  const slots = (snap.slots || []).map((s, i) => ({
    index: s.index ?? i,
    id: String(s.id ?? s.index ?? i),
    name: s.name || '',
    type: s.type || '',
    kind: mediaKind(s.type),
    replaceable: s.isReplaceable !== false,
  }));

  const summary = {
    id,
    title: state.title || 'Preset AM',
    width: state.width || 1080,
    height: state.height || 1920,
    fps: state.fps || 30,
    durationMs: state.durationMs || 0,
    bg: '#000000',
    audio: !!state.hasAudio,
    projects,
    selectedProject: (projects.find((p) => p.selected) || projects[0] || {}).name || null,
    layers,
    slots,
    texts: (snap.texts || []).map((t, i) => ({ key: t.key || String(i), text: t.text || '' })),
    canvasReady: fs.existsSync(path.join(dir, 'project.json')),
  };
  writeJson(path.join(dir, 'summary.json'), summary);

  // Data canvas untuk klip/ekspor cepat (di belakang layar, tidak menahan respons).
  prepareCanvas(id, source).catch(() => {});

  log('detect', id, summary.title, layers.length, 'layer', slots.length, 'slot');
  return summary;
}

async function selectProject(id, project) {
  const dir = dirOf(id);
  await engineReady(id);
  const snap = await engineCall('/select', { id, project });
  const prev = readJson(path.join(dir, 'summary.json')) || {};
  const state = snap.state || {};
  const summary = {
    ...prev,
    title: state.title || prev.title,
    width: state.width || prev.width,
    height: state.height || prev.height,
    fps: state.fps || prev.fps,
    durationMs: state.durationMs || prev.durationMs,
    audio: !!state.hasAudio,
    projects: (snap.projects || []).map((p) => ({ name: p.name, title: p.title, selected: !!p.selected })),
    selectedProject: (snap.projects || []).find((p) => p.selected)?.name || prev.selectedProject,
  };
  writeJson(path.join(dir, 'summary.json'), summary);
  return summary;
}

const summaryOf = (id) => readJson(path.join(dirOf(id), 'summary.json'));

/* ------------------------------------------------------ ganti media / teks */

async function replaceMedia(id, { slot, uploadPath, url }) {
  const source = uploadPath || url;
  if (!source) throw new Error('file media kosong');
  await engineReady(id);
  await engineCall('/media', { id, slot, url: source });
  saveEdits(id, (e) => { e.media[String(slot)] = source; });
  const mapFile = path.join(dirOf(id), 'media-map.json');
  const map = readJson(mapFile) || {};
  map[String(slot)] = source;
  writeJson(mapFile, map);

  // Backend cepat juga ikut: klip pratinjau memakai foto/video baru.
  const dir = dirOf(id);
  const project = readJson(path.join(dir, 'project.json'));
  const summary = summaryOf(id) || {};
  const slotInfo = (summary.slots || []).find((s) => String(s.index) === String(slot) || s.id === String(slot));
  if (project && slotInfo) {
    const target = project.media.find((m) => m.name === slotInfo.name)
      || project.media.find((m) => m.type && slotInfo.kind === 'video' && /video/.test(m.type))
      || null;
    if (target) {
      const ext = path.extname(source) || (slotInfo.kind === 'video' ? '.mp4' : '.png');
      const local = `replaced-${pkey()}${ext}`;
      fs.copyFileSync(source, path.join(dir, 'media', local));
      target.name = local;
      target.type = slotInfo.kind === 'video' ? 'video/mp4' : 'image/png';
      for (const l of project.layers) {
        if (l.fill && l.fill.media === slotInfo.name) l.fill.media = local;
      }
      writeJson(path.join(dir, 'project.json'), project);
    }
  }
  return { slots: (summary.slots || []) };
}

const setText = async (id, layer, text) => {
  await engineReady(id);
  await engineCall('/text', { id, layer, text });
  saveEdits(id, (e) => { e.texts[String(layer)] = String(text); });
  return true;
};

const setLayer = async (id, body) => {
  await engineReady(id);
  await engineCall('/layer', { id, ...body });
  saveEdits(id, (e) => { e.layers.push({ layer: body.layer, kind: body.kind, values: body.values }); });
  return true;
};

/* -------------------------------------------------------------- pratinjau */

/** Satu frame dari engine asli (identik AM). ±3-4 detik per frame. */
async function engineFrame(id, atMs, height) {
  const dir = dirOf(id);
  const h = Math.max(240, Math.min(1080, Math.round(height || 720)));
  const out = path.join(dir, `frame-${h}-${Math.round(atMs / 100) * 100}.png`);
  if (fs.existsSync(out) && fs.statSync(out).size > 2000) return out;
  await engineReady(id);
  await engineCall('/frame', { id, timeMs: Math.max(0, atMs), height: h, out });
  if (!fs.existsSync(out)) throw new Error('frame gagal dibuat');
  return out;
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

function runDriver(jobPath) {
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

function canvasReady(id) {
  const dir = dirOf(id);
  return fs.existsSync(path.join(dir, 'project.json')) && fs.existsSync(path.join(dir, 'media'));
}

/** Klip pendek yang bisa diputar di app (backend cepat, ±detik). */
async function clip(id, opts = {}) {
  if (!canvasReady(id)) throw new Error('data canvas belum siap — tunggu deteksi selesai lalu coba lagi');
  const dir = dirOf(id);
  const project = readJson(path.join(dir, 'project.json'));
  const summary = summaryOf(id) || {};

  const startMs = Math.max(0, Number(opts.startMs) || 0);
  const durationMs = Math.max(600, Number(opts.durationMs) || 2400);
  const height = Math.max(240, Math.min(720, Math.round(opts.height || 360)));
  const fps = Math.max(10, Math.min(30, Math.round(opts.fps || 15)));
  const key = `${Math.round(startMs)}-${Math.round(durationMs)}-${height}-${fps}`;
  const out = path.join(dir, `clip-${key}.mp4`);
  if (fs.existsSync(out) && fs.statSync(out).size > 2000) return out;

  const wd = workDir(id, `clip-${pkey()}`);
  const totalMs = Math.min(Number(summary.durationMs) || project.durationMs, startMs + durationMs);
  const job = {
    project,
    mediaDir: path.join(dir, 'media'),
    media: mediaEntries(project, dir),
    out,
    width: height,
    height: Math.round((height * project.height) / project.width),
    fps,
    durationMs: totalMs,
    startMs,
    audio: audioFile(project, dir),
    edits: {},
    workRoot: wd,
  };
  const jobPath = path.join(wd, 'job.json');
  writeJson(jobPath, job);
  try {
    await runDriver(jobPath);
  } finally {
    fs.rmSync(wd, { recursive: true, force: true });
  }
  if (!fs.existsSync(out)) throw new Error('klip gagal dibuat');
  return out;
}

/** Ekspor cepat (canvas) 360-1080p 30/60fps. */
function render(id, opts) {
  const dir = dirOf(id);
  const project = readJson(path.join(dir, 'project.json'));
  if (!project) return Promise.reject(new Error('data canvas belum siap'));

  const width = Math.round(Math.min(1080, Math.max(360, opts.width || 720)));
  const height = Math.round((width * project.height) / project.width);
  const fps = Math.min(60, Math.max(24, Math.round(opts.fps || 30)));
  const durationMs = Math.min(Number(opts.durationMs) || project.durationMs, project.durationMs, 60000);
  const startMs = Math.min(Number(opts.startMs) || 0, Math.max(0, durationMs - 500));
  const out = path.join(dir, `out-${width}x${fps}.mp4`);

  const state = {
    state: 'queued', percent: 0, backend: 'fast', width, height, fps,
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
    }, 1000);
    tick.unref?.();

    try {
      await runDriver(jobPath);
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
      Object.assign(state, { state: 'error', error: error.message, finishedAt: new Date().toISOString() });
    }
    writeJson(path.join(dir, 'render.json'), state);
    fs.rmSync(wd, { recursive: true, force: true });
    log('render', id, width, fps, state.state, state.size);
  }).catch((error) => {
    log('queue error', error.message);
  });

  return Promise.resolve(state);
}

/* ------------------------------------------------- suntingan yang awet */

function editsOf(id) {
  const e = readJson(path.join(dirOf(id), 'edits.json')) || {};
  return { media: e.media || {}, texts: e.texts || {}, layers: e.layers || [] };
}

function saveEdits(id, mutate) {
  const e = editsOf(id);
  mutate(e);
  writeJson(path.join(dirOf(id), 'edits.json'), e);
  return e;
}

/**
 * Terapkan semua suntingan user (media/teks/layer) ke instance engine mana pun.
 * Dipakai saat instance dimuat ulang dan pada klon paralel waktu render.
 */
async function applyEdits(instId, id) {
  const e = editsOf(id);
  const media = { ...(readJson(path.join(dirOf(id), 'media-map.json')) || {}), ...e.media };
  for (const [slot, url] of Object.entries(media)) {
    if (!url) continue;
    try { await engineCall('/media', { id: instId, slot, url }); }
    catch (error) { log('edit media gagal', instId, slot, error.message); }
  }
  for (const [layer, text] of Object.entries(e.texts)) {
    try { await engineCall('/text', { id: instId, layer, text }); }
    catch (error) { log('edit teks gagal', instId, layer, error.message); }
  }
  for (const l of e.layers) {
    try { await engineCall('/layer', { id: instId, layer: l.layer, kind: l.kind, values: l.values }); }
    catch (error) { log('edit layer gagal', instId, l.layer, error.message); }
  }
}

/** Muat preset di instance baru, pilih project yang sama, lalu ulangi suntingan. */
async function loadClone(instId, id) {
  const source = fs.readFileSync(path.join(dirOf(id), 'source.txt'), 'utf8').trim();
  await engineCall('/load', { id: instId, source });
  const summary = summaryOf(id) || {};
  if (summary.selectedProject) {
    try { await engineCall('/select', { id: instId, project: summary.selectedProject }); } catch { /* single project */ }
  }
  await applyEdits(instId, id);
}

/* ------------------------------------------------- ekspor akurat (engine) */

function ffmpegRun(args) {
  return new Promise((resolve, reject) => {
    const child = spawn('ffmpeg', args, { stdio: ['ignore', 'ignore', 'pipe'] });
    let err = '';
    child.stderr.on('data', (c) => { err += String(c); if (err.length > 6000) err = err.slice(-6000); });
    child.on('error', reject);
    child.on('close', (code) => (code === 0 ? resolve() : reject(new Error(err.trim().split('\n').pop() || `ffmpeg ${code}`))));
  });
}

function probeDuration(file) {
  return new Promise((resolve) => {
    const child = spawn('ffprobe', ['-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', file]);
    let out = '';
    child.stdout.on('data', (c) => { out += String(c); });
    child.on('close', () => resolve(Number(out.trim()) || 0));
    child.on('error', () => resolve(0));
  });
}

/**
 * Ekspor akurat: engine Alight Motion asli, dipecah jadi beberapa segmen yang
 * dirender paralel di instance terpisah lalu disambung ffmpeg. Satu instance
 * hanya memakai ~1 core (±4,5 detik/frame di 360p), jadi 3 segmen ≈ 3× cepat.
 */
async function engineRender(id, opts) {
  const dir = dirOf(id);
  const summary = summaryOf(id) || {};
  const height = Math.max(240, Math.min(1080, Math.round(Number(opts.height || 360) / 2) * 2));
  const fps = Math.min(60, Math.max(12, Math.round(Number(opts.fps || 30))));
  const want = Number(opts.durationMs) || ENGINE_MAX_MS;
  const dur = Math.max(400, Math.min(want, ENGINE_MAX_MS));
  const presetMs = Number(summary.durationMs) || 0;
  const start = Math.max(0, Math.min(Number(opts.startMs) || 0, Math.max(0, presetMs - dur)));

  const totalFrames = Math.max(2, Math.round((dur * fps) / 1000));
  // Biaya per frame diukur di box ini: 4,5 dtk di 360p, 15 dtk di 720p.
  const frameMs = Math.round(FRAME_360P_MS * Math.pow(height / 360, 1.68));
  const segCount = Math.max(1, Math.min(ENGINE_PARALLEL, Math.floor(totalFrames / 8), memSlots()));
  const etaMs = Math.round((totalFrames * frameMs) / segCount);
  const out = path.join(dir, `am-${height}x${fps}.mp4`);

  if (etaMs > ENGINE_MAX_WAIT_MS) {
    const menit = Math.round(etaMs / 60000);
    const state = {
      state: 'error', percent: 0, backend: 'engine', height, fps, durationMs: dur,
      totalFrames, frameMs, segments: segCount, etaMs,
      error: `Perkiraan ${menit} menit — kelewat lama. Turunkan resolusi ke 360p/480p `
        + 'atau pendekkan durasi (engine asli CPU-only ±4,5 dtk/frame di 360p).',
      startedAt: new Date().toISOString(), finishedAt: new Date().toISOString(),
    };
    jobs.set(id, state);
    writeJson(path.join(dir, 'render.json'), state);
    return state;
  }

  const segs = [];
  for (let i = 0; i < segCount; i++) {
    const a = Math.round((i * totalFrames) / segCount);
    const b = i === segCount - 1 ? totalFrames : Math.round(((i + 1) * totalFrames) / segCount);
    segs.push({
      i, a, b, inst: segCount === 1 ? id : `${id}s${i}`,
      file: path.join(dir, `seg-${i}.mp4`),
      startMs: start + Math.round((a * 1000) / fps),
      durationMs: Math.round(((b - a) * 1000) / fps),
    });
  }

  const state = {
    state: 'rendering', percent: 0, backend: 'engine', height, fps,
    durationMs: dur, startMs: start, segments: segCount,
    frames: 0, totalFrames, frameMs, etaMs,
    note: `engine asli · ${segCount} segmen paralel · ${height}p${fps}`,
    startedAt: new Date().toISOString(), error: null, result: null, size: 0,
  };
  jobs.set(id, state);
  writeJson(path.join(dir, 'render.json'), state);

  try {
    for (const s of segs) if (fs.existsSync(s.file)) fs.rmSync(s.file, { force: true });
    await Promise.all(segs.map(async (s) => {
      if (s.inst === id) await engineReady(id);
      else await loadClone(s.inst, id);
      await engineCall('/render', {
        id: s.inst,
        opts: {
          height, fps, startMs: s.startMs, durationMs: s.durationMs,
          outputFile: s.file, overwrite: true, quality: opts.quality || 'high',
        },
      });
    }));
  } catch (error) {
    Object.assign(state, { state: 'error', error: error.message, finishedAt: new Date().toISOString() });
    writeJson(path.join(dir, 'render.json'), state);
    return state;
  }

  const timer = setInterval(async () => {
    try {
      const rows = await Promise.all(segs.map((s) =>
        engineCall(`/progress?id=${encodeURIComponent(s.inst)}`).then((r) => r.job || {}).catch(() => ({}))));
      let done = 0;
      let frames = 0;
      let failed = null;
      rows.forEach((job, i) => {
        if (job.state === 'done') done += 1;
        else if (job.state === 'error') failed = job.error || 'segmen gagal';
        frames += Number(job.frame) || (job.state === 'done' ? segs[i].b - segs[i].a : 0);
      });
      state.frames = frames;
      state.percent = Math.min(99, Math.round((frames / totalFrames) * 100));
      state.segmentsDone = done;

      if (failed) {
        clearInterval(timer);
        Object.assign(state, { state: 'error', error: failed, finishedAt: new Date().toISOString() });
        writeJson(path.join(dir, 'render.json'), state);
        return;
      }
      if (done === segs.length) {
        clearInterval(timer);
        Object.assign(state, { percent: 99, joining: true });
        writeJson(path.join(dir, 'render.json'), state);
        try {
          const missing = segs.filter((s) => !fs.existsSync(s.file) || fs.statSync(s.file).size < 2000);
          if (missing.length) throw new Error(`segmen ${missing.map((s) => s.i).join(',')} kosong`);
          const list = path.join(dir, 'segments.txt');
          fs.writeFileSync(list, segs.map((s) => `file '${s.file.replace(/'/g, "'\\''")}'`).join('\n'));
          await ffmpegRun(['-y', '-f', 'concat', '-safe', '0', '-i', list, '-c', 'copy', '-movflags', '+faststart', out]);
          const got = await probeDuration(out);
          const wantSec = dur / 1000;
          if (!got || Math.abs(got - wantSec) > 0.25) {
            await ffmpegRun(['-y', '-f', 'concat', '-safe', '0', '-i', list, '-c:v', 'libx264', '-crf', '18',
              '-preset', 'veryfast', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '192k', out]);
          }
          const size = fs.existsSync(out) ? fs.statSync(out).size : 0;
          Object.assign(state, {
            state: size > 2000 ? 'done' : 'error', percent: 100, size, joining: false,
            durationSec: Number((await probeDuration(out)).toFixed(2)),
            finishedAt: new Date().toISOString(),
            result: size > 2000 ? `/ampreset/api/am/result?id=${id}&backend=engine` : null,
            error: size > 2000 ? null : 'hasil kosong',
          });
          for (const s of segs) {
            fs.rmSync(s.file, { force: true });
            // Tutup klon supaya RAM tidak menganggur sampai evict/timeout.
            if (s.inst !== id) engineCall(`/close?id=${encodeURIComponent(s.inst)}`, {}).catch(() => {});
          }
          log('engine render', id, height, fps, segs.length, 'segmen', size);
        } catch (error) {
          Object.assign(state, { state: 'error', error: error.message, joining: false, finishedAt: new Date().toISOString() });
          for (const s of segs) if (s.inst !== id) engineCall(`/close?id=${encodeURIComponent(s.inst)}`, {}).catch(() => {});
        }
        writeJson(path.join(dir, 'render.json'), state);
      }
    } catch { /* engine sibuk */ }
  }, 2500);
  timer.unref?.();

  return state;
}

function stateOf(id) {
  const live = jobs.get(id);
  const persisted = readJson(path.join(dirOf(id), 'render.json'));
  return live || persisted || { state: 'idle', percent: 0 };
}

module.exports = {
  detect, selectProject, summaryOf, replaceMedia, setText, setLayer,
  engineFrame, clip, render, engineRender, stateOf,
  dirOf, AM_ROOT, idOf, canvasReady,
};