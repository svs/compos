;;; chat-reset-test.scm --- chat-reset wipes the conversation, keeps the surface.

(domain! 'testing)
(effects! '(write))

(define (cr-kill! . names) (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) names))
(define (cr-reset! buf)
  (switch-to-buffer-here! buf)
  (with-current-buffer buf (lambda () (run-command "chat-reset"))))
(define (cr-none? v) (or (not v) (null? v)))

(deftest 'chat-a-stale-waiting-range-is-dropped-and-the-text-stays
  "clearing a waiting range from an old session leaves the conversation alone"
  (lambda ()
    (let ((b "*chat:stale-waiting*"))
      (cr-kill! b)
      (buffer-create b)
      (buffer-append! b "conversation survives")
      (buffer-set-local! b 'agent-saved-mark (buffer-size b))
      (buffer-set-local! b 'agent-waiting '(46161 46169))
      (buffer-set-local! b 'agent-blocks '((46161 46169 "waiting")))
      (agent-clear-waiting! b)
      (check-equal! (buffer-text b) "conversation survives" "text")
      (check-true! (cr-none? (buffer-local-value 'agent-waiting b)) "no waiting range")
      (check-equal! (agent-blocks b) '() "no blocks")
      (cr-kill! b))))

(deftest 'chat-reset-empties-a-group-chat-and-keeps-its-group
  "a group chat resets to an empty rich surface in the same group"
  (lambda ()
    (let ((b (group-chat "resetg")))
      (with-current-buffer b (lambda () (set-mode! "chat-mode")))
      (chat-turn-push! b "user" "hello")
      (buffer-append! b "old transcript junk")
      (cr-reset! b)
      (check-equal! (buffer-text b) "" "empty")
      (check-equal! (chat-turns b) '() "no turns")
      (check-equal! (group-name (buffer-group b)) "resetg" "same group")
      (check-true! (and (buffer-local-value 'agent-saved-mark b) #t) "rich again")
      (cr-kill! b))))

(deftest 'chat-reset-moves-a-plain-chat-onto-the-rich-surface
  "a legacy plain chat resets onto the one rich surface"
  (lambda ()
    (let ((b "*plain-reset*"))
      (cr-kill! b)
      (buffer-create b)
      (with-current-buffer b (lambda () (set-mode! "chat-mode")))
      (buffer-append! b "### You\nstale conversation")
      (cr-reset! b)
      (check-equal! (buffer-text b) "" "empty")
      (check-true! (and (buffer-local-value 'agent-saved-mark b) #t) "rich")
      (cr-kill! b))))

(deftest 'chat-a-saved-chat-file-revives
  "visiting a .chat file opens it in chat-mode with its text"
  (lambda ()
    (let ((p (compos-temp-file (string-append "old-talk-" (number->string (monotonic-ms)) ".chat"))))
      (write-file! p "### You\nremember the plan?\n### Assistant\nYes: ship mail.\n### You\n")
      (let ((b (visit p)))
        (check-equal! (buffer-local-value 'mode-name b) "chat-mode" "chat-mode")
        (check-true! (string-contains? (buffer-text b) "ship mail") "its text")
        (cr-kill! b))
      (delete-file p))))

(deftest 'chat-reset-severs-a-dead-acp-backend
  "reset of a chat whose agent is gone clears its seed and its surface without an error"
  (lambda ()
    (let ((b (group-chat "acp-reset")))
      (with-current-buffer b (lambda () (set-mode! "chat-mode")))
      (buffer-set-local! b 'agent-slug "no-such-agent")
      (buffer-set-local! b 'agent-seed-context #t)
      (cr-reset! b)
      (check-false! (buffer-local-value 'agent-seed-context b) "seed cleared")
      (check-equal! (buffer-text b) "" "empty")
      (cr-kill! b))))

(deftest 'chat-seed-carries-the-conversation-not-the-chrome
  "the seed transcript holds the turns and never the card text"
  (lambda ()
    (let ((b (group-chat "seedg")))
      (check-equal! (string-trim (agent-conversation-text b)) "" "a fresh surface seeds nothing")
      (let ((s (buffer-size b)))
        (buffer-append! b "what shipped today?")
        (agent-block-push! b s (buffer-size b) "user" '())
        (buffer-set-local! b 'agent-saved-mark (buffer-size b)))
      (let ((tail (agent-seed-transcript b)))
        (check-true! (string-contains? tail "what shipped today?") "the prompt")
        (check-false! (string-contains? tail "companion") "no card")
        (check-false! (string-contains? tail "RET sends") "no hint"))
      (chat-turn-push! b "user" "what shipped today?")
      (chat-turn-push! b "assistant" "the whole mail client")
      (let ((seed (agent-seed-transcript b)))
        (check-true! (string-contains? seed "### You") "you")
        (check-true! (string-contains? seed "### Assistant") "assistant")
        (check-true! (string-contains? seed "the whole mail client") "the reply")
        (check-false! (string-contains? seed "companion") "no card"))
      (cr-kill! b))))

(deftest 'chat-a-backend-switch-keeps-RET-on-agent-send
  "switching a chat to the api lane keeps its identity locals and RET's command"
  (lambda ()
    (let ((b (group-chat "backg")))
      (switch-to-buffer-here! b)
      (with-current-buffer b (lambda () (set-mode! "chat-mode")))
      (buffer-set-local! b 'agent-slug "no-such")
      (agent-install-keys! b)
      (check-equal! (with-current-buffer b (lambda () (key-binding "RET"))) "agent-send" "before")
      (chat-switch! b "api" "openai:gpt-5.6-luna" "high")
      (check-equal! (buffer-local-value 'agent-connector b) "api" "connector")
      (check-equal! (buffer-local-value 'agent-model b) "openai:gpt-5.6-luna" "model")
      (check-equal! (buffer-local-value 'agent-effort b) "high" "effort")
      (check-true! (and (buffer-local-value 'agent-slug b) #t) "a slug")
      (check-equal! (with-current-buffer b (lambda () (key-binding "RET"))) "agent-send" "after")
      (cr-kill! b))))

;; what clean means after a reset, the same for every starting point
(define (cr-check-clean! b)
  (for-each (lambda (k) (check-true! (cr-none? (buffer-local-value k b)) (symbol->string k)))
            '(chat-wire-turns chat-turns agent-folds chat-cost chat-usage chat-queued
              agent-slug agent-queued agent-waiting agent-seed-context agent-tool-bodies
              agent-models agent-mode chat-mcp-dirty agent-turn-text agent-turn-any))
  (check-equal! (filter (lambda (k) (not (equal? k "meta")))
                        (map (lambda (blk) (nth 2 blk)) (or (buffer-local-value 'agent-blocks b) '())))
                '() "only a meta card may stay")
  (check-true! (and (buffer-local-value 'agent-saved-mark b) #t) "a mark")
  (check-equal! (buffer-text b) "" "empty")
  (check-equal! (buffer-hidden b) '() "nothing hidden"))

(define (cr-fresh! name)
  (cr-kill! name)
  (buffer-create name)
  (with-current-buffer name (lambda () (set-mode! "chat-mode")))
  (chat-task-init! name "t")
  name)

(deftest 'chat-reset-is-clean-from-every-starting-point
  "a mid-conversation api chat, a chat with queued prompts, and one with a banner all reset clean"
  (lambda ()
    (let ((a (cr-fresh! "*chat:reset-api*")))
      (buffer-set-local! a 'agent-connector "api")
      (buffer-set-local! a 'chat-wire-turns '((role "user" blocks (("text" "hi")))))
      (buffer-set-local! a 'chat-cost 0.25)
      (buffer-set-local! a 'agent-turn-text "half a reply")
      (cr-reset! a)
      (cr-check-clean! a)
      (check-equal! (buffer-local-value 'agent-connector a) "api" "identity survives")
      (cr-kill! a))
    (let ((b (cr-fresh! "*chat:reset-queued*")))
      (buffer-set-local! b 'agent-slug "gone")
      (buffer-set-local! b 'agent-queued '(12 34))
      (buffer-set-local! b 'chat-queued '("held one" "held two"))
      (buffer-set-local! b 'agent-waiting '(1 2))
      (cr-reset! b)
      (cr-check-clean! b)
      (cr-kill! b))
    (let ((c (cr-fresh! "*chat:reset-perm*")))
      (buffer-set-local! c 'agent-blocks '((0 5 "permission" "Send mail")))
      (buffer-set-local! c 'agent-folds '((0 5 #f)))
      (buffer-set-local! c 'chat-mcp-dirty #t)
      (cr-reset! c)
      (cr-check-clean! c)
      (cr-kill! c))))

(deftest 'chat-a-restored-chat-sheds-its-dead-runtime
  "set-mode! on a restored chat drops the dead slug and queue, and returns a queued message to the input"
  (lambda ()
    (let ((r "*chat:restored*"))
      (cr-kill! r)
      (buffer-create r)
      (chat-task-init! r "t")
      (buffer-set-local! r 'agent-slug "dead-slug")
      (buffer-set-local! r 'agent-connector "codex")
      (buffer-set-local! r 'agent-queued '(5))
      (buffer-set-local! r 'chat-queued '("held for the dead runtime"))
      (buffer-set-local! r 'chat-wire-turns '((role "user" blocks (("text" "before the restart")))))
      (with-current-buffer r (lambda () (set-mode! "chat-mode")))
      (check-true! (cr-none? (buffer-local-value 'agent-slug r)) "no slug")
      (check-true! (cr-none? (buffer-local-value 'agent-queued r)) "no queue")
      (check-true! (cr-none? (buffer-local-value 'chat-queued r)) "nothing held")
      (check-equal! (chat-input-text r) "held for the dead runtime" "back in the input")
      (check-true! (pair? (buffer-local-value 'chat-wire-turns r)) "what was said survives")
      (check-equal! (buffer-local-value 'agent-connector r) "codex" "identity survives")
      (cr-kill! r))))

(deftest 'chat-locals-partition-is-disjoint-and-complete
  "identity, conversation and runtime locals are three disjoint lists that name every local reset touches"
  (lambda ()
    (let ((all (append chat-identity-locals chat-conversation-locals chat-runtime-locals)))
      (for-each (lambda (k) (check-true! (and (memq k all) #t) (symbol->string k)))
                '(agent-queued agent-slug chat-wire-turns chat-compacting agent-saved-mark
                  chat-permission-mode agent-mode chat-mcp-dirty))
      (check-true! (let loop ((l all)) (or (null? l) (and (not (memq (car l) (cdr l))) (loop (cdr l))))) "disjoint"))))

(deftest 'chat-reset-outside-a-chat-does-nothing
  "chat-reset in a buffer that is not a chat refuses and leaves it"
  (lambda ()
    (cr-reset! "*scratch*")
    (check-true! (buffer-known? "*scratch*") "still there")))
