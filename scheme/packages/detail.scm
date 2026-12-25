;;; detail.scm --- a list opens its rows into one window, and keeps it.
;;;
;;; Every table whose rows are their own buffer needs the same thing:
;;; Sentry issues, WhatsApp chats, MCP servers, Google items. RET on a row
;;; shows that row's buffer beside the list, and the NEXT row takes the
;;; same window. Each row is a new buffer name, so display-buffer's
;;; reuse-window never matches: without this the layout grows a pane per
;;; row.
;;;
;;; A detail is an ordinary buffer. It is kept, it is writable, and it
;;; stays when the list goes. Three things make it:
;;;
;;;   THE WINDOW IS REMEMBERED, per list. The first row picks one through the display chain
;;;     as category detail; every row after it retakes that window. This is
;;;     the one place a window is remembered rather than chosen at display
;;;     time, and the memory lapses on its own.
;;;   THE LIST OWNS WHAT IT OPENED: the detail is the list's child
;;;     (dismiss.scm), so q on the list takes the detail with it, and the
;;;     details opened from one list are each other's siblings.
;;;   C-` WALKS THE SIBLINGS in the detail window, most recent first. Three
;;;     rows opened is three buffers to flip through without going back to
;;;     the list. It is chat-mode's key doing chat-mode's job for any list.
;;;
;;; A list that rewrites ONE detail buffer per row (notmuch's *mail*, the
;;; telemetry event) needs none of this: reuse-window already finds the
;;; name. Such a list may still call display-buffer-detail! for the window,
;;; and the walk then has one buffer and says so.

(require 'buffer-relations)

(domain! 'windows)
(effects! '(read))

(define *detail-windows* '())   ;; ((OWNER WINDOW) ...)

;; the window the list OWNER opens its rows into, while it is still one to
;; use: a live work window, not the asking window, and not holding the list
(define (detail-window &optional owner)
  (let* ((o (or owner (window-buffer (active-window))))
         (hit (assoc o *detail-windows*))
         (win (and hit (cadr hit))))
    (and win
         (member win (display--work-windows))
         (not (equal? win (active-window)))
         (not (equal? (window-buffer win) o))
         win)))

;; the list this detail was opened from, or #f. A kept detail is nobody's
;; child any more, and still says which list it came from, so the walk keeps
;; reaching it.
;; The page beside the list you are in reads with you: it keeps the colours
;; of the selected window instead of stepping down as an inactive one, so
;; surfing from the list does not show the page muted.
(define *detail-live* #f)

(define (detail--classes buf)
  (filter (lambda (c) (not (equal? c ""))) (string-split (or (buffer-local-value 'window-class buf) "") " ")))

(define (detail--set-class! buf cls on?)
  (when (and buf (buffer-exists? buf))
    (let* ((cs (filter (lambda (c) (not (equal? c cls))) (detail--classes buf)))
           (cs (if on? (append cs (list cls)) cs)))
      (buffer-set-local! buf 'window-class (if (null? cs) #f (string-join cs " "))))))

(define (detail--set-live! buf on?)
  (detail--set-class! buf "detail-live" on?))

(define (detail--beside owner)
  ;; the page on screen that OWNER, the selected window's buffer, opened
  (let loop ((ws (window-list)))
    (cond ((null? ws) #f)
          ((and (not (equal? (car (car ws)) (active-window)))
                (equal? (buffer-relation (cadr (car ws)) 'detail) owner))
           (cadr (car ws)))
          (else (loop (cdr ws))))))

(define (detail--sync-live!)
  (let* ((owner (window-buffer (active-window)))
         (buf (and owner (detail--beside owner))))
    (unless (equal? buf *detail-live*)
      (detail--set-live! *detail-live* #f)
      (detail--set-live! buf #t)
      (set! *detail-live* buf))))

(add-hook! 'post-command-hook 'detail--sync-live!)

(define-style! 'detail "
/* Detail pages keep breathing room around their content whether they
   wrap blocks in ui/page, draw bare blocks, or render plain text. */
.window.detail-view .blocks-view:not(.agent-view) > .blocks-scroll:not(:has(> .semantic-list, > .semantic-list-header, > .c-list-view, > .block-list-root > .semantic-list)) {
  padding: var(--s9, 16px) var(--s11, 22px) var(--s14, 34px);
}
.window.detail-view .blocks-scroll > .c-page {
  padding: 0;
}
.window.detail-view.no-nums .buf .line {
  padding-left: var(--s11, 22px);
  padding-right: var(--s11, 22px);
}
.window.inactive.detail-live {
  --text-strong: inherit; --text-body: inherit; --text-soft: inherit; --text-faint: inherit; --text-dim: inherit;
  --accent: inherit; --accent-wash: inherit; --ok: inherit; --warn: inherit; --edge: inherit;
  --surface-pane: var(--paper-bg, #efeadf); --surface-sunken: inherit; --surface-chrome: var(--paper-bg, #efeadf); --surface-select: inherit;
}
")

(define (detail-owner &optional buf)
  (let* ((b (or buf (current-buffer)))
         (of (and (buffer-known? b) (buffer-parent b 'detail))))
    (or of (buffer-parent b))))

;; the walk order: this buffer, then the other details of the same list,
;; most recently used first. Open buffers only, exactly as a chat pane walks.
(define (detail-ring)
  (let* ((buf (current-buffer))
         (owner (detail-owner buf))
         (open (buffer-list)))
    (cons buf
          (if (not owner)
              '()
              (filter (lambda (b) (and (member b open)
                                       (not (equal? b buf))
                                       (equal? (buffer-relation b 'detail) owner)))
                      (buffer-list-mru))))))

(public! 'detail-window
  "(detail-window [OWNER]) — the window the list OWNER opens its rows into, or #f")
(public! 'detail-owner
  "(detail-owner [BUF]) — the list BUF was opened from, or #f")

(effects! '(write display))

(define (detail-window-forget! owner)
  (set! *detail-windows*
        (filter (lambda (e) (not (equal? (car e) owner))) *detail-windows*)))

(define (detail-window-note! owner win)
  (detail-window-forget! owner)
  (set! *detail-windows* (cons (list owner win) *detail-windows*))
  win)

;; the list owns what it opened, and what it opened knows the key that
;; walks its siblings
(define (detail-adopt! owner name)
  (when (and (buffer-known? owner) (buffer-known? name) (not (equal? owner name)))
    (buffer-relate! name 'detail owner)
    (when (and (boundp 'buffer-child!)
               (not (buffer-local-value 'detail-kept name))
               (not (equal? (buffer-parent name) owner)))
      (buffer-child! owner name)))
  (if (minor-mode-on? name "detail-mode")
      (detail--set-class! name "detail-view" #t)
      (enable-minor-mode! name "detail-mode"))
  name)

;; show NAME in the window OWNER opens its rows into, keep that window for
;; the next row, and select nothing: point stays in the list. OWNER names
;; the list, and defaults to the buffer that is asking.
;; a list that opens pages is an app, so app-dismiss and app-layout reach
;; it: a list no app claimed becomes one, named after the list buffer, and
;; its pages join it
(define (detail--claim-app! owner name)
  (when (and (boundp 'app-claim!) (buffer-known? owner))
    (let ((id (or (app-id owner)
                  (app-claim! owner (string-append "list:" owner) 'list))))
      (unless (app-id name) (app-claim! name id 'detail)))))

(define (detail--join-owner-group! owner name)
  (let ((g (and (buffer-known? owner) (buffer-known? name) (buffer-group owner))))
    (when (and g (not (equal? g (buffer-group name))))
      (buffer-move-to-group! name g))))

;; Every detail page shown beside a listing gets anchor-mode (when it draws
;; blocks) and a drawn keys bar in its footer (when it has not set one), so an
;; app never lands without anchors or visible keybindings.
(define (detail--default-keys buf)
  (let* ((mode (buffer-local-value 'mode-name buf))
         (km (and mode (mode-keymap mode)))
         (raw (if (and km (member km (keymap-names))) (keymap-bindings km) '()))
         (skip '("TAB" "S-TAB" "M-<up>" "M-<down>" "<left>" "<right>" "<up>" "<down>" "q" "M-n" "M-p"))
         (short (lambda (cmd)
                  (let ((parts (string-split cmd "-")))
                    (car (reverse parts)))))
         (own (let loop ((ps raw) (n 0) (acc '()))
                (cond ((or (null? ps) (>= n 6)) (reverse acc))
                      ((or (member (car (car ps)) skip)
                           (string-prefix? "keymap:" (cadr (car ps))))
                       (loop (cdr ps) n acc))
                      (else (loop (cdr ps) (+ n 1)
                                  (cons (list (car (car ps)) (short (cadr (car ps)))) acc)))))))
    (append own
            (if (and (boundp 'minor-mode-on?) (minor-mode-on? buf "anchor-mode"))
                '(("TAB" "anchors"))
                '())
            '(("C-`" "next page") ("M-RET" "keep") ("q" "quit")))))

(define (detail--ensure-ux! buf)
  (when (and buf (buffer-exists? buf))
    (let ((blocks (buffer-local-value 'render-blocks buf)))
      (when (and blocks (boundp 'anchor-set-blocks!) (boundp 'minor-mode-on?))
        (when (and (boundp 'anchor-list) (null? (anchor-list buf)))
          (anchor-set-blocks! buf (buffer-text buf) blocks))
        (unless (minor-mode-on? buf "anchor-mode")
          (enable-minor-mode! buf "anchor-mode"))
        (when (boundp 'anchor-sync!) (anchor-sync! buf))))
    (when (and (not (buffer-local-value 'footer-line-blocks buf))
               (boundp 'component))
      (desktop-skip! buf 'footer-line-blocks)
      (buffer-set-local! buf 'footer-line-blocks
        (list (component 'ui/keys-bar (list 'main (detail--default-keys buf))))))))

(define (display-buffer-detail! name &optional owner)
  (let* ((o (or owner (window-buffer (active-window))))
         ;; a page lives in its list's group: a page another group made
         ;; before moves here, so one group never shows another's buffer
         (_ (detail--join-owner-group! o name))
         (me (active-window))
         ;; already where you stand, or already in another window: a display
         ;; never moves a buffer that is on screen
         (shown (if (equal? (window-buffer me) name) me (window-showing-other name me)))
         ;; else over a detail of this list already on screen, or the list's
         ;; remembered detail window only while it still holds that mode or a blank pane
         (last (and (not shown)
                    (or (find (lambda (w)
                                (and (not (equal? w me))
                                     (equal? (buffer-relation (window-buffer w) 'detail) o)))
                              (display--work-windows))
                        (let ((dw (detail-window o)))
                          (and dw
                               (let ((db (window-buffer dw))
                                     (m (or (buffer-local-value 'detail-family name)
                                            (buffer-local-value 'mode-name name)))
                                     (dm (or (buffer-local-value 'detail-family (window-buffer dw))
                                             (buffer-local-value 'mode-name (window-buffer dw)))))
                                 (or (string-prefix? " *pane*" db)
                                     (and m (equal? dm m))))
                               dw)))))
         ;; else it opens in the pane beside its list, never on top of it.
         ;; A detail shown is no use: C-x b's order stays until you go to it
         (win (let ((was *window-show-records*))
                (set! *window-show-records* #f)
                (unwind-protect
                  (lambda ()
                    (or shown
                        (and last (window-set-buffer! last name) last)
                        (panes-display-beside! name o)))
                  (lambda () (set! *window-show-records* was))))))
    (when win
      (detail-window-note! o win)
      (detail-adopt! o name)
      (detail--claim-app! o name)
      (detail--ensure-ux! name)
      (when (boundp 'chat-follow!) (chat-follow! name)))
    win))

;;; --- keeping one ----------------------------------------------------------------
;;; A list that rewrites ONE detail buffer per row can still keep a row. The
;;; kept buffer takes a name of its own, and that frees the name the app
;;; writes to, so the next row renders into a fresh buffer with nothing to
;;; overwrite. No app needs a flag for it: renaming is the whole mechanism.
;;;
;;; A kept detail stops being the list's child, so the list's q leaves it
;;; alone, and it stays in the walk, so C-` still reaches it.

(define *detail-names* '())   ;; ((MODE FN) ...)

;; MODE says what to call a detail it keeps; FN takes the buffer and answers
;; a name. Without a rule the buffer's own name takes a number.
(define (detail-name! mode fn)
  (set! *detail-names* (alist-put *detail-names* mode fn))
  mode)

(define (detail--free-name name)
  (if (not (buffer-known? name))
      name
      (let loop ((n 2))
        (let ((try (string-append name "<" (number->string n) ">")))
          (if (buffer-known? try) (loop (+ n 1)) try)))))

(define (detail-kept-name buf)
  (let* ((mode (buffer-local-value 'mode-name buf))
         (hit (assoc mode *detail-names*))
         (named (and hit ((cadr hit) buf)))
         (want (if (and (string? named) (not (equal? named ""))) named buf)))
    ;; a page already under its own name keeps it; only a clash takes a number
    (if (equal? want buf) buf (detail--free-name want))))

;; keep the detail in this window: it takes its own name, and the next row
;; opens a new one. It is nobody's child from here, and the walk keeps it.
(define (detail-keep!)
  (let* ((buf (current-buffer))
         (owner (detail-owner buf)))
    (cond
      ((not owner) (message "This buffer is not a list's detail") #f)
      ((buffer-local-value 'detail-kept buf) (message "This detail is already kept") #f)
      (else
        (let* ((want (detail-kept-name buf))
               (new (if (equal? want buf) buf (rename-buffer! buf want))))
          (cond
            ((not new) (message "That name is taken") #f)
            (else
              (buffer-relate! new 'detail owner)
              (buffer-set-local! new 'detail-kept #t)
              (buffer-unchild! new)
              (message (string-append "Kept as " new))
              new)))))))

(define-command "detail-keep"
  "Keep this detail: it takes a name of its own, and the next row opens a new one"
  (lambda () (detail-keep!))
  'modes '(detail-mode))

;;; --- the walk -------------------------------------------------------------------

(define *detail-ring* '())
(define *detail-pos* 0)

;; The first press lands on the buffer you came from and each further press
;; goes one deeper; any other command ends the walk. Two details and the key
;; flips between them.
(define (detail-cycle! dir)
  (unless (member (last-command) '("detail-next" "detail-previous"))
    (set! *detail-ring* (detail-ring))
    (set! *detail-pos* 0))
  (let ((live (filter buffer-known? *detail-ring*)))
    (unless (= (length live) (length *detail-ring*))
      (set! *detail-ring* live)
      (when (>= *detail-pos* (length live)) (set! *detail-pos* 0))))
  (let ((n (length *detail-ring*)))
    (if (< n 2)
        (message "No other detail open from this list")
        (begin
          (set! *detail-pos* (modulo (+ *detail-pos* dir) n))
          (switch-to-buffer! (list-ref *detail-ring* *detail-pos*))))))

(define-command "detail-next"
  "Walk the details opened from this list, most recently used first"
  (lambda () (detail-cycle! 1))
  'modes '(detail-mode))

(define-command "detail-previous"
  "Walk the details opened from this list, the other way"
  (lambda () (detail-cycle! -1))
  'modes '(detail-mode))

;; the key is the detail's own, so it shadows the global binding only
;; while you stand in a detail, the way chat-mode shadows it in a chat
(register-minor-mode! "detail-mode"
  (lambda (buf) (detail--set-class! buf "detail-view" #t) #t)
  (lambda (buf) (detail--set-class! buf "detail-view" #f) #t))
(for-each (lambda (b)
            (when (minor-mode-on? b "detail-mode")
              (detail--set-class! b "detail-view" #t)))
          (buffer-list))
(minor-mode-keys! "detail-mode"
  '(("C-`" "detail-next") ("C-M-`" "detail-previous") ("M-RET" "detail-keep")
    ;; the list's own items, from here (index.scm)
    ("N" "index-next-item") ("P" "index-previous-item") ("^" "index-up") ("x" "index-hide-item")))

;;; --- index-to-detail key forwarding -----------------------------------------
;;; Any key sequence not caught by a read-only index/listing (or global map)
;;; forwards to its open detail buffer's own keymaps (mode, minor, local, and
;;; anchor-at-point maps) while focus stays in the index.

(define *detail-forward-skip-maps* '("global" "movement-state-map" " *read-only*"))
(define *detail-forward-skip-cmds*
  '("self-insert-command" "index-up" "index-next-item" "index-previous-item" "index-hide-item"))

(domain! 'windows)
(effects! '(read))

(define (detail--beside-window owner)
  (let ((me (active-window)))
    (let loop ((ws (window-list)))
      (cond ((null? ws) #f)
            ((and (not (equal? (car (car ws)) me))
                  (equal? (buffer-relation (cadr (car ws)) 'detail) owner))
             (car (car ws)))
            (else (loop (cdr ws)))))))

(define (detail--forward-maps buf)
  (let ((maps (keymap--ladder buf #f #f)))
    (filter (lambda (m) (not (member (car m) *detail-forward-skip-maps*))) maps)))

(define (detail-forward-lookup buf seq)
  (and (string? buf)
       (buffer-exists? buf)
       (buffer-read-only? buf)
       (not (minibuffer-active?))
       (let* ((ctx (key-context))
              (over (cadr ctx))
              (locked? (and (pair? over) (pair? (cdr over)) (cadr over))))
         (and (not locked?)
              (let* ((win (or (detail-window buf) (detail--beside-window buf)))
                     (dbuf (and win (window-buffer win))))
                (and dbuf (buffer-exists? dbuf) (not (equal? dbuf buf))
                     (let ((r (keymap--resolve (detail--forward-maps dbuf) (keymap--seq seq))))
                       (cond ((equal? r 'prefix) 'prefix)
                             ((and (pair? r) (equal? (car r) 'command))
                              (let ((cmd (keymap--remap dbuf (cadr r))))
                                (and (not (member cmd *detail-forward-skip-cmds*))
                                     (list 'command win dbuf cmd))))
                             (else #f)))))))))

(define (detail-forward-dispatch seq)
  (let* ((buf (car (key-context)))
         (hit (detail-forward-lookup buf seq)))
    (cond ((equal? hit 'prefix) (list "prefix"))
          ((and (pair? hit) (equal? (car hit) 'command)) (list "command" "detail-forward-command"))
          (else #f))))

(effects! '(write display))

(define-command "detail-forward-command" "Run the detail buffer's binding for this key without leaving the index"
  (lambda ()
    (let* ((buf (current-buffer))
           (hit (detail-forward-lookup buf (last-keys))))
      (if (and (pair? hit) (equal? (car hit) 'command))
          (let ((win (nth 1 hit)) (dbuf (nth 2 hit)) (cmd (nth 3 hit)))
            (with-current-buffer dbuf
              (lambda ()
                (when win (goto-char! (window-point win)))
                (run-command cmd)))
            (when (and win (equal? (window-buffer win) dbuf))
              (window-set-point! win (buffer-point dbuf))
              (when (and (boundp 'minor-mode-on?) (minor-mode-on? dbuf "anchor-mode") (boundp 'anchor-sync!))
                (anchor-sync! dbuf))))
          (message "No detail command for this key"))))
  'modes '(detail-mode))

(when (boundp 'editing-neutral-commands!)
  (editing-neutral-commands! '("detail-forward-command")))

(effects! '(read))
(public! 'detail-forward-lookup
  "(detail-forward-lookup BUF SEQ) — 'prefix, ('command WIN DETAIL-BUF CMD), or #f when SEQ is unbound in read-only index BUF and bound in its open detail buffer")

(public! 'display-buffer-detail!
  "(display-buffer-detail! NAME [OWNER]) — show NAME in the one window the list OWNER opens its rows into, keep that window for the next row, and select nothing")
(public! 'detail-name!
  "(detail-name! MODE FN) — MODE says what to call a detail it keeps; FN takes the buffer and answers a name")
(public! 'detail-window-forget!
  "(detail-window-forget! OWNER) — drop the window OWNER opens its rows into; the next row picks one again")

