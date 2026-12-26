window.addEventListener("phx:page-loading-stop", () => {
  const bg = getComputedStyle(document.documentElement).getPropertyValue("--default-bg").trim();
  const meta = document.querySelector('meta[name="theme-color"]');
  if (bg && meta) meta.setAttribute("content", bg);
});


// the same named keys as the desktop client (app.js NAMED)
const NAMED = {
  Enter: "RET", Backspace: "DEL", Delete: "<delete>", Tab: "TAB", Escape: "ESC", " ": "SPC",
  ArrowUp: "<up>", ArrowDown: "<down>", ArrowLeft: "<left>", ArrowRight: "<right>",
  Home: "<home>", End: "<end>", PageUp: "<prior>", PageDown: "<next>"
};
const keyOf = (ch) => NAMED[ch] || ch;

// the unsent message. localStorage, so it is there after a reload and after
// iOS closed the app; sessionStorage is where an older page kept it
const DRAFT = "compos-draft-m";
const draftGet = () => { try { return localStorage.getItem(DRAFT) || sessionStorage.getItem(DRAFT) || ""; } catch (e) { return ""; } };
const draftPut = (text) => {
  try {
    sessionStorage.removeItem(DRAFT);
    if (text) localStorage.setItem(DRAFT, text); else localStorage.removeItem(DRAFT);
  } catch (e) {}
};
// what the box holds, after what was sent and not yet answered for
const draftSave = () => {
  const input = document.getElementById("composer");
  if (input && input.hhBound) draftPut([...input.hhSending, input.value].filter(Boolean).join("\n"));
};
window.addEventListener("pagehide", draftSave);
document.addEventListener("visibilitychange", draftSave);
// a reload now would take the keyboard, or the words, from the reader
const typing = () => {
  const at = document.activeElement, input = document.getElementById("composer");
  return !!(at && /^(INPUT|TEXTAREA)$/.test(at.tagName)) || !!(input && (input.value || (input.hhSending || []).length));
};

const Hooks = {
  // a followed block list (a chat transcript): stay at the bottom
  // while the reader is there, and hand links to the server
  BlockFollow: {
    mounted() {
      this.stick = this.el.dataset.stick !== "false";
      this.followSeq = parseInt(this.el.dataset.followSeq || "0", 10);
      // Only the reader's hand moves the place. A scroll they did not
      // make (the hook's own placement, a reflow while a reply streams)
      // neither drops the tail nor records a new place.
      this.handAt = 0;
      this.touching = false;
      this.handH = (e) => {
        this.handAt = Date.now();
        if (e.type === "touchstart") this.touching = true;
        else if (e.type === "touchend" || e.type === "touchcancel") this.touching = false;
      };
      ["touchstart", "touchmove", "touchend", "touchcancel", "wheel", "pointerdown"].forEach((t) =>
        this.el.addEventListener(t, this.handH, { passive: true }));
      this.scrollH = () => {
        const s = this.el;
        if (!s.isConnected || s.clientHeight === 0) return;
        const tail = s.scrollHeight - s.scrollTop - s.clientHeight < 40;
        if (!this.byHand()) { if (this.stick && !tail) this.place(); return; }
        this.handAt = Date.now();
        this.stick = tail;
        clearTimeout(this.report);
        this.report = setTimeout(() => {
          // the block at the top and its offset too: a chat shown again
          // comes back to that block even when its height changed meanwhile
          const b = this.stick ? null : this.topBlock();
          const anchor = b ? parseInt(b.el.dataset.index, 10) : null;
          this.pushEvent("follow_place", {
            buf: this.el.dataset.buf, stick: this.stick, top: Math.round(s.scrollTop), seq: this.followSeq,
            anchor: Number.isInteger(anchor) ? anchor : null,
            offset: b ? Math.round(b.top - s.getBoundingClientRect().top) : 0
          });
        }, 250);
      };
      this.el.addEventListener("scroll", this.scrollH, { passive: true });
      this.linkH = (e) => {
        const link = e.target.closest && e.target.closest("a[href]");
        if (!link || !this.el.contains(link)) return;
        const href = link.getAttribute("href") || "";
        if (href === "" || href.startsWith("#")) return;
        e.preventDefault();
        this.pushEvent("preview_link", { win: parseInt(this.el.dataset.win, 10), href });
      };
      this.el.addEventListener("click", this.linkH);
      this.buf = this.el.dataset.buf;
      this.restore();
    },
    // a chat shown again: where the reader left it, else at the bottom
    restore(asked) {
      const s = this.el;
      this.stick = s.dataset.stick !== "false";
      if (this.stick) return this.place();
      const go = () => {
        // a tap that asked for the place (a summary's previous link) is no scroll
        if (this.stick || (!asked && this.byHand()) || !s.isConnected) return;
        const a = s.dataset.scrollAnchor;
        const saved = a ? s.querySelector(`[data-index="${a}"]`) : null;
        if (saved) s.scrollTop += saved.getBoundingClientRect().top - s.getBoundingClientRect().top - parseInt(s.dataset.scrollOffset || "0", 10);
        else s.scrollTop = Math.min(parseInt(s.dataset.scrollTop || "0", 10), Math.max(0, s.scrollHeight - s.clientHeight));
      };
      // once now, and again when the page has laid the blocks out
      go();
      requestAnimationFrame(go);
    },
    // a finger on the glass, or its momentum still running: the page
    // must not move under it (iOS also stops the fling on a scrollTop write)
    byHand() { return this.touching || Date.now() - this.handAt < 600; },
    // The block at the top of the view and where it sits. A reply
    // streaming below and a reveal of earlier blocks above both leave
    // this block where the reader sees it (iOS has no overflow-anchor).
    topBlock() {
      const s = this.el, r = s.getBoundingClientRect();
      const hit = document.elementFromPoint(r.left + r.width / 2, Math.max(r.top, 0) + 2);
      let block = hit && hit.closest && hit.closest("[data-index]");
      if (!block || !s.contains(block)) block = [...s.children].find((c) => c.getBoundingClientRect().bottom > r.top);
      return block ? { el: block, top: block.getBoundingClientRect().top } : null;
    },
    beforeUpdate() { this.pin = this.stick ? null : this.topBlock(); },
    updated() {
      const seq = parseInt(this.el.dataset.followSeq || "0", 10);
      if (this.el.dataset.buf !== this.buf) { this.buf = this.el.dataset.buf; this.followSeq = seq; this.pin = null; this.restore(); return; }
      // chat-to-bottom asked to follow again, chat-to-top to go to a place
      else if (seq !== this.followSeq) {
        this.stick = this.el.dataset.stick !== "false";
        if (!this.stick) { this.followSeq = seq; this.pin = null; this.restore(true); return; }
      }
      this.followSeq = seq;
      if (this.stick) this.place();
      else if (this.pin && this.pin.el.isConnected && !this.touching) {
        const delta = this.pin.el.getBoundingClientRect().top - this.pin.top;
        if (Math.abs(delta) > 1) this.el.scrollTop += delta;
      }
      this.pin = null;
    },
    place() { const s = this.el; if (this.stick && !this.byHand()) s.scrollTop = s.scrollHeight; },
    destroyed() {
      this.el.removeEventListener("scroll", this.scrollH); this.el.removeEventListener("click", this.linkH);
      ["touchstart", "touchmove", "touchend", "touchcancel", "wheel", "pointerdown"].forEach((t) => this.el.removeEventListener(t, this.handH));
      clearTimeout(this.report);
    }
  },
  Handheld: {
    mounted() {
      this.popH = (e) => this.popped(e);
      window.addEventListener("popstate", this.popH);
      this.remember();
      this.visited();
      this.bootCheck();
      this.viewport();
      this.resizeH = () => this.viewport();
      window.addEventListener("resize", this.resizeH);
      this.handleEvent("navigate", ({ url }) => { window.location.href = url; });
      this.bind();
    },
    updated() { this.remember(); this.visited(); this.bootCheck(); this.bind(); },
    destroyed() { window.removeEventListener("resize", this.resizeH); window.removeEventListener("popstate", this.popH); },

    // Back works everywhere. Each place the phone goes is an entry of the
    // browser's history under the same address: {i, at, layer}, AT the buffer
    // and LAYER what lies over it. The server says where the phone is; this
    // only keeps the entries in step with it
    place() {
      const d = this.el.dataset;
      return d.at ? { at: d.at, list: d.list || "", layer: d.layer ? "over" : "" } : null;
    },
    same(a, b) { return !!a && !!b && a.at === b.at && (a.layer || "") === (b.layer || ""); },
    entry() { return (history.state && history.state.hh) || null; },
    mark(p, push) {
      const e = this.entry(), i = e ? e.i : 0;
      const hh = { i: push ? i + 1 : i, at: p.at, layer: p.layer };
      if (push) history.pushState({ hh }, "");
      else history.replaceState({ ...(history.state || {}), hh }, "");
      this.i = hh.i;
    },
    visited() {
      const now = this.place(), was = this.here;
      if (!now) return;
      this.here = now;
      if (this.popping) return;
      if (!was) return this.mark(now, false);
      if (this.same(was, now)) return;
      // what lay over the buffer is gone, a page closed to its list, or the
      // list's next page took its place: no new place to come back to
      const over = !!was.layer;
      const closed = !!was.list && now.at === was.list && !now.layer;
      const sibling = !!now.list && now.list === was.list && !now.layer;
      this.mark(now, !(over || closed || sibling));
    },
    reconnected() { setTimeout(() => this.catchUp(), 100); },
    // a Back that came while another was on its way, or with no server
    catchUp() {
      if (!this.late || this.popping || !alive()) return;
      this.late = false;
      this.popped({ state: history.state });
    },
    popped(e) {
      const to = e.state && e.state.hh;
      if (!to || !this.here) return;
      if (this.popping || !alive()) { this.late = true; return; }
      const was = this.here, forward = to.i > this.i;
      this.i = to.i;
      this.popping = true;
      this.pushEvent("back", { buf: to.at, forward }, () => {
        this.popping = false;
        const now = this.here = this.place() || this.here;
        // the history already moved on: go where it stands
        if (this.late) return this.catchUp();
        // nothing moved (the buffer is gone, or it is the same place twice):
        // go one further, but never out of the page
        if (this.same(was, now)) { if (!forward && to.i > 0) history.back(); else this.mark(now, false); }
        else if (!this.same(now, to)) this.mark(now, !forward);
      });
    },
    // a message the server did not answer for goes back in the box
    disconnected() {
      // a Back the server did not answer is asked again once it is there
      if (this.popping) { this.popping = false; this.late = true; }
      const input = document.getElementById("composer");
      if (!input || !input.hhBound || !input.hhSending.length) return;
      input.value = [...input.hhSending, input.value].filter(Boolean).join("\n");
      input.hhSending = [];
      input.hhArm();
    },

    // the frame this tab holds, so a reload comes back to it
    remember() {
      const f = this.el.dataset.frame;
      if (f) { try { sessionStorage.setItem("compos-frame-m", f); } catch (e) {} }
    },
    // a daemon restart changes the boot id: this page reloads, but not
    // under someone who types; the next look after that does it
    bootCheck() {
      if (typing()) return;
      const meta = document.querySelector('meta[name="boot-id"]');
      const boot = meta && meta.getAttribute("content");
      if (boot && this.el.dataset.boot && boot !== this.el.dataset.boot) { window.location.reload(); return; }
      // a saved stylesheet or script: this page holds the old ones
      const assets = document.querySelector('meta[name="assets"]');
      const have = assets && assets.getAttribute("content");
      if (have && this.el.dataset.assets && have !== this.el.dataset.assets) window.location.reload();
    },
    // the rows the one window has room for
    viewport() {
      const body = this.el.querySelector(".hh-body");
      const h = body && body.clientHeight > 0 ? body.clientHeight : window.innerHeight - 160;
      const rows = Math.max(8, Math.floor(h / 19.5));
      if (rows !== this.rows) { this.rows = rows; this.pushEvent("viewport", { rows }); }
    },
    bind() { this.bindComposer(); this.bindPrompt(); },

    // the composer: RET or Send sends the message to the chat on show,
    // S-RET starts a new line; the box grows with its text. The server
    // never patches it, so a draft and its height stay. The draft is kept
    // outside the page too, until the server has the message: a reload puts
    // it back, and a page that is not connected keeps it in the box
    bindComposer() {
      const input = document.getElementById("composer");
      const send = document.getElementById("composer-send");
      if (!input || input.hhBound) return;
      input.hhBound = true;
      input.hhSending = [];
      const arm = input.hhArm = () => {
        draftSave();
        if (send) send.classList.toggle("armed", !!input.value.trim());
        // a taller box makes the transcript shorter: a reader at its end stays there
        const s = this.el.querySelector(".ag-scroll");
        const end = s && s.scrollHeight - s.scrollTop - s.clientHeight < 40;
        input.style.height = "auto";
        input.style.height = input.scrollHeight + "px";
        if (end) s.scrollTop = s.scrollHeight;
      };
      const submit = () => {
        const text = input.value;
        if (!text.trim() || !alive()) return;
        input.hhSending.push(text);
        input.value = "";
        arm();
        this.pushEvent("compose", { text }, () => {
          const i = input.hhSending.indexOf(text);
          if (i >= 0) input.hhSending.splice(i, 1);
          draftSave();
        });
      };
      input.addEventListener("input", arm);
      input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); submit(); } });
      // a tap on Send sends at once; a second one right after it, with the
      // box empty, steers the running turn with that message
      let tapped = 0;
      if (send) send.addEventListener("click", () => {
        const again = Date.now() - tapped < 700 && !input.value.trim();
        tapped = again ? 0 : Date.now();
        if (!again) submit();
        else if (alive()) this.pushEvent("steer", {});
      });
      // dictation can write without an input event
      for (const ev of ["keyup", "compositionend", "change"]) input.addEventListener(ev, draftSave);
      input.addEventListener("blur", () => { draftSave(); setTimeout(() => this.bootCheck(), 300); });
      if (!input.value) input.value = draftGet();
      if (input.value) arm();
    },

    // a prompt's field: each change goes to the prompt as keys, so its
    // rows narrow as you type; RET takes, Escape cancels. The marks are
    // properties: a patch strips an attribute the server did not send, and
    // a field bound again at each patch sends each letter once more
    bindPrompt() {
      const input = document.getElementById("mb-input");
      if (!input) return;
      // the next prompt can take over the same field, and a patch leaves
      // the text of a focused field alone: start from the prompt's own input
      if (input.hhBound && input.hhPrompt !== input.dataset.prompt) input.value = input.dataset.input || "";
      if (input.hhPrompt !== input.dataset.prompt || document.activeElement !== input) input.hhLast = input.value || "";
      input.hhPrompt = input.dataset.prompt;
      if (input.hhBound) return;
      input.hhBound = true;
      input.addEventListener("keydown", (e) => {
        if (e.key === "Enter") { e.preventDefault(); this.pushEvent("key", { k: "RET" }); }
        else if (e.key === "Escape") { e.preventDefault(); this.pushEvent("key", { k: "C-g" }); }
        else if (e.key === "ArrowUp" || e.key === "ArrowDown" || e.key === "Tab") { e.preventDefault(); this.pushEvent("key", { k: keyOf(e.key) }); }
      });
      input.addEventListener("input", () => {
        const now = input.value, last = input.hhLast;
        let common = 0;
        while (common < now.length && common < last.length && now[common] === last[common]) common++;
        const ks = [];
        for (let i = common; i < last.length; i++) ks.push("DEL");
        for (const ch of Array.from(now.slice(common))) ks.push(keyOf(ch));
        input.hhLast = now;
        if (ks.length) this.pushEvent("keys", { ks });
      });
      setTimeout(() => input.focus(), 50);
    }
  }
};

const csrf = document.querySelector("meta[name='csrf-token']").getAttribute("content");
const liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
  hooks: Hooks,
  // Back off gently: over cellular and Tailscale a WebSocket handshake
  // takes longer than localhost, and hammering every 250 ms thrashes it.
  reconnectAfterMs: (tries) => ([250, 500, 1000, 2000, 5000][tries - 1] || 5000),
  // Keep Phoenix's 30 s heartbeat so cellular/DERP jitter does not
  // falsely declare the socket dead.
  heartbeatIntervalMs: 30000,
  // LiveView answers some closes with one blind reload 5 to 10 s later. A
  // restart takes longer, so that reload finds no server and the page stays
  // dead. The watch below reloads when the server answers; this one waits.
  reloadJitterMin: 60000, reloadJitterMax: 60000, failsafeJitter: 60000,
  params: () => ({
    _csrf_token: csrf,
    // the phone tab is its own frame, remembered per tab
    frame: sessionStorage.getItem("compos-frame-m")
  })
});
liveSocket.connect();
// A tab in the background runs its timers late. When it shows again
// and the socket is down, try at once.
document.addEventListener("visibilitychange", () => {
  if (!document.hidden && !liveSocket.isConnected()) liveSocket.connect();
});
window.addEventListener("online", () => {
  if (!liveSocket.isConnected()) liveSocket.connect();
});
// The page is alive when its view is joined. A page in sight that is not
// alive says so and reconnects the socket. It only reloads the document
// when the server's boot-id or assets changed, or after 20 s stuck with a
// 60 s cooldown so cellular/Tailscale latency never causes a reload loop.
const alive = () => {
  const main = document.querySelector("[data-phx-main]");
  return liveSocket.isConnected() && !!main && main.classList.contains("phx-connected");
};
const metaAttr = (html, name) => {
  const m = html.match(new RegExp('<meta\\s+name="' + name + '"\\s+content="([^"]*)"', "i"));
  return m ? m[1] : null;
};
const reloadCooldownOk = () => {
  try {
    const last = Number(sessionStorage.getItem("compos-m-last-reload") || 0);
    return Date.now() - last > 60000;
  } catch (e) { return true; }
};
const markReload = () => {
  try { sessionStorage.setItem("compos-m-last-reload", String(Date.now())); } catch (e) {}
};
let downSince = 0, asking = false, lastProbe = 0;
const watch = async () => {
  const ok = document.hidden || alive();
  if (ok) { downSince = 0; lastProbe = 0; }
  else if (!downSince) downSince = Date.now();
  const down = ok ? 0 : Date.now() - downSince;
  document.documentElement.classList.toggle("hh-offline", down >= 3000);
  if (down >= 5000 && !liveSocket.isConnected()) liveSocket.connect();
  if (down < 15000 || asking || Date.now() - lastProbe < 5000) return;
  asking = true;
  lastProbe = Date.now();
  const gone = new AbortController();
  const timer = setTimeout(() => gone.abort(), 5000);
  try {
    const r = await fetch(window.location.href, { cache: "no-store", signal: gone.signal });
    if (r.ok && !alive()) {
      const html = await r.text();
      const curBoot = document.querySelector('meta[name="boot-id"]')?.getAttribute("content");
      const curAssets = document.querySelector('meta[name="assets"]')?.getAttribute("content");
      const nextBoot = metaAttr(html, "boot-id");
      const nextAssets = metaAttr(html, "assets");
      const versionChanged = (curBoot && nextBoot && curBoot !== nextBoot) ||
        (curAssets && nextAssets && curAssets !== nextAssets);
      if (versionChanged || (down >= 20000 && reloadCooldownOk())) {
        markReload();
        window.location.reload();
      }
    }
  } catch (e) { /* no server yet: try again on the next probe */ }
  clearTimeout(timer);
  asking = false;
};
setInterval(watch, 1000);
if (liveSocket.disableDebug) liveSocket.disableDebug();

