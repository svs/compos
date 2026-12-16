;;; chat-view-test.scm --- The rich chat is a block tree that Scheme composes.
;;;
;;; chat-view-sync! maps the transcript model to 'render-blocks. These tests
;;; call it and read the tree as data; the renderer is tested in Elixir.

(domain! 'testing)
(effects! '(write))

(define (chat-view-test--buffer name)
  (let ((buf (test-buffer! name "hello\nPaint is **fast**.\n▸ run\n{\"x\":1}\ndraft")))
    (buffer-set-local! buf 'agent-blocks
      '((26 34 "tool" "t1" "Read: a.txt" "read" "done" 32 1400)
        (6 26 "prose")
        (0 6 "user" "hello")))
    (buffer-set-local! buf 'agent-saved-mark 34)
    (buffer-set-local! buf 'render-mode "blocks")
    ;; a chat draws only while a window shows it
    (window-set-buffer! (active-window) buf)
    buf))

(define (chat-view-test--children b) (or (plist-get b 'children) '()))

(deftest 'chat-view-composes-the-transcript-as-blocks
  "a rich chat's model becomes the transcript list, the prompt, and the input"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view*")))
      (chat-view-sync! buf)
      (let* ((tree (buffer-local-value 'render-blocks buf))
             (list-block (car tree))
             (rows (chat-view-test--children list-block))
             (tool (nth 2 rows))
             (details (car (chat-view-test--children tool)))
             (summary (car (chat-view-test--children details))))
        (check-equal! (map (lambda (b) (plist-get b 'tag)) tree)
                      '("c-transcript" "c-activity" "c-prompt")
                      "the transcript, the activity row (blank while idle), and the prompt")
        (check-equal! (plist-get list-block 'isolate) #t "the transcript is an isolated list")
        (check-equal! (plist-get list-block 'follow) #t "the transcript follows its tail")
        (check-equal! (map (lambda (r) (plist-get r 'tag)) rows)
                      '("c-user" "c-agent" "c-toolcall") "oldest block first")
        (check-equal! (plist-get (nth 1 rows) 'range) '(6 26) "prose is a range of the buffer")
        (check-equal! (plist-get (nth 1 rows) 'format) "markdown" "prose draws as Markdown")
        (check-equal! (plist-get details 'open) #f "a card starts closed")
        (check-equal! (length (chat-view-test--children details)) 1
                      "a closed card draws its summary and no body")
        (check-equal! (plist-get summary 'click) "chat-card:t1" "the summary toggles its card")
        (check-equal! (buffer-local-value 'render-input buf) "agent-saved-mark"
                      "the input starts at the chat mark")
        (check-equal! (plist-get (car (buffer-local-value 'render-root buf)) 'tag) #f
                      "the root is one plist")
        (check-equal! (plist-get (buffer-local-value 'render-root buf) 'class) "agent-view"
                      "the root names the chat's layout"))
      (buffer-kill! buf))))

(deftest 'chat-view-keeps-older-views-when-a-block-lands
  "a pushed block adds one view and keeps every older view"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-push*")))
      (chat-view-sync! buf)
      (let ((before (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
        (agent-block-push! buf 34 34 "meta" '())
        (chat-view-sync! buf)
        (let ((after (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
          (check-equal! (length after) 4 "the new block has a view")
          (check-equal! (reverse (cdr (reverse after))) before "the older views are the same")))
      (buffer-kill! buf))))

(deftest 'chat-view-card-click-opens-the-card
  "the block click on a card summary opens the card and drops its preview"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-card*")))
      (chat-view-sync! buf)
      (check-true! (run-hook-with-args-until-success 'block-click buf "chat-card:t1")
                   "the chat handles its own click")
      (let* ((tool (nth 2 (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
             (details (car (chat-view-test--children tool))))
        (check-equal! (plist-get details 'open) #t "the card is open")
        (check-equal! (length (chat-view-test--children details)) 2 "an open card draws its body")
        (check-equal! (agent-open-cards buf) '("t1") "the open set holds the card"))
      (buffer-kill! buf))))

(deftest 'chat-view-plain-view-writes-no-tree
  "a plain chat keeps no block tree"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-plain*")))
      (buffer-set-local! buf 'render-mode "plain")
      (chat-view-sync! buf)
      (check-equal! (buffer-local-value 'render-blocks buf) #f "no tree")
      (buffer-kill! buf))))

(deftest 'chat-view-activity-follows-the-runtime
  "the activity row is a view of the runtime, not a record of the last event"
  (lambda ()
    ;; the decision, with no buffer and no runtime in it
    (check-equal! (chat-activity-shown "streaming" 'running) "streaming"
                  "a running turn says what it is doing")
    (check-equal! (chat-activity-shown "needs permission" 'needs_attention)
                  "needs permission" "waiting on the reader still shows")
    (check-equal! (chat-activity-shown "starting agent…" #f) "starting agent…"
                  "a chat with no runtime yet keeps its label")
    (check-false! (chat-activity-shown "streaming" 'idle)
                  "an idle runtime outranks the label: the turn-end was lost")
    (check-false! (chat-activity-shown "streaming" 'dead)
                  "a backend that exited is not working either")
    (check-false! (chat-activity-shown "streaming" 'api)
                  "a chat with no runtime is not working")
    (check-false! (chat-activity-shown #f 'running) "no label, no row")
    (check-false! (chat-activity-shown "tool · eval" 'running)
                  "a running tool shows as its block, not again in the row")
    (check-equal! (chat-activity-shown "thinking · reading" 'running)
                  "thinking · reading" "thinking still shows")
    ;; the same three statuses decide it in the event handler, so the two
    ;; cannot drift apart
    (check-equal! *agent-working-statuses* '(running needs_attention starting)
                  "the working statuses are the ones the row captions")
    ;; and the tree carries the decision
    (let ((buf (chat-view-test--buffer "*zz-chat-view-activity*")))
      (buffer-set-local! buf 'chat-activity "streaming")
      (chat-view-sync! buf)
      (check-true! (re-match? "⋯ streaming"
                              (value->string (buffer-local-value 'render-blocks buf)))
                   "the row says what runs while the work runs")
      (check-false! (re-match? "ag-idle"
                               (value->string (buffer-local-value 'render-blocks buf)))
                    "and is not idle")
      (buffer-set-local! buf 'chat-activity #f)
      (chat-view-sync! buf)
      ;; the row stays, blank, so the input does not move under the reader
      (check-true! (re-match? "ag-idle"
                              (value->string (buffer-local-value 'render-blocks buf)))
                   "the turn ends and the row goes idle")
      (check-false! (re-match? "⋯ streaming"
                               (value->string (buffer-local-value 'render-blocks buf)))
                    "and says nothing")
      (buffer-kill! buf))))

(deftest 'chat-view-labels
  "the card's duration and token labels"
  (lambda ()
    (check-equal! (chat-view-duration-label 340) "340ms" "milliseconds")
    (check-equal! (chat-view-duration-label 1400) "1.4s" "seconds, one decimal")
    (check-equal! (chat-view-duration-label 125000) "2m 05s" "minutes")
    (check-equal! (chat-view-duration-label #f) #f "no duration")
    (check-equal! (chat-view-token-label 3) #f "too small to say")
    (check-equal! (chat-view-token-label 400) "~100 tok" "tokens")
    (check-equal! (chat-view-token-label 6000) "~1.5k tok" "thousands")))

(deftest 'chat-view-empty-parts-draw-nothing
  "a streamed thought or prose part with no text draws no box"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-empty*")))
      (check-false! (chat-view-block buf '(34 34 "prose") '()) "an empty prose part")
      (check-false! (chat-view-block buf '(5 6 "prose") '()) "a blank prose part")
      (check-false! (chat-view-block buf '(34 34 "thought") '()) "an empty thought")
      (check-false! (chat-view-block buf '(5 6 "thought") '()) "a blank thought")
      (check-equal! (plist-get (chat-view-block buf '(6 26 "thought") '()) 'class) "ag-thought"
                    "a thought with text still draws")
      (buffer-set-local! buf 'agent-blocks
        (append '((34 34 "thought") (34 34 "prose")) (buffer-local-value 'agent-blocks buf)))
      (chat-view-sync! buf)
      (check-equal! (map (lambda (r) (plist-get r 'tag))
                         (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                    '("c-user" "c-agent" "c-toolcall")
                    "the transcript draws only the parts with text")
      (buffer-kill! buf))))

(deftest 'chat-view-reuses-views-after-an-excise
  "a change deep in the model keeps the views of the unchanged blocks"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-deep*")))
      (chat-view-sync! buf)
      (buffer-set-local! buf 'agent-blocks
        '((26 34 "tool" "t1" "Read: a.txt" "read" "done" 32 1400)
          (6 20 "prose")
          (0 6 "user" "hello")))
      (chat-view-sync! buf)
      (let ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
        (check-equal! (length rows) 3 "every block has a view")
        (check-equal! (plist-get (nth 1 rows) 'range) '(6 20) "the changed block is new"))
      (buffer-kill! buf))))

;; The transcript window. The test chat's blocks hold 6, 20 and 8 bytes,
;; oldest first. A budget of 15 draws only the newest block.
(define (chat-view-test--with-window bytes thunk)
  (with-stub 'chat-view-window-bytes bytes thunk))

(define (chat-view-test--drawn buf)
  (map (lambda (r) (plist-get r 'class))
       (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))

(deftest 'chat-view-draws-the-newest-blocks-within-the-budget
  "a transcript over the byte budget draws its newest blocks and a row that names the hidden count"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-window*")))
      (chat-view-test--with-window 15
        (lambda ()
          (chat-view-sync! buf)
          (let ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
            (check-equal! (length rows) 2 "the earlier row and the newest block")
            (check-equal! (plist-get (car rows) 'class) "ag-earlier" "the earlier row comes first")
            (check-equal! (plist-get (car (chat-view-test--children (car rows))) 'text)
                          "Show earlier blocks (2 hidden)" "the row names the hidden count")
            (check-equal! (plist-get (cadr rows) 'tag) "c-toolcall" "the newest block draws")
            (check-equal! (plist-get (car (buffer-local-value 'render-blocks buf)) 'index-base) 1
                          "the newest block keeps index 2, its place in the whole transcript"))))
      (buffer-kill! buf))))

(deftest 'chat-view-earlier-click-reveals-one-more-budget
  "the earlier row's click draws one more budget of earlier blocks"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-earlier*")))
      (chat-view-test--with-window 15
        (lambda ()
          (chat-view-sync! buf)
          (check-true! (run-hook-with-args-until-success 'block-click buf "chat-earlier")
                       "the chat handles its own click")
          (let ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
            (check-equal! (map (lambda (r) (plist-get r 'tag)) (cdr rows))
                          '("c-agent" "c-toolcall") "the prose block draws now")
            (check-equal! (plist-get (car (chat-view-test--children (car rows))) 'text)
                          "Show earlier blocks (1 hidden)" "one block stays hidden"))))
      (buffer-kill! buf))))

(deftest 'chat-view-window-zero-draws-everything
  "a budget of 0 turns the window off"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-nowindow*")))
      (chat-view-test--with-window 0
        (lambda ()
          (chat-view-sync! buf)
          (check-equal! (length (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                        3 "every block draws, and no earlier row")))
      (buffer-kill! buf))))

(deftest 'chat-view-reveal-passes-a-block-over-the-budget
  "a block larger than the budget still leaves each reveal one more block"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-big*")))
      (chat-view-test--with-window 4
        (lambda ()
          (chat-view-sync! buf)
          (run-hook-with-args-until-success 'block-click buf "chat-earlier")
          (check-equal! (plist-get (car (chat-view-test--children
                                           (car (chat-view-test--children
                                                  (car (buffer-local-value 'render-blocks buf))))))
                                   'text)
                        "Show earlier blocks (1 hidden)" "the 20-byte block draws after one reveal")))
      (buffer-kill! buf))))

(deftest 'chat-view-budget-counts-overlapping-blocks-once
  "a block whose range runs over a later one counts only up to that block's start"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-overlap*")))
      ;; a tool that closed after the later calls began spans them all
      (buffer-set-local! buf 'agent-blocks
        '((26 34 "tool" "t1" "Read: a.txt" "read" "done" 32 1400)
          (6 26 "prose")
          (0 34 "user" "hello")))
      (chat-view-test--with-window 35
        (lambda ()
          (chat-view-sync! buf)
          (check-equal! (chat-view-test--drawn buf) '("ag-user" "ag-prose" #f)
                        "34 real bytes fit a budget of 35")))
      (buffer-kill! buf))))

(deftest 'chat-view-block-steps-move-the-place-and-reveal
  "a step up places the view on the block before, revealing it first; a step past the newest follows the bottom"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-step*")))
      (chat-view-test--with-window 15
        (lambda ()
          (chat-view-sync! buf)
          (check-equal! (chat-view--counts buf) '(2 3) "two blocks hidden of three")
          (chat-view-step! buf -1)
          (check-equal! (buffer-local-value 'follow-place buf) '(#t 0 2 0) "the first step goes to the newest block")
          (chat-view-step! buf -1)
          (check-equal! (buffer-local-value 'follow-place buf) '(#t 0 1 0) "the next goes to the block before")
          (check-equal! (car (chat-view--counts buf)) 1 "which is drawn now")
          (chat-view-step! buf 1)
          (chat-view-step! buf 1)
          (check-equal! (buffer-local-value 'follow-place buf) #f "past the newest the view follows the bottom")))
      (buffer-kill! buf))))

(deftest 'chat-view-leaves-scroll-other-window-free
  "chat-mode leaves global scroll-other-window keys unshadowed and binds block stepping"
  (lambda ()
    (let ((scroll-keys (filter (lambda (p)
                                 (member (cadr p) '("scroll-other-window" "scroll-other-window-down")))
                               (global-keys)))
          (cmds (map cadr (keymap-bindings "chat-mode-map"))))
      (for-each (lambda (p)
                  (check-false! (keymap-lookup "chat-mode-map" (car p))
                                (string-append "chat-mode-map leaves " (cadr p) " unshadowed")))
                scroll-keys)
      (check-true! (and (member "chat-previous-block" cmds) #t) "chat-previous-block is bound")
      (check-true! (and (member "chat-next-block" cmds) #t) "chat-next-block is bound"))))

(deftest 'chat-view-listener-wake-is-a-folded-agent-update
  "a listener's wake draws as the agent's own update, one line over the whole brief, not as YOU"
  (lambda ()
    (let* ((brief (string-append
                    "[event] What you were listening for arrived: tests finished; read output\n"
                    "job:tests done\n\n"
                    "Compiling 3 files\n31 tests, 0 failures\n\n"
                    "That listener is closed. Decide whether this is the answer."))
           (view (chat-view-block "*zz-unused*" (list 0 10 "user" brief) '()))
           (summary (car (plist-get view 'children))))
      (check-equal! (plist-get view 'tag) "details" "folded")
      (check-equal! (plist-get view 'attrs) '(("author" "agent") ("kind" "event")) "the agent's, not the user's")
      (check-equal! (plist-get summary 'text) "⚡ job:tests done — 31 tests, 0 failures" "the summary on top")
      (check-equal! (plist-get (cadr (plist-get view 'children)) 'text) brief "the whole brief inside")
      (check-equal! (plist-get (chat-view-block "*zz-unused*" (list 0 10 "user" "hello") '()) 'tag)
                    "c-user" "a typed message stays YOU"))))

(deftest 'chat-view-tool-result-reads-as-the-card-shows-it
  "a tool result unwraps its MCP envelope and indents its JSON; the transcript keeps the bytes"
  (lambda ()
    (let ((env "{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"b\\\":1,\\\"a\\\":null}\"}]}")
          (sorted "{\n  \"a\": null,\n  \"b\": 1\n}"))
      (check-equal! (chat-view-tool-result-text env) sorted "the envelope's text, keys sorted, null kept")
      (check-equal! (chat-view-tool-result-text "plain words") "plain words" "text stays")
      (check-equal! (chat-view-tool-display-body (string-append "path: a\n\n" env))
                    (string-append "path: a\n\n" sorted) "the input stays")
      (check-equal! (chat-view-tool-preview "path: a\n\nfirst   line\nsecond") "first line"
                    "the preview is the output's first line")
      (check-equal! (string-length (chat-view-tool-preview (string-join (map (lambda (i) "x") (iota 200)) "")))
                    140 "140 characters at most")
      (check-equal! (chat-view--tool-body "in <b>\n\n{\"a\":1}")
                    (list 'content (string-append "in &lt;b&gt;\n\n" (highlight-html "json" "{\"a\":1}")) 'format "html")
                    "a JSON tail draws in the json colours")
      (check-equal! (chat-view--tool-body "just text") '(content "just text" format "raw")
                    "other text draws as it is"))))

(deftest 'chat-view-card-toggle-rebuilds-only-the-toggled-card
  "toggling one tool card changes that card and keeps every other block view"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-toggle*")))
      (chat-view-sync! buf)
      (let ((before (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
        (buffer-set-local! buf 'agent-open-cards '("t1"))
        (chat-view-sync! buf)
        (let ((after (chat-view-test--children (car (buffer-local-value 'render-blocks buf)))))
          (check-equal! (nth 0 after) (nth 0 before) "user block view unchanged")
          (check-equal! (nth 1 after) (nth 1 before) "prose block view unchanged")
          (let ((details (car (chat-view-test--children (nth 2 after)))))
            (check-equal! (plist-get details 'open) #t "toggled tool card opens"))))
      (buffer-kill! buf))))

(deftest 'chat-view-permission-card-renders-when-todo-fails
  "a todo read error omits the task button and still draws the permission card"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-perm*")))
      (buffer-set-local! buf 'chat-id "chat:zz-perm-err")
      (with-stubs (list (list 'todo-list (lambda (opts) (error "zz todo broken"))))
        (lambda ()
          (check-false! (mcp-proxy--chat-task buf) "chat-task returns #f instead of raising")
          (let ((view (chat-view-block buf '(0 10 "permission" "Run tool") '())))
            (check-equal! (plist-get view 'tag) "c-permission" "the permission card still renders"))))
      (buffer-kill! buf))))

(deftest 'chat-view-status-card-does-not-stack-across-resyncs
  "resyncing while idle replaces the status card inside c-summary instead of stacking duplicates, and a new turn drops it"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-status-stack*")))
      (unwind-protect
        (lambda ()
          (agent-block-push! buf 6 26 "status" '())
          (buffer-set-local! buf 'chat-turn-active #f)
          (buffer-set-local! buf 'chat-goal-status 'needs-you)
          (buffer-set-local! buf 'chat-goal-why "Asks permission to inspect conn.ex and open a PR.")
          (chat-view-sync! buf)
          (let* ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                 (summary (car (reverse rows)))
                 (kids (chat-view-test--children summary))
                 (cards (filter (lambda (n) (equal? (plist-get n 'tag) "c-question")) kids)))
            (check-equal! (plist-get summary 'tag) "c-summary" "last block is summary")
            (check-equal! (length kids) 4 "summary holds 3 base children plus 1 status card")
            (check-equal! (length cards) 1 "first sync attaches one NEEDS YOU card"))
          ;; second idle sync (e.g. activity or why updates): restore-views must not stack a second card
          (buffer-set-local! buf 'chat-activity "idle")
          (chat-view-sync! buf)
          (let* ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                 (summary (car (reverse rows)))
                 (kids (chat-view-test--children summary))
                 (cards (filter (lambda (n) (equal? (plist-get n 'tag) "c-question")) kids)))
            (check-equal! (length kids) 4 "second idle sync keeps 4 children")
            (check-equal! (length cards) 1 "second idle sync keeps exactly one NEEDS YOU card"))
          ;; status transition while idle replaces the card rather than stacking
          (buffer-set-local! buf 'chat-goal-status 'working)
          (buffer-set-local! buf 'chat-goal-why "Running tests.")
          (chat-view-sync! buf)
          (let* ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                 (summary (car (reverse rows)))
                 (kids (chat-view-test--children summary))
                 (cards (filter (lambda (n) (equal? (plist-get n 'tag) "c-question")) kids)))
            (check-equal! (length kids) 4 "status change keeps 4 children")
            (check-equal! (length cards) 1 "status change keeps one card")
            (check-contains! (plist-get (car cards) 'class) "ag-status-tone-working" "card reflects new status"))
          ;; starting the next turn strips the attached status card from the earlier summary
          (buffer-set-local! buf 'chat-turn-active #t)
          (agent-block-push! buf 0 6 "user" (list "go ahead"))
          (chat-view-sync! buf)
          (let* ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                 (summary (nth 3 rows))
                 (kids (chat-view-test--children summary)))
            (check-equal! (plist-get summary 'tag) "c-summary" "earlier summary still present")
            (check-equal! (length kids) 3 "active turn removes status card from earlier summary"))
          ;; second turn ends with a new summary: only the newest summary carries the status card
          (agent-block-push! buf 6 26 "status" '())
          (buffer-set-local! buf 'chat-turn-active #f)
          (buffer-set-local! buf 'chat-goal-status 'success)
          (buffer-set-local! buf 'chat-goal-why "PR opened.")
          (chat-view-sync! buf)
          (let* ((rows (chat-view-test--children (car (buffer-local-value 'render-blocks buf))))
                 (s1 (nth 3 rows))
                 (s2 (car (reverse rows)))
                 (s2-cards (filter (lambda (n) (equal? (plist-get n 'tag) "c-question"))
                                   (chat-view-test--children s2))))
            (check-equal! (length (chat-view-test--children s1)) 3 "first summary keeps no status card")
            (check-equal! (length (chat-view-test--children s2)) 4 "second summary holds one status card")
            (check-equal! (length s2-cards) 1 "second summary has one card")
            (check-contains! (plist-get (car s2-cards) 'class) "ag-status-tone-success" "success card")))
        (lambda () (buffer-kill! buf))))))

(deftest 'chat-view-attach-last-status-is-idempotent
  "re-running chat-view--attach-last-status never duplicates a status card, and #f strips it"
  (lambda ()
    (let* ((s (list 'tag "c-summary" 'class "ag-status" 'attrs '(("kind" "status"))
                    'children (list (list 'tag "c-label" 'text "SUMMARY"))))
           (card (list 'tag "c-question" 'class "ag-question ag-status-card ag-status-tone-needs-you"
                       'attrs '(("kind" "status") ("status" "needs-you"))
                       'children (list (list 'tag "c-text" 'text "Answer?"))))
           (once (car (chat-view--attach-last-status (list s) card)))
           (twice (car (chat-view--attach-last-status once card)))
           (cleared (car (chat-view--attach-last-status twice #f))))
      (check-equal! (length (chat-view-test--children (car once))) 2 "first attach adds one card")
      (check-equal! (length (chat-view-test--children (car twice))) 2 "second attach does not stack a duplicate")
      (check-equal! (length (chat-view-test--children (car cleared))) 1 "attaching #f strips the card"))))

(deftest 'chat-view-restore-views-reads-named-window-bytes
  "chat-view--restore-views uses window-bytes rather than turn-active when deciding whether to reuse views"
  (lambda ()
    (let ((buf (chat-view-test--buffer "*zz-chat-view-restore-sig*"))
          (saved-wb chat-view-window-bytes))
      (unwind-protect
        (lambda ()
          (set! chat-view-window-bytes 0)
          (buffer-set-local! buf 'chat-turn-active #t)
          (chat-view-sync! buf)
          (let ((m (chat-view--memo buf)))
            (check-true! (and (chat-view--restore-views buf (nth 0 m) (nth 2 m) (nth 3 m)) #t)
                         "active turn with unwindowed transcript still restores cached views"))
          (set! chat-view-window-bytes 100)
          (buffer-set-local! buf 'chat-turn-active #f)
          (chat-view-sync! buf)
          (let ((m (chat-view--memo buf)))
            (check-false! (chat-view--restore-views buf (nth 0 m) (nth 2 m) (nth 3 m))
                          "windowed transcript skips restore-views even when turn is idle")))
        (lambda ()
          (set! chat-view-window-bytes saved-wb)
          (buffer-kill! buf))))))
