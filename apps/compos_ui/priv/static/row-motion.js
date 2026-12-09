// The motion of list rows. Every list row carries a record-id: the
// identity of the thing it shows (a chat, a buffer, a file). A render that
// changes the order of a window's rows slides each row from where it was
// to where it is, so the user sees what went where. A row that only
// scrolls, or a list that only grew or shrank around rows that kept their
// order, does not move: the order of the rows both renders show is the
// signal, not their positions.
//
// It reads --chrome-motion-list, the 'chrome face's motion-list attribute
// (list-motion-duration); 0 is off, and so is the system's reduced motion.
(() => {
  const EASE = 'cubic-bezier(.2,.7,.2,1)';
  // a window with more rows than this is measured not at all
  const MAX_ROWS = 400;
  const SCROLL_SEL = '[data-block-list], .blocks-scroll, .ag-scroll, .buf';
  let snap = null;
  let anims = [];

  function duration() {
    if (window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches) return 0;
    const v = getComputedStyle(document.documentElement).getPropertyValue('--chrome-motion-list').trim();
    const n = parseFloat(v);
    if (!(n > 0)) return 0;
    return v.endsWith('ms') ? n : n * 1000;
  }

  // the boxes that draw a row: the row itself, or the lines of a text-view
  // row, whose wrapper is display: contents and has no box of its own
  function boxes(el) {
    if (getComputedStyle(el).display !== 'contents') return [el];
    return [...el.children].flatMap(boxes);
  }

  // the rows of each window, in document order: window -> [[key, el], ...].
  // Only attributes are read, so an ordinary render pays no layout here.
  function rowsOf() {
    const out = new Map();
    document.querySelectorAll('c-window.window').forEach((w) => {
      if (w.closest('.strip-ghost, .motion-ghost')) return;
      const rows = w.querySelectorAll('[record-id]');
      if (rows.length < 2 || rows.length > MAX_ROWS) return;
      const list = [];
      const seen = new Set();
      rows.forEach((r) => {
        const key = r.getAttribute('record-id');
        if (!key || seen.has(key)) return;
        seen.add(key);
        list.push([key, r]);
      });
      if (list.length > 1) out.set(w, list);
    });
    return out;
  }

  // a row's top inside its scroller's content, so a scroll moves no row
  function topOf(el, w) {
    const b = boxes(el)[0];
    if (!b) return null;
    const s = el.closest(SCROLL_SEL) || w;
    return b.getBoundingClientRect().top - s.getBoundingClientRect().top + s.scrollTop;
  }

  function finish() {
    anims.forEach((a) => a.cancel());
    anims = [];
  }

  // the keys both renders show, in each render's order: the same order
  // means nothing was reordered
  function reordered(before, after) {
    const had = new Set(before.map((r) => r[0]));
    const has = new Set(after.map((r) => r[0]));
    const a = before.filter((r) => has.has(r[0])).map((r) => r[0]);
    const b = after.filter((r) => had.has(r[0])).map((r) => r[0]);
    return a.some((k, i) => k !== b[i]);
  }

  function play(el, frames, ms) {
    window.rowMotion.played++;
    boxes(el).forEach((b) => {
      const a = b.animate(frames, { duration: ms, easing: EASE });
      a.onfinish = () => { anims = anims.filter((x) => x !== a); };
      anims.push(a);
    });
  }

  window.rowMotion = {
    // rows slid or faded in since load: a test reads it
    played: 0,
    // the first element of a patch, before anything in it is written
    before() {
      if (snap !== null) return;
      if (duration() === 0) { snap = false; return; }
      snap = rowsOf();
    },
    // A list's rows keep their places: the row at index I drew where the
    // row now at index I draws, so a moved row came from the place of its
    // old index. Rows of one height make that exact; a list of mixed
    // heights comes near enough for a slide.
    after() {
      const before = snap;
      snap = null;
      if (!before || before.size === 0) return;
      const ms = duration();
      const now = rowsOf();
      let first = true;
      now.forEach((rows, w) => {
        const old = before.get(w);
        if (!old || !reordered(old, rows)) return;
        // a slide still running would shift every box we measure
        if (first) { finish(); first = false; }
        const tops = rows.map((r) => topOf(r[1], w));
        const index = new Map(old.map((r, i) => [r[0], i]));
        const limit = w.clientHeight || 600;
        rows.forEach(([key, el], i) => {
          if (!index.has(key)) {
            play(el, [{ opacity: 0 }, { opacity: 1 }], ms);
            return;
          }
          const from = tops[Math.min(index.get(key), tops.length - 1)];
          if (from == null || tops[i] == null) return;
          let dy = from - tops[i];
          if (Math.abs(dy) < 1) return;
          // a row from far away comes in from the edge, not across the list
          dy = Math.max(-limit, Math.min(limit, dy));
          play(el, [{ transform: `translateY(${dy}px)` }, { transform: 'translateY(0)' }], ms);
        });
      });
    }
  };
})();
