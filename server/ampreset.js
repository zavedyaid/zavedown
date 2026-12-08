'use strict';

/**
 * Render Preset AM — katalog preset bergaya Alight Motion untuk video milik user.
 *
 * Alurnya sama dengan Status HD / Studio Lirik supaya app bisa memakai pola
 * upload → render → polling → unduh:
 *
 *   GET  /ampreset/api/catalog          daftar preset (id, nama, tag, catatan)
 *   POST /ampreset/api/upload?title=    body = file video mentah → { code, ... }
 *   POST /ampreset/api/render           { code, preset, intensity } → job
 *   GET  /ampreset/api/status?code=     state/percent/error
 *   GET  /ampreset/api/result?code=&preset=  MP4 hasil (Range didukung)
 *
 * Semua efek dikerjakan ffmpeg: resolusi dan fps video user tidak diubah, hanya
 * grade/gerak yang ditempel. Engine Alight Motion asli tidak dipakai (butuh GPU
 * dan ~1,7 detik per frame di CPU), jadi preset di sini adalah resep filter yang
 * meniru look AM populer dan hasilnya jadi dalam hitungan detik.
 */

const fs = require('node:fs');
const path = require('node:path');
const { spawn, execFile } = require('node:child_process');
const amjob = require('./ampreset/amjob');
const { promisify } = require('node:util');

const execFileAsync = promisify(execFile);

const SPOOL = process.env.AMPRESET_DIR || path.join(__dirname, '.spool', 'ampreset');
const PREFIX = '/ampreset';
const MAX_SECONDS = Number(process.env.AMPRESET_MAX_SECONDS || 90);
const MAX_BYTES = Number(process.env.AMPRESET_MAX_BYTES || 90 * 1024 * 1024);
const CODE_RE = /^[A-Z0-9]{4,10}$/;
const ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

const log = (...args) => console.log('[ampreset]', ...args);
const even = (n) => Math.max(2, Math.round(Number(n) / 2) * 2);

/*
 * Katalog. Tiap preset menerima (W, H, fps, k) dan mengembalikan rantai filter
 * ffmpeg. `k` = pengali intensitas (0,6 lembut / 1 normal / 1,5 kuat).
 */
const PRESETS = [
  {
    id: 'zoom-punch',
    name: 'Zoom Punch',
    tag: 'Goyang beat',
    note: 'Zoom ritmis 2×/detik, aman untuk semua video.',
    build: (w, h, fps, k) =>
      `scale=${w}:${h}:flags=lanczos,` +
      `zoompan=z='${(1 + 0.03 * k).toFixed(3)}+${(0.10 * k).toFixed(3)}*abs(sin(on*PI/20))':` +
      `x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=1:s=${w}x${h}:fps=${fps},setsar=1`,
  },
  {
    id: 'shake-bass',
    name: 'Shake Bass',
    tag: 'Getar',
    note: 'Kamera goyang halus mengikuti hit — cocok buat edit beat.',
    build: (w, h, fps, k) => {
      const bw = even(w * (1 + 0.05 * k));
      const bh = even(h * (1 + 0.05 * k));
      const amp = (0.45 * k).toFixed(2);
      return (
        `scale=${bw}:${bh}:flags=lanczos,` +
        `crop=${w}:${h}:x='(iw-${w})/2+(iw-${w})/2*${amp}*sin(11*t)':` +
        `y='(ih-${h})/2+(ih-${h})/2*${amp}*cos(9*t)'`
      );
    },
  },
  {
    id: 'glitch',
    name: 'Glitch',
    tag: 'Distorsi',
    note: 'RGB split + kilatan terang, gaya edit transisi.',
    build: (w, h, fps, k) =>
      `rgbashift=rh=${Math.round(6 * k)}:bh=-${Math.round(6 * k)}:edge=wrap,` +
      `eq=contrast=1.1:saturation=1.15:eval=frame:brightness='${(0.06 * k).toFixed(3)}*abs(sin(28*t))',` +
      `noise=alls=${Math.round(4 * k)}:allf=t+u,scale=${w}:${h}`,
  },
  {
    id: 'vhs',
    name: 'VHS',
    tag: 'Retro',
    note: 'Warna geser, grain, garis scanline, vignette.',
    build: (w, h, fps, k) =>
      `chromashift=crh=${Math.round(3 * k)}:cbh=-${Math.round(3 * k)}:edge=wrap,` +
      `eq=contrast=0.96:saturation=${(1 + 0.25 * k).toFixed(2)}:gamma=1.05,` +
      `noise=alls=${Math.round(5 * k)}:allf=t,` +
      `drawgrid=w=0:h=3:t=1:c=black@0.12,vignette=PI/6,scale=${w}:${h}`,
  },
  {
    id: 'flash-beat',
    name: 'Flash Beat',
    tag: 'Kilat',
    note: 'Kilatan putih 2×/detik tanpa mengubah warna dasar.',
    build: (w, h, fps, k) =>
      `eq=brightness='${(0.10 * k).toFixed(3)}*abs(sin(4*PI*t))':eval=frame,` +
      `eq=contrast=${(1 + 0.08 * k).toFixed(2)}:saturation=1.05,scale=${w}:${h}`,
  },
  {
    id: 'kenburns',
    name: 'Slow Zoom',
    tag: 'Sinematik',
    note: 'Zoom masuk pelan sejak frame pertama, tanpa hentakan.',
    build: (w, h, fps, k) =>
      `scale=${w}:${h}:flags=lanczos,` +
      `zoompan=z='min(1+${(0.0009 * k).toFixed(4)}*on,1.35)':` +
      `x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=1:s=${w}x${h}:fps=${fps},setsar=1`,
  },
  {
    id: 'sway',
    name: 'Sway Tilt',
    tag: 'Miring',
    note: 'Frame bergoyang miring sedikit, pinggir tetap penuh.',
    build: (w, h, fps, k) => {
      const bw = even(w * 1.12);
      const bh = even(h * 1.12);
      return (
        `scale=${bw}:${bh}:flags=lanczos,` +
        `rotate='${(0.018 * k).toFixed(4)}*sin(1.7*t)':c=black@0:ow=${bw}:oh=${bh},` +
        `crop=${w}:${h}:(iw-${w})/2:(ih-${h})/2`
      );
    },
  },
  {
    id: 'bw-cinema',
    name: 'B&W Cinema',
    tag: 'Monokrom',
    note: 'Hitam-putih kontras tinggi + grain tipis + vignette.',
    build: (w, h, fps, k) =>
      `hue=s=0,eq=contrast=${(1 + 0.2 * k).toFixed(2)}:brightness=-0.02,` +
      `noise=alls=${Math.round(3 * k)}:allf=t,vignette=PI/5,scale=${w}:${h}`,
  },
];

const PRESET_BY_ID = new Map(PRESETS.map((p) => [p.id, p]));

fs.mkdirSync(SPOOL, { recursive: true });

const jobs = new Map();
let queue = Promise.resolve();

function newCode() {
  for (let attempt = 0; attempt < 20; attempt++) {
    let code = '';
    for (let i = 0; i < 6; i += 1) code += ALPHABET[Math.floor(Math.random() * ALPHABET.length)];
    if (!fs.existsSync(path.join(SPOOL, code))) return code;
  }
  return `A${Date.now().toString(36).toUpperCase().slice(-5)}`;
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

function writeJson(file, value) {
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(value, null, 2));
  fs.renameSync(tmp, file);
}

function json(res, status, body) {
  const text = JSON.stringify(body);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Length': Buffer.byteLength(text),
  });
  res.end(text);
}

function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let bytes = 0;
    req.on('data', (chunk) => {
      bytes += chunk.length;
      if (bytes > limit) {
        reject(new Error('File terlalu besar (maks 90 MB)'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function probe(file) {
  try {
    const { stdout } = await execFileAsync(
      'ffprobe',
      ['-v', 'error', '-print_format', 'json', '-show_format', '-show_streams', file],
      { maxBuffer: 4 * 1024 * 1024 },
    );
    const meta = JSON.parse(stdout);
    const video = (meta.streams || []).find((s) => s.codec_type === 'video') || {};
    if (!video.width || !video.height) return null;
    const [num, den] = String(video.avg_frame_rate || '0/1').split('/').map(Number);
    const fps = den ? Math.round((num / den) * 100) / 100 : 0;
    return {
      width: Number(video.width),
      height: Number(video.height),
      duration: Number(meta.format?.duration) || 0,
      size: Number(meta.format?.size) || 0,
      fps: fps > 0 ? Math.min(120, Math.max(12, fps)) : 30,
      audio: (meta.streams || []).some((s) => s.codec_type === 'audio' && s.codec_name !== 'none'),
    };
  } catch {
    return null;
  }
}

/**
 * Frame AAC dari app bisa punya channel layout yang tidak didukung resampler
 * (`LFE+LFE2`, `SL+SR`, ...). Deteksi frame pertama yang rusak supaya audio
 * hanya di-decode dari rentang sehat.
 */
async function audioTailBreak(file) {
  try {
    const { stdout } = await execFileAsync(
      'ffprobe',
      [
        '-v', 'error', '-select_streams', 'a:0', '-show_frames',
        '-show_entries', 'frame=pts_time,pkt_dts_time,channel_layout',
        '-of', 'json', file,
      ],
      { maxBuffer: 32 * 1024 * 1024 },
    );
    for (const frame of JSON.parse(stdout).frames || []) {
      const layout = String(frame.channel_layout || '');
      if (!/lfe|unknown|sl\+sr|sr\+sl/i.test(layout)) continue;
      const t = Number(frame.pts_time || frame.pkt_dts_time);
      if (Number.isFinite(t) && t > 1) return t;
    }
    return null;
  } catch {
    return null;
  }
}

function streamFile(req, res, file, { download = false } = {}) {
  const stat = fs.statSync(file);
  const range = req.headers.range;
  const headers = {
    'Content-Type': 'video/mp4',
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'no-store',
    ...(download
      ? { 'Content-Disposition': `attachment; filename="${path.basename(file)}"` }
      : {}),
  };

  if (range) {
    const match = /bytes=(\d*)-(\d*)/.exec(range);
    const start = match && match[1] ? Number(match[1]) : 0;
    const end = match && match[2] ? Number(match[2]) : stat.size - 1;
    if (start >= stat.size || end < start) {
      res.writeHead(416, { 'Content-Range': `bytes */${stat.size}` }).end();
      return;
    }
    res.writeHead(206, {
      ...headers,
      'Content-Range': `bytes ${start}-${end}/${stat.size}`,
      'Content-Length': end - start + 1,
    });
    fs.createReadStream(file, { start, end }).pipe(res);
    return;
  }

  res.writeHead(200, { ...headers, 'Content-Length': stat.size });
  fs.createReadStream(file).pipe(res);
}

const outFileFor = (dir, preset) => path.join(dir, `out-${preset}.mp4`);

function sessionOf(code) {
  const dir = path.join(SPOOL, code);
  const meta = readJson(path.join(dir, 'session.json'));
  return meta ? { dir, meta } : null;
}

function jobState(code, dir) {
  const persisted = readJson(path.join(dir, 'render.json'));
  const live = jobs.get(code);
  return {
    state: live?.state || persisted?.state || 'idle',
    percent: live?.percent ?? persisted?.percent ?? 0,
    preset: live?.preset || persisted?.preset || null,
    error: live?.error || persisted?.error || null,
    startedAt: live?.startedAt || persisted?.startedAt || null,
    finishedAt: live?.finishedAt || persisted?.finishedAt || null,
    result: live?.result || persisted?.result || null,
    size: live?.size ?? persisted?.size ?? 0,
  };
}

async function upload(req, res, url) {
  let body;
  try {
    body = await readBody(req, MAX_BYTES);
  } catch (error) {
    return json(res, 413, { error: error.message });
  }
  if (!body || body.length < 4096) return json(res, 400, { error: 'Body kosong' });

  const code = newCode();
  const dir = path.join(SPOOL, code);
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, 'source.mp4');
  fs.writeFileSync(file, body);

  const info = await probe(file);
  if (!info) {
    fs.rmSync(dir, { recursive: true, force: true });
    return json(res, 422, { error: 'Bukan file video yang bisa dibaca' });
  }
  if (info.duration > MAX_SECONDS) {
    fs.rmSync(dir, { recursive: true, force: true });
    return json(res, 413, { error: `Video maksimal ${MAX_SECONDS} detik` });
  }

  const session = {
    code,
    title: String(url.searchParams.get('title') || '').slice(0, 120),
    createdAt: new Date().toISOString(),
    ...info,
  };
  writeJson(path.join(dir, 'session.json'), session);
  log('upload', code, `${info.width}x${info.height}`, `${info.duration.toFixed(1)}s`);
  return json(res, 200, { ok: true, code, ...info });
}

async function render(code, dir, presetId, intensity, meta) {
  const preset = PRESET_BY_ID.get(presetId);
  const input = path.join(dir, 'source.mp4');
  const output = outFileFor(dir, presetId);
  const temp = `${output}.part.mp4`;
  const k = Math.min(2, Math.max(0.3, Number(intensity) || 1));

  const state = { state: 'rendering', percent: 0, preset: presetId, startedAt: new Date().toISOString() };
  jobs.set(code, state);
  writeJson(path.join(dir, 'render.json'), state);

  const breakAt = meta.audio ? await audioTailBreak(input) : null;
  const limit = breakAt === null ? 0 : Math.max(0, breakAt - 0.2);
  const hasAudio = !!meta.audio && (breakAt === null || limit >= 1);

  // Audio dari app sering ber-layout AAC aneh → siapkan WAV stereo dari rentang sehat.
  let audioInput = null;
  if (hasAudio && breakAt !== null) {
    audioInput = path.join(dir, `audio-${presetId}.wav`);
    try {
      await execFileAsync('ffmpeg', [
        '-y', '-hide_banner', '-nostdin', '-loglevel', 'error',
        '-i', input, '-map', '0:a:0', '-t', limit.toFixed(3),
        '-af', 'aformat=channel_layouts=stereo', '-ar', '48000', '-ac', '2',
        '-c:a', 'pcm_s16le', audioInput,
      ], { timeout: 120000, maxBuffer: 1024 * 1024 });
    } catch (error) {
      log('gagal siapkan audio', error.message);
      try { fs.rmSync(audioInput, { force: true }); } catch { /* ignore */ }
      audioInput = null;
    }
  }
  const finalAudio = hasAudio && (breakAt === null || Boolean(audioInput));

  const w = even(meta.width);
  const h = even(meta.height);
  const fps = meta.fps || 30;
  const filters = preset.build(w, h, fps, k);

  return new Promise((resolve) => {
    const args = ['-y', '-hide_banner', '-nostdin', '-loglevel', 'error', '-i', input];
    if (audioInput) args.push('-i', audioInput);
    args.push('-map', '0:v:0');
    if (finalAudio) {
      args.push('-map', audioInput ? '1:a:0' : '0:a:0');
      if (!audioInput) args.push('-af', 'aformat=channel_layouts=stereo');
    } else {
      args.push('-an');
    }
    args.push(
      '-vf', filters,
      '-c:v', 'libx264', '-preset', 'fast', '-crf', '20',
      '-maxrate', '12M', '-bufsize', '24M',
      '-pix_fmt', 'yuv420p', '-r', String(fps),
    );
    if (finalAudio) args.push('-c:a', 'aac', '-b:a', '192k', '-ar', '48000', '-ac', '2');
    if (limit > 0) args.push('-t', limit.toFixed(3));
    args.push('-movflags', '+faststart', '-progress', 'pipe:1', '-nostats', temp);

    const child = spawn('ffmpeg', args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let stderr = '';
    const total = Math.min(Number(meta.duration) || 0, limit > 0 ? limit : Infinity) || 1;
    const durationUs = Math.max(1, Math.round(total * 1_000_000));

    child.stdout.on('data', (chunk) => {
      for (const line of String(chunk).split('\n')) {
        const m = /out_time_us=(\d+)/.exec(line);
        if (!m) continue;
        const pct = Math.min(99, Math.round((Number(m[1]) / durationUs) * 100));
        if (pct > state.percent) {
          state.percent = pct;
          writeJson(path.join(dir, 'render.json'), state);
        }
      }
    });
    child.stderr.on('data', (chunk) => {
      stderr += String(chunk);
      if (stderr.length > 4000) stderr = stderr.slice(-4000);
    });
    child.on('error', (error) => { stderr += String(error?.message || error); });
    child.on('close', (exit) => {
      const ok = exit === 0 && fs.existsSync(temp) && fs.statSync(temp).size > 2048;
      if (audioInput) {
        try { fs.rmSync(audioInput, { force: true }); } catch { /* ignore */ }
      }
      if (ok) {
        try {
          fs.renameSync(temp, output);
        } catch (error) {
          stderr += String(error?.message || error);
        }
      }
      try {
        if (fs.existsSync(temp)) fs.unlinkSync(temp);
      } catch { /* already gone */ }

      const size = ok && fs.existsSync(output) ? fs.statSync(output).size : 0;
      const finished = {
        state: ok ? 'done' : 'error',
        percent: ok ? 100 : state.percent,
        preset: presetId,
        error: ok ? null : stderr.trim().split('\n').pop() || 'ffmpeg gagal',
        startedAt: state.startedAt,
        finishedAt: new Date().toISOString(),
        result: ok ? `${PREFIX}/api/result?code=${code}&preset=${presetId}` : null,
        size,
      };
      jobs.set(code, finished);
      writeJson(path.join(dir, 'render.json'), finished);
      log('render', code, presetId, finished.state, `${finished.percent}%`, size);
      resolve(finished);
    });
  });
}

async function startRender(req, res) {
  const body = await readBody(req, 64 * 1024).catch(() => null);
  if (!body) return json(res, 400, { error: 'Body tidak terbaca' });
  let payload = {};
  try {
    payload = JSON.parse(body.toString('utf8') || '{}');
  } catch {
    return json(res, 400, { error: 'JSON tidak valid' });
  }

  const code = String(payload.code || '').trim().toUpperCase();
  if (!CODE_RE.test(code)) return json(res, 400, { error: 'Kode tidak valid' });
  const presetId = String(payload.preset || '').trim();
  if (!PRESET_BY_ID.has(presetId)) return json(res, 400, { error: 'Preset tidak dikenal' });
  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  if (!fs.existsSync(path.join(found.dir, 'source.mp4'))) {
    return json(res, 410, { error: 'File sumber sudah dihapus' });
  }

  const current = jobState(code, found.dir);
  if (current.state === 'rendering' || current.state === 'queued') {
    return json(res, 200, { ok: true, job: current });
  }
  if (fs.existsSync(outFileFor(found.dir, presetId))) {
    return json(res, 200, {
      ok: true,
      job: { state: 'done', percent: 100, preset: presetId, result: `${PREFIX}/api/result?code=${code}&preset=${presetId}` },
    });
  }

  const info = found.meta.duration ? found.meta : await probe(path.join(found.dir, 'source.mp4'));
  if (!info?.duration) return json(res, 422, { error: 'Durasi video tidak terbaca' });

  const queued = { state: 'queued', percent: 0, preset: presetId, error: null, startedAt: null, finishedAt: null };
  jobs.set(code, queued);
  writeJson(path.join(found.dir, 'render.json'), queued);

  queue = queue
    .then(() => render(code, found.dir, presetId, payload.intensity, info))
    .catch((error) => {
      log('queue error', error.message);
      const failed = { state: 'error', percent: 0, preset: presetId, error: error.message };
      jobs.set(code, failed);
      writeJson(path.join(found.dir, 'render.json'), failed);
    });

  return json(res, 200, { ok: true, job: queued });
}

function status(req, res, url) {
  const code = String(url.searchParams.get('code') || '').trim().toUpperCase();
  if (!CODE_RE.test(code)) return json(res, 400, { error: 'Kode tidak valid' });
  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  return json(res, 200, jobState(code, found.dir));
}

function session(req, res, url) {
  const code = String(url.searchParams.get('code') || '').trim().toUpperCase();
  if (!CODE_RE.test(code)) return json(res, 400, { error: 'Kode tidak valid' });
  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  return json(res, 200, found.meta);
}

function result(req, res, url) {
  const code = String(url.searchParams.get('code') || '').trim().toUpperCase();
  if (!CODE_RE.test(code)) return json(res, 400, { error: 'Kode tidak valid' });
  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  const presetId = String(url.searchParams.get('preset') || '').trim();

  if (presetId && PRESET_BY_ID.has(presetId)) {
    const file = outFileFor(found.dir, presetId);
    if (!fs.existsSync(file)) return json(res, 404, { error: 'Belum ada hasil untuk preset itu' });
    return streamFile(req, res, file, { download: url.searchParams.get('download') === '1' });
  }

  // Tanpa preset: kirim hasil terbaru yang ada.
  const persisted = readJson(path.join(found.dir, 'render.json'));
  const candidate = persisted?.preset && PRESET_BY_ID.has(persisted.preset)
    ? outFileFor(found.dir, persisted.preset)
    : null;
  if (candidate && fs.existsSync(candidate)) return streamFile(req, res, candidate);
  for (const p of PRESETS) {
    const file = outFileFor(found.dir, p.id);
    if (fs.existsSync(file)) return streamFile(req, res, file);
  }
  return json(res, 404, { error: 'Belum ada hasil render' });
}

function catalog(req, res) {
  return json(res, 200, {
    presets: PRESETS.map((p) => ({ id: p.id, name: p.name, tag: p.tag, note: p.note })),
    intensities: [
      { value: 0.6, label: 'Lembut' },
      { value: 1, label: 'Normal' },
      { value: 1.5, label: 'Kuat' },
    ],
    maxSeconds: MAX_SECONDS,
    maxBytes: MAX_BYTES,
  });
}

/**
 * Import preset Alight Motion:
 *   POST /am/detect   {url}                        deteksi (engine AM)
 *   POST /am/select   {id, project}                pilih salah satu project (mis. 1:1 / 9:16)
 *   GET  /am/preview  ?id&t&height                 frame pratinjau (engine, akurat)
 *   POST /am/clip     {id, startMs, durationMs}    klip pendek untuk diputar (cepat)
 *   POST /am/media    ?id&slot  body=file          ganti foto/video di satu slot
 *   POST /am/text     {id, layer, text}
 *   POST /am/layer    {id, layer, kind, values}
 *   POST /am/render   {id, width|height, fps, startMs, durationMs, backend}
 *   GET  /am/status   ?id
 *   GET  /am/result   ?id&backend=engine|fast
 */
async function handleAm(req, res, url, p, method) {
  const idOf = (v) => String(v || '').trim();
  const OK_ID = /^[a-f0-9]{12}$/;

  if (p === `${PREFIX}/api/am/detect`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const body = await readBody(req, 256 * 1024).catch(() => null);
    if (!body) return json(res, 400, { error: 'Body tidak terbaca' });
    let payload = {};
    try { payload = JSON.parse(body.toString('utf8') || '{}'); } catch {
      return json(res, 400, { error: 'JSON tidak valid' });
    }
    const source = String(payload.url || '').trim();
    if (!source) return json(res, 400, { error: 'URL preset kosong' });
    try {
      const project = await amjob.detect(source);
      return json(res, 200, { ok: true, project });
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/select`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const payload = await readBody(req, 64 * 1024).then((b) => JSON.parse(b.toString('utf8') || '{}')).catch(() => null);
    if (!payload) return json(res, 400, { error: 'JSON tidak valid' });
    const id = idOf(payload.id);
    if (!OK_ID.test(id)) return json(res, 400, { error: 'id tidak valid' });
    try {
      const project = await amjob.selectProject(id, payload.project);
      return json(res, 200, { ok: true, project });
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/preview`) {
    const id = idOf(url.searchParams.get('id'));
    if (!OK_ID.test(id)) return json(res, 400, { error: 'id tidak valid' });
    const at = Number(url.searchParams.get('t') || 0) || 0;
    const height = Number(url.searchParams.get('height') || 720) || 720;
    try {
      const file = await amjob.engineFrame(id, at, height);
      return streamFile(req, res, file);
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/clip`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const payload = await readBody(req, 64 * 1024).then((b) => JSON.parse(b.toString('utf8') || '{}')).catch(() => null);
    if (!payload) return json(res, 400, { error: 'JSON tidak valid' });
    const id = idOf(payload.id);
    if (!OK_ID.test(id)) return json(res, 400, { error: 'id tidak valid' });
    try {
      const file = await amjob.clip(id, {
        startMs: Number(payload.startMs) || 0,
        durationMs: Number(payload.durationMs) || 2400,
        height: Number(payload.height) || 360,
        fps: Number(payload.fps) || 15,
      });
      return streamFile(req, res, file);
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/media`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const id = idOf(url.searchParams.get('id'));
    const slot = String(url.searchParams.get('slot') || '').trim();
    if (!OK_ID.test(id) || !slot) return json(res, 400, { error: 'id/slot tidak valid' });
    let body;
    try {
      body = await readBody(req, 96 * 1024 * 1024);
    } catch (error) {
      return json(res, 413, { error: error.message });
    }
    if (!body || body.length < 1024) return json(res, 400, { error: 'File kosong' });
    const dir = amjob.dirOf(id);
    fs.mkdirSync(dir, { recursive: true });
    const probe = await new Promise((resolve) => {
      const chunks = body.subarray(0, 16);
      const isPng = chunks[0] === 0x89 && chunks[1] === 0x50;
      const isJpg = chunks[0] === 0xff && chunks[1] === 0xd8;
      const isMp4 = chunks[4] === 0x66 && chunks[5] === 0x74 && chunks[6] === 0x79;
      resolve(isPng ? 'png' : isJpg ? 'jpg' : isMp4 ? 'mp4' : 'bin');
    });
    const file = path.join(dir, `slot-${slot}-${Date.now()}.${probe}`);
    fs.writeFileSync(file, body);
    try {
      const result = await amjob.replaceMedia(id, { slot, uploadPath: file });
      return json(res, 200, { ok: true, file: path.basename(file), ...result });
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/text`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const payload = await readBody(req, 64 * 1024).then((b) => JSON.parse(b.toString('utf8') || '{}')).catch(() => null);
    if (!payload) return json(res, 400, { error: 'JSON tidak valid' });
    try {
      await amjob.setText(idOf(payload.id), payload.layer, String(payload.text ?? ''));
      return json(res, 200, { ok: true });
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/layer`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const payload = await readBody(req, 64 * 1024).then((b) => JSON.parse(b.toString('utf8') || '{}')).catch(() => null);
    if (!payload) return json(res, 400, { error: 'JSON tidak valid' });
    try {
      await amjob.setLayer(idOf(payload.id), {
        layer: payload.layer, kind: payload.kind || 'transform', values: payload.values,
      });
      return json(res, 200, { ok: true });
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/render`) {
    if (method !== 'POST') return json(res, 405, { error: 'POST dulu' });
    const payload = await readBody(req, 256 * 1024).then((b) => JSON.parse(b.toString('utf8') || '{}')).catch(() => null);
    if (!payload) return json(res, 400, { error: 'JSON tidak valid' });
    const id = idOf(payload.id);
    if (!OK_ID.test(id)) return json(res, 400, { error: 'id tidak valid' });
    const backend = payload.backend === 'engine' ? 'engine' : 'fast';
    try {
      const job = backend === 'engine'
        ? await amjob.engineRender(id, {
            height: Number(payload.height) || 360,
            fps: Number(payload.fps) || 30,
            startMs: Number(payload.startMs) || 0,
            durationMs: Number(payload.durationMs) || 0,
            quality: payload.quality,
          })
        : await amjob.render(id, {
            width: Number(payload.width) || 720,
            fps: Number(payload.fps) || 30,
            startMs: Number(payload.startMs) || 0,
            durationMs: Number(payload.durationMs) || 0,
            edits: payload.edits && typeof payload.edits === 'object' ? payload.edits : {},
          });
      return json(res, 200, { ok: true, job });
    } catch (error) {
      return json(res, 422, { error: error.message });
    }
  }

  if (p === `${PREFIX}/api/am/status`) {
    const id = idOf(url.searchParams.get('id'));
    if (!OK_ID.test(id)) return json(res, 400, { error: 'id tidak valid' });
    const state = amjob.stateOf(id);
    if (!state) return json(res, 404, { error: 'Project tidak dikenal' });
    return json(res, 200, state);
  }

  if (p === `${PREFIX}/api/am/result`) {
    const id = idOf(url.searchParams.get('id'));
    if (!OK_ID.test(id)) return json(res, 400, { error: 'id tidak valid' });
    const dir = amjob.dirOf(id);
    if (!fs.existsSync(dir)) return json(res, 404, { error: 'Project tidak dikenal' });
    const state = amjob.stateOf(id) || {};
    const backend = url.searchParams.get('backend') === 'engine' ? 'engine' : 'fast';
    const file = backend === 'engine'
      ? path.join(dir, `am-${Number(state.height) || 360}x${Number(state.fps) || 30}.mp4`)
      : path.join(dir, `out-${Number(state.width) || 720}x${Number(state.fps) || 30}.mp4`);
    if (!fs.existsSync(file)) return json(res, 404, { error: 'Belum ada hasil render' });
    return streamFile(req, res, file, { download: url.searchParams.get('download') === '1' });
  }

  return json(res, 404, { error: 'Endpoint Preset AM tidak ada' });
}

async function handle(req, res, url) {
  const p = url.pathname.replace(/\/+$/, '') || '/';
  if (!p.startsWith(PREFIX)) return false;
  const method = req.method || 'GET';
  try {
    if (p === `${PREFIX}/api/catalog`) {
      catalog(req, res);
      return true;
    }
    if (p === `${PREFIX}/api/upload`) {
      if (method !== 'POST') return json(res, 405, { error: 'POST dulu' }), true;
      await upload(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/render`) {
      if (method !== 'POST') return json(res, 405, { error: 'POST dulu' }), true;
      await startRender(req, res);
      return true;
    }
    if (p === `${PREFIX}/api/status`) {
      status(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/session`) {
      session(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/result`) {
      result(req, res, url);
      return true;
    }
    if (p.startsWith(`${PREFIX}/api/am/`)) {
      await handleAm(req, res, url, p, method);
      return true;
    }
    json(res, 404, { error: 'Endpoint Preset AM tidak ada' });
    return true;
  } catch (error) {
    log('error:', error.message);
    json(res, 500, { error: error.message });
    return true;
  }
}

module.exports = { handle, PRESETS, SPOOL };
