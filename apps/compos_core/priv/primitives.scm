;;; primitives.scm --- catalog docs and effects stamps for Elixir primitives.
;;;
;;; Scheme functions declare docs, domains, and effects inline via defun.
;;; Elixir primitives have no Scheme body, so their public docs and effects
;;; live here in one declarative table under package editor and namespace core.

(package! 'editor 'core)

(define (defprimitives! domain effects entries)
  "Register Elixir primitives under DOMAIN and EFFECTS. Each entry is a symbol
   (taking its doc from primitive-doc) or (SYMBOL DOC) for a curated doc."
  (domain! domain)
  (effects! effects)
  (for-each
    (lambda (item)
      (cond ((symbol? item)
             (let ((doc (and (boundp item) (primitive-doc (symbol->string item)))))
               (when doc (public! item doc domain))))
            ((and (pair? item) (symbol? (car item)) (string? (cadr item)))
             (public! (car item) (cadr item) domain))))
    entries))

;; Fallback when a daemon runs without the buffer-id primitive.
(unless (boundp 'buffer-id)
  (define (buffer-id buf)
    (let ((rows (and (string? buf)
                     (cadr (buffer-rows (list 'names (list buf) 'hidden #t 'context-only #t 'fields '(id)))))))
      (and (pair? rows) (cadr (car rows))))))

(defprimitives! 'system '(write external execute)
  '(
    peer-eval remote-sh mcp-connect!))

(defprimitives! 'system '(write execute)
  '(
    (eval "(eval FORM) — evaluate the datum FORM at the top level; return its value. FORM can do anything.")
    eval-string eval-buffer eval-region builtin-load reload-files!
    key-run-command dispatch-keys %shell-command->string-builtin
    exec-path-from-shell! exec-path-add! start-process! local-start-process!
    start-terminal! local-start-terminal! process-restart! git-stage-file
    git-stage-patch daemon-restart! daemon-provision-workspace!
    event-listener-watch!))

(defprimitives! 'chat '(write)
  '(
    (set-llm-model! "(set-llm-model! ID) — a \"provider:model\" prefix routes to that provider; a bare id is Anthropic")
    (watch-path! "(watch-path! DIR ['deep]) -> the watched root; refcounted, so two watchers of one directory share one subscription. A plain watch sees the direct children of DIR; 'deep sees the whole tree, for a repository")
    (unwatch-path! "(unwatch-path! DIR ['deep]) — drop one reference, 'deep for a deep one; the subscription stops at zero")
    (fold-set! "(fold-set! BUF TAG RANGES) — replace TAG's hidden byte ranges, a list of (START END)")
    (fold-clear! "(fold-clear! BUF [TAG]) — drop TAG's folds; no TAG, or 'all, drops every owner's")
    agent-append! agent-context-fn! agent-dequeue! agent-on-event!
    agent-on-turn-end! agent-permission-deadline! agent-permission-fn!
    agent-permission-respond! agent-question-respond! agent-record-fn!
    agent-set-mode! agent-set-model! llm-session-context-fn!
    llm-session-dequeue! llm-session-on-event! llm-session-permission-fn!
    llm-session-promote! llm-session-record-fn! llm-session-set-effort!
    llm-session-set-mode! llm-session-set-model!))

(defprimitives! 'llm '(write external spend)
  '(
    embedding-sync! embedding-warm! llm-session-send! agent-prompt!
    agent-steer! agent-start! llm-session-open!))

(defprimitives! 'system '(write external)
  '(
    clipboard-put! raw-http-request remote-write mcp-tool-call mcp-disconnect!
    llm-catalog-install! llm-session-cancel! llm-session-close!))

(defprimitives! 'web '(write external display)
  '(
    navigate-url! browser-call browser-call-sync))

(defprimitives! 'windows '(destroy display)
  '(
    raw-delete-frame!))

(defprimitives! 'windows '(write display)
  '(
    (select-window! "(select-window! ID)")
    (other-window! "Select the next window")
    (with-frame-windows "(with-frame-windows THUNK) — run THUNK on the frame's real windows: current-buffer and switch-to-buffer! act on them")
    (window-set-buffer! "(window-set-buffer! WIN BUF) — show BUF in window WIN without selecting it")
    split-window! delete-window-id! make-frame! select-frame! split-root!
    window-arrange! raw-select-window! raw-window-set-buffer!
    raw-window-switch-buffer! window-switch-buffer! scroll-window! recenter!
    redraw! builtin-split-window! builtin-delete-window-id! window-set-point!
    client-select! client-slide! transient-show! completion-show!
    completion-dismiss! minibuffer-input! minibuffer-rail! minibuffer-style!
    minibuffer-anchor! minibuffer-tabs! set-modeline-extra! frame-chrome-set!
    set-frame-group-label! set-frame-group-style! buffer-windows-follow-point!
    agent-ask-permission!))

(defprimitives! 'files '(destroy)
  '(
    delete-file! local-delete-file! trash-file! local-trash-file!
    buffer-kill-raw! buffer-provenance-discard! buffer-store-sweep-graveyard!
    buffer-store-sweep-redundant-history! embedding-cache-clear!
    messages-clear! telemetry-clear! process-kill! agent-kill!))

(defprimitives! 'files '(write)
  '(
    (compos-cache-dir-set! "(compos-cache-dir-set! DIR) — keep every cache in DIR from now on, Scheme and Elixir alike; #f goes back to the default")
    (with-current-buffer "(with-current-buffer BUF THUNK) — run THUNK with BUF current without displaying it or changing any window")
    load copy-file! local-copy-file! make-directory! local-make-directory!
    make-symlink! local-make-symlink! rename-file! local-rename-file!
    set-file-mode! local-set-file-mode! touch-file! local-touch-file!
    raw-write-file! raw-append-file! raw-write-private-file!))

(defprimitives! 'endpoints '(write external execute)
  '(
    endpoint-ask endpoint-send! endpoint-start! endpoint-stop!))

(defprimitives! 'buffers '(write external)
  '(
    smtp-server-start! smtp-server-stop! smtp-send-raw!))

(defprimitives! 'web-servers '(write external)
  '(
    web-server-start! web-server-stop!))

(defprimitives! 'buffers '(write execute)
  '(
    with-call-gate release-install-binary!))

(defprimitives! 'buffers '(write)
  '(
    (buffer-sleep! "(buffer-sleep! NAME) — checkpoint NAME and stop its process; the buffer stays known. #f when NAME is on screen, busy, or pinned")
    (buffer-append! "(buffer-append! NAME TEXT) — append; the usual way to add text")
    (buffer-insert! "(buffer-insert! NAME BYTE-POS TEXT)")
    (buffer-delete-range! "(buffer-delete-range! NAME BYTE-POS BYTE-LEN)")
    (buffer-provenance-start! "(buffer-provenance-start! NAME [ACTOR REASON POLICY]) -> start or resume recording")
    (buffer-provenance-stop! "(buffer-provenance-stop! NAME [ACTOR REASON POLICY]) -> stop without deleting history")
    (buffer-provenance-checkpoint! "(buffer-provenance-checkpoint! NAME) -> close the current changeset")
    (with-edit-author "(with-edit-author AUTHOR THUNK) — attribute THUNK's buffer edits to AUTHOR")
    (buffer-set-local! "(buffer-set-local! NAME KEY VALUE) — locals persist with the desktop")
    (put-text-property! "(put-text-property! BUF START END PROP VALUE) — give the text START..END the property PROP with VALUE; #f removes it")
    (remove-text-properties! "(remove-text-properties! BUF START END PROPS) — take the properties PROPS, a list of names, off START..END")
    (text-property-default-nonsticky! "(text-property-default-nonsticky! PROP ON) — with ON, text typed at the end of a PROP span takes no PROP")
    buffer-bury! buffer-detach! buffer-goto! buffer-insert-at-local!
    buffer-mark-saved! buffer-marker-local! buffer-merge! buffer-rename!
    buffer-replace-range! buffer-set-locals! buffer-set-read-only!
    buffer-set-text! delete-region! exchange-point-and-mark! undo!
    undo-boundary! undo-group! break-undo-chain! raw-buffer-create
    raw-buffer-save! backward-char! backward-word! beginning-of-line!
    end-of-line! forward-char! forward-word! next-line! previous-line!
    process-send! mru-groups mru-list append-file! write-private-file! redo!
    vm-collect! buffer-store-export! buffer-store-adopt!))

(defprimitives! 'buffers '(read)
  '(
    (buffer-list "All buffer names")
    (buffer-list-mru "Buffer names, most recently used first")
    (buffer-exists? "(buffer-exists? NAME) -> bool")
    (buffer-ref "(buffer-ref BUF) — immutable handle for buffer-local reads and writes across renames, or #f if unknown")
    (buffer-ref-name "(buffer-ref-name BUF) — the current name of BUF, a buffer ref or a name; #f for a ref no buffer has")
    (buffer-id "(buffer-id BUF) — the immutable persisted id of BUF, live or dormant, or #f if unknown")
    (buffer-ids->names "(buffer-ids->names IDS) — the name of each buffer id, live or dormant, in order; #f for an unknown id. A rename keeps the id")
    (buffer-known? "(buffer-known? NAME) -> bool: live OR dormant. A list shows dormant buffers, so a verb asks this one")
    (buffer-rows "(buffer-rows [SPEC]) — (TOTAL ROWS): the rows of a buffer listing, live and dormant, from one SQL query on meta.db; SPEC is a plist (names, modes, groups, match, sort, limit, fields, ...)")
    (buffer-text "(buffer-text NAME) -> the buffer's full text")
    (buffer-size "(buffer-size NAME) -> size in bytes")
    (buffer-authors "(buffer-authors NAME) -> (START END AUTHOR) spans: who wrote each byte range")
    (buffer-author-lines "(buffer-author-lines NAME) -> (LINE AUTHOR BYTES) rows: who wrote each line, and how much of it")
    (buffer-edit-log "(buffer-edit-log NAME) -> (VERSION AUTHOR POS INS DEL) records, newest first")
    (buffer-saved-version "(buffer-saved-version NAME) -> the version at the last save; buffer-edit-log records after it are unsaved")
    (buffer-provenance-status "(buffer-provenance-status NAME) -> the durable recording state and accepted head")
    (buffer-history "(buffer-history NAME) -> every change to the buffer, oldest first, with its actor")
    (buffer-path "(buffer-path NAME) -> file path or #f")
    (buffer-modified? "(buffer-modified? NAME) -> unsaved changes?")
    (buffer-local "(buffer-local BUF KEY) -> BUF's own value or #f; the old order of buffer-local-value, which new code uses")
    (buffer-locals "(buffer-locals BUF) -> ((KEY VALUE) ...) for every buffer-local, sorted by name")
    (current-buffer "Name of the buffer point is in")
    (buffer-narrow-range "(buffer-narrow-range BUF) -> active (START END) narrowing, or #f")
    (get-text-property "(get-text-property BUF POS PROP) — the value of PROP at POS, or #f")
    (text-properties-at "(text-properties-at BUF POS) — every property at POS, as (PROP VALUE) pairs")
    (next-single-property-change "(next-single-property-change BUF POS PROP [LIMIT]) — the first position after POS where PROP changes; #f when it does not, LIMIT when not before LIMIT")
    (previous-single-property-change "(previous-single-property-change BUF POS PROP [LIMIT]) — the last position before POS where PROP changes; #f when it does not, LIMIT when not after LIMIT")
    (text-property-any "(text-property-any BUF START END PROP VALUE) — the first position in START..END where PROP is VALUE, or #f")
    (text-property-spans "(text-property-spans BUF PROP) — every span of PROP as (START END VALUE), in order")
    (text-property-default-nonsticky "(text-property-default-nonsticky) — the property names that do not grow over text typed at their end")
    buffer-read-many current-edit-author buffer-anchor buffer-anchor-pos
    buffer-cols buffer-context? buffer-hidden buffer-overlays
    buffer-persistent? buffer-read-only? buffer-updates-since buffer-version
    buffer-version-token buffer-words line-number-at-pos mark region-beginning
    region-end meta-db-annotations meta-db-candidates meta-query process-list
    process-mark process-running? terminal-foreground terminal-status
    terminal-tty undo-exempt? file-glob call-gate-armed? random-bytes seal
    unseal))

(defprimitives! 'writing '(read)
  '(
    count-words))

(defprimitives! 'system '(write)
  '(
    (report-errors "(report-errors WHERE THUNK) — THUNK's value; when it raises, #f, and the error goes to *Messages* and the log under WHERE")
    display newline with-scheme-lock with-window-buffer with-selected-frame
    with-buffer-display-update cron-schedule! cron-unschedule!
    daemon-set-workspace-label! debounce-cancel! define-element!
    desktop-dirty! event-log-append! event-log-forget! event-log-import!
    event-log-position-set! finish-command! fs-on-change! function-interpose!
    jit-lock-enable! job-local-set! listener-restart! message-emit
    meta-db-groups! meta-db-labels! model-rules-install! mru-note-buffer!
    mru-note-group! on-change! remove-on-change! remove-buffer-on-change!
    preview-run-langs! profile-start! profile-cancel! refresh-primitives!
    set-symbol-value! telemetry-reattach! unbind-global! undefine-command
    workflow-define! workflow-emit! workflow-once-record! workflow-pause!
    workflow-resume! workflow-rewind! workflow-step! workflow-stop!
    event-listener-start! event-listener-stop! event-listener-emit!
    event-listener-boot! user-acted! run-on-lane! eval-defer! eval-resolve!
    block-on-click! buffer-meta-handler! browser-serve! undo-exempt!
    window-id-new! window-set-wrap-map!))

(defprimitives! 'llm '(read external spend)
  '(
    llm-tools embedding-search))

(defprimitives! 'files '(read external)
  '(
    raw-find-file remote-read remote-list-dir mcp-await-ready))

(defprimitives! 'chat '(read)
  '(
    (llm-model "Current model id")
    (fold-get "(fold-get BUF [TAG]) -> TAG's hidden ranges; no TAG, or 'all, gives the union")
    agent-info agent-list agent-mark backend-capabilities llm-available-models
    llm-catalog-entries llm-context-limit llm-max-tokens llm-model-reasoning
    llm-price mcp-tool-specs event-log-position event-log-read event-log-seq
    workflow-in-batch? workflow-names workflow-once workflow-status
    event-listener-list event-listener-get event-listener-status
    browser-profiles))

(defprimitives! 'windows '(read)
  '(
    (window-list "((id buffer-name) ...) for every window")
    (frame-cols "(frame-cols) — usable text columns across the selected frame")
    (active-window "Id of the selected window")
    (window-list-all "(window-list-all) — (WIN BUFFER FRAME) rows for every window in every frame")
    frame-clients frame-list frame-of-window selected-frame window-cols
    window-point window-rects window-rows window-wrap-map key-context
    key-routing minibuffer-buffer minibuffer-state))

(defprimitives! 'files '(read)
  '(
    (compos-cache-dir "(compos-cache-dir) — the folder for files compos can make again: $XDG_CACHE_HOME/compos, or ~/.cache/compos; safe to delete")
    (compos-state-dir "(compos-state-dir) — the folder for what compos keeps but never syncs: the desktop, buffer checkpoints, logs, the socket; ~/.local/state/compos, or state/ in a daemon's own home")
    (git-root "(git-root DIR [CB]) -> absolute work-tree root; resolves from a subdirectory")
    (git-status "(git-status DIR [CB]) -> list of (path P orig-path P2|#f index X worktree Y); X/Y are the git status columns, ? is untracked")
    (git-diff "(git-diff DIR [OPTS] [CB]) -> list of (file-a A file-b B binary? BOOL hunks (...)); each hunk is (header H old-start N old-count N new-start N new-count N lines ((ctx|add|del TEXT) ...)). OPTS: (base \"HEAD\" path P staged #t); a #f base diffs the work tree against the index")
    (git-log "(git-log DIR N [CB]) -> last N commits as (sha S short-sha S author A date ISO subject S)")
    (git-show "(git-show DIR REF [CB]) -> the raw text of one commit")
    (watched-paths "The watched roots")
    (priv-path "(priv-path REL) — the absolute path of REL in the compos_core priv directory, symlinks resolved")
    (expand-path "(expand-path PATH) — expand PATH to an absolute path, against the home and working directories.")
    (monotonic-ms "(monotonic-ms) — a monotonic millisecond count, for timing one span")
    (current-time "(current-time) - the current time in Unix seconds")
    (task-await "(task-await TASK [MS]) — wait for a Scheme task and answer its value, or raise its error")
    (task-alive? "(task-alive? TASK) — #t while TASK remains available")
    file-exists? file-size file-realpath autoload-cookies desktop-file-globals
    directory-entries file-directory? file-line-count file-mtime file-stat
    file-writable? list-dir read-file-source local-directory-entries
    local-file-stat local-list-dir git-prefix))

(defprimitives! 'syntax '(read)
  '(
    ts-highlight-string ts-highlight-lines ts-query-ranges ts-children ts-node
    ts-nav ts-query))

(defprimitives! 'system '(read)
  '(
    (current-principal "(current-principal) — who this call acts for: \"user\", \"agent:SLUG\", \"system:SOURCE\" or \"nobody\"; host-held, no Scheme call sets it")
    (room-names "(room-names [SLUG]) — the names agent SLUG's own code has bound in its room; the calling agent's by default")
    (room-guard "(room-guard VALUE WHAT) — VALUE, or an error naming WHAT when VALUE is a function from an agent's room")
    getenv cron-next cron-previous parts->time time->parts cron-running?
    cron-scheduled cron-zone compos-config-dir compos-home compos-project-dir
    compos-socket-path daemon-name daemon-registry-path daemon-source-root
    daemon-workspace-root editor-url system-name system-type ssh-command
    socket-listeners vm-fds vm-ports telemetry-snapshot telemetry-slow-keys
    client-memory-samples primitive-doc primitive-docs symbol-value job-local
    wait-until profile-stop))

(defprimitives! 'data '(pure)
  '(
    (json-parse "(json-parse STR) — JSON to Scheme: objects become plists with symbol keys, null becomes #f; #f on bad input")
    (json-encode "(json-encode V [PRETTY]) — Scheme value to a JSON string: a plist becomes an object; a truthy PRETTY indents")
    (html-escape "(html-escape S) — S with & < > \" and ' as HTML entities")
    re-find re-find* re-match? string-replace regexp-quote alist-delete
    alist-get alist-put plist-put find-plist remove-plists base64-decode
    base64-encode bytes->integer bytes->string integer->bytes common-prefix
    completion-match? content-hash diff-parse diff-word-range format
    format-usd re-groups re-match re-replace re-replace-all string-byte
    string-bytes string-columns string-edit-distance string-pad-left
    string-pad-right string-repeat string-rindex string-valid-utf8? url-decode
    url-encode time+ tool-specs-json file-name-nondirectory))

(defprimitives! 'system '(pure)
  '(
    (plist-get "(plist-get PLIST KEY) — the value after KEY in the flat PLIST; #f when KEY is absent")
    (ignore-errors "(ignore-errors THUNK) — THUNK's value, or #f when it raises")
    (try-call "(try-call THUNK) — (ok VALUE) when THUNK returns, or (error MESSAGE) when it raises")
    (string-byte-length "(string-byte-length S) -- return the length of S in bytes.")
    (list? "(list? X) -- #t when X is a list")
    (last-pair "(last-pair LST) -- return the last pair of the non-empty list LST.")
    (apply "(apply F ARGS) — call F with the elements of the list ARGS as arguments.")
    boundp expt round substring-bytes format-time acos asin atan ceiling cos
    exp floor log modulo quotient remainder sin sqrt tan truncate float
    float-pi float? integer? zero? eqv? error unwind-protect))

(defprimitives! 'buffers '(pure)
  '(
    (last "(last LIST) — the last element of LIST")))

(defprimitives! 'files '(write execute)
  '(
    (task-spawn "(task-spawn THUNK) — run a zero-argument closure concurrently over the shared editor world")
    (task-run! "(task-run! THUNK CALLBACK [MS]) — run THUNK concurrently; later call CALLBACK with OK? and its value or error")
    (task-cancel! "(task-cancel! TASK) — stop a Scheme task")
    (shell-command->string "(shell-command->string CMD [DIR] [CALLBACK]) — run CMD in a shell; stderr merges into the output. With CALLBACK, run in a task and call it with the output")))

(defprimitives! 'files '(pure)
  '(
    (compos-priv-dir "(compos-priv-dir) — the bundled Scheme directory, the compos_core priv dir")))

(defprimitives! 'buffers '(write display)
  '(
    (buffer-narrow! "(buffer-narrow! BUF START END) — narrow visible text to the exclusive byte range without changing buffer access")
    (buffer-widen! "(buffer-widen! BUF) — make the complete buffer visible")
    switch-to-buffer!))

(defprimitives! 'chat '(read external spend)
  '(
    (llm-with-model "(llm-with-model PROMPT MODEL HANDLER) — async completion with an explicit model")))

(defprimitives! 'llm '(read external execute spend)
  '(
    (llm "(llm PROMPT HANDLER) — async completion; HANDLER gets the text")))

(defprimitives! 'commands '(write)
  '(
    (overriding-map! "(overriding-map! KEYMAP [LOCK?] [UNTIL-COMMAND?]) — the frame's overriding keymap; #f clears it")
    (overlay-set! "(overlay-set! NAME TAG ((START END FACE) ...)) — replaces TAG's ranges")
    (overlay-clear! "(overlay-clear! NAME TAG)")
    define-command))

(defprimitives! 'commands '(read)
  '(
    (command-names "All M-x command names")
    (command-doc "(command-doc NAME) -> the command's docstring (\"\" if none)")))

(defprimitives! 'commands '(write execute)
  '(
    (run-command "(run-command NAME) — invoke any M-x command")))

(defprimitives! 'interaction '(write execute)
  '(
    (debounce! "(debounce! KEY MS CALLBACK ARG) — after MS idle, call CALLBACK with ARG; rescheduling KEY cancels the older callback")))

(defprimitives! 'interaction '(write)
  '(
    (message "(message TEXT [LEVEL]) — log TEXT and show it in the echo area")))

(defprimitives! 'discovery '(pure)
  '(
    (function-source "(function-source F) -- return the lambda source of F; builtins report as opaque.")))

(defprimitives! 'llm '(read)
  '(
    (llm-catalog-info "(llm-catalog-info) — the loaded model catalog: snapshot-id, captured-at, models, providers, stale-days, path")))

(defprimitives! 'syntax '(pure)
  '(
    (highlight-html "(highlight-html LANG TEXT) — TEXT as escaped HTML with LANG's f-ts-* spans")))

(defprimitives! 'editing '(write display)
  '(
    (goto-char! "(goto-char! BYTE-POS)")
    (set-mb-redirect! "(set-mb-redirect! BOOL) — #f makes current-buffer ignore an active minibuffer, so a preview hook can act on the invoking buffer; restore to #t after")
    (insert! "(insert! TEXT) at point")
    (delete-char! "(delete-char! N) — negative deletes backward")
    (delete-range! "(delete-range! POS LEN) — delete LEN bytes at byte POS as the user; errors if read-only")
    (set-mark! "(set-mark! BYTE-POS or #f)")
    (end-of-buffer! "Move point to the end")
    (beginning-of-buffer! "Move point to the start")))

(defprimitives! 'editing '(read)
  '(
    (point "Point as a byte offset")
    (buffer-point "(buffer-point NAME) — a named buffer's point as a byte offset")
    (buffer-line-at-point "(buffer-line-at-point NAME) — (LINE TEXT) at the named buffer's point")
    (line-start-position "(line-start-position LINE) — 1-based line's start byte offset, O(log n)")
    (region-text "Text between mark and point (\"\" when no mark)")
    (buffer-substring "(buffer-substring START END) of the current buffer")
    (line-text "Text of the current line")))

(defprimitives! 'diagnostics '(read)
  '(
    (principal-unowned "(principal-unowned) — calls that reached a lane with no principal, as ((LANE LABEL COUNT) ...)")))
