#!/usr/bin/env node
// Panaskan cache thumbnail semua variant (lazy: pertama diminta langsung dibuat).
const BASE = process.env.BASE || 'http://127.0.0.1:3500/lyricstyle';
const engines = ['kode', 'sinema', 'cepat'];
const t0 = Date.now();
for (const engine of engines) {
  const cat = await (await fetch(`${BASE}/api/catalog`)).json();
  const e = cat.engines.find((x) => x.id === engine);
  if (!e) continue;
  let done = 0, fail = 0;
  for (const v of e.variants) {
    try {
      const r = await fetch(`${BASE}/previews/${engine}/${v.id}.jpg`);
      if (r.ok) done++; else fail++;
    } catch { fail++; }
    if ((done + fail) % 10 === 0) console.log(`${engine} ${done + fail}/${e.variants.length} (${((Date.now() - t0) / 1000).toFixed(0)}s)`);
  }
  console.log(`${engine}: ${done} ok, ${fail} gagal`);
}
console.log(`selesai ${((Date.now() - t0) / 1000).toFixed(0)}s`);
