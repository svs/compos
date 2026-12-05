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

(defcustom 'rex-terminal-renderer "ghostty"
  "What draws a Rex block's screen: \"ghostty\", the engine the Rex server runs, or \"xterm\". A block opened again takes a change.")

(defcustom 'rex-connect-at-startup #t
  "Connect to the Rex servers when compos starts, if this machine runs one, and open again the blocks that had buffers.")

(defcustom 'rex-servers '(("local" #f))
  "The Rex servers M-x rex connects to, as (NAME SOCKET). A #f SOCKET is this machine's server.")

;; The verbs: (KEY COMMAND LABEL). The listing's keys and its keys card
;; come from this one table.
(define rex-verbs
  '(("RET" "rex-open" "open")
    ("n" "rex-new-terminal" "new terminal")
    ("c" "rex-new-session" "new session")
    ("o" "rex-open-chat" "open its chat")
    ("r" "rex-rename" "rename")
    ("k" "rex-close" "close block")
    ("K" "rex-kill-session" "kill session")
    ("h" "rex-add-host" "add host")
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
  "the socket compos connects to for server NAME: its own, the local server's, or the end here of an ssh host's tunnel"
  (let ((e (assoc name rex-servers)))
    (cond ((rex--ssh-host name) (rex--tunnel-socket name))
          ((and e (pair? (cdr e)) (string? (cadr e))) (cadr e))
          (else (rex-default-socket)))))

(define (rex--ssh-host name)
  "the ssh host of server NAME when rex-servers names it (NAME (ssh HOST)), else #f"
  (let ((e (assoc name rex-servers)))
    (and e (pair? (cdr e)) (pair? (cadr e)) (eq? (car (cadr e)) 'ssh) (cadr (cadr e)))))

(define (rex--tunnel-socket name) (string-append (compos-cache-dir) "/rex-" name ".sock"))
(define (rex--tunnel-name name) (string-append "rex-tunnel-" (string-downcase name)))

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
      ;; the server no longer has the session: forget it
      (unless ok (rex--drop-session! server sid) (rex--redraw!))
      (when ok
        (let* ((listed (or (plist-get v 'blocks) '()))
               (ids (map (lambda (b) (plist-get b 'block_id)) listed)))
          ;; a block the server no longer lists is gone
          (for-each (lambda (b)
                      (when (and (equal? (plist-get b 'session) sid) (equal? (plist-get b 'server) server)
                                 (not (member (plist-get b 'id) ids)))
                        (rex--drop-block! (plist-get b 'id))))
                    *rex-blocks*)
          (for-each (lambda (b) (rex--take-block! server sid b)) listed)
          (rex--reopen! (map (lambda (b) (plist-get b 'block_id)) listed)))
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
        (lambda (ok v) (when ok (rex--update-block! id (lambda (x) (plist-put x 'title (plist-get v 'title)))) (rex--retitle! id) (rex--redraw!))))
      (rex-block-method server sid id "pwd" '()
        (lambda (ok v) (when ok (rex--update-block! id (lambda (x) (plist-put x 'pwd (rex--path (plist-get v 'pwd))))) (rex--redraw!))))
      (rex-block-method server sid id "process" '()
        (lambda (ok v)
          (when ok
            (rex--update-block! id (lambda (x) (plist-put x 'process (rex--proc-label (plist-get v 'foreground)))))
            (rex--redraw!))))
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
(define *rex-closed-on-purpose* (if (boundp '*rex-closed-on-purpose*) *rex-closed-on-purpose* '()))

;; A connection that ends when nobody closed it (the server restarted, a
;; code reload at boot ended the process) comes back: every few seconds,
;; while the server's socket is there.
(define (rex--reconnect-soon! name)
  (unless (member name *rex-closed-on-purpose*)
    (debounce! (string-append "rex-reconnect:" name) 3000
      (lambda (_)
        (when (and (not (rex-info name))
                   (or (rex--ssh-host name) (file-exists? (rex-server-socket name)))
                   (not (member name *rex-closed-on-purpose*)))
          (rex-server-open! name)))
      #f)))

(define *rex-on-ready* (if (boundp '*rex-on-ready*) *rex-on-ready* '()))

(define (rex-server-open! name . k)
  "(rex-server-open! NAME [K]) -- connect to the Rex server NAME of rex-servers, follow every event, and load its sessions; K runs once the sessions are known"
  (set! *rex-closed-on-purpose* (filter (lambda (n) (not (equal? n name))) *rex-closed-on-purpose*))
  (when (pair? k) (set! *rex-on-ready* (alist-put *rex-on-ready* name (car k))))
  (rex-on-event! rex--event)
  (let ((info (rex-info name)))
    (cond ((and info (eq? (plist-get info 'status) 'ready)) (rex--attach! name))
          ;; another machine: its socket comes here through ssh first
          ((rex--ssh-host name)
           (rex--tunnel-up! name
             (lambda (ok why)
               (if ok
                   (rex-connect! name (rex-server-socket name))
                   (message (string-append "Rex " name ": " why))))))
          ;; the server's welcome attaches (rex--event)
          (else (rex-connect! name (rex-server-socket name))))))

;; Every welcome, the first one or one after the connection came back,
;; follows the whole server and loads its sessions again.
(define (rex--attach! name)
  (rex-request name "session.attach_all" (list 'event_scope "all")
    (lambda (ok v)
      (if (not ok)
          (message (string-append "Rex " name ": " v))
          (begin
            (for-each (lambda (s) (rex--load-session! name (plist-get s 'session_id) (plist-get s 'label)))
                      (or (plist-get v 'sessions) '()))
            (let ((k (assoc name *rex-on-ready*)))
              (when k
                (set! *rex-on-ready* (alist-delete *rex-on-ready* name))
                ((cadr k)))))))))

(define (rex-server-close! name)
  "(rex-server-close! NAME) -- close the connection to NAME; its blocks keep running on the server"
  (set! *rex-closed-on-purpose* (cons name *rex-closed-on-purpose*))
  (rex-disconnect! name)
  (rex--drop-server! name)
  (rex--redraw!))

(define (rex-open-servers!)
  "connect to every server of rex-servers that is not connected"
  (for-each (lambda (e) (unless (rex-info (car e)) (rex-server-open! (car e)))) rex-servers))

;;; ------------------------------------------------------------ other hosts
;; A Rex server on another machine is reached over ssh: its Unix socket is
;; forwarded to one here (ssh -L), the tunnel held open as an endpoint,
;; and the connection is the same as to the local server.

(effects! '(write execute external))
(define (rex--tunnel-up! name k)
  "in a task, forward server NAME's socket from its ssh host to (rex--tunnel-socket NAME); K gets (OK? WHY)"
  (task-spawn
    (lambda ()
      (let ((host (rex--ssh-host name))
            (local (rex--tunnel-socket name))
            (tunnel (rex--tunnel-name name)))
        (if (and (endpoint-connected? tunnel) (file-exists? local))
            (k #t "")
            (let ((remote (string-trim (shell-command->string
                            (string-append
                              "ssh -o BatchMode=yes -o ConnectTimeout=8 " (sh-quote host) " "
                              (sh-quote (string-append
                                "for p in \"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/rex/server.sock\" "
                                "\"$HOME/Library/Application Support/rex/server.sock\"; "
                                "do [ -S \"$p\" ] && { printf %s \"$p\"; exit 0; }; done; exit 1"))
                              " 2>/dev/null")
                            "/tmp"))))
              (if (not (string-prefix? "/" remote))
                  (k #f (string-append "no Rex server answers on " host))
                  (begin
                    (when (endpoint-connected? tunnel) (endpoint-stop! tunnel))
                    (when (file-exists? local) (delete-file! local))
                    (endpoint-start! tunnel
                      (list 'command "ssh"
                            'args (list "-N" "-o" "ExitOnForwardFailure=yes" "-o" "StreamLocalBindUnlink=yes"
                                        "-o" "ServerAliveInterval=30" "-o" "BatchMode=yes"
                                        "-L" (string-append local ":" remote) host)
                            'framing "raw"))
                    ;; ssh makes the socket here once it is connected
                    (let wait ((n 0))
                      (cond ((file-exists? local) (k #t ""))
                            ((> n 50) (k #f (string-append "the tunnel to " host " did not open")))
                            (else (app-pause 200) (wait (+ n 1)))))))))))))

(define (rex-add-host! host)
  "(rex-add-host! HOST) -- reach the Rex server on the ssh host HOST from here: add it to rex-servers and connect"
  (unless (assoc host rex-servers)
    (customize-save! 'rex-servers (append rex-servers (list (list host (list 'ssh host))))))
  (rex-server-open! host))

(effects! '(write display external))
;; the hosts a new one is likely among: the Host entries of ~/.ssh/config
;; and the machines of the tailnet; any other name can be typed
(effects! '(read external))
(define (rex--host-candidates)
  (let* ((cfg (expand-file-name "~/.ssh/config"))
         (ssh (if (file-exists? cfg)
                  (apply append
                    (map (lambda (l)
                           (let ((ws (filter (lambda (w) (not (equal? w ""))) (string-split (string-trim l) " "))))
                             (if (and (pair? ws) (equal? (string-downcase (car ws)) "host"))
                                 (filter (lambda (h) (not (or (string-contains? h "*") (string-contains? h "?")))) (cdr ws))
                                 '())))
                         (string-split (read-file cfg) "\n")))
                  '()))
         (ts (let ((j (json-parse (shell-command->string
                         "(tailscale status --json || /Applications/Tailscale.app/Contents/MacOS/Tailscale status --json) 2>/dev/null" "/tmp"))))
               (if (and j (plist-get j 'Peer))
                   (let loop ((p (plist-get j 'Peer)) (out '()))
                     (if (or (null? p) (null? (cdr p))) (reverse out)
                         (let ((name (plist-get (cadr p) 'HostName)))
                           (loop (cddr p) (if (string? name) (cons (string-downcase name) out) out)))))
                   '()))))
    (let loop ((xs (append ssh ts)) (out '()))
      (cond ((null? xs) (reverse out))
            ((or (member (car xs) out) (assoc (car xs) rex-servers)) (loop (cdr xs) out))
            (else (loop (cdr xs) (cons (car xs) out)))))))

(effects! '(write display external))
;;;###autoload
(define-command "rex-add-host" "Reach the Rex server on another machine over ssh: it gets a tab in the Rex list"
  (lambda ()
    (completing-read "Rex host (an ssh host): " (rex--host-candidates)
      (lambda (host)
        (let ((h (string-trim host)))
          (unless (equal? h "")
            (rex-add-host! h)
            (rex--host-tabs! (rex--listing))
            (list-refresh! (rex--listing))))))))

(effects! '(write))
(define (rex--host-tabs! buf)
  "give the listing BUF a tab per Rex host, after all"
  (when (buffer-known? buf)
    (buffer-set-local! buf 'list-view-opts
      (list 'tabs (cons (list "all" (lambda (buf r) #t))
                        (map (lambda (e)
                               (let ((host (car e)))
                                 (list host (lambda (buf r) (equal? (plist-get r 'server) host)))))
                             rex-servers))))
    (buffer-set-local! buf 'list-layout-cache #f)))

;;; --------------------------------------------------------------- events
;; One handler hears every server, in order: (rex--event SERVER JSON).

(effects! '(write))
(define (rex--event server text)
  (let* ((j (json-parse text))
         (type (and j (plist-get j 'type))))
    (cond ((not j) #f)
          ((equal? type "compos_closed")
           (rex--drop-server! server)
           (rex--redraw!)
           (rex--reconnect-soon! server))
          ((equal? type "welcome") (rex--attach! server))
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
           ;; a closed block's buffer has nothing left to show: it goes,
           ;; as a terminal whose program exits does
           (let ((b (rex-block (plist-get p 'block_id))))
             (when (and b (boundp 'term-kill-buffer-on-exit) term-kill-buffer-on-exit
                        (buffer-known? (rex-block-buffer b)))
               (buffer-kill! (rex-block-buffer b))))
           (rex--drop-block! (plist-get p 'block_id))
           (rex--redraw!))
          ((equal? type "session_label_changed")
           (rex--put-session! (list 'server server 'id sid 'label (plist-get p 'label)))
           ;; the session is in its blocks' buffer names
           (for-each (lambda (b) (when (equal? (plist-get b 'session) sid) (rex--retitle! (plist-get b 'id))))
                     *rex-blocks*)
           (rex--redraw!))
          ((member type '("session_view_changed" "block_created" "block_added" "block_label_changed"))
           (debounce! (string-append "rex-load:" sid) 150
                      ;; a session destroyed meanwhile stays gone
                      (lambda (s) (when (rex-session server s) (rex--load-session! server s (rex-session-label server s)))) sid))
          (else #f))))

(define (rex--block-event server sid p)
  (let ((id (plist-get p 'block_id))
        (name (plist-get p 'name))
        (f (plist-get p 'payload)))
    (cond ((equal? name "title_changed")
           (rex--update-block! id (lambda (b) (plist-put b 'title (plist-get f 'title))))
           (rex--retitle! id))
          ((equal? name "pwd_changed")
           (rex--update-block! id (lambda (b) (plist-put b 'pwd (rex--path (plist-get f 'pwd))))))
          ((equal? name "process_changed")
           (rex--update-block! id (lambda (b) (plist-put b 'process (rex--proc-label (plist-get f 'foreground))))))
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
          ;; a program that says nothing of itself (a shell, a build): its
          ;; foreground process says it, running when it is not the shell
          ((and (null? states) (string? (plist-get b 'process))
                (not (member (plist-get b 'process) rex-shell-names)))
           (list "running" "info"))
          (else (list "idle" "dim")))))

(define (rex--proc-label p)
  "a process's label, as Rex says to make one: its script, else its argv0, else its name; the base name"
  (let ((l (and (pair? p) (or (plist-get p 'script) (plist-get p 'argv0) (plist-get p 'name)))))
    (and (string? l)
         (let ((base (car (reverse (string-split l "/")))))
           ;; a login shell's argv0 is -zsh
           (if (string-prefix? "-" base) (substring base 1 (string-length base)) base)))))

(define rex-shell-names
  '("zsh" "-zsh" "bash" "-bash" "fish" "sh" "dash" "ksh" "tcsh" "csh" "nu" "elvish" "xonsh" "login"))

(effects! '(read))
(define (rex-block-name b)
  "the name a reader knows a block by: the chat it runs, else its title, else its label"
  (let ((chat (rex-agent-chat (plist-get b 'id)))
        (t (plist-get b 'title)))
    (cond (chat chat)
          ((and (string? t) (not (equal? t ""))) t)
          (else (plist-get b 'label)))))
(public! 'rex-block-name
  "(rex-block-name BLOCK) -- the name a reader knows a Rex block by: the chat it runs, else its title, else its label")

(define (rex-agent-chat id)
  "(rex-agent-chat BLOCK-ID) -- the chat whose agent runs in block BLOCK-ID, or #f"
  (and id (find (lambda (buf) (equal? (buffer-local-value 'rex-agent-block buf) id)) (buffer-list))))
(effects! '(pure))

(define (rex--short id)
  (let ((n (string-length id))) (substring id (max 0 (- n 4)) n)))

(effects! '(read))
(define (rex-block-buffer b)
  "(rex-block-buffer BLOCK) -- the buffer that shows BLOCK: the one already showing it, else a new name after its session and title, *rex:SESSION/TITLE* (*rex:HOST:SESSION/TITLE* for another machine), TITLE<2> when two blocks share a title"
  (or (rex--block-buffer-of (plist-get b 'id))
      (rex--unique-name (rex--title-buffer-name b))))

(define (rex--block-buffer-of id)
  "the buffer that shows block ID, found by the block it says it shows, or #f"
  (find (lambda (buf) (equal? (buffer-local-value 'rex-block buf) id)) (buffer-list)))

(define (rex--title-buffer-name b)
  ;; the session, then the block's title: a shell's title (user@host:dir)
  ;; says little without the session it works in, as portal-rex names them
  (let ((server (plist-get b 'server)))
    (string-append "*rex:" (if (equal? server "local") "" (string-append server ":"))
                   (rex-session-label server (plist-get b 'session)) "/" (rex-block-name b) "*")))

(define (rex--unique-name name)
  (if (not (buffer-known? name)) name
      (let loop ((n 2))
        (let ((try (string-append name "<" (number->string n) ">")))
          (if (buffer-known? try) (loop (+ n 1)) try)))))

(effects! '(write))
(define (rex--retitle! id)
  "rename block ID's buffer after the block's title, when it has a buffer and another name"
  (let ((buf (rex--block-buffer-of id)) (b (rex-block id)))
    (when (and buf b)
      (let ((want (rex--title-buffer-name b)))
        ;; TITLE, or TITLE<N> it took beside a twin, is already right
        (unless (or (equal? buf want)
                    (string-prefix? (string-append (substring want 0 (- (string-length want) 1)) "*<") buf))
          (rename-buffer! buf (rex--unique-name want)))))))
(effects! '(read))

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
             (cons (list 'kind "sep" 'id (string-append "sep:" server ":" sid) 'server server 'session sid 'count (length blocks)
                         'name (string-append (if (equal? server "local") "" (string-append server " · "))
                                              (plist-get s 'label)))
                   blocks)))
         *rex-sessions*)))

(define (rex--cells buf r)
  (if (rex--sep? r)
      ;; a heading as ibuffer draws one: the chevron, then the session's
      ;; name, its kind, a rule and the tally, nothing in the fields
      (list (list "▾" "dim") (list (rex--heading-text buf r) "list-section-name") "" "" "")
      (let ((state (rex-block-state r)))
        (list ""
              (rex-block-name r)
              (list (car state) (rex--state-face (cadr state)))
              (or (plist-get r 'process) "")
              (let ((p (plist-get r 'pwd))) (if p (abbreviate-file-name p) ""))))))

(define (rex--state-face tone)
  (cond ((equal? tone "warn") "warning")
        ((equal? tone "bad") "error")
        ((equal? tone "good") "success")
        ((equal? tone "info") "accent")
        (else "dim")))

;; COMPOS  session ───── 3 blocks, the rule as wide as the name column
(define (rex--heading-text buf r)
  (let* ((n (plist-get r 'count))
         (tally (string-append (number->string n) (if (= n 1) " block" " blocks")))
         (head (string-append (string-upcase (plist-get r 'name)) "  session"))
         (cols (list-columns buf))
         (width (and (> (length cols) 1) (list-col-width (nth 1 cols))))
         (gap (and width (- width (string-length head) (string-length tally) 2))))
    (if (and gap (> gap 0))
        (string-append head " " (string-repeat "─" gap) " " tally)
        (string-append head "  " tally))))

(define (rex--columns buf)
  (list (list "" 1)
        (list "NAME" #f)
        (list "STATE" 9)
        (list "PROGRAM" 12)
        (list "DIRECTORY" 28)))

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
           "k closes the block (its program ends), K kills the session, <left> and <right> switch the host tabs, h adds a host (reached over ssh), g loads everything again. / narrows, q quits.")
    'buffer "*rex*"
    'transient #f
    ;; drawn as ibuffer draws: the grid in the list font, a heading per session
    'composml-root (lambda (buf) (list 'tag "rex"))
    ;; a tab per host: rex--host-tabs! puts the hosts in each listing's own options
    'tabs (list (list "all" (lambda (buf r) #t)))
    ;; the tabs and / filter the rows the list already holds: only a list
    ;; with a local filter applies its tabs
    'local-filter #t
    ;; the title sits over the column labels, with no rule between
    'compact #t
    'rows rex--rows
    'key (lambda (buf r) (plist-get r 'id))
    'markable? (lambda (buf r) #f)
    'columns rex--columns
    'cells rex--cells
    'layouts (list (list 'name 'narrow 'max-cols (lambda (buf) 60)
                         'columns (lambda (buf) (let ((c (rex--columns buf))) (list (car c) (cadr c) (caddr c))))
                         'cells (lambda (buf r) (let ((c (rex--cells buf r))) (list (car c) (cadr c) (caddr c)))))
                   (list 'name 'wide 'default #t))
    'section? (lambda (buf r) (rex--sep? r))
    'separator? (lambda (buf r) (rex--sep? r))
    'preview (lambda (buf r) (rex-show-block! r))
    'title (lambda (buf)
             (let ((n (length *rex-blocks*)) (w (length (rex-waiting-blocks))))
               (string-append "Rex  " (number->string n) (if (= n 1) " block" " blocks")
                              (if (> w 0) (string-append " · " (number->string w) " waiting") ""))))
    'noun "block"
    'footer (lambda (buf) (rex--keys-card '(("/" "filter") ("q" "quit"))))
    'keys (append (map (lambda (v) (list (car v) (cadr v))) rex-verbs)
                  '(("q" "quit-window")))))

;; A block's buffer is the app's page: term-mode, with this minor mode on.
(register-minor-mode! "rex-detail-mode" (lambda (buf) #f) (lambda (buf) #f))
(minor-mode-keys! "rex-detail-mode"
  '(("C-c C-k" "rex-close") ("C-c C-r" "rex-rename") ("C-c C-n" "rex-new-terminal")))

(effects! '(write))
(define (rex--redraw!)
  ;; every Rex list, not the current group's: an event comes in a callback
  ;; that stands in no group, where the group's list name (*rex*, or
  ;; *rex*<2> on another group) is not the one on screen
  (debounce! "rex-redraw" 60
    (lambda (_)
      (for-each (lambda (b)
                  (when (equal? (buffer-local-value 'mode-name b) *rex-mode*) (list-refresh! b)))
                (buffer-list)))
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
    (buffer-set-local! buf 'terminal-renderer rex-terminal-renderer)
    (with-current-buffer buf (lambda () (terminal-mode-init! buf)))
    (enable-minor-mode! buf "rex-detail-mode")
    (rex--remember-open! (plist-get b 'id))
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

;;;###autoload
(defcustom 'rex-chat-programs '("claude" "codex" "agy" "gemini")
  "The programs M-x rex-chat offers, the first one first. Each is a connector: claude is rex, the others rex-NAME."
  'group 'rex 'type 'list)

(define (rex-chat-connector program)
  "(rex-chat-connector PROGRAM) -- the connector a rex chat on PROGRAM runs: rex for claude, else rex-PROGRAM"
  (if (equal? program "claude") "rex" (string-append "rex-" program)))

(define (rex-chat! program)
  "(rex-chat! PROGRAM) -- a new chat in this group whose agent is PROGRAM, live in a Rex block; answers the chat"
  (let* ((g (frame-group))
         (chat (group-chat-new-name g)))
    (buffer-create chat)
    (group-chat-init! chat g)
    (chat-set-group! chat g)
    (chat-attach-agent! chat (rex-chat-connector program))
    chat))

(define-command "rex-chat" "Start a chat whose agent is a program you choose (Claude Code, Codex, agy...), live in a Rex block of this group"
  (lambda ()
    (completing-read "Program: " rex-chat-programs
      (lambda (program)
        (when (member program rex-chat-programs)
          (switch-to-buffer! (rex-chat! program)))))))

(define-command "rex-open-chat" "Show the chat that drives the Rex block at point beside the list"
  (lambda ()
    (let* ((r (rex--at))
           (chat (and r (not (rex--sep? r)) (rex-agent-chat (plist-get r 'id)))))
      (if chat
          (display-buffer-other-window! chat)
          (message "No chat drives this block")))))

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
;;;###autoload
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
      (rex--host-tabs! buf)
      (app-open! buf)
      buf)))

;;; ---------------------------------------------------------- rex-shell
;; M-x shell, run by Rex: the shell outlives compos. Each group has a Rex
;; session of its name; the shell rex-shell made for it is reused, and
;; C-u starts another.

(define *rex-group-shells* (if (boundp '*rex-group-shells*) *rex-group-shells* '()))

(effects! '(read))
(define (rex--group-session-id server label)
  (let ((s (find (lambda (s) (and (equal? (plist-get s 'server) server) (equal? (plist-get s 'label) label))) *rex-sessions*)))
    (and s (plist-get s 'id))))

(effects! '(write display external))
(define (rex--show-shell! id)
  "show block ID's terminal in the window you are in, once the list has it"
  (rex--when-block id
    (lambda (b)
      (let ((buf (rex-visit-block! b)))
        (rex--claim! buf 'shell)
        (switch-to-buffer! buf)))))

(define (rex-shell! group fresh)
  "(rex-shell! GROUP FRESH) -- open GROUP's Rex shell, a new one when FRESH or when it is gone"
  (let* ((server (caar rex-servers))
         (label (or (and group (group-name group)) "compos"))
         (old (let ((e (assoc label *rex-group-shells*))) (and e (rex-block (cadr e)))))
         (remember (lambda (id) (set! *rex-group-shells* (cons (list label id) (alist-delete *rex-group-shells* label))))))
    (cond ((and old (not fresh)) (rex--show-shell! (plist-get old 'id)))
          ((rex--group-session-id server label)
           (rex-new-terminal! server (rex--group-session-id server label) #f (default-directory)
             (lambda (id) (remember id) (rex--show-shell! id))))
          (else
           (rex-new-session! server label #f (default-directory)
             (lambda (sid id) (when id (remember id) (rex--show-shell! id))))))))

;; The prompt: a tab per Rex session (workspace) and one for all of them.
;; The first row starts a new shell in the tab's session, the group's own
;; on the all tab; the rest are the session's blocks.
(define *rex-new-shell-row* "+ new shell")

(effects! '(read))
(define (rex--prompt-rows tab)
  "(LABEL . ACTION) rows of TAB, a session id or all"
  (let* ((blocks (filter (lambda (b) (and (rex--terminal? (plist-get b 'flavor))
                                          (or (equal? tab "all") (equal? (plist-get b 'session) tab))))
                         *rex-blocks*))
         (label (lambda (b)
                  (string-append (rex-block-name b) "   "
                                 (rex-session-label (plist-get b 'server) (plist-get b 'session))
                                 " · " (car (rex-block-state b))
                                 (if (> (length (filter (lambda (x) (equal? (rex-block-name x) (rex-block-name b))) blocks)) 1)
                                     (string-append " · " (rex--short (plist-get b 'id))) "")))))
    (cons (cons *rex-new-shell-row* 'new)
          (map (lambda (b) (cons (label b) b)) blocks))))

(effects! '(write display external))
(define (rex-shell-prompt! group)
  "(rex-shell-prompt! GROUP) -- choose a Rex shell, or a new one, with a tab per Rex session"
  (let* ((server (caar rex-servers))
         (gsid (rex--group-session-id server (or (and group (group-name group)) "compos")))
         (sessions (filter (lambda (s) (equal? (plist-get s 'server) server)) *rex-sessions*))
         (tabs (cons (list "all" "all") (map (lambda (s) (list (plist-get s 'id) (plist-get s 'label))) sessions)))
         (tab (or gsid "all"))
         (rows (lambda () (rex--prompt-rows tab)))
         (on-confirm
          (lambda (label)
            (let ((row (assoc label (rows))))
              (cond ((not row) #f)
                    ((eq? (cdr row) 'new)
                     (if (equal? tab "all")
                         (rex-shell! group #t)
                         (rex-new-terminal! server tab #f (default-directory) rex--show-shell!)))
                    (else (rex--show-shell! (plist-get (cdr row) 'id))))))))
    (minibuffer-read-preview "Rex shell: " (map car (rows))
      (lambda (label) #f)
      on-confirm
      (lambda () #f))
    (minibuffer-tabbed! tabs tab
      (lambda (next)
        (set! tab next)
        (minibuffer-preview-candidates! (map car (rows)) on-confirm)))))

;;;###autoload
(define-command "rex-shell" "Choose a Rex shell, or start a new one, with a tab per Rex session; with C-u, a new shell at once"
  (lambda ()
    (let* ((group (frame-group)) (fresh (current-prefix-arg)) (server (caar rex-servers))
           (go (lambda () (if fresh (rex-shell! group #t) (rex-shell-prompt! group)))))
      (if (rex-info server) (go) (rex-server-open! server go)))))
(public! 'rex-shell! "(rex-shell! GROUP FRESH) -- open GROUP's Rex shell, a new one when FRESH")
(public! 'rex-shell-prompt! "(rex-shell-prompt! GROUP) -- choose a Rex shell or a new one, a tab per Rex session")

;;; ------------------------------------------------------ after a restart
;; A block's buffer does not outlive compos, but the block does: the ids
;; of the blocks that had buffers are kept in a file, and their buffers
;; open again when their session loads. At boot compos connects by
;; itself when this machine runs a Rex server (the autoload below).

(effects! '(read))
(define (rex--open-file) (string-append (compos-cache-dir) "/rex-open-blocks.json"))

(define (rex--open-ids)
  "the ids of the blocks that had buffers"
  (let* ((p (rex--open-file))
         (ids (and (file-exists? p) (json-parse (read-file p)))))
    (if (list? ids) (filter string? ids) '())))

(effects! '(write))
(define (rex--remember-open! id)
  (let ((ids (rex--open-ids)))
    (unless (member id ids)
      (write-file! (rex--open-file) (json-encode (cons id ids))))))

(define (rex--reopen! ids)
  "open again the buffers of the blocks among IDS that had one"
  (let ((open (rex--open-ids)))
    (for-each (lambda (id)
                (let ((b (rex-block id)))
                  (when (and b (member id open) (rex--terminal? (plist-get b 'flavor))
                             (not (process-running? (rex-block-buffer b))))
                    (rex-visit-block! b))))
              ids)))

(effects! '(write external))
;; a *rex* the desktop brings back loads this package for its mode
;;;###autoload
(autoload-modes "rex-mode")

;;;###autoload
(after-init
  (lambda ()
    (when (file-exists? (rex-default-socket))
      ;; not while rex.scm itself is loading: its own copy of this form
      ;; runs at once after boot, and a require there recursed and failed
      (unless (boundp 'rex-open-servers!) (require 'rex))
      (when rex-connect-at-startup
        (rex-open-servers!)
        ;; boot is the one time nothing tells a failed connect: look once
        (debounce! "rex-boot-check" 15000
          (lambda (_) (unless (pair? (rex-connections)) (rex-open-servers!))) #f)))))

;;; ------------------------------------------------- agents and their MCP
;; An agent started in a Rex block gets the MCP servers its group chose,
;; from the servers this editor knows (M-x mcp-hub). Compos writes them as
;; one config file per group and starts the agent with it, so every agent
;; of a group has the same tools however it is started.

(defcustom 'rex-agent-command '("claude" "--mcp-config" "{mcp}")
  "The agent M-x rex-agent starts in a Rex block, as a list of words. {mcp} is the group's MCP config file.")

(defcustom 'rex-default-mcp-servers '("compos")
  "The MCP servers a group's agents get when the group chose none.")

(effects! '(read))
(define (rex-mcp-known)
  "the names of every MCP server this editor knows"
  (map (lambda (e) (value->string (car e))) *mcp-registry*))

(define (rex-group-mcp group)
  "(rex-group-mcp GROUP) -- the MCP servers GROUP's agents get, by name"
  (or (and group (group-setting group 'mcp-servers)) rex-default-mcp-servers))

(effects! '(pure))
(define (rex--mcp-entry spec)
  "a registered SPEC as a Claude Code mcpServers entry"
  (let ((url (plist-get spec 'url)))
    (if url
        (append (list 'type "http" 'url url)
                (if (plist-get spec 'headers) (list 'headers (plist-get spec 'headers)) '()))
        (append (list 'command (plist-get spec 'command)
                      'args (or (plist-get spec 'args) '()))
                (if (plist-get spec 'env) (list 'env (plist-get spec 'env)) '())))))

(effects! '(write))
(define (rex-group-mcp-file group)
  "(rex-group-mcp-file GROUP) -- write GROUP's MCP config for agents and answer its path"
  (let* ((names (rex-group-mcp group))
         (entries (apply append
                    (map (lambda (n)
                           (let ((e (assoc (string->symbol n) *mcp-registry*)))
                             (if e (list (string->symbol n) (rex--mcp-entry (cadr e))) '())))
                         names)))
         (path (compos-temp-file (string-append "rex-mcp-" (or group "none") ".json"))))
    (write-file! path (if (null? entries)
                          "{\"mcpServers\": {}}"
                          (json-encode (list 'mcpServers entries) #t)))
    path))

(define (rex-group-mcp-set! group names)
  "(rex-group-mcp-set! GROUP NAMES) -- the MCP servers GROUP's agents get"
  (group-setting-set! group 'mcp-servers names))

(effects! '(write display))
;;;###autoload
(define-command "rex-group-mcp" "Choose the MCP servers this group's agents get: RET adds or takes away the one chosen"
  (lambda ()
    (let* ((group (frame-group))
           (on (rex-group-mcp group)))
      (completing-read "MCP server for this group's agents: "
        (map (lambda (n) (string-append (if (member n on) "[x] " "[ ] ") n)) (rex-mcp-known))
        (lambda (choice)
          (let* ((n (substring choice 4 (string-length choice)))
                 (next (if (member n on) (filter (lambda (x) (not (equal? x n))) on) (append on (list n)))))
            (rex-group-mcp-set! group next)
            (message (string-append (group-name group) " agents get: "
                                    (if (null? next) "no MCP server" (string-join next ", "))))))
        'require-match #t))))

(effects! '(write display external))
(define (rex-agent-session-label buf)
  "(rex-agent-session-label BUF) -- the Rex session a rex chat BUF runs its program in: its group's"
  (let ((g (and (buffer-known? buf) (buffer-group buf))))
    (or (and g (group-name g)) "compos")))

(define (rex-agent-block! buf id)
  "(rex-agent-block! BUF BLOCK-ID) -- BUF, a rex chat, runs its agent in block BLOCK-ID: the Rex list names the block after the chat"
  (when (buffer-known? buf)
    (buffer-set-local! buf 'rex-agent-block id)
    (rex--redraw!))
  #t)

(define (rex-agent! group . rest)
  "(rex-agent! GROUP [COMMAND] [DIR]) -- start an agent in GROUP's Rex session with GROUP's MCP servers and show it"
  (let* ((server (caar rex-servers))
         (label (or (and group (group-name group)) "compos"))
         (mcp (rex-group-mcp-file group))
         (words (map (lambda (w) (if (equal? w "{mcp}") mcp w))
                     (or (and (pair? rest) (car rest)) rex-agent-command)))
         (dir (or (and (> (length rest) 1) (cadr rest)) (default-directory)))
         (sid (rex--group-session-id server label)))
    (if sid
        (rex-new-terminal! server sid words dir rex--show-shell!)
        (rex-new-session! server label words dir (lambda (s id) (when id (rex--show-shell! id)))))))

;;;###autoload
(define-command "rex-agent" "Start an agent in this group's Rex session, with the group's MCP servers"
  (lambda ()
    (let ((group (frame-group)) (server (caar rex-servers)))
      (if (rex-info server)
          (rex-agent! group)
          (rex-server-open! server (lambda () (rex-agent! group)))))))

;; These are used from anywhere, not only in the Rex list: M-x offers them
;; in every buffer.
;;;###autoload
(app-entry! "rex-shell")
;;;###autoload
(app-entry! "rex-agent")
;;;###autoload
(app-entry! "rex-group-mcp")
;;;###autoload
(app-entry! "rex-next-waiting")
;;;###autoload
(app-entry! "rex-chat")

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
