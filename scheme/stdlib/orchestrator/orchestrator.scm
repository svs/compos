;;; orchestrator.scm --- orchestrator-mode: a chat that runs other chats.
;;;
;;; A minor mode on a normal chat. It adds two things: the standing rules of
;;; an orchestrator, as the prompt section "orchestrator", and a button beside
;;; the ? of the input that counts the child chats and lists them in the
;;; minibuffer. The rows come from the spawn edges that M-x subagents lists.
;;; The mode grants no permission.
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
   "- The user sees each child's state in this chat's list of child chats. Do not repeat it. "
   "Write only when something needs a decision, or when all children have answered.\n"
   "- Do not poll. Each child's answer wakes you.\n"
   "- Keep the status of the parent task current when a child changes what is done or left.\n"
   "- This role gives you and your children no extra permission.\n"))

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

(define (orchestrator--open-rows rows)
  (filter (lambda (r) (not (orchestrator--over? (cadr r)))) rows))

(define (orchestrator--needs rows)
  (filter (lambda (r) (= (orchestrator--rank (cadr r)) 0)) rows))

;; the button: how many children are open, and how many need you
(define (orchestrator--button-text rows)
  (let ((needs (length (orchestrator--needs rows))))
    (string-append "chats " (number->string (length (orchestrator--open-rows rows)))
                   (if (> needs 0) (string-append " · " (number->string needs) " need you") ""))))

(define (orchestrator--button chat)
  (let ((rows (orchestrator-children chat)))
    (list 'tag "button"
          'class (string-append "ag-help orch-button"
                                (if (pair? (orchestrator--needs rows)) " orch-button-needs" ""))
          'click "orch-chats"
          'attrs '(("title" "Child chats (C-c o)"))
          'text (orchestrator--button-text rows))))

(define (orchestrator--candidates chat)
  "(BUFFER ANNOTATION) for each open child of CHAT: its state and its last line"
  (filter (lambda (c) c)
    (map (lambda (r)
           (let ((b (subagents-chat-buffer (car r)))
                 (last (orchestrator--last (car r))))
             (and b (list b (string-append (subagents-state-label (cadr r))
                                           (if (equal? last "") "" (string-append " · " last)))))))
         (orchestrator--open-rows (orchestrator-children chat)))))

(effects! '(write))

(define (orchestrator-refresh! chat)
  "(orchestrator-refresh! CHAT) - draw CHAT's button again when it is in orchestrator-mode"
  (when (and (string? chat) (buffer-exists? chat) (minor-mode-on? chat "orchestrator-mode"))
    (chat-panel-set! chat "orchestrator" (orchestrator--button chat))
    #t))

;; what happens to a child shows on its parent's button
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
  (chat-panel-set! buf "orchestrator" (orchestrator--button buf)))

(define (orchestrator-mode--teardown! buf)
  (prompt-part-remove! buf "orchestrator")
  (chat-panel-set! buf "orchestrator" #f))

(register-minor-mode! "orchestrator-mode"
  orchestrator-mode--setup! orchestrator-mode--teardown!)

(mode-doc! "orchestrator-mode"
  "This chat runs other chats. The button beside the ? of the input counts them, and says how many need you. Click it, or C-c o, and the minibuffer lists each open child chat with its state and its last line, the ones that need you first: moving shows the chat, RET visits it, C-g comes back. The chat's prompt gets the orchestrator's rules. The mode grants no permission.")

;; a prompt already sent stays as it was until it is refreshed, so a toggle
;; by hand refreshes it; the bulk commands set the mode before the first send
(define-command "orchestrator-mode" "Toggle the list of child chats and the orchestrator's rules in this chat"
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

(define (orchestrator-pick-child! chat)
  "list CHAT's open child chats in the minibuffer: moving shows each in this window, RET visits it, C-g puts CHAT back"
  (let ((home (or (window-showing chat) (active-window)))
        (cands (orchestrator--candidates chat))
        (restore! (lambda () (preview-end #f))))
    (if (null? cands)
        (message "no open child chats")
        (begin
          (minibuffer-read-preview "Child chats: " cands
            (lambda (b)
              (when (and (string? b) (buffer-known? b) (window-exists? home))
                (preview-show b 'here home)))
            (lambda (b)
              (restore!)
              (when (and (string? b) (buffer-known? b))
                (when (window-exists? home) (select-window! home))
                (switch-to-buffer-here! b)))
            restore!
            #f "minibuffer")
          ;; the first row shows at once
          (mb-select-notify!)))))

(add-hook! (list 'block-click 'orchestrator)
  (lambda (buf id)
    (if (equal? id "orch-chats")
        (begin (orchestrator-pick-child! buf) #t)
        #f)))

(define-command "orchestrator-chats" "List this chat's child chats in the minibuffer: moving shows one, RET visits it"
  (lambda () (orchestrator-pick-child! (current-buffer))))

(minor-mode-keys! "orchestrator-mode" '(("C-c o" "orchestrator-chats")))

(define-style! 'orchestrator-board "
.orch-button { white-space: nowrap; }
.orch-button-needs { opacity: 1; color: var(--alert-fg, var(--error-fg, #9b2c2c)); font-weight: 600; }
")

(effects! '(read))
(public! 'orchestrator-children "(orchestrator-children CHAT) - (SLUG STATE) for each child chat of CHAT, the ones that need you first")
(effects! '(write))
(public! 'orchestrator-refresh! "(orchestrator-refresh! CHAT) - draw CHAT's button of child chats again when it is in orchestrator-mode")
(effects! '(write display))
(public! 'orchestrator-pick-child! "(orchestrator-pick-child! CHAT) - list CHAT's open child chats in the minibuffer: moving shows one, RET visits it, C-g comes back")

;; a chat restored before this file loaded gets its rules and button now
(for-each (lambda (b)
            (when (and (chat-buffer? b) (minor-mode-on? b "orchestrator-mode"))
              (orchestrator-mode--setup! b)))
          (buffer-list))

(provide 'orchestrator)
