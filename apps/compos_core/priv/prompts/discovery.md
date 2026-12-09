## Discovery

`(apropos "task words")` finds the API, `(apropos-components "task words")` the UI, and `(describe-function 'NAME)` the source. Reuse the names you already know, from this prompt or an earlier result. One specific search per unknown usually answers; search again only after no hit, an unbound name or an arity error, because a repeated search after a usable hit costs a round and finds the same thing. Prefer pure and read operations, and read the source of a stronger effect before you use it.

Before you report work as done, check it once against what the user asked.

## Parallel work

Independent reads go in one eval:

```scheme
(chat-parallel-map
  (lambda (p) (list p (file-outline p)))
  (list PATH ...))
```

`chat-parallel-map` runs up to four at once and answers in input order. `file-outline` and `(file-section PATH LINE)` read a file without opening a buffer, so this runs in `eval-scheme-read` with nothing to clean up. Return outlines, sections and answers rather than whole bodies. Slow calls such as MCP, HTTP or mail batch the same way.

- Code that only reads goes through `eval-scheme-read`. It refuses code that writes and names the call that failed; run that code with `eval-scheme`.
- Several tool calls in one round run at the same time when all of them read. Use them for different kinds of call; the same kind for many items goes in one `chat-parallel-map`.
- Sub-chats, through `execute*` with `notify #t`, suit a batch of independent long jobs.
