;;; agent-refactor-test.scm --- Hold the agent module boundaries stable.
;;;
;;; These tests cover small state transforms that integration tests reach only
;;; indirectly. They let agent.scm move into focused modules without changing
;;; transcript offsets, restore behavior, or fleet rows.

(domain! 'testing)
(effects! '(write))

(deftest 'agent-excision-repairs-every-transcript-offset
  "deleting transcript chrome repairs blocks, overlays, folds, and marks"
  (lambda ()
    (let ((buf (test-buffer! "*zz-agent-excise*" "abcdefghijklmnopqrst")))
      (buffer-set-local! buf 'agent-blocks
        '((0 4 "prose")
          (4 10 "tool" "tc" "Read" "read" "running" 8)
          (5 8 "waiting")
          (8 12 "meta")))
      (buffer-set-local! buf 'agent-overlays
        '((1 3 "agent-meta") (5 8 "agent-tool") (10 12 "agent-meta")))
      (overlay-set! buf 'agent (buffer-local-value 'agent-overlays buf))
      (buffer-set-local! buf 'agent-folds '((4 10 #f) (5 8 #f)))
      (buffer-set-local! buf 'agent-waiting '(8 10))
      (buffer-set-local! buf 'agent-prose-from 9)
      (buffer-set-local! buf 'agent-saved-mark 20)
      (buffer-marker-local! buf 'agent-saved-mark 'stay)

      (agent-excise-range! buf 5 8)

      (check-equal! (buffer-text buf) "abcdeijklmnopqrst"
                    "the text loses only the selected bytes")
      (check-equal! (buffer-local-value 'agent-blocks buf)
        '((0 4 "prose")
          (4 7 "tool" "tc" "Read" "read" "running" 5)
          (5 9 "meta"))
        "blocks shift, empty blocks drop, and the tool body moves")
      (check-equal! (buffer-local-value 'agent-overlays buf)
        '((1 3 "agent-meta") (7 9 "agent-meta"))
        "overlays shift and the empty overlay drops")
      (check-equal! (buffer-local-value 'agent-folds buf) '((4 7 #f))
                    "folds follow the edited transcript")
      (check-equal! (buffer-local-value 'agent-waiting buf) '(5 7)
                    "the waiting range moves")
      (check-equal! (buffer-local-value 'agent-prose-from buf) 6
                    "the pending prose start moves")
      (check-equal! (buffer-local-value 'agent-saved-mark buf) 17
                    "the input mark moves")
      (buffer-kill! buf))))

(deftest 'agent-excision-counts-bytes-after-multibyte-text
  "offset repair uses byte positions when multibyte text comes first"
  (lambda ()
    (let ((buf (test-buffer! "*zz-agent-excise-utf8*" "αabcdefghij")))
      (buffer-set-local! buf 'agent-blocks '((2 10 "prose")))
      (buffer-set-local! buf 'agent-saved-mark 12)
      (buffer-marker-local! buf 'agent-saved-mark 'stay)

      (agent-excise-range! buf 4 7)

      (check-equal! (buffer-text buf) "αabfghij"
                    "the byte range removes cde")
      (check-equal! (agent-blocks buf) '((2 7 "prose"))
                    "the prose range shifts by three bytes")
      (check-equal! (buffer-local-value 'agent-saved-mark buf) 9
                    "the input mark shifts by three bytes")
      (buffer-kill! buf))))

(deftest 'agent-restore-sweeps-the-spinner-and-adopts-pending-prose
  "restore removes stale chrome and reveals the durable prose tail"
  (lambda ()
    (let* ((buf (test-buffer! "*zz-agent-restore*"
                  "done\npartial⋯ thinking\n"))
           (waiting "⋯ thinking\n")
           (end (buffer-size buf))
           (start (- end (string-byte-length waiting))))
      (buffer-set-local! buf 'agent-blocks
        (list (list 0 5 "prose") (list start end "waiting")))
      (buffer-set-local! buf 'agent-prose-from 5)
      (buffer-set-local! buf 'agent-saved-mark start)

      (agent-sweep-waiting! buf)
      (agent-adopt-prose-tail! buf)

      (check-equal! (buffer-text buf) "done\npartial"
                    "restore removes the stale spinner text")
      (check-equal! (agent-blocks buf) '((0 12 "prose"))
                    "restore joins the pending tail to prose")
      (check-false! (buffer-local-value 'agent-prose-from buf)
                    "no pending prose remains")
      (buffer-kill! buf))))

(deftest 'agent-fleet-orders-statuses-and-filters-attention
  "the fleet keeps attention first and reports only attention slugs"
  (lambda ()
    (let ((old-list chat-list-bufs)
          (old-status chat-row-status)
          (old-threads agent-threads))
      (set-symbol-value! 'chat-list-bufs
        (lambda () '("idle" "attention" "dead" "running" "api")))
      (set-symbol-value! 'chat-row-status
        (lambda (buf)
          (cond ((equal? buf "attention") 'needs_attention)
                ((equal? buf "running") 'running)
                ((equal? buf "idle") 'idle)
                ((equal? buf "api") 'api)
                (else 'dead))))
      (let ((sorted (agents-sorted)))
        (set-symbol-value! 'agent-threads
          (lambda ()
            '((a1 idle) (a2 needs_attention) (a3 running)
              (a4 needs_attention))))
        (let ((attention (agents-attention)))
          (set-symbol-value! 'chat-list-bufs old-list)
          (set-symbol-value! 'chat-row-status old-status)
          (set-symbol-value! 'agent-threads old-threads)
          (check-equal! sorted
            '("attention" "running" "idle" "api" "dead")
            "the fleet uses the documented status order")
          (check-equal! attention '(a2 a4)
            "the attention list keeps only attention slugs"))))))

(deftest 'agent-archive-rows-exclude-live-and-open-chats
  "the archive keeps newest unseen logs and applies its limit"
  (lambda ()
    (let* ((live-buf (test-buffer! "*zz-agent-live-chat*" ""))
           (known "/tmp/zz-agent-known.chat")
           (old-files chat-log-files-newest)
           (old-limit chats-archived-limit))
      (test-buffer! known "")
      (buffer-set-local! live-buf 'mode-name "chat-mode")
      (buffer-set-local! live-buf 'chat-log-id "zz-agent-live")
      (let ((live (string-append (chat-log-dir-for live-buf) "/zz-agent-live.chat")))
        (set-symbol-value! 'chat-log-files-newest
          (lambda ()
            (list live "/tmp/zz-agent-one.chat" known
                  "/tmp/zz-agent-two.chat" "/tmp/zz-agent-three.chat")))
        (set-symbol-value! 'chats-archived-limit 2)
        (let ((rows (chats-archived-rows)))
          (set-symbol-value! 'chat-log-files-newest old-files)
          (set-symbol-value! 'chats-archived-limit old-limit)
          (buffer-kill! live-buf)
          (buffer-kill! known)
          (check-equal! rows
            '("/tmp/zz-agent-one.chat" "/tmp/zz-agent-two.chat")
            "live and open logs stay out before the limit applies"))))))

(deftest 'agent-archive-keeps-the-chats-of-a-killed-group
  "a killed group's transcripts stay in the archive and read back as logs"
  (lambda ()
    (let* ((id (group-record-create! "zz-archive-gone"))
           (dir (string-append (group-home-dir id) "/chats"))
           (path (string-append dir "/zz-archive-gone.chat")))
      (make-directory! dir)
      (write-file! path "### You\nhello\n")
      (group-record-delete! id)
      (let ((files (chat-log-files)) (newest (chat-log-files-newest)) (log? (chat-log-file? path)))
        (delete-file-path! path #t)
        (check-true! (member path files) "the archive lists the transcript")
        (check-true! (member path newest) "the newest-first archive lists it too")
        (check-true! log? "the transcript still counts as a chat log")))))

(deftest 'agent-eval-tool-title-uses-the-form-head
  "an eval-scheme call titles by the head of its code, not the tool name"
  (lambda ()
    (check-equal!
      (agent-tool-title
        (list 'name "compos/eval-scheme"
              'input (json-encode (list 'code "(code-read \"/x/web.scm\" 10)"))))
      "code-read: \"/x/web.scm\" 10"
      "the head symbol is the shown name, the rest is the argument")
    (check-equal!
      (agent-tool-title
        (list 'name "mcp__compos__eval-scheme"
              'input (json-encode (list 'code "(buffer-list)"))))
      "buffer-list"
      "a no-argument form titles as its head alone")
    (check-equal!
      (agent-tool-title
        (list 'name "compos/eval-scheme"
              'input (json-encode (list 'code "not a form"))))
      "compos/eval-scheme: not a form"
      "code that is not a call keeps the tool-name title")
    (check-equal!
      (agent-tool-title
        (list 'name "mcp__compos__apropos"
              'input (json-encode (list 'query "rename buffer"))))
      "compos:apropos: rename buffer"
      "a non-eval tool keeps its name")))

(deftest 'agent-sexp-head-split-recognises-call-forms
  "the head split takes only a plain leading symbol"
  (lambda ()
    (check-equal! (agent-sexp-head-split "(define (f x)\n  (+ x 1))")
                  '("define" "(f x)\n  (+ x 1)")
                  "a multi-line form splits at the first separator")
    (check-equal! (agent-sexp-head-split "((kind \"cmd\"))") #f
                  "a list of lists has no head symbol")
    (check-equal! (agent-sexp-head-split "plain text") #f
                  "prose is not a form")))

(deftest 'a-tool-close-keeps-the-backend-duration
  "the completing close stores duration-ms; a #f close never erases it"
  (lambda ()
    (let ((buf (test-buffer! "*zz-agent-duration*" "abcdefghij")))
      (buffer-set-local! buf 'agent-blocks
        '((0 6 "tool" "tc" "Read" "read" "running" 4)))
      (agent-block-close-tool! buf "tc" 8 "done" 1234)
      (check-equal! (agent-blocks buf)
        '((0 8 "tool" "tc" "Read" "read" "done" 4 1234))
        "the close appends the duration")
      (agent-block-close-tool! buf "tc" 9 "done" #f)
      (check-equal! (agent-blocks buf)
        '((0 9 "tool" "tc" "Read" "read" "done" 4 1234))
        "a close without a duration keeps the stored one")
      (agent-excise-range! buf 1 3)
      (check-equal! (agent-blocks buf)
        '((0 7 "tool" "tc" "Read" "read" "done" 2 1234))
        "excision repairs offsets and keeps the duration")
      (buffer-kill! buf))))

(deftest 'agent-add-overlay-joins-a-contiguous-same-face-range
  "a range that starts at the newest range's end with its face extends it"
  (lambda ()
    (let ((buf (test-buffer! "*zz-agent-overlay-join*" "abcdefghijklmnopqrst")))
      (buffer-set-local! buf 'agent-overlays '())
      (agent-add-overlay! buf 0 3 "agent-thought")
      (agent-add-overlay! buf 3 6 "agent-thought")
      (agent-add-overlay! buf 6 9 "agent-thought")
      (check-equal! (buffer-local-value 'agent-overlays buf)
        '((0 9 "agent-thought"))
        "three contiguous deltas are one range")
      (agent-add-overlay! buf 9 12 "agent-prose")
      (check-equal! (buffer-local-value 'agent-overlays buf)
        '((9 12 "agent-prose") (0 9 "agent-thought"))
        "a different face starts a new range")
      (agent-add-overlay! buf 14 16 "agent-prose")
      (check-equal! (buffer-local-value 'agent-overlays buf)
        '((14 16 "agent-prose") (9 12 "agent-prose") (0 9 "agent-thought"))
        "a gap starts a new range")
      (check-equal! (length (buffer-overlays buf)) 3
        "the painted overlays match the local")
      (buffer-kill! buf))))

(deftest 'agent-overlays-coalesce-joins-a-legacy-list
  "a saved per-delta list collapses to one range per contiguous face run"
  (lambda ()
    (check-equal!
      (agent-overlays-coalesce
        '((12 14 "agent-meta") (9 12 "agent-prose") (6 9 "agent-thought")
          (3 6 "agent-thought") (0 3 "agent-thought")))
      '((12 14 "agent-meta") (9 12 "agent-prose") (0 9 "agent-thought"))
      "adjacent same-face ranges join; order stays newest first")
    (check-equal! (agent-overlays-coalesce '()) '() "an empty list stays empty")))

(deftest 'a-thought-run-buffers-until-its-reveal
  "thinking deltas accumulate in memory; the reveal returns the whole run"
  (lambda ()
    (agent-thought-forget! "zz-thought")
    (check-false! (agent-thought-full "zz-thought")
                  "no run is buffered before the first delta")
    (check-true! (agent-thought-note! "zz-thought" "First. ")
                 "the first delta pushes a label")
    (check-equal! (agent-thought-note! "zz-thought" "Second. ") #f
                  "the next deltas push no label until the cadence")
    (check-equal! (agent-thought-note! "zz-thought" "Third. ") #f
                  "a middle delta still pushes none")
    (agent-thought-note! "zz-thought" "Fourth. ")
    (check-equal! (agent-thought-full "zz-thought")
                  "First. Second. Third. Fourth. "
                  "the whole run stays available as one string")
    (check-true! (agent-thought-note! "zz-thought" "Fifth. ")
                 "the cadence label returns at every fourth delta")
    (agent-thought-forget! "zz-thought")
    (check-false! (agent-thought-full "zz-thought")
                  "forget drops the buffered run")))

(deftest 'reveal-without-a-live-agent-only-forgets
  "a dead slug's buffered run is discarded, never written"
  (lambda ()
    (agent-thought-forget! "zz-dead")
    (agent-thought-note! "zz-dead" "ghost. ")
    (agent-thought-reveal! "zz-dead")
    (check-false! (agent-thought-full "zz-dead")
                  "the reveal cleared the dead run without writing")))

(deftest 'a-revived-chat-drops-its-stopped-markers-and-keeps-quoted-ones
  "agent-drop-stopped-markers! cuts each [agent stopped] meta block; a tool block that quotes it stays"
  (lambda ()
    (let ((buf (test-buffer! "*zz-agent-stopped*"
                 "hi\n[agent stopped]\ntool says [agent stopped]\n[agent stopped]\nbye")))
      ;; hi\n = 0-3, marker 3-19, tool 19-45, marker 45-61, bye 61-64
      (buffer-set-local! buf 'agent-blocks
        '((61 64 "prose") (45 61 "meta") (19 45 "tool" "tc" "Echo" "read" "completed" 30) (3 19 "meta") (0 3 "user")))
      (check-equal! (agent-drop-stopped-markers! buf) 2 "two markers go")
      (check-equal! (buffer-text buf) "hi\ntool says [agent stopped]\nbye"
                    "the quoted text in the tool block stays")
      (check-equal! (length (filter (lambda (b) (equal? (nth 2 b) "meta"))
                                    (buffer-local-value 'agent-blocks buf)))
                    0 "no meta block is left")
      (buffer-kill! buf))))
