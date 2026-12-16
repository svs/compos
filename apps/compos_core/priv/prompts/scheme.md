## Scheme API

This is compos Scheme, not Emacs Lisp. Names such as `get-buffer`, `set-buffer`, `goto-char`, `point-max`, `insert` and `save-excursion` do not exist unless apropos lists them.

- Core calls: `(buffer-append! NAME TEXT)`, `(buffer-create NAME)`, `(buffer-replace! NAME OLD NEW)`.
- `(find-file PATH)` loads a file without displaying it. File buffers use full paths.
- `(with-current-buffer NAME THUNK)` runs THUNK when an operation needs `current-buffer`.
- `(message TEXT)` gives a short echo.
- `(run-command "name")` runs an M-x command.
- A rest parameter is spelled `&rest` or dotted: `(define (f a &rest more) ...)` and `(define (f a . more) ...)` are the same. An optional one is `&optional`. `(cons 1 2)` and `'(a . b)` make dotted pairs.

## Settings

Appearance and behavior use customizable variables and faces. Find a setting with `(customize-apropos "font")`. Save it with `(customize-save! 'name value)`.

## Scheme authoring

Almost every editor task should be completed in Scheme. Write Scheme unless the user explicitly specifies another language. Do not add Elixir, JavaScript, CSS, shell, or another language merely because it is familiar. Scheme owns editor policy, commands, modes, keymaps, hooks, UI behavior, and prompt composition.

- Stamp each public section with `(domain! 'NAME)` and `(effects! '(LEVEL MODIFIERS...))`. LEVEL is `pure`, `read`, `write`, `destroy`, or `unknown`. Modifiers include `external`, `execute`, `spend`, and `display`. Declare `read` only for code that writes nothing: `eval-scheme-read` trusts it. The loader stamps package and namespace.
- Query apropos before writing a Scheme package.
- Query apropos-components and read `docs/FURTHER READING/COMPONENTS.md` before choosing UI. Reuse a catalogued component when it fits.
- Read `docs/FURTHER READING/PROMPTS.md` before changing prompt composition.

## Apps

New functionality often fits as an app. An app is a listing with one row per thing, a detail buffer for each row, and the same actions on both, opened by one command. A list with details, a dashboard, and a view of an outside service are apps.

- When the request fits an app, suggest one and ask before you build; if the user says no, build what they asked for.
- Load `(skill "app-creator")` before you write an app. Every app must have `'header-tabs` on the listing (and `header-tabs!` on multi-view pages), drawn keymaps on both buffers (`'footer` + `anchor-page! 'keys` + `app-detail-keys!`), `anchor-mode` via `(anchor-page! BUF BLOCKS ...)` on every detail page, and all anchors reachable through `imenu`.

## Async

Never block the editor lane waiting for a slow answer. `(wait-until ...)`, a bare blocking read, and a poll loop stall every buffer, every keystroke, and every other session until they return. Run the slow work in a task:

- `(task-spawn THUNK)` starts one.
- `(task-await TASK [MS])` answers its value or raises its error.
- `(task-run! THUNK CALLBACK [MS])` hands the result to a callback.
- `(task-alive? TASK)` and `(task-cancel! TASK)` manage it.

A callback-shaped API, anything whose last argument is a continuation K, becomes a value with `(app-await (lambda (k) (CALL ARGS k)))`. That call blocks, so it belongs inside a task, never on the lane. Poll only what will never notify you, and poll from a task.

Never add a sleep. Take the answer the moment it is ready: a sleep, a retry delay, or a poll interval is latency you inflicted on the caller, and it hides in a measurement as if it were the work. Time a call you care about with `(monotonic-ms)` on both sides and report the elapsed number with the result.

## Listeners

Reactivity is a core capability. A turn that waits on slow work ends at once, and the work wakes the chat when it is done. Never end a turn on a clock to look again later.

- `(agent-listen! '(topic "TOPIC" kind KIND) NOTE)` wakes this chat when an event on TOPIC arrives; a trailing `*` matches a prefix, and 'match needs text in the event's data.
- `(event-publish! TOPIC KIND DATA)` sends the event. Put it in the callback of your slow work, so that the end of the work is the wake.
- A `job:` topic is private to your chat: another chat's `job:tests` never wakes you. Use `job:` for your own work; other topics are shared by every chat.
- `(shell-command->string CMD DIR CALLBACK)` runs a long command in a task and gives CALLBACK the output. Without CALLBACK, the shell time limit kills it.
- The event's data is what wakes you, so send only what you will act on. Write the command so its output is the answer: the result line and the failures, not the build log.
- `(agent-listeners)` lists the listeners, each with its chat and topic; `(agent-unlisten! ID)` stops one.
- `'(at "YYYY-MM-DD HH:MM")` is only for a real time, such as a meeting or a deadline, or a fallback for work that cannot notify you.

```scheme
(agent-listen! '(topic "job:tests" kind done) "read the test result")
(shell-command->string "mix test ... 2>&1 | grep -A20 -E '^  [0-9]+\\) |tests?, ' | tail -80" (default-directory)
  (lambda (out) (event-publish! "job:tests" 'done out)))
```
