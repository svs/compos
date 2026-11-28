// code-health.js -- the code tangles app: a zoomable treemap of every file,
// green when clean, red when tangled, with the paths that tangle it.
// The data comes from Scheme through the app bridge (_compos/app); Scheme
// posts {type: 'data'} when a scan lands, and the page reads it again.
(() => {
  const API = '_compos/app';
  const GOOD = [46, 190, 112], MID = [240, 190, 70], BAD = [229, 72, 77];
  const Q = String.fromCharCode(39);
  let D = null, F = [], E = [], L = null, FLOWS = [];
  let view = { x: 0, y: 0, k: 1 }, anim = null;
  let hover = -1, sel = -1, cyc = -1;
  const show = { flows: true, back: true, reach: true };
  let lang = 'all', query = '';
  let W = 0, H = 0, dpr = 1, theme = {};

  const $ = (id) => document.getElementById(id);
  const esc = (s) => String(s == null ? '' : s).split('&').join('&amp;').split('<').join('&lt;').split('>').join('&gt;').split(Q).join('&#39;');
  const heat = (s) => Math.max(0, Math.min(1, s / 18));
  const mix = (a, b, t) => [0, 1, 2].map((i) => Math.round(a[i] + (b[i] - a[i]) * t));
  const colour = (s) => { const t = heat(s); return t < 0.5 ? mix(GOOD, MID, t * 2) : mix(MID, BAD, (t - 0.5) * 2); };
  const rgb = (c, a) => `rgba(${c[0]},${c[1]},${c[2]},${a == null ? 1 : a})`;
  const fmt = (n) => (Math.round(n * 10) / 10).toFixed(1);
  const KIND = {
    cycle: ['in a cycle', 'k-warn'], against: ['closes a loop', 'k-bad'], compile: ['compile-time dep', 'k-bad'],
    'reach-in': ['reach-in', 'k-warn'], leaked: ['leaks a private', 'k-warn'], unpublished: ['unwritten interface', 'k-warn'],
    'fan-out': ['fan-out', 'k-warn'], hub: ['hub', 'k-bad']
  };

  // ---------- the page ----------
  const root = document.createElement('div');
  root.className = 'ch';
  document.body.prepend(root);
  root.innerHTML = `
    <header class='ch-top'>
      <div class='ch-title'><span class='ch-logo'></span><span>Code tangles</span><span id='state' class='ch-state'>loading</span></div>
      <div id='stats' class='ch-stats'></div>
      <div class='ch-tools'>
        <input id='q' class='ch-q' placeholder='Find a file  /' autocomplete='off' spellcheck='false'>
        <div class='ch-seg' id='lang'><button data-l='all' class='on'>All</button><button data-l='elixir'>Elixir</button><button data-l='scheme'>Scheme</button></div>
        <div class='ch-seg' id='layers'><button data-s='flows' class='on'>Directory flows</button><button data-s='back' class='on'>Loop-closers</button><button data-s='reach' class='on'>Reach-ins</button></div>
        <button id='fit' class='ch-btn'>Fit</button>
        <button id='rescan' class='ch-btn ch-primary'>Rescan</button>
      </div>
    </header>
    <main class='ch-main'>
      <section class='ch-stage' id='stage'>
        <canvas id='cv'></canvas>
        <div id='tip' class='ch-tip'></div>
        <div class='ch-legend'><span>clean</span><i></i><span>tangled</span><em>size is lines · scroll to zoom · drag to pan · double-click to dive</em></div>
      </section>
      <aside id='side' class='ch-side'></aside>
    </main>`;

  function readTheme() {
    const cs = getComputedStyle(document.documentElement);
    const v = (n, d) => (cs.getPropertyValue(n) || '').trim() || d;
    theme = { bg: v('--default-bg', '#14161b'), fg: v('--default-fg', '#e7e9ee'), dim: v('--dim-fg', '#8a8f98'), border: v('--border-bg', '#262a33') };
  }

  // ---------- data ----------
  async function load() {
    try {
      const r = await fetch(API);
      D = await r.json();
    } catch (err) { setState('no data: ' + err.message, false); return; }
    prepare();
    relayout();
    renderStats();
    renderSide();
    schedule();
  }

  function setState(s, ok) {
    const el = $('state');
    el.textContent = s || '';
    el.className = 'ch-state' + (ok ? ' ok' : '');
  }

  function prepare() {
    F = (D.files || []).map((f, i) => ({
      i, rel: f.rel, area: f.area, lang: f.lang, lines: f.lines || 1, score: f.score || 0, scc: f.scc || 1,
      cycle: f.cycle == null ? -1 : f.cycle, issues: f.issues || [], out: [], inn: [], name: f.rel.split('/').pop()
    }));
    E = (D.edges || []).map((e) => ({ a: e[0], b: e[1], kind: e[2], names: e[3] || [], back: !!e[4] }))
      .filter((e) => F[e.a] && F[e.b]);
    for (const e of E) {
      e.reach = e.names.some((n) => n.indexOf('--') >= 0);
      F[e.a].out.push(e);
      F[e.b].inn.push(e);
    }
    const m = new Map();
    for (const e of E) {
      const fa = F[e.a], fb = F[e.b];
      if (fa.area === fb.area || fa.cycle < 0 || fa.cycle !== fb.cycle) continue;
      const key = fa.area + '>' + fb.area;
      m.set(key, (m.get(key) || 0) + 1);
    }
    FLOWS = [...m.entries()].map(([k, n]) => { const [a, b] = k.split('>'); return { a, b, n, both: m.has(b + '>' + a) }; });
    setState(D.state || '', D.state === 'ready');
    if (sel >= F.length) sel = -1;
  }

  // ---------- treemap ----------
  function worst(row, w) {
    let s = 0, mx = -Infinity, mn = Infinity;
    for (const r of row) { s += r.v; if (r.v > mx) mx = r.v; if (r.v < mn) mn = r.v; }
    return Math.max((w * w * mx) / (s * s), (s * s) / (w * w * mn));
  }
  function squarify(items, x, y, w, h) {
    const out = [];
    let rest = items.slice();
    while (rest.length && w > 0 && h > 0) {
      const short = Math.min(w, h);
      let row = [rest[0]], wr = worst(row, short), i = 1;
      while (i < rest.length) {
        const nr = row.concat([rest[i]]), nw = worst(nr, short);
        if (nw <= wr) { row = nr; wr = nw; i++; } else break;
      }
      const s = row.reduce((a, r) => a + r.v, 0);
      if (w >= h) {
        const cw = s / h; let oy = y;
        for (const r of row) { const hh = r.v / cw; out.push({ node: r.node, x, y: oy, w: cw, h: hh }); oy += hh; }
        x += cw; w -= cw;
      } else {
        const rh = s / w; let ox = x;
        for (const r of row) { const ww = r.v / rh; out.push({ node: r.node, x: ox, y, w: ww, h: rh }); ox += ww; }
        y += rh; h -= rh;
      }
      rest = rest.slice(i);
    }
    return out;
  }
  const fitTo = (nodes, val, w, h) => {
    const tot = nodes.reduce((a, n) => a + val(n), 0) || 1;
    return nodes.map((n) => ({ v: (val(n) * w * h) / tot, node: n })).sort((a, b) => b.v - a.v);
  };
  const lines = (fs) => fs.reduce((a, f) => a + Math.max(1, f.lines), 0);
  function groupOf(f) {
    const rest = f.rel.slice(f.area.length + 1).split('/');
    rest.pop();
    return rest.filter((s) => s !== 'lib' && s !== 'compos' && s !== 'priv').slice(0, 2).join('/');
  }

  function relayout() {
    const rect = $('stage').getBoundingClientRect();
    W = Math.max(200, rect.width); H = Math.max(200, rect.height);
    dpr = window.devicePixelRatio || 1;
    const cv = $('cv');
    cv.width = Math.round(W * dpr); cv.height = Math.round(H * dpr);
    cv.style.width = W + 'px'; cv.style.height = H + 'px';
    if (!F.length) { L = null; return; }
    const pad = 10, areas = new Map();
    for (const f of F) { if (!areas.has(f.area)) areas.set(f.area, []); areas.get(f.area).push(f); }
    const regions = [], groups = [], patches = new Array(F.length);
    for (const r of squarify(fitTo([...areas.entries()], (a) => lines(a[1]), W - pad * 2, H - pad * 2), pad, pad, W - pad * 2, H - pad * 2)) {
      const [area, fs] = r.node;
      const head = r.h > 50 && r.w > 80 ? 22 : 4;
      const score = fs.reduce((a, f) => a + f.score, 0) / fs.length;
      regions.push({ area, x: r.x, y: r.y, w: r.w, h: r.h, n: fs.length, score, cyc: fs.filter((f) => f.cycle >= 0).length });
      const ix = r.x + 4, iy = r.y + head, iw = Math.max(1, r.w - 8), ih = Math.max(1, r.h - head - 4);
      const gm = new Map();
      for (const f of fs) { const g = groupOf(f); if (!gm.has(g)) gm.set(g, []); gm.get(g).push(f); }
      const merged = new Map();
      for (const [g, list] of gm) { const k = list.length >= 3 ? g : ''; if (!merged.has(k)) merged.set(k, []); merged.get(k).push(...list); }
      for (const g of squarify(fitTo([...merged.entries()], (x) => lines(x[1]), iw, ih), ix, iy, iw, ih)) {
        const [name, list] = g.node;
        const gh = name && g.h > 44 && g.w > 60 ? 15 : 0;
        if (name) groups.push({ name, x: g.x, y: g.y, w: g.w, h: g.h, head: gh });
        const inset = name ? 2 : 0;
        const px = g.x + inset, py = g.y + gh + inset, pw = Math.max(1, g.w - inset * 2), ph = Math.max(1, g.h - gh - inset * 2);
        for (const p of squarify(fitTo(list, (f) => Math.max(1, f.lines), pw, ph), px, py, pw, ph)) {
          patches[p.node.i] = { f: p.node, x: p.x, y: p.y, w: p.w, h: p.h };
        }
      }
    }
    L = { regions, groups, patches };
  }

  // ---------- drawing ----------
  let pending = false;
  function schedule() { if (!pending) { pending = true; requestAnimationFrame(() => { pending = false; draw(); }); } }

  const visible = (f) => (lang === 'all' || f.lang === lang) && (!query || f.rel.toLowerCase().indexOf(query) >= 0);
  const centre = (i) => { const p = L.patches[i]; return p ? [p.x + p.w / 2, p.y + p.h / 2] : null; };
  const regionOf = (area) => L.regions.find((r) => r.area === area);

  function focusSet() {
    const i = sel >= 0 ? sel : hover;
    if (i >= 0 && F[i]) {
      const s = new Set([i]);
      for (const e of F[i].out) s.add(e.b);
      for (const e of F[i].inn) s.add(e.a);
      return s;
    }
    if (cyc >= 0) return new Set(F.filter((f) => f.cycle === cyc).map((f) => f.i));
    return null;
  }

  function rr(ctx, x, y, w, h, r) {
    r = Math.max(0, Math.min(r, w / 2, h / 2));
    ctx.beginPath();
    ctx.moveTo(x + r, y); ctx.arcTo(x + w, y, x + w, y + h, r); ctx.arcTo(x + w, y + h, x, y + h, r);
    ctx.arcTo(x, y + h, x, y, r); ctx.arcTo(x, y, x + w, y, r); ctx.closePath();
  }

  function curve(ctx, a, b, bend, col, width, arrow, dash) {
    const k = view.k;
    const [x1, y1] = a, [x2, y2] = b;
    const mx = (x1 + x2) / 2 + bend * (y2 - y1), my = (y1 + y2) / 2 - bend * (x2 - x1);
    ctx.strokeStyle = col; ctx.lineWidth = width / k;
    ctx.setLineDash(dash ? [4 / k, 3 / k] : []);
    ctx.beginPath(); ctx.moveTo(x1, y1); ctx.quadraticCurveTo(mx, my, x2, y2); ctx.stroke();
    ctx.setLineDash([]);
    if (arrow) {
      const t = 0.82, u = 1 - t;
      const px = u * u * x1 + 2 * u * t * mx + t * t * x2, py = u * u * y1 + 2 * u * t * my + t * t * y2;
      const tx = 2 * u * (mx - x1) + 2 * t * (x2 - mx), ty = 2 * u * (my - y1) + 2 * t * (y2 - my);
      const ang = Math.atan2(ty, tx), s = (5 + width) / k;
      ctx.fillStyle = col; ctx.beginPath();
      ctx.moveTo(px + Math.cos(ang) * s, py + Math.sin(ang) * s);
      ctx.lineTo(px + Math.cos(ang + 2.5) * s, py + Math.sin(ang + 2.5) * s);
      ctx.lineTo(px + Math.cos(ang - 2.5) * s, py + Math.sin(ang - 2.5) * s);
      ctx.closePath(); ctx.fill();
    }
    return [mx, my];
  }

  function label(ctx, text, x, y, maxw, size, col, weight) {
    const k = view.k;
    ctx.font = `${weight || 500} ${size / k}px 'IBM Plex Sans', system-ui, sans-serif`;
    ctx.fillStyle = col;
    let t = text;
    if (ctx.measureText(t).width > maxw) {
      while (t.length > 1 && ctx.measureText(t + '…').width > maxw) t = t.slice(0, -1);
      t += '…';
    }
    ctx.fillText(t, x, y);
  }

  function draw() {
    const ctx = $('cv').getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.fillStyle = theme.bg; ctx.fillRect(0, 0, W, H);
    if (!L) {
      ctx.fillStyle = theme.dim; ctx.font = `14px 'IBM Plex Sans', sans-serif`;
      ctx.fillText(D ? 'Reading the dependency graph…' : 'Loading…', 24, 40);
      return;
    }
    const k = view.k;
    ctx.setTransform(dpr * k, 0, 0, dpr * k, -view.x * k * dpr, -view.y * k * dpr);
    ctx.textBaseline = 'alphabetic';
    const focus = focusSet();
    const fi = sel >= 0 ? sel : hover;

    for (const r of L.regions) {
      rr(ctx, r.x, r.y, r.w, r.h, 8 / k);
      ctx.fillStyle = rgb(colour(r.score), 0.06); ctx.fill();
      ctx.strokeStyle = theme.border; ctx.lineWidth = 1 / k; ctx.stroke();
    }
    for (const g of L.groups) {
      if (g.w * k < 30) continue;
      rr(ctx, g.x, g.y, g.w, g.h, 5 / k);
      ctx.strokeStyle = rgb([128, 132, 140], 0.25); ctx.lineWidth = 1 / k; ctx.stroke();
    }

    for (const p of L.patches) {
      if (!p) continue;
      const f = p.f, c = colour(f.score);
      let a = visible(f) ? 0.88 : 0.1;
      if (focus && !focus.has(f.i)) a = Math.min(a, 0.16);
      const g = Math.min(1 / k, p.w / 4, p.h / 4);
      rr(ctx, p.x + g, p.y + g, p.w - 2 * g, p.h - 2 * g, Math.min(3 / k, p.w / 4));
      ctx.fillStyle = rgb(c, a); ctx.fill();
      const sw = p.w * k, sh = p.h * k;
      if (sw > 48 && sh > 16 && a > 0.5) {
        label(ctx, f.name, p.x + 5 / k, p.y + 13 / k, p.w - 9 / k, 11, 'rgba(8,12,10,.88)', 600);
        if (sh > 32) label(ctx, fmt(f.score) + (f.scc > 1 ? '  ·  cycle ' + f.scc : ''), p.x + 5 / k, p.y + 26 / k, p.w - 9 / k, 10, 'rgba(8,12,10,.62)', 500);
      }
    }

    for (const g of L.groups) {
      if (g.head && g.w * k > 60) label(ctx, g.name, g.x + 5 / k, g.y + 11 / k, g.w - 10 / k, 10, theme.dim, 500);
    }
    for (const r of L.regions) {
      if (r.h * k < 40) continue;
      label(ctx, r.area, r.x + 8 / k, r.y + 15 / k, r.w - 16 / k, 12, theme.fg, 600);
    }

    // the paths
    if (fi >= 0 && F[fi]) {
      const f = F[fi], me = centre(fi);
      for (const e of f.inn) { const a = centre(e.a); if (a) curve(ctx, a, me, 0.14, e.back ? rgb(BAD, 0.95) : e.reach ? rgb(MID, 0.9) : rgb([150, 155, 165], 0.55), e.back ? 2.2 : 1.2, true, !e.back); }
      for (const e of f.out) { const b = centre(e.b); if (b) curve(ctx, me, b, 0.14, e.back ? rgb(BAD, 0.95) : e.reach ? rgb(MID, 0.9) : rgb([210, 214, 220], 0.7), e.back ? 2.4 : 1.3, true, false); }
    } else {
      const inCyc = (e) => cyc < 0 || F[e.a].cycle === cyc;
      if (show.back) for (const e of E) if (e.back && inCyc(e)) { const a = centre(e.a), b = centre(e.b); if (a && b) curve(ctx, a, b, 0.15, rgb(BAD, cyc >= 0 ? 0.75 : 0.3), cyc >= 0 ? 1.4 : 0.9, cyc >= 0, false); }
      if (show.reach && cyc < 0) for (const e of E) if (e.reach && !e.back) { const a = centre(e.a), b = centre(e.b); if (a && b) curve(ctx, a, b, 0.15, rgb(MID, 0.5), 0.9, false, false); }
      if (show.flows && cyc < 0) {
        for (const fl of FLOWS) {
          const ra = regionOf(fl.a), rb = regionOf(fl.b);
          if (!ra || !rb) continue;
          const a = [ra.x + ra.w / 2, ra.y + ra.h / 2], b = [rb.x + rb.w / 2, rb.y + rb.h / 2];
          const w = Math.min(18, 2 + Math.sqrt(fl.n) * 0.75);
          const [mx, my] = curve(ctx, a, b, 0.2, rgb(fl.both ? BAD : MID, 0.62), w, true, false);
          const txt = String(fl.n);
          ctx.font = `700 ${12 / k}px 'IBM Plex Sans', sans-serif`;
          const tw = ctx.measureText(txt).width + 12 / k;
          rr(ctx, mx - tw / 2, my - 10 / k, tw, 18 / k, 9 / k);
          ctx.fillStyle = 'rgba(12,14,18,.9)'; ctx.fill();
          ctx.fillStyle = '#fff'; ctx.textAlign = 'center'; ctx.fillText(txt, mx, my + 4 / k); ctx.textAlign = 'left';
        }
      }
    }

    const ring = (i, w, col) => {
      const p = L.patches[i]; if (!p) return;
      rr(ctx, p.x, p.y, p.w, p.h, 3 / k); ctx.strokeStyle = col; ctx.lineWidth = w / k; ctx.stroke();
    };
    if (hover >= 0 && hover !== sel) ring(hover, 1.5, theme.fg);
    if (sel >= 0) ring(sel, 3, theme.fg);
  }

  // ---------- the camera ----------
  function toWorld(sx, sy) { return [sx / view.k + view.x, sy / view.k + view.y]; }
  function hit(sx, sy) {
    if (!L) return -1;
    const [x, y] = toWorld(sx, sy);
    for (const p of L.patches) if (p && x >= p.x && x <= p.x + p.w && y >= p.y && y <= p.y + p.h) return p.f.i;
    return -1;
  }
  function flyTo(x, y, w, h, margin) {
    const m = margin || 1.25;
    const k = Math.max(0.6, Math.min(40, Math.min(W / (w * m), H / (h * m))));
    const to = { k, x: x + w / 2 - W / (2 * k), y: y + h / 2 - H / (2 * k) };
    const from = { ...view }, t0 = performance.now(), dur = 420;
    anim = (now) => {
      const t = Math.min(1, (now - t0) / dur), e = 1 - Math.pow(1 - t, 3);
      view = { k: from.k + (to.k - from.k) * e, x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e };
      draw();
      if (t < 1) requestAnimationFrame(anim); else anim = null;
    };
    requestAnimationFrame(anim);
  }
  const fitAll = () => flyTo(0, 0, W, H, 1);
  function flyToFile(i) {
    const p = L && L.patches[i]; if (!p) return;
    const pts = [[p.x, p.y], [p.x + p.w, p.y + p.h]];
    for (const e of F[i].out.concat(F[i].inn)) { const q = L.patches[e.a === i ? e.b : e.a]; if (q) pts.push([q.x, q.y], [q.x + q.w, q.y + q.h]); }
    const xs = pts.map((q) => q[0]), ys = pts.map((q) => q[1]);
    const x0 = Math.min(...xs), y0 = Math.min(...ys), x1 = Math.max(...xs), y1 = Math.max(...ys);
    flyTo(x0, y0, Math.max(40, x1 - x0), Math.max(40, y1 - y0), 1.15);
  }

  // ---------- the side panel ----------
  function renderStats() {
    const cycles = D.cycles || [];
    const biggest = cycles.reduce((a, c) => Math.max(a, c.size), 0);
    const clean = F.filter((f) => f.score < 3).length;
    const back = E.filter((e) => e.back).length, reach = E.filter((e) => e.reach).length;
    const stat = (v, l, c) => `<div class='ch-stat ${c || ''}'><b>${v}</b><span>${l}</span></div>`;
    $('stats').innerHTML =
      stat(F.length ? Math.round((100 * clean) / F.length) + '%' : '–', 'clean files', 'good') +
      stat(cycles.length, 'cycles', cycles.length ? 'bad' : 'good') +
      stat(biggest, 'largest cycle', biggest > 10 ? 'bad' : 'warn') +
      stat(back, 'loop-closers', back ? 'bad' : 'good') +
      stat(reach, 'reach-ins', reach ? 'warn' : 'good') +
      stat(E.length, 'dependencies', '');
  }

  const sw = (s) => `<span class='ch-sw' style='background:${rgb(colour(s))}'></span>`;
  const fileRow = (f, sub) => `<button class='ch-row' data-f='${f.i}'>${sw(f.score)}<span class='ch-nm'>${esc(f.name)}<small>${esc(sub == null ? f.rel : sub)}</small></span><span class='ch-sc'>${fmt(f.score)}</span></button>`;

  function renderSide() {
    const s = $('side');
    if (!D) { s.innerHTML = ''; return; }
    if (sel >= 0 && F[sel]) { s.innerHTML = fileView(F[sel]); return; }
    if (!F.length) { s.innerHTML = `<p class='ch-lead'>${esc(D.state || 'Waiting for the scan…')}</p>`; return; }
    const good = F.filter((f) => f.score < 3).length, bad = F.filter((f) => f.score >= 12).length, mid = F.length - good - bad;
    const pct = (n) => (100 * n) / F.length;
    const worst = F.slice().sort((a, b) => b.score - a.score).slice(0, 14);
    const cycles = (D.cycles || []).map((c, i) => ({ ...c, i })).sort((a, b) => b.size - a.size);
    const tangles = FLOWS.filter((f) => f.both && f.a < f.b).map((f) => ({ ...f, back: (FLOWS.find((g) => g.a === f.b && g.b === f.a) || {}).n || 0 }));
    s.innerHTML = `
      <h3>Health</h3>
      <div class='ch-split'><div style='width:${pct(good)}%;background:${rgb(GOOD)}'></div><div style='width:${pct(mid)}%;background:${rgb(MID)}'></div><div style='width:${pct(bad)}%;background:${rgb(BAD)}'></div></div>
      <div class='ch-splitlab'><span><b style='color:${rgb(GOOD)}'>${good}</b> clean</span><span><b style='color:${rgb(MID)}'>${mid}</b> strained</span><span><b style='color:${rgb(BAD)}'>${bad}</b> tangled</span></div>
      <h3>Directory tangles</h3>
      ${tangles.length ? tangles.map((t) => `<div class='ch-row'><span class='ch-sw' style='background:${rgb(BAD)}'></span><span class='ch-nm'>${esc(t.a)} ⇄ ${esc(t.b)}<small>${t.n} edges one way, ${t.back} back, all inside one cycle</small></span></div>`).join('') : `<div class='ch-clean'>No two directories depend on each other.</div>`}
      <h3>Cycles</h3>
      ${cycles.length ? cycles.map((c) => {
        const members = F.filter((f) => f.cycle === c.i);
        const areas = [...new Set(members.map((f) => f.area))];
        const closers = E.filter((e) => e.back && F[e.a].cycle === c.i).length;
        return `<button class='ch-row' data-c='${c.i}'><span class='ch-sw' style='background:${rgb(c.size > 10 ? BAD : MID)}'></span><span class='ch-nm'>${c.size} files${cyc === c.i ? '  ·  shown' : ''}<small>${esc(areas.join(' · '))} · ${closers} loop-closing edges</small></span></button>`;
      }).join('') : `<div class='ch-clean'>No cycles.</div>`}
      <h3>Worst offenders</h3>
      ${worst.map((f) => fileRow(f, f.issues.length + ' issues · ' + f.area)).join('')}`;
  }

  function fileView(f) {
    const issues = f.issues.slice().sort((a, b) => b[2] - a[2]);
    const backOut = f.out.filter((e) => e.back);
    const names = (e) => (e.names.length ? e.names.slice(0, 4).join(', ') + (e.names.length > 4 ? ' …' : '') : e.kind);
    const sc = colour(f.score);
    const issueRow = (x) => {
      const k = KIND[x[1]] || [x[1], 'k-warn'];
      return `<button class='ch-row ch-issue' data-line='${x[0]}'><span class='ch-ln'>${x[0]}</span><span class='ch-kind ${k[1]}'>${esc(k[0])}</span><span class='ch-nm'>${esc(x[3])}</span></button>`;
    };
    return `
      <button class='ch-back' data-home='1'>← Overview</button>
      <h2>${esc(f.name)}</h2>
      <div class='ch-path'>${esc(f.rel)}</div>
      <div class='ch-pills'>
        <span class='ch-pill score' style='background:${rgb(sc)}'>score ${fmt(f.score)}</span>
        <span class='ch-pill'>${f.lines} lines</span>
        <span class='ch-pill'>depends on ${f.out.length}</span>
        <span class='ch-pill'>used by ${f.inn.length}</span>
        ${f.scc > 1 ? `<span class='ch-pill' style='color:${rgb(BAD)}'>cycle of ${f.scc}</span>` : `<span class='ch-pill' style='color:${rgb(GOOD)}'>in no cycle</span>`}
      </div>
      <div class='ch-actions'><button class='ch-btn' data-line='1'>Open the file</button>${f.cycle >= 0 ? `<button class='ch-btn' data-c='${f.cycle}'>Show its cycle</button>` : ''}</div>
      <h3>Issues</h3>
      ${issues.length ? issues.map(issueRow).join('') : `<div class='ch-clean'>Nothing tangled here.</div>`}
      ${backOut.length ? `<h3>Closes loops through · ${backOut.length}</h3>` + backOut.map((e) => fileRow(F[e.b], names(e))).join('') : ''}
      <h3>Depends on · ${f.out.length}</h3>
      ${f.out.length ? f.out.slice().sort((a, b) => F[b.b].score - F[a.b].score).map((e) => fileRow(F[e.b], names(e))).join('') : `<div class='ch-empty'>Nothing.</div>`}
      <h3>Used by · ${f.inn.length}</h3>
      ${f.inn.length ? f.inn.slice().sort((a, b) => F[b.a].score - F[a.a].score).map((e) => fileRow(F[e.a], names(e))).join('') : `<div class='ch-empty'>Nothing.</div>`}`;
  }

  function tell() { post({ op: 'select', rel: sel >= 0 && F[sel] ? F[sel].rel : null, cycle: cyc }); }

  function select(i, fly) {
    sel = i; cyc = -1; tell();
    renderSide();
    $('side').scrollTop = 0;
    if (i >= 0 && fly) flyToFile(i); else schedule();
  }

  async function post(body) {
    try { const r = await fetch(API, { method: 'POST', body: JSON.stringify(body) }); return await r.json(); } catch (_) { return null; }
  }

  // ---------- input ----------
  const stage = $('stage'), tip = $('tip');
  let drag = null;
  stage.addEventListener('mousedown', (e) => { drag = { x: e.clientX, y: e.clientY, vx: view.x, vy: view.y, moved: false }; });
  addEventListener('mouseup', (e) => {
    if (!drag) return;
    const d = drag; drag = null; stage.classList.remove('drag');
    if (d.moved) return;
    const r = stage.getBoundingClientRect();
    const i = hit(e.clientX - r.left, e.clientY - r.top);
    if (i >= 0) select(i, false); else if (sel >= 0 || cyc >= 0) { sel = -1; cyc = -1; renderSide(); schedule(); }
  });
  stage.addEventListener('mousemove', (e) => {
    const r = stage.getBoundingClientRect(), sx = e.clientX - r.left, sy = e.clientY - r.top;
    if (drag) {
      const dx = e.clientX - drag.x, dy = e.clientY - drag.y;
      if (Math.abs(dx) + Math.abs(dy) > 4) { drag.moved = true; stage.classList.add('drag'); }
      if (drag.moved) { view.x = drag.vx - dx / view.k; view.y = drag.vy - dy / view.k; tip.classList.remove('on'); schedule(); }
      return;
    }
    const i = hit(sx, sy);
    if (i !== hover) { hover = i; schedule(); }
    if (i >= 0) {
      const f = F[i];
      const top = f.issues.slice().sort((a, b) => b[2] - a[2]).slice(0, 3);
      tip.innerHTML = `<span class='s' style='color:${rgb(colour(f.score))}'>${fmt(f.score)}</span><b>${esc(f.name)}</b><div class='d'>${esc(f.rel)}</div>
        <div class='d'>${f.lines} lines · depends on ${f.out.length} · used by ${f.inn.length}${f.scc > 1 ? ' · cycle of ' + f.scc : ''}</div>
        ${top.length ? '<ul>' + top.map((x) => `<li>${esc(x[3])}</li>`).join('') + '</ul>' : `<div style='color:${rgb(GOOD)};margin-top:4px'>Clean</div>`}`;
      const tw = 340, x = sx + 16 + tw > W ? sx - tw - 12 : sx + 16;
      tip.style.left = Math.max(8, x) + 'px'; tip.style.top = Math.min(H - 120, sy + 14) + 'px';
      tip.classList.add('on');
    } else tip.classList.remove('on');
  });
  stage.addEventListener('mouseleave', () => { hover = -1; tip.classList.remove('on'); schedule(); });
  stage.addEventListener('wheel', (e) => {
    e.preventDefault();
    const r = stage.getBoundingClientRect(), sx = e.clientX - r.left, sy = e.clientY - r.top;
    const [wx, wy] = toWorld(sx, sy);
    const k = Math.max(0.6, Math.min(40, view.k * Math.exp(-e.deltaY * 0.0016)));
    view = { k, x: wx - sx / k, y: wy - sy / k };
    schedule();
  }, { passive: false });
  stage.addEventListener('dblclick', (e) => {
    const r = stage.getBoundingClientRect();
    const [x, y] = toWorld(e.clientX - r.left, e.clientY - r.top);
    const g = L && (L.groups.find((g) => x >= g.x && x <= g.x + g.w && y >= g.y && y <= g.y + g.h && g.w * view.k < W * 0.7) ||
                    L.regions.find((g) => x >= g.x && x <= g.x + g.w && y >= g.y && y <= g.y + g.h));
    if (g) flyTo(g.x, g.y, g.w, g.h, 1.06);
  });

  $('side').addEventListener('click', (e) => {
    const t = e.target.closest('[data-f],[data-c],[data-line],[data-home]');
    if (!t) return;
    if (t.dataset.home) { select(-1, false); return; }
    if (t.dataset.f != null) { select(Number(t.dataset.f), true); return; }
    if (t.dataset.c != null) {
      const c = Number(t.dataset.c);
      sel = -1; cyc = cyc === c ? -1 : c; tell(); renderSide();
      const ps = L ? L.patches.filter((p) => p && p.f.cycle === cyc) : [];
      if (ps.length) {
        const x0 = Math.min(...ps.map((p) => p.x)), y0 = Math.min(...ps.map((p) => p.y));
        const x1 = Math.max(...ps.map((p) => p.x + p.w)), y1 = Math.max(...ps.map((p) => p.y + p.h));
        flyTo(x0, y0, x1 - x0, y1 - y0, 1.1);
      } else fitAll();
      return;
    }
    if (t.dataset.line != null && sel >= 0) post({ op: 'visit', rel: F[sel].rel, line: Number(t.dataset.line) });
  });

  $('lang').addEventListener('click', (e) => {
    const b = e.target.closest('button'); if (!b) return;
    lang = b.dataset.l;
    for (const x of $('lang').children) x.classList.toggle('on', x === b);
    schedule();
  });
  $('layers').addEventListener('click', (e) => {
    const b = e.target.closest('button'); if (!b) return;
    show[b.dataset.s] = !show[b.dataset.s];
    b.classList.toggle('on', show[b.dataset.s]);
    schedule();
  });
  $('fit').addEventListener('click', fitAll);
  $('rescan').addEventListener('click', async () => { setState('scanning…', false); await post({ op: 'rescan' }); });
  $('q').addEventListener('input', (e) => { query = e.target.value.trim().toLowerCase(); schedule(); });
  $('q').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') { const f = F.filter(visible).sort((a, b) => b.score - a.score)[0]; if (f) select(f.i, true); }
    if (e.key === 'Escape') { e.target.value = ''; query = ''; e.target.blur(); schedule(); }
  });
  // a chord is the editor's: M-o hands the selection to an agent, M-x, C-x and the rest work over the map
  addEventListener('keydown', (e) => {
    const inQ = document.activeElement === $('q');
    if ((e.altKey || e.ctrlKey || e.metaKey) && !['Shift', 'Alt', 'Meta', 'Control'].includes(e.key) && !(inQ && !e.altKey)) {
      e.preventDefault(); e.stopPropagation();
      parent.postMessage({ compos: 'key', key: e.key, code: e.code, shiftKey: e.shiftKey, altKey: e.altKey, metaKey: e.metaKey, ctrlKey: e.ctrlKey }, '*');
      return;
    }
    if (inQ) return;
    if (e.key === '/') { e.preventDefault(); $('q').focus(); }
    else if (e.key === 'Escape') { sel = -1; cyc = -1; renderSide(); schedule(); }
    else if (e.key === 'f') fitAll();
  });

  addEventListener('message', (e) => {
    const d = e.data;
    if (!(d && d.compos === 'message' && d.data)) return;
    if (d.data.type === 'data') load();
    else if (d.data.type === 'state') setState(d.data.state, d.data.state === 'ready');
    else if (d.data.type === 'select') { const f = F.find((x) => x.rel === d.data.rel); if (f) select(f.i, true); }
    else if (d.data.type === 'area') {
      const r = L && L.regions.find((x) => x.area === d.data.area);
      if (r) { sel = -1; cyc = -1; renderSide(); flyTo(r.x, r.y, r.w, r.h, 1.06); }
    }
  });

  new ResizeObserver(() => { relayout(); schedule(); }).observe(stage);
  readTheme();
  load();
})();
