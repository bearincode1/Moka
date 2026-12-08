(() => {
const $ = (s, e = document) => e.querySelector(s), $$ = (s, e = document) => [...e.querySelectorAll(s)];
const RM = matchMedia('(prefers-reduced-motion: reduce)').matches;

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

/* ---------- hero: one run, from task to merged request ---------- */
const HS = [
  { t: 'Explore the code', who: 'researcher, Claude Code', doing: 'Reading the billing code', out: 'Lines are rounded before they are added up.', tok: 6200 },
  { t: 'Propose the change', who: 'spec-writer, Claude Code', doing: 'Writing the proposal', out: 'proposal.md, design.md, tasks.md and one spec delta.', tok: 9400 },
  { t: 'Approve change', gate: 1 },
  { loop: 'apply ⇄ review' },
  { t: 'Apply the tasks', who: 'coder, Codex', in: 1, doing: 'Editing InvoiceTotals.php', out: ['3 of 3 tasks done, 2 files changed.', 'One finding addressed, 1 file changed.'], tok: 11800 },
  { t: 'Run the tests', who: 'validator', in: 1, doing: 'php artisan test', out: ['212 passed.', '213 passed.'], tok: 900 },
  { t: 'Code review', who: 'reviewer, Claude Code', in: 1, doing: 'Reading the diff and the spec', out: ['Changes requested: the discount case has no test.', 'Approved, no blocking findings.'], tok: 7300 },
  { t: 'Archive into openspec/', who: 'coder, Codex', doing: 'Moving the change', out: 'The spec delta is now part of openspec/specs.', tok: 2100 }];
const hero = $('#heroWin'), card = $('#liveCard');
let hs, ho, hTok, hPass, hRun, hPr;
hero.innerHTML = `<div class="wbar"><i></i><i></i><i></i><b>billing-api</b><span class="br">agent/fix-invoice-rounding</span></div>
<div class="wbody"><aside class="isl runs"><h4>Recipes</h4>
<div class="rc on"><b>Fix invoice rounding</b><span>openspec-change</span><em class="st" id="hRunSt"></em></div>
<div class="rc"><b>Export orders as CSV</b><span>feature-pipeline</span><em class="st wait">Tasting</em></div>
<div class="rc"><b>Why is login flaky?</b><span>investigate</span><em class="st done">Served</em></div></aside>
<section class="isl runv"><header><h3>Fix invoice rounding</h3><span class="pill">openspec-change</span><span class="tok" id="hTok"></span></header>
<ol class="tl" id="hSteps"></ol><div class="prb" id="hPr"></div></section></div>`;
function hDraw() {
  $('#hSteps').innerHTML = HS.map((s, i) => {
    if (s.loop) return `<li class="lp"><i class="dot"></i><div><b>${s.loop}</b></div><u>${hPass ? `pass ${hPass} of 3` : 'up to 3 passes'}</u></li>`;
    const st = hs[i], out = st === 'todo' ? '' : ho[i];
    return `<li class="${st}${s.in ? ' in' : ''}"><i class="dot"></i><div><b>${s.t}</b><span>${s.gate ? 'you' : s.who}</span>${out ? `<p>${st === 'run' ? pot('hot') : ''}${out}</p>` : ''}</div></li>`;
  }).join('');
  $('#hTok').textContent = hTok ? (hTok / 1000).toFixed(1) + 'k tokens' : '';
  const e = $('#hRunSt'); e.className = 'st ' + hRun[0]; e.textContent = hRun[1];
  const p = $('#hPr'); p.innerHTML = hPr; p.classList.toggle('on', !!hPr);
}
function place() { const s = $$('#board .slot')[+card.dataset.c || 0]; card.style.width = s.offsetWidth + 'px'; card.style.transform = `translate(${s.offsetLeft}px,${s.offsetTop}px)`; }
function setCard(c, sub) { card.dataset.c = c; card.querySelector('em').textContent = sub; place(); }
addEventListener('resize', place);
if (document.fonts) document.fonts.ready.then(place);
function hReset() { hs = HS.map(() => 'todo'); ho = []; hTok = 0; hPass = 0; hRun = ['', 'Not started']; hPr = ''; }
async function film() {
  const step = async (i, ms, end = 'done', out) => { hs[i] = 'run'; ho[i] = HS[i].doing; hDraw(); await sleep(ms, hero); hs[i] = end; ho[i] = out ?? HS[i].out; hTok += HS[i].tok; hDraw(); };
  for (;;) {
    hReset(); hDraw(); setCard(0, 'Not started');
    await sleep(1500, hero);
    hRun = ['run', 'Brewing…']; setCard(1, 'Run in progress');
    await step(0, 1500); await step(1, 1700);
    hs[2] = 'wait'; ho[2] = 'Waiting for you'; hRun = ['wait', 'Needs you']; hDraw(); await sleep(2000, hero);
    hs[2] = 'done'; ho[2] = 'Approved'; hRun = ['run', 'Brewing…']; hDraw(); await sleep(450, hero);
    for (hPass = 1; hPass <= 2; hPass++) {
      for (const i of [4, 5, 6]) hs[i] = 'todo';
      await step(4, 1500, 'done', HS[4].out[hPass - 1]); await step(5, 1000, 'done', HS[5].out[hPass - 1]);
      await step(6, 1600, hPass === 1 ? 'warn' : 'done', HS[6].out[hPass - 1]); await sleep(600, hero);
    }
    hPass = 2; await step(7, 1100);
    hRun = ['wait', 'Tasting']; hPr = '<b>Request #128 opened.</b> Checks are running.'; setCard(2, 'Request #128 open'); hDraw(); await sleep(2300, hero);
    hPr = '<b>Request #128.</b> Checks passed.'; hDraw(); await sleep(1500, hero);
    hRun = ['done', 'Served']; hPr = '<b>Merged.</b> Clean Up removed the worktree and its branches.'; setCard(3, 'Merged'); hDraw(); await sleep(4600, hero);
  }
}
if (RM) { hReset(); hs = ['done', 'done', 'done', '', 'run', 'todo', 'todo', 'todo']; ho = [HS[0].out, HS[1].out, 'Approved', '', HS[4].doing]; hTok = 15600; hPass = 1; hRun = ['run', 'Brewing…']; hDraw(); setCard(1, 'Run in progress'); }
else film();

/* ---------- recipes ---------- */
const S = (t, role) => ({ t, role }), G = t => ({ t, gate: 1 }), L = (t, max, kids, twice) => ({ t, max, kids, twice }), P = kids => ({ par: 1, kids });
const LOOPR = (t, first) => L(t, 3, [S(first, 'coder'), S('Run the tests', 'validator'), S('Code review', 'reviewer')], 1);
const RECIPES = {
  'feature-pipeline': [S('Write requirements', 'spec-writer'), L('design ⇄ design review', 2, [S('Design', 'designer'), S('Review the design', 'reviewer')]), G('Approve spec'), S('Plan the tasks', 'planner'),
    L('code ⇄ review', 3, [S('Implement', 'coder'), P([S('Correctness review', 'reviewer'), S('Test review', 'reviewer')]), S('Aggregate findings', 'reviewer')], 1), S('Validate', 'validator')],
  'explore-plan-build': [S('Explore the code', 'researcher'), S('Plan with a runnable check', 'planner'), G('Approve plan'), L('build ⇄ check', 3, [S('Build', 'coder'), S('Run the check', 'validator')], 1), S('Code review', 'reviewer')],
  'tdd': [L('failing test', 2, [S('Write a failing test', 'coder'), S('Confirm it fails for the right reason', 'validator')]), L('implement until green', 4, [S('Implement', 'coder'), S('Run the tests', 'validator')], 1), S('Code review', 'reviewer')],
  'openspec-change': [S('Explore the code', 'researcher'), S('Propose the change', 'spec-writer'), G('Approve change'), LOOPR('apply ⇄ review', 'Apply the tasks'), S('Archive into openspec/', 'coder')],
  'openspec-cli': [S('Check the OpenSpec CLI', 'validator'), S('Explore the code', 'researcher'), L('write ⇄ validate', 3, [S('Write the change', 'spec-writer'), S('openspec validate --strict', 'validator')], 1), G('Approve change'), LOOPR('apply ⇄ review', 'Apply the tasks'), S('openspec archive', 'validator')],
  'bugfix': [S('Analyze the root cause', 'researcher'), G('Approve bugfix spec'), LOOPR('fix ⇄ review', 'Fix'), S('Verify the fix', 'validator')],
  'quick-fix': [S('Write a short spec', 'spec-writer'), G('Approve spec'), LOOPR('implement ⇄ review', 'Implement')],
  'goal': [L('work ⇄ check', 10, [S('Work toward the goal', 'coder'), S('Check it is fully met', 'validator')], 1)],
  'investigate': [S('Research and write a cited report', 'researcher')] };
const ABOUT = {
  'feature-pipeline': 'A spec-driven feature: requirements, design, an approved spec, code with parallel reviews, then validation.',
  'explore-plan-build': 'Explore, plan with a check you can run, then build until that check passes.',
  'tdd': 'A failing test first, then implement until it is green.',
  'openspec-change': 'An OpenSpec-style change: proposal, design, tasks and spec deltas. No CLI needed.',
  'openspec-cli': 'OpenSpec with its CLI. The change is written until openspec validate --strict passes.',
  'bugfix': 'Find the root cause, approve a bugfix spec, fix, review and verify.',
  'quick-fix': 'A short spec, your approval, then implement and review.',
  'goal': 'Work and check until the goal is fully met, up to 10 passes.',
  'investigate': 'One read-only researcher writes a cited report. No code changes.' };
let cur = 'feature-pipeline', tok = 0, gateGo = null, nid = 0;
$('#recipes').innerHTML = Object.keys(RECIPES).map(n => `<li><button type="button" data-r="${n}" aria-pressed="false"><code>${n}</code><small>${ABOUT[n]}</small></button></li>`).join('');
const mark = list => list.forEach(n => { n.id = nid++; if (n.kids) mark(n.kids); });
const leaves = list => list.flatMap(n => n.kids ? leaves(n.kids) : [n]);
const chain = a => a.map(nd).join('<span class="ln"></span>');
function nd(n) {
  if (n.par) return `<div class="par">${n.kids.map(nd).join('')}</div>`;
  if (n.kids) return `<div class="grp" id="g${n.id}"><span class="gl">${n.t}<em>up to ${n.max}</em></span><div class="gin">${chain(n.kids)}</div></div>`;
  return `<div class="nd${n.gate ? ' gate' : ''}" id="n${n.id}"><b>${n.t}</b><i>${n.gate ? 'you approve' : n.role}</i></div>`;
}
const badge = (c, l) => { const b = $('#rstate'); b.className = 'badge ' + c; b.textContent = l; };
const say = t => { $('#rstatus').textContent = t; };
const setN = (n, c) => { $('#n' + n.id).className = 'nd' + (n.gate ? ' gate' : '') + (c ? ' ' + c : ''); };
function showRecipe(name) {
  cur = name; tok++; gateGo = null; nid = 0; mark(RECIPES[name]);
  $('#flow').innerHTML = chain(RECIPES[name]); $('#rname').textContent = `.moka/workflows/${name}.workflow.json`;
  badge('', 'Not started'); $('#rrun').textContent = 'Run recipe'; say(ABOUT[name]);
  $$('#recipes button').forEach(b => b.setAttribute('aria-pressed', b.dataset.r === name));
}
async function runList(list, t, failLast) {
  for (let k = 0; k < list.length; k++) {
    const n = list[k]; if (t !== tok) return;
    if (n.par) await Promise.all(n.kids.map(x => runList([x], t, false)));
    else if (n.kids) {
      const passes = n.twice ? 2 : 1;
      for (let p = 1; p <= passes; p++) {
        if (t !== tok) return;
        if (p > 1) { await sleep(RM ? 0 : 700); if (t !== tok) return; leaves(n.kids).forEach(x => setN(x, '')); }
        $(`#g${n.id} em`).textContent = `pass ${p} of ${n.max}`;
        await runList(n.kids, t, p < passes);
      }
    } else if (n.gate) {
      setN(n, 'wait'); badge('wait', 'Needs you'); say(`${n.t}: the run waits here until you approve.`);
      const e = $('#n' + n.id); e.insertAdjacentHTML('beforeend', '<button class="nbtn" type="button">Approve</button>');
      await new Promise(r => { gateGo = r; }); if (t !== tok) return;
      e.querySelector('.nbtn').remove(); setN(n, 'done'); badge('run', 'Running');
    } else {
      const bad = failLast && k === list.length - 1;
      setN(n, 'run'); say(`${n.role}: ${n.t.toLowerCase()}`);
      await sleep(RM ? 0 : 800 + Math.random() * 500); if (t !== tok) return;
      setN(n, bad ? 'fail' : 'done');
      if (bad) say(n.role === 'reviewer' ? 'The review requested changes, so the loop runs again.' : 'The check failed, so the loop runs again.');
    }
  }
}
async function runRecipe() {
  showRecipe(cur); const t = tok; badge('run', 'Running'); $('#rrun').textContent = 'Restart';
  await runList(RECIPES[cur], t, false); if (t !== tok) return;
  badge('done', 'Completed'); $('#rrun').textContent = 'Run again';
  say(cur === 'investigate' ? 'The report is ready to read. Nothing was changed.' : 'Run completed in its own worktree. Finish opens the pull request.');
}
$('#recipes').addEventListener('click', e => { const b = e.target.closest('button'); if (b) showRecipe(b.dataset.r); });
$('#rrun').addEventListener('click', runRecipe);
$('#flow').addEventListener('click', e => { if (e.target.closest('.nbtn') && gateGo) { const g = gateGo; gateGo = null; g(); } });
showRecipe(cur);
if (!RM) onceVisible($('#flow')).then(() => { if (tok === 1) runRecipe(); });

/* ---------- approval gate ---------- */
{
  const g = $('#gate'), st = $('#gstate'), mk = $('#gmark'), note = $('#gnote'), chg = $('#gchg'), ok = $('#gok');
  const first = { mark: mk.textContent, note: note.innerHTML };
  let approved = false;
  chg.addEventListener('click', async () => {
    chg.hidden = true; ok.disabled = true; st.textContent = 'spec-writer is revising…';
    await sleep(RM ? 0 : 1400);
    mk.textContent = 'Add up net × VAT across the lines and round the invoice total once.'; mk.classList.add('rev');
    note.innerHTML = '<b>spec-writer</b>Revised in the same session.'; st.textContent = 'Waiting for you'; ok.disabled = false;
  });
  ok.addEventListener('click', () => {
    approved = !approved; g.classList.toggle('ok', approved);
    if (approved) { st.textContent = 'Approved. Apply starts.'; chg.hidden = true; ok.textContent = 'Start over'; }
    else { st.textContent = 'Waiting for you'; chg.hidden = false; ok.textContent = 'Approve'; mk.textContent = first.mark; mk.classList.remove('rev'); note.innerHTML = first.note; }
  });
}

/* ---------- pull request ---------- */
{
  const DESC = ["## What\nAdd up net × VAT across the invoice's lines and round once, instead of rounding every line.\n\n## Why\nPer-line rounding drifted from the stored total by a cent on invoices with several lines (LOC-3).\n\n## How it was checked\n- php artisan test: 213 passed\n- New test: InvoiceTotalsTest::multi_line_total\n- Code review: approved on pass 2",
    "Round invoice totals once, after adding up the lines.\n\nFixes LOC-3: totals were off by a cent on invoices with several lines, because every line was rounded before the sum.\n\nChanged\n- app/Billing/InvoiceTotals.php\n- tests/InvoiceTotalsTest.php\n\nChecked\n- 213 tests pass, one of them new\n- Reviewed twice; the second pass had no blocking findings"];
  const sheet = $('#sheet'), d = $('#desc');
  let di = 0, turn = 0;
  const rail = k => $$('#prRail li').forEach((li, i) => li.classList.toggle('on', i < k));
  async function draft() {
    const my = ++turn, T = DESC[di]; rail(0);
    if (RM) { d.textContent = T; rail(4); return; }
    d.classList.add('typing');
    for (let i = 0; i <= T.length; i += 3) { if (my !== turn) return; d.textContent = T.slice(0, i); await sleep(14); }
    d.textContent = T; d.classList.remove('typing');
    for (let k = 1; k <= 4; k++) { await sleep(k === 1 ? 800 : 1500, sheet); if (my !== turn) return; rail(k); }
  }
  d.textContent = DESC[0];
  onceVisible(sheet).then(draft);
  $('#regen').addEventListener('click', () => { di = 1 - di; draft(); });
}

/* ---------- sessions ---------- */
{
  const ORDER = ['starting', 'working', 'approval', 'working', 'review', 'pr', 'done'];
  const LABEL = { starting: 'Grinding…', working: 'Brewing…', approval: 'Wants to run a command', review: '3 files to review', pr: 'Request open', done: 'Served' };
  const GROUPS = [['approval', 'Needs you'], ['working', 'Brewing'], ['review', 'Ready for review'], ['pr', 'In review'], ['done', 'Served']];
  const SES = [{ t: 'Fix invoice rounding', a: 'Codex', w: 'worktree', k: 1 }, { t: 'Export orders as CSV', a: 'Claude Code', w: 'worktree', k: 2 }, { t: 'Rename Customer to Account', a: 'GitHub Copilot', w: 'here', k: 4 }, { t: 'Why is login flaky?', a: 'Gemini CLI', w: 'worktree', k: 5 }, { t: 'Bump PHPUnit to 11', a: 'OpenCode', w: 'worktree', k: 6 }];
  const el = $('#slist');
  function draw() {
    let h = '<header><h4>Agents</h4><span class="wbtn q">New Session</span></header>';
    for (const [key, name] of GROUPS) {
      const rows = SES.filter(s => { const st = ORDER[s.k]; return (st === 'starting' ? 'working' : st) === key; });
      if (!rows.length) continue;
      h += `<h6>${name}<i>${rows.length}</i></h6>` + rows.map(s => { const st = ORDER[s.k]; return `<div class="srow s-${st}">${st === 'working' || st === 'starting' ? cup() : '<i class="sdot"></i>'}<div><b>${s.t}</b><span>${s.a}, ${s.w}</span></div><em>${LABEL[st]}</em></div>`; }).join('');
    }
    el.innerHTML = h;
  }
  draw();
  if (!RM) (async () => { for (let i = 0; ; i++) { await sleep(2100, el); const s = SES[i % SES.length]; s.k = (s.k + 1) % ORDER.length; draw(); } })();
}

/* ---------- permissions ---------- */
{
  const CARDS = [
    { h: 'Codex wants to run a command', c: 'php artisan test --filter=InvoiceTotals', b: ['Allow once', 'Always allow', 'Reject'] },
    { h: 'Claude Code wants to edit a file', c: 'app/Billing/InvoiceTotals.php', b: ['Allow once', 'Always allow', 'Reject'] },
    { h: 'Changed on disk by Fix invoice rounding', c: 'InvoiceTotals.php has unsaved edits of yours', b: ['Reload', 'Keep mine', 'Compare'] }];
  const box = $('#perm'), log = $('#plog');
  let i = 0; const done = [];
  function draw() {
    const c = CARDS[i];
    box.innerHTML = `<div class="ui isl float pcard"><b>${c.h}</b><code>${c.c}</code><footer>${c.b.map((b, k) => `<button class="wbtn${k ? ' q' : ''}" type="button">${b}</button>`).join('')}</footer></div>`;
    log.innerHTML = done.slice(0, 2).map(t => `<li>${t}</li>`).join('');
  }
  box.addEventListener('click', e => { const b = e.target.closest('button'); if (!b) return; done.unshift(`${b.textContent}: ${CARDS[i].c}`); i = (i + 1) % CARDS.length; draw(); box.querySelector('button').focus({ preventScroll: true }); });
  draw();
}

/* ---------- review ---------- */
{
  const MON = [['Risk', 60], ['Security', 88], ['Tests', 66], ['CI', 100], ['Coverage', 48], ['Size', 70]];
  const tone = v => v >= 80 ? 'var(--meadow)' : v >= 60 ? 'var(--marigold)' : 'var(--poppy)';
  $('#mons').innerHTML = MON.map(([n, v], i) => `<div class="mon"><span>${n}</span><i style="--v:${v}%;--c:${tone(v)};--d:${i * 90}ms"></i><u>${v}</u></div>`).join('');
  const score = $('#score');
  const fillDial = () => { score.classList.add('on'); $('.va', score).style.strokeDashoffset = (326.7 * (1 - .72)).toFixed(1); };
  RM ? fillDial() : onceVisible(score).then(() => setTimeout(fillDial, 250));
  const FIND = [
    { lv: 0, sev: 'High', c: 'var(--poppy)', at: 'app/Billing/InvoiceTotals.php:45', t: 'The total is rounded before the discount is applied, so a full discount can leave 0.01 to pay.', ev: 'InvoiceTotalsTest has no case with a discount.' },
    { lv: 1, sev: 'Medium', c: 'var(--marigold)', at: 'app/Http/Controllers/InvoiceController.php:112', t: 'After an edit, the new total is not checked against the stored one.', ev: 'store() validates the total, update() does not.' },
    { lv: 2, sev: 'Low', c: 'var(--lagoon)', at: 'tests/InvoiceTotalsTest.php:20', t: 'The test is named multi_line_total but builds an invoice with one line.', ev: 'The factory call on line 22 creates a single line.' }];
  let level = 1; const choice = {};
  function draw() {
    $('#findings').innerHTML = FIND.map((f, i) => f.lv > level ? '' : `<div class="finding ${choice[i] || ''}"><header><span class="sev" style="--c:${f.c}">${f.sev}</span><code>${f.at}</code></header><p>${f.t}</p><p class="ev">Evidence: ${f.ev}</p><div class="btns"><button class="btn sm${choice[i] === 'acc' ? '' : ' quiet'}" type="button" data-f="${i}" data-c="acc">${choice[i] === 'acc' ? 'Accepted' : 'Accept'}</button><button class="btn sm quiet" type="button" data-f="${i}" data-c="rej">${choice[i] === 'rej' ? 'Rejected' : 'Reject'}</button></div></div>`).join('');
    $$('#pick button').forEach(b => b.setAttribute('aria-pressed', +b.dataset.l === level));
  }
  $('#findings').addEventListener('click', e => { const b = e.target.closest('button'); if (!b) return; const i = b.dataset.f; choice[i] = choice[i] === b.dataset.c ? '' : b.dataset.c; draw(); $(`#findings [data-f="${i}"][data-c="${b.dataset.c}"]`).focus({ preventScroll: true }); });
  $('#pick').addEventListener('click', e => { const b = e.target.closest('button'); if (b) { level = +b.dataset.l; draw(); } });
  $('#post').addEventListener('click', () => { const n = FIND.filter((f, i) => f.lv <= level && choice[i] === 'acc').length; $('#posted').textContent = n ? `${n} ${n === 1 ? 'finding goes' : 'findings go'} to the request as ${n === 1 ? 'an inline comment' : 'inline comments'}. This page posts nothing.` : 'Accept a finding first.'; });
  draw();
}

/* ---------- the IDE: six built-in themes, blame in the gutter ---------- */
{
  const T = {
    'Light Roast': { back: '#F6EFE4B3', panel: '#FFFDF9E6', text: '#2A231D', dim: '#76695C', line: '#5A3C1E24', sel: '#5A3C1E12', kw: '#7E4B78', str: '#4A7A3A', fn: '#33668F', num: '#A65A26' },
    'Dark Roast': { back: '#171411C7', panel: '#2C2722E6', text: '#EDE5D8', dim: '#9A8E80', line: '#FFEED71F', sel: '#FFF0DC14', kw: '#C29BBB', str: '#94BC80', fn: '#88B5D6', num: '#DDA078' },
    'Tundra': { back: '#080C11F2', panel: '#1C232A', text: '#C9D4DE', dim: '#8894A0', line: '#2D353D', sel: '#C9D4DE18', kw: '#A58CC7', str: '#99CFA3', fn: '#8ABDE4', num: '#E8C88F' },
    'Terracotta': { back: '#E7DAD1F2', panel: '#FBF5F0', text: '#4A382C', dim: '#766559', line: '#E3D6CA', sel: '#4A382C17', kw: '#9D5680', str: '#497125', fn: '#426A98', num: '#BD4A2D' },
    'Moka Glass Dark': { back: '#2B2D30B8', panel: '#1E1F22F0', text: '#BCBEC4', dim: '#7A7E85', line: '#FFFFFF1F', sel: '#FFFFFF14', kw: '#CF8E6D', str: '#6AAB73', fn: '#56A8F5', num: '#2AACB8' },
    'Moka Glass Light': { back: '#F7F8FAB8', panel: '#FFFFFFF0', text: '#080808', dim: '#767A8A', line: '#0000001F', sel: '#0000000F', kw: '#0033B3', str: '#067D17', fn: '#00627A', num: '#1750EB' } };
  const win = $('#ideWin'), ed = $('#ed');
  const BL = ['03.11.26 Ana Ruiz', '07.12.26 Leo Marín'];
  const TIP = ['4c1f9a2, Ana Ruiz, 3 Nov 2026: Add invoice totals', 'b7e02d5, Leo Marín, 7 Dec 2026: Round invoice totals once'];
  const CODE = [
    [0, '<span class="tk">final class</span> <span class="tf">InvoiceTotals</span>'], [0, '{'],
    [0, '    <span class="tk">public function</span> <span class="tf">total</span>(Invoice $invoice): Money'], [0, '    {'],
    [1, '        $sum = <span class="tn">0</span>;'],
    [0, '        <span class="tk">foreach</span> ($invoice-&gt;lines <span class="tk">as</span> $line) {'],
    [1, '            $sum += $line-&gt;net * (<span class="tn">1</span> + $line-&gt;vatRate);'],
    [0, '        }'], [0, ''],
    [1, '        <span class="tk">return</span> Money::<span class="tf">fromFloat</span>(<span class="tf">round</span>($sum, <span class="tn">2</span>), <span class="ts">\'EUR\'</span>);'],
    [0, '    }'], [0, '}']];
  ed.innerHTML = CODE.map(([b, h], i) => `<div class="el${b ? ' new' : ''}"><span class="bl" title="${TIP[b]}">${BL[b]}</span><span class="no">${36 + i}</span><span>${h || ' '}</span></div>`).join('');
  const root = document.documentElement, dark = root.dataset.theme ? root.dataset.theme === 'dark' : matchMedia('(prefers-color-scheme: dark)').matches;
  $('#themes').innerHTML = Object.keys(T).map(n => `<button type="button" aria-pressed="false">${n}</button>`).join('');
  function setTheme(n) { for (const k in T[n]) win.style.setProperty('--w-' + k, T[n][k]); $$('#themes button').forEach(b => b.setAttribute('aria-pressed', b.textContent === n)); }
  $('#themes').addEventListener('click', e => { const b = e.target.closest('button'); if (b) setTheme(b.textContent); });
  $('#blame').addEventListener('change', e => ed.classList.toggle('noblame', !e.target.checked));
  setTheme(dark ? 'Dark Roast' : 'Light Roast');
}

/* ---------- docs, top bar, copy ---------- */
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
  const bar = $('#bar'), heroRow = $('.hero');
  const onScroll = () => bar.classList.toggle('on', scrollY > heroRow.offsetHeight * .6);
  addEventListener('scroll', onScroll, { passive: true }); onScroll();
  $('#copy').addEventListener('click', async e => {
    const text = $('#cmd').textContent;
    try { await navigator.clipboard.writeText(text); e.target.textContent = 'Copied'; }
    catch { getSelection().selectAllChildren($('#cmd')); e.target.textContent = 'Selected, press ⌘C'; }
  });
}
})();
