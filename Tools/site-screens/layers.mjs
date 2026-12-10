// Readies a played screen's SVGs for the page's player, which animates only the parts that change between two states.
//
//   node layers.mjs <site/screens> <scene> [<site-…-frames.json> …]
//
// Works on <site/screens>/<scene>-<n>-*.svg, fresh from the converter (run it once on them, never twice). The frames
// files are what the capture wrote (the hero's, or the other scenes'); a capture with no frames has no spinners.
//
// 1. Gives every definition (clip, picture, glyph, mask, filter) an id made from its content, so the same thing has
//    the same id in every frame and two frames can be compared element by element.
// 2. Splits groups whose attributes only pass down (clip, transform, fill) into one such group per part, recursively, so
//    each line of a pane is a part of its own: the same picture, but a pane can change line by line.
// 3. Names text lines (ids t1, t2… in the converter's order) by their content as well.
// 4. Wraps the arcs of the badges the app spins (StateBadge, once every 1.1 s while work runs) in
//    <g class="spin" style="transform-origin:…">, at the badge frames the capture read from the app.
// 5. For the hero, writes hero.json: the frames of the controls the page puts its click areas on.
import { readFileSync, writeFileSync, readdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { join } from 'node:path';

const [dir, scene, ...framesPaths] = process.argv.slice(2);
const frames = Object.assign({}, ...framesPaths.map(p => JSON.parse(readFileSync(p, 'utf8'))));

/** Splits markup into its top-level elements (the converter writes no text between them). */
function elements(xml) {
  const out = [];
  let i = 0;
  while (i < xml.length) {
    const start = xml.indexOf('<', i);
    if (start < 0) break;
    let depth = 0, j = start;
    for (;;) {
      const lt = xml.indexOf('<', j);
      const gt = xml.indexOf('>', lt);
      const tag = xml.slice(lt, gt + 1);
      if (tag.startsWith('</')) depth--;
      else if (!tag.endsWith('/>')) depth++;
      j = gt + 1;
      if (depth === 0) break;
    }
    out.push(xml.slice(start, j));
    i = j;
  }
  return out;
}

/** A group whose attributes only pass down to its parts (clip, transform, fill) becomes one such group per part: the
 *  same picture, since none of them acts on the group as a whole (unlike opacity, mask or filter). */
const PASSES = new Set(['clip-path', 'transform', 'fill', 'fill-opacity', 'stroke', 'stroke-width', 'stroke-opacity']);
function flatten(e) {
  const m = /^<g((?: [\w-]+="[^"]*")+)>/.exec(e);
  if (!m || ![...m[1].matchAll(/ ([\w-]+)="/g)].every(a => PASSES.has(a[1]))) return [e];
  const kids = elements(e.slice(m[0].length, e.length - 4));
  // A run of glyphs is one line of text: it stays whole, or a letter two texts share would stay behind as they change.
  if (kids.every(k => /^<use href="#[^"]+"(?: x="[^"]*")?\/>$/.test(k))) return [e];
  return kids.flatMap(flatten).map(c => `<g${m[1]}>${c}</g>`);
}

const REF = /(href="#|url\(#)([A-Za-z_][\w-]*)/g;

function ready(svg, spins) {
  const head = svg.slice(0, svg.indexOf('>') + 1);
  const d0 = svg.indexOf('<defs>'), d1 = svg.indexOf('</defs>');
  const defs = new Map();
  for (const e of elements(svg.slice(d0 + 6, d1))) defs.set(/ id="([^"]+)"/.exec(e)[1], e);
  const body = elements(svg.slice(d1 + 7, svg.lastIndexOf('</svg>'))).flatMap(flatten);

  const named = new Map();
  const nameOf = id => {
    if (named.has(id)) return named.get(id);
    named.set(id, null); // a cycle would show up as a null reference
    const e = defs.get(id).replace(` id="${id}"`, '').replace(REF, (_, p, r) => p + nameOf(r));
    const name = 'h' + createHash('sha1').update(e).digest('base64url').slice(0, 9);
    named.set(id, name);
    return name;
  };
  const rename = s => s.replace(REF, (_, p, r) => p + (defs.has(r) ? nameOf(r) : r));
  const newDefs = [...defs.keys()].map(id => rename(defs.get(id)).replace(` id="${id}"`, ` id="${nameOf(id)}"`));

  // Text lines carry ids numbered by their place in the file (the app draws some text twice: the second copy refers to
  // the first); name them by their content too, so the same line is the same markup in every frame.
  const lines = new Map();
  let parts = body.map(rename).map(e => e.replace(/<g id="(t\d+)"([^>]*>.*)$/s, (all, id, rest) => {
    const name = 'h' + createHash('sha1').update('<g' + rest).digest('base64url').slice(0, 9);
    lines.set(id, name);
    return `<g id="${name}"${rest}`;
  }));
  parts = parts.map(e => e.replace(/href="#(t\d+)"/g, (all, id) => `href="#${lines.get(id) ?? id}"`));

  let found = 0;
  const newBody = parts.map(e => {
    const g = /^((?:<g(?: [\w-]+="[^"]*")+>)*)(<path d=[^>]*\/>)((?:<\/g>)*)$/.exec(e);
    if (!g) return e;
    const m = /^<path d="M([\d.]+) ([\d.]+)C[^"]*" fill="none" stroke="[^"]+" stroke-width="[\d.]+" stroke-linecap="round"/.exec(g[2]);
    if (!m) return e;
    const [x, y] = [Number(m[1]), Number(m[2])];
    const s = spins.find(([sx, sy, sw, sh]) => Math.abs(y - (sy + sh / 2)) < 0.8 && x > sx + sw / 2 && x < sx + sw);
    if (!s) return e;
    found++;
    const cx = +(s[0] + s[2] / 2).toFixed(2), cy = +(s[1] + s[3] / 2).toFixed(2);
    return `${g[1]}<g class="spin" style="transform-origin:${cx}px ${cy}px">${g[2]}</g>${g[3]}`;
  });
  return { svg: `${head}<defs>${newDefs.join('')}</defs>${newBody.join('')}</svg>`, found };
}

const hits = {};
const mine = new RegExp(`^${scene}-\\d.*\\.svg$`);
for (const file of readdirSync(dir).filter(f => mine.test(f)).sort()) {
  const name = file.replace(/-(light|dark)\.svg$/, '');
  const f = frames[name] || {};
  if (framesPaths.length && !frames[name]) throw new Error('no frames for ' + name);
  const spins = Object.entries(f).filter(([k]) => k.startsWith('spin-')).map(([, r]) => r);
  const { svg, found } = ready(readFileSync(join(dir, file), 'utf8'), spins);
  writeFileSync(join(dir, file), svg);
  console.log(`${file}: ${found} of ${spins.length} spinning arcs`);
  if (found !== spins.length) process.exitCode = 1;
  hits[name] = Object.fromEntries(Object.entries(f).filter(([k]) => ['tab-steps', 'tab-map', 'approve', 'request-changes'].includes(k)));
}
if (scene === 'hero') writeFileSync(join(dir, 'hero.json'), JSON.stringify({ size: [1360, 860], frames: hits }));
