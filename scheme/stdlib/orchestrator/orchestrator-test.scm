;;; orchestrator-test.scm -- the rules and the board follow the mode
(domain! 'testing)
(effects! '(write))

(deftest 'orchestrator-mode-owns-its-prompt-and-board
  "the rules and the board come and go with the mode"
  (lambda ()
    (let ((buf (buffer-create " *orchestrator-mode-test*")))
      (prompt-part-set! buf "test-before" "keep this section")
      (enable-minor-mode! buf "orchestrator-mode")
      (enable-minor-mode! buf "orchestrator-mode")
      (check-equal! (map car (prompt-buffer-parts buf)) '("test-before" "orchestrator")
                    "setup keeps the order and adds one section")
      (check-equal! (cadr (assoc "orchestrator" (chat-live-system-prompt-parts buf #t)))
                    orchestrator-prompt "direct turns receive the rules")
      (check-equal! (cadr (assoc "orchestrator" (agent-live-system-prompt-parts (list 'buffer buf))))
                    orchestrator-prompt "ACP and inline sessions receive the rules")
      (check-equal! (map car (buffer-local-value 'chat-panels buf)) '("orchestrator")
                    "one board")
      (check-true! (string-contains? (value->string (chat-view-tree buf '() "info" '() #f 0)) "orch-board")
                   "the chat draws the board")
      (disable-minor-mode! buf "orchestrator-mode")
      (check-equal! (prompt-buffer-parts buf) '(("test-before" "keep this section"))
                    "teardown removes only the rules")
      (check-equal! (buffer-local-value 'chat-panels buf) '() "teardown removes the board")
      (buffer-kill! buf))))

(deftest 'orchestrator-board-order
  "the children that need you come first, and the closed ones are only counted"
  (lambda ()
    (check-equal! (orchestrator--strip-end "end_turn: all good") "all good" "a normal end shows only the answer")
    (check-equal! (orchestrator--strip-end "error: no key") "error: no key" "another stop reason stays")
    (check-equal! (map orchestrator--rank '(wait needs_attention running stopped idle)) '(0 0 1 2 2) "the order")
    (check-equal! (orchestrator--summary '(("a" wait) ("b" running) ("c" stopped) ("d" done) ("e" done)))
                  "1 need you · 1 working · 1 to check · 2 done" "the counts")))
