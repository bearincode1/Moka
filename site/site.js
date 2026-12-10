(() => {
const $ = (s, e = document) => e.querySelector(s), $$ = (s, e = document) => [...e.querySelectorAll(s)];
const RM = matchMedia('(prefers-reduced-motion: reduce)').matches;
const root = document.documentElement, darkMQ = matchMedia('(prefers-color-scheme: dark)');
const isDark = () => root.dataset.theme ? root.dataset.theme === 'dark' : darkMQ.matches;

/* Films wait while their tile is off screen. */
const seen = new Map();
const io = new IntersectionObserver(es => { for (const e of es) { const s = seen.get(e.target); s.on = e.isIntersecting; if (s.on) s.q.splice(0).forEach(f => f()); } }, { threshold: .1 });
const watch = el => { if (!seen.has(el)) { seen.set(el, { on: false, q: [] }); io.observe(el); } return seen.get(el); };
const sleep = (ms, el) => new Promise(r => setTimeout(() => { if (!el) return r(); const s = watch(el); s.on ? r() : s.q.push(r); }, ms));
const onceVisible = el => new Promise(r => { const s = watch(el); s.on ? r() : s.q.push(r); });

/* The pot and the cup: Moka's own loading drawings. */
const pot = (c = '') => `<svg class="pot ${c}" viewBox="62 0 104 156" aria-hidden="true"><g class="steam"><path d="M100 22Q93 14 100 6"/><path d="M114 22Q107 14 114 6"/><path d="M128 22Q121 14 128 6"/></g><path class="p1" d="M86 150H142L132 100H96Z"/><path class="p2" d="M84 52H144L132 96H96ZM84 52L73 56L87 65Z"/><g class="lid"><path d="M84 48H144L128 36H100Z"/><circle cx="114" cy="31" r="4"/></g><path class="hd" d="M144 58H162L157 92"/></svg>`;
let uid = 0;
const cup = () => { const id = 'cup' + (++uid); return `<svg class="cup ico" viewBox="20 0 150 165" aria-hidden="true"><clipPath id="${id}"><path d="M38 70H128L120 140Q119 152 107 152H59Q47 152 46 140Z"/></clipPath><rect class="s" x="77" y="0" width="12" height="150" rx="6"/><g clip-path="url(#${id})"><rect class="c" x="30" y="82" width="110" height="80"/></g><path class="o" d="M38 70H128L120 140Q119 152 107 152H59Q47 152 46 140Z"/><path class="o" d="M128 86C160 84 158 126 123 124"/></svg>`; };
$$('[data-pot]').forEach(e => { e.innerHTML = pot(e.dataset.pot); });

/* ---------- the players: Moka's screens played from the app's own captures (screens/*.svg) ----------
   Every state is a real capture of the scene. The live window is one inline SVG; going to another state, only what
   differs moves: parts that are gone fade out, new parts fade in from the top down, parts that only moved slide to
   their place, and the badges the app spins turn as they do in the app (once every 1.1 s). */
const schemes = [];   // each player's scheme follower: followScheme() calls them

/* frames: fetched and parsed once, kept as detached SVG documents */
const docs = new Map();
const getDoc = url => {
  if (!docs.has(url)) docs.set(url, fetch(url).then(r => r.ok ? r.text() : Promise.reject(new Error(url + ' ' + r.status)))
    .then(t => new DOMParser().parseFromString(t, 'image/svg+xml').documentElement));
  return docs.get(url);
};

// Longest common subsequence of two frames' parts: what is in both stays still.
function align(a, b) {
  const n = a.length, m = b.length, w = m + 1, L = new Uint16Array((n + 1) * w);
  for (let x = n - 1; x >= 0; x--) for (let y = m - 1; y >= 0; y--)
    L[x * w + y] = a[x] === b[y] ? L[(x + 1) * w + y + 1] + 1 : Math.max(L[(x + 1) * w + y], L[x * w + y + 1]);
  const out = [];
  let x = 0, y = 0;
  while (x < n || y < m) {
    if (x < n && y < m && a[x] === b[y]) { out.push(['keep', x, y]); x++; y++; }
    else if (y < m && (x === n || L[x * w + y + 1] >= L[(x + 1) * w + y])) out.push(['add', -1, y++]);
    else out.push(['drop', x++, -1]);
  }
  return out;
}

const SPIN = 1100;
const syncSpin = n => { for (const g of n.matches('.spin') ? [n] : n.querySelectorAll('.spin')) g.style.animationDelay = -(performance.now() % SPIN) + 'ms'; };

/* One live window in `stage`, in place of its still image. */
function liveWindow(stage) {
  const still = $('img.f', stage);
  let live = null, liveDefs = null, running = [], height = 1;
  const have = new Set(), keyOf = new WeakMap();
  const adopt = n => { const c = document.importNode(n, true); keyOf.set(c, n.outerHTML); syncSpin(c); return c; };
  const addDefs = doc => { for (const d of doc.querySelector('defs').children) if (!have.has(d.id)) { have.add(d.id); liveDefs.append(document.importNode(d, true)); } };
  const parts = doc => [...doc.children].filter(n => n.localName !== 'defs');

  function mount(doc) {
    live = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    live.setAttribute('viewBox', doc.getAttribute('viewBox'));
    height = +doc.getAttribute('viewBox').split(/\s+/)[3] || 1;
    live.setAttribute('class', 'live');
    live.setAttribute('role', 'img');
    liveDefs = document.createElementNS('http://www.w3.org/2000/svg', 'defs');
    live.append(liveDefs);
    addDefs(doc);
    for (const n of parts(doc)) live.append(adopt(n));
    still.after(live);
    still.hidden = true;
  }

  function settle() {
    for (const a of running) a.finish();
    running = [];
    for (const n of live.querySelectorAll(':scope > .out')) n.remove();
  }

  // mode: 'flow' (another state: only the differences move), 'fade' (the colours: a short cross-fade), 'cut' (reduced motion)
  function go(doc, mode) {
    if (!live) { mount(doc); return; }
    settle();
    addDefs(doc);
    const old = parts(live).filter(n => n !== liveDefs), next = parts(doc);
    let steps = align(old.map(n => keyOf.get(n)), next.map(n => n.outerHTML));
    const dropped = [], added = [];
    // A part in both frames that only changed its place in the painting order is the same part: it stays, unanimated.
    const spare = new Map();
    for (const [kind, x] of steps) if (kind === 'drop') { const k = keyOf.get(old[x]); (spare.get(k) || spare.set(k, []).get(k)).push(x); }
    const reused = new Set();
    for (const st of steps) if (st[0] === 'add') { const c = spare.get(next[st[2]].outerHTML); if (c && c.length) { const x = c.shift(); reused.add(x); st[0] = 'keep'; st[1] = x; } }
    // A part (or up to three) kept alone among parts that change (a word both texts happen to share) changes with them: otherwise it
    // stays put while the lines around it go and come, and the text reads as garbled in between.
    for (let j = 1; j < steps.length; j++) {
      if (steps[j][0] !== 'keep' || steps[j - 1][0] === 'keep') continue;
      let e = j; while (e < steps.length && steps[e][0] === 'keep') e++;
      if (e < steps.length && e - j <= 3) for (let q = j; q < e; q++) steps[q] = ['split', steps[q][1], steps[q][2]];
    }
    steps = steps.flatMap(st => {
      if (st[0] !== 'split') return [st];
      if (reused.delete(st[1])) return [['add', -1, st[2]]];   // its old copy is dropped where it stood
      return [['drop', st[1], -1], ['add', -1, st[2]]];
    });
    let at = liveDefs;
    for (const [kind, x, y] of steps) {
      if (kind === 'drop' && reused.has(x)) continue;
      const node = kind === 'add' ? adopt(next[y]) : old[x];
      at.after(node); at = node;
      if (kind === 'drop') dropped.push(node); else if (kind === 'add') added.push(node);
    }
    if (mode === 'cut') { dropped.forEach(n => n.remove()); return; }
    if (mode === 'fade') {
      for (const n of added) running.push(n.animate({ opacity: [0, 1] }, { duration: 320, easing: 'ease' }));
      for (const n of dropped) { n.classList.add('out'); running.push(n.animate({ opacity: [1, 0] }, { duration: 320, easing: 'ease', fill: 'forwards' })); }
      Promise.all(running.map(a => a.finished)).then(() => dropped.forEach(n => n.isConnected && n.remove())).catch(() => {});
      return;
    }
    // Where a part is on the page, transforms and all (an SVG box leaves out the transform of a part's own group).
    const base = live.getBoundingClientRect(), scale = height / Math.max(1, base.height);
    const bbox = n => { const r = n.getBoundingClientRect(); return { x: (r.left - base.left) * scale, y: (r.top - base.top) * scale, width: r.width * scale, height: r.height * scale }; };
    // Parts that only moved: rows pushed along a list (up or down a little), or a block of parts that all moved by the
    // same offset (a card going to another column). A part is the same when its markup is, but for where it is (its
    // placing, and clips and shadows placed with it) and the box it fills is the same size; it slides to its new place.
    const sig = k => k.replace(/url\(#[\w-]+\)/g, 'url()').replace(/ (d|transform|id)="[^"]*"/g, ' $1');
    const pool = new Map();
    for (const n of dropped) { const k = sig(keyOf.get(n)); (pool.get(k) || pool.set(k, []).get(k)).push([n, bbox(n)]); }
    const near = (a, b) => Math.abs(a.width - b.width) < 0.6 && Math.abs(a.height - b.height) < 0.6;
    const off = (a, b) => Math.round(a.x - b.x) + ',' + Math.round(a.y - b.y);
    const cands = [];
    for (const n of added) { const c = pool.get(sig(keyOf.get(n))); if (c) cands.push([n, bbox(n), c]); }
    const offsets = new Map();
    for (const [, b, c] of cands) for (const [, ob] of c) if (near(ob, b)) { const k = off(ob, b); offsets.set(k, (offsets.get(k) || 0) + 1); }
    const moved = new Set(), blocks = new Map();
    for (const [n, b, c] of cands) {
      let best = -1, score = -Infinity;
      c.forEach(([, ob], j) => {
        if (!near(ob, b)) return;
        const v = offsets.get(off(ob, b)) * 1e4 - Math.hypot(ob.x - b.x, ob.y - b.y);
        if (v > score) { score = v; best = j; }
      });
      if (best < 0) continue;
      const [gone, ob] = c[best], dx = ob.x - b.x, dy = ob.y - b.y, k = off(ob, b);
      const block = offsets.get(k) >= 4 && Math.abs(dx) + Math.abs(dy) > 3;
      if (!block && (Math.abs(dx) > 3 || Math.abs(dy) > 160)) continue;
      c.splice(best, 1);
      moved.add(n);
      if (block) {   // carried over with its whole block, below
        const g = blocks.get(k) || blocks.set(k, { dx, dy, from: [], to: [], news: [] }).get(k);
        g.from.push(ob); g.to.push(b); g.news.push(n);
        continue;
      }
      gone.remove();
      running.push(n.animate({ translate: [`${dx}px ${dy}px`, '0px 0px'] }, { duration: 520, easing: 'cubic-bezier(.25,.8,.25,1)' }));
    }
    // A block (a card going to another column): the old one travels on top of everything, all of it (its background,
    // shadow and badges too), to where the new one is; the new one shows there as it lands.
    const MOVE = 760, around = (bs, m = 14) => {
      const x0 = Math.min(...bs.map(r => r.x)) - m, y0 = Math.min(...bs.map(r => r.y)) - m;
      return { x0, y0, x1: Math.max(...bs.map(r => r.x + r.width)) + m, y1: Math.max(...bs.map(r => r.y + r.height)) + m };
    };
    // A part belongs to the block when its middle is in the block's area (a card's background is larger than its lines).
    const inside = (r, a) => r.x + r.width / 2 >= a.x0 && r.y + r.height / 2 >= a.y0 && r.x + r.width / 2 <= a.x1 && r.y + r.height / 2 <= a.y1
      && r.width < (a.x1 - a.x0) * 1.6 && r.height < (a.y1 - a.y0) * 1.8;
    const landing = [], carried = new Set();
    // the longest way last, so it travels over the others
    for (const { dx, dy, from, to, news } of [...blocks.values()].sort((a, b) => Math.hypot(a.dx, a.dy) - Math.hypot(b.dx, b.dy))) {
      const src = around(from), dst = around(to);
      // Mostly the same parts, or it is not a block that moved (a few short words two texts share, say): those fade.
      if (from.length < 0.35 * dropped.filter(n => !carried.has(n) && inside(bbox(n), src)).length) { news.forEach(n => moved.delete(n)); continue; }
      landing.push(dst);
      for (const n of dropped) {
        if (carried.has(n) || !inside(bbox(n), src)) continue;
        carried.add(n);
        n.classList.add('out');
        live.append(n);
        running.push(n.animate([{ translate: '0px 0px', opacity: 1 }, { opacity: 1, offset: 0.82 }, { translate: `${-dx}px ${-dy}px`, opacity: 0 }],
          { duration: MOVE + 140, easing: 'cubic-bezier(.3,.7,.3,1)', fill: 'forwards' }));
      }
    }
    const lands = n => landing.some(a => inside(bbox(n), a));
    // What is gone fades first, before anything new takes its place.
    for (const n of dropped) {
      if (!n.isConnected || carried.has(n)) continue;
      n.classList.add('out');
      running.push(n.animate({ opacity: [1, 0] }, { duration: 180, easing: 'ease-out', fill: 'forwards' }));
    }
    // Then what is new arrives from the top down: a pane's lines come in one after the other (quicker when much changes).
    for (const n of added) if (lands(n)) running.push(n.animate({ opacity: [0, 1] }, { duration: 260, delay: MOVE - 120, easing: 'ease-out', fill: 'backwards' }));
    const fresh = added.filter(n => !moved.has(n) && !lands(n)).map(n => [n, bbox(n)]);
    const ys = fresh.map(([, b]) => b.y), top = Math.min(...ys), span = Math.max(1, Math.max(...ys) - top);
    const sweep = fresh.length > 200 ? 450 : Math.min(900, fresh.length * 16);
    const big = height * height * 0.032;   // a pane, not a line
    for (const [n, b] of fresh) {
      const large = b.width * b.height > big;
      const delay = 160 + Math.round(Math.min(1, (b.y - top) / span) * sweep);
      running.push(n.animate(large ? { opacity: [0, 1] } : { opacity: [0, 1], translate: ['0px 3px', '0px 0px'] },
        { duration: large ? 280 : 340, delay, easing: 'ease-out', fill: 'backwards' }));
    }
    Promise.all(running.map(a => a.finished)).then(() => dropped.forEach(n => n.isConnected && n.remove())).catch(() => {});
  }

  return { go, label: t => (live || still).setAttribute(live ? 'aria-label' : 'alt', t), get mounted() { return !!live; } };
}

/* A player: states in order, a Pause button and a step bar under the window, the page's light or dark. */
function player(box, { states, file, alt, hold, controls, onShow, label }) {
  const stage = $('.stage', box), win = liveWindow(stage);
  let i = 0, scheme = 'light', playing = !RM, timer = 0, token = 0, started = false;
  controls.innerHTML = `<button class="key sm d" type="button">Pause</button><ol class="seg hsteps">${
    states.map((st, k) => `<li><button type="button" data-k="${k}">${st[1]}</button></li>`).join('')}</ol>`;
  if (controls.classList.contains('dk')) $('ol', controls).classList.add('dk');
  controls.setAttribute('role', 'group');
  controls.setAttribute('aria-label', label);
  const playBtn = $('.key', controls), marks = $$('ol button', controls);

  function mark() {
    marks.forEach((m, k) => m.setAttribute('aria-pressed', k === i));
    box.dataset.frame = file(i, scheme);
    win.label(alt(i));
    onShow && onShow(i, scheme);
  }

  async function show(k, s = scheme, how) {
    const me = ++token;
    clearTimeout(timer);
    let doc;
    try { doc = await getDoc(file(k, s)); } catch { return; }
    if (me !== token) return;
    const colours = s !== scheme;
    i = k; scheme = s;
    win.go(doc, RM ? 'cut' : how || (colours ? 'fade' : 'flow'));
    mark();
    schedule();
  }

  function schedule() {
    clearTimeout(timer);
    if (!playing) return;
    const me = token;
    getDoc(file((i + 1) % states.length, scheme)).catch(() => {});
    timer = setTimeout(() => onceVisible(box).then(() => { if (me === token && playing) show((i + 1) % states.length); }), hold(i));
  }

  function setPlaying(on) {
    playing = on;
    playBtn.textContent = on ? 'Pause' : 'Play';
    playBtn.setAttribute('aria-label', (on ? 'Pause ' : 'Play ') + label.toLowerCase());
    if (on && started) schedule(); else clearTimeout(timer);
  }

  // Nothing is fetched until the window comes near the screen; the still image stands in until then.
  const start = () => { if (started) return; started = true; show(i, scheme); };
  marks.forEach(m => m.addEventListener('click', () => { started = true; show(+m.dataset.k); }));
  playBtn.addEventListener('click', () => setPlaying(!playing));
  schemes.push(s => {
    if (!started) { scheme = s; const f = $('img.f', stage); if (f.getAttribute('src') !== file(i, s)) f.src = file(i, s); box.dataset.frame = file(i, s); return; }
    if (s !== scheme) show(i, s);
  });
  setPlaying(playing);
  onceVisible(box).then(start);
  mark();
  return { show: (k, how) => { started = true; return show(k, scheme, how); }, get i() { return i; }, get scheme() { return scheme; } };
}

/* ---------- the hero: one run of openspec-change, on its Steps or Map tab ----------
   The click areas sit on the real controls, at the frames the capture read from the app's views (screens/hero.json). */
const RUN = [
  ['explore', 'explore', 'its explore step running'],
  ['propose', 'propose', 'explore done and its propose step writing the change'],
  ['gate', 'approve', 'the run waiting for you at the approve-change gate, with the proposal Round invoice totals once and the buttons Request changes and Approve'],
  ['apply', 'apply', 'the change approved and the apply loop on its first pass'],
  ['review', 'review', 'the first review asking for changes: credit notes still round every line'],
  ['tests', 'test', 'the apply loop on pass 2 of 3 with the tests running'],
  ['archive', 'archive', 'the second review approving the change and the archive step running'],
  ['done', 'done', 'the run finished and the archive step reporting the files it wrote'],
];
const runFile = (k, t, s) => `screens/hero-${k + 1}-${RUN[k][0]}-${t}-${s}.svg`;
const runAlt = (k, t) => `The Moka window on the project billing-api, the Recipes tool on its ${t === 'map' ? 'Map' : 'Steps'} tab: the run Fix invoice rounding of the openspec-change recipe, with ${RUN[k][2]}.`;
{
  const box = $('#hero'), GATE = 2, PROPOSE = 1;
  let tab = 'steps', hits = {};
  const hitBox = $('.hits', box);
  const area = (key, label) => { const b = document.createElement('button'); b.type = 'button'; b.className = 'hit'; b.dataset.key = key; b.setAttribute('aria-label', label); b.hidden = true; hitBox.append(b); return b; };
  const areas = { 'tab-steps': area('tab-steps', 'Steps tab'), 'tab-map': area('tab-map', 'Map tab'),
    'request-changes': area('request-changes', 'Request changes'), approve: area('approve', 'Approve') };
  const place = k => {
    const f = hits[`hero-${k + 1}-${RUN[k][0]}-${tab}`] || {};
    for (const [key, b] of Object.entries(areas)) {
      const r = f[key];
      b.hidden = !r;
      if (r) Object.assign(b.style, { left: r[0] / 13.6 + '%', top: r[1] / 8.6 + '%', width: r[2] / 13.6 + '%', height: r[3] / 8.6 + '%' });
    }
    areas['tab-steps'].setAttribute('aria-pressed', tab === 'steps');
    areas['tab-map'].setAttribute('aria-pressed', tab === 'map');
    box.classList.toggle('wait', k === GATE);
  };
  const p = player(box, {
    states: RUN, label: 'The run', controls: $('#heroPlay'),
    file: (k, s) => runFile(k, tab, s), alt: k => runAlt(k, tab),
    hold: k => k === GATE ? 10000 : k === RUN.length - 1 ? 7000 : 4600,
    onShow: place,
  });
  hitBox.addEventListener('click', e => {
    const b = e.target.closest('.hit'); if (!b) return;
    const key = b.dataset.key;
    if (key === 'tab-steps' || key === 'tab-map') { tab = key.slice(4); p.show(p.i); }
    else if (key === 'approve') p.show(GATE + 1);
    else if (key === 'request-changes') p.show(PROPOSE);   // the gate's revise step: propose runs again
  });
  fetch('screens/hero.json').then(r => r.json()).then(j => { hits = j.frames; place(p.i); }).catch(() => {});
}

/* ---------- the other screens, each a few states of its own scene ---------- */
{
  const win = 'The Moka window on the project billing-api';
  const PLAYS = {
    map: { label: 'The map', states: RUN, file: (k, s) => runFile(k, 'map', s), alt: k => runAlt(k, 'map'), hold: k => k === RUN.length - 1 ? 6000 : 3800 },
    gate: { label: 'The gate', hold: k => k === 2 ? 6500 : 3200, states: [
      ['read', 'read', 'the proposal Round invoice totals once shown as a document, with the buttons Request changes and Approve under it'],
      ['select', 'select', 'a passage of the proposal selected and a Comment button above it'],
      ['comment', 'comment', 'a comment on that passage asking which rounding, the passage highlighted and Request changes enabled']],
      alt: (k, st) => `${win}: the run Fix invoice rounding waits at the approve-change gate, ${st[2]}.` },
    tasks: { label: 'The board', hold: k => k === 4 ? 6000 : 3400, states: [
      ['beans', 'beans', 'in Beans, not started'],
      ['approve', 'approve', 'in Brewing, its recipe waiting for your approval'],
      ['running', 'brewing', 'in Brewing, its recipe running'],
      ['review', 'tasting', 'in Tasting, its recipe in review'],
      ['served', 'served', 'in Served, done']],
      alt: (k, st) => `The Tasks board with four columns, Beans, Brewing, Tasting and Served. The card Fix invoice rounding is ${st[2]}.` },
    agents: { label: 'The session', hold: k => k === 0 ? 5200 : k === 2 ? 6500 : 3600, states: [
      ['ask', 'ask', 'a card asking to allow a test command, with Always Allow, Allow and Reject'],
      ['run', 'allow', 'the command allowed and the tests running'],
      ['answer', 'answer', 'the tests passed and the agent reporting the new total and the two files it changed']],
      alt: (k, st) => `The Agents tool with four sessions in the list. The session Fix invoice rounding shows what the agent read and edited, and ${st[2]}.` },
    finish: { label: 'Finishing', hold: k => k === 1 ? 5600 : 3400, states: [
      ['writing', 'writing', 'the agent writing the request title and description'],
      ['written', 'written', 'the title and description written from the request and the changed files'],
      ['merge', 'merge', 'Merge locally chosen, with the merge strategy and removing the worktree afterwards']],
      alt: (k, st) => `The Finish Session sheet: push and open a pull or merge request, merge locally or discard, with ${st[2]}.` },
    review: { label: 'The review', hold: k => k === 3 ? 7000 : 2200, states: [
      ['context', 'context', 'the reviewer gathering context'],
      ['diff', 'diff', 'the reviewer analysing the diff'],
      ['validate', 'validate', 'the reviewer validating its findings'],
      ['score', 'score', 'score 78 of 100, Needs attention, the six monitors, one finding to fix about credit notes and one advisory about tests']],
      alt: (k, st) => `A review brief: ${st[2]}.` },
  };
  for (const box of $$('.player[data-play]')) {
    const name = box.dataset.play, c = PLAYS[name];
    const controls = document.createElement('div');
    controls.className = 'play';
    box.after(controls);
    if (box.closest('.sdeck')) controls.classList.add('dk');
    player(box, { label: c.label, states: c.states, hold: c.hold, controls,
      file: c.file || ((k, s) => `screens/${name}-${k + 1}-${c.states[k][0]}-${s}.svg`),
      alt: k => c.alt(k, c.states[k]) });
  }
}

/* ---------- the screens: Moka's own windows as SVG, in Light Roast or Dark Roast with the page ---------- */
let followScheme = () => {};
{
  const T = [['Light Roast', 'light-roast', '#FFFDF9', '#2A231D', '#7E4B78'], ['Dark Roast', 'dark-roast', '#2C2722', '#EDE5D8', '#C29BBB'],
    ['Moka Glass Light', 'moka-glass-light', '#FFFFFF', '#080808', '#0033B3'], ['Moka Glass Dark', 'moka-glass-dark', '#1E1F22', '#BCBEC4', '#CF8E6D'],
    ['Tundra', 'tundra', '#1C232A', '#C9D4DE', '#A58CC7'], ['Terracotta', 'terracotta', '#FBF5F0', '#4A382C', '#9D5680']];
  const ide = $('#ideShot');
  $('#themes').innerHTML = T.map(([n, id, k, kc, dot]) => `<button class="tkey" type="button" data-id="${id}" aria-pressed="false" style="--k:${k};--kc:${kc};--dot:${dot}">${n}</button>`).join('');
  let picked = false;
  // Another theme cross-fades in over the one shown (a cut under reduced motion, or before the first picture is in).
  let fadeToken = 0;
  const setTheme = async id => {
    $$('#themes button').forEach(b => b.setAttribute('aria-pressed', b.dataset.id === id));
    const src = `screens/editor-${id}.svg`, me = ++fadeToken;
    $$('.xf', ide.parentElement).forEach(x => x.remove());
    if (ide.getAttribute('src') === src) return;
    if (RM || !ide.complete || !ide.naturalWidth) { ide.src = src; return; }
    const next = ide.cloneNode(); next.removeAttribute('id'); next.className = 'xf'; next.alt = ''; next.loading = 'eager'; next.src = src;
    try { await next.decode(); } catch { if (me === fadeToken) ide.src = src; return; }
    if (me !== fadeToken) return;
    ide.after(next);
    await next.animate({ opacity: [0, 1] }, { duration: 360, easing: 'ease' }).finished.catch(() => {});
    if (me !== fadeToken) return;
    ide.src = src;
    try { await ide.decode(); } catch {}
    if (me === fadeToken) next.remove();
  };
  $('#themes').addEventListener('click', e => { const b = e.target.closest('button'); if (b) { picked = true; setTheme(b.dataset.id); } });
  followScheme = () => {
    const s = isDark() ? 'dark' : 'light';
    $$('img[data-s]').forEach(i => { const src = `screens/${i.dataset.s}-${s}.svg`; if (i.getAttribute('src') !== src) i.src = src; });
    if (!picked) setTheme(s + '-roast');
    schemes.forEach(f => f(s));
  };
  followScheme();
}

/* ---------- docs, top bar, light and dark, copy ---------- */
{
  const docs = $$('.doc');
  $('#docnav').innerHTML = docs.map(d => `<a href="#docs-${d.id.slice(2)}">${d.dataset.t}</a>`).join('');
  function route(jump) {
    const h = location.hash.slice(1), m = h.startsWith('docs-') ? h.slice(5) : '';
    const now = docs.find(d => d.id === 'd-' + m) || docs.find(d => d.classList.contains('on')) || docs[0];
    docs.forEach(d => d.classList.toggle('on', d === now));
    $$('#docnav a').forEach(a => a.classList.toggle('on', a.hash === '#docs-' + now.id.slice(2)));
    if (m && jump) $('#docs').scrollIntoView();
  }
  addEventListener('hashchange', () => route(true)); route(true);

  const nav = $('#nav');
  const onScroll = () => nav.classList.toggle('scrolled', scrollY > 8);
  addEventListener('scroll', onScroll, { passive: true }); onScroll();
  /* The top bar marks the chapter that crosses the middle of the window. */
  const links = $$('nav a', nav);
  const spy = new IntersectionObserver(es => { for (const e of es) if (e.isIntersecting) links.forEach(a => a.setAttribute('aria-current', a.hash === '#' + e.target.id)); }, { rootMargin: '-45% 0px -54% 0px' });
  $$('.chap').forEach(c => spy.observe(c));
  const top = new IntersectionObserver(es => { if (es[0].isIntersecting) links.forEach(a => a.removeAttribute('aria-current')); }, { rootMargin: '-45% 0px -54% 0px' });
  top.observe($('.hero'));

  const sw = $('#sw');
  const sync = () => { sw.setAttribute('aria-checked', isDark()); followScheme(); };
  sw.addEventListener('click', () => { root.dataset.theme = isDark() ? 'light' : 'dark'; try { localStorage.setItem('moka-theme', root.dataset.theme); } catch {} sync(); });
  darkMQ.addEventListener('change', sync); sync();

  $('#copy').addEventListener('click', async e => {
    const text = $('#cmd').textContent;
    try { await navigator.clipboard.writeText(text); e.target.textContent = 'Copied'; }
    catch { getSelection().selectAllChildren($('#cmd')); e.target.textContent = 'Selected, press ⌘C'; }
  });
}
})();
