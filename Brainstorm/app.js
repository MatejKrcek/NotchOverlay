'use strict';
{
  const $ = (id) => document.getElementById(id);
  const stage = $('stage'), world = $('world');
  const NS = 'http://www.w3.org/2000/svg';

  const TYPES = { topic: 'topic', idea: 'idea', question: 'question', task: 'task', risk: 'risk', fact: 'fact' };
  const KINDS = { causes: 'leads to', enables: 'needed for', blocks: 'blocks', supports: 'supports', conflicts: 'conflicts with', line: '' };
  const AI_KINDS = ['causes', 'enables', 'blocks'];
  // barva: [sytá pro kolečka a čáry, světlá pro lístečky, písmo na syté]
  const PALETTE = {
    yellow: ['#f2c200', '#ffec80', '#1d1e20'],
    orange: ['#f2711c', '#ffd2a8', '#ffffff'],
    red: ['#e5484d', '#ffc2c4', '#ffffff'],
    pink: ['#d6409f', '#fbc8e6', '#ffffff'],
    violet: ['#8e4ec6', '#dccbff', '#ffffff'],
    blue: ['#2f6fed', '#b9d4ff', '#ffffff'],
    teal: ['#0f9e8e', '#b2ece2', '#ffffff'],
    green: ['#2f9e64', '#bdefad', '#ffffff'],
    gray: ['#6b6e76', '#e3e4e8', '#ffffff'],
  };
  const COLOR_NAMES = { yellow: 'Yellow', orange: 'Orange', red: 'Red', pink: 'Pink', violet: 'Violet', blue: 'Blue', teal: 'Teal', green: 'Green', gray: 'Gray' };
  // Česká diakritika: podle ní se pozná česká karta (větev „K zamyšlení“ místo „To think about“).
  const CZECH = /[áčďéěíňóřšťúůýž]/i;
  const HUES = ['blue', 'orange', 'green', 'violet', 'pink', 'teal', 'red', 'yellow'];
  const FS = [14, 17, 22, 28]; // velikost písma S, M, L, XL
  const BADGE = { question: '?', risk: '!', task: '✓' };
  const STORE = 'brainstorm-board';
  const STRETCH = 1.2; // mapa je širší než vyšší, jako obrazovka
  const GAP = 26; // nejmenší mezera mezi kolečky na stejném kruhu

  const blank = () => ({
    v: 2, title: '', titleAuto: true, root: {}, nodes: [], links: [], turns: [],
    coach: { deck: [], done: [] }, asked: [], nn: 1, seq: 1, view: null, savedAt: 0,
  });

  // Uzel mapy: {id, parent: 'root' | id | null (volný objekt), type, text, shape, color, size,
  //   dx, dy (ruční posun proti automatickému místu), x, y (jen volné objekty), hue (barva větve), own (psal ho člověk)}
  let B = blank();
  let view = { x: 0, y: 0, s: 1 };
  let hist = [];
  let ghost = ''; // první slova rozpracované věty ve středu prázdné mapy, než přijde název
  let sel = null; // {kind: 'node' | 'link', id}
  let linking = null; // id objektu, ze kterého vede nová čára
  let tool = 'select';
  let editing = null; // {id, isNew, before, text}
  let G = new Map(); // rozložení: id -> {x, y, w, h, r, shape, fs, depth, inRoot, hue, lines}
  let drag = null; // právě probíhající tažení: posun plochy, objektu nebo čáry
  let userMovedAt = 0;
  let status = { hasKey: true };

  const arr = (a) => (Array.isArray(a) ? a : []);
  const s = (v, n) => String(v ?? '').replace(/\s+/g, ' ').trim().slice(0, n);
  const clean = (v) => String(v ?? '').replace(/\r/g, '').replace(/[ \t]+/g, ' ').replace(/ ?\n ?/g, '\n').replace(/\n{3,}/g, '\n\n').trim().slice(0, 400);
  const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
  const node = (id) => B.nodes.find((n) => n.id === id);
  const linkKey = (l) => `${l.from}>${l.to}`;
  const textOf = (id) => (id === 'root' ? B.title || 'Main topic' : node(id)?.text || '');
  const editingNow = () => document.activeElement?.isContentEditable || /INPUT|TEXTAREA/.test(document.activeElement?.tagName || '');
  const parentOf = (id) => (id === 'root' ? null : node(id)?.parent ?? null);
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;

  function inTree(id) {
    let x = id;
    for (let i = 0; i < 200; i++) {
      if (x === 'root') return true;
      x = parentOf(x);
      if (x === null) return false;
    }
    return false;
  }
  // a je b nebo jeho předek
  function isAncestor(a, b) {
    let x = b;
    for (let i = 0; x != null && i < 200; i++) { if (x === a) return true; x = parentOf(x); }
    return false;
  }
  function subtree(id) {
    const out = new Set([id]);
    let grew = true;
    while (grew) {
      grew = false;
      for (const n of B.nodes) if (n.parent != null && out.has(n.parent) && !out.has(n.id)) { out.add(n.id); grew = true; }
    }
    return out;
  }

  let toastTimer;
  function toast(msg) {
    const t = $('toast');
    t.textContent = msg;
    t.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => t.classList.remove('show'), 4800);
  }

  async function api(path, body, method = 'POST', signal) {
    const res = await fetch(path, {
      method, headers: { 'Content-Type': 'application/json' }, body: body === undefined ? undefined : JSON.stringify(body), signal,
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      if (res.status === 401) openKey();
      throw new Error(data.error || `HTTP ${res.status}`);
    }
    return data;
  }

  // ---------- rozložení mapy ----------

  // Rodič, který neexistuje, nebo smyčka v rodičích: uzel se připojí ke středu.
  function fixTree() {
    const by = new Map(B.nodes.map((n) => [n.id, n]));
    for (const n of B.nodes) {
      if (n.parent === undefined) n.parent = 'root';
      if (n.parent !== null && n.parent !== 'root' && !by.has(n.parent)) n.parent = 'root';
    }
    for (const n of B.nodes) {
      let x = n.parent;
      for (let i = 0; x && x !== 'root' && i < 200; i++) {
        if (x === n.id) { n.parent = 'root'; break; }
        x = by.get(x)?.parent;
      }
    }
  }

  const mctx = document.createElement('canvas').getContext('2d');
  function wrap(text, maxW) {
    const words = text.split(/ +/).filter(Boolean);
    if (!words.length) return { lines: [''], w: 0 };
    const lines = [];
    let cur = '';
    for (const w of words) {
      const t = cur ? cur + ' ' + w : w;
      if (cur && mctx.measureText(t).width > maxW) { lines.push(cur); cur = w; } else cur = t;
    }
    lines.push(cur);
    return { lines, w: Math.max(...lines.map((l) => mctx.measureText(l).width)) };
  }

  function defaultSize(shape, depth, inRoot) {
    if (inRoot) return depth === 0 ? 3 : depth === 1 ? 2 : 1;
    return depth === 0 && shape === 'text' ? 2 : 1;
  }

  // Velikost objektu podle textu: kolečko je nejmenší kruh, do kterého se text vejde.
  function measure(n, depth, inRoot) {
    const shape = n.shape || 'circle';
    const size = clamp(n.size ?? defaultSize(shape, depth, inRoot), 0, 3);
    const fs = FS[size];
    const weight = inRoot && depth === 0 ? 700 : inRoot && depth === 1 && shape === 'circle' ? 600 : 500;
    mctx.font = `${weight} ${fs}px Figtree, system-ui, sans-serif`;
    const text = (editing?.id === n.id ? editing.text : n.text) || '';
    const lh = fs * 1.2;
    const fitLines = (maxW) => {
      const lines = [];
      let w = 0;
      for (const para of (text || ' ').split('\n')) { const r = wrap(para, maxW); lines.push(...r.lines); w = Math.max(w, r.w); }
      return { lines, w, h: lines.length * lh };
    };
    let g;
    if (shape === 'circle') {
      let best = null;
      for (const k of [4, 6, 8, 10, 13]) {
        const t = fitLines(fs * k);
        const r = Math.hypot(t.w / 2, t.h / 2) + fs * 0.6;
        if (!best || r < best.r) best = { ...t, r };
      }
      const r = Math.max(inRoot && depth === 0 ? 70 : fs * 2.1, best.r);
      g = { w: r * 2, h: r * 2, r, lines: best.lines };
    } else if (shape === 'sticky') {
      let t, side;
      for (side of [150, 180, 220, 270, 330]) { t = fitLines(side - 30); if (t.h <= side - 30 && t.w <= side - 24) break; }
      g = { w: side, h: side, r: side * 0.62, lines: t.lines };
    } else if (shape === 'rect') {
      const t = fitLines(fs * 12);
      const w = Math.max(110, t.w + 36), h = Math.max(56, t.h + 26);
      g = { w, h, r: (Math.hypot(w, h) / 2) * 0.85, lines: t.lines };
    } else {
      const t = fitLines(fs * 16);
      const w = Math.max(40, t.w + 12), h = t.h + 8;
      g = { w, h, r: (Math.hypot(w, h) / 2) * 0.8, lines: t.lines };
    }
    return Object.assign(g, { shape, fs, weight, size, depth, inRoot });
  }

  // Radiální strom: každá větev dostane výseč kruhu podle toho, kolik místa potřebuje,
  // děti leží na dalším kruhu uvnitř výseče svého rodiče. Výseče se nepřekrývají,
  // takže se nepřekrývají ani kolečka a čáry se nekříží. Stejný strom = stejné místo.
  function layout() {
    fixTree();
    const kids = new Map();
    for (const n of [...B.nodes].sort((a, b) => (a.ord || 0) - (b.ord || 0))) {
      if (n.parent == null) continue;
      if (!kids.has(n.parent)) kids.set(n.parent, []);
      kids.get(n.parent).push(n.id);
    }
    // barvy hlavních větví zůstávají, nové větve dostanou barvu, která ještě není použitá
    const used = new Set();
    for (const id of kids.get('root') || []) { const n = node(id); if (n.hue && PALETTE[n.hue] && !used.has(n.hue)) used.add(n.hue); else n.hue = null; }
    for (const id of kids.get('root') || []) {
      const n = node(id);
      if (!n.hue) { n.hue = HUES.find((h) => !used.has(h)) || HUES[used.size % HUES.length]; used.add(n.hue); }
    }

    const geo = new Map();
    const rootObj = { id: 'root', text: B.title || ghost || 'Main topic', shape: 'circle', size: B.root.size, color: B.root.color };
    const radial = (cid, cx, cy, inRoot) => {
      const levels = [[cid]], depth = new Map([[cid, 0]]);
      for (let d = 0; d < 40; d++) {
        const next = [];
        for (const id of levels[d]) for (const k of kids.get(id) || []) if (!depth.has(k)) { depth.set(k, d + 1); next.push(k); }
        if (!next.length) break;
        levels.push(next);
      }
      for (const [id, d] of depth) geo.set(id, measure(id === 'root' ? rootObj : node(id), d, inRoot));
      const maxR = levels.map((ids) => Math.max(...ids.map((id) => geo.get(id).r)));
      const ring = [0];
      for (let d = 1; d < levels.length; d++) ring[d] = d === 1 ? maxR[0] + maxR[1] + 52 : ring[d - 1] + maxR[d - 1] + maxR[d] + 30;
      const need = new Map();
      for (let d = levels.length - 1; d >= 1; d--) {
        for (const id of levels[d]) {
          const own = (2 * geo.get(id).r + GAP) / ring[d];
          const sum = (kids.get(id) || []).reduce((a, k) => a + (need.get(k) || 0), 0);
          need.set(id, Math.max(own, sum));
        }
      }
      const top = kids.get(cid) || [];
      const total = top.reduce((a, k) => a + need.get(k), 0);
      const f = Math.max(1, total / (Math.PI * 2 * 0.92));
      if (f > 1) {
        for (let d = 1; d < ring.length; d++) ring[d] *= f;
        for (const [k, v] of need) need.set(k, v / f);
      }
      const c = geo.get(cid);
      const cn = cid === 'root' ? null : node(cid);
      Object.assign(c, { x: cx, y: cy, ox: 0, oy: 0, ang: 0, hue: cid === 'root' ? B.root.color || null : cn.color || 'gray' });
      const place = (pid, lo, hi, theta) => {
        const ks = kids.get(pid) || [];
        if (!ks.length) return;
        const sum = ks.reduce((a, k) => a + need.get(k), 0);
        let span, start;
        if (pid === cid) { span = Math.PI * 2; start = ks.length === 1 ? -Math.PI : -Math.PI / 2; }
        else { span = Math.min(hi - lo, sum * 1.3); start = clamp(theta - span / 2, lo, hi - span); }
        const pg = geo.get(pid);
        let acc = start;
        for (const k of ks) {
          const w = (need.get(k) / sum) * span;
          const a = acc + w / 2;
          const g = geo.get(k), n = node(k);
          g.ang = a;
          g.hue = inRoot && g.depth === 1 ? n.color || n.hue : n.color || pg.hue;
          g.ox = pg.ox + (n.dx || 0);
          g.oy = pg.oy + (n.dy || 0);
          g.x = cx + Math.cos(a) * ring[g.depth] * STRETCH + g.ox;
          g.y = cy + Math.sin(a) * ring[g.depth] + g.oy;
          place(k, acc, acc + w, a);
          acc += w;
        }
      };
      place(cid, 0, 0, 0);
    };
    if (B.title || ghost || (kids.get('root') || []).length) radial('root', B.root.dx || 0, B.root.dy || 0, true);
    for (const n of B.nodes) if (n.parent === null) radial(n.id, n.x || 0, n.y || 0, false);
    return geo;
  }

  // ---------- kreslení ----------

  const els = new Map(); // id -> element objektu
  const disp = new Map(); // id -> kde objekt právě je (během animace)
  const linkMid = new Map();
  let tween = null, tweenRaf = 0, dragIds = null, dropId = null;
  const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)').matches;

  function render(instant) {
    G = layout();
    const now = Date.now();
    for (const [id, g] of G) {
      const n = id === 'root' ? null : node(id);
      let el = els.get(id);
      const isNew = !el;
      if (!el) {
        el = document.createElement('div');
        el.dataset.id = id;
        const tx = document.createElement('div');
        tx.className = 'tx';
        const bd = document.createElement('i');
        bd.className = 'bd';
        el.append(tx, bd);
        $('nodes').append(el);
        els.set(id, el);
      }
      const colorKey = id === 'root' ? B.root.color : n.color;
      const isEditing = editing?.id === id;
      const lv = g.inRoot ? Math.min(g.depth, 2) : g.depth === 0 ? 'f' : 2;
      const fresh = n?.fresh && now - n.fresh < 4000;
      el.className = `nd ${g.shape} lv${lv}` + (PALETTE[colorKey] ? ' colored' : '') +
        (sel?.kind === 'node' && sel.id === id ? ' sel' : '') + (isEditing ? ' editing' : '') +
        (fresh ? ' fresh' : '') + (isNew && !instant ? ' pop' : '') + (dropId === id ? ' drop' : '') +
        (dragIds?.has(id) ? ' dragging' : '') + (id === 'root' && !B.title && !isEditing ? ' ph' : '') + (id === 'root' && !B.title && ghost && !isEditing ? ' ghost' : '');
      const own = PALETTE[colorKey];
      const c = own || (g.shape === 'sticky' ? PALETTE.yellow : PALETTE[g.hue] || PALETTE.gray);
      el.style.setProperty('--c', c[0]);
      el.style.setProperty('--s', c[1]);
      el.style.setProperty('--on', c[2]);
      Object.assign(el.style, { width: g.w + 'px', height: g.h + 'px', fontSize: g.fs + 'px', fontWeight: g.weight });
      if (!isEditing) el.firstChild.textContent = g.lines.join('\n');
      const bd = el.lastChild;
      const badge = n && g.shape === 'circle' && g.depth > 0 ? BADGE[n.type] || '' : '';
      bd.textContent = badge;
      bd.className = 'bd' + (badge ? ' b-' + n.type : '');
      bd.title = badge ? TYPES[n.type] : '';
      if (!disp.has(id)) {
        const p = n?.parent != null ? disp.get(n.parent) : null;
        disp.set(id, p ? { ...p } : { x: g.x, y: g.y });
      }
    }
    for (const [id, el] of els) if (!G.has(id)) { el.remove(); els.delete(id); disp.delete(id); }
    animate(instant);
    $('empty').hidden = B.nodes.length > 0 || !!B.title || !!ghost;
    $('undo').disabled = !hist.length;
    const t = $('title');
    if (document.activeElement !== t && t.textContent !== B.title) t.textContent = B.title;
    document.title = B.title ? `${B.title} · Brainstorm` : 'Brainstorm';
    updateSelTool();
  }

  function animate(instant) {
    const from = new Map();
    let moving = false;
    for (const [id, g] of G) {
      const p = disp.get(id) || g;
      from.set(id, { ...p });
      if (Math.abs(p.x - g.x) > 0.5 || Math.abs(p.y - g.y) > 0.5) moving = true;
    }
    tween = { t0: performance.now(), from, dur: instant || reduceMotion || !moving ? 0 : 450 };
    if (!tween.dur) { tick(tween.t0); return; }
    if (!tweenRaf) tweenRaf = requestAnimationFrame(tick);
  }

  function tick(t) {
    tweenRaf = 0;
    if (!tween) return;
    const k = tween.dur ? clamp((t - tween.t0) / tween.dur, 0, 1) : 1;
    const e = 1 - Math.pow(1 - k, 3);
    for (const [id, g] of G) {
      if (dragIds?.has(id)) continue;
      const f = tween.from.get(id) || g;
      const p = { x: f.x + (g.x - f.x) * e, y: f.y + (g.y - f.y) * e };
      disp.set(id, p);
      put(id, p);
    }
    drawEdges();
    if (k < 1) tweenRaf = requestAnimationFrame(tick);
    else { tween = null; updateSelTool(); }
  }

  function put(id, p) {
    const el = els.get(id), g = G.get(id);
    if (!el || !g) return;
    el.style.left = p.x - g.w / 2 + 'px';
    el.style.top = p.y - g.h / 2 + 'px';
  }

  // bod na okraji objektu ve směru k jinému bodu
  function rim(g, p, toward, extra = 0) {
    const dx = toward.x - p.x, dy = toward.y - p.y, len = Math.hypot(dx, dy) || 1;
    if (g.shape === 'circle') return { x: p.x + (dx / len) * (g.r + extra), y: p.y + (dy / len) * (g.r + extra) };
    const k = Math.min((g.w / 2 + extra) / Math.abs(dx || 1e-9), (g.h / 2 + extra) / Math.abs(dy || 1e-9));
    return { x: p.x + dx * k, y: p.y + dy * k };
  }

  const edgeEls = new Map();
  function edgeEl(key, group, make) {
    let e = edgeEls.get(key);
    if (!e) { e = make(); edgeEls.set(key, e); }
    e.seen = true;
    return e;
  }

  function drawEdges() {
    const svg = $('edges');
    let x1 = Infinity, y1 = Infinity, x2 = -Infinity, y2 = -Infinity;
    for (const [id, g] of G) {
      const p = disp.get(id) || g;
      x1 = Math.min(x1, p.x - g.w / 2); y1 = Math.min(y1, p.y - g.h / 2);
      x2 = Math.max(x2, p.x + g.w / 2); y2 = Math.max(y2, p.y + g.h / 2);
    }
    if (x1 === Infinity) { x1 = y1 = 0; x2 = y2 = 1; }
    const pad = 120;
    Object.assign(svg.style, { left: x1 - pad + 'px', top: y1 - pad + 'px' });
    svg.setAttribute('width', x2 - x1 + pad * 2);
    svg.setAttribute('height', y2 - y1 + pad * 2);
    $('edgeg').setAttribute('transform', `translate(${pad - x1},${pad - y1})`);
    for (const e of edgeEls.values()) e.seen = false;

    // čáry stromu: od rodiče k dítěti, v barvě větve
    for (const n of B.nodes) {
      if (n.parent == null) continue;
      const a = disp.get(n.parent), b = disp.get(n.id), g = G.get(n.id);
      if (!a || !b || !g) continue;
      const e = edgeEl('T' + n.id, 'tree', () => {
        const path = document.createElementNS(NS, 'path');
        $('treeg').append(path);
        return { path };
      });
      e.path.setAttribute('d', `M${a.x},${a.y} L${b.x},${b.y}`);
      e.path.style.stroke = (PALETTE[g.hue] || PALETTE.gray)[0];
      e.path.style.strokeWidth = g.inRoot && g.depth === 1 ? 5 : g.depth === 2 ? 3 : 2.2;
    }

    // šipky napříč mapou a čáry, které nakreslil člověk
    linkMid.clear();
    for (const l of B.links) {
      const ga = G.get(l.from), gb = G.get(l.to), pa = disp.get(l.from), pb = disp.get(l.to);
      if (!ga || !gb || !pa || !pb) continue;
      const key = linkKey(l), user = l.kind === 'line';
      const e = edgeEl('L' + key, 'link', () => {
        const path = document.createElementNS(NS, 'path');
        const hit = document.createElementNS(NS, 'path');
        hit.setAttribute('class', 'hit');
        $('linkg').append(path, hit);
        const lab = document.createElement('div');
        $('labels').append(lab);
        return { path, hit, lab };
      });
      const dx = pb.x - pa.x, dy = pb.y - pa.y, len = Math.hypot(dx, dy) || 1;
      const bend = user ? 0 : Math.min(70, len * 0.14);
      const mid = { x: (pa.x + pb.x) / 2 - (dy / len) * bend, y: (pa.y + pb.y) / 2 + (dx / len) * bend };
      const p1 = rim(ga, pa, mid, 4), p2 = rim(gb, pb, mid, 6);
      const cx = 2 * mid.x - (p1.x + p2.x) / 2, cy = 2 * mid.y - (p1.y + p2.y) / 2;
      const d = `M${p1.x},${p1.y} Q${cx},${cy} ${p2.x},${p2.y}`;
      const on = sel?.kind === 'link' && sel.id === key;
      e.path.setAttribute('d', d);
      e.path.setAttribute('class', `lk ${user ? 'user' : 'ai'}` + (on ? ' on' : ''));
      e.path.setAttribute('marker-end', `url(#${on ? 'mk-accent' : user ? 'mk-ink' : 'mk-muted'})`);
      e.hit.setAttribute('d', d);
      e.hit.dataset.key = key;
      const m = { x: 0.25 * p1.x + 0.5 * cx + 0.25 * p2.x, y: 0.25 * p1.y + 0.5 * cy + 0.25 * p2.y };
      linkMid.set(key, m);
      e.lab.dataset.key = key;
      if (!e.lab.isContentEditable) {
        e.lab.className = 'wl' + (on ? ' on' : '');
        e.lab.textContent = l.label ?? (user ? '' : KINDS[l.kind]);
      }
      e.lab.style.left = m.x + 'px';
      e.lab.style.top = m.y + 'px';
    }
    for (const [k, e] of edgeEls) {
      if (e.seen) continue;
      e.path.remove(); e.hit?.remove(); e.lab?.remove();
      edgeEls.delete(k);
    }
  }

  // ---------- pohled: posun a zoom ----------

  function applyView(animate) {
    const tr = animate ? 'transform .45s ease, background-position .45s ease, background-size .45s ease' : '';
    world.style.transition = tr;
    stage.style.transition = tr;
    world.style.transform = `translate(${view.x}px,${view.y}px) scale(${view.s})`;
    stage.style.backgroundSize = `${24 * view.s}px ${24 * view.s}px`;
    stage.style.backgroundPosition = `${view.x}px ${view.y}px`;
    $('zoom').textContent = Math.round(view.s * 100) + ' %';
    updateSelTool();
    B.view = { ...view };
    saveSoon();
  }

  function zoomAt(px, py, ns) {
    ns = clamp(ns, 0.15, 2.5);
    const wx = (px - view.x) / view.s, wy = (py - view.y) / view.s;
    view = { x: px - wx * ns, y: py - wy * ns, s: ns };
    applyView();
  }

  function visibleArea() {
    const wide = innerWidth > 1000 && !$('coach').classList.contains('folded');
    return { l: 84, t: 84, r: innerWidth - (wide ? 400 : 24), b: innerHeight - 110 };
  }

  function bounds(ids) {
    let x1 = Infinity, y1 = Infinity, x2 = -Infinity, y2 = -Infinity;
    for (const [id, g] of G) {
      if (ids && !ids.includes(id)) continue;
      x1 = Math.min(x1, g.x - g.w / 2); y1 = Math.min(y1, g.y - g.h / 2);
      x2 = Math.max(x2, g.x + g.w / 2); y2 = Math.max(y2, g.y + g.h / 2);
    }
    return x1 === Infinity ? null : { x1, y1, x2, y2 };
  }

  function fit(animate = true, minScale = 0.15) {
    const b = bounds();
    const a = visibleArea();
    if (!b) { view = { s: 1, x: (a.l + a.r) / 2, y: (a.t + a.b) / 2 }; applyView(animate); return; }
    const ns = clamp(Math.min((a.r - a.l) / (b.x2 - b.x1 + 60), (a.b - a.t) / (b.y2 - b.y1 + 60), 1), minScale, 2.5);
    view = { s: ns, x: (a.l + a.r) / 2 - ((b.x1 + b.x2) / 2) * ns, y: (a.t + a.b) / 2 - ((b.y1 + b.y2) / 2) * ns };
    applyView(animate);
  }

  // Po nových myšlenkách mapa sama ukáže, co přibylo, pokud s ní zrovna nehýbeš.
  function follow(ids) {
    if (!ids.length || Date.now() - userMovedAt < 8000) return;
    const all = bounds(), a = visibleArea();
    if (!all) return;
    const need = Math.min((a.r - a.l) / (all.x2 - all.x1 + 60), (a.b - a.t) / (all.y2 - all.y1 + 60));
    if (need >= 0.5) { fit(true, 0.5); return; }
    const b = bounds(ids);
    if (!b) return;
    const ns = 0.75;
    view = { s: ns, x: (a.l + a.r) / 2 - ((b.x1 + b.x2) / 2) * ns, y: (a.t + a.b) / 2 - ((b.y1 + b.y2) / 2) * ns };
    applyView(true);
  }

  // ---------- historie a ukládání ----------

  const snap = () => JSON.stringify({ title: B.title, titleAuto: B.titleAuto, root: B.root, nodes: B.nodes, links: B.links, nn: B.nn, seq: B.seq });
  function pushHist() { hist.push(snap()); if (hist.length > 80) hist.shift(); }
  function undo() {
    const h = hist.pop();
    if (!h) return;
    if (editing) finishEdit(false);
    Object.assign(B, JSON.parse(h));
    sel = null;
    linking = null;
    render();
    save();
  }

  let saveTimer;
  function saveSoon() {
    clearTimeout(saveTimer);
    saveTimer = setTimeout(flushSave, 700);
  }
  function save() {
    B.savedAt = Date.now();
    try { localStorage.setItem(STORE, JSON.stringify(B)); } catch {}
    saveSoon();
  }
  async function flushSave() {
    clearTimeout(saveTimer);
    try {
      await fetch('/api/board', { method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(B) });
    } catch {}
  }

  // Starší plocha s lístečky v rámečcích: rámečky jsou větve, lístečky jejich kolečka.
  function migrate(d) {
    const out = Object.assign(blank(), {
      title: s(d.title, 60), titleAuto: d.titleAuto !== false, turns: arr(d.turns), coach: d.coach || {}, asked: arr(d.asked),
    });
    const ids = new Map();
    // rámeček s věcmi přidanými z panelu otázek (keep) patří člověku a přestavba ho nechá
    const kept = new Set(arr(d.frames).filter((f) => f.keep).map((f) => f.id));
    for (const f of arr(d.frames).sort((a, b) => (a.ord || 0) - (b.ord || 0))) {
      const id = 'n' + out.nn++;
      ids.set(f.id, id);
      out.nodes.push({ id, parent: 'root', type: 'topic', text: s(f.label, 80), shape: 'circle', ord: out.seq++, ...(kept.has(f.id) ? { own: true } : {}) });
    }
    for (const c of arr(d.cards).sort((a, b) => (a.ord || 0) - (b.ord || 0))) {
      const id = 'n' + out.nn++;
      ids.set(c.id, id);
      const p = ids.get(c.frame), type = TYPES[c.type] ? c.type : 'idea', text = s(c.text, 200);
      if (!p) out.nodes.push({ id, parent: null, type, text, shape: 'sticky', x: (c.x || 0) + 88, y: (c.y || 0) + 66, ord: out.seq++, own: true });
      else if (kept.has(c.frame)) out.nodes.push({ id, parent: p, type, text, shape: 'sticky', color: type === 'question' ? 'blue' : 'yellow', ord: out.seq++, own: true });
      else out.nodes.push({ id, parent: p, type, text, shape: 'circle', ord: out.seq++ });
    }
    for (const l of arr(d.links)) {
      const from = ids.get(l.from), to = ids.get(l.to);
      if (from && to && AI_KINDS.includes(l.kind)) out.links.push({ from, to, kind: l.kind, label: s(l.label, 28) || KINDS[l.kind] });
    }
    out.seq = Math.max(out.seq, Number(d.seq) || 1);
    return out;
  }

  function load(data) {
    if (editing) finishEdit(false);
    drafts.clear();
    doneDrafts = [];
    titleDraft = false;
    boardGen++;
    ghost = '';
    B = Object.assign(blank(), data && typeof data === 'object' ? data : {});
    B.nodes = arr(B.nodes);
    B.links = arr(B.links);
    B.root = B.root && typeof B.root === 'object' ? B.root : {};
    normCoach();
    deckEls.forEach((el) => el.remove());
    deckEls.clear();
    hist = [];
    sel = null;
    linking = null;
    for (const el of els.values()) el.remove();
    els.clear();
    disp.clear();
    for (const e of edgeEls.values()) { e.path.remove(); e.hit?.remove(); e.lab?.remove(); }
    edgeEls.clear();
    render(true);
    fit(false);
    renderCoach();
    renderTurns();
    coachCount = B.nodes.length + B.links.length;
  }

  // Načte uloženou plochu. Starší plochu převede, původní nechá v historii a mapu postaví z přepisu.
  async function openData(data) {
    const legacy = !!data && typeof data === 'object' && data.v !== 2 && Array.isArray(data.cards);
    load(legacy ? migrate(data) : data);
    if (!legacy) return;
    try { await api('/api/new', {}); } catch {}
    save();
    if (B.turns.length && status.hasKey) rebuild(true);
  }

  // ---------- zakreslení řeči do mapy ----------

  function compact() {
    const tree = [], free = [];
    for (const n of B.nodes) if (n.text) (inTree(n.id) ? tree : free).push(n);
    return {
      title: B.title,
      nodes: tree.map((n) => ({ id: n.id, parent: n.parent, type: n.type, text: n.text })),
      free: free.map((n) => ({ id: n.id, text: n.text })),
      links: B.links.filter((l) => l.kind !== 'line').map((l) => ({ from: l.from, to: l.to, kind: l.kind, label: l.label })),
    };
  }

  // Změny od modelu. Model mění jen text, typ a rodiče; barvu, velikost, tvar a polohu nikdy.
  // Objekty, které člověk napsal sám (own), model nemění vůbec.
  function applyPatch(p, noHist) {
    if (!p || typeof p !== 'object') return [];
    if (!noHist) pushHist();
    const map = new Map();
    const real = (id) => {
      id = s(id, 16);
      if (id === 'root') return 'root';
      return map.get(id) || (node(id) ? id : null);
    };
    const fresh = Date.now(), touched = [];
    let changes = 0;

    // nové uzly nejdřív všechny vzniknou, rodiče až potom: nový uzel může viset pod jiným novým
    const added = [];
    for (const a of arr(p.add)) {
      const text = s(a.text, 80);
      if (!text) continue;
      const id = 'n' + B.nn++;
      map.set(s(a.id, 16), id);
      const n = { id, parent: 'root', type: TYPES[a.type] ? a.type : 'idea', text, shape: 'circle', ord: B.seq++, fresh };
      B.nodes.push(n);
      added.push([n, a.parent]);
    }
    for (const [n, par] of added) {
      const pid = real(par);
      n.parent = pid && pid !== n.id ? pid : 'root';
    }
    fixTree();
    for (const [n] of added) {
      const dup = B.nodes.find((x) => x !== n && x.parent === n.parent && x.text.toLowerCase() === n.text.toLowerCase());
      if (dup) {
        for (const x of B.nodes) if (x.parent === n.id) x.parent = dup.id;
        for (const [k, v] of map) if (v === n.id) map.set(k, dup.id);
        B.nodes = B.nodes.filter((x) => x !== n);
        continue;
      }
      touched.push(n.id);
      changes++;
    }

    for (const u of arr(p.update)) {
      const n = node(real(u.id));
      if (!n || n.own || n.parent === null) continue;
      let ch = false;
      const text = s(u.text, 80);
      if (text && text !== n.text) { n.text = text; ch = true; }
      if (TYPES[u.type] && u.type !== n.type) { n.type = u.type; ch = true; }
      const pid = u.parent ? real(u.parent) : null;
      if (pid && pid !== n.parent && !isAncestor(n.id, pid)) {
        n.parent = pid; n.dx = 0; n.dy = 0; n.ord = B.seq++; ch = true;
      }
      if (ch) { n.fresh = fresh; touched.push(n.id); changes++; }
    }

    for (const r of arr(p.remove)) {
      const id = real(r), n = node(id);
      if (!n || n.own || n.parent === null) continue;
      for (const x of B.nodes) if (x.parent === id) { x.parent = n.parent; x.dx = 0; x.dy = 0; }
      B.nodes = B.nodes.filter((x) => x.id !== id);
      B.links = B.links.filter((l) => l.from !== id && l.to !== id);
      changes++;
    }

    // šipky jen mezi různými větvemi, nikdy rodič–dítě ani sourozenci
    for (const l of arr(p.links_add)) {
      const from = real(l.from), to = real(l.to);
      if (!from || !to || from === to || from === 'root' || to === 'root' || !AI_KINDS.includes(l.kind)) continue;
      const a = node(from), b = node(to);
      if (!a || !b || a.parent === to || b.parent === from || a.parent === b.parent) continue;
      if (B.links.some((x) => (x.from === from && x.to === to) || (x.from === to && x.to === from))) continue;
      if (B.links.filter((x) => x.kind !== 'line').length >= 8) continue;
      B.links.push({ from, to, kind: l.kind, label: s(l.label, 28) || KINDS[l.kind] });
      changes++;
    }
    for (const l of arr(p.links_remove)) {
      const from = real(l.from), to = real(l.to), n = B.links.length;
      B.links = B.links.filter((x) => x.kind === 'line' || !(x.from === from && x.to === to));
      if (B.links.length !== n) changes++;
    }

    const title = s(p.title, 60);
    if (title && (B.titleAuto || !B.title) && title !== B.title) { B.title = title; B.titleAuto = true; changes++; }
    // Název mapy se neopakuje jako větev pod středem (stává se, když název vznikne až z hotové věty).
    const same = (x) => x.parent === 'root' && !x.own && B.title && x.text.trim().toLowerCase() === B.title.trim().toLowerCase();
    for (const n of B.nodes.filter(same)) {
      for (const x of B.nodes) if (x.parent === n.id) { x.parent = 'root'; x.dx = 0; x.dy = 0; }
      B.nodes = B.nodes.filter((x) => x !== n);
      B.links = B.links.filter((l) => l.from !== n.id && l.to !== n.id);
      changes++;
    }

    if (!changes) { if (!noHist) hist.pop(); return []; }
    return touched;
  }

  let pending = [], mapBusy = false, mapFails = 0, rebuilding = false;
  // Kreslení už během mluvení: rozpracovaná věta jde do mapy po kouscích (partial).
  // Hotová věta pak jde do mapy celá jako dřív a model podle ní mapu doladí.
  // Krok zpět, posun pohledu a karty s otázkami jsou dál jednou za větu.
  const drafts = new Map(); // položka přepisu -> { sent: poslaná slova, hist: krok zpět už je, touched }
  let doneDrafts = [];      // kousky vět, které už jsou hotové a čekají na zakreslení celé věty
  let titleDraft = false;   // název vznikl z nedořečené věty: hotová věta ho smí vylepšit
  let boardGen = 0;         // roste s každou načtenou plochou: odpověď ke staré ploše se zahodí
  let draftAbort = null;    // rozpracovaný kousek se zruší, jakmile přijde hotová věta

  function addTurn(text, item) {
    text = s(text, 4000);
    if (!text) return;
    B.turns.push({ t: Date.now(), text });
    pending.push(text);
    draftAbort?.abort();
    const d = drafts.get(item);
    if (d) { doneDrafts.push(d); drafts.delete(item); }
    save();
    renderTurns();
    runMap();
  }

  // Slova rozpracované věty; poslední kus se neposílá, dokud za ním není mezera nebo znaménko.
  function draftWords(text) {
    const w = text.trim().split(/\s+/).filter(Boolean);
    if (!/[\s.,!?;:]$/.test(text)) w.pop();
    return w;
  }

  // Kdy poslat kousek: na prázdné mapě po každých 3 nových slovech, jinak po 4 nových slovech
  // zakončených čárkou či tečkou, nebo po 6 nových slovech. Vždy jen jeden dotaz naráz.
  function maybeDraft() {
    if (mapBusy || rebuilding || !status.hasKey || pending.length) return;
    for (const [item, text] of live) {
      const words = draftWords(text);
      const d = drafts.get(item);
      const fresh = words.length - (d?.sent || 0);
      if (fresh <= 0) continue;
      const empty = !B.nodes.length && !B.title;
      const punct = /[.,!?;:]$/.test(words.at(-1) || '');
      if ((empty && fresh >= 3) || (fresh >= 4 && punct) || fresh >= 6) runDraft(item, words);
      return;
    }
  }

  async function runDraft(item, words) {
    let d = drafts.get(item);
    if (!d) { d = { sent: 0, hist: false, touched: [], added: [] }; drafts.set(item, d); }
    d.sent = words.length;
    mapBusy = true;
    updateMeta();
    const gen = boardGen, ctl = new AbortController();
    draftAbort = ctl;
    try {
      const patch = await api('/api/map', { board: compact(), recent: B.turns.slice(-6).map((t) => t.text), text: words.join(' '), partial: true, next: { n: B.nn } }, 'POST', ctl.signal);
      if (gen !== boardGen || ctl.signal.aborted) return;
      const before = snap(), oldTitle = B.title, ids = new Set(B.nodes.map((n) => n.id));
      const touched = applyPatch(patch, true);
      if (B.title !== oldTitle) titleDraft = true;
      if (snap() !== before) {
        if (!d.hist) { hist.push(before); if (hist.length > 80) hist.shift(); d.hist = true; } // jeden krok zpět za celou větu
        d.touched.push(...touched);
        d.added.push(...B.nodes.filter((n) => !ids.has(n.id)).map((n) => n.id));
        render();
        save();
        setTimeout(() => render(), 4100);
      }
    } catch {
      // kousek se nepovedl nebo ho zrušila hotová věta: nevadí, hotová věta jde do mapy celá
    } finally {
      if (draftAbort === ctl) draftAbort = null;
      mapBusy = false;
      updateMeta();
      if (pending.length) runMap(); else maybeDraft();
    }
  }

  async function runMap() {
    if (mapBusy || rebuilding || !pending.length) return;
    mapBusy = true;
    updateMeta();
    const batch = pending, ds = doneDrafts;
    pending = [];
    doneDrafts = [];
    const recent = B.turns.slice(0, -batch.length).slice(-6).map((t) => t.text);
    const gen = boardGen;
    try {
      const provisional = [...new Set(ds.flatMap((d) => d.added))].filter((id) => node(id));
      const patch = await api('/api/map', { board: compact(), recent, text: batch.join('\n'), next: { n: B.nn },
        ...(provisional.length ? { provisional } : {}), ...(titleDraft ? { titleDraft: true } : {}) });
      if (gen !== boardGen) return;
      titleDraft = false;
      mapFails = 0;
      const touched = applyPatch(patch, ds.some((d) => d.hist)); // s kousky už krok zpět existuje
      render();
      save();
      follow([...touched, ...ds.flatMap((d) => d.touched)].filter((id) => node(id)));
      scheduleCoach();
      setTimeout(() => render(), 4100); // zhasne zvýraznění nových koleček
    } catch (e) {
      if (gen !== boardGen) { /* stará plocha: nic */ }
      else if (++mapFails <= 1) { pending = batch.concat(pending); doneDrafts = ds.concat(doneDrafts); } // jeden pokus znovu s další větou
      else toast("Couldn't add this to the map: " + e.message + '. The text is still in the transcript.');
    } finally {
      mapBusy = false;
      updateMeta();
      if (pending.length) setTimeout(runMap, mapFails ? 1500 : 0);
      else maybeDraft();
    }
  }

  // Celá mapa znovu z celého přepisu. Zůstane všechno, co přidal člověk: volné objekty,
  // jeho kolečka a lístečky (když visely pod větví od modelu, připojí se ke středu) a čáry mezi nimi.
  async function rebuild(auto) {
    if (!B.turns.length) { toast("The transcript is empty, there's nothing to build the map from."); return; }
    if (rebuilding) return;
    rebuilding = true;
    mapBusy = true;
    updateMeta();
    try {
      const keep = new Set();
      for (const n of B.nodes) if (n.parent === null) for (const id of subtree(n.id)) keep.add(id);
      for (const n of B.nodes) if (n.own) keep.add(n.id);
      const patch = await api('/api/map', {
        rebuild: true,
        board: { title: '', nodes: [], links: [], free: B.nodes.filter((n) => keep.has(n.id) && n.text).map((n) => ({ id: n.id, text: n.text.replace(/\n+/g, ' ') })) },
        text: B.turns.map((t) => t.text).join('\n'),
        next: { n: B.nn },
      });
      if (editing) finishEdit(true);
      pushHist();
      B.nodes = B.nodes.filter((n) => keep.has(n.id));
      for (const n of B.nodes) if (n.parent !== null && n.parent !== 'root' && !keep.has(n.parent)) { n.parent = 'root'; n.dx = 0; n.dy = 0; }
      B.links = B.links.filter((l) => keep.has(l.from) && keep.has(l.to));
      if (B.titleAuto || auto) { B.title = ''; B.titleAuto = true; }
      B.root = { ...B.root, dx: 0, dy: 0 };
      sel = null;
      applyPatch(patch, true);
      render();
      fit(true);
      save();
      toast(auto ? 'Your board is now a mind map. The original is in Boards.' : 'Map rebuilt from the whole transcript. ⌘Z brings back the previous one.');
      setTimeout(() => render(), 4100);
      scheduleCoach();
    } catch (e) {
      toast("Couldn't rebuild the map: " + e.message);
    } finally {
      rebuilding = false;
      mapBusy = false;
      updateMeta();
      if (pending.length) runMap();
    }
  }

  // ---------- perspektivy a otázky: balíček kartiček ----------
  // B.coach.deck = kartičky čekající v balíčku, B.coach.done = odškrtnuté (jdou do exportu).
  // Kartička: {id, kind: 'q', text} pro otázku, {id, kind: 'p', lens, points} pro jiný pohled.

  let coachBusy = false, coachTimer = 0, coachAt = 0, coachCount = 0;
  const deckEls = new Map();

  function normCoach() {
    const c = B.coach || {};
    if (!Array.isArray(c.deck)) {
      const deck = [];
      arr(c.perspectives).forEach((p) => deck.push({ id: 'k' + B.seq++, kind: 'p', lens: s(p.lens, 40), points: arr(p.points).length ? arr(p.points) : [s(p.text, 200)] }));
      arr(c.questions).forEach((q) => deck.push({ id: 'k' + B.seq++, kind: 'q', text: s(q, 240) }));
      B.coach = { deck, done: [] };
    }
    B.coach.done = arr(B.coach.done);
  }

  function scheduleCoach(force) {
    clearTimeout(coachTimer);
    if (!B.nodes.length) return;
    const wait = force ? 0 : Math.max(6000, 25000 - (Date.now() - coachAt));
    coachTimer = setTimeout(() => runCoach(force), wait);
  }

  async function runCoach(force) {
    if (coachBusy) return;
    const n = B.nodes.length + B.links.length;
    // samo se doplňuje, jen když balíček dochází a mapa se mezitím změnila
    if (!force && (B.coach.deck.length > 2 || Math.abs(n - coachCount) < 2)) return;
    coachBusy = true;
    coachAt = Date.now();
    coachCount = n;
    renderCoach();
    updateMeta();
    try {
      const r = await api('/api/coach', { board: compact(), recent: B.turns.slice(-12).map((t) => t.text), avoid: B.asked.slice(-24) });
      const ps = arr(r.perspectives).slice(0, 3)
        .map((p) => ({ kind: 'p', lens: s(p.lens, 40), points: arr(p.points).map((x) => s(x, 90)).filter(Boolean).slice(0, 3) }))
        .filter((p) => p.lens && p.points.length);
      const qs = arr(r.questions).slice(0, 4).map((q) => ({ kind: 'q', text: s(q, 160) })).filter((q) => q.text);
      const items = [];
      while (ps.length || qs.length) { if (qs.length) items.push(qs.shift()); if (ps.length) items.push(ps.shift()); }
      items.forEach((it) => { it.id = 'k' + B.seq++; });
      if (items.length) {
        B.coach.deck = force ? items : B.coach.deck.concat(items);
        B.asked = B.asked.concat(items.map((it) => (it.kind === 'q' ? it.text : `${it.lens}: ${it.points.join('; ')}`))).slice(-40);
        save();
      }
    } catch (e) {
      toast("Couldn't load the cards: " + e.message);
    } finally {
      coachBusy = false;
      renderCoach();
      updateMeta();
    }
  }

  function buildCard(it) {
    const el = document.createElement('article');
    el.className = 'kcard ' + (it.kind === 'q' ? 'kq' : 'kp');
    el.dataset.id = it.id;
    const tag = document.createElement('div');
    tag.className = 'ktag';
    tag.textContent = it.kind === 'q' ? 'Question for you' : 'Another angle';
    el.append(tag);
    if (it.kind === 'q') {
      const q = document.createElement('p');
      q.className = 'ktext';
      q.textContent = it.text;
      el.append(q);
    } else {
      const h = document.createElement('h3');
      h.textContent = it.lens;
      const ul = document.createElement('ul');
      it.points.forEach((x) => { const li = document.createElement('li'); li.textContent = x; ul.append(li); });
      el.append(h, ul);
    }
    const row = document.createElement('div');
    row.className = 'kbtns';
    const mk = (cls, label, title, dir) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = cls;
      b.textContent = label;
      b.title = title;
      b.onclick = (e) => { e.stopPropagation(); dismiss(it.id, dir); };
      return b;
    };
    row.append(
      mk('kskip', 'Skip', 'Skip (drag left, ←)', 'left'),
      mk('kadd', '+ Add to map', 'Add to the map under “To think about”', 'up'),
      mk('kdone', '✓ Done', 'Thought through (drag right, →)', 'right'),
    );
    el.append(row);
    return el;
  }

  function renderCoach() {
    const deckEl = $('deck');
    $('coach').classList.toggle('busy', coachBusy);
    const deck = B.coach.deck;
    const seen = new Set();
    deck.forEach((it, i) => {
      let el = deckEls.get(it.id);
      if (!el) {
        el = buildCard(it);
        el.classList.add('enter');
        deckEl.append(el);
        deckEls.set(it.id, el);
        requestAnimationFrame(() => requestAnimationFrame(() => el.classList.remove('enter')));
      }
      seen.add(it.id);
      el.dataset.pos = String(Math.min(i, 3));
      el.style.zIndex = String(20 - Math.min(i, 19));
      el.inert = i > 0;
      el.style.height = '';
    });
    for (const [id, el] of deckEls) if (!seen.has(id)) { el.remove(); deckEls.delete(id); }
    // kartičky vzadu mají výšku té horní, aby pod ní vykukovaly rovnoměrně
    const top = deck[0] && deckEls.get(deck[0].id);
    const h = top ? top.offsetHeight : 0;
    deck.slice(1, 4).forEach((it) => { const el = deckEls.get(it.id); if (el) el.style.height = h + 'px'; });
    deckEl.style.height = top ? h + Math.min(deck.length - 1, 2) * 10 + 'px' : '0px';
    const empty = $('coachempty');
    empty.hidden = deck.length > 0;
    empty.textContent = coachBusy ? 'Thinking of what to ask you…'
      : B.nodes.length ? 'No cards left. New ones come as you keep talking, or click Refresh.'
      : 'Talk for a while and cards with new angles and questions for you show up here.';
    $('coachcount').textContent = deck.length ? plural(deck.length, 'card', 'cards') : '';
    $('deckhint').hidden = !deck.length;
  }

  function dismiss(id, dir) {
    const i = B.coach.deck.findIndex((x) => x.id === id);
    if (i < 0) return;
    const it = B.coach.deck[i];
    const el = deckEls.get(id);
    B.coach.deck.splice(i, 1);
    if (dir !== 'left') B.coach.done.push({ ...it, at: Date.now(), onBoard: dir === 'up' });
    if (dir === 'up') addToBoard(it);
    if (el) {
      deckEls.delete(id);
      el.inert = true;
      el.style.transform = '';
      el.classList.add('out-' + dir);
      setTimeout(() => el.remove(), 500);
    }
    save();
    renderCoach();
    if (B.coach.deck.length <= 1) scheduleCoach();
  }

  // Otázka jde do mapy jako modrý lísteček, jiný pohled jako kolečko s hesly pod větví „K zamyšlení“.
  function addToBoard(it) {
    pushHist();
    const fresh = Date.now(), ids = [];
    const add = (o) => { const n = { id: 'n' + B.nn++, type: 'idea', shape: 'circle', ord: B.seq++, own: true, fresh, ...o }; B.nodes.push(n); ids.push(n.id); return n; };
    // Větev ve stejném jazyce jako karta.
    const czech = CZECH.test(it.kind === 'q' ? it.text : `${it.lens} ${it.points.join(' ')}`);
    let hub = B.nodes.find((n) => n.parent === 'root' && (n.text === 'K zamyšlení' || n.text === 'To think about'));
    if (!hub) hub = add({ parent: 'root', type: 'topic', text: czech ? 'K zamyšlení' : 'To think about' });
    if (it.kind === 'q') add({ parent: hub.id, type: 'question', text: s(it.text, 200), shape: 'sticky', color: 'blue' });
    else {
      const p = add({ parent: hub.id, text: s(it.lens, 60) });
      it.points.forEach((x) => add({ parent: p.id, text: s(x, 90) }));
    }
    render();
    save();
    follow(ids);
    setTimeout(() => render(), 4100);
  }

  // tažení horní kartičky do stran
  let sw = null;
  $('deck').addEventListener('pointerdown', (e) => {
    const el = e.target.closest('.kcard');
    if (!el || el.dataset.pos !== '0' || e.target.closest('button')) return;
    sw = { el, id: el.dataset.id, x: e.clientX, dx: 0 };
    el.classList.add('dragging');
    try { el.setPointerCapture(e.pointerId); } catch {}
  });
  $('deck').addEventListener('pointermove', (e) => {
    if (!sw) return;
    sw.dx = e.clientX - sw.x;
    sw.el.style.transform = `translateX(${sw.dx}px) rotate(${sw.dx / 18}deg)`;
    sw.el.dataset.hint = sw.dx > 40 ? 'right' : sw.dx < -40 ? 'left' : '';
  });
  const endSwipe = () => {
    if (!sw) return;
    const { el, id, dx } = sw;
    sw = null;
    el.classList.remove('dragging');
    el.dataset.hint = '';
    if (Math.abs(dx) > 90) dismiss(id, dx > 0 ? 'right' : 'left');
    else el.style.transform = '';
  };
  $('deck').addEventListener('pointerup', endSwipe);
  $('deck').addEventListener('pointercancel', endSwipe);

  // ---------- mikrofon a živý přepis ----------

  let mic = null, micState = 'off', speaking = false, lastFinal = '';
  const live = new Map();

  function updateMeta() {
    const m = $('livemeta');
    const parts = [];
    if (!status.hasKey) parts.push('Add your OpenAI key first');
    else if (micState === 'off') parts.push('Microphone is off');
    else if (micState === 'connecting') parts.push('Connecting…');
    else if (micState === 'stopping') parts.push('Finishing the transcript…');
    else parts.push(speaking ? 'Speaking' : 'Listening');
    if (rebuilding) parts.push('building the map from the transcript…');
    else if (mapBusy) parts.push('drawing the map…');
    if (coachBusy) parts.push('finding questions…');
    m.textContent = parts.join(' · ');
    m.classList.toggle('speaking', micState === 'on' && speaking);
    const b = $('mic');
    b.classList.toggle('on', micState === 'on' || micState === 'stopping');
    b.classList.toggle('wait', micState === 'connecting');
    b.setAttribute('aria-label', micState === 'off' ? 'Turn on the microphone' : 'Turn off the microphone');
  }

  function renderLive() {
    const el = $('livenow');
    const now = [...live.values()].join(' ').trim();
    el.className = '';
    if (now) el.textContent = now.length > 180 ? '…' + now.slice(-180) : now;
    else if (lastFinal) { el.textContent = lastFinal; el.className = 'past'; }
    else { el.textContent = 'Turn on the microphone and think out loud.'; el.className = 'ph'; }
    // Prázdná mapa: první slova hned do středu, ať je odezva okamžitá. Název od modelu je pak nahradí.
    const g = B.title ? '' : ghostText(now);
    if (g !== ghost) { ghost = g; render(); }
  }

  function ghostText(now) {
    if (!now || B.nodes.length) return '';
    const w = now.split(/\s+/).filter(Boolean).slice(0, 5).join(' ').replace(/[.,!?;:]+$/, '');
    return w ? (w.length > 40 ? w.slice(0, 40) : w) + '…' : '';
  }

  function teardownAudio(m) {
    try { m.node?.disconnect(); m.src?.disconnect(); } catch {}
    m.stream?.getTracks().forEach((t) => t.stop());
    m.ctx?.close().catch(() => {});
    $('mic').style.setProperty('--lvl', 0);
  }

  async function startMic() {
    if (!status.hasKey) { openKey(); return; }
    if (mic) return;
    micState = 'connecting';
    updateMeta();
    const m = { pend: [] };
    mic = m;
    try {
      const ws = new WebSocket(`ws://${location.host}/ws`);
      ws.binaryType = 'arraybuffer';
      m.ws = ws;
      ws.onopen = () => { for (const b of m.pend) ws.send(b); m.pend = []; };
      ws.onmessage = (e) => { try { onWs(m, JSON.parse(e.data)); } catch {} };
      ws.onclose = () => {
        if (mic === m) { teardownAudio(m); mic = null; micState = 'off'; live.clear(); renderLive(); updateMeta(); }
      };
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true },
      });
      m.stream = stream;
      if (mic !== m) { teardownAudio(m); return; }
      let ctx;
      try { ctx = new AudioContext({ sampleRate: 24000 }); } catch { ctx = new AudioContext(); }
      m.ctx = ctx;
      await ctx.audioWorklet.addModule('/worklet.js');
      const src = ctx.createMediaStreamSource(stream);
      const nd = new AudioWorkletNode(ctx, 'pcm');
      nd.port.onmessage = (e) => {
        $('mic').style.setProperty('--lvl', clamp((e.data.level + 60) / 45, 0, 1).toFixed(2));
        if (ws.readyState === 1) ws.send(e.data.pcm);
        else if (ws.readyState === 0 && m.pend.length < 100) m.pend.push(e.data.pcm);
      };
      src.connect(nd);
      nd.connect(ctx.destination); // výstup je ticho; bez připojení by prohlížeč worklet nespouštěl
      Object.assign(m, { src, node: nd });
    } catch (e) {
      teardownAudio(m);
      try { m.ws?.close(); } catch {}
      if (mic === m) { mic = null; micState = 'off'; updateMeta(); }
      toast(e?.name === 'NotAllowedError'
        ? 'Microphone access is off. Allow it in System Settings → Privacy & Security → Microphone, then try again.'
        : "Couldn't turn on the microphone: " + (e?.message || e));
    }
  }

  function stopMic(reason) {
    const m = mic;
    if (!m || micState === 'stopping') return;
    micState = 'stopping';
    updateMeta();
    teardownAudio(m);
    try { m.ws?.send(JSON.stringify({ type: 'stop' })); } catch {}
    m.finish = () => {
      clearTimeout(m.timer);
      try { m.ws?.close(); } catch {}
      if (mic === m) { mic = null; micState = 'off'; live.clear(); renderLive(); updateMeta(); }
    };
    m.timer = setTimeout(m.finish, 8000); // pojistka: na přepis poslední věty čekáme nejdéle 8 s
    if (reason === 'idle') toast('Microphone turned off after 3 minutes of silence.');
  }

  function onWs(m, msg) {
    switch (msg.type) {
      case 'ready':
        if (mic === m && micState === 'connecting') micState = 'on';
        break;
      case 'vad':
        speaking = !!msg.speaking;
        break;
      case 'delta':
        live.set(msg.item, (live.get(msg.item) || '') + msg.text);
        renderLive();
        maybeDraft();
        break;
      case 'done': {
        live.delete(msg.item);
        const t = s(msg.text, 4000);
        if (t) { lastFinal = t; addTurn(t, msg.item); } else drafts.delete(msg.item);
        renderLive();
        if (micState === 'stopping' && !msg.pending) m.finish?.();
        break;
      }
      case 'turn_error': {
        // přepis věty selhal: co už je zakreslené z kousků, zůstane i v přepisu
        const t = s(live.get(msg.item) || '', 4000).trim();
        live.delete(msg.item);
        if (drafts.get(msg.item)?.sent && t) { lastFinal = t; addTurn(t, msg.item); } else drafts.delete(msg.item);
        renderLive();
        if (micState === 'stopping' && !msg.pending) m.finish?.();
        break;
      }
      case 'stopping':
        if (!msg.pending) m.finish?.();
        break;
      case 'error':
        toast('Transcription: ' + msg.message);
        if (msg.code === 'key') { status.hasKey = false; openKey(); stopMic(); }
        break;
      case 'closed':
        if (mic === m && micState !== 'stopping') {
          toast('OpenAI ended the transcription' + (msg.reason ? ': ' + msg.reason : '.'));
          stopMic();
        }
        break;
      case 'idle':
        stopMic('idle');
        break;
    }
    updateMeta();
  }

  function toggleMic() {
    if (micState === 'off') startMic();
    else stopMic();
  }

  // ---------- výběr, nástroje a úpravy ----------

  function select(x) {
    sel = x;
    if (!x) linking = null;
    stage.classList.toggle('linking', !!linking);
    $('palette').hidden = true;
    render();
  }

  function setTool(t) {
    tool = t;
    linking = null;
    stage.dataset.tool = t;
    stage.classList.remove('linking');
    document.querySelectorAll('#tools [data-tool]').forEach((b) => b.classList.toggle('on', b.dataset.tool === t));
  }

  function updateSelTool() {
    const t = $('seltool');
    if (!sel || drag?.moved) { t.hidden = true; return; }
    let px, py;
    if (sel.kind === 'node') {
      const g = G.get(sel.id);
      if (!g) { t.hidden = true; return; }
      const p = disp.get(sel.id) || g;
      px = p.x; py = p.y - g.h / 2;
    } else {
      const m = linkMid.get(sel.id);
      if (!m) { t.hidden = true; return; }
      px = m.x; py = m.y - 14;
    }
    t.hidden = false;
    t.querySelector('.forNode').hidden = sel.kind !== 'node';
    t.querySelector('.forLink').hidden = sel.kind !== 'link';
    const isRoot = sel.id === 'root';
    t.querySelector('.shapes').hidden = isRoot;
    $('del').hidden = isRoot;
    if (sel.kind === 'node') {
      const n = isRoot ? B.root : node(sel.id), g = G.get(sel.id);
      const sw = $('colorbtn').firstChild;
      sw.className = PALETTE[n?.color] ? '' : 'auto';
      sw.style.background = PALETTE[n?.color] ? PALETTE[n.color][0] : '';
      $('smaller').disabled = g.size <= 0;
      $('bigger').disabled = g.size >= 3;
      t.querySelectorAll('.shapes [data-shape]').forEach((b) => b.classList.toggle('on', b.dataset.shape === g.shape));
      $('linkbtn').textContent = linking ? 'Click the target…' : 'Connect';
      $('palette').querySelectorAll('.swatch').forEach((b) => b.classList.toggle('on', (b.dataset.color || null) === (PALETTE[n?.color] ? n.color : null)));
    }
    t.style.left = clamp(view.x + px * view.s, 230, innerWidth - 230) + 'px';
    t.style.top = Math.max(76, view.y + py * view.s - 16) + 'px';
  }

  function setProp(field, value) {
    if (!sel || sel.kind !== 'node') return;
    const n = sel.id === 'root' ? B.root : node(sel.id);
    if (!n || n[field] === value) return;
    pushHist();
    if (value == null) delete n[field]; else n[field] = value;
    render();
    save();
  }

  function deleteSel() {
    if (!sel) return;
    if (sel.kind === 'node') {
      if (sel.id === 'root') return;
      pushHist();
      const ids = subtree(sel.id);
      B.nodes = B.nodes.filter((n) => !ids.has(n.id));
      B.links = B.links.filter((l) => !ids.has(l.from) && !ids.has(l.to));
      if (ids.size > 1) toast(`Deleted the branch under it too (${plural(ids.size, 'item', 'items')}). ⌘Z undoes it.`);
    } else {
      pushHist();
      B.links = B.links.filter((l) => linkKey(l) !== sel.id);
    }
    select(null);
    save();
  }

  function createAt(shape, x, y) {
    if (editing) finishEdit(true);
    pushHist();
    const id = 'n' + B.nn++;
    B.nodes.push({ id, parent: null, type: 'idea', text: '', shape, x, y, ord: B.seq++, own: true });
    setTool('select');
    sel = { kind: 'node', id };
    render();
    startEdit(id, true);
  }

  function addChild(pid) {
    if (editing) finishEdit(true);
    if (pid !== 'root' && !node(pid)) return;
    pushHist();
    const id = 'n' + B.nn++;
    B.nodes.push({ id, parent: pid, type: 'idea', text: '', shape: 'circle', ord: B.seq++, own: true });
    sel = { kind: 'node', id };
    render();
    startEdit(id, true);
  }

  function makeLink(from, to) {
    if (!from || !to || from === to) return;
    const ex = B.links.find((l) => (l.from === from && l.to === to) || (l.from === to && l.to === from));
    if (ex) { select({ kind: 'link', id: linkKey(ex) }); return; }
    pushHist();
    const l = { from, to, kind: 'line', label: '' };
    B.links.push(l);
    linking = null;
    stage.classList.remove('linking');
    select({ kind: 'link', id: linkKey(l) });
    save();
  }

  function startEdit(id, isNew) {
    if (editing) finishEdit(true);
    const el = els.get(id);
    if (!el) return;
    const tx = el.firstChild;
    const raw = id === 'root' ? B.title : node(id)?.text || '';
    editing = { id, isNew: !!isNew, before: raw, text: raw };
    el.classList.add('editing');
    el.classList.remove('ph');
    tx.textContent = raw;
    try { tx.contentEditable = 'plaintext-only'; } catch {}
    if (tx.contentEditable !== 'plaintext-only') tx.contentEditable = 'true';
    tx.focus();
    const range = document.createRange();
    range.selectNodeContents(tx);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    tx.oninput = () => { if (editing?.id === id) { editing.text = tx.innerText; render(); } };
    tx.onkeydown = (e) => {
      e.stopPropagation();
      if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); finishEdit(true); }
      else if (e.key === 'Escape') { e.preventDefault(); finishEdit(false); }
      else if (e.key === 'Tab') {
        e.preventDefault();
        const cur = editing?.id;
        finishEdit(true);
        if (cur && (cur === 'root' || node(cur))) addChild(cur);
      }
    };
    tx.onblur = () => { if (editing?.id === id) finishEdit(true); };
    render();
  }

  function finishEdit(commit) {
    const ed = editing;
    if (!ed) return;
    editing = null;
    const el = els.get(ed.id), tx = el?.firstChild;
    if (tx) {
      tx.oninput = tx.onkeydown = tx.onblur = null;
      tx.contentEditable = 'false';
    }
    el?.classList.remove('editing');
    const text = clean(tx ? tx.innerText : ed.text);
    if (ed.id === 'root') {
      if (commit && text !== B.title) { pushHist(); B.title = text.replace(/\n/g, ' ').slice(0, 60); B.titleAuto = !text; }
    } else {
      const n = node(ed.id);
      if (n && ed.isNew && (!commit || !text)) {
        B.nodes = B.nodes.filter((x) => x.id !== n.id);
        hist.pop();
        if (sel?.id === n.id) sel = null;
      } else if (n && commit && text && text !== ed.before) {
        if (!ed.isNew) pushHist();
        n.text = text;
        n.own = true;
      }
    }
    getSelection()?.removeAllRanges();
    render();
    save();
  }

  function editLabel(key) {
    const lab = [...$('labels').children].find((e) => e.dataset.key === key);
    const l = B.links.find((x) => linkKey(x) === key);
    if (!lab || !l) return;
    lab.textContent = l.label ?? '';
    try { lab.contentEditable = 'plaintext-only'; } catch {}
    if (lab.contentEditable !== 'plaintext-only') lab.contentEditable = 'true';
    lab.focus();
    const range = document.createRange();
    range.selectNodeContents(lab);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    let done = false;
    const finish = (commit) => {
      if (done) return;
      done = true;
      lab.contentEditable = 'false';
      lab.onkeydown = lab.onblur = null;
      const t = s(lab.textContent, 40);
      if (commit && t !== (l.label ?? '')) { pushHist(); l.label = t; save(); }
      render();
    };
    lab.onkeydown = (e) => {
      e.stopPropagation();
      if (e.key === 'Enter') { e.preventDefault(); finish(true); }
      if (e.key === 'Escape') { e.preventDefault(); finish(false); }
    };
    lab.onblur = () => finish(true);
  }

  // ---------- myš a dotyk ----------

  const toWorld = (cx, cy) => ({ x: (cx - view.x) / view.s, y: (cy - view.y) / view.s });

  function hitNode(wx, wy, exclude) {
    for (const el of [...$('nodes').children].reverse()) {
      const id = el.dataset.id;
      if (exclude?.has(id)) continue;
      const g = G.get(id), p = disp.get(id) || g;
      if (!g) continue;
      const inside = g.shape === 'circle'
        ? Math.hypot(wx - p.x, wy - p.y) <= g.r
        : Math.abs(wx - p.x) <= g.w / 2 && Math.abs(wy - p.y) <= g.h / 2;
      if (inside) return id;
    }
    return null;
  }

  function setDrop(id) {
    if (id === dropId) return;
    els.get(dropId)?.classList.remove('drop');
    dropId = id;
    els.get(id)?.classList.add('drop');
  }

  stage.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 && e.button !== 1) return;
    const ndEl = e.target.closest('.nd'), lab = e.target.closest('.wl, .hit');
    if (ndEl?.classList.contains('editing') || lab?.isContentEditable) return;
    if (editing) finishEdit(true);
    const start = { x: e.clientX, y: e.clientY }, w = toWorld(e.clientX, e.clientY);
    if (e.button === 0 && ['sticky', 'text', 'circle', 'rect'].includes(tool)) {
      e.preventDefault();
      createAt(tool, w.x, w.y);
      return;
    }
    if (e.button === 0 && linking && ndEl) { makeLink(linking, ndEl.dataset.id); return; }
    if (e.button === 0 && tool === 'line' && ndEl) {
      drag = { type: 'wire', from: ndEl.dataset.id, start, moved: false };
    } else if (e.button === 0 && lab) {
      select({ kind: 'link', id: lab.dataset.key });
      return;
    } else if (e.button === 0 && ndEl) {
      const id = ndEl.dataset.id;
      drag = { type: 'node', id, start, moved: false, ids: subtree(id), from: new Map() };
      for (const k of drag.ids) drag.from.set(k, { ...(disp.get(k) || G.get(k)) });
    } else {
      drag = { type: 'pan', start, vx: view.x, vy: view.y, moved: false };
    }
    try { stage.setPointerCapture(e.pointerId); } catch {}
  });

  stage.addEventListener('pointermove', (e) => {
    if (!drag) return;
    const dx = e.clientX - drag.start.x, dy = e.clientY - drag.start.y;
    if (!drag.moved && Math.hypot(dx, dy) < 4) return;
    if (!drag.moved) {
      drag.moved = true;
      if (drag.type === 'pan') stage.classList.add('panning');
      if (drag.type === 'node') { dragIds = drag.ids; for (const k of drag.ids) els.get(k)?.classList.add('dragging'); }
      $('seltool').hidden = true;
    }
    const w = toWorld(e.clientX, e.clientY);
    if (drag.type === 'pan') {
      view.x = drag.vx + dx; view.y = drag.vy + dy;
      userMovedAt = Date.now();
      applyView();
    } else if (drag.type === 'node') {
      for (const k of drag.ids) {
        const f = drag.from.get(k);
        if (!f) continue;
        const p = { x: f.x + dx / view.s, y: f.y + dy / view.s };
        disp.set(k, p);
        put(k, p);
      }
      drawEdges();
      setDrop(drag.id === 'root' ? null : hitNode(w.x, w.y, drag.ids));
    } else if (drag.type === 'wire') {
      const g = G.get(drag.from), p = disp.get(drag.from) || g;
      const a = rim(g, p, w);
      $('ghost').setAttribute('d', `M${a.x},${a.y} L${w.x},${w.y}`);
      setDrop(hitNode(w.x, w.y, new Set([drag.from])));
    }
  });

  function endDrag(e) {
    if (!drag) return;
    const d = drag;
    drag = null;
    stage.classList.remove('panning');
    const target = dropId;
    setDrop(null);
    if (dragIds) { for (const k of dragIds) els.get(k)?.classList.remove('dragging'); dragIds = null; }
    if (d.type === 'wire') {
      $('ghost').setAttribute('d', '');
      if (!d.moved) { linking = d.from; stage.classList.add('linking'); sel = { kind: 'node', id: d.from }; render(); return; }
      if (target) makeLink(d.from, target);
      return;
    }
    if (d.type === 'node' && d.moved) {
      pushHist();
      const wx = (e.clientX - d.start.x) / view.s, wy = (e.clientY - d.start.y) / view.s;
      if (d.id === 'root') {
        B.root.dx = (B.root.dx || 0) + wx;
        B.root.dy = (B.root.dy || 0) + wy;
      } else {
        const n = node(d.id);
        if (n && target) {
          // puštěno na jiné kolečko: přepojí se pod něj (na vlastního rodiče = zpět na automatické místo)
          if (target !== n.parent) { n.parent = target; n.ord = B.seq++; delete n.x; delete n.y; }
          n.dx = 0; n.dy = 0;
        } else if (n && n.parent === null) {
          n.x = (n.x || 0) + wx; n.y = (n.y || 0) + wy;
        } else if (n) {
          n.dx = (n.dx || 0) + wx; n.dy = (n.dy || 0) + wy;
        }
      }
      sel = { kind: 'node', id: d.id };
      render();
      save();
    } else if (!d.moved) {
      if (d.type === 'node') select({ kind: 'node', id: d.id });
      else select(null);
    } else updateSelTool();
  }
  stage.addEventListener('pointerup', endDrag);
  stage.addEventListener('pointercancel', endDrag);

  stage.addEventListener('dblclick', (e) => {
    const ndEl = e.target.closest('.nd'), lab = e.target.closest('.wl, .hit');
    if (ndEl) { sel = { kind: 'node', id: ndEl.dataset.id }; startEdit(ndEl.dataset.id); return; }
    if (lab) { sel = { kind: 'link', id: lab.dataset.key }; render(); editLabel(lab.dataset.key); return; }
    const p = toWorld(e.clientX, e.clientY);
    createAt('circle', p.x, p.y);
  });

  stage.addEventListener('wheel', (e) => {
    e.preventDefault();
    userMovedAt = Date.now();
    if (e.ctrlKey || e.metaKey) zoomAt(e.clientX, e.clientY, view.s * Math.exp(-e.deltaY * 0.01));
    else { view.x -= e.deltaX; view.y -= e.deltaY; applyView(); }
  }, { passive: false });

  // ---------- tlačítka a klávesy ----------

  document.querySelectorAll('#tools [data-tool]').forEach((b) => { b.onclick = () => setTool(b.dataset.tool); });
  setTool('select');

  for (const k of [...Object.keys(PALETTE), '']) {
    const b = document.createElement('button');
    b.type = 'button';
    b.className = 'swatch';
    b.dataset.color = k;
    b.title = k ? COLOR_NAMES[k] : 'Original color';
    b.setAttribute('aria-label', b.title);
    const sp = document.createElement('span');
    if (k) sp.style.background = PALETTE[k][0]; else sp.className = 'auto';
    b.append(sp);
    b.onclick = () => { setProp('color', k || null); $('palette').hidden = true; };
    $('palette').append(b);
  }
  $('colorbtn').onclick = () => { $('palette').hidden = !$('palette').hidden; updateSelTool(); };
  const resize = (d) => {
    const g = sel?.kind === 'node' && G.get(sel.id);
    if (g) setProp('size', clamp(g.size + d, 0, 3));
  };
  $('smaller').onclick = () => resize(-1);
  $('bigger').onclick = () => resize(1);
  document.querySelectorAll('#seltool [data-shape]').forEach((b) => { b.onclick = () => setProp('shape', b.dataset.shape); });
  $('addchild').onclick = () => { if (sel?.kind === 'node') addChild(sel.id); };
  $('linkbtn').onclick = () => {
    if (sel?.kind !== 'node') return;
    linking = linking ? null : sel.id;
    stage.classList.toggle('linking', !!linking);
    updateSelTool();
  };
  $('del').onclick = deleteSel;
  $('flip').onclick = () => {
    const l = B.links.find((x) => linkKey(x) === sel?.id);
    if (!l) return;
    pushHist();
    [l.from, l.to] = [l.to, l.from];
    select({ kind: 'link', id: linkKey(l) });
    save();
  };
  $('relabel').onclick = () => { if (sel?.kind === 'link') editLabel(sel.id); };

  $('mic').onclick = toggleMic;
  $('undo').onclick = undo;
  $('tidy').onclick = () => {
    if (!B.nodes.some((n) => n.dx || n.dy)) { userMovedAt = 0; fit(); return; }
    pushHist();
    for (const n of B.nodes) { delete n.dx; delete n.dy; }
    render();
    save();
    userMovedAt = 0;
    setTimeout(() => fit(), 470);
  };
  $('zin').onclick = () => { userMovedAt = Date.now(); zoomAt(innerWidth / 2, innerHeight / 2, view.s * 1.25); };
  $('zout').onclick = () => { userMovedAt = Date.now(); zoomAt(innerWidth / 2, innerHeight / 2, view.s / 1.25); };
  $('zoom').onclick = () => { userMovedAt = 0; fit(); };

  const title = $('title');
  title.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); title.blur(); } e.stopPropagation(); };
  title.onblur = () => {
    const t = s(title.textContent, 60);
    if (t !== B.title) { pushHist(); B.title = t; B.titleAuto = !t; save(); render(); }
  };

  $('coachnew').onclick = () => scheduleCoach(true);
  $('coachfold').onclick = () => {
    const c = $('coach');
    c.classList.toggle('folded');
    $('coachfold').textContent = c.classList.contains('folded') ? '+' : '–';
    $('coachfold').setAttribute('aria-label', c.classList.contains('folded') ? 'Expand the panel' : 'Collapse the panel');
  };

  // h = úroveň nadpisů: '##' pro samotnou mapu, '###' uvnitř exportu
  function boardMd(h = '##') {
    const out = [];
    const kidsOf = (pid) => B.nodes.filter((n) => n.parent === pid && n.text).sort((a, b) => (a.ord || 0) - (b.ord || 0));
    const mark = (n) => ({ question: ' *(question)*', risk: ' *(risk)*', task: ' *(task)*' })[n.type] || '';
    const one = (t) => t.replace(/\n+/g, ' ');
    const walk = (pid, d) => {
      for (const n of kidsOf(pid)) { out.push(`${'  '.repeat(d)}- ${one(n.text)}${mark(n)}`); walk(n.id, d + 1); }
    };
    if (B.title || kidsOf('root').length) {
      out.push(`${h} Mind map`, '', `- **${B.title || 'Main topic'}**`);
      walk('root', 1);
      out.push('');
    }
    const free = kidsOf(null);
    if (free.length) {
      out.push(`${h} Other notes`, '');
      for (const n of free) { out.push(`- ${one(n.text)}${mark(n)}`); walk(n.id, 1); }
      out.push('');
    }
    const named = (id) => one(id === 'root' ? B.title || 'Main topic' : node(id)?.text || '?');
    if (B.links.length) {
      out.push(`${h} Connections`, '');
      for (const l of B.links) {
        const lab = l.label ?? KINDS[l.kind];
        out.push(`- ${named(l.from)} → ${lab ? `*${lab}* → ` : ''}${named(l.to)}`);
      }
      out.push('');
    }
    return out;
  }

  function coachMd() {
    const fmt = (it) => (it.kind === 'q' ? `- ${it.text}` : `- **${it.lens}:** ${it.points.join('; ')}`);
    const out = [];
    if (B.coach.done.length) out.push('**Thought through:**', '', ...B.coach.done.map(fmt), '');
    if (B.coach.deck.length) out.push('**Still to think about:**', '', ...B.coach.deck.map(fmt), '');
    return out;
  }

  function markdown() {
    const out = [`# ${B.title || 'Brainstorm'}`, '', ...boardMd('##')];
    const c = coachMd();
    if (c.length) out.push('## To think about', '', ...c);
    return out.join('\n');
  }

  const hhmm = (t) => new Date(t).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' });

  function exportMarkdown(sum) {
    const first = B.turns[0]?.t, last = B.turns.at(-1)?.t;
    const day = new Date(first || Date.now()).toLocaleDateString('en-GB', { day: 'numeric', month: 'long', year: 'numeric' });
    const span = first ? `${hhmm(first)}–${hhmm(last)}` : '';
    const ideas = B.nodes.filter((n) => n.text).length;
    const out = [
      `# ${B.title || 'Brainstorm'}`, '',
      [day, span, plural(B.turns.length, 'utterance', 'utterances'), plural(ideas, 'idea', 'ideas'),
        B.links.length ? plural(B.links.length, 'connection', 'connections') : ''].filter(Boolean).join(' · '), '',
    ];
    const list = (heading, items, prefix = '- ') => {
      const a = arr(items).map((x) => s(x, 1000)).filter(Boolean);
      if (a.length) out.push(`### ${heading}`, ...a.map((x) => prefix + x), '');
    };
    out.push('## Summary', '');
    if (sum?.summary) {
      out.push(s(sum.summary, 4000), '');
      list('Key points', sum.key_points);
      list('Decisions', sum.decisions);
      list('Open questions', sum.open_questions);
      list('Next steps', sum.next_steps, '- [ ] ');
      list('Risks', sum.risks);
    } else out.push("*Couldn't create the summary.*", '');
    out.push('## Map', '', ...boardMd('###'));
    const c = coachMd();
    if (c.length) out.push('## Perspectives and questions', '', ...c, '');
    out.push('## Full transcript', '');
    if (B.turns.length) B.turns.forEach((t) => out.push(`**${hhmm(t.t)}** ${t.text}`, ''));
    else out.push('*The transcript is empty.*', '');
    return out.join('\n');
  }

  async function exportMd() {
    const btn = $('export');
    btn.disabled = true;
    btn.textContent = 'Writing summary…';
    let sum = null;
    try {
      if (B.turns.length || B.nodes.length) {
        try {
          sum = await api('/api/summary', { board: compact(), transcript: B.turns.map((t) => `[${hhmm(t.t)}] ${t.text}`) });
        } catch (e) { toast('The summary failed (' + e.message + '), exporting without it.'); }
      }
      const d = new Date(B.turns[0]?.t || Date.now());
      const ymd = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
      const name = `${ymd} ${B.title || 'Brainstorm'}.md`.replace(/[\/\\:*?"<>|]/g, '-');
      const url = URL.createObjectURL(new Blob([exportMarkdown(sum)], { type: 'text/markdown;charset=utf-8' }));
      const a = document.createElement('a');
      a.href = url;
      a.download = name;
      document.body.append(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 10000);
      if (sum) toast('Exported: ' + name);
    } finally {
      btn.disabled = false;
      btn.textContent = 'Export .md';
    }
  }
  $('export').onclick = exportMd;

  async function copyText(text, ok) {
    try { await navigator.clipboard.writeText(text); toast(ok); } catch { toast("Copying wasn't allowed."); }
  }
  $('copy').onclick = () => copyText(markdown(), 'Map copied as text.');

  function renderTurns() {
    const ol = $('turns');
    ol.replaceChildren(...B.turns.map((t) => {
      const li = document.createElement('li');
      const time = document.createElement('time');
      time.textContent = hhmm(t.t);
      li.append(time, document.createTextNode(t.text));
      return li;
    }));
    ol.scrollTop = ol.scrollHeight;
  }
  $('transcriptbtn').onclick = () => { $('drawer').hidden = !$('drawer').hidden; renderTurns(); };
  $('closetr').onclick = () => { $('drawer').hidden = true; };
  $('copytr').onclick = () => copyText(B.turns.map((t) => t.text).join('\n'), 'Transcript copied.');

  async function openBoards() {
    const menu = $('boardsmenu');
    menu.hidden = !menu.hidden;
    if (menu.hidden) return;
    const ul = $('archive');
    ul.replaceChildren();
    try {
      for (const b of await api('/api/archive', undefined, 'GET')) {
        const li = document.createElement('li');
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.textContent = b.title || 'Untitled';
        const d = document.createElement('span');
        d.className = 'd';
        d.textContent = `${b.savedAt ? new Date(b.savedAt).toLocaleString('en-GB', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) : ''} · ${plural(b.nodes ?? b.cards ?? 0, 'idea', 'ideas')}`;
        btn.append(d);
        btn.onclick = async () => {
          await flushSave();
          await api('/api/open', { name: b.name });
          menu.hidden = true;
          await openData(await api('/api/board', undefined, 'GET'));
        };
        li.append(btn);
        ul.append(li);
      }
    } catch (e) { toast("Couldn't load the history: " + e.message); }
  }
  $('boards').onclick = openBoards;

  // Pozadí: bílé, černé, nebo podle systému. Volba je jen v tomhle prohlížeči (localStorage).
  const BG_KEY = 'brainstorm-bg';
  function applyBg(v) {
    if (v === 'white' || v === 'black') document.documentElement.dataset.bg = v;
    else { delete document.documentElement.dataset.bg; v = 'auto'; }
    document.querySelectorAll('#bgmenu [data-bg]').forEach((b) => b.setAttribute('aria-checked', String(b.dataset.bg === v)));
    return v;
  }
  try { applyBg(localStorage.getItem(BG_KEY)); } catch { applyBg('auto'); }
  $('bg').onclick = () => { $('bgmenu').hidden = !$('bgmenu').hidden; };
  document.querySelectorAll('#bgmenu [data-bg]').forEach((b) => {
    b.onclick = () => {
      const v = applyBg(b.dataset.bg);
      try { localStorage.setItem(BG_KEY, v); } catch {}
      $('bgmenu').hidden = true;
    };
  });
  async function newBoard() {
    await flushSave();
    try { await api('/api/new', {}); } catch {}
    load(blank());
    lastFinal = '';
    renderLive();
    save();
    $('boardsmenu').hidden = true;
  }
  $('newboard').onclick = newBoard;
  // Okno v NotchOverlay: „Nový brainstorming“ a uložení před zavřením okna.
  window.brainstormNew = newBoard;
  window.brainstormFlush = flushSave;
  $('rebuild').onclick = () => { $('boardsmenu').hidden = true; rebuild(false); };

  function openKey() { $('keymodal').hidden = false; $('key').focus(); }
  $('keyform').onsubmit = async (e) => {
    e.preventDefault();
    $('keyerr').textContent = '';
    try {
      await api('/api/key', { key: $('key').value });
      status.hasKey = true;
      $('key').value = '';
      $('keymodal').hidden = true;
      updateMeta();
      toast('Key saved. You can start talking.');
    } catch (err) { $('keyerr').textContent = err.message; }
  };

  const TOOL_KEYS = { v: 'select', n: 'sticky', t: 'text', o: 'circle', r: 'rect', l: 'line' };
  document.addEventListener('keydown', (e) => {
    if (editingNow()) return;
    const k = e.key.toLowerCase(), mod = e.metaKey || e.ctrlKey || e.altKey;
    if (e.key === 'Escape') {
      $('boardsmenu').hidden = true;
      $('bgmenu').hidden = true;
      $('palette').hidden = true;
      if (linking) { linking = null; stage.classList.remove('linking'); updateSelTool(); return; }
      if (tool !== 'select') { setTool('select'); return; }
      select(null);
      return;
    }
    if ((e.metaKey || e.ctrlKey) && k === 'z') { e.preventDefault(); undo(); return; }
    if (e.key === '0' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); userMovedAt = 0; fit(); return; }
    if ((e.key === 'Delete' || e.key === 'Backspace') && sel) { e.preventDefault(); deleteSel(); return; }
    if (e.key === 'Tab' && sel?.kind === 'node') { e.preventDefault(); addChild(sel.id); return; }
    if (e.key === 'Enter' && sel?.kind === 'node') { e.preventDefault(); startEdit(sel.id); return; }
    if (e.key === 'Enter' && sel?.kind === 'link') { e.preventDefault(); editLabel(sel.id); return; }
    if (!mod && k === 'm') { toggleMic(); return; }
    if (!mod && TOOL_KEYS[k]) { setTool(TOOL_KEYS[k]); return; }
    if ((e.key === 'ArrowRight' || e.key === 'ArrowLeft') && !sel && B.coach.deck[0]) {
      dismiss(B.coach.deck[0].id, e.key === 'ArrowRight' ? 'right' : 'left');
    }
  });
  addEventListener('resize', updateSelTool);
  addEventListener('pagehide', () => {
    try {
      fetch('/api/board', { method: 'PUT', keepalive: true, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(B) });
    } catch {}
  });
  document.addEventListener('click', (e) => {
    if (!e.target.closest('#boardsmenu, #boards')) $('boardsmenu').hidden = true;
    if (!e.target.closest('#bgmenu, #bg')) $('bgmenu').hidden = true;
  });
  // písmo se načítá z webu: po načtení přeměřit texty
  document.fonts?.ready.then(() => render(true));

  // ---------- start ----------

  (async () => {
    try { status = await api('/api/status', undefined, 'GET'); } catch {}
    let data = null;
    try { data = await api('/api/board', undefined, 'GET'); } catch {}
    if (!data || !data.v) { try { data = JSON.parse(localStorage.getItem(STORE) || 'null'); } catch {} }
    await openData(data);
    // ?new=1: okno otevřené jako nový brainstorming, předchozí plocha jde do historie.
    if (new URLSearchParams(location.search).has('new')) {
      history.replaceState(null, '', '/');
      if (B.nodes.length || B.turns.length) await newBoard();
    }
    renderLive();
    updateMeta();
    if (!status.hasKey) openKey();
  })();
}
