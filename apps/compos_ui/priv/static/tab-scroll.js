// Scroll each overflowing tab bar so the selected tab stays in view.
// Covers the frame top bar (.ml-tabs), window header bars (.dseg-tabs > c-tabs),
// minibuffer tab bars (.mb-tabs), and in-page ui/tabs rows.
//
// Adjusts scroller.scrollLeft directly instead of calling scrollIntoView so an
// outer buffer or viewport never moves. Tracks the last synced tab and scroller
// size so unrelated patches do not fight a manual horizontal scroll.
(() => {
  const ACTIVE_SEL =
    ":scope > .c-tab-on, :scope > .ml-tab-on, :scope > c-tab[current='true'], :scope > c-tab[selected='true']";
  const REAL_TAB_SEL = ":scope > c-tab:not(.ml-tab-more)";
  const seen = new WeakMap();

  function findScroller(tabs, wrap) {
    if (tabs.scrollWidth > tabs.clientWidth + 1) return tabs;
    if (wrap && wrap.scrollWidth > wrap.clientWidth + 1) return wrap;
    return null;
  }

  function scrollActiveIntoView(tabs) {
    if (tabs.closest && tabs.closest(".strip-ghost, .motion-ghost")) return;
    const active = tabs.querySelector(ACTIVE_SEL);
    if (!active) return;

    const wrap = tabs.closest && tabs.closest(".dseg-tabs");
    const scroller = findScroller(tabs, wrap);
    if (!scroller) {
      seen.delete(tabs);
      if (wrap) seen.delete(wrap);
      return;
    }

    const realTabs = [...tabs.querySelectorAll(REAL_TAB_SEL)];
    const activeIdx = realTabs.indexOf(active);
    const tabKey =
      (active.dataset && (active.dataset.pick || active.dataset.click)) ||
      (active.getAttribute && active.getAttribute("phx-value-id")) ||
      active.textContent ||
      "";
    const sig = `${activeIdx}|${realTabs.length}|${tabKey}`;
    const width = scroller.clientWidth;
    const total = scroller.scrollWidth;

    const prev = seen.get(scroller);
    if (prev && prev.el === active && prev.sig === sig && prev.width === width && prev.total === total) {
      return;
    }
    seen.set(scroller, { el: active, sig, width, total });

    const sRect = scroller.getBoundingClientRect();
    const tRect = active.getBoundingClientRect();
    if (!(sRect.width > 0) || !(tRect.width > 0)) return;

    const k = (scroller.offsetWidth ? sRect.width / scroller.offsetWidth : 1) || 1;
    const clientLeft = scroller.clientLeft || 0;
    const viewLeft = (tRect.left - sRect.left) / k - clientLeft;
    const viewRight = (tRect.right - sRect.left) / k - clientLeft;
    const tabWidth = viewRight - viewLeft;
    const maxScroll = Math.max(0, total - width);
    const cur = scroller.scrollLeft;
    const pad = tabWidth + 32 <= width ? Math.min(16, Math.floor(width / 6)) : 0;

    const firstTab = realTabs[0];
    const lastTab = realTabs[realTabs.length - 1];
    let target = cur;

    if (tabWidth >= width) {
      target = cur + viewLeft;
    } else if (active === firstTab && cur > 0 && cur + viewRight <= width) {
      target = 0;
    } else if (active === lastTab && cur < maxScroll && total - (cur + viewLeft) <= width) {
      target = maxScroll;
    } else if (viewLeft < pad) {
      target = cur + viewLeft - pad;
    } else if (viewRight > width - pad) {
      target = cur + viewRight - width + pad;
    }

    target = Math.max(0, Math.min(maxScroll, Math.round(target)));
    if (Math.abs(target - cur) >= 1) {
      scroller.scrollLeft = target;
    }
  }

  function sync(root) {
    const scope = root || (typeof document !== "undefined" ? document : null);
    if (!scope || !scope.querySelectorAll) return;
    scope.querySelectorAll("c-tabs").forEach(scrollActiveIntoView);
  }

  let resizeRaf = 0;
  function onResize() {
    if (resizeRaf || typeof requestAnimationFrame !== "function") return;
    resizeRaf = requestAnimationFrame(() => {
      resizeRaf = 0;
      sync();
    });
  }

  if (typeof window !== "undefined") {
    window.tabScroll = { sync };
    if (window.addEventListener) {
      window.addEventListener("resize", onResize, { passive: true });
    }
  }
  if (typeof document !== "undefined" && document.fonts && document.fonts.ready) {
    document.fonts.ready.then(() => sync());
  }
})();
