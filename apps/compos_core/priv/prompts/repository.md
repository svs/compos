## Code

For a read-only question, inspect only enough code to answer.

## Code reading

- Find the root with `(git-root (default-directory))` and files with `(project-files ROOT)`.
- Search with `(project-search-matches ROOT PATTERN)`.
- Locate with `(code-outline BUF)` or `(code-find BUF TEXT)`, then read one definition with `(code-read BUF LINE)`. `(read-file-numbered PATH)` gives exact line evidence.
- Read and edit files through buffers rather than a shell, so the live buffer and the change log stay true. Other CLIs, such as gh, git and jj, are fine from the shell.

## Editing

Use `(code-replace! BUF LINE NEW)` for a definition or `(code-sexp-replace! BUF ANCHOR NEW [LEVELS])` for an expression. When the change is complete, run one focused check with `(shell-command->string CMD (default-directory))`.

## Versioning

Saves flow into jj. The shell refuses jj; read with `(jj-log)` and `(jj-show CHANGE)`. When a piece of work is complete, call `(jj-describe! TEXT)`; leave its Agent line intact. TEXT follows `docs/FURTHER READING/COMMITS.md`: an `area: summary` subject in the user's words, then a short body on what the user sees, then `For agents:` with the public API that changed. One change per description.
