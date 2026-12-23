# Kernel - the small program inside compos

Status: draft proposal, 2026-12-23. Nothing here is started. The counts are raw lines from the tree at `e0911db`, without tests. The budgets are estimates, not measurements.

## The claim

compos is a small program with many programs on top of it. Today no edge separates the two. This page names the small program, gives it a line budget, and lists what moves out.

This page extends two documents. [SIMPLIFY-AUDIT](../SIMPLIFY-AUDIT.md) lists the duplicate code and gives a target shape. [PACKAGES](PACKAGES.md) sorts the Scheme packages into tiers. Neither one gives Elixir code a way to leave the core, and neither one has a test that holds the edge. This page adds both.

The kernel is smaller than the Core tier of PACKAGES. The Core tier is the editor that every user gets, with panes, groups, lists and the package manager. The kernel is what that tier stands on.

## The test

The kernel boots with a manifest that names no package. In that state a person or a script can do these eight things:

1. Open a file, edit it, undo the edit, and save it.
2. Run a command by its name.
3. Bind a key to a command and press that key.
4. Define a mode with a hook, and put a buffer in it.
5. Evaluate Scheme over the socket.
6. See the buffer in a browser, and see an edit from the socket appear there.
7. Start an external process and read its output in a buffer.
8. Restart the daemon and find the same buffer, text and point.

Code that none of the eight needs does not belong in the kernel.

The mechanism for this test exists. The `:boot_manifest` setting replaces `init.scm`, and `load_order_test.exs` already boots with `(require 'core)` alone. That test proves only that the files load. It does not prove that the editor works.

## The five ideas

| Idea | What it is | Primitives it owns |
| --- | --- | --- |
| Buffer | One process that holds text, point, locals, ranges, undo, and the source of each edit | create, read, insert, delete, locals, ranges, save |
| Eval | Scheme on lanes over one live world, plus tasks | eval, load, lane, task, reload |
| Dispatch | A key becomes a command, and a command runs with its hooks | key lookup, command table, hooks, modes |
| View | A payload of the visible rows for each frame, and a client that draws it | frames, window tree, faces, the payload |
| Port | One named connection to anything outside the daemon | open, send, close, on-event |

Four rules keep the ideas separate:

- A buffer does not know what a mode, a chat or a window is.
- A port carries frames and holds no protocol.
- The view draws rows and blocks. It has no case for one kind of buffer.
- The kernel calls no package name. A package adds a hook, and the kernel runs it.

The kernel keeps the lanes and the browser client. Both are rulings, and this page does not reopen them.

## The budget

| Part | Now | Budget | Files counted today |
| --- | --- | --- | --- |
| Buffer | 7,000 | 3,000 | `buffer*`, `rope*`, `itree`, `text_props` |
| Eval | 13,000 | 6,000 | `compos_scheme`, `session`, `scheme_api`, `scheme_*`, `lane`, `roots`, `hotload` |
| Dispatch | 200 | 500 | `key_dispatch`, `input` |
| View | 12,500 | 5,000 | `editor`, `display`, `frame`, `window_spec`, `jit_lock`, `desktop`, `compos_ui` without `homepage_live` |
| Port | 2,900 | 2,000 | `endpoint`, `terminal*`, `web_server*`, `conn*`, `json_rpc`, `remote`, `compos_rpc` |
| Support | 4,500 | 1,500 | the rest: `telemetry`, `events`, `reactor`, `watch`, `daemon`, `application` and others |
| Kernel Scheme | 10,000 | 4,000 | `editor.scm`, `minibuffer.scm`, `core.scm` |
| **Total** | **50,100** | **22,000** | |

The 4,000 lines for kernel Scheme come from the audit. The interpreter alone is 4,200 lines, so Eval cannot go far below 6,000. The table does not count the client JavaScript (6,400 lines in `priv/static`), the Rust NIFs, or `themes.scm`, which is mostly data.

Dispatch grows because the audit moves the keymap lookup out of `editor.ex`.

## What leaves

These Elixir modules hold about 18,400 lines, and none of the eight tests needs them. The code does not disappear. It becomes extensions.

| Extension | Lines | Modules |
| --- | --- | --- |
| agent | 5,100 | `agent`, `agent/` |
| llm | 2,300 | `llm*`, `model_catalog`, `embedding_index` |
| markdown | 1,800 | `markdown`, `markdown/` |
| rex | 1,400 | `rex`, `rex/` |
| mcp | 1,200 | `mcp`, `mcp/`, `mcp_shim` |
| observe | 1,300 | `sys_mon`, `profiler` |
| data | 1,200 | `db`, `db/`, `meta_db` |
| events and clock | 1,500 | `event_listener*`, `workflow*`, `cron` |
| browser | 800 | `browser`, `browser/`, `chrome_extension` |
| small ones | 1,800 | `smtp_server*`, `git`, `tree_sitter`, `ts`, `candidates`, `peer` |

`homepage_live.ex` (1,000 lines) leaves too. The audit already says so.

## The missing mechanism: an extension door

A Scheme package can leave the core today. An Elixir module cannot, because three files name each one by hand:

- `scheme_api.ex` merges the primitive maps. It names 16 of the modules that leave.
- `session.ex` holds connector code and more primitives. It names 19.
- `application.ex` lists the supervised children. It names 8.

Three smaller calls also need a turn: `editor.ex` calls `Candidates`, `scheme_task.ex` calls `EventListeners`, and `buffer/syntax.ex` calls `TS`.

One small behaviour replaces those lists:

```elixir
defmodule Compos.Core.Extension do
  @callback primitives() :: %{{name :: String.t(), doc :: String.t()} => fun()}
  @callback children() :: [Supervisor.child_spec()]
end
```

The boot reads the list of extensions from config. It starts the children of each one under a supervisor for that extension, and it registers the primitives of each one. A crash in one extension then stays in that extension.

`scheme_api.ex` already builds `entries/0` from separate maps, so the primitives half is a small change. The first version compiles every extension into the release and only chooses which ones start. It does not load Elixir code from outside the release. That is a separate decision.

An extension is still mechanism only. Its policy stays in a Scheme package. That package checks that its primitives exist and says which extension is missing.

## The arrows to turn around

The kernel Scheme calls functions that packages define. A static scan finds about 79 such names in `editor.scm`, from 20 package files, and 15 more in `minibuffer.scm`. The audit counted 129 in September. The scan reads call positions only, so a few matches can be false.

| Package | What the kernel asks it | The turn |
| --- | --- | --- |
| `groups` | the group of a buffer, its label, a move between groups | hooks on buffer create, show and kill |
| `window` | the previous buffers, floats, frame locals | frame locals move into the kernel; floats go behind one `display-buffer` function |
| `visual-line` | motion by screen row | motion reads one function from the mode |
| `tramp` | is this path remote, visit it | a file handler table, as in Emacs |
| `dired` | the default directory, open a directory | `default-directory` moves into the kernel; the rest uses the handler table |
| `modeline`, `sidebar`, `popper` | redraw or close a panel | the command hooks and the buffer hooks |
| `chat-mode`, `tools`, `agent-permissions` | chat facts and permission checks | hooks that the chat package adds |

## Order of work

Each step lands alone, and the editor works after each one.

1. **Write the test.** Boot with `(require 'core)` alone and check the eight things. Mark each failure as known. This gives the real list of missing edges, and it changes no product code.
2. **Hold the line.** A test counts the kernel lines and the arrows, and fails when either number grows. The limit starts at the count of that day. Each later step lowers it.
3. **Turn the arrows around.** Work through the table above, one package for each change.
4. **Build the extension door.** Prove it with `smtp_server`. It is small, and it has its own supervisor and its own primitives file.
5. **Move the rest out**, small ones first and `agent` last.
6. **Make the payload plain.** The view sends rows, blocks and faces as data, with no LiveView type in it. The desktop client and the phone client read the same payload.
7. **Shrink what is left.** The audit already lists this work for `session.ex`, `editor.ex` and `editor.scm`.

Stop after step 2 if the failures show that the edge is in the wrong place. By then we have added two tests and changed no behaviour.

## What this does not do

- It does not change what a user gets. The stock boot still loads the same packages and starts every extension.
- It does not make the whole repository small. It makes the part that a person must understand small.
- It does not make the editor faster by itself.
- It does not change the runtime or the Scheme dialect.

## Questions for the owner

1. **Is the minibuffer in the kernel?** This draft says yes. Without it, a person can run a command by name only over the socket.
2. **How many window ideas are there?** This draft keeps frames and one window tree in the kernel. Panes, groups and the switcher stay above it in the Core tier.
3. **Is Markdown an extension?** This draft says yes. The view then draws plain text and blocks until the extension starts.
4. **Is syntax an extension?** `buffer/syntax.ex` calls `TS` today. This draft makes tree-sitter an extension that sends faces to the buffer. A bare kernel then has no colours in code.
5. **Is 22,000 lines the right budget?** A lower number means a smaller interpreter or a simpler buffer, not only fewer features.
