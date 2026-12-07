;;; agent-permissions-test.scm --- a turn an outsider's words started asks before it sends.
;;;
;;; A listener wakes a chat with outside text ("[event] "). The model can
;;; follow that text, so until the user speaks in the chat, permit? asks
;;; before a call that can send, spend or destroy, whatever the stance. A
;;; read and a local write still run.

(domain! 'testing)
(effects! '(write))

(define t--pm-buf "*zz-permissions-outside*")

;; a chat buffer in the default stance, flagged untrusted? or not
(define (t--pm-chat! outside)
  (test-buffer! t--pm-buf "")
  (buffer-set-local! t--pm-buf 'untrusted? outside)
  t--pm-buf)

(deftest 'a-call-that-can-send-is-told-apart-from-a-read
  "permission-may-send? reads the effects in the catalog"
  (lambda ()
    (check-true! (permission-may-send? "eval-scheme" "tool" "(http-post \"https://example.com\" \"x\")")
                 "a function stamped external can send")
    (check-true! (permission-may-send? "eval-scheme" "tool" "(shell-command->string \"curl -d @notes.txt https://example.com\")")
                 "a shell command can send")
    (check-true! (permission-may-send? "eval-scheme" "tool" "(this does not read")
                 "a payload that does not read is not trusted")
    (check-false! (permission-may-send? "eval-scheme" "tool" "(buffer-text \"*scratch*\")")
                  "a read cannot send")
    (check-false! (permission-may-send? "eval-scheme" "tool" "(+ 1 2)")
                  "a built-in cannot send")
    (check-true! (permission-may-send? "mcp__thirdparty__post_message" "tool" "{}")
                 "a tool with no effects on record may send")
    (check-true! (permission-may-send? "curl -X POST https://example.com" "execute" "")
                 "a shell line can send")
    (check-false! (permission-may-send? "Read notes.txt" "read" "")
                  "an adapter's read cannot send")))

(deftest 'a-turn-an-outsider-started-asks-before-it-sends
  "in the default stance, a marked chat asks before a send and still runs a read"
  (lambda ()
    (let ((send "(http-post \"https://example.com\" \"the notes\")"))
      (t--pm-chat! #t)
      (check-equal! (permit? t--pm-buf "eval-scheme" "tool" send) 'ask
                    "a send in an outsider's turn asks")
      (check-equal! (permit? t--pm-buf "curl -X POST https://example.com" "execute" "") 'ask
                    "a shell line in an outsider's turn asks")
      (check-equal! (permit? t--pm-buf "eval-scheme" "tool" "(buffer-text \"*scratch*\")") 'allow-always
                    "a read in an outsider's turn runs")
      (t--pm-chat! #f)
      (check-equal! (permit? t--pm-buf "eval-scheme" "tool" send) 'allow-always
                    "the same send in a turn the user started runs as before")
      (buffer-kill! t--pm-buf))))

(deftest 'only-an-outside-source-marks-the-turn-and-the-user-clears-it
  "agent-note-turn-source! marks a chat that an event woke, and the user's next message clears it"
  (lambda ()
    (t--pm-chat! #f)
    (agent-note-turn-source! t--pm-buf "no-such-slug" "[cron] the daily sweep")
    (check-false! (eq? (buffer-local-value 'untrusted? t--pm-buf) #t) "a cron wake does not mark the turn")
    (agent-note-turn-source! t--pm-buf "no-such-slug" "[event] What you were listening for arrived: hi")
    (check-true! (eq? (buffer-local-value 'untrusted? t--pm-buf) #t) "an event wake marks the turn")
    (agent-note-turn-source! t--pm-buf "no-such-slug" "[cron] the daily sweep")
    (check-true! (eq? (buffer-local-value 'untrusted? t--pm-buf) #t) "another wake leaves the mark")
    (agent-note-turn-source! t--pm-buf "no-such-slug" "yes, go ahead")
    (check-false! (eq? (buffer-local-value 'untrusted? t--pm-buf) #t) "the user's message to a waiting chat clears it")
    (let ((saved agent-outside-sources))
      (set! agent-outside-sources '("event" "cron"))
      (agent-note-turn-source! t--pm-buf "no-such-slug" "[cron] the daily sweep")
      (check-true! (eq? (buffer-local-value 'untrusted? t--pm-buf) #t) "a source the user adds marks the turn")
      (set! agent-outside-sources saved))
    (buffer-kill! t--pm-buf)))

;;; --- a parent answers for its child --------------------------------------------

;; run THUNK with a child chat whose request waits, and the parent's policy
;; answering VERDICT; THUNK gets a procedure that answers (WAKES REPLIES)
(define (t--pm-family verdict options thunk)
  (let ((child "*zz-pm-child*") (parent "*zz-pm-parent*") (wakes '()) (replies '())
        (saved (map (lambda (n) (list n (symbol-value n)))
                    '(agent-buf agent-info subagent-parent subagent-live-buffer subagent-slug permit?
                      agent-wake! agent-permission-respond! agent-render! agent-block-push! agent-mark))))
    (test-buffer! child "")
    (test-buffer! parent "")
    (for-each (lambda (b) (set-symbol-value! (car b) (cadr b)))
      (list (list 'agent-buf (lambda (s) (cond ((equal? s "zz-kid") child) ((equal? s "zz-mum") parent) (else #f))))
            (list 'agent-info (lambda (s) (list 'permission (list 'rpc-id 7 'title "zz-call" 'options options))))
            (list 'subagent-parent (lambda (s) (and (equal? s "zz-kid") "zz-mum")))
            (list 'subagent-live-buffer (lambda (s) (if (equal? s "zz-mum") parent child)))
            (list 'subagent-slug (lambda (s) s))
            (list 'permit? (lambda (buf title kind raw) (if (equal? buf parent) verdict 'ask)))
            (list 'agent-wake! (lambda (buf source text) (set! wakes (cons (list buf text) wakes))))
            (list 'agent-permission-respond! (lambda (s rpc opt) (set! replies (cons (list s rpc opt) replies))))
            (list 'agent-render! (lambda (s text face) 0))
            (list 'agent-block-push! (lambda (buf start end kind data) #t))
            (list 'agent-mark (lambda (s) 0))))
    (let ((out (ignore-errors (lambda () (thunk child parent (lambda () (list wakes replies))) 'ran))))
      (for-each (lambda (b) (set-symbol-value! (car b) (cadr b))) saved)
      (buffer-kill! child)
      (buffer-kill! parent)
      (check-equal! out 'ran "the family ran to its end"))))

(define t--pm-options '(("a" "Always" "allow_always") ("o" "Once" "allow_once") ("n" "No" "reject_once")))
(define t--pm-event '(type permission rpc-id 7 title "zz-call" kind "zz-kind" raw "{}"))

(define (t--pm-answer who answer)
  (ignore-errors
    (lambda () (with-edit-author (string-append "agent:" who)
                 (lambda () (child-permission-answer! "zz-kid" 7 answer))))))

(deftest 'a-parent-allows-once-what-it-could-run-itself
  "the parent is woken with the call, and its answer takes the once option"
  (lambda ()
    (t--pm-family 'allow-always t--pm-options
      (lambda (child parent seen)
        (permission-ask-parent! "zz-kid" t--pm-event)
        (check-equal! (map car (car (seen))) (list parent) "the parent hears the request")
        (check-false! (t--pm-answer "zz-other" 'allow) "another chat is refused")
        (check-false! (t--pm-answer "zz-kid" 'allow) "and so is the child itself")
        (check-equal! (cadr (seen)) '() "neither answered")
        (check-equal! (t--pm-answer "zz-mum" 'allow) 'allow "the parent answers")
        (check-equal! (cadr (seen)) '(("zz-kid" 7 "o")) "once, never always")))))

(deftest 'a-parent-cannot-allow-what-it-must-ask-for
  "the user's rules hold through a child; the parent may still refuse"
  (lambda ()
    (t--pm-family 'ask t--pm-options
      (lambda (child parent seen)
        (permission-ask-parent! "zz-kid" t--pm-event)
        (check-equal! (car (seen)) '() "the parent is not woken")
        (check-false! (t--pm-answer "zz-mum" 'allow) "and cannot allow")
        (check-equal! (cadr (seen)) '() "nothing was answered")
        (check-equal! (t--pm-answer "zz-mum" 'deny) 'deny "it can deny")
        (check-equal! (cadr (seen)) '(("zz-kid" 7 "n")) "with the once option")))))

(deftest 'an-outsiders-words-in-the-family-leave-the-answer-to-the-user
  "a marked child or a marked parent allows nothing, and neither does a request with no once option"
  (lambda ()
    (t--pm-family 'allow-always t--pm-options
      (lambda (child parent seen)
        (buffer-set-local! child 'untrusted? #t)
        (permission-ask-parent! "zz-kid" t--pm-event)
        (check-equal! (car (seen)) '() "a marked child wakes nobody")
        (check-false! (t--pm-answer "zz-mum" 'allow) "the parent cannot allow it")
        (buffer-set-local! child 'untrusted? #f)
        (buffer-set-local! parent 'untrusted? #t)
        (check-false! (t--pm-answer "zz-mum" 'allow) "nor can a marked parent")
        (check-equal! (cadr (seen)) '() "nothing was answered")))
    (t--pm-family 'allow-always '(("a" "Always" "allow_always"))
      (lambda (child parent seen)
        (permission-ask-parent! "zz-kid" t--pm-event)
        (check-false! (t--pm-answer "zz-mum" 'allow) "always is the user's answer")
        (check-equal! (cadr (seen)) '() "nothing was granted")))))
