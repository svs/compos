;;; orchestrator-test.scm -- the rules, the button and the picker of child chats
(domain! 'testing)
(effects! '(write))

(deftest 'orchestrator-mode-owns-its-prompt-and-button
  "the rules and the button come and go with the mode"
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
                    "one panel")
      (check-true! (string-contains? (value->string (chat-view-tree buf '() "info" '() #f 0)) "orch-button")
                   "the input row has the button")
      (disable-minor-mode! buf "orchestrator-mode")
      (check-equal! (prompt-buffer-parts buf) '(("test-before" "keep this section"))
                    "teardown removes only the rules")
      (check-equal! (buffer-local-value 'chat-panels buf) '() "teardown removes the button")
      (buffer-kill! buf))))

(define (zz-orch-chat! name slug)
  (test-buffer! name "hello\n")
  (buffer-set-local! name 'agent-slug slug)
  (buffer-set-local! name 'mode-name "chat-mode"))

(deftest 'orchestrator-picks-a-child-in-the-minibuffer
  "moving shows a child in the chat's window, C-g puts the chat back, RET visits the child"
  (lambda ()
    (with-frame
      (lambda (frame)
        (with-fresh-group "zz-orch-test"
          (lambda (gid)
            (unwind-protect
              (lambda ()
                (group-setting-set! gid 'subagents
                  (list (list "zz-orch-parent-slug" "live" "zz-orch-kid-a-slug" "zz-orch-kid-b-slug")))
                (zz-orch-chat! "zz-orch-parent" "zz-orch-parent-slug")
                (zz-orch-chat! "zz-orch-kid-a" "zz-orch-kid-a-slug")
                (zz-orch-chat! "zz-orch-kid-b" "zz-orch-kid-b-slug")
                (delete-other-windows!)
                (switch-to-buffer! "zz-orch-parent")
                (let ((home (active-window)))
                  (check-equal! (map car (orchestrator--candidates "zz-orch-parent"))
                                '("zz-orch-kid-a" "zz-orch-kid-b") "both open children are listed")
                  (orchestrator-pick-child! "zz-orch-parent")
                  (check-equal! (window-buffer home) "zz-orch-kid-a" "the first child shows at once")
                  (run-command "minibuffer-next-candidate")
                  (check-equal! (window-buffer home) "zz-orch-kid-b" "moving shows the next one")
                  (minibuffer-cancel!)
                  (check-equal! (window-buffer home) "zz-orch-parent" "C-g puts the chat back")
                  (orchestrator-pick-child! "zz-orch-parent")
                  (run-command "minibuffer-next-candidate")
                  (run-command "minibuffer-confirm")
                  (check-equal! (window-buffer home) "zz-orch-kid-b" "RET visits the child")
                  (check-false! (minibuffer-active?) "and the prompt is closed")))
              (lambda ()
                (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b)))
                          '("zz-orch-parent" "zz-orch-kid-a" "zz-orch-kid-b"))))))))))

(deftest 'orchestrator-child-order
  "the children that need you come first, and the closed ones do not count"
  (lambda ()
    (check-equal! (orchestrator--button-text '(("a" wait) ("b" running) ("d" done))) "chats 2 · 1 need you" "the button")
    (check-equal! (orchestrator--strip-end "end_turn: all good") "all good" "a normal end shows only the answer")
    (check-equal! (orchestrator--strip-end "error: no key") "error: no key" "another stop reason stays")
    (check-equal! (map orchestrator--rank '(wait needs_attention running stopped idle)) '(0 0 1 2 2) "the order")))
