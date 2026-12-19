#!/usr/bin/env node
// Golden fixtures for the native port of the web app's mix planning (run from native/):
//   node tests-golden/make-fixtures.mjs  →  reports/golden-planner.json
// Bundles web/src/audio/* with the web app's esbuild and runs it on the real library (read-only).
// `pulse-lab golden` then computes the same with the Swift / C++ port and compares.
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const NATIVE = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const ROOT = path.resolve(NATIVE, '..');
const WEB = path.join(ROOT, 'web');
const MUSIC = path.join(ROOT, 'music');
const OUT_DIR = path.join(NATIVE, '.build', 'golden');
fs.mkdirSync(OUT_DIR, { recursive: true });

// ---- bundle the web planner
const esbuild = createRequire(path.join(WEB, 'package.json'))('esbuild');
const src = (f) => JSON.stringify(path.join(WEB, 'src/audio', f));
const entry = path.join(OUT_DIR, 'entry.ts');
fs.writeFileSync(entry, `
export { planCandidates } from ${src('transitionCandidates')};
export { scoreCandidates } from ${src('suggestions')};
export { updateQueue, EMPTY_QUEUE } from ${src('autoDjQueue')};
export { buildLibraryProfiles } from ${src('libraryStats')};
export { stemGainsAt, automationAt, defaultSwapBars, STEM_STYLES } from ${src('transitionRecipe')};
export { loadTrackContent } from ${src('stemFeatures')};
`);
const bundle = path.join(OUT_DIR, 'planner.mjs');
await esbuild.build({ entryPoints: [entry], bundle: true, platform: 'node', format: 'esm', outfile: bundle, logLevel: 'error' });
const P = await import(pathToFileURL(bundle).href);

// ---- library (same inputs the native side reads)
const hash = (rel) => crypto.createHash('sha1').update(rel).digest('hex').slice(0, 16);
const meta = (() => {
  try {
    return JSON.parse(fs.readFileSync(path.join(MUSIC, '.pulse/native/metadata.json'), 'utf8'));
  } catch {
    return {};
  }
})();
const b64f32 = (s) => {
  const b = Buffer.from(s, 'base64');
  return new Float32Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
};
const b64u8 = (s) => new Uint8Array(Buffer.from(s, 'base64'));
const fromFileName = (name) => {
  let base = name.replace(/\.[^/.]+$/, '').trim().replace(/^\d{1,3}\s*[-._)]\s*/, '');
  const i = base.indexOf(' - ');
  return i > 0 ? { artist: base.slice(0, i).trim(), title: base.slice(i + 3).trim() } : { artist: 'Unknown Artist', title: base || name };
};

const light = [];
const full = new Map();
for (const f of fs.readdirSync(path.join(MUSIC, '.pulse/analysis')).filter((x) => x.endsWith('.json')).sort()) {
  const d = JSON.parse(fs.readFileSync(path.join(MUSIC, '.pulse/analysis', f), 'utf8'));
  const file = path.join(MUSIC, d.relPath);
  if (!fs.existsSync(file)) continue;
  const st = fs.statSync(file);
  if (d.cacheKey !== `${d.relPath}::${st.size}::${Math.round(st.mtimeMs)}` || d.analysis.version !== 11) continue;
  const a = d.analysis;
  const parts = d.relPath.split('/');
  const m = meta[d.cacheKey];
  const fn = fromFileName(parts[parts.length - 1]);
  const t = {
    id: d.relPath, relPath: d.relPath, title: m?.title ?? fn.title, artist: m?.artist ?? fn.artist,
    folder: parts.length > 1 ? parts[0] : 'Library', genre: m?.genre ?? undefined, duration: a.duration,
    bpm: a.bpm, beatOffset: a.beatOffset, downbeatIndex: a.downbeatIndex, beatMap: null, musicalKey: a.musicalKey,
    keyDetected: a.keyDetected, loudnessDb: a.loudnessDb, peakDb: a.peakDb, sections: a.sections, mix: a.mix,
    style: a.style, bars: null, played: false, analyzed: true, hotCues: [null, null, null, null],
  };
  light.push(t);
  full.set(d.relPath, {
    ...t,
    beatMap: a.beatMap ? b64f32(a.beatMap) : null,
    bars: a.bars ? { count: a.bars.count, start: b64f32(a.bars.start), energy: b64u8(a.bars.energy), vocal: b64u8(a.bars.vocal), drums: b64u8(a.bars.drums) } : null,
    heavyLoaded: true,
  });
}
light.sort((x, y) => (x.id < y.id ? -1 : 1));

// The web app reads stem curves over HTTP: serve them from disk
globalThis.fetch = async (url) => {
  const rel = decodeURIComponent(String(url).replace(/^\/api\/local-stems\//, ''));
  try {
    const d = JSON.parse(fs.readFileSync(path.join(MUSIC, '.pulse/stems', `${hash(rel)}.json`), 'utf8'));
    const st = fs.statSync(path.join(MUSIC, rel));
    if (d.cacheKey !== `${rel}::${st.size}::${Math.round(st.mtimeMs)}` || d.version !== 2) return { ok: false };
    return { ok: true, json: async () => d };
  } catch {
    return { ok: false };
  }
};

// ---- pairs: per crate, the first two tracks within 6 % of tempo
const byFolder = new Map();
for (const t of light) (byFolder.get(t.folder) ?? byFolder.set(t.folder, []).get(t.folder)).push(t);
const pairs = [];
for (const [, ts] of [...byFolder.entries()].sort()) {
  outer: for (let i = 0; i < ts.length; i++)
    for (let j = i + 1; j < ts.length; j++)
      if (ts[i].bpm && ts[j].bpm && Math.abs(ts[i].bpm / ts[j].bpm - 1) <= 0.06) {
        pairs.push([ts[i].id, ts[j].id]);
        break outer;
      }
  if (pairs.length >= 10) break;
}

const recipe = (r) => ({ startBarA: r.startBarA, cueBarB: r.cueBarB, lengthBars: r.lengthBars, swapBars: r.swapBars, style: r.style, score: r.score, label: r.label, reasons: r.reasons, warnings: r.warnings });
const pairResults = [];
for (const [a, b] of pairs) {
  const A = full.get(a), B = full.get(b);
  const contentA = await P.loadTrackContent(A);
  const contentB = await P.loadTrackContent(B);
  pairResults.push({
    from: a,
    to: b,
    contentSource: [contentA?.source ?? null, contentB?.source ?? null],
    contentA: (contentA?.bars ?? []).slice(0, 64).map((x) => ({ ...x })),
    contentFirstBar: contentA?.firstBar ?? null,
    withStems: P.planCandidates({ from: A, to: B, nowA: 0, contentA, contentB, stems: true, max: 4 }).map(recipe),
    withoutStems: P.planCandidates({ from: A, to: B, nowA: 0, contentA, contentB, stems: false, max: 4 }).map(recipe),
  });
}

// ---- suggestions, queue
const profiles = P.buildLibraryProfiles(light);
const energies = Object.fromEntries([...profiles.entries()].map(([id, p]) => [id, p.energy]));
const sources = [...byFolder.values()].map((ts) => ts.find((t) => t.bpm && t.mix)).filter(Boolean).slice(0, 5);
const suggestions = sources.map((src) => ({
  source: src.id,
  top: P.scoreCandidates({ tracks: light, sourceTrack: src, effectiveSourceBpm: null, excludeTrackIds: new Set(), profiles, sourceTime: 0, styleMode: 'close' })
    .slice(0, 15)
    .map((s) => ({ id: s.track.id, score: s.score, rawScore: s.rawScore, reasons: s.reasons })),
}));
const queues = sources.slice(0, 3).map((anchor) => ({
  anchor: anchor.id,
  ...(() => {
    const q = P.updateQueue({ prev: P.EMPTY_QUEUE, anchor, anchorBpm: anchor.bpm, head: null, deckTrackIds: [anchor.id], vetoed: new Set(), replan: false, tracks: light, profiles, styleMode: 'close' });
    return { entries: q.entries.map((e) => e.trackId), exhausted: q.exhausted };
  })(),
}));

// ---- automation curves
const styles = ['eq-swap', 'filter-blend', 'cut', 'vocal-ride', 'stem-blend', 'drum-bridge'];
const automation = [];
for (const style of styles) {
  for (const L of [8, 16]) {
    const r = { style, lengthBars: L, swapBars: P.defaultSwapBars(style, L), startBarA: 0, cueBarB: 0, fromTrackId: 'a', toTrackId: 'b' };
    for (let p = -1; p <= L + 1.5; p += 0.25) {
      automation.push({ style, L, s: r.swapBars, p, mix: P.automationAt(r, p), stems: P.STEM_STYLES.includes(style) ? P.stemGainsAt(r, p) : null });
    }
  }
}

const out = path.join(NATIVE, 'reports', 'golden-planner.json');
fs.writeFileSync(out, JSON.stringify({ pairs: pairResults, energies, suggestions, queues, automation }));
console.log(`${light.length} tracks · ${pairResults.length} pairs · ${suggestions.length} suggestion lists · ${queues.length} queues · ${automation.length} automation points → ${path.relative(NATIVE, out)}`);
