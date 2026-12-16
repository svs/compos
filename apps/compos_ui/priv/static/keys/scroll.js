// The Keys hook's scroll: the wheel over server-scrolled windows, and the position of
// client-scrolled ones.
// Keys.mounted calls this with the hook as `this` and the hook's abort
// signal, so every listener here goes when the hook does.
window.composKeys = window.composKeys || {};
window.composKeys.scroll = function (signal) {
  // wheel scrolls the server-side viewport of the hovered window
  // (falling back to the active one) — batched to one round-trip
  // per animation frame. Raw wheel events fire at native OS
  // resolution (60-100+/sec on a trackpad); sending every line
  // crossing as its own pushEvent means a full server diff/patch
  // cycle on nearly every tick of a fast scroll. Summing into one
  // flush per frame cuts round-trips without changing the line
  // math.
  //
  // Pending lines are kept PER WINDOW: one accumulator would
  // credit a scroll over window A to whichever window happened to
  // flush, which is wrong the moment a frame has more than one.
  this.wheelAcc = 0;
  this.wheelPending = new Map();
  this.wheelScheduled = false;
  this.flushWheel = () => {
    this.wheelScheduled = false;
    for (const [win, lines] of this.wheelPending) {
      if (lines !== 0) {
        this.pushEvent("scroll", win === null ? { lines } : { lines, win });
      }
    }
    this.wheelPending.clear();
  };
  this.wheelH = (e) => {
    // followed block lists (a chat transcript), diff cards
    // (.diff-scroll) and buffers under the ship-all threshold
    // (.buf.client-scroll) own their scrolling natively — the
    // server viewport only drives large line-grid buffers
    // still using the windowed path
    if (
      e.target.closest &&
      e.target.closest("[data-block-list], .blocks-scroll, .buf.client-scroll, .terminal-view, c-tabs, .dseg-tabs")
    )
      return;
    e.preventDefault();
    this.wheelAcc += e.deltaY;
    const lines = Math.trunc(this.wheelAcc / this.lineHeight);
    if (lines !== 0) {
      this.wheelAcc -= lines * this.lineHeight;
      const winEl = e.target.closest && e.target.closest(".window[data-win-id]");
      const win = winEl ? parseInt(winEl.dataset.winId, 10) : null;
      this.wheelPending.set(win, (this.wheelPending.get(win) || 0) + lines);
      if (!this.wheelScheduled) {
        this.wheelScheduled = true;
        requestAnimationFrame(this.flushWheel);
      }
    }
  };
  window.addEventListener("wheel", this.wheelH, { passive: false, signal });

  // client-scrolled buffers mirror their position into the
  // daemon (S1): scroll doesn't bubble, so capture it, and
  // debounce per window. On mount, a pinned window gets its
  // saved offset back.
  this.cscrollTimers = new Map();
  this.cscrollH = (e) => {
    const el = e.target;
    if (!(el instanceof Element) || !el.matches(".buf.client-scroll")) return;
    // a window being hidden scrolls itself to 0; that is not
    // the reader (see BlockFollow.scrollH)
    if (!el.isConnected || el.clientHeight === 0) return;
    // neither is a scroll WE made to keep point in view. It
    // reports as a pin (S1 sets manual), and a pinned window
    // stops following: the first imenu step would scroll, and
    // every step after it would mark the row and leave the
    // window where it was — a preview that quits after one
    // move. The mark expires, so a reader scroll right after
    // ours still counts.
    if (el._composSelfScroll && performance.now() - el._composSelfScroll < 300) return;
    const winEl = el.closest(".window[data-win-id]");
    if (!winEl) return;
    const win = parseInt(winEl.dataset.winId, 10);
    clearTimeout(this.cscrollTimers.get(win));
    this.cscrollTimers.set(win, setTimeout(() => {
      this.pushEvent("cscroll", { win, top: Math.round(el.scrollTop) });
      window.composRemeasure();
    }, 250));
  };
  window.addEventListener("scroll", this.cscrollH, { capture: true, signal });
  this.restoreClientScroll();
};
