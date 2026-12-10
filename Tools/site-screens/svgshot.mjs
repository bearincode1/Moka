// Renders SVG files in headless Chromium, inline in a page that has the app's own fonts, and saves PNGs.
// usage: node svgshot.mjs <fontsDir> <svg> <png> <dpr> [<svg> <png> <dpr> ...]
import { spawn } from 'node:child_process';
import { readFileSync, writeFileSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

const [fontsDir, ...rest] = process.argv.slice(2);
const jobs = [];
for (let i = 0; i + 2 < rest.length; i += 3) jobs.push({ svg: rest[i], png: rest[i + 1], dpr: Number(rest[i + 2]) });
const face = (file, weight, style) => `@font-face{font-family:'JetBrains Mono';font-weight:${weight};font-style:${style};src:url('${pathToFileURL(resolve(fontsDir, file)).href}')}`;
const css = [face('JetBrainsMono-Regular.ttf', 400, 'normal'), face('JetBrainsMono-Bold.ttf', 700, 'normal'), face('JetBrainsMono-Italic.ttf', 400, 'italic'), face('JetBrainsMono-BoldItalic.ttf', 700, 'italic')].join('') + 'html,body{margin:0;background:#fff}svg{display:block}';

const BIN = process.env.CHROME_BIN;
const PORT = 9800 + Math.floor(Math.random() * 400);
const profile = mkdtempSync(join(tmpdir(), 'moka-svg-'));
const chrome = spawn(BIN, [`--remote-debugging-port=${PORT}`, `--user-data-dir=${profile}`, '--hide-scrollbars', '--no-first-run', '--allow-file-access-from-files', '--disable-extensions', 'about:blank'], { stdio: 'ignore' });
const quit = () => { try { chrome.kill('SIGKILL'); } catch {} };
process.on('exit', quit);
let target;
for (let i = 0; i < 80 && !target; i++) { try { target = (await (await fetch(`http://127.0.0.1:${PORT}/json/list`)).json()).find(t => t.type === 'page'); } catch { await sleep(150); } }
if (!target) { console.error('browser did not start'); process.exit(1); }
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((ok, no) => { ws.addEventListener('open', ok); ws.addEventListener('error', no); });
let seq = 0; const waiting = new Map(); const listeners = new Set();
ws.addEventListener('message', e => { const m = JSON.parse(e.data); if (m.id && waiting.has(m.id)) { const { ok, no } = waiting.get(m.id); waiting.delete(m.id); m.error ? no(new Error(m.error.message)) : ok(m.result); } else if (m.method) listeners.forEach(f => f(m)); });
const send = (method, params = {}) => new Promise((ok, no) => { const id = ++seq; waiting.set(id, { ok, no }); ws.send(JSON.stringify({ id, method, params })); });
const once = name => new Promise(ok => { const f = m => { if (m.method === name) { listeners.delete(f); ok(m.params); } }; listeners.add(f); });
await send('Page.enable'); await send('Runtime.enable');
for (const j of jobs) {
  const svg = readFileSync(j.svg, 'utf8');
  const m = /viewBox="0 0 ([\d.]+) ([\d.]+)"/.exec(svg);
  const w = Math.ceil(Number(m[1])), h = Math.ceil(Number(m[2]));
  const html = j.svg.replace(/\.svg$/, '') + '.html';
  // AS_IMG=1: the way a web page shows it, as a picture that can load nothing from outside itself
  writeFileSync(html, process.env.AS_IMG ? `<!doctype html><meta charset="utf-8"><style>html,body{margin:0;background:#fff}img{display:block}</style><img src="${pathToFileURL(resolve(j.svg)).href}" width="${w}" height="${h}">` : `<!doctype html><meta charset="utf-8"><style>${css}</style>${svg}`);
  await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: j.dpr, mobile: false });
  const loaded = once('Page.loadEventFired');
  await send('Page.navigate', { url: pathToFileURL(resolve(html)).href });
  await loaded;
  const r = await send('Runtime.evaluate', { expression: `document.fonts.ready.then(() => [document.fonts.check('12px "JetBrains Mono"'), document.fonts.check('700 12px "JetBrains Mono"'), document.fonts.size].join())`, awaitPromise: true, returnByValue: true });
  await sleep(150);
  const { data } = await send('Page.captureScreenshot', { format: 'png' });
  writeFileSync(j.png, Buffer.from(data, 'base64'));
  console.log(`${j.png}  ${w}x${h} @${j.dpr}x  fonts:${r.result.value}`);
}
ws.close(); quit(); process.exit(0);
