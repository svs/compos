// Ghostty's terminal engine in the browser: ghostty-web, the same
// parser a Rex server runs for its blocks, compiled to WASM (the WASM is
// inside the module). It loads on its own; the Terminal hook builds a
// Ghostty terminal for a buffer that asks for one once `loaded` settles,
// and keeps xterm.js when it does not load.
(() => {
  // pinned: 0.4.0, sha256 078b3fe3...5e72 of dist/ghostty-web.js
  const url = "https://cdn.jsdelivr.net/npm/ghostty-web@0.4.0/dist/ghostty-web.js";
  const G = { ready: false };
  G.loaded = import(url).then(async (m) => {
    await m.init();
    G.Terminal = m.Terminal;
    G.FitAddon = m.FitAddon;
    G.ready = true;
    return G;
  });
  G.loaded.catch((e) => console.warn("ghostty-web did not load; terminals stay on xterm.js", e));
  window.GhosttyWeb = G;
})();
