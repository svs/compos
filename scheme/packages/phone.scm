;;; phone.scm --- the phone client's policy
;;;
;;; The phone client (/m, Compos.Ui.MobileLive) shows one buffer at a
;;; time and has no keys. Its tab bar has five places: the chats, the
;;; apps, the buffers, the groups and M-x. Each list here answers the rows the
;;; phone draws, and each action here is what a tap does. The phone's
;;; frame keeps the single layout, so what the phone shows never changes
;;; the windows of the same group on the desktop.

(domain! 'interaction)
(effects! '(read))

(define phone-list-max 200)

;; the chats of any group that lead the chat list, for a quick way back
(define phone-recent-max 5)

(define (phone--terms q)
  (filter (lambda (s) (not (equal? s "")))
          (string-split (string-downcase (string-trim (or q ""))) " ")))

(define (phone--match? terms . texts)
  (let ((hay (string-downcase (apply string-append (map (lambda (t) (string-append (or t "") " ")) texts)))))
    (let loop ((ts terms))
      (cond ((null? ts) #t)
            ((string-contains? hay (car ts)) (loop (cdr ts)))
            (else #f)))))

(define (phone--group-label g)
  (if (and (string? g) (group-resolve-id g)) (group-display-name g) ""))

(define (phone--recent-buffers)
  "(NAME GROUP) of every buffer, the most recent first"
  (map (lambda (r) (list (car r) (nth 2 r)))
       (car (cdr (buffer-rows (list 'sort 'recent 'limit phone-list-max 'fields '(name group)))))))

(define (phone--list-of buf)
  "the list the page BUF was opened from, or #f. A chat is no list's page here"
  (and (string? buf) (buffer-exists? buf) (not (chat-buffer? buf))
       (let ((list-buf (buffer-parent buf 'detail)) (owner (buffer-parent buf)))
         (cond ((and list-buf (not (equal? list-buf buf))) list-buf)
               ((and owner (not (equal? owner buf)) (list-mode-of owner)) owner)
               (else #f)))))

(define (phone-view buf)
  "(GROUP-LABEL CHAT? STARRED? LLM LIST): what the phone's header shows for BUF;
   LLM is a chat's model, led by its preset, or #f; LIST is the list a page was
   opened from, or #f"
  (let* ((chat (and buf (buffer-exists? buf) (chat-buffer? buf) #t))
         (preset (and chat (dash--preset buf))))
    (list (phone--group-label (frame-group)) chat (and chat (chat-starred? buf))
          (and chat (string-append (if preset (string-append preset " · ") "") (dash--model buf)))
          (phone--list-of buf))))

(define (phone--chat-activity chat state)
  "\"asking\" while CHAT waits on you, \"working\" while it works, else \"\""
  (let ((s (ignore-errors (lambda () (chat-row-status chat)))))
    (cond ((eq? s 'needs_attention) "asking")
          ((memq s '(running starting)) "working")
          ((equal? state "streaming") "working")
          (else ""))))

(define (phone-chats q cur)
  "((SECTION ((NAME TITLE SUB CURRENT? STATE ACTIVITY) ...)) ...): every chat. The
   last few you used lead, whatever their group, without CUR: the first row is the
   chat you came from. Then this group's, then the others, each part the starred chats first and then the most
   recent. A starred chat's TITLE opens with a star. SUB is the chat's group and its state; STATE is the state alone and
   ACTIVITY \"working\", \"asking\" or \"\". Q narrows
   by words, and then no part is for the last used."
  (let* ((terms (phone--terms q))
         (here (frame-group))
         (chats (chat-list))
         (recent (filter (lambda (r) (member (car r) chats)) (phone--recent-buffers)))
         (seen (map car recent))
         (rest (map (lambda (c) (list c (buffer-group c)))
                    (filter (lambda (c) (not (member c seen))) chats)))
         (last (if (null? terms)
                   (let ((others (remove (lambda (r) (equal? (car r) cur)) recent)))
                     (take others (min phone-recent-max (length others))))
                   '()))
         (all (let ((every (remove (lambda (r) (member r last)) (append recent rest))))
                (append (filter (lambda (r) (chat-starred? (car r))) every)
                        (remove (lambda (r) (chat-starred? (car r))) every))))
         (here? (lambda (r) (and here (equal? (cadr r) here))))
         (row (lambda (r)
                (let* ((name (car r))
                       (state (or (ignore-errors (lambda () (chats-row-label name))) ""))
                       (g (phone--group-label (cadr r))))
                  (list name (if (chat-starred? name) (string-append "★ " name) name)
                        (cond ((equal? state "") g)
                              ((equal? g "") state)
                              (else (string-append g " · " state)))
                        (equal? name cur)
                        state
                        (phone--chat-activity name state)))))
         (keep (lambda (rs) (filter (lambda (x) (phone--match? terms (cadr x) (caddr x))) (map row rs)))))
    (filter (lambda (s) (pair? (cadr s)))
            (list (list "recent" (keep last))
                  (list (if here (phone--group-label here) "chats") (keep (filter here? all)))
                  (list (if here "other groups" "chats") (keep (filter (lambda (r) (not (here? r))) all)))))))

(define (phone-buffers q cur)
  "((SECTION ((NAME TITLE SUB CURRENT?) ...)) ...): the buffers that are
   not chats, this group's first, then the others. Q narrows by words."
  (let* ((terms (phone--terms q))
         (here (frame-group))
         (rows (filter (lambda (r) (not (chat-buffer? (car r)))) (phone--recent-buffers)))
         (row (lambda (r) (list (car r) (car r) (phone--group-label (cadr r)) (equal? (car r) cur))))
         (keep (lambda (rs) (filter (lambda (x) (phone--match? terms (cadr x) (caddr x))) (map row rs))))
         (mine (keep (filter (lambda (r) (and here (equal? (cadr r) here))) rows)))
         (others (keep (filter (lambda (r) (not (and here (equal? (cadr r) here)))) rows))))
    (filter (lambda (s) (pair? (cadr s)))
            (list (list (if here (phone--group-label here) "buffers") mine)
                  (list "other groups" others)))))

(define (phone-groups q)
  "((ID LABEL SUB CURRENT?) ...): the groups, the most recent first"
  (let ((here (frame-group)) (terms (phone--terms q)))
    (filter (lambda (row) (phone--match? terms (cadr row)))
            (map (lambda (id) (list id (group-display-name id) "" (equal? id here)))
                 (group-ids-mru)))))

(define (phone--app-of mode apps)
  "the app MODE belongs to: of the apps that list it, the one with the fewest
   modes. ats lists the clients board's modes too, and they are ats-clients'."
  (let loop ((as apps) (best #f))
    (cond ((null? as) best)
          ((and (member mode (plist-get (car as) 'modes))
                (or (not best) (< (length (plist-get (car as) 'modes)) (length (plist-get best 'modes)))))
           (loop (cdr as) (car as)))
          (else (loop (cdr as) best)))))

(define (phone--group-apps)
  "((APP BUFFERS) ...): the apps with a buffer in this group, and those
   buffers, the most recent first. A buffer counts for one app, its own."
  (let* ((here (frame-group))
         (rows (if here
                   (filter (lambda (r) (equal? (nth 2 r) here))
                           (cadr (buffer-rows '(sort recent limit 1000 fields (name group mode)))))
                   '()))
         (apps (if (null? rows) '() (app-registry-apps)))
         (owned (map (lambda (r) (list (car r) (phone--app-of (nth 3 r) apps))) rows)))
    (filter (lambda (x) (pair? (cadr x)))
            (map (lambda (a)
                   (list a (map car (filter (lambda (o) (eq? (cadr o) a)) owned))))
                 apps))))

(define (phone-apps q)
  "((GROUP ((ENTRY NAME DOC CURRENT?) ...))): the apps open in this group.
   Q narrows by words."
  (let* ((terms (phone--terms q))
         (rows (filter (lambda (row) (phone--match? terms (cadr row) (caddr row)))
                       (map (lambda (x)
                              (let ((a (car x)))
                                (list (plist-get a 'entry) (plist-get a 'name) (or (plist-get a 'doc) "") #f)))
                            (phone--group-apps)))))
    (if (null? rows) '() (list (list (phone--group-label (frame-group)) rows)))))

(effects! '(write display))

(define (phone-attach! &optional at)
  "The phone's frame keeps one window, whatever its group's layout is,
   and it is in a group: the most recent one when it has none. AT is the
   buffer the phone showed last: a new frame, after a long time away or a
   restart, opens there."
  (set-frame-local! 'phone #t)
  (unless (frame-group)
    (when (and (string? at) (buffer-known? at)) (phone-show! at))
    (unless (frame-group)
      (let ((ids (group-ids-mru)))
        (when (pair? ids) (switch-to-group! (car ids))))))
  (unless (equal? (panes-frame-layout) 'single)
    (panes-frame-layout-set! 'single))
  #t)

(define (phone-show! name)
  "Show buffer NAME on the phone. A buffer of another group takes the
   phone to that group first. Answers NAME, or #f."
  ;; the lists hold sleeping buffers too: most of them, after a restart
  (cond ((not (and (string? name) (buffer-known? name)))
         (message "That buffer is gone") #f)
        (else
         (let ((g (buffer-group name)))
           (when (and (string? g) (group-resolve-id g) (not (equal? g (frame-group))))
             (switch-to-group! g)))
         (switch-to-buffer-here! name)
         ;; a chat on show is at its bottom; its summaries lead back
         (when (chat-buffer? name)
           (with-current-buffer name (lambda () (end-of-buffer!)))
           (buffer-set-local! name 'chat-view-nav #f)
           (chat-follow-again! name))
         name)))

(define (phone-close-detail! buf)
  "Show the list the page BUF was opened from. BUF stays open. Answers the list, or #f."
  (let ((list-buf (phone--list-of buf)))
    (and list-buf (phone-show! list-buf))))

(define (phone-back! buf target)
  "Back from BUF: a list's page goes to its list, whatever was on show before
   it; any other buffer goes to TARGET, the one before it. Nothing is killed.
   Answers the buffer it shows, or #f."
  (or (phone-close-detail! buf)
      (and (string? target) (buffer-known? target) (not (equal? target buf))
           (phone-show! target))))

(define (phone-group! g)
  "Go to group G and show its chat. Answers the chat, or #f."
  (let ((id (group-resolve-id g)))
    (cond ((not id) (message "No such group") #f)
          (else (unless (equal? id (frame-group)) (switch-to-group! id))
                ;; a group has no chat of its own: its work buffer's, else a new one
                (let ((c (group-chat id)))
                  (if c (phone-show! c) (phone-new-chat!)))))))

(define (phone-new-group!)
  "Ask for a name, make the group, go there and show its chat."
  (group-read-new-name "New group: "
    (lambda (name)
      (let ((id (group-record-create! name)))
        (and id (phone-group! id))))))

(define (phone-app! entry)
  "Open the app whose entry command is ENTRY: the listing this group holds,
   the most recent one, else the app's own entry. Answers ENTRY, or #f."
  (let ((app (filter (lambda (x) (equal? (plist-get (car x) 'entry) entry)) (phone--group-apps))))
    (if (null? app)
        (begin (message "This group has no such app") #f)
        (let ((lists (filter (lambda (b) (member (format "~a" (app-role b)) '("home" "list" "listing")))
                             (cadr (car app)))))
          (if (pair? lists) (phone-show! (car lists)) (run-command entry))
          entry))))

(define (phone-new-chat!)
  "Start a new chat in the phone's group and show it. Answers the chat."
  (phone-attach!)
  (let ((id (and (frame-group) (group-resolve-id (frame-group)))))
    (if (not id)
        (begin (message "No group for a chat") #f)
        (let ((buf (group-chat-new-name id))
              (record (group-record-by-id id)))
          (buffer-create buf)
          (group-chat-init! buf id)
          (when (boundp 'llm-default-bundle-apply!) (llm-default-bundle-apply! buf id))
          (chat-set-group! buf id)
          (unless (and record (group-record-primary-chat-id record))
            (group-record-update! id 'primary-chat-id (chat-stable-id! buf)))
          (when (boundp 'workspace-chat-inherit!) (workspace-chat-inherit! buf (group-name id)))
          (phone-show! buf)))))

(define (phone-star! chat on?)
  "Star CHAT, or take its star away when ON? is #f. Answers whether it is starred."
  (and (string? chat) (buffer-known? chat) (chat-buffer? chat)
       (let ((starred (chat-star-set! chat on?)))
         (agents-relist!)
         starred)))

(define (phone--chat-busy? chat)
  "#t when closing CHAT cuts something off: a turn, a question or a queued message"
  (and (buffer-exists? chat)
       (let ((slug (agent-slug-of chat)))
         (or (pair? (buffer-local-value 'chat-queued chat))
             (and slug (member (agent-status slug) '(running starting needs_attention)) #t)))))

(define (phone--close-chat-now! chat)
  ;; the chat on show gives way to its group's most recent other one first
  (when (equal? (window-buffer (active-window)) chat)
    (let* ((g (buffer-group chat)) (chats (chat-list))
           (next (find (lambda (r) (and (equal? (cadr r) g) (member (car r) chats) (not (equal? (car r) chat))))
                       (phone--recent-buffers))))
      (if next (phone-show! (car next)) (phone-new-chat!))))
  (agents-delete! chat)
  (agents-relist!)
  (message (string-append "Closed " chat))
  chat)

(define (phone-close-chat! chat)
  "Close CHAT as Delete does on the desktop: its agent stops, the buffer goes and
   the .chat file stays. A chat at work asks first. Answers CHAT when it closed at
   once, else #f."
  (cond ((not (and (string? chat) (buffer-known? chat) (member chat (chat-list))))
         (message "That chat is gone") #f)
        ((phone--chat-busy? chat)
         (minibuffer-read (string-append chat " is at work. Close it? ") '("Keep it" "Close it")
           (lambda (answer)
             (when (and (equal? answer "Close it") (buffer-known? chat))
               (phone--close-chat-now! chat))))
         #f)
        (else (phone--close-chat-now! chat))))

(define (phone-send! chat text)
  "Send TEXT to CHAT, the chat the phone shows. Answers CHAT, or #f."
  (let ((text (string-trim (or text ""))))
    (cond ((equal? text "") #f)
          ((not (and (string? chat) (buffer-exists? chat) (chat-buffer? chat)))
           (message "Open a chat to send a message") #f)
          (else
           (phone-show! chat)
           (with-current-buffer chat
             (lambda ()
               (chat-replace-input! chat text)
               (run-command "agent-send")))
           chat))))

(define (phone-steer! chat)
  "Put the first queued message of CHAT into the turn that runs now. Answers #t
   when it went, else #f."
  (and (string? chat) (buffer-exists? chat) (chat-buffer? chat)
       (chat-send-queued-now! chat)))

(public! 'phone-view "(phone-view BUF) -> (GROUP-LABEL CHAT? STARRED? LLM LIST): what the phone's header shows for BUF")
(public! 'phone-chats "(phone-chats Q CUR) -> ((SECTION ((NAME TITLE SUB CURRENT? STATE ACTIVITY) ...)) ...): every chat: the last few used of any group, then this group's, then the others, most recent first, narrowed by the words of Q")
(public! 'phone-buffers "(phone-buffers Q CUR) -> ((SECTION ROWS) ...): the buffers that are not chats, this group's first")
(public! 'phone-groups "(phone-groups Q) -> ((ID LABEL SUB CURRENT?) ...): the groups, most recent first")
(public! 'phone-apps "(phone-apps Q) -> ((GROUP ((ENTRY NAME DOC CURRENT?) ...))): the apps open in this group, narrowed by the words of Q")
(for-each (lambda (n) (catalog-meta! 'function n 'domain 'interaction 'effects '(read)))
          '("phone-view" "phone-chats" "phone-buffers" "phone-groups" "phone-apps"))
(public! 'phone-attach! "(phone-attach! [AT]) -> the phone's frame keeps one window and is in a group; a new frame opens at the buffer AT")
(public! 'phone-show! "(phone-show! NAME) -> show buffer NAME on the phone, in its own group")
(public! 'phone-close-detail! "(phone-close-detail! BUF) -> show the list the page BUF was opened from; BUF stays open")
(public! 'phone-back! "(phone-back! BUF TARGET) -> Back from BUF: to its list when it is a list's page, else to TARGET")
(public! 'phone-group! "(phone-group! G) -> go to group G and show its chat")
(public! 'phone-new-group! "(phone-new-group!) -> ask for a name, make the group and show its chat")
(public! 'phone-app! "(phone-app! ENTRY) -> show this group's listing of the app whose entry command is ENTRY")
(public! 'phone-new-chat! "(phone-new-chat!) -> start a new chat in the phone's group and show it")
(public! 'phone-star! "(phone-star! CHAT ON?) -> star CHAT or take its star away; answers whether it is starred")
(public! 'phone-close-chat! "(phone-close-chat! CHAT) -> close CHAT, its .chat file stays; a chat at work asks first")
(catalog-meta! 'function "phone-close-chat!" 'domain 'interaction 'effects '(destroy display))
(public! 'phone-send! "(phone-send! CHAT TEXT) -> send TEXT to CHAT")
(public! 'phone-steer! "(phone-steer! CHAT) -> put CHAT's first queued message into the running turn; #t when it went")
(for-each (lambda (n) (catalog-meta! 'function n 'domain 'interaction 'effects '(write display)))
          '("phone-attach!" "phone-show!" "phone-group!" "phone-new-group!" "phone-app!" "phone-new-chat!"))
(catalog-meta! 'function "phone-star!" 'domain 'interaction 'effects '(write))
(catalog-meta! 'function "phone-send!" 'domain 'interaction 'effects '(write spend))
(catalog-meta! 'function "phone-steer!" 'domain 'interaction 'effects '(write external spend))

(provide 'phone)
