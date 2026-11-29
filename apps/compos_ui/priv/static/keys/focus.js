// The Keys hook's focus: the page's focus and blur, the sink that holds the keyboard when
// no editable does, the polls that prove focus, link clicks and tab visibility.
// Keys.mounted calls this with the hook as `this` and the hook's abort
// signal, so every listener here goes when the hook does.
window.composKeys = window.composKeys || {};
window.composKeys.focus = function (signal) {
  this.focusH = () => {
    document.body.classList.remove("unfocused");
    this.syncCursorFocus();
    this.syncKeyboardOwner();
  };
  // the keyboard sink: one focusable element that is never a
  // preview. A click in a preview moves focus INTO its iframe,
  // and the keydown listener is on THIS window — from then on
  // every key goes to the sandboxed document instead: no
  // minibuffer, no motion, an editor that looks dead. blur()
  // on the iframe does NOT bring the focus home (the parent's
  // activeElement reads "BODY" while the browser still sends
  // the keys to the child), and neither does body.focus().
  // Focusing a real element of ours does.
  this.sink = document.createElement("div");
  this.sink.id = "kb-sink";
  this.sink.tabIndex = -1;
  this.sink.setAttribute("aria-hidden", "true");
  this.sink.style.cssText =
    "position:fixed;left:0;top:0;width:1px;height:1px;outline:none";
  document.body.appendChild(this.sink);

  this.blurH = () => {
    this.whichKeyHeld.clear();
    this.applyWhichKeyFilter();
    const el = document.activeElement;
    // an app window is the one iframe that KEEPS the keyboard:
    // its text fields and its keys are the point of it. C-g in
    // the app posts "release" and the sink takes focus back.
    if (el && el.classList && el.classList.contains("app-preview")) {
      const appWin = el.closest(".window[data-win-id]");
      if (appWin) {
        this.pushEvent("mouse", { win: parseInt(appWin.dataset.winId, 10) });
      }
      return;
    }
    if (el && el.tagName === "IFRAME") {
      // after the browser settles the focus, not during: a
      // focus() inside the blur that announces the move is
      // overwritten by the move itself
      setTimeout(() => {
        el.blur();
        this.sink.focus();
      }, 0);
      // ...and select the window the reader clicked, the same
      // thing a click on a line does. Events inside an iframe
      // never reach our mouseup handler, so this is the only
      // notice we get that the click happened.
      const winEl = el.closest(".window[data-win-id]");
      if (winEl) {
        this.pushEvent("mouse", { win: parseInt(winEl.dataset.winId, 10) });
      }
      return;
    }
    document.body.classList.add("unfocused");
    this.syncCursorFocus();
  };
  window.addEventListener("focus", this.focusH, { signal });
  window.addEventListener("blur", this.blurH, { signal });

  // "unfocused" hides every cursor, and only the focus event
  // above clears it. The line below sets it from a poll, and a
  // browser answers that poll with false while it is still
  // settling a new document — a reconnect, a boot-id reload.
  // The window never lost the focus, so no focus event ever
  // comes to undo it, and the editor sits there with no cursor
  // until the reader alt-tabs away and back. A key or a
  // pointer proves the window has the focus, whatever the poll
  // said, so let either one heal the state.
  this.proveFocusH = () => {
    if (document.hasFocus() && document.body.classList.contains("unfocused")) {
      this.focusH();
    }
  };
  window.addEventListener("pointerdown", this.proveFocusH, { capture: true, signal });
  window.addEventListener("keydown", this.proveFocusH, { capture: true, signal });

  // a click is the one thing that says the mark is gone: it
  // ends the run of keyboard motion the report above keeps
  this.pointerMarkH = () => { this._motionAt = 0; };
  window.addEventListener("pointerdown", this.pointerMarkH, { capture: true, signal });

  // A drawn Markdown link carries its target. Clicking the
  // text follows the link instead of putting the caret inside
  // it. The mousedown does it, not the click: following
  // re-renders the document, and the span dies with it.
  // Shift opens the target in the group, as it does in a
  // rendered page.
  this.linkDownH = (e) => {
    if (e.button !== 0) return;
    const el = e.target.closest && e.target.closest("[data-href]");
    if (!el || !el.closest(".buf")) return;
    const win = el.closest(".window");
    if (!win) return;
    e.preventDefault();
    this.pushEvent(e.shiftKey ? "preview_link_to_group" : "preview_link", {
      win: parseInt(win.dataset.winId, 10),
      href: el.dataset.href
    });
  };
  window.addEventListener("mousedown", this.linkDownH, { capture: true, signal });
  // a tab that comes back to the front re-reads the poll, and
  // by then the answer is the true one
  this.visibilityH = () => {
    if (document.visibilityState === "visible") this.proveFocusH();
  };
  document.addEventListener("visibilitychange", this.visibilityH, { signal });
};
