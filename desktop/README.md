# compos desktop shell

A thin [Tauri](https://tauri.app) client over the editor daemon. The daemon
owns all state and serves any client (this shell, browser tabs, the RPC
socket); the shell just ensures a daemon is running and opens a webview on
`http://127.0.0.1:4004`. Closing the window leaves the daemon — and your
buffers — running.

## Run

From the repository root:

```sh
./compos           # build the shell if needed, start the daemon, open compos
./compos --dev     # target the dev daemon (port 4104, home ~/.compos-dev)
./compos daemon    # run the checkout daemon in the foreground
```

On macOS via Homebrew (`brew install svs/compos/compos`), `compos` is this
shell binary and starts the packaged `libexec/compos-daemon` binary through
your login shell when no daemon listens on `COMPOS_URL`. Run `compos daemon`
to start only the daemon in the foreground.

- `COMPOS_URL` -- daemon to connect to (default `http://localhost:4004`, or
  `http://localhost:<COMPOS_PORT>` when `COMPOS_PORT` is set). A daemon is
  auto-spawned only for loopback hosts; point this at a remote compos and the
  shell is a pure client.
- `COMPOS_DIR` -- checkout to start the daemon from (default: this repo,
  resolved at compile time when no packaged `compos-daemon` is beside the
  executable).
- `COMPOS_SPAWN` -- custom shell command to start the daemon.

The webview is a plain client: keybindings, rendering, and reload-on-boot-id
behavior match a browser tab.
