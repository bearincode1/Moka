// Drives the site's players (the hero, then the other screens) in headless Chromium over the DevTools protocol and saves screenshots.
// usage: CHROME_BIN=... node check.mjs <outDir>
import { spawn } from 'node:child_process';
import { writeFileSync, mkdtempSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const out = process.argv[2]; mkdirSync(out, { recursive: true });
const PORT = 9300 + Math.floor(Math.random() * 400);
const chrome = spawn(process.env.CHROME_BIN, [`--remote-debugging-port=${PORT}`, `--user-data-dir=${mkdtempSync(join(tmpdir(), 'hero-'))}`, '--hide-scrollbars', '--no-first-run', 'about:blank'], { stdio: 'ignore' });
process.on('exit', () => { try { chrome.kill('SIGKILL'); } catch {} });
let target;
for (let i = 0; i < 80 && !target; i++) { try { target = (await (await fetch(`http://127.0.0.1:${PORT}/json/list`)).json()).find(t => t.type === 'page'); } catch { await sleep(150); } }
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise(ok => ws.addEventListener('open', ok));
let seq = 0; const waiting = new Map(); const errors = [];
ws.addEventListener('message', e => {
  const m = JSON.parse(e.data);
  if (m.id && waiting.has(m.id)) { const { ok, no } = waiting.get(m.id); waiting.delete(m.id); m.error ? no(new Error(m.error.message)) : ok(m.result); }
  else if (m.method === 'Runtime.exceptionThrown') errors.push(m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text);
  else if (m.method === 'Log.entryAdded' && m.params.entry.level === 'error') errors.push(m.params.entry.text + ' ' + (m.params.entry.url || ''));
});
const send = (method, params = {}) => new Promise((ok, no) => { const id = ++seq; waiting.set(id, { ok, no }); ws.send(JSON.stringify({ id, method, params })); });
const js = async expr => { const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }); if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails)); return r.result.value; };
await send('Page.enable'); await send('Runtime.enable'); await send('Log.enable');

const state = () => js(`(() => { const h = document.querySelector('#hero'); 
  return { src: h.dataset.frame, live: !!h.querySelector('svg.live'), spins: h.querySelectorAll('svg.live .spin').length, running: h.querySelector('svg.live') ? h.querySelector('svg.live').getAnimations({ subtree: true }).length : -1, cur: document.querySelector('#heroPlay ol [aria-pressed="true"]')?.textContent,
    hits: [...h.querySelectorAll('.hit')].filter(b => !b.hidden).map(b => b.dataset.key), wait: h.classList.contains('wait') }; })()`);
const shot = async (name, clipHero = true) => {
  let clip;
  if (clipHero) { const r = await js(`(() => { const r = document.querySelector('#hero').closest('figure').getBoundingClientRect(); return { x: r.x, y: r.y + scrollY, width: r.width, height: r.height }; })()`); clip = { ...r, scale: 1 }; }
  const { data } = await send('Page.captureScreenshot', { format: 'png', ...(clip ? { clip, captureBeyondViewport: true } : {}) });
  writeFileSync(join(out, name + '.png'), Buffer.from(data, 'base64'));
};
// Clicks the centre of an element, the way a pointer would (it must be the topmost thing there).
const click = async sel => {
  const p = await js(`(() => { const e = document.querySelector('${sel}'); e.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' }); const r = e.getBoundingClientRect(); const x = r.x + r.width / 2, y = r.y + r.height / 2; return { x, y, top: document.elementFromPoint(x, y) === e }; })()`);
  if (!p.top) throw new Error(`${sel} is covered at its centre`);
  for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x: p.x, y: p.y, button: 'left', clickCount: 1 });
};
const log = (...a) => console.log(...a);
const until = async (f, ms = 15000) => { const end = Date.now() + ms; while (Date.now() < end) { const v = await f(); if (v) return v; await sleep(200); } return null; };

async function run(label, { width, height, mobile, dark, reduced }) {
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 2, mobile });
  await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: dark ? 'dark' : 'light' }, { name: 'prefers-reduced-motion', value: reduced ? 'reduce' : 'no-preference' }] });
  await send('Page.navigate', { url: 'http://localhost:4173/' });
  await sleep(1500);
  const first = await state();
  log(label, 'first', JSON.stringify(first));
  await shot(`${label}-1`);
  if (reduced) {
    await sleep(6000);
    log(label, 'after 6 s (no auto-advance expected)', JSON.stringify(await state()));
    await click('#heroPlay ol button[data-k="2"]');
  } else {
    // auto-advance through explore, propose to the gate
    const g = await until(async () => (await state()).wait, 15000);
    log(label, 'reached gate', !!g);
  }
  await sleep(700);
  const atGate = await state(); log(label, 'gate', JSON.stringify(atGate));
  await shot(`${label}-gate`);
  if (!reduced) { await sleep(5000); log(label, 'still at gate after 5 s', (await state()).wait); }
  await click('.hit[data-key="approve"]'); await sleep(900);
  log(label, 'after Approve', JSON.stringify(await state()));
  await click('.hit[data-key="tab-map"]'); await sleep(900);
  log(label, 'after Map', JSON.stringify(await state()));
  await shot(`${label}-map`);
  // keyboard: Tab to the Steps area and press Enter
  await js(`document.querySelector('.hit[data-key="tab-steps"]').focus()`);
  await send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13, text: '\r' });
  await send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
  await sleep(900);
  log(label, 'after Enter on Steps', JSON.stringify(await state()), 'focus outline', await js(`getComputedStyle(document.activeElement).outlineStyle + ' ' + document.activeElement.dataset.key`));
  await shot(`${label}-focus`);
  if (mobile) log(label, 'hero scrolls sideways', await js(`(() => { const w = document.querySelector('#hero'); return w.scrollWidth + ' > ' + w.clientWidth; })()`));
  await others(label, reduced);
}

// The other players: each starts when it comes into view, moves on by itself (not under reduced motion), and its
// step bar picks a state.
async function others(label, reduced) {
  for (const name of await js(`[...document.querySelectorAll('.player[data-play]')].map(b => b.dataset.play)`)) {
    const sel = `.player[data-play="${name}"]`;
    const st = () => js(`(() => { const b = document.querySelector('${sel}'), c = b.nextElementSibling; return { frame: b.dataset.frame, live: !!b.querySelector('svg.live'), spins: b.querySelectorAll('svg.live .spin').length, cur: c.querySelector('ol [aria-pressed="true"]')?.textContent, play: c.querySelector('.key').textContent }; })()`);
    await js(`document.querySelector('${sel}').scrollIntoView({ block: 'center', behavior: 'instant' })`);
    await sleep(1200);
    const a = await st();
    const moved = await until(async () => (await st()).frame !== a.frame ? await st() : null, reduced ? 7000 : 9000);
    log(label, name, 'first', JSON.stringify(a), reduced ? 'advanced (none expected):' : 'advanced:', JSON.stringify(moved));
    await click(`${sel} + .play ol li:last-child button`);
    await sleep(1600);
    const last = await st();
    log(label, name, 'last via its step bar', JSON.stringify(last));
    const r = await js(`(() => { const r = document.querySelector('${sel}').parentElement.getBoundingClientRect(); return { x: r.x, y: r.y + scrollY, width: r.width, height: r.height }; })()`);
    const { data } = await send('Page.captureScreenshot', { format: 'png', clip: { ...r, scale: 1 }, captureBeyondViewport: true });
    writeFileSync(join(out, `${label}-${name}.png`), Buffer.from(data, 'base64'));
    if (label.startsWith('phone') && name !== 'finish' && name !== 'review') log(label, name, 'scrolls sideways', await js(`(() => { const w = document.querySelector('${sel}'); return w.scrollWidth + ' > ' + w.clientWidth; })()`));
  }
}

await run('desktop-light', { width: 1440, height: 1000, mobile: false, dark: false });
await run('desktop-dark', { width: 1440, height: 1000, mobile: false, dark: true });
await run('phone-light', { width: 390, height: 844, mobile: true, dark: false });
await run('phone-dark-reduced', { width: 390, height: 844, mobile: true, dark: true, reduced: true });
await run('desktop-reduced', { width: 1440, height: 1000, mobile: false, dark: false, reduced: true });
log('page errors:', errors.length ? errors : 'none');
ws.close(); process.exit(0);
