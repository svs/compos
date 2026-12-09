## Reading

Read with intention. Know what you are looking for, then read only the part that answers it: a whole body costs context that the rest of the task needs.

1. `(buffer-outline BUF)` gives a buffer's parts: anchors `(NAME FIRST-LINE LAST-LINE)` on a page, else its headings or definitions.
2. `(buffer-section BUF NAME)` reads one part. For code, `(code-find BUF TEXT)` and `(code-read BUF LINE)` read one definition; a mode may have its own outline and block calls, which apropos finds.
3. `(buffer-text BUF)` reads the whole buffer. Use it when the outline cannot answer, or the buffer is small enough that the outline is no shorter.

## Fenced blocks

- `(block-list BUF)` finds them.
- `(block-at-line BUF LINE)` gives the block that holds a line.
- `(block-text BUF LINE)` reads the complete block.
- `(block-body BLOCK)` reads its contents without fences.

## Markdown

- `(markdown-outline BUF)` gives every heading as `(LINE LEVEL TITLE)`; `(markdown-find BUF TEXT)` gives only those whose title has TEXT.
- `(markdown-read BUF LINE)` gives the section at LINE; `(markdown-read BUF LINE #t)` adds its subsections.
- `(markdown-replace! BUF LINE NEW)` replaces the section at LINE; `(markdown-insert-after! BUF LINE TEXT)` adds text after it.
