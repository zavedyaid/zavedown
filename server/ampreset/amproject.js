'use strict';

/**
 * Alight Motion project: resolver + parser.
 *
 * Sumber yang didukung:
 *   - link share  https://alightcreative.com/am/share/u/<user>/p/<pid>
 *     (XML diambil lewat resolver publik yang sama dengan situs AM kita)
 *   - Google Drive: https://drive.google.com/file/d/<id>/view
 *   - URL XML langsung, atau XML mentah (body upload)
 *
 * Hasil parse = struktur netral yang dipakai renderer canvas
 * (`ampreset/public/amcanvas.html`): scene + daftar layer dengan transform,
 * opacity, fill, effect, dan keyframe-nya.
 */

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

const RESOLVER = process.env.AM_XML_RESOLVER || 'https://am.zervida.my.id/api/project-xml';
const MEDIA_BASE = process.env.AM_MEDIA_BASE || 'https://am.zervida.my.id/api/link';
const CACHE = process.env.AM_PROJECT_CACHE || path.join(__dirname, '..', '.spool', 'ampreset', '_projects');

fs.mkdirSync(CACHE, { recursive: true });

const log = (...a) => console.log('[amproject]', ...a);
const num = (v, d = 0) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : d;
};

/* ---------------------------------------------------------------- resolving */

function shareParts(url) {
  const m = /alightcreative\.com\/am\/share\/u\/([^/]+)\/p\/([^/?#]+)/i.exec(url);
  return m ? { user: m[1], pid: m[2] } : null;
}

function driveId(url) {
  const m = /drive\.google\.com\/(?:file\/d\/|open\?id=|uc\?(?:export=download&)?id=)([A-Za-z0-9_-]{10,})/.exec(url);
  return m ? m[1] : null;
}

async function fetchText(url, { timeout = 45000 } = {}) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeout);
  try {
    const res = await fetch(url, {
      signal: ctrl.signal,
      headers: { 'User-Agent': 'Mozilla/5.0 (Linux; Android 13) ZaveDown/1.0', Accept: '*/*' },
      redirect: 'follow',
    });
    if (!res.ok) throw new Error(`HTTP ${res.status} dari ${new URL(url).host}`);
    return await res.text();
  } finally {
    clearTimeout(timer);
  }
}

/** Deteksi jenis sumber lalu ambil XML-nya. */
async function resolveXml(source) {
  const raw = String(source || '').trim();
  if (!raw) throw new Error('URL kosong');

  // XML mentah (paste isi file .xml, bukan link)
  if (raw.startsWith('<')) return { xml: raw, kind: 'inline', pid: null, user: null, sourceUrl: null };

  const share = shareParts(raw);
  if (share) {
    const body = await fetchText(`${RESOLVER}?url=${encodeURIComponent(raw)}`);
    const json = JSON.parse(body);
    if (!json.xml) throw new Error(json.error || 'Preset tidak bisa dibaca dari link itu');
    return { xml: json.xml, kind: 'share', pid: share.pid, user: share.user, sourceUrl: raw };
  }

  const did = driveId(raw);
  if (did) {
    const direct = `https://drive.google.com/uc?export=download&id=${did}`;
    let body = await fetchText(direct);
    // File yang tidak kecil: Drive balas halaman "virus scan warning" dengan
    // form tersembunyi (id/export/confirm/uuid). Tanpa uuid, unduhan balik HTML.
    if (!body.trim().startsWith('<scene') && !body.includes('Created by Alight')) {
      const uuid = /name="uuid"\s+value="([^"]+)"/.exec(body);
      const confirm = /name="confirm"\s+value="([^"]+)"/.exec(body);
      if (uuid) {
        body = await fetchText(
          `https://drive.usercontent.google.com/download?id=${encodeURIComponent(did)}`
          + `&export=download&confirm=${encodeURIComponent(confirm ? confirm[1] : 't')}`
          + `&uuid=${encodeURIComponent(uuid[1])}`,
        );
      }
      if (!body.trim().startsWith('<scene') && !body.includes('Created by Alight')) {
        if (/<html/i.test(body)) {
          throw new Error('File Drive tidak bisa diunduh langsung (minta izin akses / bukan file publik)');
        }
      }
    }
    const sceneOk = /<scene\b/.test(body) || /Created by Alight Motion/i.test(body);
    if (!sceneOk) throw new Error('File Drive itu bukan XML preset Alight Motion');
    return { xml: body, kind: 'drive', pid: null, user: null, sourceUrl: raw };
  }

  const xml = await fetchText(raw);
  if (!xml.trim().startsWith('<')) throw new Error('URL itu tidak mengembalikan XML preset');
  return { xml, kind: 'url', pid: null, user: null, sourceUrl: raw };
}

/* ------------------------------------------------------------------ parsing */

function parseVec(v) {
  if (v == null || v === '') return null;
  if (Array.isArray(v)) return v.map((x) => num(x));
  const parts = String(v).split(',').map((x) => num(x, NaN));
  return parts.every((x) => Number.isFinite(x)) ? parts : null;
}

/**
 * Satu properti animasi: `static` (nilai terakhir yang bukan kf) plus daftar
 * keyframe ternormalisasi waktu 0..1 dari durasi layer.
 */
function readProp(el) {
  if (!el) return null;
  const kfs = [];
  for (const kf of el.children || []) {
    if (kf.tagName !== 'kf') continue;
    const t = num(kf.getAttribute('t'), NaN);
    const raw = kf.getAttribute('v');
    if (!Number.isFinite(t) || raw == null) continue;
    const vec = parseVec(raw);
    kfs.push({ t: Math.max(0, Math.min(1, t)), v: vec || num(raw, 0), e: kf.getAttribute('e') || '' });
  }
  kfs.sort((a, b) => a.t - b.t);
  const direct = parseVec(el.getAttribute('value'));
  const fallback = kfs.length ? kfs[kfs.length - 1].v : (direct || num(el.getAttribute('value'), 0));
  return kfs.length ? { v: fallback, kf: kfs } : { v: fallback, kf: [] };
}

function child(el, name) {
  if (!el) return null;
  for (const c of el.children || []) if (c.tagName === name) return c;
  return null;
}

function readEffects(el) {
  const out = [];
  for (const c of el.children || []) {
    if (c.tagName !== 'effect') continue;
    const props = {};
    for (const p of c.children || []) {
      if (p.tagName !== 'property') continue;
      const name = p.getAttribute('name');
      if (!name) continue;
      const type = p.getAttribute('type') || 'float';
      const prop = readProp(p);
      props[name] = {
        type,
        v: type === 'bool' ? String(p.getAttribute('value')) === 'true' : (prop ? prop.v : 0),
        kf: prop ? prop.kf : [],
        raw: p.getAttribute('value') || '',
      };
    }
    out.push({ id: c.getAttribute('id') || '', props });
  }
  return out;
}

function readText(el) {
  const t = child(el, 'text') || (el.tagName === 'text' ? el : null);
  if (!t) return null;
  const value = (t.textContent || '').trim();
  return {
    value,
    size: num(t.getAttribute('fontSize') || t.getAttribute('size'), 64),
    color: t.getAttribute('color') || '#ffffffff',
    align: t.getAttribute('align') || 'center',
    font: t.getAttribute('font') || 'sans-serif',
    bold: t.getAttribute('bold') === 'true',
    italic: t.getAttribute('italic') === 'true',
  };
}

/** Parse XML preset jadi struktur yang aman dipakai renderer. */
function parseProject(xml, meta = {}) {
  // Buang komentar/DOCTYPE supaya xmldom kecil di bawah tidak tersandung.
  const doc = parseXml(xml);
  const sceneEl = doc;
  if (!sceneEl || sceneEl.tagName !== 'scene') throw new Error('XML bukan scene Alight Motion');

  const width = num(sceneEl.getAttribute('width'), 1080);
  const height = num(sceneEl.getAttribute('height'), 1920);
  const fps = Math.max(12, Math.min(120, num(sceneEl.getAttribute('fps'), 30)));
  const totalTime = num(sceneEl.getAttribute('totalTime'), 0);

  const media = [];
  for (const c of sceneEl.children || []) {
    if (c.tagName !== 'media') continue;
    media.push({
      uri: c.getAttribute('uri') || '',
      name: (c.getAttribute('filename') || c.getAttribute('uri') || '').replace(/^amproj:/, ''),
      type: c.getAttribute('type') || '',
      durationMs: num(c.getAttribute('duration'), 0),
      size: num(c.getAttribute('size'), 0),
    });
  }

  const layers = [];
  let order = 0;
  const layerTags = new Set(['shape', 'text', 'text_old', 'nullobj', 'precomp', 'shape_group']);
  for (const c of sceneEl.children || []) {
    if (!layerTags.has(c.tagName)) continue;
    const start = num(c.getAttribute('startTime'), 0);
    const end = num(c.getAttribute('endTime'), totalTime || start + 1000);
    const transformEl = child(c, 'transform');
    const fillType = c.getAttribute('fillType') || '';
    const fillImage = (c.getAttribute('fillImage') || '').replace(/^amproj:/, '');
    const fillColor = c.getAttribute('fillColor') || c.getAttribute('color') || '';
    const layer = {
      id: c.getAttribute('id') || `L${order}`,
      type: c.tagName === 'nullobj' ? 'null' : (c.tagName === 'precomp' ? 'precomp' : (c.tagName === 'text' || c.tagName === 'text_old' ? 'text' : 'shape')),
      order: order++,
      startMs: start,
      endMs: Math.max(end, start + 1),
      name: c.getAttribute('name') || c.getAttribute('title') || '',
      shape: (c.getAttribute('s') || '').replace(/^\./, '') || 'rect',
      fill: {
        kind: fillType || (fillImage ? 'media' : (fillColor ? 'color' : 'none')),
        media: fillImage,
        color: fillColor,
        mode: c.getAttribute('mediaFillMode') || 'fill',
      },
      transform: {
        location: readProp(child(transformEl, 'location')),
        scale: readProp(child(transformEl, 'scale')),
        rotation: readProp(child(transformEl, 'rotation')),
        anchor: readProp(child(transformEl, 'anchor')),
      },
      opacity: readProp(child(c, 'opacity')),
      effects: readEffects(c),
      text: readText(c),
      visible: true,
    };
    // Layer tanpa isi sama sekali tetap dicatat; renderer akan melewatinya.
    layers.push(layer);
  }

  // Audio: track terpisah di scene.
  let audio = null;
  for (const c of sceneEl.children || []) {
    if (c.tagName !== 'audio') continue;
    const src = (c.getAttribute('src') || '').replace(/^amproj:/, '');
    if (!src) continue;
    audio = {
      media: src,
      startMs: num(c.getAttribute('startTime'), 0),
      endMs: num(c.getAttribute('endTime'), totalTime),
      gain: num(child(c, 'gain')?.getAttribute('value'), 1),
    };
    break;
  }

  return {
    title: sceneEl.getAttribute('title') || 'Preset AM',
    width,
    height,
    fps,
    durationMs: totalTime,
    bg: sceneEl.getAttribute('bgcolor') || '#ff000000',
    media,
    layers,
    audio,
    source: { kind: meta.kind || 'unknown', url: meta.sourceUrl || null, pid: meta.pid || null, user: meta.user || null },
  };
}

/* ------------------------------------------------------------------- xmldom */

/**
 * Parser XML mini: cukup untuk file AM (attribute + nested element + text).
 * Tidak memakai dependensi supaya service tetap `node:http` saja.
 */
function makeNode(tagName, attrs) {
  return {
    tagName,
    attrs,
    text: '',
    _children: [],
    get children() { return this._children; },
    getAttribute(name) { return Object.prototype.hasOwnProperty.call(this.attrs, name) ? this.attrs[name] : null; },
    get textContent() { return this.text; },
  };
}

function parseXml(src) {
  const text = String(src).replace(/<\?xml[\s\S]*?\?>/g, '').replace(/<!--[\s\S]*?-->/g, '');
  const root = makeNode('#root', {});
  const stack = [root];
  const tagRe = /<(\/?)([A-Za-z0-9_:.-]+)((?:\s+[A-Za-z0-9_:.-]+\s*=\s*"[^"]*")*)\s*(\/?)>|([^<]+)/g;
  let m;
  while ((m = tagRe.exec(text))) {
    const [, closing, name, attrsRaw, selfClose, textChunk] = m;
    if (textChunk != null) {
      const t = textChunk.trim();
      if (t) stack[stack.length - 1].text += t;
      continue;
    }
    if (closing) {
      if (stack.length > 1) stack.pop();
      continue;
    }
    const attrs = {};
    const attrRe = /([A-Za-z0-9_:.-]+)\s*=\s*"([^"]*)"/g;
    let a;
    while ((a = attrRe.exec(attrsRaw || ''))) attrs[a[1]] = decodeEntities(a[2]);
    const node = makeNode(name, attrs);
    stack[stack.length - 1]._children.push(node);
    if (!selfClose) stack.push(node);
  }
  return root.children.find((c) => c.tagName === 'scene') || root.children[0] || null;
}

function decodeEntities(s) {
  return String(s)
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'").replace(/&apos;/g, "'").replace(/&amp;/g, '&');
}

/* --- agar API kecil di atas enak dipakai (getAttribute/children) --- */
function getAttribute(node, name) {
  return node && node.attrs ? node.attrs[name] : null;
}

module.exports = {
  resolveXml,
  parseProject,
  parseXml,
  mediaUrl: (pid, name) => `${MEDIA_BASE}/${pid}/media/${encodeURIComponent(name)}`,
  CACHE,
  log,
};
