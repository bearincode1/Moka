// Films one of the site's players, for review: frames over the DevTools protocol with the page's animations slowed down
// (so none is missed), timed back to real speed in frames.txt; join them with mp4.swift.
// usage: CHROME_BIN=... node playfilm.mjs <outDir> [light|dark] [hero|map|gate|tasks|agents|finish|review]
// (the site served at http://localhost:4173). The hero's film also clicks Approve, Map and Steps.
import { spawn } from 'node:child_process';
import { writeFileSync, mkdtempSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const out = process.argv[2], scheme = process.argv[3] || 'light', scene = process.argv[4] || 'hero';
mkdirSync(out, { recursive: true });
const SLOW = 4;
const PORT = 9300 + Math.floor(Math.random() * 400);
const chrome = spawn(process.env.CHROME_BIN, [`--remote-debugging-port=${PORT}`, `--user-data-dir=${mkdtempSync(join(tmpdir(), 'film-'))}`, '--hide-scrollbars', '--no-first-run', 'about:blank'], { stdio: 'ignore' });
process.on('exit', () => { try { chrome.kill('SIGKILL'); } catch {} });
let target;
for (let i = 0; i < 80 && !target; i++) { try { target = (await (await fetch(`http://127.0.0.1:${PORT}/json/list`)).json()).find(t => t.type === 'page'); } catch { await sleep(150); } }
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise(ok => ws.addEventListener('open', ok));
let seq = 0; const waiting = new Map();
ws.addEventListener('message', e => { const m = JSON.parse(e.data); if (m.id && waiting.has(m.id)) { const { ok, no } = waiting.get(m.id); waiting.delete(m.id); m.error ? no(new Error(m.error.message)) : ok(m.result); } });
const send = (method, params = {}) => new Promise((ok, no) => { const id = ++seq; waiting.set(id, { ok, no }); ws.send(JSON.stringify({ id, method, params })); });
const js = async e => (await send('Runtime.evaluate', { expression: e, awaitPromise: true, returnByValue: true })).result.value;

await send('Page.enable'); await send('Runtime.enable'); await send('Animation.enable');
await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 1000, deviceScaleFactor: 1, mobile: false });
await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
await send('Page.navigate', { url: 'http://localhost:4173/' });
await sleep(2000);
const BOX = scene === 'hero' ? '#hero' : `[data-play="${scene}"]`;
// The window and its controls (for the hero, its whole figure).
const AREA = scene === 'hero' ? `document.querySelector('#hero').closest('figure')` : `document.querySelector('${BOX}').parentElement`;
await js(`window.scrollTo(0, ${AREA}.getBoundingClientRect().top + scrollY - 20)`);
await sleep(1500);
await js(`(${AREA}).querySelector('.play .key').click()`);            // the film drives the states itself
await sleep(300);
const clip = await js(`(() => { const r = ${AREA}.getBoundingClientRect(); return { x: Math.round(r.x), y: Math.round(r.y + scrollY), width: Math.round(r.width), height: Math.round(r.height) }; })()`);
await send('Animation.setPlaybackRate', { playbackRate: 1 / SLOW });

let n = 0, film = 0, list = [];
const t0 = Date.now();
// Captures for `seconds` of film time (SLOW times as long on the wall clock).
async function roll(seconds) {
  const end = Date.now() + seconds * SLOW * 1000;
  while (Date.now() < end) {
    const at = (Date.now() - t0) / 1000 / SLOW;
    const { data } = await send('Page.captureScreenshot', { format: 'jpeg', quality: 88, clip: { ...clip, scale: 1 } });
    const f = `f${String(n++).padStart(5, '0')}.jpg`;
    writeFileSync(join(out, f), Buffer.from(data, 'base64'));
    list.push(`${f} ${at.toFixed(3)}`);
  }
}
const click = sel => js(`document.querySelector('${sel}').click()`);
const rail = k => js(`(${AREA}).querySelector('.play ol button[data-k="${k}"]').click()`);

if (scene !== 'hero') {
  const count = await js(`(${AREA}).querySelectorAll('.play ol button').length`);
  await roll(1.4);
  for (let k = 1; k < count; k++) { await rail(k); await roll(2.4); }
  await rail(0); await roll(2.4);       // and round again
  writeFileSync(join(out, 'frames.txt'), list.join('\n') + '\n');
  console.log(`${n} frames, ${(Date.now() - t0) / 1000 / SLOW} s of film`);
  ws.close(); process.exit(0);
}

await roll(1.6);                       // explore running
await rail(1); await roll(2.4);        // propose
await rail(2); await roll(2.6);        // the gate
await click('.hit[data-key="approve"]'); await roll(2.4);   // approved: apply pass 1
await click('.hit[data-key="tab-map"]'); await roll(2.2);   // the Map tab
await rail(4); await roll(2.2);        // review asks for changes (on the map)
await click('.hit[data-key="tab-steps"]'); await roll(2.4); // back to Steps
await rail(5); await roll(2.4);        // pass 2, tests running
await rail(6); await roll(2.4);        // archive
await rail(7); await roll(2.6);        // done
writeFileSync(join(out, 'frames.txt'), list.join('\n') + '\n');
console.log(`${n} frames, ${(Date.now() - t0) / 1000 / SLOW} s of film`);
ws.close(); process.exit(0);
