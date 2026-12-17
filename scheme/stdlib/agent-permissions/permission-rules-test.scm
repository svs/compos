;;; permission-rules-test.scm --- the rule engine's contract: precedence and the first migration.

(domain! 'permissions)
(effects! '(read))

(deftest 'a-new-home-gets-the-old-stores-as-rules
  "the first use migrates: the deny patterns become locked asks, the shell policy one rule per kind"
  (lambda ()
    (let ((rules (map permission-describe-rule (permission-rules))))
      (check-true! (member "ask text \\bdeploy\\b everywhere (locked)" rules)
                   (string-append "a deny pattern is a locked ask; the rules: " (value->string rules)))
      (check-true! (pair? (filter (lambda (r) (and (equal? (plist-get r 'selector) (list 'kind 'shell 'domain "read"))
                                                   (equal? (plist-get r 'scope) 'everywhere)
                                                   (equal? (plist-get r 'by) "migration")))
                                  (permission-rules)))
                   "the shell policy gives each kind a rule"))))

(deftest 'the-most-specific-rule-wins
  "function over domain, narrow deny over wide allow, narrow scope over wide"
  (lambda ()
    (let* ((g "grp:zz-perm") (ctx (list 'group g 'chat "chat:zz-perm" 'task #f))
           (ids (list (permission-rule-add! (list 'kind 'call 'domain "writing" 'effect "write") (list 'group g) 'allow "test")
                      (permission-rule-add! (list 'function "todo-handover!") (list 'group g) 'ask "test")
                      (permission-rule-add! (list 'kind 'shell 'domain "read") (list 'chat "chat:zz-perm") 'allow "test")
                      (permission-rule-add! (list 'kind 'shell) (list 'chat "chat:zz-perm") 'allow "test")
                      (permission-rule-add! (list 'kind 'shell 'function "rm*") (list 'group g) 'deny "test")))
           (gives (lambda (a) (let ((r (permission-decide a ctx))) (and r (plist-get r 'gives))))))
      (check-equal! (gives (permission-call-action "todo-create" #f)) 'allow "a write in the domain runs")
      (check-equal! (gives (permission-call-action "todo-handover!" #f)) 'ask "its exception asks")
      (check-equal! (gives (permission-shell-action "ls" 'read)) 'allow "the chat's rule for the same kind beats the policy")
      (check-false! (equal? (gives (permission-shell-action "mix compile" 'edit)) 'allow)
                    "a wider chat rule loses to the policy's kind rule: the selector counts before the scope")
      (check-equal! (gives (permission-shell-action "rm x" 'edit)) 'deny "a narrow deny beats a wide allow")
      (for-each (lambda (id) (permission-rule-remove! id)) ids))))

(deftest 'a-function-reached-without-its-name-is-checked-when-it-is-called
  "the read pass sees a name passed as a value; the call gate refuses one the eval builds at run time"
  (lambda ()
    (let* ((ctx (list 'group "grp:zz-gate" 'chat "chat:zz-gate" 'task #f))
           (rid (permission-rule-add! (list 'function "buffer-kill!") (list 'chat "chat:zz-gate") 'ask "test"))
           (gate (permission-call-gate ctx))
           (named (lambda (code) (map (lambda (n) (permission-call-action n #f)) (mcp-proxy--refs (scheme-read code))))))
      (buffer-create "zz-gate-probe")
      (check-equal! (car (permission-decide-all (named "(map buffer-kill! (list 1))") ctx)) 'ask
                    "a function passed to map asks before the eval runs")
      (check-false! (with-call-gate gate '()
                      (lambda () (ignore-errors (lambda () (eval (list (string->symbol "buffer-kill!") "zz-gate-probe")) #t))))
                    "a name built at run time is refused when it is looked up")
      (check-true! (buffer-exists? "zz-gate-probe") "and the buffer is still there")
      (with-call-gate '() (list "buffer-kill!") (lambda () (buffer-kill! "zz-gate-probe")))
      (check-false! (buffer-exists? "zz-gate-probe") "an approved call runs")
      (check-false! (call-gate-armed?) "and the gate is off after")
      (permission-rule-remove! rid))))

;;; --- words ----------------------------------------------------------------

(deftest 'a-word-names-a-tool-a-server-or-the-start-of-a-command
  "a word matches a call by its name, its server, the server's tool, or the first words of its shell command"
  (lambda ()
    (let ((m (lambda (w a) (permission--selector-match? (list 'word w) a))))
      (check-true! (m "git" (permission-shell-action "git status" #f)) "the first word of a command")
      (check-true! (m "git push" (permission-shell-action "git push origin main" #f)) "the first words")
      (check-false! (m "git push" (permission-shell-action "git pull" #f)) "other words")
      (check-false! (m "push" (permission-shell-action "git push" #f)) "a word in the middle names nothing")
      (check-true! (m "git" (permission-shell-action "GIT_DIR=x git log" #f)) "past an assignment")
      (check-true! (m "zzsrv" (permission-tool-action "mcp__zzsrv__make_it" #f)) "every tool of a server")
      (check-true! (m "zzsrv.make_it" (permission-tool-action "mcp__zzsrv__make_it" #f)) "one tool of a server")
      (check-false! (m "zzsrv.other" (permission-tool-action "mcp__zzsrv__make_it" #f)) "another tool")
      (check-true! (m "buffer-kill!" (permission-call-action "buffer-kill!" #f)) "a Scheme function"))))

(deftest 'a-shell-line-is-one-action-per-command
  "the line splits at && || ; | outside quotes; a substitution or a redirect into a file is opaque"
  (lambda ()
    (check-equal! (permission-shell-parts "cd x && git push; echo 'a;b' | wc -l")
                  '("cd x" "git push" "echo 'a;b'" "wc -l") "four commands")
    (check-equal! (permission-shell-parts "make 2>&1 >/dev/null") '("make 2>&1 >/dev/null") "a redirect separates nothing")
    (check-equal! (length (permission-shell-actions "a || b" #f)) 2 "one action per command")
    (check-true! (permission-shell-opaque? "echo $(rm -rf x)") "a substitution")
    (check-true! (permission-shell-opaque? "echo x > ~/.bashrc") "a redirect into a file")
    (check-false! (permission-shell-opaque? "make 2>&1 >/dev/null") "a redirect to /dev/null")
    (check-false! (permission-shell-opaque? "echo '$(x)'") "quoted text")))

(deftest 'the-longer-word-wins-and-a-group-word-beats-the-same-word-everywhere
  "git push asks though the group allows git; the group's word beats the same word in init.scm; a tool's word beats its server's"
  (lambda ()
    (let* ((g "grp:zz-words") (ctx (list 'group g 'chat #f 'task #f))
           (gives (lambda (a) (let ((r (permission-decide a ctx))) (and r (plist-get r 'gives))))))
      (with-customs '((agent-allow ()) (agent-judge ()) (agent-ask ("zzgit push" "zzsame")) (agent-deny ("zzrm -rf")))
        (lambda ()
          (with-stubs
            (list (list 'group-setting (lambda (gid key)
                                         (and (equal? gid g)
                                              (cond ((equal? key 'allow) '("zzgit" "zzrm" "zzsrv" "zzsame"))
                                                    ((equal? key 'judge) '("zzsrv.send"))
                                                    (else #f))))))
            (lambda ()
              (check-equal! (gives (permission-shell-action "zzgit status" #f)) 'allow "the group allows zzgit")
              (check-equal! (gives (permission-shell-action "zzgit push origin" #f)) 'ask "the longer word asks")
              (check-equal! (gives (permission-shell-action "zzrm -rf /" #f)) 'deny "the longer word denies")
              (check-equal! (gives (permission-shell-action "zzsame x" #f)) 'allow "the group beats init.scm")
              (check-equal! (gives (permission-tool-action "mcp__zzsrv__read" #f)) 'allow "the server's word")
              (check-equal! (gives (permission-tool-action "mcp__zzsrv__send" #f)) 'judge "the tool's word beats it")
              (check-false! (permission-decide (permission-shell-action "zzgit status" #f) (list 'group #f 'chat #f 'task #f))
                            "a chat in no group: the group's words do not hold"))))))))

(deftest 'a-pattern-counts-the-words-it-names
  "a text pattern ranks by the words it names, so the default ask of git push beats an allow of git"
  (lambda ()
    (check-equal! (permission--pattern-reach "(?<!jj[-_ ])git[-_ ]+push") 2 "lookbehind and separator")
    (check-equal! (permission--pattern-reach "git[-_ ]+(checkout|restore)") 2 "an alternation is one word")
    (check-equal! (permission--pattern-reach "rm[-_ ]+-[a-z]*[rf]") 2 "a flag is a word")
    (check-equal! (permission--pattern-reach "\\bpublish\\b") 1 "a word boundary")))
