// Layanan engine Alight Motion (am-render) untuk ZaveDown.
//
// Proses ini hidup terus supaya satu project cukup di-load sekali: `loadPreset`
// mengunduh XML + media + engine (±10-20 detik), jadi tiap request tidak boleh
// memuat ulang. Dijalankan systemd (bukan anak proses Hermes) karena addon GLES
// native tidak boleh di-import dari proses yang disupervisi agen.
//
//   POST /load    {id, source}            -> {state, projects, layers, slots, texts}
//   POST /select  {id, project}           -> {state}
//   GET  /state?id
//   POST /frame   {id, timeMs, height, out}
//   POST /render  {id, opts}              -> job (progress lewat /progress)
//   GET  /progress?id
//   POST /media   {id, slot, url}         -> ganti foto/video
//   POST /text    {id, layer, text}
//   POST /layer   {id, layer, kind, values}  kind=visibility|transform|timing
//   POST /effect  {id, layer, effect, enabled}
//   POST /close   {id}

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { createAM } from './engine/am-render/dist/index.mjs';

const PORT = Number(process.env.AM_ENGINE_PORT || 3560);
const IDLE_MS = Number(process.env.AM_ENGINE_IDLE_MS || 20 * 60 * 1000);
const MAX_INSTANCES = Number(process.env.AM_ENGINE_MAX || 3);

/** id -> { am, source, last, loading, job } */
const instances = new Map();
const log = (...a) => console.log('[am-engine]', ...a);

function json(res, status, body) {
  const text = JSON.stringify(body);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(text) });
  res.end(text);
}

function readBody(req, limit = 64 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let n = 0;
    req.on('data', (c) => {
      n += c.length;
      if (n > limit) {
        reject(new Error('body terlalu besar'));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

function evictIfNeeded() {
  if (instances.size <= MAX_INSTANCES) return;
  const sorted = [...instances.entries()].sort((a, b) => a[1].last - b[1].last);
  for (const [id, entry] of sorted) {
    if (instances.size <= MAX_INSTANCES) break;
    if (entry.loading || entry.job) continue;
    log('evict', id);
    entry.am.close().catch(() => {});
    instances.delete(id);
  }
}

function snapshot(am) {
  const state = am.getState();
  return {
    state,
    projects: am.getAvailableProjects(),
    layers: am.getLayers(),
    slots: am.getMediaSlots(),
    texts: am.getTextLayers(),
    audio: am.getAudioTracks(),
    fonts: am.getFonts(),
    progress: am.getRenderProgress(),
  };
}

async function instance(id) {
  let entry = instances.get(id);
  if (!entry) {
    const am = createAM({ cacheDir: process.env.AM_CACHE_DIR || undefined });
    am.onLog((m) => { if (process.env.AM_ENGINE_DEBUG) log(id, String(m).slice(0, 200)); });
    entry = { am, last: Date.now(), loading: null, job: null };
    instances.set(id, entry);
  }
  entry.last = Date.now();
  return entry;
}

async function load(id, source) {
  const entry = await instance(id);
  if (!entry.loading) {
    entry.loading = (async () => {
      await entry.am.loadPreset(source);
      await entry.am.waitReady(120000);
      return snapshot(entry.am);
    })().finally(() => { entry.loading = null; });
  }
  const snap = await entry.loading;
  evictIfNeeded();
  return snap;
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  const p = url.pathname;
  try {
    if (p === '/healthz') return json(res, 200, { ok: true, instances: [...instances.keys()] });

    if (p === '/load' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const snap = await load(String(body.id), body.source);
      return json(res, 200, { ok: true, ...snap });
    }

    const id = String(url.searchParams.get('id') || '').trim();

    if (p === '/state') {
      const entry = instances.get(id);
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      return json(res, 200, { ok: true, ...snapshot(entry.am) });
    }

    if (p === '/select' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      await entry.am.selectProject(body.project);
      await entry.am.waitReady(60000);
      return json(res, 200, { ok: true, ...snapshot(entry.am) });
    }

    if (p === '/frame' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      const out = String(body.out || '');
      const result = await entry.am.renderFrame({
        timeMs: Number(body.timeMs) || 0,
        height: Number(body.height) || 900,
        outputFile: out || undefined,
      });
      return json(res, 200, { ok: true, file: out, result: { sizeBytes: result?.sizeBytes, width: result?.width, height: result?.height, timeMs: result?.timeMs } });
    }

    if (p === '/render' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      if (entry.job) return json(res, 409, { error: 'masih render', job: entry.job });
      const opts = body.opts || {};
      entry.job = { state: 'rendering', percent: 0, startedAt: new Date().toISOString() };
      entry.am.renderVideo({
        ...opts,
        onProgress: (pr) => {
          entry.job.percent = pr?.progressPct ?? entry.job.percent;
          entry.job.frame = pr?.currentFrame;
          entry.job.totalFrames = pr?.totalFrames;
          entry.job.phase = pr?.phase;
        },
      }).then((r) => {
        entry.job = { state: 'done', percent: 100, size: r?.sizeBytes || 0, finishedAt: new Date().toISOString(), frames: r?.frameCount, result: r };
        log('render done', id, r?.sizeBytes);
      }).catch((e) => {
        entry.job = { state: 'error', error: e.message, finishedAt: new Date().toISOString() };
        log('render error', id, e.message);
      });
      return json(res, 200, { ok: true, job: entry.job });
    }

    if (p === '/progress') {
      const entry = instances.get(id);
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      const live = entry.am.getRenderProgress();
      return json(res, 200, { ok: true, job: entry.job, live });
    }

    if (p === '/media' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      const sel = /^\d+$/.test(String(body.slot)) ? Number(body.slot) : body.slot;
      await entry.am.applyMedia(sel, body.url);
      return json(res, 200, { ok: true, slots: entry.am.getMediaSlots() });
    }

    if (p === '/text' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      await entry.am.setText(body.layer, body.text);
      return json(res, 200, { ok: true, texts: entry.am.getTextLayers() });
    }

    if (p === '/layer' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      if (body.kind === 'visibility') await entry.am.setLayerVisibility(body.layer, body.values);
      else if (body.kind === 'timing') await entry.am.setLayerTiming(body.layer, body.values);
      else await entry.am.setLayerTransform(body.layer, body.values);
      return json(res, 200, { ok: true, layers: entry.am.getLayers() });
    }

    if (p === '/effect' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const entry = instances.get(String(body.id || id));
      if (!entry) return json(res, 404, { error: 'belum dimuat' });
      if (body.enabled === undefined) await entry.am.setEffectParam(body.layer, body.effect, body.param, body.value);
      else await entry.am.setEffectEnabled(body.layer, body.effect, !!body.enabled);
      return json(res, 200, { ok: true });
    }

    if (p === '/close' && req.method === 'POST') {
      const entry = instances.get(id);
      if (entry) {
        try { await entry.am.close(); } catch { /* ignore */ }
        instances.delete(id);
      }
      return json(res, 200, { ok: true });
    }

    return json(res, 404, { error: 'endpoint tidak ada' });
  } catch (error) {
    log('error', p, error.message);
    return json(res, 500, { error: error.message });
  }
});

server.listen(PORT, '127.0.0.1', () => log('listen', PORT, 'node', process.version));

// Buang instance yang lama tidak dipakai supaya RAM tidak menumpuk.
setInterval(() => {
  const now = Date.now();
  for (const [id, entry] of instances) {
    if (entry.job || entry.loading) continue;
    if (now - entry.last < IDLE_MS) continue;
    log('idle close', id);
    entry.am.close().catch(() => {});
    instances.delete(id);
  }
}, 5 * 60 * 1000).unref();

void fs;
void path;
