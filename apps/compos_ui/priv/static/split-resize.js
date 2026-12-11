// Drag a horizontal split divider to resize the two adjacent columns.
// Updates inline flex ratios directly during the drag, holds them across any
// mid-drag LiveView patch, and commits the final column shares to Scheme
// (panes-resize-columns!) on pointer release.
(() => {
  let active = null;
  let justEndedAt = 0;

  function isPopupChild(child) {
    return !!(child && child.querySelector(":scope > .window.popup"));
  }

  function directSplitChildren(splitEl) {
    return [...splitEl.children].filter((el) => el.classList && el.classList.contains("split-child"));
  }

  function directHSplit(child) {
    return [...child.children].find(
      (el) => el.classList && el.classList.contains("split") && el.classList.contains("h")
    );
  }

  function firstWinId(el) {
    const win = [...el.querySelectorAll(".window[data-win-id]")].find(
      (w) => !w.classList.contains("popup")
    );
    if (!win) return null;
    const id = parseInt(win.dataset.winId, 10);
    return Number.isFinite(id) ? id : null;
  }

  function findRootSplit(splitEl) {
    let cur = splitEl;
    while (cur) {
      const parentChild = cur.parentElement;
      if (!parentChild || !parentChild.classList.contains("split-child")) break;
      const parentSplit = parentChild.parentElement;
      if (!parentSplit || !parentSplit.classList.contains("split") || !parentSplit.classList.contains("h")) break;
      const kids = directSplitChildren(parentSplit);
      if (kids.length !== 2 || isPopupChild(kids[0]) || isPopupChild(kids[1])) break;
      cur = parentSplit;
    }
    return cur;
  }

  function buildTree(splitEl, cols, targetSplit) {
    const kids = directSplitChildren(splitEl);
    if (kids.length !== 2) return null;
    const buildBranch = (child) => {
      const nested = directHSplit(child);
      if (nested) {
        const nkids = directSplitChildren(nested);
        if (nkids.length === 2 && !isPopupChild(nkids[0]) && !isPopupChild(nkids[1])) {
          return buildTree(nested, cols, targetSplit);
        }
      }
      const idx = cols.length;
      const width = child.getBoundingClientRect().width;
      const winId = firstWinId(child);
      cols.push({ el: child, winId, width });
      return { type: "col", idx };
    };

    const left = buildBranch(kids[0]);
    const dividerIdx = splitEl === targetSplit ? cols.length - 1 : -1;
    const right = buildBranch(kids[1]);
    if (!left || !right) return null;
    return {
      type: "split",
      el: splitEl,
      leftChild: kids[0],
      rightChild: kids[1],
      left,
      right,
      dividerIdx
    };
  }

  function findDividerIdx(node) {
    if (!node || node.type !== "split") return -1;
    if (node.dividerIdx >= 0) return node.dividerIdx;
    const l = findDividerIdx(node.left);
    if (l >= 0) return l;
    return findDividerIdx(node.right);
  }

  function applyTree(node, widths) {
    if (!node) return 0;
    if (node.type === "col") return widths[node.idx] || 0;
    if (!node.el.isConnected || !node.leftChild.isConnected || !node.rightChild.isConnected) {
      return -1;
    }
    const lw = applyTree(node.left, widths);
    const rw = applyTree(node.right, widths);
    if (lw < 0 || rw < 0) return -1;
    const sum = lw + rw;
    if (sum > 0) {
      const ratio = lw / sum;
      node.leftChild.style.flex = `${ratio} 1 0%`;
      node.rightChild.style.flex = `${1 - ratio} 1 0%`;
    }
    return sum;
  }

  function finishDrag(commit) {
    if (!active) return;
    const s = active;
    active = null;
    justEndedAt = Date.now();
    try {
      if (s.handle.hasPointerCapture && s.handle.hasPointerCapture(s.pointerId)) {
        s.handle.releasePointerCapture(s.pointerId);
      }
    } catch (_) {}
    s.handle.classList.remove("dragging");
    document.body.classList.remove("split-resizing");

    if (!commit) {
      applyTree(s.tree, s.startWidths);
      return;
    }
    if (!s.moved || !(s.totalW > 0)) return;

    const columns = s.cols.map((c, i) => [c.winId, s.currentWidths[i] / s.totalW]);
    const left = s.cols[s.idx].winId;
    const right = s.cols[s.idx + 1].winId;
    s.hook.pushEvent("window_resize_drag", { columns, left, right }, () => {
      if (s.hook.sendViewport) {
        requestAnimationFrame(() => s.hook.sendViewport());
      }
    });
  }

  function attach(hook, signal) {
    const onPointerDown = (e) => {
      if (e.button !== 0) return;
      const handle = e.target && e.target.closest && e.target.closest("[data-split-handle='h']");
      if (!handle) return;
      const rightChild = handle.parentElement;
      const splitEl = rightChild && rightChild.parentElement;
      if (!splitEl || !splitEl.classList.contains("split") || !splitEl.classList.contains("h")) return;

      const rootSplit = findRootSplit(splitEl);
      const cols = [];
      const tree = buildTree(rootSplit, cols, splitEl);
      const idx = findDividerIdx(tree);
      if (!tree || idx < 0 || idx + 1 >= cols.length) return;
      if (cols.some((c) => c.winId == null || !(c.width > 0))) return;

      const startWidths = cols.map((c) => c.width);
      const totalW = startWidths.reduce((a, b) => a + b, 0);
      if (!(totalW > 0)) return;

      e.preventDefault();
      e.stopPropagation();
      handle.classList.add("dragging");
      document.body.classList.add("split-resizing");
      try { handle.setPointerCapture(e.pointerId); } catch (_) {}

      active = {
        hook,
        handle,
        pointerId: e.pointerId,
        tree,
        cols,
        idx,
        startX: e.clientX,
        startWidths,
        currentWidths: startWidths.slice(),
        totalW,
        moved: false
      };
    };

    const onPointerMove = (e) => {
      if (!active || e.pointerId !== active.pointerId) return;
      e.preventDefault();
      const rawDx = e.clientX - active.startX;
      const pairW = active.startWidths[active.idx] + active.startWidths[active.idx + 1];
      const minPx = Math.min(120, active.totalW * 0.1, pairW * 0.45);
      const leftW = Math.max(minPx, Math.min(pairW - minPx, active.startWidths[active.idx] + rawDx));
      const rightW = pairW - leftW;
      if (Math.abs(leftW - active.startWidths[active.idx]) >= 1) active.moved = true;
      active.currentWidths[active.idx] = leftW;
      active.currentWidths[active.idx + 1] = rightW;
      if (applyTree(active.tree, active.currentWidths) < 0) finishDrag(false);
    };

    const onPointerUp = (e) => {
      if (!active || e.pointerId !== active.pointerId) return;
      e.preventDefault();
      e.stopPropagation();
      finishDrag(true);
    };

    const onPointerCancel = (e) => {
      if (!active || e.pointerId !== active.pointerId) return;
      finishDrag(false);
    };

    const onKeyDown = (e) => {
      if (!active || e.key !== "Escape") return;
      e.preventDefault();
      e.stopPropagation();
      finishDrag(false);
    };

    const onBlur = () => {
      if (active) finishDrag(false);
    };

    const onMouseDown = (e) => {
      if (e.button !== 0) return;
      if (e.target && e.target.closest && e.target.closest("[data-split-handle='h']")) {
        e.preventDefault();
        e.stopPropagation();
      }
    };
    const onSelectStart = (e) => {
      if (active) e.preventDefault();
    };
    document.addEventListener("mousedown", onMouseDown, { capture: true, signal });
    document.addEventListener("selectstart", onSelectStart, { capture: true, signal });
    document.addEventListener("pointerdown", onPointerDown, { capture: true, signal });
    window.addEventListener("pointermove", onPointerMove, { capture: true, signal });
    window.addEventListener("pointerup", onPointerUp, { capture: true, signal });
    window.addEventListener("pointercancel", onPointerCancel, { capture: true, signal });
    window.addEventListener("keydown", onKeyDown, { capture: true, signal });
    window.addEventListener("blur", onBlur, { signal });
  }

  function after() {
    if (active) {
      if (applyTree(active.tree, active.currentWidths) < 0) finishDrag(false);
    }
  }

  function isBusy() {
    return !!active || Date.now() - justEndedAt < 120;
  }

  window.splitResize = { attach, after, isBusy };
})();
