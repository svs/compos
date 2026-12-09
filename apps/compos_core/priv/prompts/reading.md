## Reading

Read by structure: an outline and the one part you need cost far less context than a whole body. `(buffer-outline BUF)` gives a buffer's parts, as anchors `(NAME FIRST-LINE LAST-LINE)` on a page, else its headings or definitions, and `(buffer-section BUF NAME)` reads one. A mode may have its own outline and block calls; apropos finds them.

## Fenced blocks

- `(block-list BUF)` finds them.
- `(block-at-line BUF LINE)` gives the block that holds a line.
- `(block-text BUF LINE)` reads the complete block.
- `(block-body BLOCK)` reads its contents without fences.

## Markdown

- `(markdown-outline BUF)` gives every heading as `(LINE LEVEL TITLE)`; `(markdown-find BUF TEXT)` gives only those whose title has TEXT.
- `(markdown-read BUF LINE)` gives the section at LINE; `(markdown-read BUF LINE #t)` adds its subsections.
- `(markdown-replace! BUF LINE NEW)` replaces the section at LINE; `(markdown-insert-after! BUF LINE TEXT)` adds text after it.
