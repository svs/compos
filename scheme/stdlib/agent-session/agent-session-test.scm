;;; agent-session-test.scm --- queued messages: preview, walk, delete one.
;;;
;;; A message sent mid-turn is queued, not run, and shows as a muted row
;;; above the input (chat-view-tree, 'chat-queued). Up on an empty draft
;;; used to skip straight past those rows into the chat's own sent
;;; history, so the only way to see or drop one was chat-unqueue guessing
;;; "the newest" blind. Up now walks the queued rows first, newest to
;;; oldest, then falls through into sent history; chat-unqueue removes
;;; whichever row that walk is standing on.

(domain! 'testing)
(effects! '(read))

(define t--as-buf "*zz-agent-session*")

(define (t--as-chat! queued)
  (test-buffer! t--as-buf "transcript\n")
  (buffer-set-local! t--as-buf 'mode-name "chat-mode")
  (buffer-set-local! t--as-buf 'render-mode "agent")
  (buffer-set-local! t--as-buf 'agent-saved-mark (buffer-size t--as-buf))
  (buffer-set-local! t--as-buf 'chat-history-ring '())
  (chat-history-reset! t--as-buf)
  (buffer-set-local! t--as-buf 'chat-queued-walk #f)
  (buffer-set-local! t--as-buf 'chat-queued (if (null? queued) #f queued))
  t--as-buf)

(effects! '(write))

(deftest 'up-on-an-empty-draft-previews-the-newest-queued-row-first
  "queued rows sit closer to the input than sent history does"
  (lambda ()
    (let ((buf (t--as-chat! (list "first queued" "second queued"))))
      (with-current-buffer buf
        (lambda ()
          (end-of-buffer!)
          (run-command "chat-history-previous")
          (check-equal! (chat-input-text buf) "second queued" "the newest queued row shows first")
          (run-command "chat-history-previous")
          (check-equal! (chat-input-text buf) "first queued" "then the older one")
          (run-command "chat-history-next")
          (check-equal! (chat-input-text buf) "second queued" "down walks back toward the input")
          (run-command "chat-history-next")
          (check-equal! (chat-input-text buf) "" "and returns to the empty draft")))
      (buffer-kill! buf))))

(deftest 'a-typed-draft-is-not-hijacked-by-the-queue
  "the walk only opens on an empty draft, never over what you are typing"
  (lambda ()
    (let ((buf (t--as-chat! (list "queued"))))
      (with-current-buffer buf
        (lambda ()
          (buffer-append! buf "not sent yet")
          (end-of-buffer!)
          (run-command "chat-history-previous")
          (check-equal! (chat-input-text buf) "not sent yet"
                        "typing in progress stays put, queued or not")))
      (buffer-kill! buf))))

(deftest 'chat-unqueue-drops-the-row-the-walk-is-standing-on
  "not always the newest -- whichever row Up left you looking at"
  (lambda ()
    (let ((buf (t--as-chat! (list "first queued" "second queued"))))
      (with-current-buffer buf
        (lambda ()
          (end-of-buffer!)
          (run-command "chat-history-previous")
          (run-command "chat-history-previous")
          (check-equal! (chat-input-text buf) "first queued" "standing on the older row")
          (run-command "chat-unqueue")
          (check-equal! (buffer-local-value 'chat-queued buf) (list "second queued")
                        "only that row left the queue")
          (check-equal! (chat-input-text buf) "first queued"
                        "and it landed back in the input, ready to edit or resend")
          (check-false! (buffer-local-value 'chat-queued-walk buf) "the walk ends: there is nothing left to stand on")))
      (buffer-kill! buf))))

(deftest 'chat-unqueue-without-a-walk-takes-the-newest
  "the un-walked default matches what chat-unqueue always did"
  (lambda ()
    (let ((buf (t--as-chat! (list "older" "newer"))))
      (with-current-buffer buf
        (lambda ()
          (run-command "chat-unqueue")
          (check-equal! (buffer-local-value 'chat-queued buf) (list "older") "the newest left")
          (check-equal! (chat-input-text buf) "newer" "and came back to the input")))
      (buffer-kill! buf))))

(deftest 'chat-unqueue-with-nothing-queued-says-so
  "no crash, no silent no-op -- a message names the empty queue"
  (lambda ()
    (let ((buf (t--as-chat! '())))
      (with-current-buffer buf
        (lambda ()
          (run-command "chat-unqueue")
          (check-equal! (chat-input-text buf) "" "nothing changed in the input")))
      (buffer-kill! buf))))

(deftest 'a-chat-in-an-attached-frame-comes-back-at-the-bottom
  "a frame attach clears the reader's old place, so the chat follows its newest message"
  (lambda ()
    (let ((buf (t--as-chat! '())))
      (with-frame-windows (lambda () (switch-to-buffer! buf)))
      (buffer-set-local! buf 'follow-place '(#t 120 2 7))
      (buffer-set-local! buf 'follow-seq 3)
      (chat-frame-to-bottom!)
      (check-equal! (buffer-local-value 'follow-place buf) #f "the old place is gone")
      (check-equal! (buffer-local-value 'follow-seq buf) 4 "the view gets the token to follow again")
      (buffer-kill! buf))))

(deftest 'following-again-closes-the-revealed-blocks
  "back at the bottom, the transcript window draws only its first budget again"
  (lambda ()
    (let ((buf (t--as-chat! '())))
      (buffer-set-local! buf 'chat-view-reveal 3)
      (chat-follow-again! buf)
      (check-equal! (buffer-local-value 'chat-view-reveal buf) #f "the reveals are gone")
      (buffer-kill! buf))))

(deftest 'programmatic-continuations-retain-agent-authorship
  "plain callback output is an agent notice on delivery, queueing and replay"
  (lambda ()
    (let ((buf (t--as-chat! '()))
          (sent #f))
      (buffer-set-local! buf 'agent-slug "zz-agent-origin")
      (with-stubs
        (list (list 'agent-status (lambda (slug) 'idle))
              (list 'agent-send-msg! (lambda (slug text) (set! sent text))))
        (lambda ()
          (agent-continue! buf "Focused rewrite tests completed:\n6 tests, 0 failures")
          (check-equal! sent "[agent] Focused rewrite tests completed:\n6 tests, 0 failures"
                        "the source envelope enters before either connector")
          (for-each
            (lambda (kind)
              (let ((view (chat-view-block buf (list 0 0 kind sent) '())))
                (check-equal! (plist-get view 'tag) "details" "machine output starts collapsed")
                (check-equal! (plist-get view 'attrs)
                              '(("author" "agent") ("kind" "event") ("source" "agent"))
                              "queued and delivered output never claims human authorship")))
            '("user" "queued"))
          (let* ((turns (chat-parse-transcript
                         (string-append "\n### You\n\n" sent "\n\n### Assistant\n\nAcknowledged.\n")))
                 (text (cadr (car turns))))
            (check-true! (chat-view--agent-notice? text) "the saved transcript retains the envelope")
            (check-equal! (plist-get (chat-view-block buf (list 0 0 "user" text) '()) 'tag)
                          "details" "a restored turn remains collapsed"))
          (for-each
            (lambda (text)
              (agent-continue! buf text)
              (check-equal! sent text "existing source envelopes are not nested"))
            '("[event] listener notice" "[subagent child] done" "[agent] callback notice"))
          (agent-wake! buf 'hook "a file changed")
          (check-equal! sent "[hook] a file changed" "a named source rides in the envelope")
          (check-equal! (plist-get (chat-view-block buf (list 0 0 "user" sent) '()) 'tag)
                        "details" "every source folds as a notice")
          (check-false! (agent-wake-source "[note] typed by the user") "an unknown bracket is the user's text")))
      (buffer-kill! buf))))

(deftest 'a-failed-background-callback-wakes-the-chat-that-started-it
  "the error, the callback and its unpublished topic reach the chat; other buffers stay quiet"
  (lambda ()
    (let ((buf (t--as-chat! '()))
          (sent #f))
      (buffer-set-local! buf 'agent-slug "zz-agent-origin")
      (with-stubs
        (list (list 'agent-status (lambda (slug) 'idle))
              (list 'agent-send-msg! (lambda (slug text) (set! sent text))))
        (lambda ()
          (callback-error-report! buf "apply (report rows)" "max: no arguments" "job:drive")
          (check-equal! sent
                        "[callback] a background callback you started failed: max: no arguments\ncallback: apply (report rows)\nits event topic: job:drive"
                        "the chat hears the error, the callback and the topic")
          (check-equal! (agent-wake-source sent) "callback" "it folds as a callback notice")
          (set! sent #f)
          (callback-error-report! "*scratch*" "apply (x)" "boom" #f)
          (check-false! sent "a buffer that is not a chat wakes nobody")))
      (buffer-kill! buf))))

(deftest 'typed-messages-stay-human-while-agent-notices-fold
  "ordinary human input retains its label and an agent body remains expandable"
  (lambda ()
    (let ((buf (t--as-chat! '())))
      (check-equal! (plist-get (chat-view-block buf (list 0 0 "user" "please rewrite this") '()) 'tag)
                    "c-user" "typed input stays human")
      (let* ((text "[agent] Tests completed\n6 tests, 0 failures")
             (view (chat-view-block buf (list 0 0 "user" text) '()))
             (children (plist-get view 'children)))
        (check-equal! (plist-get (car children) 'text) "Agent · Tests completed"
                      "the summary names the machine source")
        (check-equal! (plist-get (cadr children) 'text) "Tests completed\n6 tests, 0 failures"
                      "the complete output remains available on expansion"))
      (buffer-kill! buf))))


(deftest 'execute-star-spawn-shows-in-no-window
  "a spawned chat is quiet in every frame until someone shows it"
  (lambda ()
    (let ((made #f))
      (with-stubs (list (list 'chat-attach-agent!
                              (lambda (buf c &optional m o)
                                (set! made buf)
                                (buffer-set-local! buf 'agent-slug "zz-exec-slug")
                                "zz-exec-slug")))
        (lambda () (execute* "" (list 'title "zz exec spawn" 'notify #f))))
      (check-true! (buffer-context-only? made) "panes leaves it out until a show promotes it")
      (check-false! (member made (map cadr (with-frame-windows (lambda () (window-list-all)))))
                    "no window shows it")
      (buffer-kill! made))))

(define (t--exec-spawn spawner)
  (let ((made #f))
    (with-stubs (list (list 'subagent-spawner (lambda () spawner))
                      (list 'subagent-record! (lambda (p c) #f))
                      (list 'chat-attach-agent!
                            (lambda (buf c &optional m o)
                              (set! made buf)
                              (buffer-set-local! buf 'agent-slug "zz-exec-slug")
                              "zz-exec-slug")))
      (lambda () (execute* "" (list 'title "zz exec kind" 'notify #f))))
    (chat-quiet--list!)
    made))

(deftest 'execute-star-from-a-person-is-listed-after-the-command
  "no window, and in the chat lists once the command ends"
  (lambda ()
    (let ((made (t--exec-spawn #f)))
      (check-false! (buffer-context-only? made) "listed")
      (check-false! (member made (map cadr (with-frame-windows (lambda () (window-list-all))))) "no window")
      (buffer-kill! made))))

(deftest 'execute-star-from-an-agent-stays-out-of-the-lists
  "an agent's spawn is hidden until . or a show asks for it"
  (lambda ()
    (let ((made (t--exec-spawn "zz-parent")))
      (check-true! (buffer-context-only? made) "hidden after the command")
      (buffer-kill! made))))


(deftest 'a-chat-s-own-job-result-is-not-outsider-text
  "the result of the chat's own job: does not mark the turn; any other event does"
  (lambda ()
    (check-equal! (agent-own-job-event? "[event] What you were listening for arrived: tests\njob:tests done\n\n3 failures") #t
                  "a job: result is the chat's own")
    (check-equal! (agent-own-job-event? "[event] What you were listening for arrived: reply\nwhatsapp:123 received\n\njob:tests done") #f
                  "job: in the data of another topic does not count")
    (check-equal! (agent-own-job-event? "[event] fallback\ntime:l179 \n") #t "a timed wake-up the chat set")
    (check-equal! (agent-own-job-event? "[event] hold\nholds released\n\n(id hold-1)") #t "a hold released")
    (check-equal! (agent-own-job-event? "[event] mail\nmail:svs received\n\nhi") #f "mail is outside")
    (check-equal! (agent-own-job-event? "[event] deploy\nrelease hot-deployed\n\nvidura now runs abc") #t "a deploy the chat ran")
    (check-equal! (agent-own-job-event? "[event] one line") #f "no topic line")))

(deftest 'queued-send-clears-input-before-syncing-view
  "if redrawing a queued row fails, the input still clears so the next blank send does not duplicate it"
  (lambda ()
    (let ((buf (t--as-chat! '())))
      (buffer-set-local! buf 'agent-slug "zz-queue-clear")
      (with-current-buffer buf
        (lambda ()
          (buffer-append! buf "hello?")
          (end-of-buffer!)
          (with-stubs
            (list (list 'agent-status (lambda (slug) 'running))
                  (list 'agent-buf (lambda (slug) buf))
                  (list 'agent-send-msg! (lambda (slug text) 'queued))
                  (list 'chat-view-sync! (lambda (b) (error "zz sync boom"))))
            (lambda ()
              (let ((res (try-call (lambda () (run-command "agent-send")))))
                (check-equal! (car res) 'error "the view error still surfaces")
                (check-equal! (chat-input-text buf) "" "the input already cleared")
                (check-equal! (buffer-local-value 'chat-queued buf) '("hello?") "the queue holds the message once"))))))
      (buffer-kill! buf))))

;; C-g and ESC put a chat in the movement state. A chat is a place you type:
;; SPC types a space there in either state, and never leads the menu bar.
(deftest 'chat-quit-enters-the-movement-state
  "keyboard-quit in a chat leaves the editing state, and SPC still types"
  (lambda ()
    (let ((buf "*zz-chat-window*"))
      (test-buffer! buf "")
      (with-current-buffer buf (lambda () (set-mode! "chat-mode")))
      (editing-state-on! buf)
      (check-false! (menu-bar-leader? buf) "a chat you type in types SPC")
      ;; the post-command step a key press runs after the command
      (with-current-buffer buf (lambda () (run-command "keyboard-quit") (editing--after-command! "keyboard-quit")))
      (check-false! (editing-state? buf) "the quit leaves the editing state")
      (check-false! (menu-bar-leader? buf) "SPC still types there")
      (check-equal! (keymap-lookup "chat-mode-map" "SPC") "self-insert-command" "as a space")
      (buffer-kill! buf))))

(deftest 'chat-auto-continue-runs-as-agent-action-and-respects-guards
  "auto-continue fires via agent-continue! (agent action, not user input), stops on no-tool nudge replies, caps consecutive runs, and skips cancelled turns, listeners, and pending permissions"
  (lambda ()
    (let ((buf (t--as-chat! '()))
          (calls '())
          (user-calls 0)
          (listeners '())
          (perm #f))
      (buffer-set-local! buf 'agent-slug "zz-ac-slug")
      (buffer-set-local! buf 'chat-id "chat:zz:ac")
      (unwind-protect
        (lambda ()
          (with-stubs
            (list (list 'agent-status (lambda (_s) 'idle))
                  (list 'agent-info (lambda (_s) (if perm '(permission (rpc-id 1)) '())))
                  (list 'agent-listeners (lambda (&optional _b) listeners))
                  (list 'questions-of-chat (lambda (_id) '()))
                  (list 'chat-continue! (lambda (_b) (set! user-calls (+ user-calls 1))))
                  (list 'agent-continue! (lambda (_b note) (set! calls (append calls (list note))))))
            (lambda ()
              ;; cancelled or failed turn does not arm auto-continue
              (chat-auto-continue--turn-end! buf #t "cancelled")
              (chat-auto-continue--status! buf 'working "still open")
              (check-equal! (length calls) 0 "cancelled turn does not auto-continue")
              (chat-auto-continue--turn-end! buf #f "error")
              (chat-auto-continue--status! buf 'working "still open")
              (check-equal! (length calls) 0 "failed turn does not auto-continue")
              ;; active listener holds auto-continue
              (set! listeners '((id "l1")))
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "waiting")
              (check-equal! (length calls) 0 "active listener blocks auto-continue")
              (set! listeners '())
              ;; pending permission holds auto-continue
              (set! perm #t)
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "waiting")
              (check-equal! (length calls) 0 "pending permission blocks auto-continue")
              (set! perm #f)
              ;; clean turns fire via agent-continue! up to chat-auto-continue-max (2), then stop
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "tests still need a run")
              (check-equal! (length calls) 1 "first auto-continue runs as agent action")
              (check-equal! (car calls) "Continue: tests still need a run" "carries judge reason")
              (check-equal! user-calls 0 "never impersonates user via chat-continue!")
              ;; firing disarmed this turn, so a duplicate status does not fire twice
              (chat-auto-continue--status! buf 'working "duplicate")
              (check-equal! (length calls) 1 "disarmed after firing once")
              ;; if an [agent] continue reply ran zero tools, stop immediately
              (buffer-set-local! buf 'chat-wire-turns
                (list (list 'role "assistant" 'blocks (list (list "text" "Nothing left to do.")))
                      (list 'role "user" 'blocks (list (list "text" "[agent] Continue: tests still need a run")))))
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "still thinks working")
              (check-equal! (length calls) 1 "stops when [agent] nudge produced no tool calls")
              ;; clear wire turns and confirm normal second auto-continue + cap
              (buffer-set-local! buf 'chat-wire-turns '())
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "step 2")
              (check-equal! (length calls) 2 "second auto-continue runs")
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "step 3")
              (check-equal! (length calls) 2 "third consecutive auto-continue stops at cap")
              ;; non-working status resets the counter
              (chat-auto-continue--status! buf 'needs-you "asking user")
              (check-equal! (buffer-local-value 'chat-auto-continue-count buf) 0 "non-working resets count")
              (chat-auto-continue--turn-end! buf #t "end_turn")
              (chat-auto-continue--status! buf 'working "fresh")
              (check-equal! (length calls) 3 "runs again after reset")
              ;; [agent] Continue renders as author=agent notice, not a YOU user bubble
              (let ((node (chat-view--agent-notice "[agent] Continue: step 2")))
                (check-equal! (cadr (assoc "author" (plist-get node 'attrs))) "agent"
                              "renders as an agent action notice")))))
        (lambda () (buffer-kill! buf))))))

(deftest 'chat-summary-turn-passage-keeps-ending-and-includes-done-earlier
  "long replies keep their ending, tools appear before prose, wakes are labeled cleanly, and DONE EARLIER carries prior summaries"
  (lambda ()
    (let* ((buf (t--as-chat! '()))
           (filler (apply string-append (make-list 70 "middle details about the design. ")))
           (reply (string-append "Opening answer. " filler "Should I start building Tier 1 now?")))
      (unwind-protect
        (lambda ()
          (buffer-set-local! buf 'chat-summary-log
            (list (list 2 "Built Tier 1 security-gate.scm and passed 5 suites." 'success "done")
                  (list 1 "Turned off chat-trust marking." 'success "done")))
          (buffer-set-local! buf 'chat-wire-turns
            (list
              (list 'role "assistant" 'blocks (list (list "text" reply)))
              (list 'role "assistant" 'blocks (list (list "tool-use" "c1" "eval-scheme-read") (list "tool-result" "c1")))
              (list 'role "user" 'blocks (list (list "text" "[agent] Continue: check")))
              (list 'role "user" 'blocks (list (list "text" "Design the paranoid gate")))))
          (let* ((passage (chat-summary--turn-passage buf))
                 (tool-pos (string-index passage "The assistant ran eval-scheme-read, then replied:"))
                 (open-pos (string-index passage "Opening answer."))
                 (end-pos (string-index passage "Should I start building Tier 1 now?"))
                 (brief (chat-summary--brief buf))
                 (done (chat-summary--recent-done buf))
                 (prompt (chat-summary--turn-prompt passage brief "security" done)))
            (check-true! (and tool-pos #t) "tools line states the tool ran before the reply")
            (check-true! (and open-pos (< tool-pos open-pos)) "tools appear before reply prose")
            (check-true! (and end-pos #t) "closing question survives middle clipping")
            (check-contains! passage "System wake: [agent] Continue: check" "programmatic wake is not labeled The person asked")
            (check-equal! brief "Design the paranoid gate" "[agent] wakes do not pollute brief")
            (check-contains! prompt "DONE EARLIER:" "prompt carries prior completed work")
            (check-contains! prompt "Built Tier 1 security-gate.scm" "judge sees earlier finished tasks")))
        (lambda () (buffer-kill! buf))))))
