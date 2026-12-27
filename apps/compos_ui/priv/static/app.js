  // the browser chrome follows the theme's default background;
  // the faces arrive with the LiveView, so read them after each load
  window.addEventListener("phx:page-loading-stop", () => {
    const bg = getComputedStyle(document.documentElement).getPropertyValue("--default-bg").trim();
    const meta = document.querySelector('meta[name="theme-color"]');
    if (bg && meta) meta.setAttribute("content", bg);
  });
;

  // The viewport height in px, for the editor root's height under
  // the application zoom (see .editor-root). A px length scales by
  // the zoom the same way in every engine; a viewport unit does not.
  (() => {
    const set = () =>
      document.documentElement.style.setProperty("--viewport-h", innerHeight + "px");
    set();
    window.addEventListener("resize", set);
  })();

  // Put TEXT on the system clipboard. navigator.clipboard exists only in
  // a secure context: https, or localhost. A daemon opened by host name
  // over plain http (http://vidura:4004) has none, so a hidden textarea
  // and execCommand("copy") carry the text there.
  const copyText = (text) => {
    if (!text) return;
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(text).catch(() => copyTextFallback(text));
    } else {
      copyTextFallback(text);
    }
  };
  const copyTextFallback = (text) => {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.cssText = "position:fixed;top:-1000px;left:-1000px;opacity:0";
    const focused = document.activeElement;
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand("copy"); } catch (_) {}
    ta.remove();
    if (focused && focused.focus) focused.focus({ preventScroll: true });
  };

  const NAMED = {
    "Enter": "RET", "Backspace": "DEL", "Delete": "<delete>", "Tab": "TAB", " ": "SPC",
    "Escape": "ESC", "ArrowLeft": "<left>", "ArrowRight": "<right>",
    "ArrowUp": "<up>", "ArrowDown": "<down>", "Home": "<home>", "End": "<end>",
    "PageUp": "<prior>", "PageDown": "<next>"
  };
  // macOS Option-key produces transformed chars ("≈"); recover the
  // intended key from e.code for M- bindings.
  const CODE_CHARS = { "Comma": [",", "<"], "Period": [".", ">"], "Semicolon": [";", ":"],
    "Slash": ["/", "?"], "Minus": ["-", "_"], "Equal": ["=", "+"], "Backslash": ["\\", "|"],
    "Quote": ["'", "\""], "BracketLeft": ["[", "{"], "BracketRight": ["]", "}"],
    "Backquote": ["`", "~"], "IntlBackslash": ["<", ">"] };

  const SHIFTED_DIGITS = ")!@#$%^&*(";

  // after a terminal's own font: monospace fonts with wide symbol
  // coverage, then the symbol and emoji fonts of macOS, Linux and Windows
  const TERMINAL_FALLBACK_FONTS = ", Menlo, \"DejaVu Sans Mono\", \"Symbols Nerd Font Mono\", " +
    "\"Apple Symbols\", \"Noto Sans Symbols 2\", \"Noto Sans Symbols\", \"Segoe UI Symbol\", " +
    "\"Apple Color Emoji\", \"Noto Color Emoji\", monospace";

  function baseKey(e) {
    if (e.altKey) {
      // Option-Space arrives as a no-break space in some engines
      if (e.code === "Space") return "SPC";
      // Option-Shift-O is M-O, as in Emacs, not M-o
      if (e.code.startsWith("Key")) return e.shiftKey ? e.code.slice(3).toUpperCase() : e.code.slice(3).toLowerCase();
      // Option-Shift-5 is M-%, as in Emacs, not M-5
      if (e.code.startsWith("Digit")) return e.shiftKey ? SHIFTED_DIGITS[Number(e.code.slice(5))] : e.code.slice(5);
      if (CODE_CHARS[e.code]) return CODE_CHARS[e.code][e.shiftKey ? 1 : 0];
    }
    // macOS reports a Cmd chord with the unshifted character:
    // Cmd-Shift-= arrives as key "=" with shiftKey set, and the
    // buffer scale on s-+ never fires. The physical key says
    // which character shift makes, so a shifted Cmd chord reads
    // its character from e.code, the way an Alt chord does.
    if (e.metaKey && e.shiftKey) {
      if (e.code.startsWith("Key")) return e.code.slice(3).toUpperCase();
      if (e.code.startsWith("Digit")) return SHIFTED_DIGITS[Number(e.code.slice(5))];
      if (CODE_CHARS[e.code]) return CODE_CHARS[e.code][1];
    }
    if (NAMED[e.key]) return NAMED[e.key];
    if (e.key.length === 1) return e.key;
    return null;
  }

  // cmd combos belong to the browser (cmd-c/v/q, and cmd-v's native
  // paste event) — except the Cmd keys a keymap binds now, as Scheme
  // publishes them (cmd-keys in editor.scm): the editor root carries
  // them, space-separated, each the BASE the key travels as (baseKey),
  // so a named key appears in its Emacs spelling: "<up>", not "ArrowUp".
  // A mode that binds Cmd-O or Cmd-Shift-P gets the key and the browser
  // does not.
  function boundCmdKeys() {
    const root = document.getElementById("editor");
    const keys = root && root.dataset.cmdKeys;
    return keys ? keys.split(" ") : [];
  }

  // An Option chord on a layout where it is a dead key (Option-x is the
  // dot-below accent on ABC Extended) runs its M- binding, but macOS
  // keeps the accent pending: the next letter arrives composed, M-x then
  // b reads "ḅ". The chord marks the accent as owed; the next plain
  // character drops the mark it gained from it.
  let deadAfterChord = false;
  const stripAccent = (s) => s.normalize("NFD").replace(/[\u0300-\u036f]/g, "") || s;
  function owedAccentFix(e, base) {
    if ((e.altKey || e.ctrlKey) && (e.key === "Dead" || e.key === "Process" || e.keyCode === 229)) { deadAfterChord = true; return base; }
    if (!deadAfterChord) return base;
    deadAfterChord = false;
    if (e.altKey || e.ctrlKey || e.metaKey || !base || base.length !== 1) return base;
    return stripAccent(base);
  }

  function keySpec(e) {
    if (["Control", "Meta", "Alt", "Shift"].includes(e.key)) return null;
    const base = owedAccentFix(e, baseKey(e));
    if (base === null) return null;
    // the claim reads the base, not e.key: Cmd-Shift-= is "+"
    if (e.metaKey && !boundCmdKeys().includes(base)) return null;
    let spec = base;
    // S- only for named keys (TAB, arrows, RET...): printable chars
    // already encode shift in the character itself, Emacs-style.
    // SPC is a printable character too -- Shift-Space still means
    // space, not a chord.
    if (e.shiftKey && base.length > 1 && base !== "SPC") spec = "S-" + spec;
    if (e.altKey) spec = "M-" + spec;
    if (e.ctrlKey) spec = "C-" + spec;
    if (e.metaKey) spec = "s-" + spec; // s- = super = Cmd
    return spec;
  }


  const WHICH_KEY_MODIFIERS = {
    "Control": "C", "Alt": "M", "Shift": "S", "Meta": "s"
  };
  const WHICH_KEY_MODIFIER_LABELS = {
    "C": "Control", "M": "Meta", "S": "Shift", "s": "Super"
  };

  function heldWhichKeyModifiers(e) {
    const held = [];
    if (e.ctrlKey) held.push("C");
    if (e.altKey) held.push("M");
    if (e.shiftKey) held.push("S");
    if (e.metaKey) held.push("s");
    return held;
  }

  // The page carries one .ln marker per source line that draws text.
  // The marker above a caret names that line's byte offset, and the
  // rendered text between the two says how far along the line the
  // caret sits. Point then follows the source, and rows the source
  // does not own — a code block's head, an embed — carry
  // data-chrome and are skipped instead.
  // The exact answer, when the page carries one. Every run of drawn
  // text says the source byte it began at, and a run is the source's
  // own bytes, so the caret's byte is that offset plus the bytes of
  // the text before it. No counting back to a line mark, and nothing
  // to be wrong by: markup the renderer took out is not in the run.
  const utf8 = new TextEncoder();
  const CARET_RE = /<span class="pt"><\/span>/g;

  // The caret at a soft wrap. Point is the first byte of the lower
  // row, and the wrap map says so, because the map measures
  // characters. The caret is an empty box, and Chrome draws an
  // empty box at a wrap at the end of the row ABOVE. So
  // beginning-of-line drew the caret at the end of the row before,
  // and the next press could move nothing. The caret stays where
  // it is in the document and is shifted to the box of the
  // character after it; relative position moves nothing else.
  function settleCaret(d) {
    const pt = d.querySelector(".pt");
    if (!pt) return;
    pt.style.position = "";
    pt.style.left = "";
    pt.style.top = "";
    // the first drawn character after the caret. The renderer cuts
    // the run at the caret, so that character usually begins the
    // next run, not the next text node.
    const walker = d.createTreeWalker(d.body, NodeFilter.SHOW_TEXT);
    walker.currentNode = pt;
    let next = walker.nextNode();
    while (next && !next.textContent.length) next = walker.nextNode();
    if (!next) return;
    // a caret before a space is at a row's end, never its start: a
    // hanging space reports a box on the row below, and that box
    // is not where the caret belongs
    if (/\s/.test(next.textContent[0])) return;
    const r = d.createRange();
    r.setStart(next, 0);
    r.setEnd(next, 1);
    const cr = r.getClientRects()[0];
    const pr = pt.getBoundingClientRect();
    if (!cr || cr.top <= pr.top + Math.max(2, pr.height * 0.5)) return;
    pt.style.position = "relative";
    pt.style.left = (cr.left - pr.left) + "px";
    pt.style.top = (cr.top - pr.top) + "px";
  }

  // take the caret out, leaving the text it split as one node
  function removeCaret(d) {
    const old = d.querySelector(".pt");
    if (!old) return;
    const host = old.parentNode;
    old.remove();
    if (host) host.normalize();
  }

  function exactSpot(d, node, off) {
    const el = node.nodeType === 1 ? node : node.parentElement;
    const run = el && el.closest && el.closest("span.s[data-s]");
    if (!run) return null;
    const at = parseInt(run.dataset.s, 10);
    if (!Number.isFinite(at)) return null;

    const upto = d.createRange();
    upto.setStart(run, 0);
    upto.setEnd(node, off);

    // whitespace-mode paints its marks with CSS, so the text in the
    // range is the source's own bytes and nothing has to be taken
    // back out of the count
    return at + utf8.encode(upto.toString()).length;
  }

  // Raw HTML has no renderer-owned source spans. Use the clicked
  // text fragment and its page occurrence to find the same text in
  // the source. This keeps HTML editing on the normal buffer path.
  function previewSpot(d, node, off, dir) {
    const t = node.textContent;
    const before = t.slice(0, off);
    const after = t.slice(off);
    const wb = (before.match(/[\w-]*$/) || [""])[0];
    const wa = (after.match(/^[\w-]*/) || [""])[0];
    let page = "";
    try {
      const r = d.createRange();
      r.setStart(d.body, 0);
      r.setEnd(node, off);
      page = r.toString();
    } catch (_) { page = ""; }
    const count = (needle, back) => {
      if (!needle) return 0;
      const upto = page.length - back;
      let n = 0;
      for (let i = page.indexOf(needle); i >= 0 && i < upto;
           i = page.indexOf(needle, i + 1)) n++;
      return n;
    };
    return {
      before: before, after: after, wb: wb, wa: wa,
      nth: count(before + after, before.length),
      wn: count(wb + wa, wb.length),
      dir: dir
    };
  }

  // The image a probe landed on, and the source byte it names. A
  // probe over a picture answers with the element that holds it and
  // the index of the picture inside it, not with a text node.
  function imageAt(node, off) {
    let el = null;
    if (node.nodeType === 1) {
      el = node.tagName === "IMG"
        ? node
        : (node.children && node.children[off]) || null;
    } else if (node.nodeType === 3) {
      return null;
    }
    if (!el || el.tagName !== "IMG") return null;
    const at = parseInt(el.dataset.s, 10);
    return Number.isFinite(at) ? at : null;
  }

  function isChrome(node) {
    const el = node && (node.nodeType === 1 ? node : node.parentElement);
    return !!(el && el.closest && el.closest("[data-chrome], .code-block-head, .tweet"));
  }

  // Reading. A rendered page the reader only reads (data-reading) keeps
  // its motion in the browser: a key that only moves the eye never
  // waits on the server. A step and a mark at every level:
  //   lines       C-n/C-p: scroll one line; SPC, S-SPC, C-v, M-v: one screen
  //   points      } and {, TAB/S-TAB: the next link, outlined; RET follows it
  //   paragraphs  Down/Up: the next paragraph, and its first link
  //   sections    n/p: the next heading, set at the top of the view
  // A plain arrow goes one paragraph at a time; the jumps are letters.
  // The Meta and Shift arrows are not reading: they reach the editor, which
  // scrolls the other window and moves buffers between panes with them.
  // The reader's place is the browser's. The editor hears it before a link
  // is followed and before any key that is not motion; a move alone costs
  // no round trip:
  // a goto to the marked point, else the marked paragraph, else the top of
  // the view.
  const READ_BLOCKS = "p, li, h1, h2, h3, h4, h5, h6, pre, blockquote, table, dt, dd";
  const READ_CSS = `
    body.reading .pt { display: none !important; }
    body.reading { padding-bottom: 50vh !important; }
    #reading-sec-bar, #reading-para-bar { position: absolute; width: 2px; border-radius: 1px;
      pointer-events: none; background: color-mix(in srgb, currentColor 15%, transparent); }
    #reading-para-bar { background: color-mix(in srgb, currentColor 35%, transparent); }
    .reading-poi { background: color-mix(in srgb, currentColor 10%, transparent); border-radius: 3px;
      box-shadow: 0 0 0 2px color-mix(in srgb, currentColor 10%, transparent);
      text-decoration-thickness: 2px; text-decoration-color: currentColor; }
  `;
  // the keys that begin a chord: the key after one is the chord's, not ours
  const READ_PREFIX = ["C-x", "C-c", "C-h", "Escape"];
  const Reading = {
    frame() {
      return document.querySelector('.window.active iframe.html-preview[data-reading="true"]');
    },
    doc(f) { try { return f.contentDocument; } catch (_) { return null; } },
    ready(d) {
      if (!d.getElementById("reading-css")) {
        const s = d.createElement("style");
        s.id = "reading-css";
        s.textContent = READ_CSS;
        (d.head || d.documentElement).appendChild(s);
      }
      d.body.classList.add("reading");
    },
    scroller(d) { return d.scrollingElement || d.documentElement; },
    marked(d, cls) { return d.querySelector("." + cls); },
    mark(d, cls, el) {
      d.querySelectorAll("." + cls).forEach(x => x.classList.remove(cls));
      if (el) el.classList.add(cls);
      if (cls === "reading-para") {
        d.body.classList.toggle("reading-focus", !!el);
        this.bar(d, "reading-para-bar", el, el);
      }
    },
    // a mark is a thin bar in the page's left margin, from FIRST's top to
    // LAST's bottom: it never covers the text, and never clips at the edge
    bar(d, id, first, last) {
      const old = d.getElementById(id);
      if (old) old.remove();
      if (!first) return;
      const s = this.scroller(d);
      const z = parseFloat(d.defaultView.getComputedStyle(d.documentElement).zoom) || 1;
      const top = (first.getBoundingClientRect().top + s.scrollTop) / z;
      const bottom = (last.getBoundingClientRect().bottom + s.scrollTop) / z;
      const el = d.createElement("div");
      el.id = id;
      el.style.left = ((d.body.getBoundingClientRect().left + s.scrollLeft) / z + 16) + "px";
      el.style.top = top + "px";
      el.style.height = Math.max(0, bottom - top) + "px";
      d.body.appendChild(el);
    },
    // the innermost blocks that hold text: a list item's paragraph, not the item
    // A page's paragraphs and links are found once: a redraw replaces the
    // body, and a new body is a new page to read. Finding them on every key
    // walked the whole document each time.
    blocks(d) {
      if (this.blocksOf === d.body) return this.blockList;
      const all = Array.from(d.body.querySelectorAll(READ_BLOCKS))
        .filter(el => !el.querySelector(READ_BLOCKS) && !isChrome(el) && el.textContent.trim() !== "");
      all.forEach(el => { el.dataset.rb = "1"; });
      this.blocksOf = d.body;
      this.blockList = all;
      return all;
    },
    pois(d) {
      if (this.poisOf !== d.body) {
        this.poisOf = d.body;
        this.poiList = Array.from(d.body.querySelectorAll("a[href]"))
          .filter(a => !isChrome(a) && a.textContent.trim() !== "");
      }
      return this.poiList.filter(a => a.getClientRects().length);
    },
    // a paragraph stop: a block, but a whole list, nested lists and all, is one
    paraOf(el) {
      const b = el && el.closest("[data-rb]");
      if (!b) return null;
      let top = null;
      for (let l = b.closest("ul, ol"); l; l = l.parentElement && l.parentElement.closest("ul, ol")) top = l;
      return top || b;
    },
    paras(d) {
      if (this.parasOf === d.body) return this.paraList;
      const seen = new Set();
      this.paraList = this.blocks(d).map(b => this.paraOf(b)).filter(p => !seen.has(p) && seen.add(p));
      this.parasOf = d.body;
      return this.paraList;
    },
    heads(d) { return this.blocks(d).filter(el => /^H[1-6]$/.test(el.tagName)); },
    level(h) { return parseInt(h.tagName[1], 10); },
    // the heading whose section holds EL, or null before the first
    headOf(d, el) {
      let h = null;
      for (const x of this.heads(d)) {
        if (x === el || (x.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING)) h = x;
        else break;
      }
      return h;
    },
    // a section is its heading and every block up to the next heading of
    // its level or above: a part holds its chapters
    // It shows as one thin bar in the page's left margin, its whole length.
    markSection(d, head) {
      d.querySelectorAll(".reading-sec").forEach(x => x.classList.remove("reading-sec"));
      if (!head) { this.bar(d, "reading-sec-bar", null); return; }
      const bs = this.blocks(d);
      const lv = this.level(head);
      let last = head;
      for (let j = bs.indexOf(head); j >= 0 && j < bs.length; j++) {
        const x = bs[j];
        if (x !== head && /^H[1-6]$/.test(x.tagName) && this.level(x) <= lv) break;
        x.classList.add("reading-sec");
        last = x;
      }
      this.bar(d, "reading-sec-bar", head, last);
    },
    // where the eye rests: a third of the way down the view
    eye(f) { return f.clientHeight / 3; },
    show(f, el) {
      const r = el.getBoundingClientRect();
      const h = f.clientHeight;
      const edge = Math.min(48, h / 8);
      if (r.top >= edge && r.bottom <= h - edge) return;
      const s = this.scroller(this.doc(f));
      s.scrollTop = Math.max(0, s.scrollTop + r.top - h / 3);
    },
    // a step's target comes into view whole, and the page moves no more
    // than that: up until all of it shows, or until its top reaches the
    // top of the view, whichever comes first; one above comes down to the top
    showBlock(f, el) {
      const r = el.getBoundingClientRect();
      const h = f.clientHeight;
      const m = 16;
      const dy = r.top < m ? r.top - m
        : r.bottom > h - m ? Math.min(r.bottom - (h - m), r.top - m) : 0;
      if (dy) this.scroller(this.doc(f)).scrollTop += dy;
    },
    // a stepped-to paragraph sits in the middle of the view, as near as the
    // page's ends allow; one taller than the view shows its near edge, and
    // the next steps read on to its far one
    center(f, el, dir) {
      const r = el.getBoundingClientRect();
      const h = f.clientHeight;
      const m = 16;
      const dy = r.height > h - 2 * m
        ? (dir > 0 ? r.top - m : r.bottom - (h - m))
        : (r.top + r.bottom) / 2 - h / 2;
      if (dy) this.scroller(this.doc(f)).scrollTop += dy;
    },
    // the element of LIST after (DIR 1) or before (DIR -1) the marked
    // one; with none marked, the first from the eye in that direction
    next(f, list, cls, dir) {
      const cur = this.marked(this.doc(f), cls);
      const i = cur ? list.indexOf(cur) : -1;
      if (i >= 0) return list[i + dir] || null;
      const y = this.eye(f);
      const j = list.findIndex(el => el.getBoundingClientRect().bottom > y);
      if (j < 0) return dir > 0 ? null : list[list.length - 1] || null;
      return dir > 0 ? list[j] : list[j - 1] || list[j];
    },
    // the block the eye is on, for a mark that follows the scroll
    blockAtEye(f, list) {
      const y = this.eye(f);
      return list.find(el => el.getBoundingClientRect().bottom > y) || list[list.length - 1] || null;
    },
    scroll(f, dy) {
      const d = this.doc(f);
      this.scroller(d).scrollTop += dy;
      if (this.marked(d, "reading-para")) this.mark(d, "reading-para", this.blockAtEye(f, this.paras(d)));
      const poi = this.marked(d, "reading-poi");
      if (poi) {
        const r = poi.getBoundingClientRect();
        if (r.bottom < 0 || r.top > f.clientHeight) this.mark(d, "reading-poi", null);
      }
    },
    lineHeight(d) {
      const lh = parseFloat(getComputedStyle(d.body).lineHeight);
      return Number.isFinite(lh) ? lh : 24;
    },
    // the source byte the reader is at: the marked point or paragraph,
    // else the first run at the top of the view
    spot(f) {
      const d = this.doc(f);
      const el = this.marked(d, "reading-poi") || this.marked(d, "reading-para");
      const runs = el ? [el.querySelector("span.s[data-s]")]
        : Array.from(d.querySelectorAll("span.s[data-s]"));
      const run = runs.find(r => r && (el || r.getBoundingClientRect().bottom > 0));
      const at = run ? parseInt(run.dataset.s, 10) : NaN;
      return Number.isFinite(at) ? at : null;
    },
    // HOOK is the Keys hook. Answers true when the key was reading motion.
    key(e, hook) {
      const f = this.frame();
      const d = f && this.doc(f);
      if (!d || !d.body) return false;
      if (document.querySelector(".mb-panel, .which-key, .transient-panel, .cap-pop")) return false;
      const spec = (e.ctrlKey ? "C-" : "") + (e.altKey ? "M-" : "") + e.key;
      const chord = this._prefixAt && performance.now() - this._prefixAt < 2000;
      if (!["Control", "Meta", "Alt", "Shift"].includes(e.key)) {
        this._prefixAt = READ_PREFIX.includes(spec) ? performance.now() : 0;
      }
      if (chord) return this.sync(f, hook);
      this.ready(d);
      const plain = !e.ctrlKey && !e.altKey && !e.metaKey;
      const line = this.lineHeight(d);
      const page = f.clientHeight * 0.9;
      const moved = () => { this.dirty = true; return true; };
      if (spec === "C-n") { this.scroll(f, line); return moved(); }
      if (spec === "C-p") { this.scroll(f, -line); return moved(); }
      if ((plain && e.key === " " && !e.shiftKey) || spec === "C-v") { this.scroll(f, page); return moved(); }
      if ((plain && e.key === " " && e.shiftKey) || spec === "M-v") { this.scroll(f, -page); return moved(); }
      // n and p: from section to section, each heading set at the top. A
      // heading the page's end keeps from the top is passed by the next
      // press, so the step never sticks on it. (C-Down and C-Up belong to
      // macOS.)
      const secDir = (plain && e.key === "n") || spec === "M-n" ? 1 : (plain && e.key === "p") || spec === "M-p" ? -1 : 0;
      if (secDir) {
        const m = 16;
        const heads = this.heads(d);
        // the step goes on from point: the marked link or paragraph. p within
        // a section goes to its heading; at the heading, to the one before
        const ref = this.marked(d, "reading-poi") || this.marked(d, "reading-para");
        let i;
        if (ref) {
          const own = this.headOf(d, ref);
          const at = own ? heads.indexOf(own) : -1;
          const atStart = own && (ref === own || own.contains(ref) || ref === this.secPoi);
          i = secDir > 0 ? at + 1 : atStart ? at - 1 : at;
        } else {
          const cur = this.marked(d, "reading-para");
          i = secDir > 0
            ? heads.findIndex(el => el.getBoundingClientRect().top > m + 1)
            : heads.findLastIndex(el => el.getBoundingClientRect().top < m - 1);
          if (i >= 0 && heads[i] === cur) i += secDir;
        }
        const head = i >= 0 ? heads[i] || null : null;
        if (head) {
          this.markSection(d, head);
          this.mark(d, "reading-para", head);
          // the section's first link is where } and RET go on from: the
          // heading's own, else the first one before the next heading
          const nextHead = heads[i + 1];
          this.mark(d, "reading-poi", this.pois(d).find(l => head.contains(l)
            || ((head.compareDocumentPosition(l) & Node.DOCUMENT_POSITION_FOLLOWING)
                && !(nextHead && (nextHead.compareDocumentPosition(l) & Node.DOCUMENT_POSITION_FOLLOWING)))) || null);
          this.secPoi = this.marked(d, "reading-poi");
          this.scroller(d).scrollTop += head.getBoundingClientRect().top - m;
        } else if (secDir < 0) {
          this.scroller(d).scrollTop = 0;
        } else {
          this.scroll(f, page);
        }
        return moved();
      }
      const poiDir = plain && e.key === "Tab" && !e.shiftKey ? 1
        : plain && e.key === "Tab" && e.shiftKey ? -1 : 0;
      if (poiDir) {
        // a marked paragraph with no link marked: go on from the paragraph
        const para = this.marked(d, "reading-para");
        const links = this.pois(d);
        const a = para && !this.marked(d, "reading-poi")
          ? (poiDir > 0
              ? links.find(l => !para.contains(l) && (para.compareDocumentPosition(l) & Node.DOCUMENT_POSITION_FOLLOWING))
              : links.filter(l => para.compareDocumentPosition(l) & Node.DOCUMENT_POSITION_PRECEDING).pop()) || null
          : this.next(f, links, "reading-poi", poiDir);
        // a link more than a screen away would skip the text before it
        // unread: the step reads that screen first
        const r = a && a.getBoundingClientRect();
        if (!a || r.top > f.clientHeight * 1.9 || r.bottom < -f.clientHeight * 0.9) {
          this.scroll(f, poiDir * page);
        } else {
          this.mark(d, "reading-poi", a);
          // a marked section follows point into the next one
          if (this.marked(d, "reading-sec")) this.markSection(d, this.headOf(d, a));
          if (this.marked(d, "reading-para")) {
            this.blocks(d);
            this.mark(d, "reading-para", this.paraOf(a));
          }
          this.showBlock(f, a);
        }
        return moved();
      }
      const paraDir = plain && e.key === "ArrowDown" && !e.shiftKey ? 1 : plain && e.key === "ArrowUp" && !e.shiftKey ? -1 : 0;
      if (paraDir) {
        // paragraphs and screens are one run of stops, and a step takes the
        // next: a marked paragraph whose far edge is off the view is read a
        // screen at a time, else the next paragraph is marked and centred
        const blocks = this.paras(d);
        const h = f.clientHeight;
        const m = 16;
        const cur = this.marked(d, "reading-para");
        const cr = cur && cur.getBoundingClientRect();
        const rest = !cr ? 0
          : paraDir > 0 ? Math.min(page, cr.bottom - (h - m))
          : Math.max(-page, cr.top - m);
        // a pixel of rounding is not text left to read
        if (paraDir * rest > 1) { this.scroller(d).scrollTop += rest; return moved(); }
        const i = cur ? blocks.indexOf(cur) : -1;
        // nothing marked: the first paragraph past the middle of the view
        const p = i >= 0 ? blocks[i + paraDir] || null
          : paraDir > 0 ? blocks.find(el => el.getBoundingClientRect().top > h / 2) || null
          : blocks.slice().reverse().find(el => el.getBoundingClientRect().bottom < h / 2) || null;
        if (p) {
          if (this.marked(d, "reading-sec")) this.markSection(d, this.headOf(d, p));
          this.mark(d, "reading-para", p);
          // the paragraph's first link is where } and RET go on from
          this.mark(d, "reading-poi", this.pois(d).find(l => p.contains(l)) || null);
          this.center(f, p, paraDir);
        } else {
          this.scroll(f, paraDir * page);
        }
        return moved();
      }
      if (plain && e.key === "Enter") {
        const a = this.marked(d, "reading-poi");
        const href = a && a.getAttribute("href");
        if (href) {
          if (href.startsWith("#")) {
            const id = decodeURIComponent(href.slice(1));
            const t = d.getElementById(id) || d.querySelector('[name="' + CSS.escape(id) + '"]');
            if (t) { this.mark(d, "reading-poi", null); this.show(f, t); return moved(); }
            // a page drawn from Markdown keeps no ids: the editor finds the section
          }
          // the editor learns where the reader is before the link moves it on
          this.sync(f, hook);
          hook.pushEvent(e.shiftKey ? "preview_link_to_group" : "preview_link", {
            win: parseInt(f.dataset.win, 10), href: href
          });
          return true;
        }
      }
      if (e.key === "Escape" || spec === "C-g") {
        this.mark(d, "reading-poi", null);
        this.mark(d, "reading-para", null);
        this.markSection(d, null);
      }
      return this.sync(f, hook);
    },
    // a key that is not motion: point first goes where the reader is
    sync(f, hook) {
      if (!this.dirty) return false;
      this.dirty = false;
      const at = this.spot(f);
      if (at !== null) {
        hook.pushEvent("preview_goto_pos", { win: parseInt(f.dataset.win, 10), pos: at, extend: false });
      }
      return false;
    }
  };

  const PAGE_BOOT = document.querySelector("meta[name='boot-id']").getAttribute("content");

  // Telemetry, the browser's layer. Every key and intent push carries
  // a trace id, and this measures what the server cannot see: the
  // round trip of the push, the DOM patch after the reply, the paint
  // of an input event (Event Timing), and long tasks. The rows go to
  // the daemon once a second and land in M-x telemetry beside the
  // Scheme lanes and the LiveView events of the same trace id.
  // Every step is guarded: a failure here must never cost a key.
  const Telem = {
    boot: Math.random().toString(36).slice(2, 6),
    seq: 0,
    rows: [],
    open: {},
    capture: null,
    lastRaw: { at: 0, bytes: 0 },
    hook: null,
    wrapped: false,
    tid() { return this.boot + ":" + (++this.seq); },
    now() { return performance.now(); },
    epoch(at) { return Math.round(performance.timeOrigin + at); },
    row(kind, label, ms, wait, tid, detail, at) {
      this.rows.push({
        k: kind, l: label, ms: Math.round(ms), wait: Math.round(wait || 0),
        tid: tid || null, d: detail || "", t: this.epoch(at == null ? this.now() : at)
      });
      if (this.rows.length > 500) this.rows.splice(0, this.rows.length - 500);
    },
    // the socket ref of the push is made inside pushEvent, so a
    // wrapper on makeRef pairs the next ref with the open trace
    wrap() {
      if (this.wrapped) return;
      try {
        const sock = liveSocket.getSocket();
        const makeRef = sock.makeRef.bind(sock);
        sock.makeRef = () => {
          const ref = makeRef();
          if (Telem.capture) { Telem.open[Telem.capture].ref = ref; Telem.capture = null; }
          return ref;
        };
        const onConn = sock.onConnMessage.bind(sock);
        sock.onConnMessage = (raw) => {
          Telem.lastRaw = { at: Telem.now(), bytes: raw && raw.data ? raw.data.length : 0 };
          // the biggest reply since the last look, for a person who
          // asks what a patch carried: composTelemetry.sample()
          if (Telem.lastRaw.bytes > (Telem.big ? Telem.big.length : 0)) Telem.big = raw.data;
          return onConn(raw);
        };
        sock.onMessage((msg) => {
          if (!msg || !msg.ref) return;
          for (const tid in Telem.open) {
            const o = Telem.open[tid];
            if (o.ref === msg.ref) { o.recv = Telem.lastRaw.at; o.bytes = Telem.lastRaw.bytes; }
          }
        });
        this.wrapped = true;
      } catch (err) {}
    },
    // a traced push: the label is the key or the intent type, the
    // wait is the server round trip, the detail is the patch and
    // the reply size
    push(hook, event, payload, onReply) {
      let tid = null;
      try {
        this.wrap();
        tid = this.tid();
        payload.tid = tid;
        const t0 = this.now();
        this.open[tid] = { t0, ref: null, recv: null, bytes: 0 };
        this.capture = tid;
        const label = event === "key" ? "key " + payload.k : "intent " + payload.type;
        hook.pushEvent(event, payload, () => {
          try {
            const done = this.now();
            const o = this.open[tid] || { t0, recv: null, bytes: 0 };
            delete this.open[tid];
            const recv = o.recv == null ? done : o.recv;
            this.row("push", label, done - t0, recv - t0, tid,
              "patch " + Math.round(done - recv) + "ms " + o.bytes + "b", t0);
          } catch (err) {}
          if (onReply) onReply();
        });
      } catch (err) {
        this.capture = null;
        if (tid) delete this.open[tid];
        hook.pushEvent(event, payload, () => onReply && onReply());
      }
    },
    observe() {
      try {
        new PerformanceObserver((list) => {
          for (const e of list.getEntries()) {
            if (!/^(keydown|keypress|keyup|beforeinput|input|compositionupdate)$/.test(e.name)) continue;
            const delay = e.processingStart - e.startTime;
            const handlers = e.processingEnd - e.processingStart;
            const present = e.startTime + e.duration - e.processingEnd;
            Telem.row("paint", "paint " + e.name, e.duration, delay, null,
              "delay " + Math.round(delay) + "ms handlers " + Math.round(handlers) +
              "ms present " + Math.round(present) + "ms", e.startTime);
          }
        }).observe({ type: "event", durationThreshold: 16 });
      } catch (err) {}
      try {
        new PerformanceObserver((list) => {
          for (const e of list.getEntries()) {
            // which document ran it: the page itself, or an iframe
            // (a preview, an app, a PDF) named by its src or id
            const a = (e.attribution && e.attribution[0]) || {};
            const who = [a.containerType, a.containerName, a.containerId,
              a.containerSrc ? String(a.containerSrc).slice(0, 60) : ""]
              .filter((x) => x).join(" ");
            Telem.row("longtask", "longtask", e.duration, 0, null, who, e.startTime);
          }
        }).observe({ type: "longtask" });
      } catch (err) {}
    },
    // one piece of the client's own work, by name: the row says
    // what ran after a patch and how long it held the main thread.
    // Under 4ms is noise and is not reported.
    time(label, fn) {
      const t0 = this.now();
      try { return fn(); }
      finally {
        const ms = this.now() - t0;
        if (ms >= 4) this.row("client", "client " + label, ms, 0, null, "", t0);
      }
    },
    // the report itself is not traced: the server records it and
    // renders nothing
    flush() {
      if (!this.hook || this.rows.length === 0) return;
      const rows = this.rows;
      this.rows = [];
      try { this.hook.pushEvent("telemetry", { rows }); } catch (err) {}
    },
    sample() { const b = this.big || ""; this.big = null; return b; },
    // the page's own size, once a minute: the JS heap (Chrome only),
    // the DOM nodes, the iframes, and the canvases (a terminal holds
    // one). The daemon keeps a day of these per frame, so a tab that
    // grows is visible in M-x client-memory before it costs the machine.
    memory() {
      try {
        const pm = performance.memory || {};
        const mb = (n) => (typeof n === "number" ? Math.round(n / 1048576) : null);
        const mem = {
          heap: mb(pm.usedJSHeapSize), total: mb(pm.totalJSHeapSize),
          limit: mb(pm.jsHeapSizeLimit),
          nodes: document.getElementsByTagName("*").length,
          iframes: document.getElementsByTagName("iframe").length,
          canvases: document.getElementsByTagName("canvas").length
        };
        this.rows.push({
          k: "memory", l: "memory", ms: 0, wait: 0, tid: null, t: this.epoch(this.now()),
          d: "heap " + mem.heap + "MB nodes " + mem.nodes + " iframes " + mem.iframes +
            " canvases " + mem.canvases,
          mem
        });
      } catch (err) {}
    },
    attach(hook) {
      this.hook = hook;
      if (!this.timer) {
        this.observe();
        this.timer = setInterval(() => this.flush(), 1000);
        this.memory();
        this.memTimer = setInterval(() => this.memory(), 60000);
      }
    },
    detach(hook) {
      if (this.hook === hook) this.hook = null;
    }
  };
  window.composTelemetry = Telem;

  // the Keys hook owns the keyboard state of the page; the panel's own
  // hook reads its which-key filter from here
  let keysHook = null;

  // The native web view. In the desktop shell a live web page is a real
  // webview, a child of the shell window laid over the editor window that
  // shows it: no site can refuse it as sites refuse a frame. This keeps
  // each view on its window's rect, hides it while a window or a popup
  // covers it, and closes it with the window. In a browser tab the page is
  // an iframe, as before.
  // the desktop shell draws the menu bar as the system menu bar
  if (window.__TAURI__ && window.__TAURI__.core) document.documentElement.classList.add("native-shell");
  window.nativeWeb = (() => {
    const tauri = window.__TAURI__ && window.__TAURI__.core;
    const views = new Map(); // host id -> { hook, last }
    const invoke = (cmd, args) =>
      tauri.invoke(cmd, args).catch((e) => console.warn("native web:", cmd, e));
    const overlays = ".mb-panel, .which-key, .transient-panel";
    let queued = false;
    const covered = (r) => {
      for (const o of document.querySelectorAll(overlays)) {
        const q = o.getBoundingClientRect();
        if (q.width && q.height && q.left < r.right && q.right > r.left &&
            q.top < r.bottom && q.bottom > r.top) return true;
      }
      return false;
    };
    const syncNow = () => {
      queued = false;
      for (const [id, v] of views) {
        const el = v.hook.el;
        const url = el.dataset.url;
        const r = el.getBoundingClientRect();
        const shown = el.isConnected && !document.hidden && url &&
          r.width > 1 && r.height > 1 && !covered(r);
        const key = shown
          ? [url, r.left, r.top, r.width, r.height].map((n) => (typeof n === "number" ? Math.round(n) : n)).join("|")
          : "hidden";
        if (key === v.last) continue;
        v.last = key;
        if (shown) invoke("web_show", { id, url, x: r.left, y: r.top, w: r.width, h: r.height });
        else invoke("web_hide", { id });
      }
    };
    const sync = () => {
      if (queued || !views.size) return;
      queued = true;
      requestAnimationFrame(syncNow);
    };
    if (tauri) {
      // a fresh page knows no view: close the ones the last page left
      invoke("web_reset", {});
      window.addEventListener("resize", sync);
      document.addEventListener("visibilitychange", sync);
      document.addEventListener("transitionend", sync, true);
      document.addEventListener("animationend", sync, true);
    }
    // --- browser use -------------------------------------------------------
    // Scheme drives a view through these ops (native-browser-* in web.scm).
    // read numbers the page's interactive elements; click and type take a
    // number from the last read. Clicks and keys are native events (drive.rs).
    const READ_JS = `(() => {
      const C = window.__compos || (window.__compos = {});
      const sel = 'a[href],button,input,textarea,select,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[role=switch],[role=combobox],[role=textbox],[contenteditable=""],[contenteditable=true],[onclick],[tabindex]:not([tabindex="-1"])';
      const els = [];
      C.refs = {};
      let n = 0;
      for (const el of document.querySelectorAll(sel)) {
        const r = el.getBoundingClientRect();
        if (r.width < 2 || r.height < 2) continue;
        if (r.bottom < -innerHeight || r.top > innerHeight * 3) continue;
        const st = getComputedStyle(el);
        if (st.visibility === 'hidden' || st.display === 'none' || +st.opacity === 0) continue;
        const ref = ++n;
        C.refs[ref] = el;
        const by = el.getAttribute('aria-labelledby');
        const byText = by ? by.split(/\\s+/).map((i) => { const t = document.getElementById(i); return t ? t.textContent : ''; }).join(' ') : '';
        const svgTitle = el.querySelector && el.querySelector('svg title');
        const img = el.querySelector && el.querySelector('img[alt]');
        const name = (el.getAttribute('aria-label') || byText || el.innerText || el.value || el.placeholder ||
                      el.title || el.alt || (svgTitle && svgTitle.textContent) || (img && img.alt) ||
                      el.getAttribute('data-tooltip') || el.getAttribute('data-tooltip-content') ||
                      el.name || el.id || '').trim().replace(/\\s+/g, ' ').slice(0, 100);
        const e = { ref, tag: el.tagName.toLowerCase(), name };
        const role = el.getAttribute('role'); if (role) e.role = role;
        if (el.type) e.type = el.type;
        if (el.href) e.href = el.href;
        if (el.value && el.tagName !== 'BUTTON') e.value = String(el.value).slice(0, 100);
        if (el.checked) e.checked = true;
        if (el.disabled) e.disabled = true;
        e.visible = r.top < innerHeight && r.bottom > 0;
        els.push(e);
      }
      return { url: location.href, title: document.title, scroll: Math.round(scrollY),
               height: document.documentElement.scrollHeight, viewport: innerHeight,
               elements: els, text: (document.body ? document.body.innerText : '').slice(0, 30000) };
    })()`;
    const CENTER_JS = (ref) => `(() => {
      const el = window.__compos && window.__compos.refs && window.__compos.refs[${Number(ref)}];
      if (!el || !el.isConnected) return null;
      el.scrollIntoView({ block: 'center', inline: 'center' });
      const r = el.getBoundingClientRect();
      const a = el.closest('a[href]');
      const away = a && a.href && a.href.split('#')[0] !== location.href.split('#')[0] && !a.target;
      return { x: r.left + r.width / 2, y: r.top + r.height / 2, leave: away ? location.href : null };
    })()`;
    const SCROLL_JS = (a) => `(() => {
      ${a.to === 'top' ? 'scrollTo(0, 0);' : a.to === 'bottom' ? 'scrollTo(0, document.documentElement.scrollHeight);'
        : `scrollBy(0, ${Number(a.dy || 0) || Math.round(innerHeight * 0.8)});`}
      return { scroll: Math.round(scrollY), height: document.documentElement.scrollHeight, viewport: innerHeight };
    })()`;
    // the page settles: no page change and no DOM change for QUIET ms, up to
    // MAX ms. The page resolves the promise; nothing polls.
    // LEAVE: the click was on a link elsewhere, so first the address changes
    const SETTLE_BODY = (quiet, max, leave) => `
      window.__composWhy = null;
      await new Promise((done) => {
        const net = window.__composNet || { n: 0, on: new Set() };
        const from = ${JSON.stringify(leave || "")};
        let t;
        const end = (why) => {
          obs.disconnect(); net.on.delete(arm); clearTimeout(t); clearTimeout(cap);
          removeEventListener('pagehide', away);
          done(why);
        };
        // the page is leaving for a new one: the shell waits for that load
        const away = () => end('unloading');
        addEventListener('pagehide', away);
        // the quiet clock runs only while no request is in flight, and after
        // the address left FROM when the click was a link elsewhere
        const arm = () => {
          clearTimeout(t);
          if (net.n === 0 && (!from || location.href !== from)) t = setTimeout(end, ${quiet});
        };
        const obs = new MutationObserver(arm);
        obs.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
        net.on.add(arm);
        arm();
        const cap = setTimeout(end, ${max});
      }).then((why) => (window.__composWhy = why));
      if (window.__composWhy === 'unloading') return { unloading: true };
      return { url: location.href, title: document.title };`;
    // an element matching SELECTOR, or the text TEXT, is on the page
    const WAIT_BODY = (a) => `
      const want = () => ${a.selector ? `document.querySelector(${JSON.stringify(a.selector)})`
                                      : `(document.body && document.body.innerText.includes(${JSON.stringify(a.text || "")}))`};
      if (want()) return true;
      return await new Promise((done) => {
        const obs = new MutationObserver(() => { if (want()) { obs.disconnect(); clearTimeout(cap); done(true); } });
        obs.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
        const cap = setTimeout(() => { obs.disconnect(); done(false); }, ${Number(a.ms) || 10000});
      });`;
    const runIn = async (id, body, ms) => {
      const out = await tauri.invoke("web_eval_async", { id, body, ms: ms || 30000 });
      return out === "" || out === undefined ? null : JSON.parse(out);
    };
    // settle in this page; when it leaves, wait for the next page to load,
    // then settle there
    // CAP: how long the address may take to leave, when it should
    const settle = async (id, leave, since, cap) => {
      // a new load in the view ends the script (drive.rs PAGE_LEFT): that is leaving too
      const max = cap || (leave ? 10000 : 5000);
      const r = await runIn(id, SETTLE_BODY(300, max, leave), max + 3000).catch(() => ({ unloading: true }));
      if (!r || !r.unloading) return r;
      await tauri.invoke("web_settle", { id, ms: 20000, since: since === undefined ? null : since }).catch(() => null);
      return runIn(id, SETTLE_BODY(300, 5000, null), 8000).catch(() => null);
    };
    const viewFor = (a) => {
      if (a.view) return a.view;
      if (a.buffer) {
        for (const id of views.keys()) {
          if (views.get(id).hook.el.dataset.buffer === a.buffer) return id;
        }
        throw new Error(`no native view shows ${a.buffer}`);
      }
      const first = views.keys().next();
      if (first.done) throw new Error("no native view is open");
      return first.value;
    };
    // an expression, through the async path: the plain evaluate gives no
    // answer on some pages (LinkedIn's sign-in wall)
    const evalIn = async (id, js) => runIn(id, `return (${js});`);
    const clickAt = async (id, a) => {
      let at = { x: a.x, y: a.y };
      if (a.ref !== undefined && a.ref !== null) {
        at = await evalIn(id, CENTER_JS(a.ref));
        if (!at) throw new Error(`element ${a.ref} is gone: read the page again`);
      }
      const since = await tauri.invoke("web_click", { id, x: at.x, y: at.y, count: a.count || 1, mods: a.mods || [] });
      const page = await settle(id, at.leave, since);
      return Object.assign({ x: at.x, y: at.y }, page || {});
    };
    // back, forward, reload: the address changes, or a new page loads
    const go = async (id, action) => {
      const from = action === "reload" ? null : await evalIn(id, "location.href").catch(() => null);
      const since = await tauri.invoke("web_go", { id, action });
      if (action === "reload") {
        await tauri.invoke("web_settle", { id, ms: 20000, since }).catch(() => null);
        return (await settle(id)) || true;
      }
      // no history that way: the address never leaves, so a short cap
      return (await settle(id, from, since, 3000)) || true;
    };
    const ops = {
      views: async () => [...views.entries()].map(([id, v]) => ({ id, buffer: v.hook.el.dataset.buffer, url: v.hook.el.dataset.url })),
      // the windows pages opened (a sign-in); drive one with 'view LABEL
      popups: async () => (await tauri.invoke("web_popups")).map(([id, url]) => ({ id, url })),
      read: async (id) => evalIn(id, READ_JS),
      eval: async (id, a) => evalIn(id, a.js),
      click: async (id, a) => clickAt(id, a),
      type: async (id, a) => {
        if (a.ref !== undefined && a.ref !== null) await clickAt(id, a);
        if (a.clear) {
          await tauri.invoke("web_keys", { id, key: "a", mods: ["cmd"] });
          await tauri.invoke("web_keys", { id, key: "Backspace" });
        }
        await tauri.invoke("web_keys", { id, text: String(a.text || "") });
        if (a.submit) await tauri.invoke("web_keys", { id, key: "Enter" });
        return (await settle(id)) || true;
      },
      key: async (id, a) => { await tauri.invoke("web_keys", { id, key: a.key, mods: a.mods || [] }); return (await settle(id)) || true; },
      run: async (id, a) => runIn(id, a.body, a.ms),
      wait: async (id, a) => runIn(id, WAIT_BODY(a), (Number(a.ms) || 10000) + 2000),
      scroll: async (id, a) => evalIn(id, SCROLL_JS(a)),
      goto: async (id, a) => { await tauri.invoke("web_navigate", { id, url: a.url }); return (await settle(id)) || true; },
      back: async (id) => go(id, "back"),
      forward: async (id) => go(id, "forward"),
      reload: async (id) => go(id, "reload"),
      settle: async (id, a) => { await tauri.invoke("web_settle", { id, ms: a.ms || 10000 }); return true; },
      snapshot: async (id, a) => tauri.invoke("web_snapshot", { id, path: a.path })
    };
    const runOp = async (msg) => {
      if (!tauri) throw new Error("this client is not the desktop app");
      const fn = ops[msg.op];
      if (!fn) throw new Error(`unknown op ${msg.op}`);
      const a = msg.args || {};
      return fn(msg.op === "views" || msg.op === "popups" ? null : viewFor(a), a);
    };

    return {
      native: !!tauri,
      // one browser-use op from Scheme; REPLY gets { req, ok, value } with
      // value as JSON text, or the error message when ok is false
      op(msg, reply) {
        runOp(msg).then(
          (v) => reply({ req: msg.req, ok: true, value: JSON.stringify(v === undefined ? null : v) }),
          (e) => reply({ req: msg.req, ok: false, value: String((e && e.message) || e) })
        );
      },
      // a view loaded a page (main.rs page_loaded): the buffer follows it
      loaded(id, url, title) {
        const v = views.get(id);
        if (v) v.hook.pushEvent("native_web_loaded", { buffer: v.hook.el.dataset.buffer, url, title: title || "" });
      },
      add(hook) {
        views.set(hook.el.id, { hook, last: null });
        hook.ro = new ResizeObserver(sync);
        hook.ro.observe(hook.el);
        sync();
      },
      remove(hook) {
        if (hook.ro) hook.ro.disconnect();
        views.delete(hook.el.id);
        invoke("web_close", { id: hook.el.id });
      },
      sync,
      go(id, action) { if (tauri) invoke("web_go", { id, action }); },
      // cookies as Chrome's DevTools gives them; the shell writes them to
      // the store every native view shares, and reloads the open views
      setCookies(cookies) {
        if (!tauri || !Array.isArray(cookies)) return;
        tauri.invoke("web_set_cookies", { cookies })
          .then((n) => {
            console.info("native web: set", n, "cookies");
            for (const id of views.keys()) invoke("web_go", { id, action: "reload" });
          })
          .catch((e) => console.warn("native web: web_set_cookies", e));
      }
    };
  })();

  const Hooks = {
    // The frame header wears this daemon's logo (Compos.Ui.Logo); the tab's
    // icon follows it, so each daemon's tab says which daemon it is.
    Logo: {
      mounted() { this.sync(); },
      updated() { this.sync(); },
      sync() {
        const src = this.el.getAttribute("src");
        document.querySelectorAll('link[rel="icon"], link[rel="apple-touch-icon"]').forEach((l) => {
          if (l.getAttribute("href") !== src) l.setAttribute("href", src);
        });
        if (src !== this.drawn) this.drawIcon(src);
      },
      // An installed app's icon must be a PNG, and a tinted logo is an SVG:
      // draw it at 512px and hand it to the daemon (Compos.Ui.Logo.store_icon),
      // whose manifest then names it.
      drawIcon(src) {
        this.drawn = src;
        const v = new URL(src, location.href).searchParams.get("v");
        if (!v) return;
        const img = new Image();
        img.onload = () => {
          const c = document.createElement("canvas");
          c.width = c.height = 512;
          c.getContext("2d").drawImage(img, 0, 0, 512, 512);
          try {
            const data = c.toDataURL("image/png").split(",")[1];
            this.pushEvent("logo_icon", { v, data });
          } catch (_) {}
        };
        img.src = src;
      },
    },
    // Top-left compos menu: anchor directly below the wordmark, support
    // click-to-toggle submenus on touch/trackpad, clamp submenu height to
    // the viewport, and close on Escape.
    AppMenu: {
      mounted() {
        this.place();
        // the menu takes the focus for the keyboard walk and gives it back
        this._back = document.activeElement;
        this.focusFirst();
        // the keyboard walks an open menu: up and down step the items,
        // RET runs one, right enters a submenu or steps to the next title,
        // left leaves a submenu or steps to the previous title
        this._onKey = (e) => {
          const ctrl = e.ctrlKey && !e.altKey && !e.metaKey;
          const plain = !e.ctrlKey && !e.altKey && !e.metaKey;
          const move =
            (plain && e.key === "ArrowDown") || (ctrl && e.key === "n") ? "down" :
            (plain && e.key === "ArrowUp") || (ctrl && e.key === "p") ? "up" :
            (plain && e.key === "ArrowRight") || (ctrl && e.key === "f") ? "right" :
            (plain && e.key === "ArrowLeft") || (ctrl && e.key === "b") ? "left" :
            plain && e.key === "Enter" ? "run" :
            (plain && e.key === "Escape") || (ctrl && e.key === "g") ? "close" : null;
          // a printable key narrows the items, DEL takes one back
          const typed = !move && !e.ctrlKey && !e.altKey && !e.metaKey && e.key.length === 1;
          const del = !move && plain && e.key === "Backspace";
          if (!move && !typed && !del) return;
          e.preventDefault();
          e.stopPropagation();
          if (typed) this.narrow(this._q + e.key);
          else if (del) this.narrow(this._q.slice(0, -1));
          else if (move === "close" && this._q) this.narrow("");
          else if (move === "close") this.pushEvent("app_menu_close", {});
          else this.walk(move);
        };
        this._q = "";
        window.addEventListener("keydown", this._onKey, true);
        // while a menu-bar menu is open, pointing at another title opens its menu
        this._onBarOver = (e) => {
          const t = e.target.closest(".echo-bar .ml-menu-title");
          if (!t || t.classList.contains("open")) return;
          if (!document.querySelector(".echo-bar .ml-menu-title.open")) return;
          this.pushEvent("menu_bar_open", { id: t.getAttribute("phx-value-id") });
        };
        document.addEventListener("mouseover", this._onBarOver);
        this._onClick = (e) => {
          const btn = e.target.closest(".app-menu-parent");
          if (!btn || !this.el.contains(btn)) return;
          e.preventDefault();
          e.stopPropagation();
          const branch = btn.closest(".app-menu-branch");
          const wasOpen = branch.classList.contains("open");
          this.el.querySelectorAll(".app-menu-branch.open").forEach((b) => b.classList.remove("open"));
          if (!wasOpen) {
            branch.classList.add("open");
            this.clampSubmenu(branch);
          }
        };
        this._onOver = (e) => {
          const branch = e.target.closest(".app-menu-branch");
          if (branch && this.el.contains(branch)) {
            this.el.querySelectorAll(".app-menu-branch.open").forEach((b) => {
              if (b !== branch) b.classList.remove("open");
            });
            this.clampSubmenu(branch);
          }
        };
        this.el.addEventListener("click", this._onClick);
        this.el.addEventListener("mouseover", this._onOver);
      },
      updated() {
        this.place();
        // a patch drops the misses: mark them again for the query
        if (this._q) this.narrow(this._q, true);
        this.focusFirst();
      },
      // Q narrows the menu as the minibuffer narrows: every word of Q is
      // in the label, in any order. KEEP leaves the focus where it is.
      narrow(q, keep) {
        this._q = q;
        const words = q.toLowerCase().split(/\s+/).filter(Boolean);
        this.el.classList.toggle("filtering", words.length > 0);
        let line = this.el.querySelector(":scope > .app-menu-query");
        if (q && !line) {
          line = document.createElement("div");
          line.className = "app-menu-query";
          this.el.prepend(line);
        }
        if (line) { if (q) line.textContent = q; else line.remove(); }
        this.el.querySelectorAll(".app-menu-item").forEach((b) => {
          const label = (b.querySelector(".app-menu-label")?.textContent || "").toLowerCase();
          b.toggleAttribute("data-miss", words.length > 0 && !words.every((w) => label.includes(w)));
        });
        this.el.querySelectorAll(".app-menu-branch").forEach((br) => {
          br.toggleAttribute("data-miss", words.length > 0 && !br.querySelector(".app-menu-item:not([data-miss])"));
        });
        if (!keep) {
          const first = this.items(this.el)[0];
          if (first) first.focus({ preventScroll: true });
        }
      },
      // a new menu (SPC f, or left and right) starts on its first item
      focusFirst() {
        if (this.el.contains(document.activeElement)) return;
        const first = this.items(this.el)[0];
        if (first) first.focus({ preventScroll: true });
      },
      // the buttons of the list that holds the focus: the open submenu,
      // else the menu itself
      items(list) {
        if (this._q) return Array.from(this.el.querySelectorAll(".app-menu-item:not([data-miss])"));
        return Array.from(list.children).flatMap((c) =>
          c.matches(".app-menu-item") ? [c] :
          c.matches(".app-menu-branch") ? [c.querySelector(":scope > .app-menu-parent")] : []);
      },
      walk(move) {
        const cur = document.activeElement && this.el.contains(document.activeElement) &&
          document.activeElement.closest(".app-menu-item, .app-menu-parent");
        const list = this._q ? this.el : cur ? cur.closest(".app-submenu, nav.app-menu") : this.el;
        const items = this.items(list);
        const at = cur ? items.indexOf(cur) : -1;
        const branch = cur && cur.matches(".app-menu-parent") ? cur.closest(".app-menu-branch") : null;
        if (move === "down" || move === "up") {
          if (!items.length) return;
          const n = move === "down" ? (at + 1) % items.length : (at <= 0 ? items.length - 1 : at - 1);
          items[n].focus();
        } else if (move === "run") {
          if (!cur) return;
          if (branch) this.openBranch(branch);
          else cur.click();
        } else if (move === "right" && branch) {
          this.openBranch(branch);
        } else if (move === "left" && list !== this.el) {
          const owner = list.closest(".app-menu-branch");
          owner.classList.remove("open");
          owner.querySelector(":scope > .app-menu-parent").focus();
        } else if (move === "right" || move === "left") {
          const titles = Array.from(document.querySelectorAll(".echo-bar .ml-menu-title"));
          const open = titles.findIndex((t) => t.classList.contains("open"));
          if (open < 0) return;
          const next = titles[(open + (move === "right" ? 1 : titles.length - 1)) % titles.length];
          if (cur) cur.blur();
          this.narrow("", true);
          this.pushEvent("menu_bar_open", { id: next.getAttribute("phx-value-id") });
        }
      },
      openBranch(branch) {
        this.el.querySelectorAll(".app-menu-branch.open").forEach((b) => { if (b !== branch) b.classList.remove("open"); });
        branch.classList.add("open");
        this.clampSubmenu(branch);
        const first = this.items(branch.querySelector(":scope > .app-submenu"))[0];
        if (first) first.focus();
      },
      destroyed() {
        const back = this._back;
        if (back && back.isConnected && back.focus &&
            (!document.activeElement || document.activeElement === document.body)) {
          back.focus({ preventScroll: true });
        }
        if (this._onKey) window.removeEventListener("keydown", this._onKey, true);
        if (this._onBarOver) document.removeEventListener("mouseover", this._onBarOver);
        if (this._onClick) this.el.removeEventListener("click", this._onClick);
        if (this._onOver) this.el.removeEventListener("mouseover", this._onOver);
      },
      place() {
        // under the open menu-bar title, else under the compos wordmark
        const title = document.querySelector(".echo-bar .ml-menu-title.open");
        const trigger = title || document.querySelector(".echo-bar .ml-wordmark");
        if (!trigger) return;
        // a menu-bar menu leaves the bar clickable: the backdrop starts under
        // it, so one click on another title opens that menu
        const backdrop = document.querySelector(".app-menu-backdrop");
        if (backdrop) backdrop.style.top = title ? Math.round(trigger.getBoundingClientRect().bottom) + "px" : "";
        const r = trigger.getBoundingClientRect();
        this.el.style.top = Math.round(r.bottom) + "px";
        this.el.style.left = Math.max(0, Math.round(r.left)) + "px";
      },
      clampSubmenu(branch) {
        const sub = branch.querySelector(":scope > .app-submenu");
        if (!sub) return;
        sub.style.top = "-4px";
        requestAnimationFrame(() => {
          const sr = sub.getBoundingClientRect();
          const overflow = sr.bottom - (window.innerHeight - 12);
          if (overflow > 0) {
            const br = branch.getBoundingClientRect();
            const maxShift = Math.max(0, br.top - 8);
            sub.style.top = (-4 - Math.min(overflow, maxShift)) + "px";
          }
        });
      },
    },
    Terminal: {
      mounted() {
        if (!window.Terminal || !window.FitAddon) {
          this.el.textContent = "Terminal assets did not load.";
          return;
        }

        // The terminal wears the editor's theme. Every colour is a face:
        // `terminal', `terminal-cursor', `terminal-select' and the sixteen
        // `ansi-color-*' faces, read here as the pane's computed variables.
        // A theme names them; this hook only reads them.
        // The frame carries a CSS zoom (the `ui' face writes --ui-zoom, and a
        // buffer may scale its text again). xterm measures the cell in real
        // pixels and draws into a canvas it sizes itself, so under a zoom it
        // counts the wrong number of rows and the text sits below the top of
        // the pane. The pane cancels every zoom it sits under and puts the
        // same factor on the font size: the terminal reads at the editor's
        // scale and fits the pane exactly.
        this.zoom = () => {
          let z = 1;
          for (let n = this.el.parentElement; n; n = n.parentElement) {
            const v = parseFloat(getComputedStyle(n).zoom);
            if (v > 0 && v !== 1) z *= v;
          }
          return z;
        };
        this.resolveColor = (raw, fallback) => {
          const val = raw || fallback;
          if (!val) return fallback;
          if (/^#([0-9a-f]{3}|[0-9a-f]{6})$/i.test(val) || /^rgba?\(/i.test(val)) return val;
          const host = this.el.closest(".window") || document.body;
          if (!this._colorProbe || !this._colorProbe.isConnected) {
            this._colorProbe = document.createElement("span");
            this._colorProbe.style.cssText =
              "position:absolute;visibility:hidden;pointer-events:none;width:0;height:0";
            host.appendChild(this._colorProbe);
          }
          this._colorProbe.style.color = "";
          this._colorProbe.style.color = val;
          const resolved = getComputedStyle(this._colorProbe).color;
          return (resolved && /^rgba?\(/i.test(resolved)) ? resolved : fallback;
        };
        const contrastFg = (cssColor, fallback) => {
          const m = cssColor && cssColor.match(/^rgba?\(\s*(\d+),\s*(\d+),\s*(\d+)/i);
          let r, g, b;
          if (m) { r = +m[1]; g = +m[2]; b = +m[3]; }
          else if (cssColor && /^#[0-9a-f]{6}$/i.test(cssColor)) {
            r = parseInt(cssColor.slice(1, 3), 16);
            g = parseInt(cssColor.slice(3, 5), 16);
            b = parseInt(cssColor.slice(5, 7), 16);
          } else if (cssColor && /^#[0-9a-f]{3}$/i.test(cssColor)) {
            r = parseInt(cssColor[1] + cssColor[1], 16);
            g = parseInt(cssColor[2] + cssColor[2], 16);
            b = parseInt(cssColor[3] + cssColor[3], 16);
          } else return fallback;
          const lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
          return lum > 0.55 ? "#111111" : "#f5f5f5";
        };
        this.look = () => {
          const zoom = this.zoom();
          this.el.style.zoom = 1 / zoom;
          const styles = getComputedStyle(this.el.closest(".window"));
          const v = (name, fallback) => styles.getPropertyValue(name).trim() || fallback;
          const c = (name, fallback) => this.resolveColor(v(name, ""), fallback);
          const ansi = (name, fallback) => c("--ansi-color-" + name + "-fg", fallback);
          const bg = c("--terminal-bg", "#111318");
          const fg = c("--terminal-fg", "#e6e1d8");
          const selBg = this.resolveColor(
            v("--terminal-select-bg", "") || v("--region-bg", ""),
            "#36405a"
          );
          const selFgRaw = v("--terminal-select-fg", "");
          const selFg = selFgRaw ? this.resolveColor(selFgRaw, fg) : contrastFg(selBg, fg);
          return {
            // the theme's font first, then fonts that carry the symbols
            // programs draw (Claude Code's arrows and boxes); without them a
            // glyph the first font lacks drew as a missing-glyph box
            // one line (a canvas's font string takes no line breaks), and the
            // generic monospace moves to the end of the fallbacks
            fontFamily: v("--terminal-family", "ui-monospace, Menlo")
              .replace(/\s+/g, " ").replace(/,\s*monospace\s*$/i, "") + TERMINAL_FALLBACK_FONTS,
            fontSize: (parseFloat(v("--terminal-size", "13px")) || 13) * zoom,
            theme: {
              background: bg,
              foreground: fg,
              cursor: c("--terminal-cursor-bg", "#d6b95e"),
              cursorAccent: bg,
              selectionBackground: selBg,
              selectionInactiveBackground: selBg,
              selectionForeground: selFg,
              black: ansi("black", "#1c1c1c"),
              red: ansi("red", "#cd3131"),
              green: ansi("green", "#0dbc79"),
              yellow: ansi("yellow", "#e5e510"),
              blue: ansi("blue", "#2472c8"),
              magenta: ansi("magenta", "#bc3fbc"),
              cyan: ansi("cyan", "#11a8cd"),
              white: ansi("white", "#e5e5e5"),
              brightBlack: ansi("bright-black", "#666666"),
              brightRed: ansi("bright-red", "#f14c4c"),
              brightGreen: ansi("bright-green", "#23d18b"),
              brightYellow: ansi("bright-yellow", "#f5f543"),
              brightBlue: ansi("bright-blue", "#3b8eea"),
              brightMagenta: ansi("bright-magenta", "#d670d6"),
              brightCyan: ansi("bright-cyan", "#29b8db"),
              brightWhite: ansi("bright-white", "#e5e5e5")
            }
          };
        };
        // The terminal is built for an engine: xterm.js, or Ghostty's own
        // in the browser (ghostty.js), the parser a Rex server runs. The
        // channel's join says which one the buffer asks for; a different
        // one replaces the first before the transcript plays.
        this.build = (kind) => {
          const G = window.GhosttyWeb;
          const ghostty = kind === "ghostty" && G && G.ready;
          if (this.term) {
            if (this.dataSub) { this.dataSub.dispose(); this.dataSub = null; }
            this.term.dispose();
            this.el.replaceChildren();
            this.webglAddon = null;
          }
          this.kind = ghostty ? "ghostty" : "xterm";
          this.el.dataset.renderer = this.kind;
          if (ghostty) {
            this.term = new G.Terminal({ cursorBlink: true, scrollback: 10000, ...this.look() });
            this.fitAddon = new G.FitAddon();
          } else {
            this.term = new window.Terminal({
              cursorBlink: true,
              scrollback: 10000,
              // Option is Meta, as in Emacs: Option-f reaches the shell as
              // M-f, not as the character the layout composes (macOS)
              macOptionIsMeta: true,
              macOptionClickForcesSelection: true,
              lineHeight: 1.15,
              ...this.look()
            });
            this.fitAddon = new window.FitAddon.FitAddon();
          }
          // the pane carries its terminal, so a console session can read what
          // the PTY drew: document.querySelector(".terminal-view").__term
          this.el.__term = this.term;
          this.term.loadAddon(this.fitAddon);
          this.term.open(this.el);
          // Ghostty measures its cell once, when it is made: before the
          // web font has loaded that is the fallback's narrower cell, so it
          // counted a column more than fits and cut a character off every
          // wrap. Measure again once the font is in, and fit (which sizes
          // the block on the server too).
          if (ghostty && this.term.canvas) {
            const term = this.term;
            term.canvas.addEventListener("mousedown", (e) => {
              if (e.button === 0 && e.detail === 3 && term.renderer) {
                const m = term.renderer.getMetrics();
                const r = term.canvas.getBoundingClientRect();
                const row = Math.max(0, Math.min(term.rows - 1, Math.floor((e.clientY - r.top) / m.height)));
                term.selectLines(row, row);
                const text = term.getSelection();
                if (text) copyText(text);
              }
            });
          }
          if (ghostty && document.fonts) {
            const term = this.term;
            const look = this.look();
            const again = () => {
              if (this.term !== term || !term.renderer) return;
              term.renderer.remeasureFont();
              this.fit();
            };
            document.fonts.load(look.fontSize + "px " + look.fontFamily).then(again, again);
            document.fonts.ready.then(again, again);
          }
          if (!ghostty && window.WebglAddon) {
            try {
              this.webglAddon = new window.WebglAddon.WebglAddon();
              this.webglAddon.onContextLoss(() => this.webglAddon.dispose());
              this.term.loadAddon(this.webglAddon);
            } catch (_) { this.webglAddon = null; }
          }
          if (this.attachKeys) this.attachKeys();
          if (this.channel) {
            this.dataSub = this.term.onData(data => {
              if (!this.replaying) this.channel.push("input", { data });
            });
          }
        };
        this.build("xterm");

        // The transcript replays into this terminal on every mount. It is raw
        // PTY bytes, wrapped at the width the PTY had when it wrote them, so
        // a terminal that is still 80 columns wide re-wraps every line and
        // leaves blank rows above the prompt. The pane is sized first, in
        // `connect' below, and only then does the channel join.
        this.connect = () => {
          this.socket = new Phoenix.Socket("/terminal", {});
          this.socket.connect();
          this.channel = this.socket.channel("terminal", { buffer: this.el.dataset.buffer });
          const write64 = (encoded, done) => {
            if (!encoded || !this.term) { if (done) done(); return; }
            const raw = atob(encoded);
            const bytes = Uint8Array.from(raw, c => c.charCodeAt(0));
            this.term.write(bytes, done);
          };
          // output that comes while the engine is being swapped waits for it
          this.channel.on("output", ({ data }) => {
            if (this.swapping) this.swapping.push(data); else write64(data);
          });
          this.channel.on("exit", ({ status }) => {
            this.term.write(`\r\n\x1b[90m[process exited: ${status}]\x1b[0m\r\n`);
          });
          this.channel.join()
            .receive("ok", ({ history, cols, rows, renderer }) => {
              const play = () => {
                // wear the PTY's size, replay, then take the pane's size back
                // a block shown again starts blank: nothing it drew before
                // stays under what the history draws. The reset goes in the
                // write queue (ESC c), ahead of the history: Ghostty's reset()
                // took effect after the history was written and wiped it.
                this.term.write("\x1bc");
                if (cols > 0 && rows > 0) this.term.resize(cols, rows);
                // the history holds old queries (OSC 11, cursor reports);
                // the terminal answers them again, and the shell would read
                // the answers as typed text. Send nothing while it replays.
                this.replaying = true;
                write64(history, () => { this.replaying = false; });
                this.fit();
              };
              const G = window.GhosttyWeb;
              if (renderer === "ghostty" && this.kind !== "ghostty" && G) {
                // Ghostty loads once per page; until then the output waits
                this.swapping = [];
                const go = () => {
                  const held = this.swapping || [];
                  this.swapping = null;
                  if (G.ready) this.build("ghostty");
                  play();
                  held.forEach((d) => write64(d));
                };
                G.loaded.then(go, go);
              } else {
                play();
              }
            })
            .receive("error", ({ reason }) => {
              this.term.write(`\r\n[terminal unavailable: ${reason}]\r\n`);
            });

          this.dataSub = this.term.onData(data => {
            if (!this.replaying) this.channel.push("input", { data });
          });
        };
        // the movement state: keys go to the editor until it arms editing
        const ownWin = this.el.closest(".window");
        this.editorSequence = !(ownWin?.classList.contains("active") && ownWin.dataset.editing === "true");
        this.claim = (owns) => {
          this.editorSequence = !owns;
          if (owns && document.hasFocus()) this.term.focus();
        };
        // A key the terminal gave the editor holds the keyboard for the
        // editor until the editor answers it. The redraw of C-x came before
        // its answer and gave the keys back, so the b of C-x b reached the
        // shell. A prefix the editor still waits on holds it too.
        this.held = 0;
        this.ownsKeys = () => {
          const win = this.el.closest(".window");
          return !document.querySelector(".mb-panel, .which-key, .transient-panel") &&
            !document.querySelector(".windows")?.dataset.pending &&
            !!win?.classList.contains("active") && win.dataset.editing === "true";
        };
        this.keyboardOwnerH = (event) => {
          if (this.held > 0) return;
          const owner = event.detail && event.detail.terminal;
          this.claim(owner === this.el.id);
        };
        window.addEventListener("compos:keyboard-owner", this.keyboardOwnerH);
        // true: the terminal takes the key; false: the editor or the browser does
        this.keyH = (e) => {
          if (e.metaKey && !e.ctrlKey && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "c" && this.term.hasSelection()) {
            e.preventDefault();
            if (e.type === "keydown") copyText(this.term.getSelection());
            return false;
          }

          const spec = keySpec(e);
          // Browser commands remain browser commands. Returning false
          // without preventing the event lets Cmd-R/L/T/W and native
          // clipboard handling continue outside xterm.
          if (spec === null && e.metaKey) return false;
          const editorOpen = !!document.querySelector(
            ".mb-panel, .which-key, .transient-panel"
          );
          // the mode's focus key, as the title shows it, gives the keyboard back
          const focusKey = this.el.closest(".window")
            ?.querySelector(".dash-state-mark[data-focus-key]")?.dataset.focusKey;
          // the Cmd chords are the editor's: the Cmd-arrows leave the
          // terminal for the next window while it has the keyboard
          const editorEntry = spec === focusKey || spec?.startsWith("s-") ||
            ["C-x", "M-x", "M-?", "C-g", "C-`", "M-`", "C-M-`", "M-<", "M->"].includes(spec);
          // Shift and the page keys walk the scrollback while typing, as
          // in a terminal; typing again goes back to the prompt
          const page = { "S-<prior>": -1, "S-<next>": 1 }[spec];
          const edge = { "S-<home>": "top", "S-<end>": "bottom" }[spec];
          if (!this.editorSequence && !editorOpen && (page || edge)) {
            e.preventDefault();
            if (e.type === "keydown") {
              if (page) this.term.scrollPages(page);
              else if (edge === "top") this.term.scrollToTop();
              else this.term.scrollToBottom();
            }
            return false;
          }
          if (spec && (this.editorSequence || editorOpen || editorEntry)) {
            e.preventDefault();
            // xterm asks on keyup and keypress too: one key is one push
            if (e.type !== "keydown") return false;
            this.editorSequence = true;
            this.held++;
            Telem.push(this, "key", { k: spec }, () => {
              this.held = Math.max(0, this.held - 1);
              if (this.held === 0) this.claim(this.ownsKeys());
            });
            return false;
          }
          return true;
        };
        // xterm.js asks whether it may take the key (false: no);
        // ghostty-web asks whether the key was taken (true: yes). Ghostty
        // also sends an Option chord as the character the layout composes,
        // so a chord it would take goes out here as Meta: ESC and the key
        // the chord is on, as xterm's macOptionIsMeta sends it.
        this.attachKeys = () => {
          if (this.kind !== "ghostty") {
            this.term.attachCustomKeyEventHandler(this.keyH);
            return;
          }
          this.term.attachCustomKeyEventHandler((e) => {
            if (!this.keyH(e)) return true;
            if (e.altKey && !e.ctrlKey && !e.metaKey) {
              const base = baseKey(e);
              if (base && base.length === 1) {
                e.preventDefault();
                if (e.type === "keydown" && !this.replaying && this.channel) {
                  this.channel.push("input", { data: "\x1b" + base });
                }
                return true;
              }
            }
            return false;
          });
        };
        this.attachKeys();

        this.fit = () => {
          if (!this.term || !this.fitAddon) return;
          // a zoom change is a font change as well as a size change
          const z = this.zoom();
          if (z !== this.zoomWas) {
            this.zoomWas = z;
            this.retheme();
            return;
          }
          this.fitAddon.fit();
          if (this.channel) {
            this.channel.push("resize", { cols: this.term.cols, rows: this.term.rows });
          }
        };
        this.observer = new ResizeObserver(() => {
          cancelAnimationFrame(this.fitFrame);
          this.fitFrame = requestAnimationFrame(this.fit);
        });
        this.observer.observe(this.el);

        // The editor's scroll commands reach the terminal as the window's
        // scroll request, a generation and the lines: C-v, M-v and M-<down>
        // from the other window walk the scrollback the browser holds.
        this.scrollWas = this.el.dataset.scroll;
        this.scrollObserver = new MutationObserver(() => {
          const req = this.el.dataset.scroll;
          if (!req || req === this.scrollWas || !this.term) return;
          this.scrollWas = req;
          const lines = parseInt(req.split(":")[1], 10);
          if (lines) this.term.scrollLines(lines);
        });
        this.scrollObserver.observe(this.el, { attributes: true, attributeFilter: ["data-scroll"] });

        // A theme change rewrites the face stylesheet. Nothing else writes
        // a <style> element, so this observer fires once per theme change,
        // and the terminal reads its colours again.
        this.retheme = () => {
          if (!this.term) return;
          const look = this.look();
          let fontChanged = false;
          if (this.term.options.fontFamily !== look.fontFamily) {
            this.term.options.fontFamily = look.fontFamily;
            fontChanged = true;
          }
          if (this.term.options.fontSize !== look.fontSize) {
            this.term.options.fontSize = look.fontSize;
            fontChanged = true;
          }
          if (this.kind === "ghostty" && this.term.renderer) {
            this.term.renderer.theme = { ...this.term.renderer.theme, ...look.theme };
            if (this.term.wasmTerm) {
              this.term.renderer.render(this.term.wasmTerm, true, this.term.viewportY || 0, this.term, this.term.scrollbarOpacity);
            }
          } else {
            this.term.options.theme = look.theme;
          }
          if (fontChanged) this.fit();
        };
        this.themeObserver = new MutationObserver(() => {
          cancelAnimationFrame(this.themeFrame);
          this.themeFrame = requestAnimationFrame(this.retheme);
        });
        document.querySelectorAll("style").forEach((s) =>
          this.themeObserver.observe(s, {
            childList: true, characterData: true, subtree: true
          }));
        requestAnimationFrame(() => {
          // width first, transcript second
          this.fit();
          this.connect();
          const win = this.el.closest(".window");
          const active = win?.classList.contains("active") && win.dataset.editing === "true";
          const editorOpen = document.querySelector(
            ".mb-panel, .which-key, .transient-panel"
          );
          if (active && !editorOpen && document.hasFocus()) this.term.focus();
        });
      },
      destroyed() {
        if (this.observer) this.observer.disconnect();
        if (this.scrollObserver) this.scrollObserver.disconnect();
        if (this.themeObserver) this.themeObserver.disconnect();
        cancelAnimationFrame(this.themeFrame);
        if (this.dataSub) this.dataSub.dispose();
        window.removeEventListener("compos:keyboard-owner", this.keyboardOwnerH);
        if (this.channel) this.channel.leave();
        if (this.socket) this.socket.disconnect();
        if (this.term) this.term.dispose();
        if (this._colorProbe) { this._colorProbe.remove(); this._colorProbe = null; }
        cancelAnimationFrame(this.fitFrame);
      }
    },
    // A preview draws inside an iframe, so the keyboard cannot
    // reach it the way it reaches a line window: the daemon moves
    // the window's pixel offset and this hook applies it. The
    // wheel still works on its own, so report where the reader
    // left the page — the offset survives a refresh and a restart
    // the same way a line window's does.
    PreviewScroll: {
      mounted() {
        // seed lastPt so a restored offset wins on mount: the
        // cursor pulls the view only when point MOVES after that
        this.lastPt = this.el.dataset.pt;
        this.lastAnchor = this.el.dataset.anchor;
        this.lastDoc = null;
        this.onLoad = () => {
          this.lastDoc = null;
          this.syncDoc();
          this.applyScale();
          this.attach();
          // the document is only now scrollable: put the reader's
          // saved offset back, the same as a line window does
          this.apply();
          if (window.composRemeasure) window.composRemeasure();
        };
        this.el.addEventListener("load", this.onLoad);
        this.syncDoc();
        this.applyScale();
        this.attach();
        this.apply();
      },
      updated() {
        this.syncDoc();
        this.applyScale();
        this.attach();
        this.apply();
        this.selectRegion();
      },
      destroyed() {
        this.el.removeEventListener("load", this.onLoad);
        clearTimeout(this.timer);
      },
      // same-origin, but the document is absent until it loads
      doc() {
        try { return this.el.contentDocument; } catch (e) { return null; }
      },
      // Assigning iframe.srcdoc navigates the frame, even when its
      // LiveView id is stable. Markdown includes the point marker,
      // so that used to reload and visibly blank the writing surface
      // on every cursor move. Ship the document as inert base64 and
      // replace the existing document tree synchronously instead.
      syncDoc() {
        const encoded = this.el.dataset.doc || "";
        if (encoded === this.lastDoc) return;
        const d = this.doc();
        if (!d) return;
        let html;
        try {
          const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
          html = new TextDecoder().decode(bytes);
        } catch (_) { return; }

        // Moving the caret used to rebuild the document: DOMParser
        // read 235kB, innerHTML read it again, and 5000 elements
        // laid out afresh - on every keystroke, and that was the
        // judder. When the page differs only in where the caret is,
        // move the caret. Every run of text says the source byte it
        // began at, so the caret's new home is a lookup.
        const caretOnly =
          this.lastHtml &&
          html.replace(CARET_RE, "") === this.lastHtml.replace(CARET_RE, "");

        if (caretOnly && this.placeCaret(d, this.el.dataset.pt)) {
          settleCaret(d);
          this.lastDoc = encoded;
          this.lastHtml = html;
          return;
        }

        const next = new DOMParser().parseFromString(html, "text/html");
        d.documentElement.innerHTML = next.documentElement.innerHTML;
        settleCaret(d);
        this.lastDoc = encoded;
        this.lastHtml = html;
      },

      // The buffer text scale. zoom on the iframe grows its box and
      // leaves the document inside at its own size, so the factor the
      // window style carries zooms the document's root instead.
      applyScale() {
        const d = this.doc();
        if (!d || !d.documentElement) return;
        const f = parseFloat(getComputedStyle(this.el).getPropertyValue("--text-scale-factor")) || 1;
        const want = f === 1 ? "" : String(f);
        if (d.documentElement.style.zoom !== want) d.documentElement.style.zoom = want;
      },

      // Put the caret at source byte POINT, in the run that owns it.
      // Answers false when the page cannot say where that is, and
      // the caller rebuilds instead.
      placeCaret(d, point) {
        const at = parseInt(point, 10);
        if (!Number.isFinite(at)) return false;

        // the old caret first, so the run it split is one text node
        removeCaret(d);

        let target = null;
        let within = 0;
        for (const run of d.querySelectorAll("span.s[data-s]")) {
          const start = parseInt(run.dataset.s, 10);
          if (!Number.isFinite(start) || start > at) continue;
          const len = utf8.encode(run.textContent).length;
          if (at <= start + len) { target = run; within = at - start; }
        }
        if (!target) return false;

        const node = target.firstChild;
        if (!node || node.nodeType !== 3) return false;

        // bytes to characters: the split has to fall on a character
        let chars = 0;
        let bytes = 0;
        const text = node.textContent;
        while (chars < text.length && bytes < within) {
          bytes += utf8.encode(text[chars]).length;
          chars += 1;
        }
        if (bytes !== within) return false;

        const caret = d.createElement("span");
        caret.className = "pt";
        const rest = node.splitText(chars);
        rest.parentNode.insertBefore(caret, rest);
        return true;
      },
      scroller() {
        const d = this.doc();
        return d && d.scrollingElement;
      },
      apply() {
        const s = this.scroller();
        if (!s) return;
        const want = parseInt(this.el.dataset.ctop || "0", 10);
        // The reader's scroll wins. The stored offset applies when the
        // editor asks for a new one, or the window shows another buffer,
        // and not on every redraw: a redraw between a scroll and its report
        // put the page back where it had been. The editor's echo of the
        // reader's own report asks for nothing.
        const buf = this.el.closest("c-preview")?.getAttribute("buffer");
        // another buffer in this window brings its own offset, and its
        // anchor is where it was left: that is no move to follow
        if (buf !== this.lastBuf) { this.lastBuf = buf; this.lastCtop = undefined; this.lastAnchor = this.el.dataset.anchor; }
        if (want !== this.lastCtop) {
          this.lastCtop = want;
          // a 2px slack stops the applied value from fighting the
          // wheel report that follows it
          if (want !== this.sentTop && Math.abs(s.scrollTop - want) > 2) s.scrollTop = want;
        }
        this.follow();
        this.followAnchor();
      },
      // An html page has no caret, but its parts are anchors (anchor.scm),
      // and the name of the one at point is the id of an element of the
      // page. When point moves to another part, bring that element to the
      // top, the same way follow() brings in the .pt span.
      followAnchor() {
        const name = this.el.dataset.anchor;
        this.markAnchor(name);
        if (name === this.lastAnchor) return;
        this.lastAnchor = name;
        if (!name) return;
        const d = this.doc();
        const el = d && d.getElementById(name);
        const s = this.scroller();
        if (!el || !s) return;
        // the frame's own scroller only: scrollIntoView would move the
        // editor around the frame too
        s.scrollTop += el.getBoundingClientRect().top;
      },
      // An html page whose parts are anchors: when the reader scrolls, the
      // part whose top has reached the top of the view becomes the part at
      // point, as on a block page. The parts are the outermost elements
      // with an id; the source line of each is where its id is written.
      followScroll() {
        if (this.el.dataset.rm !== "html") return;
        const d = this.doc();
        if (!d) return;
        const parts = [...d.querySelectorAll("body [id]")]
          .filter(e => !(e.parentElement && e.parentElement.closest("[id]")));
        if (parts.length < 2) return;
        let pick = null;
        for (const e of parts) {
          if (e.getBoundingClientRect().top <= 8) pick = e; else break;
        }
        if (!pick) pick = parts[0];
        if (pick.id === this.el.dataset.anchor || pick.id === this.lastAnchor) return;
        const encoded = this.el.dataset.doc || "";
        if (this.srcDoc !== encoded) {
          try {
            this.srcHtml = new TextDecoder().decode(Uint8Array.from(atob(encoded), c => c.charCodeAt(0)));
            this.srcDoc = encoded;
          } catch (_) { return; }
        }
        const i = this.srcHtml.indexOf('id="' + pick.id + '"');
        if (i < 0) return;
        const line = this.srcHtml.slice(0, i).split("\n").length;
        // point follows the page here: the echo must not scroll it back
        this.lastAnchor = pick.id;
        this.markAnchor(pick.id);
        this.pushEvent("block_point", { win: parseInt(this.el.dataset.win, 10), line: line });
      },
      // the element of the part at point carries .anchor-current, so the
      // page's own css can show which part that is; a new document is
      // marked again on its first apply
      markAnchor(name) {
        const d = this.doc();
        if (!d) return;
        const old = d.querySelector(".anchor-current");
        const el = name ? d.getElementById(name) : null;
        if (old === el) return;
        if (old) old.classList.remove("anchor-current");
        if (el) el.classList.add("anchor-current");
      },
      // an edit in a markdown preview lands at point, and the
      // rendered page shows point as the .pt span. When point
      // moved, bring the span into view; a wheel scroll or a
      // restored offset stays where the reader put it.
      follow() {
        const pt = this.el.dataset.pt;
        if (pt === undefined || pt === this.lastPt) return;
        this.lastPt = pt;
        const d = this.doc();
        const el = d && d.querySelector(".pt");
        const s = this.scroller();
        if (el && s) {
          // The new document tree may not have layout yet. Defer the
          // measurement until the frame paints, then center point in
          // the iframe's own scrollport.
          // While point is on the page, do not scroll at all: a
          // reader who moves down one line expects the page to hold
          // still, and centring on every move threw the document
          // half a page at a time. When point leaves the page, put
          // it back in the MIDDLE, so there is a screenful of what
          // comes next rather than one line of it.
          //
          // That is what Emacs does by default, and it is the one
          // rule: the motion handler used to make its own room by a
          // different measure, and which of the two you got depended
          // on the numbers.
          const reveal = () => {
            const current = this.doc();
            const marker = current && current.querySelector(".pt");
            const scroll = this.scroller();
            if (!marker || !scroll) return;
            // reading hides the caret: measure the run that holds it
            const box = marker.getClientRects().length ? marker : marker.parentElement;
            const r = box.getBoundingClientRect();
            const h = this.el.clientHeight;
            const edge = Math.min(48, h / 8);

            if (r.top >= edge && r.bottom <= h - edge) return;
            // point that lands on a heading off the page is a jump to its
            // section, and a section starts at the top
            const heading = box.closest("h1,h2,h3,h4,h5,h6");
            if (heading) {
              scroll.scrollTop = Math.max(0, scroll.scrollTop + heading.getBoundingClientRect().top - edge);
              return;
            }

            scroll.scrollTop = Math.max(
              0,
              scroll.scrollTop + r.top - h / 2 + r.height / 2
            );
          };
          requestAnimationFrame(() => requestAnimationFrame(reveal));
        }
        this.selectRegion();
      },
      selectRegion() {
        const d = this.doc();
        const w = this.el.contentWindow;
        const pt = d && d.querySelector(".pt");
        const mk = d && d.querySelector(".mk");
        if (!pt || !mk) {
          if (w && w.CSS && w.CSS.highlights) w.CSS.highlights.delete("region");
          return;
        }
        const range = d.createRange();
        const markFirst = !!(mk.compareDocumentPosition(pt) & Node.DOCUMENT_POSITION_FOLLOWING);
        if (markFirst) {
          range.setStartAfter(mk);
          range.setEndBefore(pt);
        } else {
          range.setStartAfter(pt);
          range.setEndBefore(mk);
        }
        // the iframe never has keyboard focus, and Chrome does not
        // paint a selection in an unfocused document — an isearch
        // match was invisible until RET. The highlight API paints
        // regardless of focus; the selection stays as the fallback.
        if (w && w.CSS && w.CSS.highlights && w.Highlight) {
          w.CSS.highlights.set("region", new w.Highlight(range));
        } else {
          const selection = d.getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
        }
      },
      attach() {
        const d = this.doc();
        if (!d) return;
        const pt = d.querySelector(".pt");
        if (pt) {
          const active = this.el.closest(".window")?.classList.contains("active");
          // a window that does not own the keyboard draws the caret
          // idle, never nothing: point is still somewhere, and the
          // reader still has to see where
          pt.style.visibility = "visible";
          pt.classList.toggle("idle", !(document.hasFocus() && active));
        }
        this.apply();
        this.selectRegion();
        // syncDoc keeps the same Document object, so document-level
        // listeners survive its tree replacement and must not stack.
        if (this.wired === d) return;
        this.wired = d;
        // Markdown carries exact source offsets. HTML falls back to
        // matching the clicked text. Both use the normal editor input
        // path, so read-only remains the only edit permission.
        if (["markdown", "html"].includes(this.el.dataset.rm)) {
          // Text the renderer added — a code block's head, an embed
          // card — names no source position. A caret there matches
          // its short label text anywhere in the file, so it must
          // not move point.
          const chromeNode = (node) => isChrome(node);
          // A link is the page's own button: the frame must not
          // navigate to it (the document here is a render, not a
          // site). The href goes to the daemon, which decides what
          // the link means. An in-page anchor keeps the browser's
          // own scroll.
          const linkAt = (e) => {
            const t = e.target;
            const a = t && t.closest && t.closest("a[href]");
            if (!a) return null;
            const href = a.getAttribute("href") || "";
            if (href === "") return null;
            // the browser scrolls to an id the page still has; a page drawn
            // from Markdown keeps none, and the editor finds the section
            if (href.startsWith("#")) {
              let id = href.slice(1);
              try { id = decodeURIComponent(id); } catch (_) {}
              return d.getElementById(id) ? null : href;
            }
            return href;
          };
          // the click only cancels the navigation: the mousedown
          // below already sent the link, because moving point
          // re-renders the document and the anchor dies with it
          d.addEventListener("click", (e) => {
            if (linkAt(e)) e.preventDefault();
          }, true);
          d.addEventListener("mousedown", (e) => {
            // Only the left button moves point. A right click keeps
            // the region for the copy that follows it.
            if (e.button !== 0) return;
            // a link answers the click itself: it must not also
            // move point, or the re-render kills the anchor first
            const href = linkAt(e);
            if (href) {
              e.preventDefault();
              this.pushEvent(e.shiftKey ? "preview_link_to_group" : "preview_link", {
                win: parseInt(this.el.dataset.win, 10),
                href: href
              });
              return;
            }
            // A generated response is atomic to the editor cursor,
            // but its prose remains ordinary browser-selectable text.
            // Do not patch the iframe on mousedown or a drag would
            // lose its native selection halfway through.
            if (e.target.closest && e.target.closest(".llm-response")) return;
            const c = d.caretRangeFromPoint
              ? d.caretRangeFromPoint(e.clientX, e.clientY)
              : d.caretPositionFromPoint && d.caretPositionFromPoint(e.clientX, e.clientY);
            // a click with no text under it still selects this window:
            // the iframe takes the keyboard either way, and a key must act
            // in the window you clicked, not the one selected before
            const selectOnly = () =>
              this.pushEvent("mouse", { win: parseInt(this.el.dataset.win, 10) });
            if (!c) return selectOnly();
            const node = c.startContainer || c.offsetNode;
            if (!node || node.nodeType !== 3) return selectOnly();
            if (chromeNode(node)) return selectOnly();
            const off = c.startOffset !== undefined ? c.startOffset : c.offset;
            this.dragFrom = { x: e.clientX, y: e.clientY };
            // a click lands only where the page names the byte; a
            // spot with no run under it selects the window and
            // nothing more
            const exact = exactSpot(d, node, off);
            if (exact !== null) {
              this.pushEvent("preview_goto_pos", {
                win: parseInt(this.el.dataset.win, 10),
                pos: exact, extend: false
              });
            } else {
              this.pushEvent("preview_goto", Object.assign(
                { win: parseInt(this.el.dataset.win, 10) },
                previewSpot(d, node, off, 0)));
            }
          }, true);
          // Clicking the preview gives keyboard focus to the iframe.
          // Keyboard events do not cross that browsing-context boundary,
          // so forward them to the editor's existing dispatcher.
          const forwardKey = (type, e) => {
            // The iframe is the focused browsing context after a
            // click. Always forward keydown: the browser may already
            // have marked the iframe event handled (notably Space
            // and Enter), even though the editor still needs it.
            if (type === "keydown") e.preventDefault();
            window.dispatchEvent(new KeyboardEvent(type, {
              key: e.key,
              code: e.code,
              location: e.location,
              ctrlKey: e.ctrlKey,
              altKey: e.altKey,
              shiftKey: e.shiftKey,
              metaKey: e.metaKey,
              repeat: e.repeat,
              bubbles: true,
              cancelable: true
            }));
          };
          d.addEventListener("keydown", forwardKey.bind(null, "keydown"), true);
          d.addEventListener("keyup", forwardKey.bind(null, "keyup"), true);
          // A drag cannot keep its native selection: the goto above
          // re-renders the document and the anchor node dies. So a
          // drag extends the editor region to the caret under the
          // pointer instead — the same mirror mouse_sel gives a line
          // window, which a preview's events never reach.
          const dragSpot = (e) => {
            if (!this.dragFrom) return null;
            if (Math.abs(e.clientX - this.dragFrom.x) < 4 &&
                Math.abs(e.clientY - this.dragFrom.y) < 4) return null;
            const c = d.caretRangeFromPoint
              ? d.caretRangeFromPoint(e.clientX, e.clientY)
              : d.caretPositionFromPoint && d.caretPositionFromPoint(e.clientX, e.clientY);
            if (!c) return null;
            const node = c.startContainer || c.offsetNode;
            if (!node || node.nodeType !== 3) return null;
            if (chromeNode(node)) return null;
            const off = c.startOffset !== undefined ? c.startOffset : c.offset;
            const exact = exactSpot(d, node, off);
            return exact !== null ? exact : previewSpot(d, node, off, 0);
          };
          const dragExtend = (pos) => {
            if (typeof pos === "number") {
              this.pushEvent("preview_goto_pos", {
                win: parseInt(this.el.dataset.win, 10), pos: pos, extend: true
              });
            } else {
              this.pushEvent("preview_goto", Object.assign(
                { win: parseInt(this.el.dataset.win, 10), extend: true }, pos));
            }
          };
          d.addEventListener("mousemove", (e) => {
            if (!this.dragFrom || !(e.buttons & 1)) return;
            const now = Date.now();
            if (this.dragAt && now - this.dragAt < 100) return;
            const spot = dragSpot(e);
            if (spot === null) return;
            this.dragAt = now;
            dragExtend(spot);
          }, true);
          d.addEventListener("mouseup", (e) => {
            const spot = dragSpot(e);
            this.dragFrom = null;
            this.dragAt = null;
            if (spot) dragExtend(spot);
          }, true);
        }
        d.addEventListener("scroll", () => {
          clearTimeout(this.timer);
          this.timer = setTimeout(() => {
            const s = this.scroller();
            if (!s) return;
            this.sentTop = Math.round(s.scrollTop);
            this.pushEvent("cscroll", {
              win: parseInt(this.el.dataset.win, 10),
              top: Math.round(s.scrollTop)
            });
            if (window.composRemeasure) window.composRemeasure();
            this.followScroll();
          }, 250);
        }, true);
      }
    },
    // An app is in another origin, so contentDocument is closed to
    // us. Everything travels as messages, and the app's half of the
    // wire is the bridge script the app server injects.
    // A live web page: the native web view in the desktop shell, else an
    // iframe in the host's ignored slot. Only data-url changes on a patch.
    NativeWeb: {
      mounted() {
        if (window.nativeWeb.native) window.nativeWeb.add(this);
        else this.frame();
      },
      updated() {
        if (window.nativeWeb.native) window.nativeWeb.sync();
        else this.frame();
      },
      destroyed() {
        if (window.nativeWeb.native) window.nativeWeb.remove(this);
      },
      frame() {
        const slot = this.el.firstElementChild;
        const url = this.el.dataset.url;
        if (!slot || !url) return;
        let f = slot.querySelector("iframe");
        if (!f) {
          // a page in its own origin, as a tab would hold it; a site that
          // forbids framing shows the browser's refusal
          f = document.createElement("iframe");
          f.className = "web-preview";
          f.setAttribute("sandbox", "allow-scripts allow-same-origin allow-forms allow-popups allow-modals");
          f.setAttribute("referrerpolicy", "no-referrer");
          f.title = this.el.dataset.buffer || "";
          slot.appendChild(f);
        }
        if (f.getAttribute("src") !== url) f.setAttribute("src", url);
      }
    },
    AppFrame: {
      mounted() {
        this.onMsg = (e) => {
          if (e.source !== this.el.contentWindow) return;
          const m = e.data;
          if (!m || !m.compos) return;
          if (m.compos === "scroll") {
            // the page's own scroll: the editor's ctop will catch up to it,
            // and that echo must not be sent back in
            this.reported = Math.round(m.top);
            clearTimeout(this.timer);
            this.timer = setTimeout(() => {
              this.pushEvent("cscroll", {
                win: parseInt(this.el.dataset.win, 10),
                top: Math.round(m.top)
              });
            }, 250);
          } else if (m.compos === "release") {
            // C-g inside the app gives the keyboard back to the editor
            const sink = document.getElementById("kb-sink");
            if (sink) sink.focus();
          } else if (m.compos === "key") {
            // An editor key the app does not keep (Cmd-arrows): take the
            // keyboard back and run it through the editor's dispatcher.
            const sink = document.getElementById("kb-sink");
            if (sink) sink.focus();
            // the app sent it: RET here is the app's key, not "focus the app"
            window.__composAppKey = true;
            try {
              window.dispatchEvent(new KeyboardEvent("keydown", {
                key: m.key, code: m.code,
                shiftKey: !!m.shiftKey, altKey: !!m.altKey,
                metaKey: !!m.metaKey, ctrlKey: !!m.ctrlKey,
                bubbles: true, cancelable: true
              }));
            } finally { window.__composAppKey = false; }
          } else if (m.compos === "request-focus") {
            // A cross-origin app cannot focus its own iframe element.
            // The parent grants focus only to the selected app window.
            const active = this.el.closest(".window")?.classList.contains("active");
            const editorOpen = document.querySelector(
              ".mb-panel, .which-key, .transient-panel"
            );
            if (active && !editorOpen && document.hasFocus()) {
              this.el.focus({ preventScroll: true });
              this.el.contentWindow?.postMessage({ compos: "focus-granted" }, "*");
            }
          }
        };
        window.addEventListener("message", this.onMsg);
        // the page loads the buffer as it is now: a message already
        // posted is in it, so only a later one is sent in
        this.posted = this.el.dataset.appMessage;
        this.onLoad = () => this.apply(true);
        this.el.addEventListener("load", this.onLoad);
      },
      updated() { this.apply(); },
      destroyed() {
        window.removeEventListener("message", this.onMsg);
        this.el.removeEventListener("load", this.onLoad);
        clearTimeout(this.timer);
      },
      apply(load) {
        const top = parseInt(this.el.dataset.ctop || "0", 10);
        const w = this.el.contentWindow;
        if (!w) return;
        // The scroll goes in when the page loads and when the editor moves
        // it. Every other render (the buffer changed, the window redrew)
        // left ctop where it was, or where the page itself put it a moment
        // ago: sending it again pulled the page back to a stale place.
        if (load || (top !== this.sent && top !== this.reported)) {
          this.sent = top;
          w.postMessage({ compos: "scroll", top: top }, "*");
        }
        // app-post! (preview.scm): the package's news, with no reload
        const msg = this.el.dataset.appMessage;
        if (msg && msg !== this.posted) {
          this.posted = msg;
          try { w.postMessage({ compos: "message", data: JSON.parse(msg).data }, "*"); }
          catch (e) { console.warn("app-message", e); }
        }
      }
    },
    // a block list that follows its tail (a chat transcript): it
    // keeps the newest child in view until the reader scrolls up.
    BlockFollow: {
      mounted() {
        // The hook lives on the list inside the BlockList
        // component, so its lifecycle runs after the component
        // patch has supplied the list's final scrollHeight.
        this.scroller = this.el;
        this.buf = this.el.dataset.buf;
        this.stick = this.el.dataset.stick !== "false";
        this.anchor = this.el.dataset.scrollAnchor ? parseInt(this.el.dataset.scrollAnchor, 10) : null;
        this.offset = parseInt(this.el.dataset.scrollOffset || "0", 10);
        this.followSeq = parseInt(this.el.dataset.followSeq || "0", 10);
        this.report = null;
        this.placing = false;
        this.ro = null;
        this.reader = false;
        this.raf = null;
        this.grow = null;
        this.linkH = (e) => {
          const link = e.target.closest && e.target.closest("a[href]");
          if (!link || !this.el.contains(link)) return;
          const href = link.getAttribute("href") || "";
          if (href === "" || href.startsWith("#")) return;
          e.preventDefault();
          this.pushEvent(e.shiftKey ? "preview_link_to_group" : "preview_link", {
            win: parseInt(this.el.dataset.win, 10),
            href: href
          });
        };
        this.el.addEventListener("click", this.linkH);
        this.scrollH = () => {
          const s = this.scroller;
          // hiding the window forces scrollTop to 0 and fires this
          // event; only a scroll the reader can see may move the
          // saved place, or a long chat comes back at the top
          if (!s.isConnected || s.clientHeight === 0) return;
          // the hook's own placement is not a scroll the reader
          // made, so it must not move the place they left
          if (this.placing) return;
          const tail = s.scrollHeight - s.scrollTop - s.clientHeight < 40;
          // Only the reader's hand moves the place. A scroll they did
          // not make (the browser's scroll anchoring, a reflow while
          // output streams, a zoom)
          // neither drops the tail nor records a new place: on the
          // tail it goes back there, elsewhere it is left alone.
          if (Date.now() - this.handAt > 1000) {
            if (this.stick && !tail) this.place();
            return;
          }
          this.stick = tail;
          this.mark();
          // the report belongs to the step it was made after; one that
          // lands after a newer step (M-<up>) is stale and is dropped
          const seq = this.followSeq;
          clearTimeout(this.report);
          this.report = setTimeout(() => {
            // A modal overlay covers the hit test point. Keep the
            // place the reader left rather than dropping it.
            const anchor = this.lastVisible();
            if (anchor) {
              this.anchor = anchor.index;
              this.offset = Math.round(anchor.offset);
            }
            this.pushEvent("follow_place", {
              buf: this.el.dataset.buf,
              seq: seq,
              stick: this.stick,
              top: Math.round(s.scrollTop),
              anchor: this.anchor,
              offset: this.offset
            });
          }, 250);
        };
        // The last visible block, found with one hit test. A scan
        // of every block calls getBoundingClientRect per block, and
        // each call flushes layout: on a long transcript that is one
        // layout per block on every scroll event, which blocks the
        // page until the reader stops. One hit test costs one flush,
        // whatever the transcript holds.
        this.lastVisible = () => {
          const r = this.scroller.getBoundingClientRect();
          const x = r.left + r.width / 2;
          const y = Math.min(r.bottom, window.innerHeight) - 1;
          if (y <= r.top) return null;
          const hit = document.elementFromPoint(x, y);
          const block = hit && hit.closest && hit.closest("[data-index]");
          if (!block || !this.scroller.contains(block)) return null;
          const b = block.getBoundingClientRect();
          return {
            index: parseInt(block.dataset.index, 10),
            offset: (b.top - r.top) / this.scale()
          };
        };
        // A rect counts in screen px, and a scrollTop in the list's own.
        // The ui zoom sets them apart, so a
        // place kept in screen px comes back wrong at another scale.
        this.scale = () => {
          const h = this.scroller.offsetHeight;
          return (h && this.scroller.getBoundingClientRect().height / h) || 1;
        };
        this.scroller.addEventListener("scroll", this.scrollH, { passive: true });
        // A scroll event is an effect and cannot tell the
        // reader's hand from the hook's own assignment. A
        // gesture is the cause, so it is what ends the settle.
        this.handAt = 0;
        this.inputH = () => { this.reader = true; this.handAt = Date.now(); };
        ["wheel", "touchstart", "pointerdown"].forEach((t) =>
          this.scroller.addEventListener(t, this.inputH, { passive: true })
        );
        // A block can grow without a patch to this list: a streaming
        // reply or a component patches only its own subtree, and
        // updated() never runs here. Follow that growth too, once a
        // frame, while the reader is at the tail.
        this.mo = new MutationObserver(() => {
          if (this.grow || !this.stick) return;
          this.grow = requestAnimationFrame(() => {
            this.grow = null;
            if (this.stick) this.place();
          });
        });
        this.mo.observe(this.el, { childList: true });
        this.mark();
        this.check();
        this.settle();
      },
      // Put the transcript where the reader left it. A window that
      // is hidden or not laid out yet reports no height and a
      // short scrollHeight, so placing then lands a long chat near
      // its top and nothing runs again to correct it. Wait for a
      // real size, and never move a scroller already there.
      place() {
        const s = this.scroller;
        if (!s.isConnected) return;
        if (s.clientHeight === 0) {
          if (this.ro || typeof ResizeObserver === "undefined") return;
          // A hidden window has no height, and the settle ran out
          // while it waited. The layout is a new load: settle again,
          // so the growth that follows it is followed too.
          this.ro = new ResizeObserver(() => {
            if (this.scroller.clientHeight === 0) return;
            this.ro.disconnect();
            this.ro = null;
            this.settle();
          });
          this.ro.observe(s);
          return;
        }
        const max = Math.max(0, s.scrollHeight - s.clientHeight);
        const saved = this.anchor !== null ? this.el.querySelector(`[data-index="${this.anchor}"]`) : null;
        if (!this.stick && saved) {
          const r = this.scroller.getBoundingClientRect();
          const delta = (saved.getBoundingClientRect().top - r.top) / this.scale() - this.offset;
          if (Math.abs(delta) <= 1) return;
          this.placing = true;
          this.scroller.scrollTop += delta;
          requestAnimationFrame(() => { this.placing = false; });
          return;
        }
        const want = this.stick
          ? max
          : Math.min(parseInt(this.el.dataset.scrollTop || "0", 10), max);
        if (Math.abs(s.scrollTop - want) <= 1) return;
        this.placing = true;
        s.scrollTop = want;
        requestAnimationFrame(() => { this.placing = false; });
      },
      // The list can lose height from below with no scroll and no
      // patch: the activity row and the input row slide in and out
      // under it as a turn starts and ends, and the echo area can
      // grow. Its scrollTop stays, so the tail drops out of view. At
      // the tail, keep the tail; away from it, move nothing.
      observe() {
        if (this.size || typeof ResizeObserver === "undefined") return;
        this.size = new ResizeObserver(() => {
          if (this.stick && this.scroller.clientHeight > 0) this.place();
        });
        this.size.observe(this.el);
      },
      // away from the tail the list says so (ag-away): the page draws
      // the history pill from it. A patch rewrites the class, so every
      // update marks it again.
      mark() { this.el.classList.toggle("ag-away", !this.stick); },
      // A transcript keeps growing for a moment after a page
      // load: fonts land, images decode, late patches arrive.
      // Each one moves the place under the reader, so hold the
      // place until the height stops changing, then stop. The
      // reader's first gesture ends it early: their input wins,
      // and nothing here moves the view again.
      settle() {
        this.observe();
        if (this.raf) cancelAnimationFrame(this.raf);
        let last = -1;
        let still = 0;
        const t0 = Date.now();
        const step = () => {
          this.raf = null;
          const s = this.scroller;
          if (this.reader || !s || !s.isConnected) return;
          still = s.scrollHeight === last ? still + 1 : 0;
          last = s.scrollHeight;
          this.place();
          if (still >= 3 || Date.now() - t0 > 2000) return;
          this.raf = requestAnimationFrame(step);
        };
        this.raf = requestAnimationFrame(step);
      },
      updated() {
        this.follow();
        this.mark();
        this.check();
      },
      // The server says how many items the list holds (data-count). A
      // list that holds fewer lost them in a patch, and the chat shows
      // only its newest blocks until a reload. Ask for a redraw, once
      // for each count, so a redraw that cannot help does not loop.
      check() {
        const want = parseInt(this.el.dataset.count || "-1", 10);
        const have = this.el.children.length;
        if (want < 0 || have >= want) return;
        const key = `${this.el.id}:${want}`;
        if (this.resynced === key) return;
        this.resynced = key;
        this.pushEvent("block_list_resync", {
          comp: this.el.dataset.comp,
          buf: this.el.dataset.buf,
          have: have,
          want: want
        });
      },
      follow() {
        // A window may show another chat without replacing the DOM
        // id. Adopt that buffer's saved position once; within one
        // chat the local flag wins over a lagging server patch.
        const buf = this.el.dataset.buf;
        const seq = parseInt(this.el.dataset.followSeq || "0", 10);
        if (buf !== this.buf) {
          this.buf = buf;
          this.followSeq = seq;
          this.stick = this.el.dataset.stick !== "false";
          this.anchor = this.el.dataset.scrollAnchor ? parseInt(this.el.dataset.scrollAnchor, 10) : null;
          this.offset = parseInt(this.el.dataset.scrollOffset || "0", 10);
          // another chat is a fresh view: the old chat's hand does not
          // stop the settle, and one place lands before the new chat
          // has its height, near its top, with nothing to correct it
          this.reader = false;
          this.handAt = 0;
          this.pin = null;
          if (this.raf) cancelAnimationFrame(this.raf);
          this.settle();
          return;
        }
        // chat-to-bottom said, in so many words, follow again, and
        // chat-to-top said go to this place. A token is unambiguous
        // where the stick flag is not: it changes only when someone
        // asked, never because a report is in flight, so adopting
        // the place it came with cannot fight the reader.
        if (seq !== this.followSeq) {
          this.followSeq = seq;
          this.stick = this.el.dataset.stick !== "false";
          this.anchor = this.el.dataset.scrollAnchor ? parseInt(this.el.dataset.scrollAnchor, 10) : null;
          this.offset = parseInt(this.el.dataset.scrollOffset || "0", 10);
          this.place();
          return;
        }
        if (this.stick) { this.place(); return; }
        // A reader who left the tail keeps the block at the top of
        // their view where it was. The transcript window draws
        // earlier blocks above it on a reveal, and without this the
        // view stays at the same scrollTop over different blocks.
        const pin = this.pin;
        this.pin = null;
        const now = pin && this.el.querySelector(`[data-index="${pin.index}"]`);
        if (!now) return;
        const want = now.offsetTop - pin.fromTop;
        if (Math.abs(this.scroller.scrollTop - want) <= 1) return;
        this.placing = true;
        this.scroller.scrollTop = want;
        requestAnimationFrame(() => { this.placing = false; });
      },
      // the block at the top of the view, noted before a patch so
      // updated() can put it back where it was
      beforeUpdate() {
        this.pin = null;
        const s = this.scroller;
        if (this.stick || !s || !s.isConnected || s.clientHeight === 0) return;
        const r = s.getBoundingClientRect();
        const hit = document.elementFromPoint(r.left + r.width / 2, Math.max(r.top, 0) + 2);
        let block = hit && hit.closest && hit.closest("[data-index]");
        // the reveal row at the top has no index: binary-search the
        // first child whose bottom extends past scrollTop.
        if (!block || !s.contains(block)) {
          block = null;
          const kids = s.children;
          const top = s.scrollTop;
          let lo = 0, hi = kids.length - 1;
          while (lo <= hi) {
            const mid = (lo + hi) >> 1;
            const el = kids[mid];
            if (el.offsetTop + el.offsetHeight > top) {
              block = el;
              hi = mid - 1;
            } else {
              lo = mid + 1;
            }
          }
          while (block && !block.hasAttribute("data-index")) block = block.nextElementSibling;
        }
        if (!block) return;
        // offsetTop, not a screen rect: it moves only when content
        // above the block changes, which is the change to undo
        this.pin = { index: block.dataset.index, fromTop: block.offsetTop - s.scrollTop };
      },
      destroyed() {
        this.el.removeEventListener("click", this.linkH);
        this.scroller.removeEventListener("scroll", this.scrollH);
        ["wheel", "touchstart", "pointerdown"].forEach((t) =>
          this.scroller.removeEventListener(t, this.inputH)
        );
        clearTimeout(this.report);
        if (this.raf) cancelAnimationFrame(this.raf);
        if (this.grow) cancelAnimationFrame(this.grow);
        if (this.mo) { this.mo.disconnect(); this.mo = null; }
        if (this.size) { this.size.disconnect(); this.size = null; }
        if (this.ro) { this.ro.disconnect(); this.ro = null; }
      }
    },
    // point moves in the buffer, so the mark moves in the block
    // view — and the reader has to be able to see where it went.
    // The renderer stamps data-current on marked, anchored blocks;
    // the LAST match in document order is the innermost. Only scroll
    // when it actually changed, or every unrelated re-render would
    // yank the view back.

    BlockScroll: {
      mounted() {
        this.scroller = this.el.querySelector(".blocks-scroll");
        this.last = null;
        // the reader's own wheel or touch takes the page back from a glide
        this.stop = () => { cancelAnimationFrame(this.raf); this.gliding = false; };
        this.el.addEventListener("wheel", this.stop, {passive: true});
        this.el.addEventListener("touchstart", this.stop, {passive: true});
        // point stays on screen: once the page settles, a part point left
        // behind hands point to the first part in view
        this.onScroll = () => {
          clearTimeout(this.pointT);
          this.pointT = setTimeout(() => this.keepPoint(), 150);
        };
        if (this.scroller) this.scroller.addEventListener("scroll", this.onScroll, {passive: true});
        // a scroll request seen at mount is history: a reload must not replay it
        this.seen = this.el.dataset.scroll || "";
        // point's line as the page last showed it: a new one is a move
        this.pl = this.el.dataset.pl || "0";
        this.follow();
      },
      updated() {
        this.scrollRequest();
        this.follow();
      },
      // The server scrolls a window in lines (scroll-other-window, C-v):
      // data-scroll="GEN:LINES", and a new generation moves the page by
      // that many of its own rows. A page drawn as blocks has no lines, so
      // a row is the scroller's line height.
      scrollRequest() {
        const req = this.el.dataset.scroll || "";
        if (!this.scroller || req === this.seen) return;
        this.seen = req;
        const lines = parseInt(req.split(":")[1] || "0", 10);
        if (!lines) return;
        const cs = getComputedStyle(this.scroller);
        const row = parseFloat(cs.lineHeight) || 1.4 * parseFloat(cs.fontSize) || 20;
        this.stop();
        this.scroller.scrollTop = Math.max(0, this.scroller.scrollTop + Math.sign(lines) * Math.floor(Math.abs(lines) * row));
      },
      keepPoint() {
        const s = this.scroller;
        // a glide is point's own travel, and a hidden window scrolls to 0;
        // a scroll that followed point is not the reader's either
        if (!s || this.gliding || !s.isConnected || s.clientHeight === 0) return;
        if (performance.now() - (this.ownAt || 0) < 400) return;
        const sr = s.getBoundingClientRect();
        const seen = (el) => { const r = el.getBoundingClientRect(); return r.bottom > sr.top + 1 && r.top < sr.bottom - 1; };
        const cur = this.el.querySelector(".anchor-current");
        if (cur && seen(cur)) return;
        const next = [...this.el.querySelectorAll("[data-anchor][phx-value-id^='anchor-line:']")].find(seen);
        if (!next) return;
        const winEl = this.el.closest("[data-win-id]");
        if (!winEl) return;
        // the part is already in view: marking it must not glide the page
        this.lastPart = next.dataset.anchor;
        const line = parseInt(next.getAttribute("phx-value-id").split(":")[1], 10);
        // point follows the page here: the page must not follow it back
        this.pl = String(line);
        this.pushEvent("block_point", { win: parseInt(winEl.dataset.winId, 10), line });
      },
      follow() {
        if (!this.scroller) return;
        const pl = this.el.dataset.pl || "0";
        const moved = pl !== this.pl;
        this.pl = pl;
        const marked = this.el.querySelectorAll("[data-current]");
        const cur = marked.length ? marked[marked.length - 1] : null;
        const curKey = cur ? (cur.dataset.anchor || null) : null;
        // anchor-mode marks the part point is in: going to a new part glides
        // to it, so the eye travels with the page instead of being teleported
        const part = this.el.querySelector(".anchor-current");
        const partKey = part ? (part.dataset.anchor || part.textContent.slice(0, 40)) : null;
        if (part && partKey !== this.lastPart) {
          this.lastPart = partKey;
          this.last = curKey;
          this.glide(part);
          return;
        }
        this.lastPart = partKey;
        if (!cur) { if (moved) this.showLine(parseInt(pl, 10)); return; }
        if (curKey !== null && curKey === this.last) return;
        this.last = curKey;
        cur.scrollIntoView({ block: "nearest" });
      },
      // Point moved on a page with no marked row: keep its line in view,
      // as a text page does. Blocks with data-lines="FIRST-LAST" are the
      // knots of a map from line to height; a line between two knots lies
      // in proportion between them, and a page with none maps its lines
      // evenly over its whole height. Point landing on a part's first line
      // shows as much of that part as fits.
      showLine(line) {
        const s = this.scroller;
        if (!line || !s.isConnected || s.clientHeight === 0) return;
        const sr = s.getBoundingClientRect();
        const zoom = (sr.height / s.offsetHeight) || 1;
        const y = (el) => s.scrollTop + (el.getBoundingClientRect().top - sr.top) / zoom;
        const knots = [];
        for (const el of this.el.querySelectorAll("[data-lines]")) {
          const [a, b] = el.dataset.lines.split("-").map(Number);
          if (!(a > 0) || el.getClientRects().length === 0) continue;
          const top = y(el), prev = knots[knots.length - 1];
          // nested or out-of-order parts: the first one at a line wins
          if (prev && (a <= prev.a || top < prev.top)) continue;
          knots.push({ a, b, top, h: el.getBoundingClientRect().height / zoom });
        }
        const pn = parseInt(this.el.dataset.pn || "0", 10) || line;
        let lo = { a: 1, top: 0, h: 0 }, hi = { a: Math.max(pn, line) + 1, top: s.scrollHeight };
        for (const k of knots) { if (k.a <= line) lo = k; else { hi = k; break; } }
        const cs = getComputedStyle(s);
        const row = parseFloat(cs.lineHeight) || 1.4 * parseFloat(cs.fontSize) || 20;
        const view = s.clientHeight, pad = Math.min(24, view / 6);
        let top, bottom;
        if (line === lo.a && lo.h) {
          top = lo.top;
          bottom = top + Math.min(lo.h, view - 2 * pad);
        } else {
          top = lo.top + (line - lo.a) / Math.max(1, hi.a - lo.a) * (hi.top - lo.top);
          bottom = top + row;
        }
        let next = s.scrollTop;
        if (top < next + pad) next = top - pad;
        else if (bottom > next + view - pad) next = bottom - view + pad;
        next = Math.max(0, Math.min(s.scrollHeight - view, next));
        if (Math.abs(next - s.scrollTop) < 1) return;
        this.stop();
        this.ownAt = performance.now();
        s.scrollTop = next;
      },
      // a part that fits stays put when it is already in full view; else it
      // comes to rest just under the top. Ease-out, quicker for short hops.
      glide(el) {
        const s = this.scroller;
        const sr = s.getBoundingClientRect(), er = el.getBoundingClientRect();
        const zoom = (sr.height / s.offsetHeight) || 1;
        const pad = 24 * zoom;
        if (er.top >= sr.top + pad && er.bottom <= sr.bottom - pad) return;
        const max = s.scrollHeight - s.clientHeight;
        const target = Math.max(0, Math.min(max, s.scrollTop + (er.top - sr.top - pad) / zoom));
        cancelAnimationFrame(this.raf);
        if (matchMedia("(prefers-reduced-motion: reduce)").matches) { s.scrollTop = target; return; }
        const from = s.scrollTop, d = target - from;
        if (Math.abs(d) < 1) return;
        this.gliding = true;
        const dur = Math.min(560, 240 + Math.abs(d) * 0.22);
        const ease = t => 1 - Math.pow(1 - t, 4);
        const t0 = performance.now();
        const step = now => {
          const t = Math.min(1, (now - t0) / dur);
          s.scrollTop = from + d * ease(t);
          if (t < 1) this.raf = requestAnimationFrame(step);
          else this.gliding = false;
        };
        this.raf = requestAnimationFrame(step);
      },
      destroyed() {
        cancelAnimationFrame(this.raf);
        clearTimeout(this.pointT);
        if (this.scroller) this.scroller.removeEventListener("scroll", this.onScroll);
        this.el.removeEventListener("wheel", this.stop);
        this.el.removeEventListener("touchstart", this.stop);
      }
    },
    // one rule for every list the arrows move through: the area
    // scrolls, so the selected row must not leave the screen. The
    // transient and the minibuffer candidates both wear this; a
    // list that scrolls and has no hook loses its selection off
    // the bottom, which is the bug this exists to prevent.
    // the prompt's own HTML over its rows: a click on an element with
    // data-pick picks the row of that label, and the element that stands
    // for the highlighted row wears .selected. The tab row wears the hook
    // too: data-event names the event its clicks send
    MbHtml: {
      mounted() {
        this.el.addEventListener("click", (e) => {
          const t = e.target.closest("[data-pick]");
          if (!t || !this.el.contains(t)) return;
          e.preventDefault();
          this.pushEvent(this.el.dataset.event || "mb_pick", { label: t.dataset.pick });
        });
        this.mark();
      },
      updated() { this.mark(); },
      mark() {
        if (this.el.dataset.event) return;
        const on = this.el.dataset.selected || "";
        this.el.querySelectorAll("[data-pick]").forEach((n) =>
          n.classList.toggle("selected", n.dataset.pick === on));
      }
    },
    SelectionScroll: {
      mounted() { this.follow(); },
      updated() { this.follow(); },
      follow() {
        const cur = this.el.querySelector(".selected");
        if (cur) cur.scrollIntoView({ block: "nearest" });
      }
    },
    // The panel is one surface per pending prefix, and the filter
    // writes hidden flags on to its rows. A growing prefix -- C-x,
    // then C-x g -- patches new rows into the same element, so the
    // flags and the held modifiers of the prefix before it hid rows
    // that belong to the new one: the title said "0 / 7 bindings"
    // over "No matching commands". The hook drops the filter when
    // the prefix changes, and applies it again after every patch, so
    // the flags never outlive the rows they were written for.
    WhichKey: {
      mounted() { this.sync(); },
      updated() { this.sync(); },
      destroyed() { if (keysHook) keysHook.resetWhichKeyFilter(); },
      sync() {
        if (!keysHook) return;
        const pending = this.el.dataset.pending || "";
        if (pending !== this.pending) {
          this.pending = pending;
          keysHook.resetWhichKeyFilter();
        }
        keysHook.applyWhichKeyFilter();
      }
    },
    Keys: {
      // a page from an older daemon boot is stale: its JS and CSS
      // no longer match the server. A restart REJOINS the socket
      // without re-mounting hooks, so the check must run on every
      // path — mount, rejoin, and each patch (the patch writes the
      // new boot id into data-boot).
      bootCheck() {
        if (this.el.dataset.boot && this.el.dataset.boot !== PAGE_BOOT) {
          window.location.reload();
          return true;
        }
        return false;
      },
      disconnected() { this.clientErrorsConnected = false; },
      reconnected() { this.clientErrorsConnected = true; this.bootCheck(); },
      mounted() {
        if (this.bootCheck()) return;
        Telem.attach(this);
        // every page-level listener below goes with this hook: destroyed()
        // aborts the controller and so removes them all at once
        this.listeners = new AbortController();
        const signal = this.listeners.signal;
        this.handleEvent("navigate", ({url}) => {
          const tauri = window.__TAURI__ && window.__TAURI__.core;
          if (tauri && typeof url === "string" && url.includes("daemon-switch=1")) {
            tauri.invoke("daemon_switch", { url }).catch(() => window.location.assign(url));
          } else {
            window.location.assign(url);
          }
        });
        this.handleEvent("open-window", ({ json }) => {
          let url = "";
          try { url = JSON.parse(json).url || ""; } catch (_) {}
          if (!url) return;
          const tauri = window.__TAURI__ && window.__TAURI__.core;
          if (tauri) {
            tauri.invoke("window_open", { url }).catch(() => window.open(url, "_blank"));
          } else {
            window.open(url, "_blank");
          }
        });
        keysHook = this;
        // the release of Cmd ends a walk of a window's stack
        if (window.windowMotion) {
          window.windowMotion.onEnd = (win) =>
            this.pushEvent("ui_cmd", {win: String(win), cmd: "window-walk-end"});
        }
        // the release of the last modifier ends a walk of the group tabs,
        // once it has settled: a modifier pressed again in time goes on
        // with the same walk, so a fumbled release counts no switch
        const TAB_WALK_SETTLE_MS = 700;
        const MODS = ["Alt", "Shift", "Meta", "Control"];
        this.tabWalkT = null;
        this.tabWalkH = (e) => {
          if (!MODS.includes(e.key)) return;
          clearTimeout(this.tabWalkT);
          this.tabWalkT = null;
          if (e.type === "keydown") return;
          if (e.altKey || e.shiftKey || e.metaKey || e.ctrlKey) return;
          if (!document.querySelector("c-tabs.ml-tabs[data-walk]")) return;
          this.tabWalkT = setTimeout(() => {
            this.tabWalkT = null;
            if (document.querySelector("c-tabs.ml-tabs[data-walk]")) this.pushEvent("group_tab_walk_end", {});
          }, TAB_WALK_SETTLE_MS);
        };
        window.addEventListener("keydown", this.tabWalkH, { capture: true, signal });
        window.addEventListener("keyup", this.tabWalkH, { capture: true, signal });
        // the release of the last modifier ends a cycle of a pane's
        // windows: the chat card over the window goes (window-flash.scm)
        this.flashEndH = (e) => {
          if (!MODS.includes(e.key)) return;
          if (e.altKey || e.shiftKey || e.metaKey || e.ctrlKey) return;
          if (document.querySelector(".window-flash")) this.pushEvent("window_flash_end", {});
        };
        window.addEventListener("keyup", this.flashEndH, { capture: true, signal });
        this.whichKeyHeld = new Set();
        this.whichKeyQuery = "";
        this.whichKeyFiltering = false;
        // A modifier held while the panel opens, and released while
        // another window has the focus, never sends its keyup here:
        // the filter would then hide every row of every later panel.
        // One reset answers for that too.
        this.resetWhichKeyFilter = () => {
          this.whichKeyHeld.clear();
          this.whichKeyQuery = "";
          this.whichKeyFiltering = false;
        };
        this.applyWhichKeyFilter = () => {
          const panel = document.querySelector(".which-key");
          if (!panel) {
            this.whichKeyQuery = "";
            this.whichKeyFiltering = false;
            return;
          }
          const held = Array.from(this.whichKeyHeld);
          const terms = this.whichKeyQuery.trim().toLowerCase().split(/\s+/).filter(Boolean);
          let visible = 0;
          panel.querySelectorAll(".wk-group").forEach((group) => {
            const groupModifiers = (group.dataset.modifiers || "").split(" ").filter(Boolean);
            const modifierMatch = held.length === 0 ||
              held.every((modifier) => groupModifiers.includes(modifier));
            let groupVisible = 0;
            group.querySelectorAll(".wk-item").forEach((item) => {
              const command = item.dataset.command || "";
              item.hidden = !terms.every((term) => command.includes(term));
              if (!item.hidden) groupVisible++;
            });
            group.hidden = !modifierMatch || groupVisible === 0;
            if (modifierMatch) visible += groupVisible;
          });
          const hint = panel.querySelector(".wk-filter");
          if (hint) {
            const query = this.whichKeyQuery;
            hint.textContent = this.whichKeyFiltering
              ? "/ " + query + "▏ · RET applies · ESC clears"
              : query
                ? "Command: " + query + " · / edits · ESC clears"
                : held.length === 0
                  ? "Hold a modifier · / filters commands"
                  : "Showing " + held.map((modifier) =>
                      WHICH_KEY_MODIFIER_LABELS[modifier]).join(" + ");
          }
          const count = panel.querySelector(".wk-count");
          const total = count ? parseInt(count.dataset.total, 10) : 0;
          const filtered = terms.length > 0 || held.length > 0;
          if (count) count.textContent = filtered ? visible + " / " + total + " bindings"
            : total + " bindings";
          const empty = panel.querySelector(".wk-empty");
          if (empty) empty.hidden = visible > 0;
        };
        this.syncCursorFocus = () => {
          const focused = document.hasFocus() && !document.body.classList.contains("unfocused");
          document.querySelectorAll(".window iframe[data-rm='markdown']").forEach((frame) => {
            let d;
            try { d = frame.contentDocument; } catch (_) { return; }
            const pt = d && d.querySelector(".pt");
            if (pt) {
              const active = frame.closest(".window")?.classList.contains("active");
              pt.style.visibility = "visible";
              pt.classList.toggle("idle", !(focused && active));
            }
          });
        };
        const hasNativeTextSelection = () => {
          const s = window.getSelection();
          if (!s || s.isCollapsed || !s.rangeCount) return false;
          const n = s.focusNode || s.anchorNode;
          const el = n && (n.nodeType === 1 ? n : n.parentElement);
          if (!el) return false;
          return !el.closest(".buf") && !el.closest("c-input[data-input-start]");
        };
        this.syncKeyboardOwner = () => {
          const editorOpen = document.querySelector(
            ".mb-panel, .which-key, .transient-panel"
          );
          const prefixPending = !!document.querySelector(".windows")?.dataset.pending;
          const terminal = (editorOpen || prefixPending)
            ? null
            // a terminal owns the keys in the editing state only, as an
            // editable buffer does; the movement state gives them to the editor
            : document.querySelector('.window.active[data-editing="true"] .terminal-view');
          window.dispatchEvent(new CustomEvent("compos:keyboard-owner", {
            detail: { terminal: terminal ? terminal.id : null }
          }));

          const active = document.activeElement;
          const focusedTerminal = active?.closest?.(".terminal-view");
          const stalePreview = active?.closest?.(".window:not(.active) iframe");
          const activeApp = active?.closest?.(".window.active .app-preview");
          const foreignInput = active && active !== this.inputSink &&
            (active.tagName === "INPUT" || active.tagName === "TEXTAREA" || active.isContentEditable);
          const keepNativeSel = hasNativeTextSelection();
          if (document.hasFocus() && !this._mouseDown && !terminal &&
              (editorOpen || focusedTerminal || stalePreview || (!activeApp && !foreignInput && !keepNativeSel))) {
            if (active !== this.inputSink) this.inputSink?.focus({ preventScroll: true });
          }
        };
        const terminalSelection = () => {
          const activeTerm = document.querySelector(".window.active .terminal-view");
          if (activeTerm && activeTerm.__term && activeTerm.__term.hasSelection?.()) {
            const t = activeTerm.__term.getSelection();
            if (t) return t;
          }
          for (const el of document.querySelectorAll(".terminal-view")) {
            if (el.__term && el.__term.hasSelection?.()) {
              const t = el.__term.getSelection();
              if (t) return t;
            }
          }
          return "";
        };
        // a selection can live inside a same-origin preview iframe
        // (an .llm-response drag), where the focused parent's own
        // copy never sees it
        const previewSelection = () => {
          for (const f of document.querySelectorAll(".window iframe")) {
            try {
              const s = f.contentDocument && f.contentDocument.getSelection();
              if (s && !s.isCollapsed) return s.toString();
            } catch (_) { /* cross-origin app frame */ }
          }
          return "";
        };
        this.handler = (e) => {
          // The terminal's own handler answers for its keyboard surface,
          // and only for that surface: xterm's helper textarea, or the
          // element Ghostty listens on. A key that lands anywhere else in
          // the pane reached neither handler and died there, so M-x did
          // nothing. Both handlers taking a key typed it twice.
          const termView = e.target.closest && e.target.closest(".terminal-view");
          const termEl = termView && termView.__term && termView.__term.element;
          if (termView && (e.target.classList.contains("xterm-helper-textarea") ||
                           (termEl && termEl.contains(e.target)))) return;
          const panel = document.querySelector(".which-key");
          // the filter dies with the panel it belonged to. A query
          // left standing swallowed the next chord's second key as
          // filter text instead of dispatching it.
          if (!panel && (this.whichKeyFiltering || this.whichKeyQuery)) {
            this.whichKeyFiltering = false;
            this.whichKeyQuery = "";
            this.whichKeyHeld.clear();
          }
          const modifier = WHICH_KEY_MODIFIERS[e.key];
          if (modifier && panel && !this.whichKeyFiltering) {
            e.preventDefault();
            this.whichKeyHeld.add(modifier);
            this.applyWhichKeyFilter();
            return;
          }
          if (modifier && panel && this.whichKeyFiltering) {
            e.preventDefault();
            return;
          }
          if (panel && e.key === "/" && !e.ctrlKey && !e.altKey && !e.metaKey) {
            e.preventDefault();
            this.whichKeyFiltering = true;
            this.whichKeyHeld.clear();
            this.applyWhichKeyFilter();
            return;
          }
          if (panel && this.whichKeyFiltering) {
            if (e.key === "Enter") {
              e.preventDefault();
              this.whichKeyFiltering = false;
              this.applyWhichKeyFilter();
              return;
            }
            if (e.key === "Escape") {
              e.preventDefault();
              this.whichKeyQuery = "";
              this.whichKeyFiltering = false;
              this.applyWhichKeyFilter();
              return;
            }
            if (e.key === "Backspace") {
              e.preventDefault();
              this.whichKeyQuery = this.whichKeyQuery.slice(0, -1);
              this.applyWhichKeyFilter();
              return;
            }
            if (e.key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey) {
              e.preventDefault();
              this.whichKeyQuery += e.key.toLowerCase();
              this.applyWhichKeyFilter();
              return;
            }
          }
          if (panel && this.whichKeyQuery && e.key === "Escape") {
            e.preventDefault();
            this.whichKeyQuery = "";
            this.applyWhichKeyFilter();
            return;
          }
          // C-g from an app lands on the keyboard sink. RET returns
          // focus to the selected app when no editor panel owns RET.
          if (e.key === "Enter" && !e.ctrlKey && !e.altKey && !e.metaKey &&
              !e.shiftKey && !window.__composAppKey &&
              !document.querySelector(".mb-panel, .which-key, .transient-panel")) {
            const app = document.querySelector(".window.active .app-preview");
            if (app) {
              e.preventDefault();
              app.focus({ preventScroll: true });
              app.contentWindow?.postMessage({ compos: "focus-granted" }, "*");
              return;
            }
          }
          this.whichKeyHeld = new Set(heldWhichKeyModifiers(e));
          // Let IME composition and plain dead keys flow into the hidden inputSink,
          // but never swallow modifier chords (macOS fires keyCode 229 / Dead for Option chords).
          const chordMod = e.altKey || e.ctrlKey || e.metaKey;
          if (!chordMod && (e.isComposing || e.key === "Process" || e.keyCode === 229 || e.key === "Dead")) return;
          const nsel = window.getSelection();
          const selNode = nsel && (nsel.focusNode || nsel.anchorNode);
          const selEl = selNode && (selNode.nodeType === 1 ? selNode : selNode.parentElement);
          const selInBuf = !!(selEl && (selEl.closest(".buf") || selEl.closest("c-input[data-input-start]")));
          // Cmd-C: copy a browser selection outside .buf (e.g. a chat transcript)
          // natively; otherwise check terminal/preview selection, then the server region.
          if (e.metaKey && !e.ctrlKey && !e.altKey && e.key.toLowerCase() === "c") {
            if (nsel && !nsel.isCollapsed && !selInBuf) return;
            e.preventDefault();
            const text = terminalSelection() || previewSelection();
            if (text) copyText(text);
            else this.pushEvent("copy", {});
            return;
          }
          // Cmd-X: cut the server region to the OS clipboard.
          if (e.metaKey && !e.ctrlKey && !e.altKey && e.key.toLowerCase() === "x") {
            e.preventDefault();
            this.pushEvent("cut", {});
            return;
          }
          if (Reading.key(e, this)) { e.preventDefault(); return; }
          const spec = keySpec(e);
          if (spec === null) return;
          e.preventDefault();
          if (e.altKey || e.ctrlKey || e.metaKey) {
            this._chordAt = performance.now();
            if (this.inputSink) this.inputSink.value = "";
          }
          // Every key goes straight to the BEAM server. Visual-line motion
          // runs in Scheme against the measured wrap_map.
          const sel = ((nsel && !nsel.isCollapsed && !selInBuf) ? nsel.toString() : "") ||
            terminalSelection() || previewSelection();
          const payload = { k: spec };
          if (sel) payload.sel = sel.slice(0, 20000);
          Telem.push(this, "key", payload);
        };
        window.addEventListener("keydown", this.handler, { signal });
        this.keyupH = (e) => {
          if (e.target.closest && e.target.closest(".terminal-view")) return;
          const modifier = WHICH_KEY_MODIFIERS[e.key];
          if (modifier) {
            this.whichKeyHeld.delete(modifier);
            this.applyWhichKeyFilter();
          }
        };
        window.addEventListener("keyup", this.keyupH, { signal });

        // system clipboard: Cmd-V fires a native paste event (cmd
        // keys pass through keySpec untouched)
        this.pasteH = (e) => {
          if (e.target.closest && e.target.closest(".terminal-view")) return;
          const items = e.clipboardData && Array.from(e.clipboardData.items || []);
          const files = e.clipboardData && Array.from(e.clipboardData.files || []);
          const image = items && items.find((item) => item.type.startsWith("image/"));
          const imageFile = image ? image.getAsFile() :
            (files && files.find((file) => file.type.startsWith("image/")));
          if (imageFile) {
            e.preventDefault();
            const blob = imageFile;
            const reader = new FileReader();
            reader.onload = () => {
              const comma = reader.result.indexOf(",");
              if (comma >= 0) {
                const data = reader.result.slice(comma + 1);
                this.pushEvent("paste_image", { data, mime: blob.type });
              }
            };
            reader.readAsDataURL(blob);
            return;
          }
          const text = e.clipboardData && e.clipboardData.getData("text/plain");
          if (!text) return;
          e.preventDefault();
          this.pushEvent("paste", { text });
        };
        window.addEventListener("paste", this.pasteH, { signal });

        // --- server-owned text surface & hidden input sink -------
        // LiveView draws .cursor and .region from BEAM truth. A hidden
        // textarea sink captures IME composition, dead keys, dictation,
        // emoji picker, and native paste. domByte maps pointer clicks
        // and drags in .buf directly to exact UTF-8 byte offsets.
        const winIdOf = (el) => {
          const win = el && el.closest(".window[data-win-id]");
          return win ? parseInt(win.dataset.winId, 10) : null;
        };
        const activeWinId = () => winIdOf(document.querySelector(".window.active"));
        const countsBytes = (t) => {
          const p = t.parentElement;
          if (!p || p.closest(".cap-pop")) return false;
          if (p.closest("[data-len]")) return false;
          if (p.closest("[data-probe]")) return false;
          return !(p.classList.contains("cursor") && t.textContent === "\u00A0");
        };
        const lineEndByte = (line) => {
          const start = parseInt(line.dataset.s, 10);
          if (isNaN(start)) return null;
          const content = (line.matches(".line-content") ? line : line.querySelector(".line-content"));
          if (!content) return start;
          let bytes = 0;
          const walker = document.createTreeWalker(content, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
          let t;
          while ((t = walker.nextNode())) {
            if (t.nodeType === 1) {
              if (t.dataset && t.dataset.len !== undefined) bytes += parseInt(t.dataset.len, 10) || 0;
              continue;
            }
            if (t.parentElement && t.parentElement.closest("[data-len]")) continue;
            if (countsBytes(t)) bytes += utf8.encode(t.textContent).length;
          }
          return start + bytes;
        };
        const domByte = (node, offset) => {
          if (!node) return null;
          let el = node.nodeType === 1 ? node : node.parentElement;
          let line = el && el.closest(".line");
          if (!line && node.nodeType === 1) {
            // Container selection (.buf or .semantic-record): resolve to the child line.
            const child = node.childNodes[offset];
            if (child && child.nodeType === 1) {
              const ln = child.matches(".line") ? child : child.querySelector(".line");
              if (ln) {
                const s = parseInt(ln.dataset.s, 10);
                if (!isNaN(s)) return s;
              }
            }
            const prev = node.childNodes[Math.max(0, offset - 1)];
            if (prev && prev.nodeType === 1) {
              const lns = prev.matches(".line") ? [prev] : prev.querySelectorAll(".line");
              const last = lns[lns.length - 1];
              if (last) return lineEndByte(last);
            }
            return null;
          }
          if (!line) return null;
          const start = parseInt(line.dataset.s, 10);
          if (isNaN(start)) return null;
          if (el && el.closest(".linenum")) return start;
          const content = (line.matches(".line-content") ? line : line.querySelector(".line-content"));
          if (!content) return start;
          let target = node, at = offset, after = false;
          if (node.nodeType === 1) {
            const child = node.childNodes[offset];
            if (child) {
              if (child.nodeType === 1 && child.classList && child.classList.contains("linenum")) return start;
              target = child; at = 0;
            } else {
              target = node.lastChild; after = true;
            }
          }
          if (target && target !== content && !content.contains(target)) {
            return after ? lineEndByte(line) : start;
          }
          let bytes = 0;
          const walker = document.createTreeWalker(content, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
          let t;
          while ((t = walker.nextNode())) {
            const island = t.nodeType === 1 ? (t.dataset && t.dataset.len !== undefined ? t : null) : null;
            if (t.nodeType === 1 && !island) continue;
            if (t.nodeType === 3 && t.parentElement && t.parentElement.closest("[data-len]")) continue;
            const inside = target && (t === target || (t.contains && t.contains(target)) || (target.contains && target.contains(t)));
            if (island) {
              const len = parseInt(island.dataset.len, 10) || 0;
              if (inside) return start + bytes + (after || (target !== island && at > 0) ? len : 0);
              bytes += len;
              continue;
            }
            if (inside && !after) {
              if (countsBytes(t) && t === target) bytes += utf8.encode(t.textContent.slice(0, at)).length;
              return start + bytes;
            }
            if (countsBytes(t)) bytes += utf8.encode(t.textContent).length;
            if (inside && after && t === target) return start + bytes;
          }
          return start + bytes;
        };
        this._domByte = domByte;
        // Attach IME, dead-key, dictation, and emoji handlers to the
        // hidden textarea sink created by composKeys.focus.
        this.attachInputSink = () => {
          const sink = this.inputSink;
          if (!sink) return;
          sink.addEventListener("compositionstart", () => {
            this._chordComp = !!(this._chordAt && performance.now() - this._chordAt < 300);
            this._chordAccent = null;
            this._composing = true;
          }, { signal });
          // The chord's first update is the accent macOS shows pending:
          // "." for dot-below on ABC Extended.
          sink.addEventListener("compositionupdate", (e) => {
            if (this._chordComp && this._chordAccent == null) this._chordAccent = e.data || "";
          }, { signal });
          sink.addEventListener("compositionend", (e) => {
            this._composing = false;
            let text = e.data || sink.value || "";
            sink.value = "";
            // A chord's composition is the dead accent an Option chord
            // left pending (M-x on ABC Extended). It ends on the next
            // key, so it holds that letter too: M-x a gives "ạ". Keep
            // the letter, drop the accent; a bare accent is nothing. A
            // letter with no accented form (c) comes as ".c": drop the
            // pending accent it starts with.
            if (this._chordComp) {
              this._chordComp = false;
              deadAfterChord = false;
              const accent = this._chordAccent;
              this._chordAccent = null;
              if (accent && text.startsWith(accent)) text = text.slice(accent.length);
              text = text.normalize("NFD").replace(/[\p{M}\p{Sk}]/gu, "");
            }
            if (text) {
              Telem.push(this, "intent", {
                win: activeWinId(), type: "insertCompositionText",
                from: -1, to: -1, text
              });
            }
          }, { signal });
          sink.addEventListener("beforeinput", (e) => {
            if (this._chordAt && performance.now() - this._chordAt < 200) {
              e.preventDefault();
              sink.value = "";
            }
          }, { signal });
          sink.addEventListener("input", () => {
            if (this._composing) return;
            let text = sink.value || "";
            sink.value = "";
            if (!text) return;
            if (deadAfterChord && text.length === 1) {
              deadAfterChord = false;
              text = stripAccent(text);
            } else if (this._chordAt && performance.now() - this._chordAt < 200) {
              return;
            }
            Telem.push(this, "intent", {
              win: activeWinId(), type: "insertText",
              from: -1, to: -1, text
            });
          }, { signal });
        };
        // Edit-menu copy and cut route through the BEAM server region.
        this.clipH = (e) => {
          if (e.target.closest && e.target.closest(".terminal-view")) return;
          const active = document.activeElement;
          if (active && active !== this.inputSink &&
              (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) return;
          if (e.type === "copy") {
            const nsel = window.getSelection();
            const sNode = nsel && (nsel.focusNode || nsel.anchorNode);
            const sEl = sNode && (sNode.nodeType === 1 ? sNode : sNode.parentElement);
            const inBuf = !!(sEl && (sEl.closest(".buf") || sEl.closest("c-input[data-input-start]")));
            if (nsel && !nsel.isCollapsed && !inBuf) return;
            e.preventDefault();
            const text = terminalSelection() || previewSelection();
            if (text) copyText(text);
            else this.pushEvent("copy", {});
            return;
          }
          if (e.type === "cut") {
            e.preventDefault();
            this.pushEvent("cut", {});
          }
        };
        window.addEventListener("copy", this.clipH, { signal });
        window.addEventListener("cut", this.clipH, { signal });
        this.handleEvent("clipboard", ({ text }) => {
          if (text) copyText(text);
        });
        // Scheme hands the desktop shell cookies for its native web views
        // (web-native-import-cookies!): the page passes them to the shell
        this.handleEvent("native-web-cookies", ({ json }) => {
          if (window.nativeWeb) window.nativeWeb.setCookies(JSON.parse(json));
        });
        // the desktop shell: the page sends the menu-bar tree to the system
        // menu bar, and a chosen item comes back here to run
        this.handleEvent("native-menu", ({ menus }) => {
          const tauri = window.__TAURI__ && window.__TAURI__.core;
          if (tauri) tauri.invoke("menu_set", { menus }).catch((e) => console.warn("native menu:", e));
        });
        window.addEventListener("compos-native-menu", (e) => {
          if (typeof e.detail === "string") this.pushEvent("app_menu_act", { id: e.detail });
        }, { signal });
        // browser use: Scheme asks, the shell does it, the answer goes back
        this.handleEvent("native-web-op", ({ json }) => {
          if (window.nativeWeb) window.nativeWeb.op(JSON.parse(json), (r) => this.pushEvent("native_web_reply", r));
        });

        // this TAB's frame rides the payload as data-frame (S5,
        // S13): sessionStorage carries it across reloads, per tab —
        // two tabs are two frames and stop fighting over win_rows
        if (this.el.dataset.frame) {
          sessionStorage.setItem("compos-frame", this.el.dataset.frame);
        }

        // mouse: a click selects the window and places point; a drag
        // leaves a native selection, mirrored into mark + point.
        // Positions are (logical line, char offset) — the server maps
        // them to bytes via the rope.
        const posIn = (node, offset) => {
          if (!node) return null;
          const el = node.nodeType === 1 ? node : node.parentElement;
          const lineEl = el && el.closest(".line");
          if (!lineEl) return null;
          const content = (lineEl.matches(".line-content") ? lineEl : lineEl.querySelector(".line-content"));
          const numEl = lineEl.querySelector(".linenum");
          if (!content || (!numEl && !lineEl.dataset.line)) return null;
          const field = el.closest(".semantic-direct > [data-col]");
          let col = field ? parseInt(field.dataset.col, 10) : 0, found = false;
          const walker = document.createTreeWalker(field || content, NodeFilter.SHOW_TEXT);
          let t;
          while ((t = walker.nextNode())) {
            if (t === node) { col += offset; found = true; break; }
            col += t.textContent.length;
          }
          if (!found && !content.contains(node)) col = 0;
          return { line: parseInt(lineEl.dataset.line || numEl.textContent, 10), col };
        };
        const inputEndByte = (inputEl) => {
          const start = parseInt(inputEl.dataset.inputStart, 10);
          if (isNaN(start)) return null;
          let bytes = 0;
          const walker = document.createTreeWalker(inputEl, NodeFilter.SHOW_TEXT);
          let t;
          while ((t = walker.nextNode())) {
            const p = t.parentElement;
            if (!p || p.closest(".cap-pop") || p.closest("[data-placeholder='1']")) continue;
            bytes += utf8.encode(t.textContent).length;
          }
          return start + bytes;
        };
        const inputByte = (inputEl, node, offset) => {
          const start = parseInt(inputEl.dataset.inputStart, 10);
          if (isNaN(start) || !node) return null;
          let target = node, at = offset, after = false;
          if (node.nodeType === 1) {
            const child = node.childNodes[offset];
            if (child) { target = child; at = 0; }
            else { target = node.lastChild; after = true; }
          }
          if (target && target !== inputEl && !inputEl.contains(target)) {
            return after ? inputEndByte(inputEl) : start;
          }
          let bytes = 0;
          const walker = document.createTreeWalker(inputEl, NodeFilter.SHOW_TEXT);
          let t;
          while ((t = walker.nextNode())) {
            const p = t.parentElement;
            if (!p || p.closest(".cap-pop")) continue;
            const isPh = !!p.closest("[data-placeholder='1']");
            const inside = target && (t === target || (t.contains && t.contains(target)) || (target.contains && target.contains(t)));
            if (inside && !after) {
              if (!isPh && t === target) bytes += utf8.encode(t.textContent.slice(0, at)).length;
              return start + bytes;
            }
            if (!isPh) bytes += utf8.encode(t.textContent).length;
            if (inside && after && t === target) return start + bytes;
          }
          return start + bytes;
        };
        const clampBufByte = (bufEl, node) => {
          const lines = bufEl.querySelectorAll(":scope > .line, :scope > .semantic-record > .line");
          if (!lines.length) return null;
          const rel = bufEl.compareDocumentPosition(node);
          return (rel & Node.DOCUMENT_POSITION_PRECEDING)
            ? parseInt(lines[0].dataset.s, 10)
            : lineEndByte(lines[lines.length - 1]);
        };
        const clearServerSurfaceSel = () => {
          if (this._mouseDown) return;
          const curSel = window.getSelection();
          if (curSel && curSel.rangeCount) {
            const n = curSel.focusNode || curSel.anchorNode;
            const el = n && (n.nodeType === 1 ? n : n.parentElement);
            if (el && (el.closest(".buf") || el.closest("c-input[data-input-start]"))) {
              curSel.removeAllRanges();
            }
          }
          this.inputSink?.focus({ preventScroll: true });
        };
        this._mouseDown = false;
        this._downPos = null;
        this._downInTerminal = null;
        window.addEventListener("pointerdown", (e) => {
          if (e.button === 0) {
            this._mouseDown = true;
            this._downPos = { x: e.clientX, y: e.clientY };
            this._downInTerminal = (e.target && e.target.closest) ? e.target.closest(".terminal-view") : null;
          }
        }, { capture: true, signal });
        window.addEventListener("pointercancel", () => {
          this._mouseDown = false;
          this._downPos = null;
          this._downInTerminal = null;
        }, { capture: true, signal });
        const caretAtPoint = (x, y) => {
          if (document.caretPositionFromPoint) {
            const cp = document.caretPositionFromPoint(x, y);
            if (cp && cp.offsetNode) return { node: cp.offsetNode, offset: cp.offset };
          } else if (document.caretRangeFromPoint) {
            const r = document.caretRangeFromPoint(x, y);
            if (r && r.startContainer) return { node: r.startContainer, offset: r.startOffset };
          }
          return null;
        };
        this.mouseH = (e) => {
          const downPos = this._downPos;
          const downTerm = this._downInTerminal;
          this._mouseDown = false;
          this._downPos = null;
          this._downInTerminal = null;
          if (window.splitResize && window.splitResize.isBusy()) return;
          if (e.button !== 0) return;
          const termView = downTerm || (e.target.closest && e.target.closest(".terminal-view"));
          if (termView) {
            const tWinEl = termView.closest(".window[data-win-id]");
            if (tWinEl && !tWinEl.classList.contains("active")) {
              this.pushEvent("mouse", { win: parseInt(tWinEl.dataset.winId, 10) });
            }
            return;
          }
          const dragged = !!(downPos && (Math.abs(e.clientX - downPos.x) >= 4 || Math.abs(e.clientY - downPos.y) >= 4));
          const sel = window.getSelection();
          const anchorEl = sel && sel.anchorNode
            ? (sel.anchorNode.nodeType === 1 ? sel.anchorNode : sel.anchorNode.parentElement)
            : null;
          const focusEl = sel && sel.focusNode
            ? (sel.focusNode.nodeType === 1 ? sel.focusNode : sel.focusNode.parentElement)
            : null;
          const selBuf = (anchorEl && anchorEl.closest(".buf")) || (focusEl && focusEl.closest(".buf"));
          // Handle a pointer drag in .buf even when mouseup lands outside it or over chrome.
          if (sel && !sel.isCollapsed && selBuf && (e.detail <= 1 || dragged)) {
            const selWinEl = selBuf.closest(".window[data-win-id]");
            if (selWinEl) {
              const swin = parseInt(selWinEl.dataset.winId, 10);
              const sv = parseInt(selBuf.dataset.v, 10);
              const sver = Number.isFinite(sv) ? sv : null;
              const a = selBuf.contains(sel.anchorNode)
                ? domByte(sel.anchorNode, sel.anchorOffset)
                : clampBufByte(selBuf, sel.anchorNode);
              const f = selBuf.contains(sel.focusNode)
                ? domByte(sel.focusNode, sel.focusOffset)
                : clampBufByte(selBuf, sel.focusNode);
              if (a != null && f != null && a !== f) {
                if (!selWinEl.classList.contains("active")) this.pushEvent("mouse", { win: swin });
                this.pushEvent("sel", { win: swin, point: f, mark: a, keep: false, transient: true, v: sver }, clearServerSurfaceSel);
                return;
              }
            }
          }
          const selInput = (anchorEl && anchorEl.closest("c-input[data-input-start]")) ||
            (focusEl && focusEl.closest("c-input[data-input-start]"));
          if (sel && !sel.isCollapsed && selInput && (e.detail <= 1 || dragged)) {
            const selWinEl = selInput.closest(".window[data-win-id]");
            if (selWinEl) {
              const swin = parseInt(selWinEl.dataset.winId, 10);
              const sv = parseInt(selInput.dataset.v, 10);
              const sver = Number.isFinite(sv) ? sv : null;
              const startByte = parseInt(selInput.dataset.inputStart, 10);
              const a = selInput.contains(sel.anchorNode)
                ? inputByte(selInput, sel.anchorNode, sel.anchorOffset)
                : ((selInput.compareDocumentPosition(sel.anchorNode) & Node.DOCUMENT_POSITION_PRECEDING) ? startByte : inputEndByte(selInput));
              const f = selInput.contains(sel.focusNode)
                ? inputByte(selInput, sel.focusNode, sel.focusOffset)
                : ((selInput.compareDocumentPosition(sel.focusNode) & Node.DOCUMENT_POSITION_PRECEDING) ? startByte : inputEndByte(selInput));
              if (a != null && f != null && a !== f) {
                if (!selWinEl.classList.contains("active")) this.pushEvent("mouse", { win: swin });
                this.pushEvent("sel", { win: swin, point: f, mark: a, keep: false, transient: true, v: sver }, clearServerSurfaceSel);
                return;
              }
            }
          }
          if (e.target.closest && e.target.closest("button, [phx-click]")) return;
          const winEl = e.target.closest && e.target.closest(".window[data-win-id]");
          if (!winEl) return;
          const win = parseInt(winEl.dataset.winId, 10);
          const buf = winEl.querySelector(".buf");
          if (buf && buf.contains(e.target)) {
            const v = parseInt(buf.dataset.v, 10);
            const ver = Number.isFinite(v) ? v : null;
            let pt = null;
            const cp = caretAtPoint(e.clientX, e.clientY);
            if (cp && buf.contains(cp.node)) pt = domByte(cp.node, cp.offset);
            if (pt == null && sel && sel.rangeCount && buf.contains(sel.focusNode)) {
              pt = domByte(sel.focusNode, sel.focusOffset);
            }
            if (pt == null) {
              const lines = buf.querySelectorAll(":scope > .line, :scope > .semantic-record > .line");
              const last = lines[lines.length - 1];
              if (last) pt = lineEndByte(last);
            }
            if (pt != null) {
              if (!winEl.classList.contains("active")) this.pushEvent("mouse", { win });
              const detail = e.detail >= 2 ? Math.min(3, e.detail) : 1;
              this.pushEvent("sel", {
                win, point: pt, mark: null,
                keep: !!e.shiftKey, extend: !!e.shiftKey,
                detail, v: ver
              }, clearServerSurfaceSel);
              if (detail <= 1 && !e.shiftKey) this.pushEvent("mouse_click", { win });
              return;
            }
          }
          const inputEl = e.target.closest && e.target.closest("c-input[data-input-start]");
          if (inputEl) {
            const v = parseInt(inputEl.dataset.v, 10);
            const ver = Number.isFinite(v) ? v : null;
            let pt = null;
            const cp = caretAtPoint(e.clientX, e.clientY);
            if (cp && inputEl.contains(cp.node)) pt = inputByte(inputEl, cp.node, cp.offset);
            if (pt == null && sel && sel.rangeCount && inputEl.contains(sel.focusNode)) {
              pt = inputByte(inputEl, sel.focusNode, sel.focusOffset);
            }
            if (pt == null) pt = inputEndByte(inputEl);
            if (pt != null) {
              if (!winEl.classList.contains("active")) this.pushEvent("mouse", { win });
              const detail = e.detail >= 2 ? Math.min(3, e.detail) : 1;
              this.pushEvent("sel", {
                win, point: pt, mark: null,
                keep: !!e.shiftKey, extend: !!e.shiftKey,
                detail, v: ver
              }, clearServerSurfaceSel);
              return;
            }
          }
          if (sel && !sel.isCollapsed) {
            if (winEl.contains(sel.anchorNode) && winEl.contains(sel.focusNode)) {
              const a = posIn(sel.anchorNode, sel.anchorOffset);
              const f = posIn(sel.focusNode, sel.focusOffset);
              if (a && f) {
                this.pushEvent("mouse_sel", { win, al: a.line, ac: a.col, fl: f.line, fc: f.col });
                return;
              }
            }
            // Native text selection in chat/block views: preserve it even when mouseup lands past the pane edge.
            const selWinEl = (anchorEl && anchorEl.closest(".window[data-win-id]")) || winEl;
            if (selWinEl && !selWinEl.classList.contains("active")) {
              this.pushEvent("mouse", { win: parseInt(selWinEl.dataset.winId, 10) });
            }
            return;
          }
          let pos = null;
          const cp = caretAtPoint(e.clientX, e.clientY);
          if (cp) pos = posIn(cp.node, cp.offset);
          this.pushEvent("mouse", pos ? { win, line: pos.line, col: pos.col } : { win });
          if (pos && e.detail <= 1) this.pushEvent("mouse_click", { win });
        };
        window.addEventListener("mouseup", this.mouseH, { signal });

        window.composKeys.viewport.call(this, signal);

        window.composKeys.errors.call(this, signal);

        // the system's light or dark appearance, for theme-follow-system
        if (window.composAppearance) window.composAppearance.watch(this);

        window.composKeys.scroll.call(this, signal);

        window.composKeys.focus.call(this, signal);
        if (window.splitResize) window.splitResize.attach(this, signal);
        this.attachInputSink();

        if (!document.hasFocus()) document.body.classList.add("unfocused");
        this.syncCursorFocus();
        this.syncKeyboardOwner();
        this.positionInputSink();
        if (window.tabScroll) window.tabScroll.sync();
      },
      updated() {
        if (this.bootCheck()) return;
        Telem.time("updated", () => this.afterPatch());
      },
      // A window the reader scrolled comes back from a layout
      // restore as a NEW element, so its scrollTop is 0 and the
      // saved offset (S1) has to go back on. Once per element:
      // a later patch must not fight a live scroll. The expando
      // lives exactly as long as the element does.
      restoreClientScroll() {
        document.querySelectorAll(".buf.client-scroll").forEach((el) => {
          if (el._composCtop) return;
          // the first sight of an element records the server's
          // scroll request without applying it: a reload must
          // not replay a scroll from before
          if (el._composScrollSeen === undefined) {
            el._composScrollSeen = el.dataset.scroll || "";
          }
          if (el.dataset.manual !== "true") {
            el._composCtop = true;
            return;
          }
          const want = parseInt(el.dataset.ctop || "0", 10);
          // an element with no height clamps the offset to 0 and
          // would come back at the top for good; leave it for a
          // patch that has a size
          if (want > 0 && el.clientHeight === 0) return;
          el._composCtop = true;
          if (want > 0) el.scrollTop = want;
        });
      },
      // The server scrolls a client-scrolled window in lines
      // (scroll-other-window, scroll-window!): the leaf carries
      // data-scroll="GEN:LINES", and a new generation moves the
      // container by that many of its own visual rows. The scroll
      // event then mirrors the pixel offset back (cscroll).
      applyScrollRequests() {
        document.querySelectorAll(".buf.client-scroll[data-scroll]").forEach((el) => {
          const req = el.dataset.scroll;
          if (el._composScrollSeen === undefined) { el._composScrollSeen = req; return; }
          if (req === el._composScrollSeen) return;
          el._composScrollSeen = req;
          const lines = parseInt(req.split(":")[1] || "0", 10);
          if (!lines) return;
          // round the distance down. A part-row left behind is an
          // overlap; a part-row skipped is a gap, and the reader
          // never learns what went by.
          const h = this.rowHeight(el.querySelector(".line"));
          const px = Math.sign(lines) * Math.floor(Math.abs(lines) * h);
          el.scrollTop = Math.max(0, el.scrollTop + px);
        });
      },
      // One visual row, wearing the line's own font, in both of the
      // page's coordinate spaces. Two things make the row unreadable
      // off a .line box: .line-content wraps, so one logical line can
      // measure many rows tall, and the CSS zoom on .editor-root
      // (ui-scale, and the browser's own zoom) scales what a rect
      // reports while scrollTop, clientHeight and offsetHeight stay in
      // layout px. A 20-row probe answers both at once, at any zoom
      // and any per-buffer text scale, and offsetHeight's rounding
      // divides away.
      rowMetrics(line) {
        const host =
          line && (line.matches(".line-content") ? line : line.querySelector(".line-content") || line);
        if (!host) return null;
        // Measuring appends a node inside the editable and forces a
        // layout, and afterPatch asks after every patch. The answer
        // moves with the font and the zoom, never with the patch
        // that asked, so keep it per host and touch the DOM only
        // when one of those moves. Probing under the caret on every
        // write from another window is what reported a byte past
        // point, and an unechoed report holds the caret for three
        // seconds.
        const rcs = getComputedStyle(host);
        // fonts.status flips once when a web font lands: a metric
        // measured before it did is wrong, and nothing else moves.
        const rkey = rcs.fontFamily + "|" + rcs.fontSize + "|" + rcs.lineHeight + "|" +
          this.zoomRatio() + "|" + (document.fonts ? document.fonts.status : "");
        this._rowMetrics = this._rowMetrics || new WeakMap();
        const rhit = this._rowMetrics.get(host);
        if (rhit && rhit.key === rkey) return rhit.val;
        const probe = document.createElement("span");
        probe.dataset.probe = "1";
        probe.style.cssText =
          "position:absolute;visibility:hidden;white-space:pre;left:-9999px;top:0";
        probe.textContent = "0\n".repeat(20).slice(0, -1);
        host.appendChild(probe);
        const visual = probe.getBoundingClientRect().height / 20;
        const layout = probe.offsetHeight / 20;
        probe.remove();
        const rval = visual > 0 && layout > 0 ? { visual, layout } : null;
        this._rowMetrics.set(host, { key: rkey, val: rval });
        return rval;
      },
      // The height that actually shows text. clientHeight is the
      // padding box, and .buf pads 12px and 22px (a writing buffer
      // far more) — counting that as a row and a half made a page
      // advance past rows the reader never saw. getComputedStyle
      // answers in layout px, the same space as clientHeight.
      textHeight(el) {
        const cs = getComputedStyle(el);
        const pad = (parseFloat(cs.paddingTop) || 0) + (parseFloat(cs.paddingBottom) || 0);
        return Math.max(0, el.clientHeight - pad);
      },
      // What a rect is scaled by against the layout box: the CSS
      // zoom on .editor-root (ui-scale, and the browser's own).
      // Measured on the root, so it needs to know neither the zoom
      // nor which engine draws it.
      zoomRatio() {
        const root = document.querySelector(".editor-root");
        const h = root && root.offsetHeight;
        if (!h) return 1;
        const r = root.getBoundingClientRect().height / h;
        return r > 0 ? r : 1;
      },
      // the row that scrollTop and clientHeight speak in
      rowHeight(line) {
        const m = this.rowMetrics(line);
        return (m && m.layout) || this.rowPx || 22;
      },
      placeCompletionDocs() {
        const doc = document.querySelector(".window.active .cap-doc");
        if (!doc) return;
        const popup = doc.closest(".cap-pop");
        if (!popup) return;
        if (!doc.matches(":popover-open")) doc.showPopover();
        const zoom = this.zoomRatio();
        doc.style.width = Math.min(440, window.innerWidth - 16) / zoom + "px";
        const p = popup.getBoundingClientRect();
        const right = window.innerWidth - p.right - 16;
        const left = p.left - 16;
        const beside = Math.max(right, left) >= 240;
        if (beside) doc.style.width = Math.min(440, Math.max(right, left)) / zoom + "px";
        const d = doc.getBoundingClientRect();
        const x = beside ? (right >= left ? p.right + 8 : p.left - d.width - 8)
          : Math.max(8, Math.min(p.left, window.innerWidth - d.width - 8));
        const y = beside ? p.top : p.bottom + 8;
        doc.style.left = x / zoom + "px";
        doc.style.top = Math.max(8, Math.min(y, window.innerHeight - d.height - 8)) / zoom + "px";
      },
      afterPatch() {
        this.applyWhichKeyFilter();
        this.restoreClientScroll();
        this.applyScrollRequests();
        this.syncCursorFocus();
        this.syncKeyboardOwner();
        this.positionInputSink();
        this.placeCompletionDocs();
        clearTimeout(this._wrt);
        this._wrt = setTimeout(() => Telem.time("win-rows", this.sendWinRows), 30);
        window.composRemeasure();

        // Client-scrolled buffers (.buf.client-scroll) ship every line:
        // keep the active server cursor (or current row) in view unless
        // the reader pinned the window with a manual scroll.
        if (this._mouseDown) return;
        document.querySelectorAll(".buf.client-scroll").forEach((container) => {
          if (container.dataset.manual === "true") return;
          const target = container.querySelector(".cursor") || container.querySelector(".line.hl-line");
          if (!target) return;
          const eb = target.getBoundingClientRect();
          const cb = container.getBoundingClientRect();
          if (eb.height > 0 && (eb.top < cb.top || eb.bottom > cb.bottom)) {
            container._composSelfScroll = performance.now();
            target.scrollIntoView({ block: "center" });
          }
        });
      },
      destroyed() {
        Telem.detach(this);
        this.clientErrorsConnected = false;
        if (this.listeners) this.listeners.abort();
        clearTimeout(this.tabWalkT);
        if (this.sink) this.sink.remove();
      }
    }
  };

  const csrf = document.querySelector("meta[name='csrf-token']").getAttribute("content");
  const liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
    hooks: Hooks,
    // The daemon restarts in a few seconds. The default wait between
    // tries grows to 5 s, so the page came back seconds after the daemon
    // did. A refused try on this machine costs nothing: try four times
    // a second for the first minute, then every 2 s.
    reconnectAfterMs: (tries) => (tries <= 240 ? 250 : 2000),
    // strip-slide.js copies the old panes before a strip scroll replaces
    // them; window-motion.js measures them before a tree change moves them;
    // row-motion.js notes the order of list rows and slides the moved ones
    dom: {
      onBeforeElUpdated: (from, to) => {
        if (window.stripSlide) window.stripSlide.before(from, to);
        if (window.windowMotion) window.windowMotion.before(from, to);
        if (window.rowMotion) window.rowMotion.before();
      },
      onPatchEnd: () => {
        if (window.stripSlide) window.stripSlide.after();
        if (window.windowMotion) window.windowMotion.after();
        if (window.rowMotion) window.rowMotion.after();
        if (window.splitResize) window.splitResize.after();
        if (window.nativeWeb) window.nativeWeb.sync();
        if (window.tabScroll) window.tabScroll.sync();
      }
    },
    params: () => ({
      _csrf_token: csrf,
      origin: window.location.origin,
      // the desktop shell draws live web pages natively, so no site
      // can refuse them: browse need not ask whether a site frames
      native_web: !!(window.__TAURI__ && window.__TAURI__.core),
      // per-tab frame id; one-shot migration claims the old
      // per-profile key for the first tab that connects
      frame:
        sessionStorage.getItem("compos-frame") ||
        (() => {
          const old = localStorage.getItem("compos-frame");
          if (old) {
            localStorage.removeItem("compos-frame");
            sessionStorage.setItem("compos-frame", old);
          }
          return old;
        })()
    })
  });
  liveSocket.connect();
  // A tab in the background runs its timers late. When it shows again
  // and the socket is down, try at once.
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden && !liveSocket.isConnected()) liveSocket.connect();
  });
  if (liveSocket.disableDebug) liveSocket.disableDebug();

