#!/usr/bin/env node
// Smoke test Studio Lirik: katalog, thumbnail, upload audio, render, hasil MP4.
//
//   node scripts/smoke_lyricstyle.mjs [BASE] [--with-enrai]
//
// BASE default https://zavedown.zavedya.id/lyricstyle. Keluar dengan kode 1
// kalau ada langkah yang gagal, jadi aman dipakai sebelum bilang "studio sehat".
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const args = process.argv.slice(2);
const withEnrai = args.includes('--with-enrai');
const base = (args.find((a) => !a.startsWith('--')) || 'https://zavedown.zavedya.id/lyricstyle').replace(/\/+$/, '');
const FFMPEG = process.env.FFMPEG || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffmpeg';
const FFPROBE = process.env.FFPROBE || '/root/.hermes/tools/ffmpeg-9.0.1-linux-x64/bin/ffprobe';

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'smoke-lyric-'));
let failures = 0;

function ok(label, extra = '') {
  console.log(`  ok   ${label}${extra ? ' — ' + extra : ''}`);
}
function bad(label, extra = '') {
  failures++;
  console.log(`  FAIL ${label}${extra ? ' — ' + extra : ''}`);
}
async function json(url, init) {
  const res = await fetch(url, init);
  const text = await res.text();
  let body;
  try { body = JSON.parse(text); } catch { body = { raw: text.slice(0, 200) }; }
  return { status: res.status, body };
}

// ── 1. katalog ─────────────────────────────────────────────────────────────
console.log(`1. katalog ${base}`);
const cat = await json(`${base}/api/catalog`);
if (cat.status !== 200) bad('GET /api/catalog', `HTTP ${cat.status}`);
else {
  const engines = cat.body.engines || [];
  const byId = Object.fromEntries(engines.map((e) => [e.id, e]));
  ok('engine', engines.map((e) => `${e.id}:${e.variants.length}`).join(' '));
  const kode = byId.kode;
  if (!kode) bad('engine kode tidak ada');
  else {
    if (kode.variants.length >= 90) ok('varian kode', String(kode.variants.length));
    else bad('varian kode kurang', String(kode.variants.length));
    if (kode.themes.length >= 30) ok('tema kode', String(kode.themes.length));
    else bad('tema kode kurang', String(kode.themes.length));
    if (kode.fx.length >= 8) ok('fx kode', String(kode.fx.length));
    else bad('fx kode kurang', String(kode.fx.length));
  }
  if (!byId.sinema) bad('engine sinema tidak ada');
  if (!byId.cepat) bad('engine cepat tidak ada');
}

// ── 2. thumbnail ───────────────────────────────────────────────────────────
console.log('2. thumbnail');
const sample = [
  ['kode', 'vscode-cinema'],
  ['sinema', 'cinematic'],
  ['cepat', 'cream-center-glow'],
];
for (const [engine, variant] of sample) {
  const res = await fetch(`${base}/previews/${engine}/${variant}.jpg`);
  if (res.ok && Number(res.headers.get('content-length') || 0) > 2000) ok(`preview ${engine}/${variant}`);
  else bad(`preview ${engine}/${variant}`, `HTTP ${res.status}`);
}

// ── 3. audio uji (1 nada 6 detik) ──────────────────────────────────────────
console.log('3. upload audio');
const wav = path.join(tmp, 'uji.wav');
const gen = spawnSync(FFMPEG, ['-v', 'error', '-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=6', wav]);
if (gen.status !== 0) bad('gagal bikin audio uji');
const up = await json(`${base}/api/audio`, {
  method: 'POST',
  headers: { 'Content-Type': 'audio/wav' },
  body: fs.readFileSync(wav),
});
if (up.status === 200 && up.body.audio) ok('audio id', `${up.body.audio} (${up.body.duration}s)`);
else bad('POST /api/audio', `HTTP ${up.status} ${JSON.stringify(up.body).slice(0, 120)}`);
const audioId = up.body.audio;

// ── 4. render ──────────────────────────────────────────────────────────────
async function render(body, label, wantSeconds) {
  const start = Date.now();
  const res = await json(`${base}/api/render`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
  if (res.status !== 202) return bad(`render ${label}`, `HTTP ${res.status} ${JSON.stringify(res.body).slice(0, 120)}`);
  const code = res.body.code;
  for (let i = 0; i < 120; i++) {
    await new Promise((r) => setTimeout(r, 2000));
    const st = await json(`${base}/api/status?code=${code}`);
    if (st.body.state === 'done') {
      const file = path.join(tmp, `${label}.mp4`);
      const dl = await fetch(`${base}/api/result?code=${code}`);
      fs.writeFileSync(file, Buffer.from(await dl.arrayBuffer()));
      const probe = spawnSync(FFPROBE, ['-v', 'error', '-show_entries', 'stream=codec_type', '-show_entries', 'format=duration', '-of', 'csv=p=0', file], { encoding: 'utf8' });
      const out = (probe.stdout || '').trim();
      const dur = Number(out.split('\n').pop());
      const hasVideo = out.includes('video');
      const hasAudio = out.includes('audio');
      const secs = Math.round((Date.now() - start) / 1000);
      if (hasVideo && hasAudio && Math.abs(dur - wantSeconds) < 0.5) {
        ok(`render ${label}`, `${secs}s, ${dur}s, video+aac`);
      } else {
        bad(`render ${label}`, `video=${hasVideo} audio=${hasAudio} dur=${dur} (harap ${wantSeconds})`);
      }
      return;
    }
    if (st.body.state === 'error') return bad(`render ${label}`, st.body.error || 'error');
  }
  bad(`render ${label}`, 'timeout > 4 menit');
}

const lines = [
  { t: 0, text: 'baris satu' },
  { t: 2, text: 'baris dua' },
  { t: 4, text: 'baris tiga' },
];
console.log('4. render 5 detik');
await render({
  engine: 'kode', variant: 'vscode-cinema', theme: 'vscode-dracula', fx: 'typing-zoom',
  start: 0, duration: 5, fps: 30, quality: '720', audio: audioId, title: 'smoke', lines,
}, 'kode', 5);

if (withEnrai) {
  console.log('5. render sinema 3 detik (lambat, tanpa GPU)');
  await render({
    engine: 'sinema', variant: 'cinematic', start: 0, duration: 3, fps: 30,
    quality: '720', audio: audioId, title: 'smoke3d', lines,
  }, 'sinema', 3);
}

fs.rmSync(tmp, { recursive: true, force: true });
console.log(failures ? `\n${failures} langkah GAGAL` : '\nstudio sehat: semua langkah lulus');
process.exit(failures ? 1 : 0);
