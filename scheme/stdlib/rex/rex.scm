;;; rex.scm --- Rex, the terminal multiplexer: its sessions and blocks in compos.
;;;
;;; A Rex server runs terminals that outlive the programs that show them.
;;; M-x rex connects to the servers in rex-servers and lists every block
;;; of every session; moving the point shows the block's screen beside the
;;; list, in a terminal buffer you type in. The block's program runs on
;;; the server, so a shell or an agent keeps running when compos restarts,
;;; and comes back as it is.
;;;
;;; The mechanism is in Elixir (Compos.Core.Rex: the control connection,
;;; Rex.Block: one block's screen as a terminal). Everything here is
;;; policy: what to attach to, what an event means, what the rows say.

(domain! 'processes)
(effects! '(pure))

(define *rex-id* "rex")
(define *rex-mode* "rex-mode")

(defcustom 'rex-servers '(("local" #f))
  "The Rex servers M-x rex connects to, as (NAME SOCKET). A #f SOCKET is this machine's server.")

;; The verbs: (KEY COMMAND LABEL). The listing's keys and its keys card
;; come from this one table.
(define rex-verbs
  '(("RET" "rex-open" "open")
    ("n" "rex-new-terminal" "new terminal")
    ("c" "rex-new-session" "new session")
    ("r" "rex-rename" "rename")
    ("k" "rex-close" "close block")
    ("K" "rex-kill-session" "kill session")
    ("g" "rex-refresh" "refresh")))

;;; ---------------------------------------------------------------- state
;; Rows are records. *rex-sessions* holds (server id label) plists,
;; *rex-blocks* one plist per block: server session id label flavor title
;; pwd process records exited.

(define *rex-sessions* (if (boundp '*rex-sessions*) *rex-sessions* '()))
(define *rex-blocks* (if (boundp '*rex-blocks*) *rex-blocks* '()))

(effects! '(read))
(define (rex-sessions) *rex-sessions*)
(define (rex-blocks) *rex-blocks*)
(define (rex-block id)
  (find (lambda (b) (equal? (plist-get b 'id) id)) *rex-blocks*))
(define (rex-session server id)
  (find (lambda (s) (and (equal? (plist-get s 'id) id) (equal? (plist-get s 'server) server))) *rex-sessions*))
(define (rex-session-label server id)
  (let ((s (rex-session server id))) (if s (plist-get s 'label) id)))
(define (rex-server-socket name)
  (let ((e (assoc name rex-servers)))
    (or (and e (pair? (cdr e)) (cadr e)) (rex-default-socket))))

(effects! '(write))
(define (rex--put-block! b)
  (set! *rex-blocks* (cons b (filter (lambda (x) (not (equal? (plist-get x 'id) (plist-get b 'id)))) *rex-blocks*))))
(define (rex--update-block! id f)
  (let ((b (rex-block id))) (when b (rex--put-block! (f b)))))
(define (rex--drop-block! id)
  (set! *rex-blocks* (filter (lambda (x) (not (equal? (plist-get x 'id) id))) *rex-blocks*)))
(define (rex--put-session! s)
  (set! *rex-sessions*
        (let ((old (rex-session (plist-get s 'server) (plist-get s 'id))))
          (if old
              (map (lambda (x) (if (eq? x old) s x)) *rex-sessions*)
              (append *rex-sessions* (list s))))))
(define (rex--drop-session! server id)
  (set! *rex-sessions* (filter (lambda (x) (not (and (equal? (plist-get x 'id) id) (equal? (plist-get x 'server) server)))) *rex-sessions*))
  (set! *rex-blocks* (filter (lambda (b) (not (and (equal? (plist-get b 'session) id) (equal? (plist-get b 'server) server)))) *rex-blocks*)))
(define (rex--drop-server! server)
  (set! *rex-sessions* (filter (lambda (x) (not (equal? (plist-get x 'server) server))) *rex-sessions*))
  (set! *rex-blocks* (filter (lambda (b) (not (equal? (plist-get b 'server) server))) *rex-blocks*)))

;;; ------------------------------------------------------------ requests

(effects! '(write external))
(define (rex-request server method payload k)
  "(rex-request SERVER METHOD PAYLOAD K) -- call METHOD on SERVER with the plist PAYLOAD; K gets (OK? VALUE), VALUE the parsed answer or the error text"
  (rex-call server method (if (null? payload) "{}" (json-encode payload))
            (lambda (ok text) (when k (k ok (if ok (json-parse text) text))))))

(define (rex-block-method server session block method args k)
  "(rex-block-method SERVER SESSION BLOCK METHOD ARGS K) -- call a terminal block's METHOD, such as title or write"
  (rex-request server (string-append "com.superlogical.terminal." method)
               (if (null? args)
                   (list 'session_id session 'block_id block)
                   (list 'session_id session 'block_id block 'args args))
               k))

(define (rex--load-session! server sid label)
  "list the blocks of session SID and ask each new terminal what it shows"
  (rex--put-session! (list 'server server 'id sid 'label label))
  (rex-request server "session.list_blocks" (list 'session_id sid)
    (lambda (ok v)
      (when ok
        (let* ((listed (or (plist-get v 'blocks) '()))
               (ids (map (lambda (b) (plist-get b 'block_id)) listed)))
          ;; a block the server no longer lists is gone
          (for-each (lambda (b)
                      (when (and (equal? (plist-get b 'session) sid) (equal? (plist-get b 'server) server)
                                 (not (member (plist-get b 'id) ids)))
                        (rex--drop-block! (plist-get b 'id))))
                    *rex-blocks*)
          (for-each (lambda (b) (rex--take-block! server sid b)) listed))
        (rex--redraw!)))))

(define (rex--take-block! server sid b)
  (let* ((id (plist-get b 'block_id))
         (old (rex-block id))
         (flavor (plist-get b 'flavor)))
    (rex--put-block!
      (list 'server server 'session sid 'id id
            'label (or (plist-get b 'label) "block")
            'flavor flavor
            'title (and old (plist-get old 'title))
            'pwd (and old (plist-get old 'pwd))
            'process (and old (plist-get old 'process))
            'records (if old (plist-get old 'records) '())
            'exited (and old (plist-get old 'exited))))
    (when (and (not old) (rex--terminal? flavor))
      (rex-block-method server sid id "title" '()
        (lambda (ok v) (when ok (rex--update-block! id (lambda (x) (plist-put x 'title (plist-get v 'title)))) (rex--redraw!))))
      (rex-block-method server sid id "pwd" '()
        (lambda (ok v) (when ok (rex--update-block! id (lambda (x) (plist-put x 'pwd (rex--path (plist-get v 'pwd))))) (rex--redraw!))))
      (rex-block-method server sid id "program_status" '()
        (lambda (ok v)
          (when ok
            (rex--update-block! id
              (lambda (x) (plist-put x 'records
                            (map (lambda (r) (cons (or (plist-get r 'id) "") r)) (or (plist-get v 'records) '())))))
            (rex--redraw!)))))))

(effects! '(pure))
(define (rex--terminal? flavor)
  (and (string? flavor) (string-prefix? "com.superlogical.terminal" flavor)))

(define (rex--path pwd)
  "a pwd as a path: file://HOST/PATH loses its scheme and host"
  (cond ((not (string? pwd)) #f)
        ((string-prefix? "file://" pwd)
         (let* ((rest (substring pwd 7 (string-length pwd)))
                (slash (string-index rest #\/)))
           (if slash (substring rest slash (string-length rest)) rest)))
        (else pwd)))

;;; ----------------------------------------------------------- connecting

(effects! '(write external))
(define (rex-server-open! name)
  "(rex-server-open! NAME) -- connect to the Rex server NAME of rex-servers, follow every event, and load its sessions"
  (rex-on-event! rex--event)
  (rex-connect! name (rex-server-socket name))
  (rex-request name "session.attach_all" (list 'event_scope "all")
    (lambda (ok v)
      (if (not ok)
          (message (string-append "Rex " name ": " v))
          (for-each (lambda (s) (rex--load-session! name (plist-get s 'session_id) (plist-get s 'label)))
                    (or (plist-get v 'sessions) '()))))))

(define (rex-server-close! name)
  "(rex-server-close! NAME) -- close the connection to NAME; its blocks keep running on the server"
  (rex-disconnect! name)
  (rex--drop-server! name)
  (rex--redraw!))

(define (rex-open-servers!)
  "connect to every server of rex-servers that is not connected"
  (for-each (lambda (e) (unless (rex-info (car e)) (rex-server-open! (car e)))) rex-servers))

;;; --------------------------------------------------------------- events
;; One handler hears every server, in order: (rex--event SERVER JSON).

(effects! '(write))
(define (rex--event server text)
  (let* ((j (json-parse text))
         (type (and j (plist-get j 'type))))
    (cond ((not j) #f)
          ((equal? type "compos_closed")
           (rex--drop-server! server)
           (rex--redraw!))
          ((equal? type "event") (rex--server-event server (plist-get j 'payload)))
          (else #f))))

(define (rex--server-event server p)
  (let ((type (plist-get p 'type))
        (inner (plist-get p 'payload)))
    (cond ((equal? type "session_created")
           (let ((s (plist-get inner 'session)))
             (rex--load-session! server (plist-get s 'session_id) (plist-get s 'label))))
          ((member type '("session_destroyed" "session_removed" "session_closed"))
           (rex--drop-session! server (or (plist-get inner 'session_id) (plist-get (plist-get inner 'session) 'session_id)))
           (rex--redraw!))
          ((equal? type "session_event")
           (rex--session-event server (plist-get inner 'session_id) (plist-get inner 'event)))
          (else #f))))

(define (rex--session-event server sid ev)
  (let ((type (plist-get ev 'type))
        (p (plist-get ev 'payload)))
    (cond ((equal? type "block_event") (rex--block-event server sid p))
          ((equal? type "block_closed")
           (rex--drop-block! (plist-get p 'block_id))
           (rex--redraw!))
          ((equal? type "session_label_changed")
           (rex--put-session! (list 'server server 'id sid 'label (plist-get p 'label)))
           (rex--redraw!))
          ((member type '("session_view_changed" "block_created" "block_added" "block_label_changed"))
           (debounce! (string-append "rex-load:" sid) 150
                      (lambda (s) (rex--load-session! server s (rex-session-label server s))) sid))
          (else #f))))

(define (rex--block-event server sid p)
  (let ((id (plist-get p 'block_id))
        (name (plist-get p 'name))
        (f (plist-get p 'payload)))
    (cond ((equal? name "title_changed")
           (rex--update-block! id (lambda (b) (plist-put b 'title (plist-get f 'title)))))
          ((equal? name "pwd_changed")
           (rex--update-block! id (lambda (b) (plist-put b 'pwd (rex--path (plist-get f 'pwd))))))
          ((equal? name "process_changed")
           (rex--update-block! id (lambda (b) (plist-put b 'process (plist-get (plist-get f 'foreground) 'name)))))
          ((equal? name "program_status_changed")
           (rex--update-block! id
             (lambda (b)
               (let ((rid (or (plist-get f 'id) "")))
                 (plist-put b 'records
                   (cons (cons rid (plist-get f 'record))
                         (filter (lambda (r) (not (equal? (car r) rid))) (or (plist-get b 'records) '())))))))
           (rex--status-changed! id))
          ((equal? name "program_status_removed")
           (rex--update-block! id
             (lambda (b)
               (let ((ids (or (plist-get f 'ids) '())))
                 (plist-put b 'records (filter (lambda (r) (not (member (car r) ids))) (or (plist-get b 'records) '())))))))
          ((equal? name "child_exited")
           (rex--update-block! id (lambda (b) (plist-put b 'exited (or (plist-get f 'exit_code) 0)))))
          ((equal? name "desktop_notification")
           (let ((b (rex-block id)))
             (notify! "rex" (if (equal? (or (plist-get f 'title) "") "") (if b (rex-block-name b) "Rex") (plist-get f 'title))
                      (or (plist-get f 'body) ""))))
          (else #f))
    (rex--redraw!)))

;; A block that starts to wait for you says so in the echo area, unless
;; it is on the screen.
(define (rex--status-changed! id)
  (let ((b (rex-block id)))
    (when (and b (equal? (car (rex-block-state b)) "blocked"))
      (unless (member (rex-block-buffer b) (get-visible-buffers))
        (message (string-append (rex-block-name b) " is waiting for you"))))))

;;; ---------------------------------------------------------- block state

(effects! '(pure))
(define (rex-block-state b)
  "(rex-block-state BLOCK) -- what its program says it is doing, as (WORD TONE): blocked, error, working, done, idle or exited"
  (let* ((states (map (lambda (r) (or (plist-get (cdr r) 'state) "idle")) (or (plist-get b 'records) '())))
         (has (lambda (s) (member s states))))
    (cond ((plist-get b 'exited) (list "exited" "dim"))
          ((has "blocked") (list "blocked" "warn"))
          ((has "error") (list "error" "bad"))
          ((has "working") (list "working" "info"))
          ((has "done") (list "done" "good"))
          (else (list "idle" "dim")))))

(define (rex-block-name b)
  "the name a reader knows a block by: its title, else its label"
  (let ((t (plist-get b 'title)))
    (if (and (string? t) (not (equal? t ""))) t (plist-get b 'label))))

(define (rex--short id)
  (let ((n (string-length id))) (substring id (max 0 (- n 4)) n)))

(effects! '(read))
(define (rex-block-buffer b)
  "(rex-block-buffer BLOCK) -- the buffer that shows BLOCK: *rex:SESSION/LABEL*, with the block's short id when its session has two of that label"
  (let* ((server (plist-get b 'server))
         (sid (plist-get b 'session))
         (label (plist-get b 'label))
         (twins (filter (lambda (x) (and (equal? (plist-get x 'session) sid) (equal? (plist-get x 'label) label))) *rex-blocks*))
         (host (if (equal? server "local") "" (string-append server ":"))))
    (string-append "*rex:" host (rex-session-label server sid) "/" label
                   (if (> (length twins) 1) (string-append "-" (rex--short (plist-get b 'id))) "")
                   "*")))

(define (rex-waiting-blocks)
  "(rex-waiting-blocks) -- the blocks whose program waits for you, blocked first, then failed and done"
  (let ((rank (lambda (b) (let ((s (car (rex-block-state b))))
                            (cond ((equal? s "blocked") 0) ((equal? s "error") 1) ((equal? s "done") 2) (else #f))))))
    (map caddr (sort (filter car (map (lambda (b) (list (rank b) (plist-get b 'id) b)) *rex-blocks*))))))

;;; -------------------------------------------------------------- listing

(define (rex--sep? r) (equal? (plist-get r 'kind) "sep"))

(define (rex--rows buf)
  "every block, under a row for its session"
  (apply append
    (map (lambda (s)
           (let* ((server (plist-get s 'server))
                  (sid (plist-get s 'id))
                  (mine (filter (lambda (b) (and (equal? (plist-get b 'session) sid) (equal? (plist-get b 'server) server)))
                                *rex-blocks*))
                  (blocks (map cadr (sort (map (lambda (b) (list (plist-get b 'id) b)) mine)))))
             (cons (list 'kind "sep" 'id (string-append "sep:" server ":" sid) 'server server 'session sid
                         'name (string-append (if (equal? server "local") "" (string-append server " · "))
                                              (plist-get s 'label)))
                   blocks)))
         *rex-sessions*)))

(define (rex--cells buf r)
  (if (rex--sep? r)
      (list (list (plist-get r 'name) "list-section-name") "" "" "")
      (list (rex-block-name r)
            (car (rex-block-state r))
            (or (plist-get r 'process) "")
            (let ((p (plist-get r 'pwd))) (if p (abbreviate-file-name p) "")))))

(define (rex--columns buf)
  (list (list "BLOCK" #f 'style 'title)
        (list "STATE" 9 'style (lambda (buf r) (if (rex--sep? r) #f (list 'badge (cadr (rex-block-state r))))))
        (list "PROGRAM" 12 'style 'dim)
        (list "DIRECTORY" 28 'style 'dim)))

(define (rex--listing) (list-mode-group-buffer *rex-mode*))

(define (rex--keys-card extra)
  (append (map (lambda (v) (list (car v) (caddr v))) rex-verbs) extra))

(effects! '(write display))
(define-list-mode! *rex-mode*
  (list
    'doc (string-append
           "Rex: every block of every session on the servers in rex-servers. Moving the point shows the block's screen beside the list, "
           "a terminal you type in; its program runs on the Rex server and keeps running when compos restarts. "
           "RET opens the block, n starts a new terminal in the session at point, c a new session, r renames the block or the session, "
           "k closes the block (its program ends), K kills the session, g loads everything again. / narrows, q quits.")
    'buffer "*rex*"
    'transient #f
    'selection-face "select"
    'selection-trim 1
    'rows rex--rows
    'key (lambda (buf r) (plist-get r 'id))
    'markable? (lambda (buf r) #f)
    'columns rex--columns
    'cells rex--cells
    'layouts (list (list 'name 'narrow 'max-cols (lambda (buf) 60)
                         'columns (lambda (buf) (let ((c (rex--columns buf))) (list (car c) (cadr c))))
                         'cells (lambda (buf r) (let ((c (rex--cells buf r))) (list (car c) (cadr c)))))
                   (list 'name 'wide 'default #t))
    'section? (lambda (buf r) (rex--sep? r))
    'separator? (lambda (buf r) (rex--sep? r))
    'preview (lambda (buf r) (rex-show-block! r))
    'title (lambda (buf)
             (let ((n (length *rex-blocks*)) (w (length (rex-waiting-blocks))))
               (string-append "Rex   " (number->string n) (if (= n 1) " block" " blocks")
                              (if (> w 0) (string-append " · " (number->string w) " waiting") ""))))
    'noun "block"
    'footer (lambda (buf) (rex--keys-card '(("/" "filter") ("q" "quit"))))
    'keys (append (map (lambda (v) (list (car v) (cadr v))) rex-verbs)
                  '(("q" "quit-window")))))

(effects! '(write))
(define (rex--redraw!)
  (debounce! "rex-redraw" 60
    (lambda (_)
      (let ((l (rex--listing)))
        (when (buffer-known? l) (list-refresh! l))))
    #f))

(define (rex--claim! buf role)
  "BUF joins the group the frame is in and the app"
  (let ((g (and (boundp 'group-here) (group-here))))
    (when (and g (not (equal? (buffer-group buf) g))) (buffer-move-to-group! buf g))
    (app-claim! buf *rex-id* role)))

;;; ---------------------------------------------------------- block buffers

(define (rex-visit-block! b)
  "(rex-visit-block! BLOCK) -- BLOCK's terminal buffer, its screen streaming from the server; answers the buffer name and shows nothing"
  (let ((buf (rex-block-buffer b)))
    (buffer-create buf)
    (unless (process-running? buf)
      (rex-block-open! buf (plist-get b 'server) (plist-get b 'session) (plist-get b 'id)))
    (buffer-set-local! buf 'rex-server (plist-get b 'server))
    (buffer-set-local! buf 'rex-session (plist-get b 'session))
    (buffer-set-local! buf 'rex-block (plist-get b 'id))
    (buffer-set-local! buf 'mode-name "term-mode")
    (with-current-buffer buf (lambda () (terminal-mode-init! buf)))
    buf))

(effects! '(write display))
(define (rex-show-block! b)
  "(rex-show-block! BLOCK) -- show BLOCK's terminal beside the listing"
  (when (and b (not (rex--sep? b)) (rex--terminal? (plist-get b 'flavor)))
    (let ((buf (rex-visit-block! b)))
      (rex--claim! buf 'detail)
      (display-buffer-detail! buf (rex--listing)))))

;;; -------------------------------------------------------------- actions

(effects! '(read))
(define (rex--at)
  "the block or session row at hand: a block buffer's own block, else the listing's row"
  (let ((id (buffer-local-value 'rex-block (current-buffer))))
    (or (and id (rex-block id))
        (let ((l (rex--listing))) (and (buffer-known? l) (list-current l))))))

(define (rex--at-session)
  "(SERVER SESSION) of the row at hand, or of the first session"
  (let ((r (rex--at)))
    (cond (r (list (plist-get r 'server) (plist-get r 'session)))
          ((pair? *rex-sessions*) (list (plist-get (car *rex-sessions*) 'server) (plist-get (car *rex-sessions*) 'id)))
          (else #f))))

(effects! '(pure))
(define (rex--shell-block command dir)
  (list 'flavor "com.superlogical.terminal.shell"
        'options (append (list 'cwd (expand-file-name (or dir (default-directory))))
                         (if command (list 'command command) '()))))

(effects! '(write external))
(define (rex-new-terminal! server sid . rest)
  "(rex-new-terminal! SERVER SESSION [COMMAND] [DIR] [K]) -- start a terminal in a new window of SESSION, running COMMAND (a list of words) or the shell, in DIR; K gets the block id"
  (let ((command (and (pair? rest) (car rest)))
        (dir (and (> (length rest) 1) (cadr rest)))
        (k (and (> (length rest) 2) (caddr rest))))
    (rex-request server "session.new_window"
      (list 'session_id sid 'focus #f 'layout (list 'block (rex--shell-block command dir)))
      (lambda (ok v)
        (if (not ok) (message (string-append "Rex: " v))
            (let ((id (and (pair? (plist-get v 'block_ids)) (car (plist-get v 'block_ids)))))
              (rex--load-session! server sid (rex-session-label server sid))
              (when (and k id) (k id))))))))

(define (rex-new-session! server label . rest)
  "(rex-new-session! SERVER LABEL [COMMAND] [DIR] [K]) -- a new session with one terminal; K gets (SESSION BLOCK)"
  (let ((command (and (pair? rest) (car rest)))
        (dir (and (> (length rest) 1) (cadr rest)))
        (k (and (> (length rest) 2) (caddr rest))))
    (rex-request server "session.create"
      (list 'label label 'initial_windows (list (list 'layout (list 'block (rex--shell-block command dir)))))
      (lambda (ok v)
        (if (not ok) (message (string-append "Rex: " v))
            (let* ((sid (plist-get v 'session_id))
                   (w (plist-get v 'initial_windows))
                   (ids (and (pair? w) (plist-get (car w) 'block_ids)))
                   (bid (and (pair? ids) (car ids))))
              (rex--load-session! server sid label)
              (when k (k sid bid))))))))

(effects! '(write display))
(define (rex--when-block id k)
  "call K with block ID's record once the listing has it"
  (let ((b (rex-block id)))
    (if b (k b)
        (debounce! (string-append "rex-wait:" id) 250 (lambda (_) (let ((b (rex-block id))) (when b (k b)))) #f))))

(define-command "rex-open" "Show the Rex block at point beside the list"
  (lambda () (let ((r (rex--at))) (if (and r (not (rex--sep? r))) (rex-show-block! r) (message "No block here")))))

(define-command "rex-new-terminal" "Start a terminal in the Rex session at point"
  (lambda ()
    (let ((at (rex--at-session)))
      (if (not at) (message "No Rex session: c starts one")
          (rex-new-terminal! (car at) (cadr at) #f #f
            (lambda (id) (rex--when-block id rex-show-block!)))))))

(define-command "rex-new-session" "Start a Rex session with one terminal"
  (lambda ()
    (read-string "New Rex session: "
      (lambda (label)
        (let ((at (rex--at-session)))
          (rex-new-session! (if at (car at) (caar rex-servers)) label #f #f
            (lambda (sid bid) (when bid (rex--when-block bid rex-show-block!)))))))))

(effects! '(write external))
(define (rex--report ok v) (unless ok (message (string-append "Rex: " v))))

(define-command "rex-rename" "Rename the Rex block at point, or the session on a session row"
  (lambda ()
    (let ((r (rex--at)))
      (cond ((not r) (message "Nothing here"))
            ((rex--sep? r)
             (read-string "Session name: "
               (lambda (label)
                 (rex-request (plist-get r 'server) "session.set_label"
                              (list 'session_id (plist-get r 'session) 'label label) rex--report))))
            (else
             (read-string "Block name: "
               (lambda (label)
                 (rex-request (plist-get r 'server) "session.set_block_label"
                              (list 'session_id (plist-get r 'session) 'block_id (plist-get r 'id) 'label label)
                              rex--report))))))))

(define-command "rex-close" "Close the Rex block at point: its program ends"
  (lambda ()
    (let ((r (rex--at)))
      (if (or (not r) (rex--sep? r)) (message "No block here")
          (yes-or-no? (string-append "End " (rex-block-name r) " and close it? ")
            (lambda (yes)
              (when yes
                (rex-request (plist-get r 'server) "block.close"
                             (list 'session_id (plist-get r 'session) 'block_id (plist-get r 'id)) rex--report))))))))

(define-command "rex-kill-session" "Kill the Rex session at point and every block in it"
  (lambda ()
    (let ((at (rex--at-session)))
      (if (not at) (message "No session here")
          (yes-or-no? (string-append "Kill the session " (rex-session-label (car at) (cadr at)) " and all its blocks? ")
            (lambda (yes)
              (when yes
                (rex-request (car at) "session.destroy" (list 'session_id (cadr at))
                  (lambda (ok v)
                    (if ok (begin (rex--drop-session! (car at) (cadr at)) (rex--redraw!))
                        (message (string-append "Rex: " v))))))))))))

(define-command "rex-refresh" "Load every Rex session and block again"
  (lambda ()
    (for-each (lambda (e)
                (let ((name (car e)))
                  (if (rex-info name)
                      (rex-request name "session.list" '()
                        (lambda (ok v)
                          (when ok
                            (let ((ids (map (lambda (s) (plist-get s 'session_id)) (or (plist-get v 'sessions) '()))))
                              (for-each (lambda (s) (when (and (equal? (plist-get s 'server) name) (not (member (plist-get s 'id) ids)))
                                                      (rex--drop-session! name (plist-get s 'id))))
                                        *rex-sessions*)
                              (for-each (lambda (s) (rex--load-session! name (plist-get s 'session_id) (plist-get s 'label)))
                                        (or (plist-get v 'sessions) '()))))))
                      (rex-server-open! name))))
              rex-servers)))

(effects! '(write display))
(define-command "rex-next-waiting" "Show the next Rex block that waits for you: blocked, failed or done"
  (lambda ()
    (let ((w (filter (lambda (b) (not (member (rex-block-buffer b) (get-visible-buffers)))) (rex-waiting-blocks))))
      (if (null? w) (message "No Rex block is waiting")
          (let ((buf (rex-visit-block! (car w))))
            (rex--claim! buf 'detail)
            (display-buffer-other-window! buf))))))

;;; ---------------------------------------------------------- the way in

(effects! '(write display external))
;;;###autoload
(define-command "rex" "Open Rex: the sessions and blocks of your Rex servers, a terminal per block"
  (lambda ()
    (rex-open-servers!)
    (let ((buf (rex--listing)))
      (buffer-create buf)
      (rex--claim! buf 'list)
      (with-current-buffer buf (lambda () (set-mode! *rex-mode*)))
      (app-open! buf)
      buf)))

(effects! '(read))
(public! 'rex-sessions "(rex-sessions) -- every Rex session compos knows, as plists: server id label")
(public! 'rex-blocks "(rex-blocks) -- every Rex block compos knows, as plists: server session id label flavor title pwd process records exited")
(public! 'rex-block "(rex-block ID) -- the Rex block ID, or #f")
(public! 'rex-session "(rex-session SERVER ID) -- the Rex session ID on SERVER, or #f")
(public! 'rex-session-label "(rex-session-label SERVER ID) -- the label of the Rex session ID on SERVER, or ID")
(public! 'rex-block-state "(rex-block-state BLOCK) -- (WORD TONE): blocked, error, working, done, idle or exited")
(public! 'rex-block-buffer "(rex-block-buffer BLOCK) -- the name of the buffer that shows BLOCK")
(public! 'rex-waiting-blocks "(rex-waiting-blocks) -- the blocks whose program waits for you, blocked first")
(effects! '(write external))
(public! 'rex-server-open! "(rex-server-open! NAME) -- connect to the Rex server NAME and load its sessions")
(public! 'rex-server-close! "(rex-server-close! NAME) -- close the connection to NAME; its blocks keep running")
(public! 'rex-request "(rex-request SERVER METHOD PAYLOAD K) -- call a Rex API method; K gets (OK? VALUE)")
(public! 'rex-block-method "(rex-block-method SERVER SESSION BLOCK METHOD ARGS K) -- call a terminal block's method, such as write")
(public! 'rex-new-terminal! "(rex-new-terminal! SERVER SESSION [COMMAND] [DIR] [K]) -- start a terminal in SESSION; K gets its block id")
(public! 'rex-new-session! "(rex-new-session! SERVER LABEL [COMMAND] [DIR] [K]) -- a new session with one terminal; K gets (SESSION BLOCK)")
(effects! '(write display))
(public! 'rex-show-block! "(rex-show-block! BLOCK) -- show BLOCK's terminal beside the Rex listing")
(public! 'rex-visit-block! "(rex-visit-block! BLOCK) -- BLOCK's terminal buffer, streaming; shows nothing")

(provide 'rex)
