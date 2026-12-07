'use strict';

/**
 * Status HD — upload + render queue untuk video yang mau dipakai jadi status
 * WhatsApp. Dulu ini hidup di panel am (am.zavedya.id); sekarang ikut server
 * ini karena app ZaveDown yang jadi pintu masuknya.
 *
 * Alur lengkap:
 *   1. App upload video mentah ke POST /statushd/api/upload (body = file).
 *      Server menyimpan <SPOOL>/<KODE>/source.mp4 + session.json.
 *   2. App pilih kualitas → POST /statushd/api/render. ffmpeg meng-upscale
 *      (lanczos) ke 1080p60/720p60 dan progress-nya dipantau lewat
 *      /statushd/api/status, jadi app bisa menampilkan angka persen yang
 *      bergerak di bawah preview video.
 *   3. App menekan "Kirim kode" → chat WhatsApp terbuka dengan
 *      `.statushd <KODE>`; bot (plugins/maker/statushd.js) membaca spool yang
 *      sama dan mengirim videonya balik ke chat.
 *
 * Spool sengaja dipakai bersama dengan bot lewat filesystem
 * (/root/bot/data/statushd), bukan database atau IPC.
 */

const fs = require('node:fs');
const fsp = require('node:fs/promises');
const path = require('node:path');
const { spawn, execFile } = require('node:child_process');
const { promisify } = require('node:util');

const execFileAsync = promisify(execFile);

const SPOOL = process.env.STATUSDH_DIR || '/root/bot/data/statushd';
const MAX_SECONDS = Number(process.env.STATUSDH_MAX_SECONDS || 300);
// Cloudflare's free plan rejects request bodies over 100 MB, so stay under it.
const MAX_BYTES = Number(process.env.STATUSDH_MAX_BYTES || 90 * 1024 * 1024);
const PREFIX = '/statushd';

/*
 * Prioritas: TIDAK menurunkan resolusi/ketajaman. "1080p"/"720p" = sisi pendek,
 * jadi video portrait 1080×1906 tetap 1080×1906 (dulu scale=-2:1080 bikin turun
 * ke 608×1080 alias pecah). Video tidak pernah di-upscale.
 *
 * Kalau sumber sudah sesuai target, video di-stream copy (nol re-encode).
 * Re-encode hanya saat scale/ubah fps: crf 18 + plafon = bitrate sumber yang
 * diskalakan ke luas frame target, jadi detail tidak dibuang.
 */
const QUALITIES = {
  '1080p60': { side: 1080, fps: 60, crf: 18, maxrate: '16M', label: '1080p 60fps' },
  '720p60': { side: 720, fps: 60, crf: 18, maxrate: '8M', label: '720p 60fps' },
  // HD enhancer (menu "HD" di app): upscale 2x, frame rate & rasio tetap.
  hd2x: {
    label: 'HD 2×',
    maxSide: 2560,
    crf: 23,
    maxrate: '8M',
    filter:
      "scale=w='if(gte(iw,ih),min(iw*2,2560),-2)':h='if(gte(iw,ih),-2,min(ih*2,2560))':flags=lanczos," +
      'hqdn3d=1:0.8:6:6,unsharp=5:5:0.8:5:5:0.4,' +
      'eq=contrast=1.06:saturation=1.10:brightness=0.02',
  },
};

const scaleFilter = (side) =>
  `scale=w='if(gte(iw,ih),-2,min(iw,${side}))':h='if(gte(iw,ih),min(ih,${side}),-2)':flags=lanczos`;

/*
 * Upload dari app bisa bawa AAC yang channel layout-nya berubah jadi
 * "2 channels (LFE+LFE2)" di frame-frame terakhir (MediaMuxer nyalin sampel DASH
 * apa adanya). Resampler ffmpeg nolak layout itu, dan render mati di ~92% dengan
 * "Error while processing the decoded data for stream #0:1". Deteksi titik
 * rusaknya, lalu potong audionya sedikit sebelum titik itu.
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
    /*
     * Pakai JSON, bukan csv=p=0: di build ffmpeg ini pts_time frame AAC sering
     * kosong dan kolom kosong ikut dibuang, jadi parsing posisional meleset.
     * pkt_dts_time selalu ada dan cukup akurat untuk titik potong.
     */
    const frames = JSON.parse(stdout).frames || [];
    for (const f of frames) {
      if (!/lfe|unknown|sl\+sr|sr\+sl/i.test(String(f.channel_layout || ''))) continue;
      const t = Number(f.pts_time || f.pkt_dts_time);
      if (Number.isFinite(t) && t > 1) return t;
    }
    return null;
  } catch {
    return null;
  }
}

/** Nomor WhatsApp bot yang mengirim hasil render balik ke chat. */
const WA_NUMBER = process.env.STATUSDH_WA || '84899084251';
const PAGE = path.join(__dirname, 'public', 'statushd.html');

const CODE_RE = /^[A-Z0-9]{4,10}$/;
const ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

/** code -> { state, percent, quality, error, startedAt, finishedAt } */
const jobs = new Map();
let queue = Promise.resolve();

fs.mkdirSync(SPOOL, { recursive: true });

const log = (...args) => console.log('[statushd]', ...args);

function newCode() {
  for (let attempt = 0; attempt < 20; attempt++) {
    let code = '';
    for (let i = 0; i < 6; i++) code += ALPHABET[Math.floor(Math.random() * ALPHABET.length)];
    if (!fs.existsSync(path.join(SPOOL, code))) return code;
  }
  return `S${Date.now().toString(36).toUpperCase().slice(-5)}`;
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

function codeOf(url) {
  const raw = String(url.searchParams.get('code') || '').trim().toUpperCase();
  return CODE_RE.test(raw) ? raw : null;
}

function sessionOf(code) {
  const dir = path.join(SPOOL, code);
  const meta = readJson(path.join(dir, 'session.json'));
  if (!meta) return null;
  return { dir, meta };
}

function jobState(code, dir) {
  const persisted = readJson(path.join(dir, 'render.json'));
  const live = jobs.get(code);
  return {
    state: live?.state || persisted?.state || 'idle',
    percent: live?.percent ?? persisted?.percent ?? 0,
    quality: live?.quality || persisted?.quality || null,
    error: live?.error || persisted?.error || null,
    startedAt: live?.startedAt || persisted?.startedAt || null,
    finishedAt: live?.finishedAt || persisted?.finishedAt || null,
  };
}

const outFileFor = (dir, quality) => path.join(dir, `out-${quality}.mp4`);

function latestOut(dir, quality) {
  if (quality && QUALITIES[quality]) {
    const file = outFileFor(dir, quality);
    if (fs.existsSync(file)) return { file, quality };
  }
  for (const q of Object.keys(QUALITIES)) {
    const file = outFileFor(dir, q);
    if (fs.existsSync(file)) return { file, quality: q };
  }
  return null;
}

async function probe(file) {
  try {
    const { stdout } = await execFileAsync(
      'ffprobe',
      ['-v', 'error', '-print_format', 'json', '-show_format', '-show_streams', file],
      { maxBuffer: 4 * 1024 * 1024 },
    );
    const json = JSON.parse(stdout);
    const video = (json.streams || []).find((s) => s.codec_type === 'video') || {};
    return {
      width: Number(video.width) || 0,
      height: Number(video.height) || 0,
      duration: Number(json.format?.duration) || 0,
      size: Number(json.format?.size) || 0,
      fps: Number(String(video.avg_frame_rate || '0/0').split('/')[0]) || 0,
      bitRate: Number(video.bit_rate) || 0,
      audio: (json.streams || []).some((s) => s.codec_type === 'audio'),
    };
  } catch {
    return null;
  }
}

/** Streams a file with Range support (video tags need this to seek). */
function streamFile(req, res, file, { download = false } = {}) {
  const stat = fs.statSync(file);
  const range = req.headers.range;
  const name = path.basename(file);
  const headers = {
    'Content-Type': 'video/mp4',
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'no-store',
    ...(download ? { 'Content-Disposition': `attachment; filename="${name}"` } : {}),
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

async function render(code, dir, quality, meta) {
  const spec = QUALITIES[quality];
  const input = path.join(dir, 'source.mp4');
  const output = outFileFor(dir, quality);
  const temp = `${output}.part.mp4`;

  const state = {
    state: 'rendering',
    percent: 0,
    quality,
    startedAt: new Date().toISOString(),
  };
  jobs.set(code, state);
  writeJson(path.join(dir, 'render.json'), state);

  // Audio rusak di ekor → jangan decode lewat frame pertama yang layout-nya tidak valid.
  const breakAt = meta.audio ? await audioTailBreak(input) : null;
  const limit = breakAt === null ? 0 : Math.max(0, breakAt - 0.2);
  const hasAudio = !!meta.audio && (breakAt === null || limit >= 1);
  if (breakAt !== null) {
    log('audio frame tidak didukung mulai', breakAt.toFixed(2), 's → encode ulang audio sampai', limit.toFixed(2), 's');
  }

  /*
   * Stream-copy input dapat membawa packet AAC rusak melewati -t dan tetap
   * memicu decode error. Untuk sumber ber-layout AAC aneh, siapkan audio WAV
   * stereo dari rentang sehat saja; render kemudian memakai WAV ini dan tidak
   * pernah membaca frame audio rusak. Video tetap di-decode utuh.
   */
  let audioInput = input;
  let audioMap = '0:a:0';
  let audioFilter = 'aformat=channel_layouts=stereo';
  let audioTemp = null;
  if (hasAudio && breakAt !== null) {
    audioTemp = path.join(dir, `audio-${quality}.wav`);
    try {
      await execFileAsync('ffmpeg', [
        '-y', '-hide_banner', '-nostdin', '-loglevel', 'error',
        '-i', input, '-map', '0:a:0', '-t', limit.toFixed(3),
        '-af', 'aformat=channel_layouts=stereo', '-ar', '48000', '-ac', '2',
        '-c:a', 'pcm_s16le', audioTemp,
      ], { timeout: 120000, maxBuffer: 1024 * 1024 });
      audioInput = audioTemp;
      audioMap = '1:a:0';
      audioFilter = null;
    } catch (error) {
      log('gagal sanitasi audio', error.message);
      try { fs.rmSync(audioTemp, { force: true }); } catch {}
      audioTemp = null;
    }
  }
  const finalHasAudio = hasAudio && (!breakAt || Boolean(audioTemp));

  const kbpsOf = (v) => {
    const s = String(v || '').trim();
    if (/m$/i.test(s)) return Math.round(parseFloat(s) * 1000);
    return parseInt(s, 10) || 0;
  };

  // Bitrate video sumber (kalau sesi lama belum nyimpen, probe sekali).
  if (!meta.videoBitRate) {
    const fresh = await probe(input);
    if (fresh?.bitRate) meta = { ...meta, videoBitRate: fresh.bitRate };
  }

  /*
   * Kalau sumber sudah pas (tidak perlu scale, fps sama) video di-stream copy:
   * nol re-encode = nol penurunan ketajaman, byte-identik dengan sumber.
   * Re-encode hanya kalau memang harus scale/ubah fps; itu pun crf 18 dengan
   * plafon = bitrate sumber (bukan 80%) supaya tidak ada detail yang dibuang.
   */
  const srcShort = Math.min(Number(meta.width) || 0, Number(meta.height) || 0);
  const srcFps = Number(meta.fps) || 0;

  const srcKbps = Math.round((Number(meta.videoBitRate) || 0) / 1000);
  // Plafon ikut luas frame: 720p dari sumber 1080p = 44% luas → 44% bitrate,
  // jadi detail per pixel tetap setara sumber (bukan dikompres jadi pixel).
  let capKbps = kbpsOf(spec.maxrate) || 16000;
  if (srcKbps > 0) {
    const ratio = srcShort > spec.side ? (spec.side / srcShort) ** 2 : 1;
    capKbps = Math.max(2500, Math.min(capKbps, Math.round(srcKbps * ratio)));
  }

  // Tidak pernah upscale; scale hanya kalau sumber lebih besar dari target.
  const parts = [];
  if (spec.filter) parts.push(spec.filter);
  else if (srcShort > spec.side) parts.push(scaleFilter(spec.side));
  if (Math.abs(srcFps - spec.fps) > 1) parts.push(`fps=${spec.fps}`);
  const vf = parts.join(',');
  const copyVideo = !vf;

  return new Promise((resolve) => {
    const args = [
      '-y', '-hide_banner', '-nostdin', '-loglevel', 'error',
      '-i', input,
    ];
    if (audioInput !== input) args.push('-i', audioInput);
    args.push('-map', '0:v:0');
    if (finalHasAudio) {
      args.push('-map', audioMap);
      if (audioFilter) args.push('-af', audioFilter);
    } else {
      args.push('-an');
    }
    if (copyVideo) {
      args.push('-c:v', 'copy');
    } else {
      if (vf) args.push('-vf', vf);
      args.push(
        '-c:v', 'libx264', '-preset', 'medium', '-crf', String(spec.crf || 18),
        '-maxrate', `${capKbps}k`, '-bufsize', `${capKbps * 2}k`,
        '-pix_fmt', 'yuv420p',
      );
    }
    if (finalHasAudio) args.push('-c:a', 'aac', '-b:a', '192k', '-ar', '48000', '-ac', '2');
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
    child.on('error', (error) => {
      stderr += String(error?.message || error);
    });
    child.on('close', (exit) => {
      const ok = exit === 0 && fs.existsSync(temp) && fs.statSync(temp).size > 2048;
      if (audioTemp) {
        try { fs.rmSync(audioTemp, { force: true }); } catch {}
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
      } catch {
        /* already gone */
      }

      const finished = {
        state: ok ? 'done' : 'error',
        percent: ok ? 100 : state.percent,
        quality,
        error: ok ? null : stderr.trim().split('\n').pop() || 'ffmpeg gagal',
        startedAt: state.startedAt,
        finishedAt: new Date().toISOString(),
      };
      jobs.set(code, finished);
      writeJson(path.join(dir, 'render.json'), finished);
      log('render', code, quality, finished.state, `${finished.percent}%`);
      resolve(finished);
    });
  });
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
    let done = false;
    const fail = (err) => {
      if (done) return;
      done = true;
      req.unpipe();
      req.resume();
      reject(err);
    };
    req.on('data', (chunk) => {
      bytes += chunk.length;
      if (bytes > limit) {
        fail(Object.assign(new Error('too-big'), { status: 413 }));
        return;
      }
      chunks.push(chunk);
    });
    req.on('aborted', () => fail(Object.assign(new Error('aborted'), { status: 400 })));
    req.on('error', fail);
    req.on('end', () => {
      if (done) return;
      done = true;
      resolve(Buffer.concat(chunks));
    });
  });
}

// ---------------------------------------------------------------- handlers

async function upload(req, res, url) {
  const declared = Number(req.headers['content-length'] || 0);
  if (declared && declared > MAX_BYTES) {
    json(res, 413, { error: `Video maksimal ${Math.round(MAX_BYTES / 1048576)} MB` });
    return;
  }

  const code = newCode();
  const dir = path.join(SPOOL, code);
  await fsp.mkdir(dir, { recursive: true });
  const temp = path.join(dir, 'upload.bin');

  let bytes = 0;
  try {
    await new Promise((resolve, reject) => {
      const out = fs.createWriteStream(temp);
      const cleanup = (err) => {
        out.destroy();
        reject(err);
      };
      req.on('data', (chunk) => {
        bytes += chunk.length;
        if (bytes > MAX_BYTES) {
          cleanup(Object.assign(new Error('too-big'), { status: 413 }));
          req.unpipe(out);
          req.resume();
        }
      });
      req.on('aborted', () => cleanup(Object.assign(new Error('aborted'), { status: 400 })));
      req.on('error', cleanup);
      out.on('error', cleanup);
      out.on('finish', resolve);
      req.pipe(out);
    });
  } catch (err) {
    await fsp.rm(dir, { recursive: true, force: true }).catch(() => {});
    json(res, err.status || 400, {
      error: err.status === 413
        ? `Video maksimal ${Math.round(MAX_BYTES / 1048576)} MB`
        : 'Upload gagal / terputus',
    });
    return;
  }

  if (bytes === 0) {
    await fsp.rm(dir, { recursive: true, force: true }).catch(() => {});
    json(res, 413, { error: 'Video kosong' });
    return;
  }

  const info = await probe(temp);
  if (!info || !info.width || !info.height) {
    await fsp.rm(dir, { recursive: true, force: true }).catch(() => {});
    json(res, 422, { error: 'File bukan video yang bisa dibaca' });
    return;
  }
  if (info.duration > MAX_SECONDS) {
    await fsp.rm(dir, { recursive: true, force: true }).catch(() => {});
    json(res, 413, { error: `Durasi maksimal ${Math.round(MAX_SECONDS / 60)} menit` });
    return;
  }

  await fsp.rename(temp, path.join(dir, 'source.mp4'));
  const title = String(url.searchParams.get('title') || `${info.width}×${info.height}`).slice(0, 80);
  const meta = {
    code,
    title,
    source: 'app',
    createdAt: new Date().toISOString(),
    width: info.width,
    height: info.height,
    duration: info.duration,
    size: bytes,
    fps: info.fps || 0,
    videoBitRate: info.bitRate || 0,
    audio: info.audio,
  };
  writeJson(path.join(dir, 'session.json'), meta);
  log('upload', code, `${info.width}x${info.height}`, `${Math.round(bytes / 1024)}KB`);
  json(res, 200, {
    ...meta,
    wa: WA_NUMBER,
    qualities: Object.entries(QUALITIES).map(([key, value]) => ({ key, label: value.label })),
  });
}

function session(req, res, url) {
  const code = codeOf(url);
  if (!code) return json(res, 400, { error: 'Kode tidak valid' });
  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  const source = path.join(found.dir, 'source.mp4');
  if (!fs.existsSync(source)) return json(res, 410, { error: 'File sudah dihapus dari server' });

  const out = latestOut(found.dir, null);
  json(res, 200, {
    code,
    title: found.meta.title || 'Video',
    createdAt: found.meta.createdAt || null,
    width: found.meta.width || 0,
    height: found.meta.height || 0,
    duration: found.meta.duration || 0,
    size: fs.statSync(source).size,
    fps: found.meta.fps || 0,
    audio: found.meta.audio !== false,
    wa: WA_NUMBER,
    maxSeconds: MAX_SECONDS,
    qualities: Object.entries(QUALITIES).map(([key, value]) => ({ key, label: value.label })),
    job: jobState(code, found.dir),
    result: out ? `${PREFIX}/api/result?code=${code}&quality=${out.quality}` : null,
  });
}

function source(req, res, url) {
  const code = codeOf(url);
  if (!code) return res.writeHead(400).end();
  const found = sessionOf(code);
  if (!found) return res.writeHead(404).end();
  const file = path.join(found.dir, 'source.mp4');
  if (!fs.existsSync(file)) return res.writeHead(404).end();
  streamFile(req, res, file);
}

function result(req, res, url) {
  const code = codeOf(url);
  if (!code) return res.writeHead(400).end();
  const found = sessionOf(code);
  if (!found) return res.writeHead(404).end();
  const out = latestOut(found.dir, String(url.searchParams.get('quality') || ''));
  if (!out) return json(res, 404, { error: 'Belum ada hasil render' });
  streamFile(req, res, out.file, { download: url.searchParams.get('download') === '1' });
}

async function startRender(req, res, url) {
  const body = await readBody(req, 64 * 1024).catch(() => null);
  if (!body) return json(res, 400, { error: 'Body tidak terbaca' });
  let payload = {};
  try {
    payload = JSON.parse(body.toString('utf8') || '{}');
  } catch {
    return json(res, 400, { error: 'JSON tidak valid' });
  }

  const code = String(payload.code || url.searchParams.get('code') || '').trim().toUpperCase();
  if (!CODE_RE.test(code)) return json(res, 400, { error: 'Kode tidak valid' });
  const quality = String(payload.quality || '').trim();
  if (!QUALITIES[quality]) return json(res, 400, { error: 'Kualitas tidak dikenal' });

  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  const src = path.join(found.dir, 'source.mp4');
  if (!fs.existsSync(src)) return json(res, 410, { error: 'File sumber sudah dihapus' });

  const current = jobState(code, found.dir);
  if (current.state === 'rendering' || current.state === 'queued') {
    return json(res, 200, { ok: true, job: current });
  }
  if (fs.existsSync(outFileFor(found.dir, quality))) {
    return json(res, 200, { ok: true, job: { state: 'done', percent: 100, quality } });
  }

  const info = found.meta.duration ? found.meta : await probe(src);
  if (!info?.duration) return json(res, 422, { error: 'Durasi video tidak terbaca' });

  const queued = {
    state: 'queued',
    percent: 0,
    quality,
    error: null,
    startedAt: null,
    finishedAt: null,
  };
  jobs.set(code, queued);
  writeJson(path.join(found.dir, 'render.json'), queued);

  // One render at a time — a 1080p60 upscale already eats the CPU.
  queue = queue
    .then(() => render(code, found.dir, quality, info))
    .catch((error) => {
      const failed = {
        state: 'error',
        percent: 0,
        quality,
        error: String(error?.message || error),
      };
      jobs.set(code, failed);
      writeJson(path.join(found.dir, 'render.json'), failed);
      return failed;
    });

  json(res, 200, { ok: true, job: jobState(code, found.dir) });
}

function status(req, res, url) {
  const code = codeOf(url);
  if (!code) return json(res, 400, { error: 'Kode tidak valid' });
  const found = sessionOf(code);
  if (!found) return json(res, 404, { error: 'Kode tidak ditemukan' });
  const job = jobState(code, found.dir);
  const out = job.state === 'done' ? latestOut(found.dir, job.quality) : null;
  json(res, 200, {
    ...job,
    result: out ? `${PREFIX}/api/result?code=${code}&quality=${out.quality}` : null,
    size: out ? fs.statSync(out.file).size : 0,
  });
}

/**
 * Returns true when the request was a Status HD request (already answered), so
 * the caller's normal routing can stop.
 */
async function handle(req, res, url) {
  const p = url.pathname;
  if (p !== PREFIX && !p.startsWith(`${PREFIX}/`)) return false;

  const method = req.method || 'GET';
  try {
    if (p === PREFIX || p === `${PREFIX}/`) {
      if (method !== 'GET' && method !== 'HEAD') {
        json(res, 405, { error: 'GET saja' });
        return true;
      }
      try {
        const html = fs.readFileSync(PAGE);
        res.writeHead(200, {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-cache',
          'Content-Length': html.length,
        });
        if (method === 'HEAD') res.end();
        else res.end(html);
      } catch {
        json(res, 200, { ok: true, service: 'statushd' });
      }
      return true;
    }
    if (p === `${PREFIX}/api/upload`) {
      if (method !== 'POST') {
        json(res, 405, { error: 'POST dulu' });
        return true;
      }
      await upload(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/render`) {
      if (method !== 'POST') {
        json(res, 405, { error: 'POST dulu' });
        return true;
      }
      await startRender(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/session`) {
      session(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/status`) {
      status(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/source`) {
      source(req, res, url);
      return true;
    }
    if (p === `${PREFIX}/api/result`) {
      result(req, res, url);
      return true;
    }
    json(res, 404, { error: 'Endpoint Status HD tidak ada' });
    return true;
  } catch (err) {
    log('error:', err.message);
    if (!res.headersSent) json(res, err.status || 500, { error: 'server error' });
    else res.end();
    return true;
  }
}

module.exports = { handle, SPOOL, render, audioTailBreak };
