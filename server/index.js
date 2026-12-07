'use strict';

/**
 * ZaveDown web + update mirror.
 *
 * The main download page (and the update endpoint the app talks to) lives here,
 * while the APK files keep being published on GitHub's public releases. This
 * process is the front door:
 *
 *   GET /                 landing page: version, changelog, per-ABI downloads
 *   GET /latest.json      the release manifest, with every URL pointing here
 *   GET /apk/<abi>        full APK, streamed (cached on first hit)
 *   GET /patch/<file>     bsdiff delta, streamed (cached on first hit)
 *   GET /healthz          liveness for the reverse proxy / uptime checks
 *
 * Why a mirror at all: GitHub's release CDN is slow from Indonesia and the app
 * only needs a manifest + a couple of MB of delta. Keeping the APK on GitHub
 * public means the release stays the source of truth (and a link people can
 * share), while downloads come from a box in the region.
 *
 * Deliberately dependency-free: node:http + global fetch, nothing to install.
 */

const http = require('node:http');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const path = require('node:path');
const { Readable } = require('node:stream');
const { pipeline } = require('node:stream/promises');
const statushd = require('./statushd');
const ampreset = require('./ampreset');
const lyricstyle = require('./lyricstyle');
const pinterest = require('./pinterest');
const instagram = require('./instagram');

const PORT = Number(process.env.PORT || 3500);
const HOST = process.env.HOST || '127.0.0.1';
const REPO = process.env.REPO || 'zavedyaid/zavedown';
const SELF = (process.env.SELF || 'https://zavedown.zavedya.id').replace(/\/+$/, '');
const CACHE_DIR = process.env.CACHE_DIR || '/var/lib/zavedown-web/cache';
const ASSETS_DIR = process.env.ASSETS_DIR || path.join(__dirname, '..', 'assets');

const GITHUB_LATEST = `https://github.com/${REPO}/releases/latest/download`;
const UA = 'zavedown-web/1.0 (+https://zavedown.zavedya.id)';
const MANIFEST_TTL = 60_000;
const SUM_TTL = 5 * 60_000;

const ABIS = ['arm64-v8a', 'armeabi-v7a', 'x86_64'];
/** ABI yang dipakai kalau link tidak menyebut ABI (`/apk/zavedown.apk`). */
const DEFAULT_ABI = process.env.DEFAULT_ABI || 'arm64-v8a';

/** `zavedown-arm64-v8a.apk`, legacy `zavedown.apk`, `...from-12807.bsdiff`. */
const FILE_NAME = /^(?:zavedown(?:-(?:arm64-v8a|armeabi-v7a|x86_64))?\.apk|zavedown-(?:arm64-v8a|armeabi-v7a|x86_64)\.from-\d{3,10}\.bsdiff)$/;

const { renderPage } = require('./page');

// ---------------------------------------------------------------- utilities

function fmtBytes(bytes) {
  if (!bytes) return '';
  const kb = 1024;
  if (bytes < kb) return `${bytes} B`;
  if (bytes < kb * kb) return `${Math.round(bytes / kb)} KB`;
  const mb = bytes / (kb * kb);
  const text = mb >= 100 ? mb.toFixed(0) : mb.toFixed(1);
  return `${text.replace('.', ',')} MB`;
}

function log(...args) {
  console.log(new Date().toISOString(), ...args);
}

// ---------------------------------------------------------------- manifest

let manifestCache = { at: 0, raw: null, rewritten: null };

async function fetchJson(url) {
  const res = await fetch(url, {
    headers: { 'user-agent': UA, 'cache-control': 'no-cache', accept: 'application/json' },
    redirect: 'follow',
    signal: AbortSignal.timeout(20_000),
  });
  if (!res.ok) throw new Error(`${url} -> ${res.status}`);
  return JSON.parse(await res.text());
}

function rewriteManifest(raw) {
  const out = JSON.parse(JSON.stringify(raw));
  out.apkUrl = `${SELF}/apk/${DEFAULT_ABI}`;
  const abis = out.abis && typeof out.abis === 'object' ? out.abis : {};
  for (const abi of Object.keys(abis)) {
    const asset = abis[abi];
    if (!asset || typeof asset !== 'object') continue;
    if (asset.url) asset.url = `${SELF}/apk/${abi}`;
    const lists = [];
    if (Array.isArray(asset.patches)) lists.push(...asset.patches);
    if (asset.patch && typeof asset.patch === 'object') lists.push(asset.patch);
    for (const patch of lists) {
      if (!patch || !patch.url) continue;
      let name = '';
      try {
        name = path.basename(new URL(patch.url, 'https://github.com').pathname);
      } catch {
        name = '';
      }
      if (FILE_NAME.test(name)) patch.url = `${SELF}/patch/${name}`;
    }
  }
  out.mirrored = { host: SELF, source: `https://github.com/${REPO}/releases/latest` };
  return out;
}

async function manifest() {
  const now = Date.now();
  if (manifestCache.rewritten && now - manifestCache.at < MANIFEST_TTL) {
    return manifestCache.rewritten;
  }
  try {
    const raw = await fetchJson(`${GITHUB_LATEST}/latest.json`);
    const rewritten = rewriteManifest(raw);
    manifestCache = { at: now, raw, rewritten };
    log('manifest refreshed', raw.versionName, `(${Object.keys(raw.abis || {}).length} abi)`);
    return rewritten;
  } catch (err) {
    log('manifest fetch failed:', err.message);
    // Serve the last good copy rather than a 5xx: a stale version number is much
    // better than an app that thinks it cannot check for updates.
    if (manifestCache.rewritten) return manifestCache.rewritten;
    throw err;
  }
}

// ---------------------------------------------------------------- file cache

const inflight = new Map();

/**
 * On-disk name for a request. Stable per release for APKs: the URL stays
 * `/apk/<abi>` forever, so keying the cache by the plain name served the first
 * APK it ever downloaded — after a release the manifest pointed at 1.8.9 while
 * this box kept handing out 1.8.8, and the app's SHA-256 check rejected every
 * full download. Deltas embed the base version in their name and never change,
 * so they keep the plain name.
 */
async function cachePlanFor(name) {
  if (!name.endsWith('.apk')) return { key: name, version: null };
  try {
    const m = await manifest();
    const v = String(m.versionName || '').replace(/[^0-9A-Za-z._-]/g, '');
    if (v) return { key: `v${v}-${name}`, version: v };
  } catch {
    /* manifest down: keep serving whatever is cached under the plain name */
  }
  return { key: name, version: null };
}

async function cachedFile(name) {
  if (!FILE_NAME.test(name)) throw Object.assign(new Error('nama file tidak dikenal'), { status: 404 });
  const { key, version } = await cachePlanFor(name);
  const dest = path.join(CACHE_DIR, key);
  try {
    const st = await fsp.stat(dest);
    if (st.size > 0) return dest;
  } catch {
    /* not cached yet */
  }

  let job = inflight.get(key);
  if (!job) {
    job = (async () => {
      await fsp.mkdir(CACHE_DIR, { recursive: true });
      const tmp = `${dest}.${process.pid}.part`;
      const started = Date.now();
      const res = await fetch(`${GITHUB_LATEST}/${encodeURIComponent(name)}`, {
        headers: { 'user-agent': UA },
        redirect: 'follow',
        signal: AbortSignal.timeout(120_000),
      });
      if (!res.ok || !res.body) throw Object.assign(new Error(`github ${res.status}`), { status: 502 });
      await pipeline(Readable.fromWeb(res.body), fs.createWriteStream(tmp));
      await fsp.rename(tmp, dest);
      const st = await fsp.stat(dest);
      log('cached', key, fmtBytes(st.size), `${Date.now() - started}ms`);
      await pruneApks(version);
    })().finally(() => inflight.delete(key));
    inflight.set(key, job);
  }
  await job;
  return dest;
}

/**
 * Keeps every APK of the current release (one per ABI) and drops the rest —
 * APKs from older releases plus the unversioned leftovers from before the cache
 * was versioned — so the box holds ~3 × 20 MB instead of growing by 60 MB per
 * release. Patches stay: their names are immutable.
 *
 * `keepVersion` is the release being served; null (manifest down, plain-name
 * key) means "don't prune", otherwise a single download would evict the other
 * ABIs of the same release and every downloader would hit GitHub again.
 */
async function pruneApks(keepVersion) {
  if (!keepVersion) return;
  const prefix = `v${keepVersion}-`;
  try {
    const entries = await fsp.readdir(CACHE_DIR);
    await Promise.all(
      entries
        .filter((f) => f.endsWith('.apk') && !f.startsWith(prefix))
        .map((f) => fsp.unlink(path.join(CACHE_DIR, f)).catch(() => {})),
    );
  } catch {
    /* cache dir unreadable: nothing to prune */
  }
}

function contentType(name) {
  if (name.endsWith('.apk')) return 'application/vnd.android.package-archive';
  return 'application/octet-stream';
}

function cacheHeader(name) {
  return name.endsWith('.apk')
    ? 'public, max-age=86400, stale-while-revalidate=604800'
    : 'public, max-age=604800, immutable';
}

async function sendFile(req, res, name) {
  const file = await cachedFile(name);
  const st = await fsp.stat(file);
  const etag = `"${st.size.toString(16)}-${Math.floor(st.mtimeMs).toString(16)}"`;

  res.setHeader('Content-Type', contentType(name));
  res.setHeader('Cache-Control', cacheHeader(name));
  res.setHeader('Accept-Ranges', 'bytes');
  res.setHeader('ETag', etag);
  res.setHeader('Content-Disposition', `attachment; filename="${name}"`);

  if (req.headers['if-none-match'] === etag) {
    res.writeHead(304).end();
    return;
  }

  const range = req.headers.range;
  let start = 0;
  let end = st.size - 1;
  let status = 200;
  if (range) {
    const m = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
    if (m) {
      if (m[1] === '' && m[2] !== '') {
        // Suffix range: last N bytes.
        start = Math.max(0, st.size - Number(m[2]));
      } else {
        start = Number(m[1] || 0);
        if (m[2] !== '') end = Math.min(end, Number(m[2]));
      }
      if (start > end || start >= st.size) {
        res.writeHead(416, { 'Content-Range': `bytes */${st.size}` }).end();
        return;
      }
      status = 206;
      res.setHeader('Content-Range', `bytes ${start}-${end}/${st.size}`);
    }
  }

  res.setHeader('Content-Length', end - start + 1);
  res.writeHead(status);
  if (req.method === 'HEAD') {
    res.end();
    return;
  }
  await pipeline(fs.createReadStream(file, { start, end }), res).catch(() => {});
}

// ---------------------------------------------------------------- static

const STATIC = {
  '/brand/logo.png': 'assets/brand/logo.png',
  '/brand/logo_tile.png': 'assets/brand/logo_tile.png',
  '/fonts/Anton-Regular.ttf': 'assets/fonts/Anton-Regular.ttf',
  '/fonts/DMMono-Regular.ttf': 'assets/fonts/DMMono-Regular.ttf',
  '/fonts/DMMono-Medium.ttf': 'assets/fonts/DMMono-Medium.ttf',
  '/favicon.ico': 'assets/brand/logo_tile.png',
};

async function sendStatic(res, relPath) {
  const file = path.join(ASSETS_DIR, relPath.replace(/^assets\//, ''));
  try {
    const buf = await fsp.readFile(file);
    const ext = path.extname(file).toLowerCase();
    const type = ext === '.png'
      ? 'image/png'
      : ext === '.ttf'
        ? 'font/ttf'
        : ext === '.ico'
          ? 'image/x-icon'
          : 'application/octet-stream';
    res.writeHead(200, {
      'Content-Type': type,
      'Content-Length': buf.length,
      'Cache-Control': 'public, max-age=2592000, immutable',
      'Access-Control-Allow-Origin': '*',
    });
    res.end(buf);
  } catch {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' }).end('not found');
  }
}

// ---------------------------------------------------------------- routing

async function handle(req, res) {
  const url = new URL(req.url, SELF);
  const method = req.method || 'GET';

  // Status HD (upload → render → kode buat bot) punya route + method sendiri
  // (POST body besar), jadi dicek sebelum filter GET/HEAD di bawah.
  if (await statushd.handle(req, res, url)) return;

  // Render Preset AM: katalog preset gaya Alight Motion + render ffmpeg.
  if (await ampreset.handle(req, res, url)) return;

  // Studio Lirik v2: katalog style + proxy render (lihat lyricstyle.js).
  if (await lyricstyle.handle(req, res, url)) return;

  if (method !== 'GET' && method !== 'HEAD') {
    res.writeHead(405, { Allow: 'GET, HEAD' }).end();
    return;
  }

  const p = url.pathname;

  // Resolver Instagram (crawl halaman versi Googlebot) + proxy stream CDN.
  if (await instagram.handle(req, res, url)) return;

  // Pencarian Pinterest (halaman redux ~1,4 MB dipangkas jadi JSON kecil).
  if (await pinterest.handle(req, res, url)) return;

  if (p === '/healthz') {
    const body = JSON.stringify({ ok: true, version: manifestCache.raw?.versionName || null });
    res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
    res.end(body);
    return;
  }

  if (p === '/latest.json') {
    try {
      const json = await manifest();
      const body = JSON.stringify(json, null, 2);
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'public, max-age=60',
        'Access-Control-Allow-Origin': '*',
      });
      if (method === 'HEAD') res.end();
      else res.end(body);
    } catch (err) {
      res.writeHead(503, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' })
        .end(JSON.stringify({ error: 'manifest tidak tersedia' }));
    }
    return;
  }

  // Iklan slide di beranda app (lib/widgets/promo_carousel.dart). Sengaja file
  // JSON terpisah: promo baru cukup diedit di sini + restart, tanpa rilis APK.
  if (p === '/promo.json') {
    try {
      const body = await fsp.readFile(path.join(__dirname, 'promo.json'));
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'public, max-age=300',
        'Access-Control-Allow-Origin': '*',
      });
      if (method === 'HEAD') res.end();
      else res.end(body);
    } catch (err) {
      // App punya daftar cadangan sendiri; 503 bikin dia tetap jalan.
      res
        .writeHead(503, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' })
        .end(JSON.stringify({ slides: [], error: 'promo tidak tersedia' }));
    }
    return;
  }

  const apk = p.match(/^\/apk\/([A-Za-z0-9._-]+)$/);
  if (apk) {
    // Accepts both `/apk/arm64-v8a` (what the manifest advertises) and
    // `/apk/zavedown-arm64-v8a.apk` (what someone may paste by hand).
    let abi = apk[1].replace(/^zavedown-/, '').replace(/\.apk$/, '');
    // Alias lama /apk/zavedown.apk (manifest app <= 1.8) tidak dilayani
    // langsung: Cloudflare menyimpannya sampai sehari, jadi setelah rilis URL
    // itu masih menyajikan APK versi lama dan pemeriksaan SHA di app menolak
    // unduhannya. Arahkan ke URL ber-ABI yang selalu diambil dari origin.
    if (abi === 'zavedown' || abi === 'apk' || abi === '') {
      res.writeHead(302, { Location: `/apk/${DEFAULT_ABI}`, 'Cache-Control': 'no-store' }).end();
      return;
    }
    if (!ABIS.includes(abi)) {
      res.writeHead(404, { 'Content-Type': 'text/plain' }).end('abi tidak dikenal');
      return;
    }
    await sendFile(req, res, `zavedown-${abi}.apk`);
    return;
  }

  const patch = p.match(/^\/patch\/([A-Za-z0-9._-]+\.bsdiff)$/);
  if (patch) {
    await sendFile(req, res, patch[1]);
    return;
  }

  if (STATIC[p]) {
    await sendStatic(res, STATIC[p]);
    return;
  }

  if (p === '/' || p === '/index.html' || p === '/download') {
    let info = null;
    try {
      info = await manifest();
    } catch {
      info = null;
    }
    const html = renderPage({
      self: SELF,
      repo: REPO,
      info,
      fmtBytes,
      abis: ABIS,
    });
    res.writeHead(200, {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'public, max-age=60',
    });
    if (method === 'HEAD') res.end();
    else res.end(html);
    return;
  }

  if (p === '/robots.txt') {
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end(`User-agent: *\nAllow: /\nSitemap: ${SELF}/sitemap.xml\n`);
    return;
  }

  res.writeHead(404, { 'Content-Type': 'text/html; charset=utf-8' });
  res.end(`<!doctype html><meta charset="utf-8"><title>404</title>
<body style="font-family:monospace;background:#131316;color:#f5f5f5;padding:40px">
<h1>404</h1><p>Halaman tidak ada. <a style="color:#f4483a" href="/">Balik ke halaman unduh</a>.</p>`);
}

const server = http.createServer((req, res) => {
  const started = Date.now();
  res.on('finish', () => {
    const xff = (req.headers['x-forwarded-for'] || '').split(',')[0].trim();
    log(req.method, req.url, res.statusCode, `${Date.now() - started}ms`, xff);
  });
  handle(req, res).catch((err) => {
    const status = err.status || 500;
    log('handler error:', err.message);
    if (!res.headersSent) {
      res.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' });
    }
    res.end(status === 404 ? 'tidak ada' : 'server error');
  });
});

server.keepAliveTimeout = 65_000;
server.headersTimeout = 70_000;
server.listen(PORT, HOST, () => log(`zavedown-web listen ${HOST}:${PORT} mirror=${SELF} repo=${REPO}`));

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    log('shutdown', sig);
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 5000).unref();
  });
}
