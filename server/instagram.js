'use strict';

/**
 * Instagram resolver + stream proxy lewat server.
 *
 * Kenapa ada: halaman embed Instagram menolak IP datacenter (balasannya shell
 * login, tanpa `video_url`), jadi HP yang kena balasan yang sama tidak bisa
 * mengunduh apa-apa. Halaman post biasa tetap dirender kalau User-Agent-nya
 * crawler (Googlebot): HTML-nya membawa `video_versions` / `image_versions2`
 * lengkap. Di sini hasilnya dipangkas jadi JSON kecil dan di-cache 10 menit,
 * jadi resolve kedua hampir instan.
 *
 *   GET /ig/resolve?url=https://www.instagram.com/reel/<code>/
 *   -> { platform, title, author, thumbnail, slides, downloads, stats, cached }
 *
 *   GET /stream?url=<cdninstagram/fbcdn mp4>   (Range didukung)
 *   -> byte stream; dipakai kalau CDN menolak koneksi HP (403/Referer).
 *
 * Tanpa dependensi: node:http + global fetch.
 */

const { Readable } = require('node:stream');

const UA =
  'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';

const TTL_MS = 10 * 60_000;
const MAX_CACHE = 200;
const cache = new Map();

const SHORTCODE = /instagram\.com\/(?:p|reel|reels|tv)\/([A-Za-z0-9_-]+)/i;

function log(...args) {
  console.log(new Date().toISOString(), ...args);
}

function decodeEntities(s) {
  return String(s)
    .replace(/&amp;/g, '&')
    .replace(/&quot;/g, '"')
    .replace(/&#0?39;/g, "'")
    .replace(/&#x27;/gi, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>');
}

function unescapeJson(s) {
  try {
    return JSON.parse(`"${s}"`);
  } catch {
    return s;
  }
}

function text(v) {
  if (typeof v !== 'string') return null;
  const t = decodeEntities(v).trim();
  return t === '' ? null : t;
}

function firstMatch(html, re) {
  const m = re.exec(html);
  return m ? m[1] : null;
}

/** Nilai paling dekat dengan post utama (halaman ikut memuat post suggested). */
function valueNear(html, key, anchor, re) {
  // Field media utama mengikuti `taken_at`; prioritaskan kemunculan setelah
  // anchor supaya caption post "suggested" tidak terpakai.
  let best = html.indexOf(key, anchor);
  if (best < 0) {
    let bestDistance = Infinity;
    for (let i = html.indexOf(key); i >= 0; i = html.indexOf(key, i + 1)) {
      const distance = Math.abs(i - anchor);
      if (distance < bestDistance) {
        bestDistance = distance;
        best = i;
      }
    }
  }
  if (best < 0) return null;
  return firstMatch(html.slice(best, best + 600), re);
}

function meta(html, prop) {
  const re = new RegExp(
    `<meta[^>]+property=["']${prop}["'][^>]+content=["']([^"']*)["']`,
    'i',
  );
  return text(firstMatch(html, re));
}

/** `https://www.instagram.com/reel/ABC/` -> `ABC` (null kalau bukan post). */
function shortcodeOf(url) {
  const m = SHORTCODE.exec(String(url || ''));
  return m ? m[1] : null;
}

/** Potongan JSON seimbang (array/objek) mulai dari `from`; aman untuk string. */
function balancedSlice(s, from, open, close) {
  const start = s.indexOf(open, from);
  if (start < 0) return null;
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = start; i < s.length; i++) {
    const c = s[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (c === '\\') escaped = true;
      else if (c === '"') inString = false;
      continue;
    }
    if (c === '"') inString = true;
    else if (c === open) depth++;
    else if (c === close) {
      depth--;
      if (depth === 0) return s.slice(start, i + 1);
    }
  }
  return null;
}

/** Identitas media dari URL CDN: nama file tanpa ekstensi (media id ada di situ). */
function mediaIdentity(url) {
  try {
    const name = new URL(url).pathname.split('/').pop() || '';
    return name.replace(/\.[a-z0-9]+$/i, '') || name;
  } catch {
    return String(url).split('?')[0];
  }
}

/**
 * Skor kandidat `image_versions2`: Instagram menaruh ukuran di `stp`
 * (`dst-jpg_e35_tt6` = asli, `_p1080x1080_` = padded, `c…a_…_s640x640_` = crop),
 * jadi versi asli menang, lalu yang paling besar.
 */
function candidateScore(c) {
  const url = String(c.url || '');
  const stp = (/[?&]stp=([^&]+)/.exec(url) || [])[1] || '';
  const size = /_s(\d+)x\d+/.exec(stp) || /_p(\d+)x\d+/.exec(stp);
  let score = size ? Number(size[1]) : 100000;
  if (/^c[\d.]+a_/.test(stp)) score *= 0.5;
  if (/_p\d+x\d+/.test(stp)) score *= 0.8;
  const area = (Number(c.width) || 0) * (Number(c.height) || 0);
  if (area > 0) score += Math.min(area, 1e9) / 1e9;
  return score;
}

function parseArray(raw) {
  try {
    const arr = JSON.parse(raw);
    return Array.isArray(arr) ? arr : [];
  } catch {
    // Halaman kadang memotong array; ambil URL-nya langsung.
    return [...raw.matchAll(/"url"\s*:\s*"((?:[^"\\]|\\.)*)"/g)].map((m) => ({
      url: unescapeJson(m[1]),
    }));
  }
}

/** Kandidat foto terbaik dari satu blok (`item` atau seluruh scope). */
function bestImage(block) {
  const at = block.indexOf('"image_versions2"');
  if (at < 0) return null;
  const raw = balancedSlice(block, at, '[', ']');
  if (!raw) return null;
  const list = parseArray(raw).filter((c) => c && typeof c.url === 'string');
  if (list.length === 0) return null;
  list.sort((a, b) => candidateScore(b) - candidateScore(a));
  return list[0].url.replace(/\\\//g, '/');
}

/** Video terbesar dari satu blok. */
function bestVideo(block) {
  const at = block.indexOf('"video_versions"');
  if (at < 0) return null;
  const raw = balancedSlice(block, at, '[', ']');
  if (!raw) return null;
  const list = parseArray(raw).filter((v) => v && typeof v.url === 'string');
  if (list.length === 0) return null;
  list.sort((a, b) => (Number(b.width) || 0) - (Number(a.width) || 0));
  return list[0].url.replace(/\\\//g, '/');
}

/**
 * Semua media post utama, urut seperti di post, satu entri per media:
 * video kalau slide-nya video, foto resolusi terbaik kalau gambar.
 */
function collectMedia(scope) {
  const out = [];
  const seen = new Set();
  const push = (kind, url) => {
    if (!url || !/^https?:/i.test(url)) return;
    const id = mediaIdentity(url);
    if (seen.has(id)) return;
    seen.add(id);
    out.push({ kind, url });
  };

  // Carousel: satu objek per slide, urutannya sama dengan urutan di post.
  const carouselAt = scope.indexOf('"carousel_media"');
  if (carouselAt >= 0) {
    const arr = balancedSlice(scope, carouselAt, '[', ']');
    if (arr) {
      let cursor = 0;
      for (;;) {
        const item = balancedSlice(arr, cursor, '{', '}');
        if (!item) break;
        cursor = arr.indexOf(item, cursor) + item.length;
        const video = bestVideo(item);
        if (video) push('video', video);
        else push('image', bestImage(item));
      }
    }
    if (out.length > 0) return out;
  }

  const video = bestVideo(scope);
  if (video) {
    push('video', video);
    return out;
  }
  // Post foto biasa: semua blok image_versions2, dedupe per media.
  for (let at = scope.indexOf('"image_versions2"'); at >= 0; at = scope.indexOf('"image_versions2"', at + 1)) {
    push('image', bestImage(scope.slice(at)));
  }
  return out;
}

/**
 * Pure: HTML post Instagram (versi crawler) -> media yang bisa diunduh.
 * Diekspor supaya bisa dites dari halaman contoh tanpa jaringan.
 */
function parseInstagram(html) {
  const downloads = [];

  // Halaman berisi postingan "suggested" juga; caption/like milik post utama
  // ada di sekitar `taken_at`-nya. Batasi pembacaan ke jendela itu supaya
  // judul dan statistik tidak tertukar dengan post lain.
  const anchor = html.indexOf('"taken_at"');
  const scope = anchor >= 0
    ? html.slice(Math.max(0, anchor - 2_000), anchor + 60_000)
    : html;

  // --- media (video + foto, sadar-carousel) --------------------------------
  // Satu post carousel punya satu `image_versions2` per slide, dan tiap slide
  // membawa belasan kandidat resolusi (media sama, `stp` beda). Parser lama
  // cuma mengambil blok pertama, jadi 2 foto tampil sebagai 14 unduhan. Sekarang
  // semua blok dibaca, resolusi terbaik dipilih per media, lalu di-dedupe.
  const items = collectMedia(scope);
  const videos = items.filter((i) => i.kind === 'video');
  const images = items.filter((i) => i.kind === 'image');

  videos.forEach((v, i) => {
    downloads.push({
      label: videos.length > 1 ? `Video ${i + 1} · MP4` : 'Video · MP4',
      url: v.url,
      quality: 'hd',
      format: 'MP4',
    });
  });
  images.forEach((img, i) => {
    downloads.push({
      label: images.length > 1 ? `Foto ${i + 1}` : 'Foto',
      url: img.url,
      quality: 'image',
      format: /\.png(\?|$)/i.test(img.url) ? 'PNG' : 'JPG',
    });
  });

  const ogImage = meta(html, 'og:image');
  // Kalau tidak ada media sama sekali tapi og:image ada, tetap beri satu foto.
  if (downloads.length === 0 && ogImage) {
    downloads.push({
      label: 'Foto',
      url: ogImage,
      quality: 'image',
      format: 'JPG',
    });
  }
  const slides = images.map((i) => i.url);
  if (slides.length === 0 && videos.length === 0 && ogImage) slides.push(ogImage);

  if (downloads.length === 0) return null;

  const caption = valueNear(
    html,
    '"caption"',
    anchor < 0 ? 0 : anchor,
    /"caption"\s*:\s*\{[\s\S]{0,400}?"text"\s*:\s*"((?:[^"\\]|\\.)*)"/,
  );
  const titleFromCaption = caption ? unescapeJson(caption).trim() : null;

  const ogTitle = meta(html, 'og:title');
  const ogDescription = meta(html, 'og:description');
  const author =
    (ogDescription || '').match(/-\s*([A-Za-z0-9_.]+)\s+on\s/)?.[1] ||
    firstMatch(html, /"username"\s*:\s*"([A-Za-z0-9_.]{2,40})"/) ||
    null;

  const title =
    titleFromCaption ||
    (ogTitle ? ogTitle.replace(/^.*?on Instagram:\s*/, '') : null) ||
    'Instagram';

  const avatar = firstMatch(
    html,
    /"profile_pic_url"\s*:\s*"(https:\\?\/\\?\/[^"]+)"/,
  );

  return {
    platform: 'instagram',
    title: title.replace(/^["“]|["”]$/g, '').trim() || 'Instagram',
    author,
    authorHandle: author ? `@${author}` : null,
    authorAvatar: avatar ? avatar.replace(/\\\//g, '/') : null,
    thumbnail: ogImage || slides[0] || null,
    // Video bukan slideshow; slides hanya diisi untuk post foto.
    slides: videos.length > 0 ? [] : slides,
    duration: Number(firstMatch(scope, /"video_duration"\s*:\s*([0-9.]+)/)) || null,
    stats: {
      likes: Number(valueNear(html, '"like_count"', anchor < 0 ? 0 : anchor, /"like_count"\s*:\s*(\d+)/)) || null,
      comments: Number(valueNear(html, '"comment_count"', anchor < 0 ? 0 : anchor, /"comment_count"\s*:\s*(\d+)/)) || null,
      views: Number(valueNear(html, '"play_count"', anchor < 0 ? 0 : anchor, /"play_count"\s*:\s*(\d+)/)) || null,
    },
    downloads,
    sourceUrl: null,
  };
}

async function fetchPost(url) {
  const res = await fetch(url, {
    headers: {
      'user-agent': UA,
      accept: 'text/html,application/xhtml+xml',
      'accept-language': 'en-US,en;q=0.9,id;q=0.8',
    },
    redirect: 'follow',
    signal: AbortSignal.timeout(20_000),
  });
  if (!res.ok) throw new Error(`instagram balas ${res.status}`);
  return { html: await res.text(), finalUrl: res.url };
}

async function resolve(input) {
  const raw = String(input || '').trim();
  if (!/^https?:\/\//i.test(raw)) throw new Error('url wajib http(s)');
  let code = shortcodeOf(raw);
  if (!code) {
    // Link share (`instagram.com/share/...`): ikuti redirect dulu.
    const { finalUrl, html } = await fetchPost(raw);
    code = shortcodeOf(finalUrl);
    if (!code) {
      const media = parseInstagram(html);
      if (media) return { ...media, sourceUrl: finalUrl };
      throw new Error('bukan link post/reel Instagram');
    }
    const hit = cache.get(code);
    if (hit && Date.now() - hit.at < TTL_MS) {
      return { ...hit.media, sourceUrl: raw, cached: true };
    }
    const media = parseInstagram(html);
    if (!media) throw new Error('media tidak ditemukan');
    store(code, { ...media, sourceUrl: raw });
    return { ...media, sourceUrl: raw, cached: false };
  }

  const hit = cache.get(code);
  if (hit && Date.now() - hit.at < TTL_MS) {
    return { ...hit.media, cached: true };
  }

  const errors = [];
  for (const kind of ['reel', 'p']) {
    try {
      const { html } = await fetchPost(`https://www.instagram.com/${kind}/${code}/`);
      const media = parseInstagram(html);
      if (!media) continue;
      media.sourceUrl = `https://www.instagram.com/${kind}/${code}/`;
      store(code, media);
      return { ...media, cached: false };
    } catch (err) {
      errors.push(err.message);
    }
  }
  throw new Error(errors.join('; ') || 'media tidak ditemukan');
}

function store(code, media) {
  if (cache.size >= MAX_CACHE) cache.delete(cache.keys().next().value);
  cache.set(code, { at: Date.now(), media });
}

function json(res, status, body, cacheSeconds = 0) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': cacheSeconds ? `public, max-age=${cacheSeconds}` : 'no-store',
    'Access-Control-Allow-Origin': '*',
  });
  res.end(JSON.stringify(body));
}

const PROXY_HOSTS = ['cdninstagram.com', 'fbcdn.net'];

function proxyAllowed(target) {
  try {
    const u = new URL(target);
    if (u.protocol !== 'https:') return false;
    return PROXY_HOSTS.some(
      (h) => u.hostname === h || u.hostname.endsWith(`.${h}`),
    );
  } catch {
    return false;
  }
}

/** Stream CDN dengan Range; hanya host Instagram/Facebook. */
async function proxy(req, res, url) {
  const target = url.searchParams.get('url') || '';
  if (!proxyAllowed(target)) {
    return json(res, 403, { error: 'host tidak diizinkan' });
  }
  const headers = { 'user-agent': UA, accept: '*/*' };
  for (const key of ['range', 'if-range', 'if-none-match', 'if-modified-since']) {
    if (req.headers[key]) headers[key] = req.headers[key];
  }
  let upstream;
  try {
    upstream = await fetch(target, {
      headers,
      redirect: 'follow',
      signal: AbortSignal.timeout(25_000),
    });
  } catch (err) {
    return json(res, 502, { error: `cdn: ${err.message}` });
  }
  const out = {};
  for (const key of [
    'content-type',
    'content-length',
    'content-range',
    'accept-ranges',
    'etag',
    'last-modified',
  ]) {
    const v = upstream.headers.get(key);
    if (v) out[key] = v;
  }
  out['cache-control'] = upstream.ok ? 'public, max-age=3600' : 'no-store';
  out['access-control-allow-origin'] = '*';
  res.writeHead(upstream.status, out);
  if (req.method === 'HEAD' || !upstream.body) {
    res.end();
    return;
  }
  await new Promise((resolveDone, reject) => {
    const body = Readable.fromWeb(upstream.body);
    body.on('error', reject);
    res.on('finish', resolveDone);
    res.on('close', resolveDone);
    body.pipe(res);
  }).catch(() => {
    try {
      res.destroy();
    } catch {}
  });
}

async function handle(req, res, url) {
  if (url.pathname !== '/ig/resolve' && url.pathname !== '/stream') return false;
  const method = req.method || 'GET';
  if (method !== 'GET' && method !== 'HEAD') {
    res.writeHead(405, { Allow: 'GET, HEAD' }).end();
    return true;
  }

  if (url.pathname === '/stream') {
    await proxy(req, res, url);
    return true;
  }

  const target = (url.searchParams.get('url') || '').trim();
  if (!target) {
    json(res, 400, { error: 'url wajib diisi' });
    return true;
  }
  const started = Date.now();
  try {
    const media = await resolve(target);
    const body = JSON.stringify(media);
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'public, max-age=600',
      'Access-Control-Allow-Origin': '*',
    });
    if (method === 'HEAD') res.end();
    else res.end(body);
    log('instagram', shortcodeOf(target) || target, body.length, media.cached ? 'cache' : `${Date.now() - started}ms`);
  } catch (err) {
    json(res, 502, { error: err.message });
  }
  return true;
}

module.exports = { handle, resolve, parseInstagram, shortcodeOf, proxyAllowed };
