;;; chat-status-test.scm --- turn status (ops) and goal status stay accurate and distinct.

(domain! 'testing)
(effects! '(read write))

(define (t--cs-buf name)
  (test-buffer! name "")
  (buffer-set-local! name 'mode-name "chat-mode")
  (buffer-set-local! name 'chat-id (string-append "chat:zz:" name))
  name)

(define (t--cs-kill! name)
  (when (buffer-known? name) (buffer-kill! name)))

(deftest 'chat-state-running-never-misclassified-as-question
  "a running turn stays working even when goal status is needs-you or questions-open holds permission/live/filed items"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-run*")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b 'agent-slug "zz-slug-run")
          (buffer-set-local! b 'chat-goal-status 'needs-you)
          (buffer-set-local! b 'chat-goal-why "old question")
          (let ((cid (buffer-local-value 'chat-id b)))
            (chats-question-index-invalidate!)
            (set! *chat-row-status-memo* (list #f #f))
            (with-stubs
              (list (list 'agent-status (lambda (s) 'running))
                    (list 'questions--todo-questions
                          (lambda () (list (list 'kind 'filed 'chat cid 'question "filed q")))))
              (lambda ()
                (check-equal! (plist-get (chat-state b) 'state) 'working "running turn is working")
                (check-equal! (chats-needs-of b) 'working "section is working, not question")))))
        (lambda ()
          (chats-question-index-invalidate!)
          (t--cs-kill! b))))))

(deftest 'chat-state-permission-and-live-ask-from-runtime
  "needs_attention separates permission from live ask question using agent-info"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-att*")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b 'agent-slug "zz-slug-att")
          (set! *chat-row-status-memo* (list #f #f))
          (with-stubs
            (list (list 'agent-status (lambda (s) 'needs_attention))
                  (list 'agent-info (lambda (s) (list 'permission (list 'title "Run eval")))))
            (lambda ()
              (let ((st (chat-state b)))
                (check-equal! (plist-get st 'state) 'blocked "blocked")
                (check-equal! (plist-get st 'kind) 'permission "permission kind")
                (check-equal! (plist-get st 'msg) "Run eval" "permission title")
                (check-equal! (chats-needs-of b) 'permission "permission section"))))
          (set! *chat-row-status-memo* (list #f #f))
          (with-stubs
            (list (list 'agent-status (lambda (s) 'needs_attention))
                  (list 'agent-info (lambda (s) (list 'question (list 'question "Which branch?")))))
            (lambda ()
              (let ((st (chat-state b)))
                (check-equal! (plist-get st 'state) 'blocked "blocked")
                (check-equal! (plist-get st 'kind) 'question "question kind")
                (check-equal! (plist-get st 'msg) "Which branch?" "live question text")
                (check-equal! (chats-needs-of b) 'question "question section")))))
        (lambda () (t--cs-kill! b))))))

(deftest 'chat-state-question-index-excludes-permissions-and-live
  "permission and live records from questions-open never leak into chats-question-of"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-qidx*")))
      (unwind-protect
        (lambda ()
          (let ((cid (buffer-local-value 'chat-id b)))
            (chats-question-index-invalidate!)
            (set! *chat-row-status-memo* (list #f #f))
            (with-stubs
              (list (list 'questions--todo-questions (lambda () '()))
                    (list 'questions-open
                          (lambda ()
                            (list (list 'kind 'permission 'chat cid 'question "asks permission: eval")
                                  (list 'kind 'live 'chat cid 'question "live q")))))
              (lambda ()
                (check-false! (chats-question-of b) "no permission or live leak")
                (check-equal! (plist-get (chat-state b) 'state) 'idle "fresh chat stays idle")))))
        (lambda ()
          (chats-question-index-invalidate!)
          (t--cs-kill! b))))))

(deftest 'chat-state-dormant-and-api-chats
  "chats with history report done even without chat-wire-turns; api chats with an active turn report working"
  (lambda ()
    (let ((b1 (t--cs-buf "*zz-cs-fresh*"))
          (b2 (t--cs-buf "*zz-cs-dormant*"))
          (b3 (t--cs-buf "*zz-cs-api*")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b2 'chat-goal-status 'success)
          (buffer-set-local! b3 'chat-turn-active #t)
          (set! *chat-row-status-memo* (list #f #f))
          (check-equal! (plist-get (chat-state b1) 'state) 'idle "fresh chat is idle")
          (set! *chat-row-status-memo* (list #f #f))
          (check-equal! (plist-get (chat-state b2) 'state) 'done "chat with goal verdict is done, not idle")
          (set! *chat-row-status-memo* (list #f #f))
          (check-equal! (plist-get (chat-state b3) 'state) 'working "active api chat is working")
          (check-equal! (chats-row-label b3) "streaming" "active api chat label is streaming"))
        (lambda ()
          (t--cs-kill! b1) (t--cs-kill! b2) (t--cs-kill! b3))))))

(deftest 'agents-restate-never-downgrades-fetch-to-redraw
  "a redraw request inside the coalesce window preserves a pending full refresh"
  (lambda ()
    (let ((b "*zz-cs-view*")
          (refreshed #f)
          (redrawn #f)
          (captured #f))
      (set! *agents-restate-fetch* '())
      (with-stubs
        (list (list 'mode-list-views (lambda (m) (list b)))
              (list 'buffer-request-refresh! (lambda (buf key fn) (set! captured fn)))
              (list 'list-refresh! (lambda (buf) (set! refreshed buf)))
              (list 'list-redraw! (lambda (buf) (set! redrawn buf))))
        (lambda ()
          (agents-restate! #t)
          (agents-restate!)
          (when captured (captured))
          (check-equal! refreshed b "pending fetch ran list-refresh!")
          (check-false! redrawn "did not downgrade to list-redraw!"))))))

(deftest 'agents-turn-start-clears-stale-needs-you
  "starting a new turn moves stale needs-you or blocked goal status to working"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-start*")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b 'chat-goal-status 'needs-you)
          (buffer-set-local! b 'chat-goal-why "Pick A or B")
          (buffer-set-local! b 'chat-goal-noted 'needs-you)
          (with-stubs (list (list 'agents-restate! (lambda (&rest _) #f))
                            (list 'questions-chat-resumed! (lambda (buf) #f))
                            (list 'notifications-resolve! (lambda (buf) #f)))
            (lambda () (agents-turn-start! b)))
          (check-equal! (buffer-local-value 'chat-goal-status b) 'working "moved to working")
          (check-equal! (buffer-local-value 'chat-goal-why b) "" "cleared old question")
          (check-false! (buffer-local-value 'chat-goal-noted b) "cleared notice guard"))
        (lambda () (t--cs-kill! b))))))

(deftest 'chat-summary-parse-status-variants
  "parses plain, markdown-wrapped, and underscore goal statuses and rejects unknown words"
  (lambda ()
    (check-equal! (chat-summary--parse-status "STATUS: success - Done.") '(success "Done.") "plain")
    (check-equal! (chat-summary--parse-status "STATUS: done - The doc is open; the model is undecided")
                  '(done "The doc is open; the model is undecided") "done is a status of its own")
    (check-equal! (chat-summary--parse-status "**STATUS:** **needs_you** - Waiting for choice")
                  '(needs-you "Waiting for choice") "markdown and underscore")
    (check-equal! (chat-summary--parse-status "- STATUS: blocked — quota exhausted")
                  '(blocked "quota exhausted") "bullet and em dash")
    (check-false! (chat-summary--parse-status "STATUS: unknown - nope") "rejects unknown")))

(deftest 'chat-summary-goal-uses-brief-beyond-greeting
  "a greeting first message does not hide later real asks from the goal judge"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-goal*")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b 'chat-wire-turns
            (list (list 'role "assistant" 'blocks '(("text" "Fixed it.")))
                  (list 'role "user" 'blocks '(("text" "Fix turn status reporting")))
                  (list 'role "assistant" 'blocks '(("text" "Hi!")))
                  (list 'role "user" 'blocks '(("text" "hi")))))
          (let ((g (chat-summary--goal b)))
            (check-contains! g "Fix turn status reporting" "includes real task beyond greeting")))
        (lambda () (t--cs-kill! b))))))

(deftest 'chat-summary-turn-drops-stale-generation-and-tracks-renames
  "stale judge replies do not overwrite newer turns, and renamed buffers still receive verdicts"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-gen*"))
          (callbacks '()))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b 'chat-wire-turns
            (list (list 'role "assistant" 'blocks '(("text" "Done with turn 1.")))
                  (list 'role "user" 'blocks '(("text" "Do task 1")))))
          (with-stubs
            (list (list 'llm-with-model
                        (lambda (prompt model ok &optional err)
                          (set! callbacks (append callbacks (list ok)))))
                  (list 'chat-log-save! (lambda (buf) #f))
                  (list 'dashboard--sync! (lambda (buf) #f)))
            (lambda ()
              (chat-summary-turn! b)
              ;; a newer turn starts before turn 1's judge replies
              (chat-summary-bump! b)
              ((car callbacks) "TITLE: Old turn\nDESC: Asked a question.\nSTATUS: needs-you - stale question\nTOPIC: SAME")
              (check-false! (buffer-local-value 'chat-goal-status b) "stale judge reply ignored")
              ;; fresh judge reply lands even if only STATUS parsed
              (chat-summary-turn! b)
              ((cadr callbacks) "STATUS: success - All done.")
              (check-equal! (buffer-local-value 'chat-goal-status b) 'success "status-only reply still lands")
              (check-equal! (buffer-local-value 'chat-goal-why b) "All done." "reason recorded"))))
        (lambda () (t--cs-kill! b))))))

(deftest 'window-flash-state-keeps-turn-and-goal-clean
  "window-flash--state never prints idle · running or working · running"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-flash*")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! b 'chat-turn-active #t)
          (set! *chat-row-status-memo* (list #f #f))
          (check-equal! (window-flash--state b) "working" "active fresh chat is working")
          (buffer-set-local! b 'chat-goal-status 'working)
          (check-equal! (window-flash--state b) "working" "no working · running stutter")
          (buffer-set-local! b 'chat-turn-active #f)
          (buffer-set-local! b 'chat-goal-status 'success)
          (check-equal! (window-flash--state b) "success" "idle chat shows goal status"))
        (lambda () (t--cs-kill! b))))))

(deftest 'list-stable-order-respects-section-headings
  "a row that moves between selectable section headings lands in its new section"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-sec*")))
      (unwind-protect
        (lambda ()
          (let* ((h1 '("In progress" "" "separator" "needs:working" 1 0 0 "accent" ("a")))
                 (h2 '("Done" "" "separator" "needs:done" 2 0 0 "faint" ("b" "c")))
                 (old (list h1 "a" "b" h2 "c"))
                 (now (list h1 "a" h2 "b" "c")))
            (with-stubs
              (list (list 'list-opt (lambda (buf opt)
                                      (cond ((eq? opt 'section?) (lambda (_ e) (pair? e)))
                                            ((eq? opt 'separator?) (lambda (_ e) #f))
                                            ((eq? opt 'key) (lambda (_ e) (if (pair? e) (nth 3 e) e)))
                                            (else #f)))))
              (lambda ()
                (check-equal! (list-stable-order b old now) now
                              "b moved into Done and was not pulled back into In progress")))))
        (lambda () (t--cs-kill! b))))))

(deftest 'last-summary-shows-status-block-with-next-step
  "only the last summary block carries the status block and next step; active turns and open filed questions hide it"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-card*")))
      (unwind-protect
        (lambda ()
          (let* ((s1 (list 'tag "c-summary" 'class "ag-status" 'attrs '(("kind" "status"))
                           'children (list (list 'tag "c-label" 'text "SUMMARY"))))
                 (s2 (list 'tag "c-summary" 'class "ag-status" 'attrs '(("kind" "status"))
                           'children (list (list 'tag "c-label" 'text "SUMMARY")))))
            (buffer-set-local! b 'chat-goal-status 'working)
            (buffer-set-local! b 'chat-goal-why "Tests still need a run.")
            (let* ((tree (chat-view-tree b (list s1 s2) "info" '() #f 0))
                   (tx-kids (plist-get (car tree) 'children))
                   (first-s (car tx-kids))
                   (last-s (cadr tx-kids)))
              (check-equal! (length (plist-get first-s 'children)) 1 "earlier summary has no status block")
              (check-equal! (length (plist-get last-s 'children)) 2 "last summary carries the status block")
              (let ((card (cadr (plist-get last-s 'children))))
                (check-equal! (plist-get card 'tag) "c-question" "uses question-block container")
                (check-contains! (plist-get card 'class) "ag-status-tone-working" "working tone"))
              (check-false! (find (lambda (n) (equal? (plist-get n 'tag) "c-question")) (cdr tree))
                            "no duplicate status card outside transcript"))
            ;; fallback above input when there is no summary block yet
            (let ((tree (chat-view-tree b '() "info" '() #f 0)))
              (check-true! (and (find (lambda (n) (equal? (plist-get n 'tag) "c-question")) (cdr tree)) #t)
                           "falls back above input when no summary block exists"))
            ;; active turn hides the finished-turn status block
            (buffer-set-local! b 'chat-turn-active #t)
            (check-false! (chat-view--status-block b) "active turn hides status block")
            ;; needs-you with an open filed-question block does not duplicate the question card
            (buffer-set-local! b 'chat-turn-active #f)
            (buffer-set-local! b 'chat-goal-status 'needs-you)
            (buffer-set-local! b 'chat-goal-why "Pick one")
            (buffer-set-local! b 'agent-blocks '((0 10 "filed-question" "q1" "Pick one?" ("A" "B") #f)))
            (check-false! (chat-view--status-block b) "open filed question suppresses duplicate needs-you block")
            ;; success shows Archive next step
            (buffer-set-local! b 'agent-blocks '())
            (buffer-set-local! b 'chat-goal-status 'success)
            (buffer-set-local! b 'chat-goal-why "Done.")
            (let ((card (chat-view--status-block b)))
              (check-contains! (plist-get card 'class) "ag-status-tone-success" "success tone")
              (check-contains! (value->string card) "chat-archive" "includes Archive action"))))
        (lambda () (t--cs-kill! b))))))

(deftest 'chat-observe-worked-marks-success-without-archiving
  "Worked clears observing, sets goal status to success, keeps the chat alive, and shows the Archive card"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-obs*")))
      (unwind-protect
        (lambda ()
          (let ((archived #f))
            (with-stubs
              (list (list 'agents-archive! (lambda (_b) (set! archived #t)))
                    (list 'chat-log-save! (lambda (_b) #t))
                    (list 'agents-restate! (lambda (&rest _args) #t))
                    (list 'chat-view-sync! (lambda (_b) #t)))
              (lambda ()
                (chat-observe! b "editing holds")
                (buffer-set-local! b 'chat-auto-close-armed #t)
                (check-equal! (plist-get (chat-state b) 'state) 'observing "observing state")
                (chat-observe-worked! b)
                (check-false! archived "Worked never archives the chat")
                (check-true! (buffer-known? b) "chat buffer stays alive")
                (check-false! (chat-observing b) "observing cleared")
                (check-false! (buffer-local-value 'chat-auto-close-armed b) "auto-close disarmed")
                (check-equal! (buffer-local-value 'chat-goal-status b) 'success "goal status is success")
                (check-equal! (buffer-local-value 'chat-goal-why b) "Verified: editing holds" "why records verified observation")
                (check-equal! (plist-get (chat-state b) 'state) 'done "chat-state moves to done")
                (let ((card (chat-view--status-block b)))
                  (check-contains! (plist-get card 'class) "ag-status-tone-success" "card shows success")
                  (check-contains! (value->string card) "chat-archive" "card offers Archive button")))))) 
        (lambda () (t--cs-kill! b))))))

(deftest 'done-is-the-request-and-success-is-the-goal
  "a finished request shows DONE with the goal still open: no Archive, and no auto-close"
  (lambda ()
    (let ((b (t--cs-buf "*zz-cs-done*")) (closed #f)
          (prompt (chat-summary--turn-prompt "the turn" "Fix the login")))
      (unwind-protect
        (lambda ()
          (check-contains! prompt "original goal is the first real request" "the judge is told what the goal is")
          (check-contains! prompt "done: the latest request" "and that a finished request is only done")
          (buffer-set-local! b 'chat-goal-status 'done)
          (buffer-set-local! b 'chat-goal-why "the doc is open; the model is undecided")
          (let ((card (chat-view--status-block b)))
            (check-contains! (plist-get card 'class) "ag-status-tone-done" "its own tone")
            (check-false! (string-contains? (format "~s" card) "chat-archive") "no Archive button"))
          (set! *chat-row-status-memo* (list #f #f))
          (check-equal! (chats-goal-label b) "done" "the list says done")
          (buffer-set-local! b 'chat-auto-close-armed #t)
          (with-stubs
            (list (list 'agent-slug-of (lambda (x) "zz-kid")) (list 'agent-status (lambda (s) 'idle))
                  (list 'subagent-parent (lambda (s) "zz-mum")) (list 'window-showing (lambda (x) #f))
                  (list 'chat-done--holds (lambda args '())) (list 'chat-log-save! (lambda (x) #t))
                  (list 'notifications-resolve! (lambda (x) #t)) (list 'agents-archive! (lambda (x) (set! closed x))))
            (lambda ()
              (chat-auto-close--status! b 'done "a step")
              (check-false! closed "done does not close a spawned chat")
              (chat-auto-close--status! b 'success "the goal")
              (check-equal! closed b "success does"))))
        (lambda () (t--cs-kill! b))))))
