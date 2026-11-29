// The Keys hook's errors: every client JS failure goes to *Messages*.
// Keys.mounted calls this with the hook as `this` and the hook's abort
// signal, so every listener here goes when the hook does.
window.composKeys = window.composKeys || {};
window.composKeys.errors = function (signal) {
  // Any client's JS failure lands in *Messages*: a webview
  // has no extension and often no open inspector, and an
  // unreported error reads as "the editor ignored me".
  this.clientErrorsConnected = true;
  this.jsErrH = (e) => {
    if (!this.clientErrorsConnected) return;
    const m = e.message || (e.reason && (e.reason.stack || e.reason.message)) || "unknown";
    const at = e.filename ? ` @${e.filename}:${e.lineno}` : "";
    // Reporting must never produce another unhandled error,
    // including a disconnect racing with this event.
    try {
      Promise.resolve(this.pushEvent("client_error", { m: `${m}${at}`.slice(0, 500) })).catch(() => {});
    } catch (_) {}

  };
  window.addEventListener("error", this.jsErrH, { signal });
  window.addEventListener("unhandledrejection", this.jsErrH, { signal });
};
