// The Keys hook's viewport: the rows and columns each window shows, and the wrap maps.
// Keys.mounted calls this with the hook as `this` and the hook's abort
// signal, so every listener here goes when the hook does.
window.composKeys = window.composKeys || {};
window.composKeys.viewport = function (signal) {
  // viewport geometry: overall estimate for split math, plus
  // exact per-window rows (line height varies per buffer)
  // lineHeight is a row as a rect reports it, for the wheel,
  // whose deltaY arrives in that same space; rowPx is the same
  // row in layout px, for anything divided into a clientHeight
  // or added to a scrollTop. Under CSS zoom the two differ.
  this.lineHeight = 22;
  this.rowPx = 22;
  this.lastWinRows = "";
  this.lastWinCols = "";
  this.sendViewport = () => {
    const m = this.rowMetrics(document.querySelector(".line"));
    if (m) { this.lineHeight = m.visual; this.rowPx = m.layout; }
    // a frame of chat windows has no line grid to probe: carry
    // the default row into layout px anyway, or a zoomed-out
    // frame reports every row twice
    else this.rowPx = this.lineHeight / this.zoomRatio();
    const area = document.querySelector(".windows");
    if (area) this.pushEvent("viewport", { rows: Math.max(5, Math.floor(this.textHeight(area) / this.rowPx)) });
    this.sendWinRows();
    if (window.composRemeasure) window.composRemeasure();
  };
  // The wrap map. The browser is the only party that knows
  // where proportional text wraps, so it measures where each
  // visual row begins and reports the source byte offsets, per
  // window, tagged with the buffer version the page shows.
  // What a key means on those rows is Scheme's decision. The
  // measure runs after paint, never on the key path, and is
  // sent only when it changed, like win_rows.
  this.lastWrapMaps = "";
  // the text nodes that are the source's own bytes. The cursor
  // placeholder and the completion popup are chrome.
  const sourceTextNodes = (root, doc) => {
    const out = [];
    const walker = doc.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let t;
    while ((t = walker.nextNode())) {
      const parent = t.parentElement;
      if (parent && parent.closest(".cap-pop")) continue;
      if (parent && parent.classList.contains("cursor") &&
          t.textContent === "\u00a0") continue;
      out.push(t);
    }
    return out;
  };
  // The UTF-16 indices at which a new row begins inside NODES,
  // and the top of the last row. PREVTOP is the row the text
  // before these nodes ended on, or null for a fresh block.
  // Every probe is a one-character range: a collapsed range at
  // a wrap boundary measures zero height and reports the NEXT
  // row. Rows are monotonic in the index, so each row start is
  // found by a binary search rather than a probe per character.
  const rowBreaks = (doc, nodes, prevTop) => {
    const spans = [];
    let total = 0;
    for (const n of nodes) {
      spans.push({ n, at: total });
      total += n.textContent.length;
    }
    const locate = (i) => {
      let lo = 0, hi = spans.length - 1;
      while (lo < hi) {
        const mid = (lo + hi + 1) >> 1;
        if (spans[mid].at <= i) lo = mid; else hi = mid - 1;
      }
      return spans[lo];
    };
    const rectAt = (i) => {
      const sp = locate(i);
      const len = sp.n.textContent.length;
      const r = doc.createRange();
      r.setStart(sp.n, i - sp.at);
      r.setEnd(sp.n, Math.min(len, i - sp.at + 1));
      const rects = r.getClientRects();
      return rects.length ? rects[0] : null;
    };
    const starts = [];
    let top = prevTop;
    let i = 0;
    while (i < total) {
      const rect = rectAt(i);
      // collapsed whitespace draws no box: it belongs to the
      // row before it. A space hanging at a wrap, when it
      // begins a text node, reports a zero-width box on the
      // row BELOW; it is the same space, and it is not where
      // the reader sees that row begin.
      if (!rect || rect.width === 0) { i++; continue; }
      const tol = Math.max(2, rect.height * 0.5);
      if (top === null || rect.top > top + tol) starts.push(i);
      top = rect.top;
      // the last index still on this row
      let lo = i, hi = total - 1;
      while (lo < hi) {
        const mid = (lo + hi + 1) >> 1;
        const m = rectAt(mid);
        if (!m || m.top <= top + tol) lo = mid; else hi = mid - 1;
      }
      i = lo + 1;
    }
    return { starts, top };
  };
  const byteAt = (text, i) => utf8.encode(text.slice(0, i)).length;
  // Measure wrapped row starts on a line that holds [data-len] islands
  // (chrome badges, embeds) without losing byte offsets.
  const rowBreaksWithIslands = (doc, content, start) => {
    const starts = [];
    let bytes = 0;
    let top = null;
    const walker = doc.createTreeWalker(content, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    let n;
    while ((n = walker.nextNode())) {
      if (n.nodeType === 1) {
        if (n.dataset && n.dataset.len !== undefined) {
          const len = parseInt(n.dataset.len, 10) || 0;
          const r = n.getBoundingClientRect();
          if (len > 0 && r && r.width > 0 && r.height > 0) {
            const tol = Math.max(2, r.height * 0.5);
            if (top === null || r.top > top + tol) starts.push(start + bytes);
            top = r.top;
          }
          bytes += len;
        }
        continue;
      }
      const p = n.parentElement;
      if (!p || p.closest(".cap-pop") || p.closest("[data-len]") || p.closest("[data-probe]")) continue;
      if (p.classList.contains("cursor") && n.textContent === "\u00a0") continue;
      const text = n.textContent;
      if (!text.length) continue;
      const br = rowBreaks(doc, [n], top);
      for (const i of br.starts) starts.push(start + bytes + byteAt(text, i));
      top = br.top;
      bytes += utf8.encode(text).length;
    }
    if (!starts.length) starts.push(start);
    return starts;
  };
  // one screen of margin above and below what is visible: a
  // move at the edge still has rows to land on, and the scroll
  // that follows brings a fresh measure
  const firstFrom = (els, lo) => {
    let a = 0, b = els.length - 1;
    while (a < b) {
      const m = (a + b) >> 1;
      if (els[m].getBoundingClientRect().bottom < lo) a = m + 1; else b = m;
    }
    return a;
  };
  // a line window: each .line names its start byte, and the
  // rows inside it are where its own text wraps
  const measureRaw = (buf) => {
    const rows = [];
    const lines = buf.querySelectorAll(":scope > .line, :scope > .semantic-record > .line");
    if (!lines.length) return rows;
    const box = buf.getBoundingClientRect();
    const lo = box.top - box.height, hi = box.bottom + box.height;
    for (let k = firstFrom(lines, lo); k < lines.length; k++) {
      const ln = lines[k];
      if (ln.getBoundingClientRect().top > hi) break;
      const start = parseInt(ln.dataset.s, 10);
      if (!Number.isFinite(start)) continue;
      const content = (ln.matches(".line-content") ? ln : ln.querySelector(".line-content"));
      if (!content) continue;
      if (content.querySelector("[data-len]")) {
        for (const off of rowBreaksWithIslands(document, content, start)) rows.push(off);
        continue;
      }
      const nodes = sourceTextNodes(content, document);
      const text = nodes.map((n) => n.textContent).join("");
      if (!text.length) { rows.push(start); continue; }
      for (const i of rowBreaks(document, nodes, null).starts) {
        rows.push(start + byteAt(text, i));
      }
    }
    return rows;
  };
  // a rendered page: the rows are runs of drawn text, each
  // naming the source byte it began at. A run continues the
  // row of the run before it unless the browser moved it down.
  const measurePreview = (frame) => {
    const rows = [];
    let d;
    try { d = frame.contentDocument; } catch (_) { return null; }
    if (!d || !d.body) return null;
    const runs = d.querySelectorAll("span.s[data-s]");
    if (!runs.length) return rows;
    const h = frame.clientHeight;
    const lo = -h, hi = 2 * h;
    let top = null;
    for (let k = firstFrom(runs, lo); k < runs.length; k++) {
      const run = runs[k];
      if (run.getBoundingClientRect().top > hi) break;
      const at = parseInt(run.dataset.s, 10);
      if (!Number.isFinite(at)) continue;
      const nodes = sourceTextNodes(run, d);
      const text = nodes.map((n) => n.textContent).join("");
      if (!text.length) continue;
      const br = rowBreaks(d, nodes, top);
      for (const i of br.starts) rows.push(at + byteAt(text, i));
      top = br.top;
    }
    return rows;
  };
  this.sendWrapMaps = () => {
    // a paint can move a wrap under a caret that did not
    // move: settle it again before the rows are read
    document.querySelectorAll("iframe[data-rm='markdown']").forEach((f) => {
      try { if (f.contentDocument) settleCaret(f.contentDocument); } catch (_) {}
    });
    const maps = {};
    document.querySelectorAll(".window[data-win-id]").forEach((win) => {
      // a preview window keeps its buffer element in the page
      // while the iframe draws: the iframe is what the reader
      // sees, so it is the one to measure
      const frame = win.querySelector(
        "iframe[data-rm='markdown'][data-visual-lines='true']");
      const buf = win.querySelector(".buf[data-visual-lines='true']");
      const el = frame || buf;
      if (!el) return;
      const v = parseInt(el.dataset.v, 10);
      if (!Number.isFinite(v)) return;
      const rows = frame ? measurePreview(frame) : measureRaw(buf);
      if (!rows) return;
      maps[win.dataset.winId] = { v, r: rows };
    });
    const key = JSON.stringify(maps);
    if (key !== this.lastWrapMaps) {
      this.lastWrapMaps = key;
      this.pushEvent("wrap_map", { maps });
    }
  };
  // the preview hook scrolls and reloads its own document, so
  // it asks for a measure through this one door
  window.composRemeasure = () => {
    clearTimeout(this._wmt);
    this._wmt = setTimeout(() => Telem.time("wrap-maps", this.sendWrapMaps), 40);
  };
  this.sendWinRows = () => {
    // a which-key panel takes rows from every window while it
    // is up and gives them back when it goes. Reporting that
    // re-rendered every window twice per prefix key; the
    // measurement before the panel still holds after it.
    if (document.querySelector(".which-key")) return;
    const rows = {};
    const cols = {};
    document.querySelectorAll(".window[data-win-id]").forEach((win) => {
      const buf = win.querySelector(".buf");
      if (!buf) return; // preview windows have no line grid
      const ln = buf.querySelector(".line");
      const h = this.rowHeight(ln);
      if (h > 0) rows[win.dataset.winId] = Math.max(3, Math.floor(this.textHeight(buf) / h));
      // how many characters fit on one line: the probe wears
      // the line's own font, and the gutter is not text
      const content = ln && (ln.matches(".line-content") ? ln : ln.querySelector(".line-content"));
      if (content) {
        // the same cache as rowMetrics: a character's width
        // moves with the font, not with the patch that asked
        const ccs = getComputedStyle(content);
        const ckey2 = ccs.fontFamily + "|" + ccs.fontSize + "|" +
          this.zoomRatio() + "|" + (document.fonts ? document.fonts.status : "");
        this._charWidth = this._charWidth || new WeakMap();
        const chit = this._charWidth.get(content);
        let cw;
        if (chit && chit.key === ckey2) {
          cw = chit.val;
        } else {
          const probe = document.createElement("span");
          probe.dataset.probe = "1";
          probe.textContent = "0".repeat(80);
          probe.style.cssText = "position:absolute;visibility:hidden;white-space:pre";
          content.appendChild(probe);
          cw = probe.getBoundingClientRect().width / 80;
          probe.remove();
          this._charWidth.set(content, { key: ckey2, val: cw });
        }
        // .line-content is the flex child that holds the text:
        // its box is the width the text actually has, after the
        // gutter, the gap and the line padding
        const avail = content.getBoundingClientRect().width;
        if (cw > 0 && avail > 0) {
          cols[win.dataset.winId] = Math.max(20, Math.floor(avail / cw));
        }
      }
    });
    const key = JSON.stringify(rows);
    if (key !== this.lastWinRows && Object.keys(rows).length > 0) {
      this.lastWinRows = key;
      this.pushEvent("win_rows", { rows });
    }
    const ckey = JSON.stringify(cols);
    if (ckey !== this.lastWinCols && Object.keys(cols).length > 0) {
      this.lastWinCols = ckey;
      this.pushEvent("win_cols", { cols });
    }
  };
  requestAnimationFrame(this.sendViewport);
  this.resizeH = () => {
    clearTimeout(this._rt);
    this._rt = setTimeout(this.sendViewport, 150);
  };
  window.addEventListener("resize", this.resizeH, { signal });
};
