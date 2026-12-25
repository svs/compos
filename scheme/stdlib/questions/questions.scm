;;; questions.scm --- M-x questions: every question an agent has for you, and what you answered.
;;;
;;; A row is a question. Its page holds what you need to answer it: the
;;; suggestion, the options and what each one does, the facts, the WhatsApp
;;; thread, the files and the tasks it is about. 1-9 take an option, a writes
;;; an answer, and the chat that asked gets it.
;;;
;;; Three things are questions:
;;; - a todo tagged "question", filed with questions-ask!. It stays after you
;;;   answer, with the answer, and v shows those.
;;; - a todo stopped with todo-block, until you answer.
;;; - a chat whose turn ended waiting on you and that filed nothing. Its page
;;;   shows its last message. Your answer files it, so it is kept too.
;;;
;;; A question takes the place of the chat's "Needs you" notice: the corner
;;; shows the question, and a click opens its page.

(require 'anchor)
(require 'app-watch)
(require 'apps)
(require 'detail)
(require 'notifications)
(require 'tabulated-list)
(require 'todo)

(domain! 'interaction)
(effects! '(write))

(defcustom 'questions-files-directory "~/"
  "The folder a question's File lines are relative to.")
(defcustom 'questions-low-impact-wait-minutes 240
  "Minutes to wait before a low-impact question auto-proceeds with its suggested action (default 240 = 4 hours). Set to 0 to disable auto-proceed.")
(defcustom 'questions-impact-default-prompt
  "## Question impact\n\nSet `'impact` on every `questions-ask!` call:\n\n- `low` -- Local, easily reversible, and low risk, with a clear `'suggest` the user is likely to accept (naming, minor defaults, internal structure, non-destructive cleanup). Waits 4 hours, then auto-approves with `'suggest`. Never use `low` unless `'suggest` states the exact action you will take.\n- `medium` -- Product, UX, or architecture trade-offs, unclear scope, public API or default changes, or anything with non-trivial rework if wrong. Waits for the user. This is the default when omitted.\n- `high` -- External side effects (email, WhatsApp, Slack, PRs, calendar), deploys, releases, merges, spending, security or permissions, or destructive and hard-to-reverse actions. Waits for the user and sorts to the top.\n\nWhen unsure between two levels, choose the higher one. Mode-specific rules below add to or override these defaults for their domain."
  "Default guidance injected into every chat for deciding a question's impact level.")

(effects! '(pure))

(define *questions-id* "questions")
(define *questions-mode* "questions-mode")
(define *questions-detail-mode* "question-mode")
(define *questions-blocked* "Blocked on your answer: ")
(define *questions-live* "live:")
(define *questions-your-choice* "Your choice")

;; (KEY COMMAND LABEL [TONE]): both keymaps, both key cards and the action bar
(define questions-verbs
  '(("y" "questions-your-choice" "Your choice")
    ("a" "questions-answer" "Write an answer" "good")
    ("o" "questions-open-task" "Open the task")
    ("M-o" "questions-chat" "Open the chat")
    ("x" "questions-drop" "No longer needed" "bad")
    ("v" "questions-toggle-answered" "Open or answered")
    ("g" "questions-refresh" "Refresh")))

(define questions--digits '(1 2 3 4 5 6 7 8 9))
(define (questions--pick-command n) (string-append "questions-pick-" (number->string n)))
(define (questions--keys-card extra)
  (append '(("1-9" "take an option"))
          (map (lambda (v) (list (car v) (string-downcase (caddr v)))) questions-verbs) extra))
(define (questions--key-table)
  (append (map (lambda (v) (list (car v) (cadr v))) questions-verbs)
          (map (lambda (n) (list (number->string n) (questions--pick-command n))) questions--digits)))

;;; ------------------------------------------------------------- the record
;; The notes of a filed question hold one line a fact, "Key: text".

(define (questions--values notes key)
  "every KEY: line of NOTES, in order"
  (let ((pre (string-append key ": ")))
    (map (lambda (l) (string-trim (substring l (string-length pre) (string-length l))))
         (filter (lambda (l) (string-prefix? pre l)) (string-split (or notes "") "\n")))))
(define (questions--value notes key)
  (let ((v (questions--values notes key))) (if (pair? v) (car v) #f)))
(define (questions--parse-notes notes)
  "parse every KEY: value line of NOTES in one pass as an alist ((KEY VALUES...) ...)"
  (if (questions--blank? notes) '()
      (let loop ((lines (string-split notes "\n")) (acc '()))
        (if (null? lines)
            (map (lambda (e) (list (car e) (reverse (cadr e)))) acc)
            (let* ((l (car lines))
                   (pos (string-index l ": ")))
              (if (and pos (> pos 0))
                  (let* ((k (substring l 0 pos))
                         (v (string-trim (substring l (+ pos 2) (string-length l))))
                         (prev (or (alist-get acc k) '())))
                    (loop (cdr lines) (alist-put acc k (cons v prev))))
                  (loop (cdr lines) acc)))))))

(define (questions--one-line s) (string-trim (string-replace (format "~a" s) "\n" " ")))
(define (questions--short s n) (if (> (string-length s) n) (string-append (substring s 0 (- n 1)) "…") s))
(define (questions--label s)
  "an answer's button label: its first words, at most 20 characters"
  (if (<= (string-length s) 20) s
      (let loop ((ws (cdr (string-split s " "))) (acc (car (string-split s " "))))
        (if (or (null? ws) (> (+ (string-length acc) 1 (string-length (car ws))) 20))
            (string-append acc "…")
            (loop (cdr ws) (string-append acc " " (car ws)))))))
(define (questions--blank? s) (or (not (string? s)) (equal? (string-trim s) "")))
(define (questions--has-your-choice? labels)
  (and (find (lambda (l) (equal? (string-downcase (string-trim l)) "your choice")) labels) #t))
(define (questions--normalize-impact v)
  (let ((s (and v (string-downcase (string-trim (format "~a" v))))))
    (and (member s '("low" "medium" "high")) s)))
(define (questions--impact-rank q)
  (let ((i (plist-get q 'impact)))
    (cond ((equal? i "high") "0")
          ((equal? i "low") "2")
          (else "1"))))
(define (questions--impact-severity level)
  (cond ((equal? level "high") 3)
        ((equal? level "medium") 2)
        ((equal? level "low") 1)
        (else 0)))
(define (questions--suggested-answer q)
  "the suggested action for Q: its suggest text, else its first option label, else #f"
  (let ((s (plist-get q 'suggest))
        (opts (plist-get q 'options)))
    (cond ((not (questions--blank? s)) (string-trim s))
          ((pair? opts) (string-trim (car (car opts))))
          (else #f))))
(define (questions--auto-time-label auto-at today)
  (cond ((not (string? auto-at)) "")
        ((and (>= (string-length auto-at) 16) (string-prefix? today auto-at)) (substring auto-at 11 16))
        ((>= (string-length auto-at) 16) (substring auto-at 5 16))
        (else auto-at)))

(define (questions--option s)
  "'Label | what happens' as (LABEL EFFECT)"
  (let ((p (string-split s " | ")))
    (list (string-trim (car p)) (if (pair? (cdr p)) (string-trim (string-join (cdr p) " | ")) ""))))

(define (questions--filed? t) (and (member "question" (or (plist-get t 'tags) '())) #t))
(define (questions--blocked? t)
  (and (equal? (plist-get t 'state) "blocked")
       (string-prefix? *questions-blocked* (or (plist-get t 'status) ""))))

(define (questions--notes props)
  "PROPS of questions-ask! as the lines of the todo's notes"
  (let ((one (lambda (k v) (if (questions--blank? v) '() (list (string-append k ": " (questions--one-line v))))))
        (many (lambda (k vs) (map (lambda (v) (string-append k ": " (questions--one-line v))) (or vs '())))))
    (string-join
      (append (one "Suggest" (plist-get props 'suggest))
              (map (lambda (o)
                     (let ((o (if (pair? o) o (list o))))
                       (string-append "Option: " (questions--one-line (car o))
                                      (if (pair? (cdr o)) (string-append " | " (questions--one-line (cadr o))) ""))))
                   (or (plist-get props 'options) '()))
              (many "Fact" (plist-get props 'facts))
              (many "WhatsApp" (plist-get props 'whatsapp))
              (many "Todo" (plist-get props 'todos))
              (many "File" (plist-get props 'files))
              (one "Impact" (questions--normalize-impact (plist-get props 'impact)))
              (one "Impact-note" (plist-get props 'impact-note))
              (one "Source" (plist-get props 'source))
              (one "Auto-at" (plist-get props 'auto-at))
              (one "Due" (plist-get props 'due))
              (one "Client" (plist-get props 'client))
              (one "Chat" (plist-get props 'chat))
              (one "Line" (plist-get props 'line)))
      "\n")))

(effects! '(read))

(define (questions--group-label g)
  (if (not g) ""
      (let* ((cache (or (job-local 'questions-group-names) '()))
             (hit (assoc g cache)))
        (if hit (cadr hit)
            (let ((name (or (ignore-errors (lambda () (group-name g))) "")))
              (job-local-set! 'questions-group-names (alist-put cache g name))
              name)))))

(define (questions--now)
  (or (job-local 'questions-now)
      (let* ((now (format-time (current-time) "%Y-%m-%d %H:%M"))
             (pair (list now (substring now 0 10))))
        (job-local-set! 'questions-now pair)
        pair)))

(define (questions--record t)
  "todo T as a question"
  (let* ((n (plist-get t 'notes)) (f (questions--filed? t))
         (fields (questions--parse-notes n))
         (vals (lambda (k) (or (alist-get fields k) '())))
         (val (lambda (k) (let ((v (alist-get fields k))) (and (pair? v) (car v)))))
         (status (or (plist-get t 'status) ""))
         (open? (not (member (plist-get t 'state) '("done" "cancelled"))))
         (a (plist-get t 'assignee)))
    (list 'id (plist-get t 'id) 'kind (if f 'filed 'blocked) 'todo t 'open open?
          'question (if f (plist-get t 'title)
                        (substring status (string-length *questions-blocked*) (string-length status)))
          'about (if f #f (plist-get t 'title))
          'suggest (and f (val "Suggest"))
          'options (if f (map questions--option (vals "Option")) '())
          'facts (if f (vals "Fact") '())
          'files (if f (vals "File") '())
          'whatsapp (if f (vals "WhatsApp") '())
          'todos (if f (vals "Todo") '())
          'impact (and f (questions--normalize-impact (val "Impact")))
          'impact-note (and f (val "Impact-note"))
          'source (and f (val "Source"))
          'auto-at (and f (val "Auto-at"))
          'due (and f (val "Due"))
          'line (let ((v (and f (val "Line"))))
                  (and v (string->number v)))
          'chat (or (and f (val "Chat"))
                    (and (string? a) (string-prefix? "chat:" a) a))
          'answer (and (not open?) (or (val "Answer") status))
          'answered (and (not open?) (or (val "Answered") ""))
          'group (plist-get t 'group)
          'client (or (and f (val "Client")) (questions--group-label (plist-get t 'group)))
          'created (or (plist-get t 'created) ""))))

(define (questions--asked-at b)
  "when chat B began to wait on the user, as YYYY-MM-DD HH:MM: stamped when it began, else when its log was last written, else its last activity; \"\" when unknown"
  (let ((t (or (buffer-local-value 'questions-waits-at b)
               ;; the log is written as the turn that asked ends
               (let ((p (ignore-errors (lambda () (chat-log-path b))))) (and (string? p) (let ((m (file-mtime p))) (and (> m 0) m))))
               (let ((a (assoc b *chats-activity*))) (and a (pair? (cdr a)) (cadr a))))))
    (if (number? t) (format-time t "%Y-%m-%d %H:%M") "")))

(define (questions--when q)
  "the short time Q was asked: HH:MM today, else MM-DD"
  (let ((c (or (plist-get q 'created) "")) (today (cadr (questions--now))))
    (cond ((< (string-length c) 16) "")
          ((string-prefix? today c) (substring c 11 16))
          (else (substring c 5 10)))))

(define (questions--live-record b)
  "the question chat B waits on, from its last turn"
  (let ((id (chat-stable-id! b)))
    (list 'id (string-append *questions-live* id) 'kind 'live 'todo #f 'open #t
          'question (let ((w (buffer-local-value 'chat-goal-why b)))
                      (if (questions--blank? w) (string-append (chats-title b) " waits on you") w))
          'about (chats-title b) 'suggest #f 'options '() 'facts '() 'files '() 'whatsapp '() 'todos '()
          'impact #f 'auto-at #f 'due #f 'chat id 'buffer b 'answer #f 'answered #f
          'group (buffer-group b) 'client (questions--group-label (buffer-group b))
          'created (questions--asked-at b))))

(define (questions--waiting-chats &optional awake)
  "the chats whose last turn ended on a question for the user"
  (filter (lambda (b) (and (eq? (buffer-local-value 'chat-goal-status b) 'needs-you)
                           (not (buffer-local-value 'chat-turn-active b))
                           (string? (buffer-local-value 'chat-id b))))
          (or awake (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)))))

(define *questions-permission* "permission:")

(define (questions--pending-permission b)
  "the permission request chat B's agent waits on, or #f"
  (let ((slug (buffer-local-value 'agent-slug b)))
    (and slug (let ((info (ignore-errors (lambda () (agent-info slug)))))
                (and (pair? info) (plist-get info 'permission))))))

(define (questions--permission-pos b)
  "where chat B's newest permission card starts, or #f"
  (let ((p (find (lambda (blk) (equal? (nth 2 blk) "permission")) (agent-blocks b))))
    (and p (car p))))

(define (questions--permission-record b &optional perm)
  "the permission request chat B waits on, as a question; its row goes to the card in the chat"
  (let ((id (chat-stable-id! b)) (p (or perm (questions--pending-permission b))))
    (list 'id (string-append *questions-permission* id) 'kind 'permission 'todo #f 'open #t
          'question (string-append (chats-title b) " asks permission: " (or (plist-get p 'title) "a tool call"))
          'about (chats-title b) 'suggest #f
          'options '(("Allow once" "the call runs, this once") ("Deny" "the call is refused"))
          'facts '() 'files '() 'whatsapp '() 'todos '()
          'impact #f 'auto-at #f 'due #f 'chat id 'buffer b 'pos (questions--permission-pos b) 'answer #f 'answered #f
          'group (buffer-group b) 'client (questions--group-label (buffer-group b))
          'created (questions--asked-at b))))

(define (questions--permission-records &optional awake)
  "the permission requests awake chats wait on, reading each agent once"
  (let loop ((bs (or awake (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)))) (acc '()))
    (if (null? bs) (reverse acc)
        (let* ((b (car bs))
               (p (and (string? (buffer-local-value 'chat-id b)) (questions--pending-permission b))))
          (loop (cdr bs) (if p (cons (questions--permission-record b p) acc) acc))))))

(define (questions--permission-chats)
  "the chats whose agent waits on a permission request"
  (filter (lambda (b) (and (string? (buffer-local-value 'chat-id b)) (questions--pending-permission b)))
          (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t))))

(define (questions--todo-questions)
  (let* ((ts (todo-list))
         (filed (map questions--record (filter questions--filed? ts)))
         (covered (apply append (map (lambda (q) (plist-get q 'todos)) filed))))
    (append filed
            (map questions--record
                 (filter (lambda (t) (and (not (questions--filed? t)) (questions--blocked? t)
                                          (not (member (plist-get t 'id) covered))))
                         ts)))))

(define (questions-of-chat chat-id)
  "(questions-of-chat CHAT-ID) -- the open questions that chat filed"
  (filter (lambda (q) (equal? (plist-get q 'chat) chat-id)) (questions--todo-questions)))

(define (questions--open-all)
  "every open question, the ones whose answer is on its way too"
  (let* ((kept (questions--todo-questions))
         (asked (map (lambda (q) (plist-get q 'chat)) kept))
         (awake (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)))
         (live (filter (lambda (q) (not (member (plist-get q 'chat) asked)))
                       (map questions--live-record (questions--waiting-chats awake)))))
    (map (lambda (x) (nth 3 x))
         (sort (map (lambda (q) (list (or (plist-get q 'due) "9999") (questions--impact-rank q) (plist-get q 'id) q))
                    (append kept live (questions--permission-records awake)))))))

(define (questions-open)
  "(questions-open) -- every open question for the user as plists, the one due first on top"
  (filter (lambda (q) (not (assoc (plist-get q 'id) *questions-sending*))) (questions--open-all)))

(define (questions-answered)
  "(questions-answered) -- every question that was answered or dropped, the newest first"
  (reverse
    (map caddr (sort (map (lambda (t) (let ((q (questions--record t)))
                                        (list (if (questions--blank? (plist-get q 'answered)) (plist-get q 'created) (plist-get q 'answered))
                                              (plist-get q 'id) q)))
                          (todo-list '(state ("done" "cancelled") tag "question")))))))

(define (questions-get id)
  "(questions-get ID) -- the question ID, open or answered, or #f"
  (or (find (lambda (q) (equal? (plist-get q 'id) id)) (questions-open))
      (find (lambda (q) (equal? (plist-get q 'id) id)) (questions-answered))))

(define (questions--page-record id)
  "the question record for detail page ID: in-flight sending state, open, answered, or a recent non-filed answer"
  (let ((sending (alist-get *questions-sending* id)))
    (or (and sending
             (let ((q (find (lambda (x) (equal? (plist-get x 'id) id)) (questions--open-all))))
               (and q (plist-put (plist-put (plist-put q 'open #f) 'sending #t) 'answer sending))))
        (questions-get id)
        (alist-get *questions-recent-answers* id))))

(define (questions--due q)
  "the deadline, or the day of the answer, as (WORD TONE)"
  (let* ((d (plist-get q 'due)) (nt (questions--now)) (now (car nt)) (today (cadr nt)))
    (cond ((plist-get q 'sending) (list "sending" "warn"))
          ((not (plist-get q 'open))
           (let ((a (plist-get q 'answered))) (list (if (>= (string-length (or a "")) 10) (substring a 5 10) "answered") "good")))
          ((and (not d) (equal? (plist-get q 'impact) "low") (plist-get q 'auto-at) (questions--suggested-answer q))
           (list (string-append "auto " (questions--auto-time-label (plist-get q 'auto-at) today)) "dim"))
          ((and (not d) (equal? (plist-get q 'impact) "high"))
           (list "high impact" "bad"))
          ((not d) (list "when you can" "dim"))
          ((string<? d (if (> (string-length d) 10) now today)) (list "overdue" "bad"))
          ((string-prefix? today d) (list (if (> (string-length d) 10) (string-append "today " (substring d 11 16)) "today") "bad"))
          (else (list (string-append "by " (substring d 5 10)) "warn")))))

;;; ------------------------------------------------------------- whatsapp
;; The thread is read behind the page and kept per chat: (JID AT TEXT).
(define *questions-wa* (if (boundp '*questions-wa*) *questions-wa* '()))

(effects! '(read external))
(define (questions--wa-read jid)
  (mcp-call! 'whatsapp "list_messages"
             (string-append "{\"chat_jid\":\"" jid "\",\"limit\":12,\"include_context\":false}")))

(effects! '(pure))
(define (questions--wa-jid s) (car (string-split s " ")))
(define (questions--wa-name s) (let ((p (cdr (string-split s " ")))) (if (pair? p) (string-join p " ") s)))
(define (questions--wa-lines text)
  "the messages of TEXT oldest first, each as (TIME WHO BODY)"
  (let loop ((ls (string-split (or text "") "\n")) (cur #f) (out '()))
    (if (null? ls) (if cur (cons cur out) out)
        (let ((l (car ls)))
          (if (and (string-prefix? "[20" l) (string-contains? l " From: "))
              (let* ((r (string-join (cdr (string-split l " From: ")) " From: ")) (p (string-split r ": ")))
                (loop (cdr ls)
                      (list (substring l 6 17) (if (equal? (car p) "Me") "Us" (car p)) (string-join (cdr p) ": "))
                      (if cur (cons cur out) out)))
              (loop (cdr ls) (if cur (list (car cur) (cadr cur) (string-append (caddr cur) "\n" l)) cur) out))))))

;;; ------------------------------------------------------------- listing
(effects! '(read))
(define (questions--answered-view? buf) (and (buffer-local-value 'questions-answered-view buf) #t))
(define *questions-statuses*
  ;; (KIND LABEL ICON FACE), in the order the sections come
  '((permission "Permission" "◆" "warning")
    (filed "Asked" "?" "link")
    (blocked "Blocked" "■" "error")
    (live "Waiting" "●" "success")))
(define (questions--sep? q) (eq? (plist-get q 'kind) 'sep))
(define (questions--text q &optional buf)
  "the question cell: the question on one line, or a heading row's title with its count in BUF's tab"
  (if (questions--sep? q)
      (list (string-append (plist-get q 'label) " · "
                           (number->string (if (and buf (not (equal? (list-tab buf "group") "all"))) (plist-get q 'n-group) (plist-get q 'n-all))))
            "list-section-name")
      (questions--one-line (plist-get q 'question))))
(define (questions--icon buf q)
  "the status icon of Q as (GLYPH FACE): its kind, or a tick once answered"
  (cond ((questions--sep? q) "")
        ((not (plist-get q 'open)) (list "✓" "success"))
        (else (let ((s (assq (plist-get q 'kind) *questions-statuses*))) (if s (list (caddr s) (cadddr s)) (list "?" "link"))))))
(define (questions--unique qs)
  (let loop ((xs qs) (seen '()) (acc '()))
    (if (null? xs) (reverse acc)
        (let ((id (plist-get (car xs) 'id)))
          (if (member id seen) (loop (cdr xs) seen acc)
              (loop (cdr xs) (cons id seen) (cons (car xs) acc)))))))
(define (questions--in-group? buf q)
  "#t when Q belongs to list BUF's group, the group tab's rows; a heading when its section has one"
  (if (questions--sep? q) (> (plist-get q 'n-group) 0) (equal? (plist-get q 'group) (buffer-group buf))))

(define (questions--rows buf)
  "every question in sections by status, each under a heading row that counts its section in both tabs; the tabs filter"
  (let* ((qs (questions--unique (if (questions--answered-view? buf) (questions-answered) (questions-open))))
         (g (buffer-group buf)))
    (buffer-set-local! buf 'questions-sidebar-dues
      (if (find (lambda (q) (not (equal? (car (questions--due q)) "when you can"))) qs) 'yes 'no))
    (apply append
      (map (lambda (s)
             (let* ((in (filter (lambda (q) (if (eq? (car s) 'other) (not (assq (plist-get q 'kind) *questions-statuses*)) (eq? (plist-get q 'kind) (car s)))) qs))
                    (ing (filter (lambda (q) (equal? (plist-get q 'group) g)) in)))
               (if (null? in) '()
                   (cons (list 'id (string-append "sep:" (cadr s)) 'kind 'sep 'label (cadr s)
                               'n-all (length in) 'n-group (length ing))
                         in))))
           (append *questions-statuses*
                   (list (list 'other "Other" "?" "link")))))))
(define (questions--cells buf q)
  (if (questions--sep? q) (list "" "" (questions--text q buf) "" "")
  (list (questions--icon buf q) (car (questions--due q)) (questions--text q buf) (questions--when q)
        (if (plist-get q 'open) (plist-get q 'client) (questions--one-line (or (plist-get q 'answer) ""))))))
(define (questions--sidebar-dues? buf)
  "#t when a listed question has a deadline or an answer day: the sidebar then keeps a badge column; worked out once a draw"
  (eq? (buffer-local-value 'questions-sidebar-dues buf) 'yes))
(define (questions--sidebar-dues! buf)
  (buffer-set-local! buf 'questions-sidebar-dues
    (if (find (lambda (q) (and (not (questions--sep? q)) (not (equal? (car (questions--due q)) "when you can")))) (questions--rows buf)) 'yes 'no)))
(define (questions--sidebar-due q)
  "the sidebar's badge: the deadline, or nothing when it has none"
  (let ((word (car (questions--due q))))
    (if (equal? word "when you can") "" (string-replace word "today " ""))))
(define (questions--columns buf)
  (let ((done? (questions--answered-view? buf)))
    (list (list "" 1)
          (list (if done? "ANSWERED" "ANSWER BY") 13 'style (lambda (buf q) (list 'badge (cadr (questions--due q)))))
          (list "QUESTION" #f 'left 'end)
          (list "ASKED" 5 'right 'end 'style 'dim)
          (list (if done? "YOUR ANSWER" "ABOUT") (if done? 34 16) 'style 'dim))))
(define (questions--listing) (list-mode-group-buffer *questions-mode*))
(define (questions--list-imenu buf)
  (let ((rows (or (list-entries buf) (questions--rows buf))))
    (filter (lambda (x) x) (map (lambda (q off)
           (and (not (questions--sep? q))
                (list (with-current-buffer buf (lambda () (line-number-at-pos off))) "question" (plist-get q 'question)
                      (string-append (car (questions--due q)) " · " (plist-get q 'client)))))
         rows (list-offsets buf)))))

(effects! '(write display))
(define-list-mode! *questions-mode*
  (list
    'doc (string-append
           "Every question an agent has for you, the one due first on top. Moving the point shows the question's page beside the list: "
           "the suggestion, the options, the facts, the WhatsApp thread, the files and the task. "
           "RET opens the question and the chat that asked it, at the place it asked. 1 to 9 take that option (RET sends it, or add words first), y answers Your choice, a writes your own answer, o opens the task, M-o the chat that asked, "
           "x drops a question you no longer need, v shows the answered ones or the open ones, g reads again. "
           "/ narrows, w watches, q quits. The same keys work on the page.")
    'buffer "*questions*"
    'transient #f
    'selection-face "select"
    'selection-trim 1
    'rows questions--rows
    'key (lambda (buf q) (plist-get q 'id))
    'markable? (lambda (buf q) #f)
    ;; group, the default, keeps this group's questions; all keeps every one
    'local-filter #t
    'tabs (list (list "group" questions--in-group?) (list "all" (lambda (buf q) #t)))
    'columns questions--columns
    'cells questions--cells
    ;; the sidebar: one grid row a question, as the chats list draws it: the
    ;; question takes the width, a deadline badge sits at the right only
    ;; when there is one
    'layouts (list (list 'name 'sidebar 'max-cols (lambda (buf) 52)
                         'columns (lambda (buf) (append (list (list "" 1) (list "QUESTION" #f 'left 'end) (list "" 5 'right 'end 'style 'dim))
                                                      (if (questions--sidebar-dues? buf)
                                                          (list (list "" 9 'right 'end 'style (lambda (buf q) (list 'badge (cadr (questions--due q))))))
                                                          '())))
                         'cells (lambda (buf q) (append (list (questions--icon buf q) (questions--text q buf) (if (questions--sep? q) "" (questions--when q)))
                                                      (if (questions--sidebar-dues? buf) (list (if (questions--sep? q) "" (questions--sidebar-due q))) '()))))
                   (list 'name 'narrow 'max-cols (lambda (buf) 70)
                         'columns (lambda (buf) (take-n (questions--columns buf) 4))
                         'cells (lambda (buf q) (take-n (questions--cells buf q) 4)))
                   (list 'name 'wide 'default #t))
    'preview (lambda (buf q) (unless (questions--sep? q) (questions-show! q)))
    ;; a section a status, as the chats list has them
    'separator? (lambda (buf q) (questions--sep? q))
    'section? (lambda (buf q) (questions--sep? q))
    'section-label (lambda (buf q) (car (questions--text q buf)))
    'total (lambda (buf) (length (filter (lambda (q) (not (questions--sep? q))) (list-entries buf))))
    'title (lambda (buf) (if (questions--answered-view? buf) "Questions you answered" "Questions for you"))
    'noun "question"
    'footer (lambda (buf) (questions--keys-card '(("RET" "open") ("/" "filter") ("w" "watch") ("q" "quit"))))
    'keys (append (questions--key-table) '(("RET" "questions-visit") ("q" "quit-window")))))

;;; ------------------------------------------------------------- page
(define-mode *questions-detail-mode* (lambda () (buffer-set-read-only! (current-buffer) #t)))
(mode-keys! *questions-detail-mode* (append (questions--key-table) '(("RET" "questions-visit"))))
(mode-doc! *questions-detail-mode* "One question and all you need to answer it. 1 to 9 take an option, y answers Your choice, a writes your own answer, o opens the task, M-o the chat that asked, x drops the question, v shows the answered ones or the open ones in the list, g reads again; C-` walks the pages you opened, M-RET keeps this one.")
(detail-name! *questions-detail-mode* (lambda (buf) (string-append "*" (or (buffer-local-value 'questions-name buf) buf) "*")))
(app-detail-keys! *questions-mode* *questions-detail-mode*)
(app-watch-define! *questions-mode*)
(app-watch-define! *questions-detail-mode*)

(effects! '(pure))
(define (questions--page id) (string-append "*questions:" id "*"))

(define (questions--plain s) (string-replace (string-replace s "**" "") "`" ""))
;; a line of reading text the point can stand on
(define (questions--line class text)
  (list 'tag "c-row" 'class class 'text text 'anchor-name (questions--short (questions--one-line text) 110)
        'attrs '(("style" "white-space:pre-wrap"))))
(define (questions--md-line l)
  (let ((x (string-trim l)))
    (cond ((string-prefix? "#" x) (component 'ui/section (list 'title (string-trim (string-replace x "#" "")) 'level 3)))
          ((string-prefix? "- " x) (questions--line "c-bullet" (questions--plain (substring x 2 (string-length x)))))
          (else (questions--line "c-prose" (questions--plain x))))))
(define (questions--md text)
  (let ((ls (filter (lambda (l) (let ((x (string-trim l))) (and (> (string-length x) 0) (not (equal? x "---")))))
                    (string-split (or text "") "\n"))))
    (if (null? ls) (list (component 'ui/empty (list 'text "Nothing here."))) (map questions--md-line ls))))
(define (questions--group title body) (component 'ui/group (list 'title title 'body body)))
(define (questions--last n l) (if (> (length l) n) (list-tail l (- (length l) n)) l))

(effects! '(read))
(define (questions--file-block f)
  (let ((p (expand-file-name (if (or (string-prefix? "/" f) (string-prefix? "~" f)) f
                                 (string-append questions-files-directory f)))))
    (questions--group f (if (file-exists? p) (questions--md (read-file p))
                            (list (component 'ui/empty (list 'text "This file does not exist.")))))))

(define (questions--wa-block w)
  (let ((hit (assoc (questions--wa-jid w) *questions-wa*)))
    (questions--group (string-append "WhatsApp: " (questions--wa-name w))
      (if (not hit) (list (component 'ui/empty (list 'text "Reading the thread…")))
          (let ((ms (questions--wa-lines (caddr hit))))
            (if (null? ms) (list (component 'ui/empty (list 'text "No messages could be read.")))
                (map (lambda (m)
                       (list 'tag "c-row" 'class "c-prose" 'attrs '(("style" "white-space:pre-wrap"))
                             'anchor-name (questions--short (string-append (cadr m) ": " (questions--one-line (caddr m))) 110)
                             'segs (list (list "c-dim" (string-append (car m) "  ")) (list "c-strong" (string-append (cadr m) "  "))
                                         (list "" (string-trim (caddr m))))))
                     ms)))))))

(define (questions--task-block id)
  (let ((t (ignore-errors (lambda () (todo-get id)))))
    (if (not t) (questions--group (string-append "Task " id) (list (component 'ui/empty (list 'text "This task does not exist."))))
        (questions--group (string-append "Task: " (plist-get t 'title) "  ·  " (plist-get t 'state))
          (append (questions--md (plist-get t 'status))
                  (list (component 'ui/section (list 'title "Last steps" 'level 3)))
                  (map (lambda (l) (component 'ui/row (list 'text (questions--short l 400))))
                       (questions--last 5 (filter (lambda (l) (not (string-contains? l " summary turn: "))) (or (plist-get t 'log) '())))))))))

(define (questions--last-reply b)
  "the text of chat B's newest reply, or #f"
  (let ((r (find (lambda (t) (equal? (plist-get t 'role) "assistant"))
                 (or (ignore-errors (lambda () (chat-record b))) '()))))
    (and r (chat-turn-display r))))

(define (questions--page-blocks q)
  (let ((d (questions--due q)) (opts (if (plist-get q 'open) (plist-get q 'options) '())) (t (plist-get q 'todo)))
    (append
      (list (component 'ui/title (list 'text (plist-get q 'question) 'badge (car d) 'tone (cadr d)))
            (component 'ui/meta
              (list 'segs (append (list (list "" (if (equal? (plist-get q 'client) "") "general" (plist-get q 'client))))
                                  (if (questions--blank? (plist-get q 'created)) '()
                                      (list '("c-sep" "  ·  ") (list "c-dim" (string-append "asked " (plist-get q 'created)))))
                                  (let ((imp (plist-get q 'impact))
                                        (note (plist-get q 'impact-note)))
                                    (if imp
                                        (list '("c-sep" "  ·  ")
                                              (list (if (equal? imp "high") "c-strong" "c-dim")
                                                    (string-append imp " impact"
                                                                   (if (questions--blank? note) "" (string-append " (" note ")")))))
                                        '()))
                                  (if (and (plist-get q 'open) (equal? (plist-get q 'impact) "low")
                                           (plist-get q 'auto-at) (questions--suggested-answer q))
                                      (list '("c-sep" "  ·  ")
                                            (list "c-dim"
                                                  (string-append "auto-proceeds at "
                                                                 (questions--auto-time-label (plist-get q 'auto-at) (cadr (questions--now))))))
                                      '())
                                  (if (plist-get q 'source) (list '("c-sep" "  ·  ") (list "c-dim" (plist-get q 'source))) '())
                                  (if (plist-get q 'about) (list '("c-sep" "  ·  ") (list "c-dim" (plist-get q 'about))) '()))))
            )
      ;; the answers are the page's only buttons; the verbs are in the keys bar, as on a todo's page
      (if (plist-get q 'open)
          (list (component 'ui/actions
                  (list 'class "questions-options"
                        'actions (append (map (lambda (o n) (list (questions--pick-command n) (questions--label (car o)) (number->string n) "good"))
                                              (take-n opts 9) (take-n questions--digits (min 9 (length opts))))
                                         (if (or (eq? (plist-get q 'kind) 'permission)
                                                 (questions--has-your-choice? (map car opts)))
                                             '()
                                             (list (list "questions-your-choice" *questions-your-choice* "y")))
                                         (list (list "questions-answer" "Other" "a"))))))
          '())
      (if (plist-get q 'open) '()
          (list (questions--group "Your answer" (questions--md (plist-get q 'answer)))))
      (if (plist-get q 'suggest) (list (questions--group "Suggestion" (list (questions--line "c-prose" (plist-get q 'suggest))))) '())
      (if (pair? (plist-get q 'options))
          (list (questions--group "What each answer does"
                  (map (lambda (o n)
                         (component 'ui/row
                           (append (list 'segs (list (list "c-strong" (string-append (number->string n) "  " (car o)))
                                                     (list "" (string-append "   " (cadr o)))))
                                   (if (plist-get q 'open) (list 'click (questions--pick-command n)) '()))))
                       (take-n (plist-get q 'options) 9) (take-n questions--digits (min 9 (length (plist-get q 'options)))))))
          '())
      (if (pair? (plist-get q 'facts))
          (list (questions--group "What you need to know" (map (lambda (f) (questions--line "c-bullet" f)) (plist-get q 'facts)))) '())
      (if (eq? (plist-get q 'kind) 'live)
          (list (questions--group "What the chat said" (questions--md (questions--last-reply (plist-get q 'buffer)))))
          '())
      (map questions--wa-block (plist-get q 'whatsapp))
      (if (eq? (plist-get q 'kind) 'blocked)
          (append (list (questions--task-block (plist-get q 'id)))
                  (if (questions--blank? (plist-get t 'notes)) '() (list (questions--group "The task's brief" (questions--md (plist-get t 'notes))))))
          '())
      (map questions--task-block (plist-get q 'todos))
      (map questions--file-block (plist-get q 'files))
      (list (list 'tag "c-group" 'class "c-dim" 'text "end")))))

(define (questions--page-imenu buf)
  (map (lambda (r) (list (car r) "part" (caddr r) ""))
       (filter (lambda (r)
                 (let ((n (caddr r)))
                   (or (member n '("Your answer" "Suggestion" "What each answer does" "What you need to know" "What the chat said" "The task's brief"))
                       (string-prefix? "WhatsApp: " n) (string-prefix? "Task: " n) (string-suffix? ".md" n))))
               (anchor-imenu-rows buf))))

(effects! '(write))
(define-style! 'questions-page ".questions-options .c-action { padding: 1px 7px; font-size: .78em; gap: 4px; } .questions-options { gap: 5px; padding: 2px 0 10px; }")

(define (questions--render! buf q)
  (buffer-set-read-only! buf #f)
  ;; a padded reading column, as a todo's page
  (anchor-page! buf (list (component 'ui/page (list 'body (questions--page-blocks q)))))
  (buffer-set-local! buf 'footer-line-blocks
    (list (component 'ui/keys-bar (list 'main (questions--keys-card '(("C-`" "next page") ("M-RET" "keep") ("w" "watch")))))))
  (buffer-set-read-only! buf #t))

(define (questions--claim! buf role)
  (let ((g (group-here)))
    (when (and g (not (equal? (buffer-group buf) g))) (buffer-move-to-group! buf g))
    (app-claim! buf *questions-id* role)))

(define (questions--page! q)
  "Q's page, drawn; shows nothing"
  (let ((buf (questions--page (plist-get q 'id))))
    (unless (buffer-known? buf)
      (buffer-create buf)
      (with-current-buffer buf (lambda () (set-mode! *questions-detail-mode*)))
      (desktop-skip! buf 'render-blocks)
      (desktop-skip! buf 'footer-line-blocks))
    (buffer-set-local! buf 'questions-id (plist-get q 'id))
    (buffer-set-local! buf 'questions-name (questions--short (plist-get q 'question) 60))
    (buffer-set-local! buf 'imenu-index-function 'questions--page-imenu)
    (questions--render! buf q)
    buf))

(effects! '(write external))
(define (questions--wa-fetch! q force)
  "read Q's threads behind the page; one under a minute old stands"
  (for-each
    (lambda (w)
      (let* ((jid (questions--wa-jid w)) (hit (assoc jid *questions-wa*)))
        (when (or force (not hit) (> (- (current-time) (cadr hit)) 60))
          (task-run! (lambda () (questions--wa-read jid))
            (lambda (ok? text)
              (set! *questions-wa* (cons (list jid (current-time) (if (and ok? (string? text)) text ""))
                                         (filter (lambda (x) (not (equal? (car x) jid))) *questions-wa*)))
              (let ((buf (questions--page (plist-get q 'id))) (now (questions-get (plist-get q 'id))))
                (when (and now (buffer-known? buf)) (questions--render! buf now))))
            30000))))
    (plist-get q 'whatsapp)))

(effects! '(write display external))
(define (questions-show! q)
  "(questions-show! QUESTION) -- draw QUESTION's page and show it beside the listing; the focus stays"
  (let ((here (selected-window)))
    (questions--show-at! q #f)
    (when (and here (window-exists? here) (not (equal? (selected-window) here))) (select-window! here))))

(define (questions--show-page! buf)
  "show question page BUF where a question page shows, else in an empty pane, else in the list's detail pane; never a new pane, and the focus stays"
  (let* ((ws (window-list))
         (page (find (lambda (w) (string-prefix? "*questions:" (cadr w))) ws))
         (empty (find (lambda (w) (string-prefix? " *pane*" (cadr w))) ws))
         (w (or (window-showing buf) (and page (car page)) (and empty (car empty)))))
    (if w (begin (window-set-buffer! w buf) w)
        (display-buffer-detail! buf (questions--listing)))))

(define (questions--show-at! q at)
  ;; the detail is always the question's page; RET opens the chat beside it
  (when q
    (let ((buf (questions--page! q)))
      (questions--claim! buf 'detail)
      (questions--wa-fetch! q #f)
      (questions--show-page! buf))))

;;; ------------------------------------------------------------- ask
(effects! '(write))
(define (questions--dismiss-page! id)
  "dismiss question ID's detail page from any window showing it, and kill its buffer"
  (let ((page (questions--page id)))
    (when (buffer-known? page)
      (let loop ()
        (let ((win (window-showing page)))
          (when (and win (window-unwind-or-close! win) (not (equal? (window-showing page) win)))
            (loop))))
      (when (and (buffer-known? page) (not (window-showing page)))
        (buffer-kill! page)))))

(define (questions--drop-stale-pages! &optional open-qs)
  "kill the page of each question that is no longer open, unless a window shows it: a hidden page would come back over a chat"
  (let ((open (map (lambda (q) (questions--page (plist-get q 'id))) (or open-qs (questions-open)))))
    (for-each (lambda (p) (unless (or (member p open) (window-showing p)) (buffer-kill! p)))
              (filter (lambda (n) (string-prefix? "*questions:" n)) (buffer-list)))))

(define (questions--redraw!)
  (let ((open (questions-open)))
    (questions--drop-stale-pages! open)
    (for-each (lambda (b) (when (app-watching? b) (list-refresh! b)))
              (filter buffer-exists? (buffer-find (list 'modes (list *questions-mode*)))))
    (for-each (lambda (b)
                (when (app-watching? b)
                  (if (buffer-shown? b)
                      (let* ((id (buffer-local-value 'questions-id b))
                             (q (and id (or (and (not (alist-get *questions-sending* id))
                                                 (find (lambda (x) (equal? (plist-get x 'id) id)) open))
                                            (questions--page-record id)))))
                        (buffer-clear-dirty! b 'questions-page)
                        (when q (questions--render! b q)))
                      (buffer-when-shown! b 'questions-page
                        (lambda ()
                          (let* ((id (buffer-local-value 'questions-id b))
                                 (q (and id (questions--page-record id))))
                            (when q (questions--render! b q))))))))
              (filter buffer-exists? (buffer-find (list 'modes (list *questions-detail-mode*)))))
  (when (boundp 'chats-question-index-invalidate!) (chats-question-index-invalidate!))
    ;; a compos whose agents-restate! takes no argument runs this file too (the stable one, hot-patched)
    (when (boundp 'agents-restate!)
      (unless (ignore-errors (lambda () (agents-restate! #t) #t))
        (ignore-errors (lambda () (agents-restate!)))))))

;; a live question and a permission request have no page: their row goes to the chat
(define (questions--live? q) (and (memq (plist-get q 'kind) '(live permission)) #t))

(define (questions--notice-options q)
  "the options a notice has buttons for; the page has them all"
  (let ((o (plist-get q 'options))) (if (> (length o) 4) (take-n o 4) o)))

(define (questions--asked-line b)
  "the line of chat B's last reply that asks: the block above its last turn footer"
  (let loop ((o (reverse (buffer-outline b))) (footer #f))
    (cond ((null? o) #f)
          (footer (car (car o)))
          (else (loop (cdr o) (equal? (caddr (car o)) "turn"))))))

(define (questions--at-question! q b)
  "put chat B's point on the line where Q was asked; a waiting chat's question is its last reply's ask"
  (let ((line (or (plist-get q 'line) (and (eq? (plist-get q 'kind) 'live) (questions--asked-line b)))) (pos (plist-get q 'pos)))
    (cond (pos (buffer-goto! b pos) (buffer-windows-follow-point! b))
          (line (buffer-goto-line! b line) (buffer-windows-follow-point! b)))
    b))

(define (questions--open-chat! q)
  "go to the chat that asked Q, where it asked"
  (let ((b (questions--chat-buffer q)))
    (if b (begin (todo--show-chat! b) (questions--at-question! q b)) (message "No chat for this question"))))

(define (questions--notify! q)
  "the corner shows Q until you open it or answer it"
  (let ((page (questions--page (plist-get q 'id))))
    (notifications-resolve! page)
    (let* ((base (or (and (plist-get q 'suggest) (string-append "Suggestion: " (plist-get q 'suggest))) (plist-get q 'about) (plist-get q 'client) ""))
           (imp (plist-get q 'impact))
           (prefix (cond ((and (equal? imp "low") (plist-get q 'auto-at) (questions--suggested-answer q))
                          (string-append "Low impact (auto at " (questions--auto-time-label (plist-get q 'auto-at) (cadr (questions--now))) ") -- "))
                         ((equal? imp "high") "High impact -- ")
                         (else ""))))
      (notify! "question" (plist-get q 'question)
               (string-append prefix base)
             (list 'buffer page 'question (plist-get q 'id) 'sticky #t
                   'actions (if (questions--live? q) '("Open chat")
                                (let ((opts (questions--notice-options q)))
                                  (append (map (lambda (o) (questions--short (car o) 60)) opts)
                                          (if (questions--has-your-choice? (map car opts)) '() (list *questions-your-choice*))
                                          '("Answer…")))))))))

(define (questions--unique-id! id title)
  "two todos filed in one second can share an id: give this one its own, or an answer lands on the other"
  (let ((same (filter (lambda (t) (equal? (plist-get t 'id) id)) (todo-list '(all #t)))))
    (if (< (length same) 2) id
        (let ((new (string-append id "-" (number->string (length same))))
              (mine (find (lambda (t) (equal? (plist-get t 'title) title)) same)))
          (todo--write-span! mine (todo--render (plist-put mine 'id new)))
          new))))

(define (questions--buffer-modes buf)
  "all modes active on BUF: major mode ancestry (root first), minor modes, source buffer modes, and chat-facets"
  (let* ((chain (let loop ((m (buffer-local-value 'mode-name buf)) (acc '()))
                  (if (and m (not (member m acc)))
                      (loop (and (boundp 'mode-get) (mode-get m 'parent)) (cons m acc))
                      acc)))
         (src (and (boundp 'buffer-relation) (buffer-relation buf 'companion)))
         (live-src-modes (if (and src (buffer-exists? src) (boundp 'chat-source-modes))
                             (chat-source-modes src)
                             '()))
         (extra (append (or (buffer-local-value 'minor-modes buf) '())
                        (or (buffer-local-value 'chat-source-modes buf) '())
                        live-src-modes
                        (or (buffer-local-value 'chat-facets buf) '()))))
    (let loop ((xs (append chain extra)) (acc '()))
      (cond ((null? xs) (reverse acc))
            ((or (not (car xs)) (member (car xs) acc)) (loop (cdr xs) acc))
            (else (loop (cdr xs) (cons (car xs) acc)))))))

(define (questions-impact-context &optional buf)
  "(questions-impact-context [BUF]) -- mode-specific impact decision context for BUF (major ancestry, minor modes, companion source modes, and buffer-local questions-impact-context), or #f"
  (let* ((b (or buf (current-buffer)))
         (parts (if (not (and b (buffer-exists? b))) '()
                    (let ((from-modes
                            (map (lambda (m)
                                   (let ((spec (and (boundp 'mode-get) (mode-get m 'questions-impact))))
                                     (cond ((string? spec) (string-trim spec))
                                           ((procedure? spec)
                                            (let ((v (ignore-errors (lambda () (spec b)))))
                                              (and (string? v) (string-trim v))))
                                           (else #f))))
                                 (questions--buffer-modes b)))
                          (local (buffer-local-value 'questions-impact-context b)))
                      (filter (lambda (s) (and (string? s) (not (questions--blank? s))))
                              (append from-modes (list (and (string? local) (string-trim local)))))))))
    (and (pair? parts) (string-join parts "\n\n"))))

(define (questions-impact-prompt &optional buf)
  "(questions-impact-prompt [BUF]) -- full question impact prompt for BUF: the default non-mode rubric plus any mode-specific context"
  (let ((base (and (string? questions-impact-default-prompt) (string-trim questions-impact-default-prompt)))
        (extra (questions-impact-context buf)))
    (cond ((and (not (questions--blank? base)) extra)
           (string-append base "\n\n### Mode-specific impact rules\n\n" extra))
          ((not (questions--blank? base)) base)
          (extra (string-append "## Question impact context\n\n" extra))
          (else #f))))

(define (questions--sync-impact-prompt! buf)
  (when (and buf (buffer-exists? buf) (boundp 'chat-buffer?) (chat-buffer? buf) (boundp 'prompt-part-set!))
    (let ((text (questions-impact-prompt buf)))
      (if text
          (prompt-part-set! buf "questions-impact" text)
          (when (boundp 'prompt-part-remove!) (prompt-part-remove! buf "questions-impact"))))))

(define (mode-questions-impact! mode text-or-fn)
  "(mode-questions-impact! MODE TEXT-OR-FN) -- attach optional impact decision context (string, (lambda (buf) ...), or #f to clear) to MODE; chats wearing MODE, a mode derived from it, a minor mode, or attached to a source buffer in MODE receive it automatically"
  (mode-put! mode 'questions-impact text-or-fn)
  (for-each (lambda (b)
              (when (and (buffer-exists? b) (boundp 'chat-buffer?) (chat-buffer? b)
                         (member mode (questions--buffer-modes b)))
                (questions--sync-impact-prompt! b)))
            (buffer-list))
  text-or-fn)

(define (mode-questions-impact-rule! mode fn)
  "(mode-questions-impact-rule! MODE FN) -- attach a runtime policy function (FN QUESTION PROPS) to MODE (or #f to clear), run at questions-ask! time for chats wearing or attached to MODE"
  (mode-put! mode 'questions-impact-rule fn)
  fn)

(define (questions--chat-impact-hook!)
  (questions--sync-impact-prompt! (current-buffer)))
(add-hook! 'chat-mode-hook 'questions--chat-impact-hook!)
(define (questions--take-modes-hook! chat _src)
  (questions--sync-impact-prompt! chat))
(add-hook! 'chat-take-modes-hook 'questions--take-modes-hook!)

(define (questions--resolve-impact question props &optional buf)
  "run mode-questions-impact-rule! functions and questions-impact-functions hooks (local then global) to raise/supply impact and attach extra facts/reason"
  (let* ((b (or buf (current-buffer)))
         (mode-fns (if (and b (buffer-exists? b) (boundp 'mode-get))
                       (filter (lambda (x) x)
                               (map (lambda (m) (mode-get m 'questions-impact-rule)) (questions--buffer-modes b)))
                       '()))
         (hook-fns (if (boundp 'hook-functions) (hook-functions 'questions-impact-functions) '())))
    (let loop ((fns (append mode-fns hook-fns))
               (impact (questions--normalize-impact (plist-get props 'impact)))
               (reasons (let ((r (plist-get props 'impact-note))) (if (questions--blank? r) '() (list r))))
               (facts '()))
      (if (null? fns)
          (list 'impact impact
                'impact-note (and (pair? reasons) (string-join (reverse reasons) "; "))
                'facts (reverse facts))
          (let* ((p (if (procedure? (car fns)) (car fns) (and (boundp 'hook--fn) (hook--fn (car fns)))))
                 (res (and p (ignore-errors (lambda () (p question props)))))
                 (hook-imp (cond ((not res) #f)
                                 ((pair? res) (questions--normalize-impact (plist-get res 'impact)))
                                 (else (questions--normalize-impact res))))
                 (hook-reason (and (pair? res) (plist-get res 'reason)))
                 (hook-facts (and (pair? res) (plist-get res 'facts)))
                 (next-imp (if (and hook-imp (> (questions--impact-severity hook-imp) (questions--impact-severity impact)))
                               hook-imp
                               impact)))
            (loop (cdr fns)
                  next-imp
                  (if (questions--blank? hook-reason) reasons (cons (questions--one-line hook-reason) reasons))
                  (if (pair? hook-facts) (append (reverse hook-facts) facts) facts)))))))

(define *questions-auto-failed* (if (boundp '*questions-auto-failed*) *questions-auto-failed* '()))
(define (questions--auto-key id) (string-append "questions-auto:" id))
(define (questions--cancel-auto! id)
  (when (boundp 'debounce-cancel!) (debounce-cancel! (questions--auto-key id))))
(define (questions--schedule-auto! q &optional wait-secs)
  (let ((id (plist-get q 'id)))
    (questions--cancel-auto! id)
    (when (and (equal? (plist-get q 'impact) "low")
               (plist-get q 'auto-at)
               (questions--suggested-answer q)
               (boundp 'debounce!))
      (let ((ms (max 0 (* 1000 (or wait-secs (* 60 (max 0 questions-low-impact-wait-minutes)))))))
        (debounce! (questions--auto-key id) ms (lambda (_id) (questions-sweep-low-impact!)) id)))))

(define (questions-ask! question props)
  "(questions-ask! QUESTION PROPS) -- file QUESTION for the user and show it in the corner; answers its id. PROPS: by (who asks), impact (\"low\", \"medium\", or \"high\"; low-impact questions auto-proceed with suggest after questions-low-impact-wait-minutes), suggest (what you would do and why), options ((LABEL EFFECT) ...), facts (what the user must know, one string each), todos (ids of the tasks it is about), files, whatsapp (\"JID NAME\" ...), due (YYYY-MM-DD [HH:MM]), client, group and chat (the calling chat and its group by default). The same QUESTION again replaces its context"
  (let* ((here (current-buffer))
         (chat (or (plist-get props 'chat) (and (chat-buffer? here) (chat-stable-id! here))))
         (group (or (plist-get props 'group) (buffer-group here)))
         (by (or (plist-get props 'by) chat "agent"))
         (title (questions--one-line question))
         (line (and (chat-buffer? here) (equal? chat (chat-stable-id! here))
                    (number->string (length (string-split (buffer-text here) "\n")))))
         (source (or (plist-get props 'source)
                     (and (boundp 'buffer-relation) (buffer-relation here 'companion))))
         (source-modes (questions--buffer-modes here))
         (eval-props (let* ((p (plist-put props 'source-modes source-modes)))
                       (if source (plist-put p 'source source) p)))
         (resolved (questions--resolve-impact question eval-props here))
         (impact (plist-get resolved 'impact))
         (impact-note (plist-get resolved 'impact-note))
         (extra-facts (plist-get resolved 'facts))
         (wait-mins (or questions-low-impact-wait-minutes 0))
         (has-action (or (not (questions--blank? (plist-get props 'suggest))) (pair? (plist-get props 'options))))
         (auto-at (and (equal? impact "low")
                       (or (plist-get props 'auto-at)
                           (and has-action (> wait-mins 0)
                                (format-time (+ (current-time) (* 60 wait-mins)) "%Y-%m-%d %H:%M:%S")))))
         (props2 (let* ((p (plist-put (plist-put props 'chat chat) 'line line))
                        (p (if source (plist-put p 'source source) p))
                        (p (if impact (plist-put p 'impact impact) p))
                        (p (if impact-note (plist-put p 'impact-note impact-note) p))
                        (p (if (pair? extra-facts) (plist-put p 'facts (append (or (plist-get p 'facts) '()) extra-facts)) p)))
                   (if auto-at (plist-put p 'auto-at auto-at) (plist-put p 'auto-at #f))))
         (notes (questions--notes props2))
         (same (find (lambda (q) (and (eq? (plist-get q 'kind) 'filed) (equal? (plist-get q 'question) title)
                                      (equal? (plist-get q 'chat) chat)))
                     (questions--todo-questions)))
         (id (if same
                 (begin (todo-update (plist-get same 'id) (list 'notes notes 'by by)) (plist-get same 'id))
                 (questions--unique-id!
                   (todo-create title (list 'group group 'state "blocked" 'tags '("question") 'notes notes 'by by))
                   title)))
         (rec (questions--record (todo-get id))))
    (set! *questions-auto-failed* (alist-delete *questions-auto-failed* id))
    (questions--schedule-auto! rec (and (equal? impact "low") (not (plist-get props 'auto-at)) (* 60 wait-mins)))
    (unless same (questions--notify! rec))
    (if same (questions-chat-sync! chat) (questions--chat-asked! chat id))
    (questions--redraw!)
    id))

;;; ------------------------------------------------------------- answer
(effects! '(write external spend))
(define (questions--chat-buffer q)
  "the chat that asked, awake or asleep, or #f; never a name no chat has, which a display would make an empty buffer of"
  (let ((c (plist-get q 'chat)) (b (plist-get q 'buffer)))
    (or (and c (chat-buffer c))
        (and b (buffer-known? b) (chat-buffer? b) b)
        (and c (ignore-errors (lambda () (todo--open-chat c (or (plist-get q 'group) (frame-group)))))))))

(define (questions--tell! q text)
  "give the chat that asked the user's answer; answers what happened, in words"
  (let ((b (questions--chat-buffer q)))
    (if (and b (ignore-errors
                 (lambda ()
                   (agent-wake! b 'todo
                     (string-append "The user answered: " (questions--one-line text) "\nQuestion: " (plist-get q 'question) "\nAnswer: " text
                                    (if (pair? (plist-get q 'todos)) (string-append "\nTasks: " (string-join (plist-get q 'todos) ", ")) "")
                                    "\nAct on it now."))
                   #t)))
        "its chat has it"
        "saved, but no chat could be woken")))

(define (questions--close! id text)
  "keep TEXT as the answer of filed question ID"
  (let ((n (or (plist-get (todo-get id) 'notes) "")))
    (todo-update id (list 'notes (string-append n "\nAnswer: " (questions--one-line text)
                                                "\nAnswered: " (format-time (current-time) "%Y-%m-%d %H:%M"))
                          'by todo-user))
    (todo-done id text todo-user)))

(define *questions-sending* (if (boundp '*questions-sending*) *questions-sending* '()))
(define *questions-recent-answers* (if (boundp '*questions-recent-answers*) *questions-recent-answers* '()))

(define (questions--record-answer! q text)
  "keep the user's answer TEXT to Q with it and on its tasks, close it, and show it in the chat that asked; a permission answer goes to its agent"
  (let ((id (plist-get q 'id))
        (note (string-append "The user's answer, " (format-time (current-time) "%Y-%m-%d %H:%M") ": " text
                             "\n(to: " (plist-get q 'question) ")"))
        (kind (plist-get q 'kind)))
    (cond ((eq? kind 'permission)
           (let* ((t (string-downcase (string-trim text)))
                  (slug (buffer-local-value 'agent-slug (plist-get q 'buffer))))
             (cond ((string-prefix? "allow" t) (agent-answer-permission! slug "allow_once" "allow"))
                   ((or (string-prefix? "deny" t) (string-prefix? "reject" t)) (agent-answer-permission! slug "reject_once" "reject"))
                   (else (agent-answer-permission! slug "reject_once" "reject")
                         (ignore-errors (lambda () (agent-wake! (plist-get q 'buffer) 'todo
                                                     (string-append "The user denied the call and said: " text))))))))
          ((eq? kind 'filed)
           (for-each (lambda (x) (ignore-errors (lambda () (todo-update x (list 'note note 'by todo-user))))) (plist-get q 'todos))
           (questions--close! id text))
          ((eq? kind 'blocked)
           (todo-update id (list 'state "todo" 'note note 'log (string-append "answered: " text) 'by todo-user)))
          ;; a chat that filed nothing: file it now, so the question and the answer are kept
          ((plist-get q 'group)
           (let* ((said (or (ignore-errors (lambda () (subagent-last-assistant (plist-get q 'buffer)))) ""))
                  (title (questions--one-line (plist-get q 'question)))
                  (new (questions--unique-id!
                         (todo-create title
                           (list 'group (plist-get q 'group) 'state "blocked" 'tags '("question") 'by (plist-get q 'chat)
                                 'notes (questions--notes
                                          (list 'chat (plist-get q 'chat)
                                                'facts (map questions--plain
                                                            (filter (lambda (l) (not (questions--blank? l))) (string-split said "\n")))))))
                         title)))
             (questions--close! new text))))
    (unless (eq? kind 'filed)
      (set! *questions-recent-answers*
        (alist-put *questions-recent-answers* id
          (plist-put (plist-put (plist-put q 'open #f) 'answer text)
                     'answered (format-time (current-time) "%Y-%m-%d %H:%M")))))
    (questions--cancel-auto! id)
    (notifications-resolve! (questions--page id))
    (questions-chat-sync! (plist-get q 'chat))))

(define (questions-answer! id text &optional keep-pane?)
  "(questions-answer! ID TEXT) -- the user's answer to question ID: kept with it and on its tasks, then given to the chat that asked; only the user answers"
  (let ((q (find (lambda (q) (equal? (plist-get q 'id) id)) (questions--open-all))))
    (if (not q) "that question is already closed"
        (begin
          (questions--record-answer! q text)
          ;; a permission answer goes to the agent itself, which goes on with its turn
          (let ((r (if (eq? (plist-get q 'kind) 'permission) "the chat goes on" (questions--tell! q text))))
            (unless keep-pane? (questions--dismiss-page! id))
            (questions--redraw!) r)))))

(define (questions-answer-later! id text &optional keep-pane?)
  "(questions-answer-later! ID TEXT) -- like questions-answer!, but the question leaves the list now and its chat is woken in a task; when the chat cannot take the answer, nothing is kept and the question comes back"
  (let ((q (find (lambda (q) (equal? (plist-get q 'id) id)) (questions--open-all))))
    (cond ((not q) "that question is already closed")
          ((assoc id *questions-sending*) "sending to its chat")
          ((eq? (plist-get q 'kind) 'permission) (questions-answer! id text keep-pane?))
          (else
           (questions--cancel-auto! id)
           (set! *questions-sending* (alist-put *questions-sending* id text))
           (notifications-resolve! (questions--page id))
           (unless keep-pane? (questions--dismiss-page! id))
           (questions--redraw!)
           (task-spawn
             (lambda ()
               (let ((ok (ignore-errors (lambda () (equal? (questions--tell! q text) "its chat has it")))))
                 (when ok (ignore-errors (lambda () (questions--record-answer! q text))))
                 (set! *questions-sending* (alist-delete *questions-sending* id))
                 (unless ok
                   (when (equal? (plist-get q 'impact) "low")
                     (set! *questions-auto-failed* (alist-put *questions-auto-failed* id #t)))
                   (questions--notify! q))
                 (questions--redraw!)
                 (unless ok
                   (message (string-append "The chat could not take your answer; the question is back: "
                                           (questions--short (plist-get q 'question) 60)))))))
           "sending to its chat"))))

(define (questions-sweep-low-impact!)
  "(questions-sweep-low-impact!) -- auto-proceed any open low-impact question whose wait time has elapsed, using its suggested action; answers the list of ids acted on"
  (let ((now (format-time (current-time) "%Y-%m-%d %H:%M:%S"))
        (acted '()))
    (for-each
      (lambda (q)
        (let ((id (plist-get q 'id))
              (at (plist-get q 'auto-at))
              (suggested (questions--suggested-answer q)))
          (when (and (eq? (plist-get q 'kind) 'filed)
                     (equal? (plist-get q 'impact) "low")
                     (string? at)
                     (not (string<? now at))
                     suggested
                     (plist-get q 'chat)
                     (not (alist-get *questions-auto-failed* id)))
            (questions-answer-later! id (string-append "Proceed with suggested action (auto, low impact): " suggested))
            (set! acted (cons id acted)))))
      (questions-open))
    (reverse acted)))

;;; ------------------------------------------------------------- notices
;; What agents-goal-notify! asks: a chat came to wait on the user, or no
;; longer does.
(effects! '(write display))
(effects! '(pure))
(define (questions--transcript-text q)
  "Q as plain lines of its chat's history: the question, then each option"
  (string-append "\n── question: " (plist-get q 'question) " ──\n"
                 (apply string-append
                        (map (lambda (o) (string-append "  · " (car o)
                                                        (if (questions--blank? (cadr o)) "" (string-append " — " (cadr o))) "\n"))
                             (plist-get q 'options)))))

(effects! '(write))
(define (questions--post! b id)
  "write question ID into chat B's history as its card, once"
  (let ((q (questions-get id)) (slug (agent-slug-of b)))
    (when (and q slug (not (find (lambda (x) (and (equal? (nth 2 x) "filed-question") (equal? (nth 3 x) id))) (agent-blocks b))))
      (let ((start (agent-render! slug (questions--transcript-text q) "agent-question")))
        (agent-block-push! b start (agent-mark slug) "filed-question"
          (list id (plist-get q 'question) (map car (plist-get q 'options))
                (and (not (plist-get q 'open)) (or (plist-get q 'answer) ""))))))))

(define (questions--flush! b)
  "the questions chat B asked during its turn go into its history"
  (let ((pending (or (buffer-local-value 'questions-to-post b) '())))
    (when (pair? pending)
      (buffer-set-local! b 'questions-to-post '())
      (for-each (lambda (id) (questions--post! b id)) pending))))

(define (questions--sync-buffer! b)
  (unless (buffer-local-value 'chat-turn-active b) (questions--flush! b))
  (let* ((bs (agent-blocks b))
         (new (map (lambda (x)
                     (if (and (equal? (nth 2 x) "filed-question") (not (string? (nth 6 x))))
                         (let ((q (questions-get (nth 3 x))))
                           (if (and q (not (plist-get q 'open)))
                               (append (take-n x 6) (list (or (plist-get q 'answer) "")))
                               x))
                         x))
                   bs)))
    (unless (equal? new bs) (buffer-set-local! b 'agent-blocks new))
    (chat-view-sync! b)))

(define (questions-chat-sync! chat-id)
  "(questions-chat-sync! CHAT-ID) -- the live chat CHAT-ID shows each question it asked in its history, answerable there: one asked during a turn goes in when the turn ends, and an answered one shows its answer"
  (let ((b (and (string? chat-id) (chat-buffer chat-id))))
    (when (and b (buffer-exists? b) (boundp 'agent-render!)) (questions--sync-buffer! b))))

(define (questions--chat-asked! chat id)
  (let ((b (and (string? chat) (chat-buffer chat))))
    (when (and b (buffer-exists? b))
      (buffer-set-local! b 'questions-to-post
        (append (or (buffer-local-value 'questions-to-post b) '()) (list id)))
      (questions-chat-sync! chat))))

(add-hook! (list 'agent-turn-end 'questions)
  (lambda (slug reason ok?)
    (let ((b (agent-buf slug)))
      (when (and b (buffer-exists? b) (pair? (or (buffer-local-value 'questions-to-post b) '())))
        (questions--flush! b)
        (questions--sync-buffer! b)))))

(define (questions-chat-waits! buf)
  "(questions-chat-waits! BUF) -- chat BUF waits on the user: show its question in the corner, unless it filed one, which shows already"
  (unless (buffer-local-value 'questions-waits-at buf) (buffer-set-local! buf 'questions-waits-at (current-time)))
  (when (null? (questions-of-chat (chat-stable-id! buf)))
    (questions--notify! (questions--live-record buf)))
  (questions--redraw!))

(define (questions-permission-changed! buf)
  "(questions-permission-changed! BUF) -- chat BUF's agent asked for a permission, or had its answer: the listing reads again"
  (questions--redraw!))

(define (questions-chat-resumed! buf)
  "(questions-chat-resumed! BUF) -- chat BUF no longer waits: take its unfiled question away"
  (buffer-set-local! buf 'questions-waits-at #f)
  (notifications-resolve! (questions--page (string-append *questions-live* (chat-stable-id! buf))))
  (questions--redraw!))

(define (questions--todo-moved! old new who text)
  "a task stopped on a question shows it; one that moved on takes it away"
  (cond ((and (questions--blocked? new) (not (questions--filed? new))) (questions--notify! (questions--record new)))
        ((equal? (plist-get old 'state) "blocked") (notifications-resolve! (questions--page (plist-get new 'id)))))
  (when (or (questions--filed? new) (questions--blocked? new) (equal? (plist-get old 'state) "blocked"))
    (questions-chat-sync! (plist-get (questions--record new) 'chat))
    (questions--redraw!)))
(add-hook! 'todo-state-functions 'questions--todo-moved!)

;;; ------------------------------------------------------------- commands
(effects! '(read))
(define (questions--at)
  (let ((id (buffer-local-value 'questions-id (current-buffer))))
    (if id (questions--page-record id)
        (let* ((l (questions--listing)) (q (and (buffer-known? l) (list-current l)))) (and q (not (questions--sep? q)) q)))))

(effects! '(write display external spend))
(define (questions--after!)
  "after an answer the next question's page takes the pane when the listing shows"
  (let ((l (questions--listing)))
    (when (buffer-known? l)
      (list-refresh! l)
      (when (window-showing l)
        (let ((n (list-current l)))
          (when (and n (not (questions--sep? n))) (questions-show! n)))))))

(define (questions--with fn)
  "run FN on the open question at hand"
  (let ((q (questions--at)))
    (cond ((not q) (message "No question here"))
          ((not (plist-get q 'open)) (message "This question is answered"))
          (else (fn q)))))

(define (questions--send! q initial &optional stay anchor)
  "ask for the answer to Q, INITIAL typed already, and send it; STAY leaves the windows alone; ANCHOR anchors the prompt inside a window"
  (read-string (string-append "Answer: " (questions--short (plist-get q 'question) 70) " ")
    (lambda (text)
      (if (questions--blank? text) (message "Nothing sent")
          (let* ((id (plist-get q 'id))
                 (r (questions-answer-later! id (string-trim text) (not stay))))
            (unless stay
              (questions--after!)
              (questions--dismiss-page! id))
            (message (string-append "Answered: " r)))))
    'initial (or initial "")
    'anchor anchor))

(define (questions--chat-click buf click)
  "a button on a question card in a chat: chat-question:N:ID sends option N, answer: asks for your words, open: shows its page"
  (and (string-prefix? "chat-question:" click)
       (let* ((parts (string-split (substring click 14 (string-length click)) ":"))
              (n (car parts)) (id (string-join (cdr parts) ":"))
              (q (find (lambda (q) (equal? (plist-get q 'id) id)) (questions-open))))
         (cond ((not q)
                (message "That question is closed")
                (questions-chat-sync! (chat-stable-id! buf)))
               ((equal? n "open") (questions-visit! id))
               ((equal? n "answer") (questions--send! q #f #t buf))
               ((equal? n "your-choice")
                (message (string-append "Answered " *questions-your-choice* ": "
                                        (questions-answer-later! id *questions-your-choice*))))
               (else
                (let ((o (plist-get q 'options)) (i (string->number n)))
                  (when (and i (< i (length o)))
                    (message (string-append "Answered " (car (list-ref o i)) ": "
                                            (questions-answer-later! id (car (list-ref o i)))))))))
         #t)))
(add-hook! (list 'block-click 'questions-chat) questions--chat-click)

(define (questions-notice-act! id n)
  "(questions-notice-act! ID N) -- button N (from 0) on question ID's notice: an option button sends that option as the answer, the last button opens an empty answer prompt; no window changes"
  (let ((q (find (lambda (q) (equal? (plist-get q 'id) id)) (questions-open))))
    (if (not q)
        (begin (notifications-resolve! (questions--page id)) (message "That question is closed"))
        (if (questions--live? q) (questions--open-chat! q)
        (let* ((opts (questions--notice-options q))
               (has-yc (questions--has-your-choice? (map car opts)))
               (k (length opts)))
          (cond ((< n k)
                 (let ((pick (car (list-ref opts n))))
                   (message (string-append "Answered " pick ": " (questions-answer-later! (plist-get q 'id) pick)))))
                ((and (not has-yc) (= n k))
                 (message (string-append "Answered " *questions-your-choice* ": " (questions-answer-later! (plist-get q 'id) *questions-your-choice*))))
                (else
                 (questions--send! q #f #t #f))))))))

(for-each
  (lambda (n)
    (define-command (questions--pick-command n) (string-append "Answer with option " (number->string n))
      (lambda ()
        (questions--with
          (lambda (q)
            (if (> n (length (plist-get q 'options))) (message "No such option; a writes your own answer")
                (questions--send! q (car (list-ref (plist-get q 'options) (- n 1))) #f #t)))))))
  questions--digits)

(define (questions--show-beside! c page)
  "show the asking chat C in an existing pane beside PAGE using mode affinity; never adds or splits a pane. Answers the window"
  (panes-display-beside! c page))

(define-command "questions-visit" "Show this question's page, and the chat that asked it where it asked; the focus stays"
  (lambda ()
    (let ((q (questions--at)) (here (selected-window)))
      (if (not q) (message "No question here")
          (let* ((page (questions--page! q)) (c (questions--chat-buffer q)))
            (questions--claim! page 'detail)
            (questions--wa-fetch! q #f)
            (questions--show-page! page)
            (when c
              (unless (window-showing c) (questions--show-beside! c page))
              (questions--at-question! q c))
            (when (and here (window-exists? here) (not (equal? (selected-window) here))) (select-window! here)))))))

(define-command "questions-your-choice" "Answer with Your choice, letting the agent decide"
  (lambda ()
    (questions--with
      (lambda (q)
        (if (eq? (plist-get q 'kind) 'permission)
            (message "A permission request: 1 allows it, 2 denies it")
            (questions--send! q *questions-your-choice* #f #t))))))
(define-command "questions-answer" "Write your own answer to this question"
  (lambda () (questions--with (lambda (q) (questions--send! q #f #f #t)))))
(define-command "questions-open-task" "Open the task this question is about"
  (lambda ()
    (let ((q (questions--at)))
      (cond ((not q) (message "No question here"))
            ((pair? (plist-get q 'todos)) (todo-show-detail! (car (plist-get q 'todos))))
            ((plist-get q 'todo) (todo-show-detail! (plist-get q 'id)))
            (else (message "No task for this question; c opens its chat"))))))
(define-command "questions-chat" "Go to the chat that asked"
  (lambda ()
    (let ((q (questions--at))) (if q (questions--open-chat! q) (message "No chat for this question")))))
(define-command "questions-drop" "Drop this question: it no longer needs an answer"
  (lambda ()
    (questions--with
      (lambda (q)
        (cond ((eq? (plist-get q 'kind) 'blocked) (message "This one is the task itself: answer it, or o opens the task"))
              ((eq? (plist-get q 'kind) 'permission) (message "A permission request: 1 allows it, 2 denies it"))
              (else
               (y-or-n "Drop this question? "
                 (lambda ()
                   (if (eq? (plist-get q 'kind) 'live)
                       (let ((cb (plist-get q 'buffer)))
                         (when (and cb (buffer-known? cb))
                           (buffer-set-local! cb 'chat-goal-status 'idle)
                           (buffer-set-local! cb 'chat-goal-why "")
                           (run-hook-with-args 'chat-status-hook cb 'idle "")))
                       (questions--close! (plist-get q 'id) "No longer needed"))
                   (questions--cancel-auto! (plist-get q 'id))
                   (notifications-resolve! (questions--page (plist-get q 'id)))
                   (questions--after!)
                   (questions--dismiss-page! (plist-get q 'id))
                   (message "Dropped"))
                 #f #t)))))))
(define-command "questions-toggle-answered" "Show the questions you answered, or the open ones"
  (lambda ()
    (let ((l (questions--listing)))
      (when (buffer-known? l)
        (buffer-set-local! l 'questions-answered-view (not (questions--answered-view? l)))
        (buffer-set-local! l 'list-layout-cache #f)
        (questions--after!)))))
(define-command "questions-refresh" "Read the questions and this page again"
  (lambda ()
    (let ((l (questions--listing)) (q (questions--at)))
      (when (buffer-known? l) (list-refresh! l))
      (when q
        (let ((b (questions--page (plist-get q 'id)))) (when (buffer-known? b) (questions--render! b q)))
        (questions--wa-fetch! q #t)))))

;;; ------------------------------------------------------------- the way in
(define (questions-list!)
  "the listing of this group, made and drawn; shows nothing"
  (let ((buf (questions--listing)))
    (buffer-create buf)
    (questions--claim! buf 'list)
    (with-current-buffer buf (lambda () (set-mode! *questions-mode*)))
    (buffer-set-local! buf 'imenu-index-function 'questions--list-imenu)
    buf))

(define-command "questions" "Every question an agent has for you, each with the context to answer it"
  (lambda ()
    (let ((buf (questions-list!)))
      (app-open! buf)
      (questions-show! (list-current buf))
      buf)))
(app-entry! "questions")

(define (questions-visit! id)
  "(questions-visit! ID) -- open question ID's page (or its chat when live) in an existing pane without opening the sidebar or adding a column; what a click on its notice does"
  (let ((q (questions-get id)))
    (cond ((not q) (message "That question is closed"))
          ((questions--live? q) (questions--open-chat! q))
          (else
            (let ((page (questions--page! q)))
              (questions--claim! page 'detail)
              (questions--wa-fetch! q #f)
              (if (window-showing (questions--listing))
                  (let ((win (questions--show-page! page)))
                    (when (and win (window-exists? win)) (select-window! win)))
                  (switch-to-buffer-in-group! page)))))))

(effects! '(read))
(public! 'questions-open "(questions-open) -- every open question for the user as plists, the one due first on top")
(public! 'questions-answered "(questions-answered) -- every question that was answered or dropped, the newest first; read it before you ask something again")
(public! 'questions-get "(questions-get ID) -- the question ID, open or answered, or #f")
(public! 'questions-of-chat "(questions-of-chat CHAT-ID) -- the open questions that chat filed")
(public! 'questions-impact-context "(questions-impact-context [BUF]) -- mode-specific impact decision context for BUF (major ancestry, minor modes, companion source modes, and buffer-local questions-impact-context), or #f")
(public! 'questions-impact-prompt "(questions-impact-prompt [BUF]) -- full question impact prompt for BUF: the default non-mode rubric plus any mode-specific context")
(effects! '(write))
(public! 'questions-chat-sync! "(questions-chat-sync! CHAT-ID) -- the live chat CHAT-ID shows each question it asked in its history, answerable there; an answered one shows its answer")
(public! 'questions-permission-changed! "(questions-permission-changed! BUF) -- chat BUF's agent asked for a permission, or had its answer: M-x questions reads again")
(effects! '(read))
(effects! '(write))
(public! 'mode-questions-impact! "(mode-questions-impact! MODE TEXT-OR-FN) -- attach optional impact decision context (string, (lambda (buf) ...), or #f to clear) to MODE for chats wearing or attached to it")
(public! 'mode-questions-impact-rule! "(mode-questions-impact-rule! MODE FN) -- attach an optional runtime policy hook (FN QUESTION PROPS) to MODE for chats wearing or attached to it")
(public! 'questions-ask! "(questions-ask! QUESTION PROPS) -- file a question for the user in M-x questions; PROPS: by impact (\"low\", \"medium\", or \"high\"; low-impact questions auto-proceed with suggest after questions-low-impact-wait-minutes; modes may also inject rules via mode-questions-impact! and questions-impact-functions) suggest options ((LABEL EFFECT) ...) where LABEL is two or three words for a button; facts todos files whatsapp (\"JID NAME\") due client group chat; the same QUESTION again replaces its context; answers its id, and your chat is woken with the answer")
(effects! '(write external spend))
(public! 'questions-answer! "(questions-answer! ID TEXT) -- record the user's own answer to question ID and wake the chat that asked; only the user answers")
(public! 'questions-answer-later! "(questions-answer-later! ID TEXT) -- like questions-answer!, but the question leaves the list now and its chat is woken in a task; it comes back when the chat cannot take the answer")
(public! 'questions-sweep-low-impact! "(questions-sweep-low-impact!) -- auto-proceed any open low-impact question whose wait time has elapsed using its suggested action")
(effects! '(write display external))
(public! 'questions-visit! "(questions-visit! ID) -- open M-x questions with question ID's page")

(when (boundp 'cron-define!)
  (cron-define! "questions-auto" "* * * * *" 'call 'questions-sweep-low-impact! 'save #f))
(when (boundp 'debounce!)
  (debounce! 'questions-auto-boot 5000 (lambda (_) (questions-sweep-low-impact!)) #f))
(for-each (lambda (b)
            (when (and (buffer-exists? b) (boundp 'chat-buffer?) (chat-buffer? b))
              (questions--sync-impact-prompt! b)))
          (buffer-list))

(provide 'questions)
