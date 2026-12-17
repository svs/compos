;;; permission-rules-test.scm --- the rule engine's contract: precedence, the stores and the migration.

(domain! 'permissions)
(effects! '(read))

(define (t--prule sel scope gives)
  "a rule as a store keeps it, for a test that passes rules in the context"
  (list 'id (string-append "t-" (substring (content-hash (value->string (list sel scope gives))) 0 10))
        'selector sel 'scope scope 'gives gives 'by "test" 'why "test" 'expires #f))

(define (t--default-ask)
  (append (map (lambda (p) (list 'text p)) *permission-deny-patterns*) '((effect "destroy") (effect "spend"))))

(deftest 'the-default-asks-before-a-command-that-cannot-be-taken-back
  "agent-ask holds the old deny patterns and the destroy and spend effects"
  (lambda ()
    (with-customs (list (list 'agent-allow '()) (list 'agent-judge '()) (list 'agent-ask (t--default-ask)) (list 'agent-deny '()))
      (lambda ()
        (let* ((ctx (list 'group #f 'chat #f 'task #f))
               (gives (lambda (a) (let ((r (permission-decide a ctx))) (and r (plist-get r 'gives))))))
          (check-equal! (gives (permission-shell-action "deploy now")) 'ask "a deploy asks")
          (check-equal! (gives (permission-shell-action "git push origin main")) 'ask "a git push asks")
          (check-false! (gives (permission-shell-action "jj git push")) "a push through jj does not")
          (check-false! (gives (permission-shell-action "git status")) "a read of git does not"))))))

(deftest 'the-old-rules-file-moves-into-the-words-and-the-chats
  "each rule goes to the store of its scope, a seed is a default now, a pass and a shell kind go nowhere"
  (lambda ()
    (let* ((dir (compos-temp-dir))
           (f (string-append dir "/zz-permission-rules.sexp"))
           (saved '())
           (rules (list (list 'id "r1" 'selector '(text "\\bdeploy\\b") 'scope 'everywhere 'gives 'ask
                              'by "migration" 'why "was *permission-deny-patterns*" 'lock #t)
                        (list 'id "r2" 'selector '(word "zzgh") 'scope 'everywhere 'gives 'allow 'by "user" 'why "card")
                        (list 'id "r3" 'selector '(function "zz-make!") 'scope '(group "grp:zz-mig") 'gives 'notify
                              'by "user" 'why "card")
                        (list 'id "r4" 'selector '(kind shell domain "files") 'scope 'everywhere 'gives 'allow
                              'by "user" 'why "card")
                        (list 'id "r5" 'selector '(word "zzpass") 'scope '(chat "chat:zz-gone") 'gives 'allow
                              'by "card" 'why "card" 'expires '(turns "chat:zz-gone" 3))
                        (list 'id "r6" 'selector '(word "zzlost") 'scope '(chat "chat:zz-gone") 'gives 'allow
                              'by "card" 'why "card"))))
      ;; the old file: a comment, then one rule per line
      (write-file! f (string-append ";; permission rules\n" (string-join (map value->string rules) "\n") "\n"))
      (with-stubs
        (list (list 'permission-rules-file (lambda () f))
              (list 'customize-save! (lambda (name v) (set! saved (cons (list name v) saved))))
              (list 'group-config-set! (lambda (g k v) (set! saved (cons (list g k v) saved)))))
        (lambda ()
          (with-customs (list (list 'agent-allow '()) (list 'agent-judge '()) (list 'agent-ask '()) (list 'agent-deny '()))
            (lambda ()
              (let ((lines (permission-rules-migrate!)))
                (check-equal! (length lines) 6 (string-append "one line per rule: " (value->string lines)))
                (check-true! (string-prefix? "a default now" (nth 0 lines)) "a seed is a default now")
                (check-true! (string-prefix? "moved" (nth 1 lines)) "a word everywhere moves")
                (check-true! (member (list 'agent-allow '("zzgh")) saved) "into agent-allow")
                (check-true! (member (list "grp:zz-mig" 'allow '("zz-make!")) saved)
                             (string-append "a notify of a group is an allow in its group.scm: " (value->string saved)))
                (check-true! (string-prefix? "dropped" (nth 3 lines)) "a shell kind goes nowhere")
                (check-true! (string-prefix? "dropped" (nth 4 lines)) "a pass goes nowhere")
                (check-true! (string-prefix? "dropped" (nth 5 lines)) "a chat that is not here keeps nothing")
                (check-false! (file-exists? f) "the old file is gone")
                (check-true! (file-exists? (string-append f ".migrated")) "the .migrated file says where each went")
                (check-equal! (permission-rules-migrate!) '() "a second run finds nothing to move"))))))
      (delete-file! (string-append f ".migrated")))))

(deftest 'the-most-specific-rule-wins
  "function over domain, narrow deny over wide allow, narrow scope over wide"
  (lambda ()
    (let* ((g "grp:zz-perm")
           (ctx (list 'group g 'chat "chat:zz-perm" 'task #f
                      'chat-rules (list (t--prule (list 'kind 'call 'domain "writing" 'effect "write") (list 'group g) 'allow)
                                        (t--prule (list 'function "todo-handover!") (list 'group g) 'ask)
                                        (t--prule (list 'kind 'shell 'function "zzls") (list 'chat "chat:zz-perm") 'allow)
                                        (t--prule (list 'kind 'shell 'function "zzmix*") 'everywhere 'ask)
                                        (t--prule (list 'kind 'shell) (list 'chat "chat:zz-perm") 'allow)
                                        (t--prule (list 'kind 'shell 'function "rm*") (list 'group g) 'deny))))
           (gives (lambda (a) (let ((r (permission-decide a ctx))) (and r (plist-get r 'gives))))))
      (check-equal! (gives (permission-call-action "todo-create" #f)) 'allow "a write in the domain runs")
      (check-equal! (gives (permission-call-action "todo-handover!" #f)) 'ask "its exception asks")
      (check-equal! (gives (permission-shell-action "zzls -la")) 'allow "the chat's rule for the command")
      (check-equal! (gives (permission-shell-action "zzmix compile")) 'ask
                    "a wider chat rule loses to a narrower rule everywhere: the selector counts before the scope")
      (check-equal! (gives (permission-shell-action "rm x")) 'deny "a narrow deny beats a wide allow"))))

(deftest 'a-rule-goes-into-the-store-of-its-scope
  "everywhere into agent-allow and its kin, a group into its group.scm, a chat into the chat; a remove takes it back out"
  (lambda ()
    (let ((buf (buffer-create "*zz-perm-store*")) (saved '()))
      (buffer-set-local! buf 'chat-id "chat:zz-store")
      (with-customs (list (list 'agent-allow '()) (list 'agent-judge '()) (list 'agent-ask '()) (list 'agent-deny '()))
        (lambda ()
          (with-stubs
            (list (list 'customize-save! (lambda (name v) (set-symbol-value! name v) (set! saved (cons name saved)))))
            (lambda ()
              (let ((wid (permission-rule-add! (list 'word "zzeverywhere") 'everywhere 'allow)))
                (check-equal! agent-allow '("zzeverywhere") "a rule everywhere is a word of agent-allow")
                (check-true! (member 'agent-allow saved) "and custom.scm keeps it")
                (check-true! (string? (permission-rule-set-gives! wid 'ask)) "the answer changes in the same store")
                (check-equal! agent-allow '() "it left agent-allow")
                (check-equal! agent-ask '("zzeverywhere") "for agent-ask")
                (check-true! (permission-rule-remove! (plist-get (car (permission--words-rules #f)) 'id)) "a remove")
                (check-equal! agent-ask '() "takes it out"))
              (let ((cid (permission-rule-add! (list 'function "zz-chat-fn") (list 'chat "chat:zz-store") 'deny "test" #f #f buf)))
                (check-equal! (plist-get (car (permission-chat-rules buf)) 'gives) 'deny "the chat keeps its rule")
                (check-equal! (plist-get (permission-decide (permission-call-action "zz-chat-fn" #f) (permission-context buf)) 'gives)
                              'deny "and the context of the chat holds it")
                (check-true! (permission-rule-remove! cid) "a remove")
                (check-equal! (permission-chat-rules buf) '() "takes it out of the chat"))))))
      (buffer-kill! buf))))

(deftest 'a-function-reached-without-its-name-is-checked-when-it-is-called
  "the read pass sees a name passed as a value; the call gate refuses one the eval builds at run time"
  (lambda ()
    (let* ((ctx (list 'group "grp:zz-gate" 'chat "chat:zz-gate" 'task #f
                      'chat-rules (list (t--prule (list 'function "buffer-kill!") (list 'chat "chat:zz-gate") 'ask))))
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
      (check-false! (call-gate-armed?) "and the gate is off after"))))

;;; --- words ----------------------------------------------------------------

(deftest 'a-word-names-a-tool-a-server-or-the-start-of-a-command
  "a word matches a call by its name, its server, the server's tool, or the first words of its shell command"
  (lambda ()
    (let ((m (lambda (w a) (permission--selector-match? (list 'word w) a))))
      (check-true! (m "git" (permission-shell-action "git status")) "the first word of a command")
      (check-true! (m "git push" (permission-shell-action "git push origin main")) "the first words")
      (check-false! (m "git push" (permission-shell-action "git pull")) "other words")
      (check-false! (m "push" (permission-shell-action "git push")) "a word in the middle names nothing")
      (check-true! (m "git" (permission-shell-action "GIT_DIR=x git log")) "past an assignment")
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
    (check-equal! (length (permission-shell-actions "a || b")) 2 "one action per command")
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
              (check-equal! (gives (permission-shell-action "zzgit status")) 'allow "the group allows zzgit")
              (check-equal! (gives (permission-shell-action "zzgit push origin")) 'ask "the longer word asks")
              (check-equal! (gives (permission-shell-action "zzrm -rf /")) 'deny "the longer word denies")
              (check-equal! (gives (permission-shell-action "zzsame x")) 'allow "the group beats init.scm")
              (check-equal! (gives (permission-tool-action "mcp__zzsrv__read" #f)) 'allow "the server's word")
              (check-equal! (gives (permission-tool-action "mcp__zzsrv__send" #f)) 'judge "the tool's word beats it")
              (check-false! (permission-decide (permission-shell-action "zzgit status") (list 'group #f 'chat #f 'task #f))
                            "a chat in no group: the group's words do not hold"))))))))

(deftest 'a-pattern-counts-the-words-it-names
  "a text pattern ranks by the words it names, so the default ask of git push beats an allow of git"
  (lambda ()
    (check-equal! (permission--pattern-reach "(?<!jj[-_ ])git[-_ ]+push") 2 "lookbehind and separator")
    (check-equal! (permission--pattern-reach "git[-_ ]+(checkout|restore)") 2 "an alternation is one word")
    (check-equal! (permission--pattern-reach "rm[-_ ]+-[a-z]*[rf]") 2 "a flag is a word")
    (check-equal! (permission--pattern-reach "\\bpublish\\b") 1 "a word boundary")))
