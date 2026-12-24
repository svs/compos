;;; orchestrator.scm --- orchestrator-mode: a chat that runs other chats.
;;;
;;; A minor mode on a normal chat. It adds two things: the standing rules of
;;; an orchestrator, as the prompt section "orchestrator", and a button beside
;;; the ? of the input that slides out a board with one row per child chat. The rows come from the spawn edges
;;; that M-x subagents lists. The mode grants no permission.
;;;
;;; The bulk commands turn it on, and so does orchestrate-mode, which runs a
;;; todo tree. M-x orchestrator-mode toggles it by hand.

(require 'subagents)

(domain! 'chat)
(effects! '(pure))
(category! 'chat)

(define orchestrator-prompt
  (string-append
   "## Orchestrator\n\n"
   "This chat runs other chats. Your work is to split, brief, check and report.\n\n"
   "- Give each part to a child chat. Do not do a child's work yourself.\n"
   "- Write each brief so that it is complete alone: the goal, the files or items, the limits, "
   "and what done means. The child sees nothing of this chat.\n"
   "- Two children must not edit the same file at the same time.\n"
   "- When a child answers, check the result against the goal you gave it. An ended turn is not success. "
   "Record what you decide: `(subagent-verdict! SLUG 'done ONE-LINE)` archives it, "
   "`(subagent-verdict! SLUG 'again WHY (list 'message TEXT))` sends it back, "
   "`(subagent-verdict! SLUG 'wait WHY)` leaves it open.\n"
   "- The user sees each child's state on the board in this chat. Do not repeat it. "
   "Write only when something needs a decision, or when all children have answered.\n"
   "- Do not poll. Each child's answer wakes you.\n"
   "- Keep the status of the parent task current when a child changes what is done or left.\n"
   "- This role gives you and your children no extra permission.\n"))

;; the rows the board shows; the rest are counted
(defcustom 'orchestrator-board-rows 12
  "How many child chats the board of an orchestrator chat shows."
  'type 'integer 'group 'chat)

;; the children that need you first, then the ones at work
(define (orchestrator--rank state)
  (cond ((member state '(needs_attention wait)) 0)
        ((equal? state 'running) 1)
        (else 2)))

(define (orchestrator--over? state) (and (member state '(done gone)) #t))

(effects! '(read))

(define (orchestrator-children chat)
  "(orchestrator-children CHAT) - (SLUG STATE) for each child chat of CHAT, the ones that need you first"
  (let ((rows (map (lambda (c) (list c (subagents-status c)))
                   (or (subagent-children (subagent-slug chat)) '()))))
    (append (filter (lambda (r) (= (orchestrator--rank (cadr r)) 0)) rows)
            (filter (lambda (r) (= (orchestrator--rank (cadr r)) 1)) rows)
            (filter (lambda (r) (= (orchestrator--rank (cadr r)) 2)) rows))))

(define (orchestrator--count rows state)
  (length (filter (lambda (r) (equal? (cadr r) state)) rows)))

(define (orchestrator--summary rows)
  (let ((part (lambda (n word) (if (> n 0) (list (string-append (number->string n) " " word)) '()))))
    (string-join
      (append (part (length (filter (lambda (r) (= (orchestrator--rank (cadr r)) 0)) rows)) "need you")
              (part (orchestrator--count rows 'running) "working")
              (part (+ (orchestrator--count rows 'stopped) (orchestrator--count rows 'idle)) "to check")
              (part (orchestrator--count rows 'done) "done")
              (part (orchestrator--count rows 'gone) "gone"))
      " · ")))

(define (orchestrator--text class text)
  (list 'tag "c-text" 'class class 'text text))

(define (orchestrator--strip-end line)
  "LINE without the stop reason a normal turn end puts before it"
  (if (string-prefix? "end_turn: " line)
      (substring line 10 (string-length line))
      line))

;; a child that has not answered yet has no line: its buffer holds only key hints
(define (orchestrator--last slug)
  (if (pair? (subagent-log slug))
      (orchestrator--strip-end (subagents-last-line slug))
      ""))

(define (orchestrator--row r)
  (let ((slug (car r)) (state (cadr r)))
    (list 'tag "c-group"
          'class (string-append "orch-row" (if (= (orchestrator--rank state) 0) " orch-needs" ""))
          'children
          (list (orchestrator--text "orch-state" (subagents-state-label state))
                (list 'tag "button" 'class "orch-name" 'click (string-append "orch-open:" slug)
                      'text (subagents-label slug))
                (orchestrator--text "orch-last" (orchestrator--last slug))))))

(define (orchestrator-board chat)
  "(orchestrator-board CHAT) - the view node of CHAT's board: its open children, one row each, over a line of counts"
  (let* ((rows (orchestrator-children chat))
         (open (filter (lambda (r) (not (orchestrator--over? (cadr r)))) rows))
         (shown (if (> (length open) orchestrator-board-rows)
                    (list-head open orchestrator-board-rows)
                    open))
         (more (- (length open) (length shown))))
    (list 'tag "c-group" 'class "orch-board"
          'children
          (append
            (list (orchestrator--text "orch-head"
                    (if (null? rows)
                        "Orchestrator · no child chats yet"
                        (string-append "Orchestrator · " (orchestrator--summary rows)))))
            (map orchestrator--row shown)
            (if (> more 0)
                (list (orchestrator--text "orch-last"
                        (string-append (number->string more) " more in M-x subagents")))
                '())))))

(define (orchestrator--open? chat)
  (and (buffer-local-value 'orchestrator-open chat) #t))

;; the button: how many children are open, and how many need you
(define (orchestrator--button-text rows)
  (let ((open (length (filter (lambda (r) (not (orchestrator--over? (cadr r)))) rows)))
        (needs (length (filter (lambda (r) (= (orchestrator--rank (cadr r)) 0)) rows))))
    (string-append "chats " (number->string open)
                   (if (> needs 0) (string-append " · " (number->string needs) " need you") ""))))

(define (orchestrator-panel chat)
  "(orchestrator-panel CHAT) - the button in CHAT's input row, and the board card over it while it is open"
  (let* ((rows (orchestrator-children chat))
         (needs? (pair? (filter (lambda (r) (= (orchestrator--rank (cadr r)) 0)) rows))))
    (list 'tag "c-group" 'class "orch-panel"
          'children
          (append
            (list (list 'tag "button"
                        'class (string-append "ag-help orch-button" (if needs? " orch-button-needs" ""))
                        'click "orch-toggle"
                        'attrs '(("title" "Child chats (C-c o)"))
                        'text (orchestrator--button-text rows)))
            (if (orchestrator--open? chat) (list (orchestrator-board chat)) '())))))

(effects! '(write))

(define (orchestrator-refresh! chat)
  "(orchestrator-refresh! CHAT) - draw CHAT's board again when it is in orchestrator-mode"
  (when (and (string? chat) (buffer-exists? chat) (minor-mode-on? chat "orchestrator-mode"))
    (chat-panel-set! chat "orchestrator" (orchestrator-panel chat))
    #t))

(define (orchestrator--open! chat open?)
  (desktop-skip! chat 'orchestrator-open)
  (buffer-set-local! chat 'orchestrator-open open?)
  (orchestrator-refresh! chat))

;; what happens to a child shows on its parent's board
(define (orchestrator--child-moved! slug)
  (let* ((parent (and (string? slug) (subagent-parent slug)))
         (chat (and parent (subagent-live-buffer parent))))
    (when chat (orchestrator-refresh! chat))))

(add-hook! 'agent-status-hook 'orchestrator--child-moved!)

(advice-add! 'subagent-record! 'after 'orchestrator
  (lambda (parent child) (orchestrator--child-moved! (subagent-slug child))))

;; a turn's end and a verdict both land in the log
(advice-add! 'subagent-log-append! 'after 'orchestrator
  (lambda (slug kind text) (orchestrator--child-moved! slug)))

;; the child is still here while it dies: draw once the kill is done
(advice-add! 'subagent-chat-killed! 'around 'orchestrator-board
  (lambda (next name)
    (let ((slug (and (string? name) (buffer-exists? name) (agent-slug-of name))))
      (next name)
      (when (and slug (subagent-parent slug))
        (task-run! (lambda () #t) (lambda (ok? v) (orchestrator--child-moved! slug)))))))

(define (orchestrator-mode--setup! buf)
  (prompt-part-set! buf "orchestrator" orchestrator-prompt)
  (chat-panel-set! buf "orchestrator" (orchestrator-panel buf)))

(define (orchestrator-mode--teardown! buf)
  (prompt-part-remove! buf "orchestrator")
  (buffer-set-local! buf 'orchestrator-open #f)
  (chat-panel-set! buf "orchestrator" #f))

(register-minor-mode! "orchestrator-mode"
  orchestrator-mode--setup! orchestrator-mode--teardown!)

(mode-doc! "orchestrator-mode"
  "This chat runs other chats. The button beside the ? of the input counts them; click it, or C-c o, and a card slides out with each child chat: its state, its name and its last line, the ones that need you first. Click a name to show that chat. The chat's prompt gets the orchestrator's rules. The mode grants no permission.")

;; a prompt already sent stays as it was until it is refreshed, so a toggle
;; by hand refreshes it; the bulk commands set the mode before the first send
(define-command "orchestrator-mode" "Toggle the board of child chats and the orchestrator's rules in this chat"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (not (chat-buffer? buf))
          (message "not a chat buffer")
          (let ((on? (toggle-minor-mode! "orchestrator-mode")))
            (when (buffer-local-value 'chat-prompt-snapshot buf) (chat-refresh-prompt! buf))
            (message (if on? "orchestrator-mode on" "orchestrator-mode off")))))))

;; the chat that runs a todo tree is an orchestrator too
(define (orchestrator--on-orchestrate!)
  (unless (minor-mode-on? (current-buffer) "orchestrator-mode")
    (enable-minor-mode! (current-buffer) "orchestrator-mode")))

(add-hook! 'orchestrate-mode-hook 'orchestrator--on-orchestrate!)

(effects! '(write display))

(define (orchestrator--show! slug)
  (let ((b (subagents-chat-buffer slug)))
    (if b
        (subagents-show! b)
        (message "that chat is closed"))))

(add-hook! (list 'block-click 'orchestrator)
  (lambda (buf id)
    (cond ((equal? id "orch-toggle")
           (orchestrator--open! buf (not (orchestrator--open? buf)))
           #t)
          ((string-prefix? "orch-open:" id)
           (orchestrator--open! buf #f)
           (orchestrator--show! (substring-bytes id 10 (string-byte-length id)))
           #t)
          (else #f))))

(define-command "orchestrator-board" "Slide out the card of this chat's child chats, or put it away"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (minor-mode-on? buf "orchestrator-mode")
          (orchestrator--open! buf (not (orchestrator--open? buf)))
          (message "M-x orchestrator-mode first")))))

(minor-mode-keys! "orchestrator-mode" '(("C-c o" "orchestrator-board")))

(define-command "orchestrator-next-child" "Show this chat's next open child chat, the ones that need you first"
  (lambda ()
    (let* ((buf (current-buffer))
           (slugs (map car (filter (lambda (r) (not (orchestrator--over? (cadr r))))
                                   (orchestrator-children buf))))
           (after (member (buffer-local-value 'orchestrator-shown buf) slugs)))
      (if (null? slugs)
          (message "no open child chats")
          (let ((slug (if (and after (pair? (cdr after))) (cadr after) (car slugs))))
            (buffer-set-local! buf 'orchestrator-shown slug)
            (orchestrator--show! slug))))))

(define-style! 'orchestrator-board "
.orch-panel { display: block; flex: none; align-self: center; line-height: 1; }
.orch-button { white-space: nowrap; }
.orch-button-needs { opacity: 1; color: var(--alert-fg, var(--error-fg, #9b2c2c)); font-weight: 600; }
/* the input row is the positioned parent: the card stands on its top edge */
.orch-board {
  display: block; position: absolute; right: -1px; bottom: calc(100% + 6px); z-index: 5;
  width: min(46em, calc(100% + 2px)); max-height: 40vh; overflow-y: auto; box-sizing: border-box;
  padding: 8px 12px; line-height: 1.6; font-size: calc(var(--ag-base, 13px) * 0.92);
  border: 1px solid var(--agent-card-border, rgba(0,0,0,0.14));
  background: var(--window-bg, #ffffff); box-shadow: 0 4px 18px rgba(0,0,0,.18);
  animation: orch-slide .16s ease-out;
}
@keyframes orch-slide { from { transform: translateY(12px); opacity: 0; } to { transform: none; opacity: 1; } }
@media (prefers-reduced-motion: reduce) { .orch-board { animation: none; } }
.orch-head { display: block; font-weight: 600; }
.orch-row { display: grid; grid-template-columns: 6em minmax(0, 16em) minmax(0, 1fr); gap: 10px; align-items: baseline; }
.orch-state, .orch-last { color: var(--agent-meta-fg, #555555); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.orch-name { background: none; border: 0; padding: 0; font: inherit; color: var(--accent-fg, inherit); text-align: left; cursor: pointer; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.orch-needs .orch-state { color: var(--alert-fg, var(--error-fg, #9b2c2c)); font-weight: 600; }
")

(effects! '(read))
(public! 'orchestrator-children "(orchestrator-children CHAT) - (SLUG STATE) for each child chat of CHAT, the ones that need you first")
(public! 'orchestrator-board "(orchestrator-board CHAT) - the view node of CHAT's board of child chats")
(effects! '(write))
(public! 'orchestrator-refresh! "(orchestrator-refresh! CHAT) - draw CHAT's board again when it is in orchestrator-mode")

;; a chat restored before this file loaded gets its rules and board now
(for-each (lambda (b)
            (when (and (chat-buffer? b) (minor-mode-on? b "orchestrator-mode"))
              (orchestrator-mode--setup! b)))
          (buffer-list))

(provide 'orchestrator)
