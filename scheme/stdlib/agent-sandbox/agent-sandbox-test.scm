;;; agent-sandbox-test.scm --- an agent's shell and saves stay inside policy.
;;;
;;; The check reads an eval-scheme payload before it runs; a command the
;;; payload builds at run time is judged again by shell-command->string on
;;; its final string, against the person's words. An agent's save refuses while the buffer holds
;;; another author's unsaved edits.

(domain! 'testing)
(effects! '(write))

(deftest 'a-shell-command-built-at-run-time-meets-the-words
  "shell-command->string reads an agent's final command: a deny word refuses it, other commands run"
  (lambda ()
    (with-customs '((agent-deny ("zzsandboxno")))
      (lambda ()
        (check-false! (with-edit-author "agent:zz-sandbox-rt"
                        (lambda () (ignore-errors (lambda () (shell-command->string (string-append "zzsandbox" "no x") "/tmp")))))
                      "shell-command->string refuses it for an agent")
        (check-equal! (with-edit-author "agent:zz-sandbox-rt"
                        (lambda () (shell-command->string "echo ok" "/tmp")))
                      "ok\n" "and runs a command no word names")))))

(define (t--sandbox-buf name)
  (let ((b (test-buffer! name "")))
    (buffer-mark-saved! b)
    b))

(define (t--sandbox-refusal buf)
  (with-edit-author "agent:zz-sandbox-me"
    (lambda () (write-refusal "/tmp/zz-sandbox-never-written" buf #f))))

(deftest 'an-agent-save-refuses-another-authors-unsaved-edits
  "the refusal names whose edits they are"
  (lambda ()
    (let ((b (t--sandbox-buf "*zz-sandbox-foreign*")))
      (with-edit-author "agent:zz-sandbox-other" (lambda () (buffer-append! b "theirs")))
      (with-edit-author "agent:zz-sandbox-me" (lambda () (buffer-append! b " mine")))
      (check-equal! (unsaved-foreign-authors b "agent:zz-sandbox-me") '("agent:zz-sandbox-other")
                    "the other agent's edit is unsaved")
      (check-contains! (or (t--sandbox-refusal b) "") "agent:zz-sandbox-other" "the refusal says whose")
      (check-contains! (or (t--sandbox-refusal b) "") "agent-saves-only-its-own-edits" "and which rule")
      (buffer-kill! b))))

(deftest 'an-agent-save-of-its-own-edits-goes-through
  "edits saved before, and edits of the agent itself, refuse nothing"
  (lambda ()
    (let ((b (t--sandbox-buf "*zz-sandbox-own*")))
      (with-edit-author "user" (lambda () (buffer-append! b "saved before")))
      (buffer-mark-saved! b)
      (with-edit-author "agent:zz-sandbox-me" (lambda () (buffer-append! b " mine")))
      (check-equal! (unsaved-foreign-authors b "agent:zz-sandbox-me") '() "only the agent's own edit is unsaved")
      (check-false! (t--sandbox-refusal b) "so the save goes through")
      (buffer-kill! b))))

(deftest 'an-agent-save-refuses-the-users-unsaved-edits
  "the user's typing is another author's work"
  (lambda ()
    (let ((b (t--sandbox-buf "*zz-sandbox-user*")))
      (with-edit-author "user" (lambda () (buffer-append! b "typed")))
      (check-contains! (or (t--sandbox-refusal b) "") "the user" "the refusal names the user")
      (check-false! (with-edit-author #f (lambda () (write-refusal "/tmp/zz-sandbox-never-written" b #f)))
                    "the user's own save is not an agent's")
      (buffer-kill! b))))

(deftest 'a-shell-callback-publishes-for-the-chat-that-asked
  "an agent's shell callback runs in its chat, whatever buffer is current when the output comes, so a job: event it publishes wakes that chat"
  (lambda ()
    (let ((chat (test-buffer! "*zz-sandbox-chat*" ""))
          (other (test-buffer! "*zz-sandbox-other*" "")))
      (buffer-set-local! chat 'chat-id "chat:7:8")
      (with-stubs (list (list 'agent-sandbox--author-chat (lambda () chat))
                        (list 'agent-sandbox-wrap (lambda (cmd . _) cmd))
                        (list '%shell-command->string-builtin
                              (lambda (cmd dir k) (with-current-buffer other (lambda () (k "out"))))))
        (lambda ()
          (let ((topic #f))
            (shell-command->string "echo out" "/tmp" (lambda (out) (set! topic (event-job-topic "job:zz"))))
            (check-equal! topic "job:7-8:zz" "the callback's job: topic is the asking chat's"))))
      (check-equal! (with-current-buffer other (lambda () (event-job-topic "job:zz"))) "job:zz"
                    "outside the callback another buffer stays as it is")
      (buffer-kill! chat)
      (buffer-kill! other))))

(deftest 'a-sandboxed-command-does-not-write-the-files-that-say-what-agents-may-do
  "the profile denies the config files and every group.scm after it allows the writable folders, so the deny wins"
  (lambda ()
    (let* ((denied (agent-sandbox-denied))
           (profile (agent-sandbox-profile '("/zz/home") denied))
           (allow-at (string-index profile "(subpath \"/zz/home\")"))
           (deny-at (string-index profile "(deny file-write* (literal")))
      (check-true! (and (string? (find (lambda (d) (string-contains? d "custom.scm\")")) denied)) #t) "custom.scm is denied")
      (check-true! (and (string? (find (lambda (d) (string-contains? d "/groups/[^/]+/group\\.scm$")) denied)) #t)
                   "every group.scm is denied")
      (check-true! (and allow-at deny-at (> deny-at allow-at)) "the deny comes after the allow")
      (check-equal! (agent-sandbox--regex-quote "/a.b+c(d)") "/a\\.b\\+c\\(d\\)" "a path is quoted for the regex")
      (check-equal! (agent-sandbox-profile '("/zz") '()) (agent-sandbox-profile '("/zz"))
                    "with nothing denied the profile is as before"))))
