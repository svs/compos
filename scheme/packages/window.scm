;;; window.scm --- the public window doors over the window model.
;;;
;;; Emacs's window.el: the names a package or a person calls. The
;;; display-buffer chain and its actions, the float and the preview, the
;;; frame return stack and transient frames, window records, the fill
;;; pool and rule (window-fill-*), mode layout declarations, quit-window,
;;; winner and the tiling and motion commands. Where a window goes and
;;; what the frame draws is the model's decision (panes.scm, panes-mode.scm);
;;; a door here asks it. docs/PANES.md maps the files.

(domain! 'files)
(effects! '(read))

;;; --- display-buffer ------------------------------------------------------------
;;; *display-buffer-alist* says WHERE a buffer goes. It is Emacs' alist of
;;; the same name, in the shape this editor needs: a list of
;;;
;;;   (PATTERN ACTION PARAMS)
;;;
;;; read in order, first match wins. PATTERN is a substring of the buffer
;;; name, (category KIND) for a kind of display the caller names
;;; ((category preview) is a preview; (category foreign) is a buffer from
;;; outside the frame's group), or a procedure of NAME and ALIST. ACTION
;;; is one action name or a list of them, tried in order; the
;;; display-buffer section below lists them.
;;;
;;; A buffer with no rule, or a rule whose action is not one of
;;; *display-buffer-outside-layout*, goes where the window model places it.
;;; PARAMS is a plist, and every key has a default, so a rule says only
;;; what it wants to change:
;;;
;;;   'side   'right | 'left | 'top | 'bottom | 'center, for a float
;;;   'size   the share of the frame it takes     default one third
;;;
;;; A popup (popper.scm) is an ordinary buffer in an ordinary window: a
;;; rule with a procedure PATTERN sends it to the bottom of the frame.

(define *window-third* (/ 1 3))

(define *display-buffer-defaults* (list 'side 'right 'size *window-third*))

(define *display-buffer-alist*
  ;; no stock rule names a place, so a listing, the messages, a shell
  ;; take the window chain like any other buffer
  (list
        ;; a detail a list opens from one of its rows takes another
        ;; window and KEEPS it (packages/detail.scm): reuse a window
        ;; before growing the layout by a pane per row
        (list '(category detail) '(reuse-window use-some-window pop-up-window) '())
        ;; a preview takes another window, and buffer replacement puts
        ;; the window back. A buffer from outside the frame's group
        ;; takes a window the same way.
        ;; A preview goes to the window of its own mode first, so a Markdown
        ;; file from Dired replaces the Markdown file shown, not the chat.
        ;; Last, so a rule for a name wins, and a rule of your own
        ;; (add-display-rule! conses in front) wins too
        (list '(category preview) '(reuse-window mode-window use-some-window pop-up-window) '())
        (list '(category foreign) '(reuse-window use-some-window pop-up-window) '())))

;; A buffer from outside the frame's group. groups.scm answers; with no
;; groups, no buffer is foreign. A display of a foreign buffer that names
;; no category of its own is a display of category foreign, and the
;; stock rule sends it to another window. A rule of your own for
;; (category foreign) routes it elsewhere; a pane that shows it then
;; takes the frame out of the group.
(define display-foreign? (lambda (name) #f))

(define (display--alist-with-category name alist)
  (if (and (not (plist-get alist 'category)) (display-foreign? name))
      (append (list 'category 'foreign) alist)
      alist))

;; PARAMS is optional, so every rule written before the params existed
;; still reads the same and takes the defaults
(define (add-display-rule! pattern action &optional params)
  (set! *display-buffer-alist*
    (cons (list pattern action (if params params '()))
          *display-buffer-alist*)))

;; a rule matches a name by substring, a category the caller passed in
;; ALIST as 'category, or a procedure of NAME and ALIST that answers true
;; (Emacs display-buffer-alist). A rule written (category . KIND) reads
;; the same.
(define (display-rule-match? condition name alist)
  (cond ((string? condition) (string-contains? name condition))
        ((procedure? condition) (and (condition name alist) #t))
        ((and (pair? condition) (equal? (car condition) 'category))
         (let ((kind (cdr condition)))
           (equal? (if (pair? kind) (car kind) kind)
                   (plist-get alist 'category))))
        (else #f)))

;; the rule for NAME, or a rule with no action: the chain then starts
;; at the base action
(define (display-rule-for name &optional alist)
  (let ((a (or alist '())))
    (let loop ((rules *display-buffer-alist*))
      (cond ((null? rules) (list name '() '()))
            ((display-rule-match? (car (car rules)) name a) (car rules))
            (else (loop (cdr rules)))))))

(define (display-action-for name &optional alist)
  (let ((actions (display--rule-actions name alist)))
    (if (null? actions) #f (car actions))))

;; a rule's own value, else the default for that key
(define (display-rule-param name key)
  (let* ((rule (display-rule-for name))
         (rest (cdr (cdr rule)))
         (params (if (null? rest) '() (car rest)))
         (v (plist-get params key)))
    v))

(define (display-param name key)
  (or (display-rule-param name key)
      (plist-get *display-buffer-defaults* key)))

;; frame-local policy state: values keyed by the selected frame — each
;; browser gets its own look, its own ibuffer home window. Pruned when a
;; frame is deleted.
;;
;; Each value lives in a global cell of its own. A global write copies
;; the whole value into the shared world, so one alist of every frame's
;; values made each write copy all of them: window-log and
;; panes-histories are hundreds of KB, and a write of one small key cost
;; ~1.5 ms. Now a write copies its own value and, for a new key, the
;; small key index. Read and write through the calls below, never the
;; index.
(defvar '*frame-local-keys* '())   ; ((frame (key ...)) ...)

(define (frame-local--cell frame key)
  (string->symbol (string-append "frame-local:" (format "~a" frame)
                                 ":" (format "~a" key))))

;; the keys FRAME holds a value for
(define (frame-local-keys-in frame)
  (let ((fr (assoc frame *frame-local-keys*)))
    (if fr (cadr fr) '())))

(define (frame-local--index! frame keys)
  (let ((rest (filter (lambda (e) (not (equal? (car e) frame)))
                      *frame-local-keys*)))
    (set! *frame-local-keys*
      (if (null? keys) rest (cons (list frame keys) rest)))))

(define (frame-local-in frame key)
  (if (member key (frame-local-keys-in frame))
      (symbol-value (frame-local--cell frame key))
      #f))

;; every value FRAME holds, as ((key val) ...)
(define (frame-locals-in frame)
  (map (lambda (k) (list k (symbol-value (frame-local--cell frame k))))
       (frame-local-keys-in frame)))

;; FRAME holds no value for KEY any more
(define (frame-local-remove-in! frame key)
  (let ((keys (frame-local-keys-in frame)))
    (when (member key keys)
      (set-symbol-value! (frame-local--cell frame key) #f)
      (frame-local--index! frame
        (filter (lambda (k) (not (equal? k key))) keys)))))

(define (frame-local key)
  (frame-local-in (selected-frame) key))

;; set-frame-local! writes the SELECTED frame. This one names its frame, so
;; a fact that is true of every frame can be written into each one.
(define (set-frame-local-in! frame key val)
  (set-symbol-value! (frame-local--cell frame key) val)
  (let ((keys (frame-local-keys-in frame)))
    (unless (member key keys)
      (frame-local--index! frame (cons key keys)))))

(define (set-frame-local! key val)
  (set-frame-local-in! (selected-frame) key val))

(define (prune-frame-locals!)
  (let ((live (frame-list)))
    (for-each
      (lambda (e)
        (unless (member (car e) live)
          (for-each (lambda (k) (frame-local-remove-in! (car e) k)) (cadr e))))
      *frame-local-keys*)))

;;; --- the float -------------------------------------------------------------------
;;; A window floats while its buffer wears the float class. Two surfaces
;;; float: the card of a row preview (preview-show ... 'float) and the
;;; table of a prompt in the panel or the modal shape. The window stays
;;; in the tree, so every window command reaches it. The class takes its
;;; split out of the flow, and the window it covers keeps the frame. A
;;; frame shows at most one float. The class string is the stylesheet's
;;; ("popup popup-SIDE"); it is not a popup in the popper sense.

(define (float--class? buf)
  (let ((c (and (string? buf) (buffer-local-value 'window-class buf))))
    (and c (string-prefix? "popup" c) #t)))

;; the window that floats in this frame, or #f
(define (float-window)
  (let loop ((ws (window-list)))
    (cond ((null? ws) #f)
          ((float--class? (cadr (car ws))) (car (car ws)))
          (else (loop (cdr ws))))))

;; a window outside the panes: the float, or the sidebar (sidebar.scm)
(define (window-outside-panes? win)
  (and win
       (or (equal? win (float-window))
           (and (boundp 'sidebar-window?) (sidebar-window? win))
           (and (boundp 'sidebar-window) (equal? win (sidebar-window))))
       #t))

(define (float-buffer)
  (let ((w (float-window))) (and w (window-buffer w))))

(define (window-exists? id)
  (assoc id (window-list)))

;; a float that became the sole window (C-x 1 from inside it) is not a
;; float any more
(define (float-open?)
  (and (float-window) (pair? (cdr (window-list))) #t))

;; A buffer can ask for more window classes than the float gives it. The
;; extra words come after the side, so float-side-of still reads the side.
(define (float--extra-classes name)
  (let ((extra (buffer-local-value 'window-classes name)))
    (if (and (string? extra) (not (equal? extra "")))
        (string-append " " extra)
        "")))

;; A window floats because of its class, and for no other reason: the
;; pane is in the tree either way. So a change of shape is a change of
;; two locals. It runs no mode setup, which is what lets a prompt change
;; shape with its table still standing, filter and row intact. SIDE #f
;; stops the float.
(define (window-style-set! name prop val)
  ;; one CSS custom property in the style NAME's window wears; VAL #f
  ;; drops it. The popup size and the text scale share the local.
  (let* ((old (buffer-local-value 'window-style name))
         (kept (filter (lambda (d) (and (not (string=? d ""))
                                        (not (string-prefix? (string-append prop ":") d))))
                       (map string-trim (if (string? old) (string-split old ";") '()))))
         (all (if val (append kept (list (string-append prop ":" val))) kept)))
    (buffer-set-local! name 'window-style (if (null? all) #f (string-join all "; ")))))

(define (window-float-class! name side &optional size)
  (buffer-set-local! name 'window-class
    (and side (string-append "popup popup-" (symbol->string side)
                             (float--extra-classes name))))
  ;; the share is a number, and CSS cannot read a Scheme list —
  ;; hand it over as a custom property the stylesheet already reads
  (window-style-set! name "--popup-size"
    (and side size (string-append (number->string (* 100 size)) "%"))))

;; the side a floating buffer wears, from its class, or #f. The class can
;; carry more words after the side, so the side is the first word.
(define (float-side-of buf)
  (let ((c (and buf (buffer-local-value 'window-class buf))))
    (and c (string-prefix? "popup popup-" c)
         (let* ((rest (substring c (string-length "popup popup-") (string-length c)))
                (space (string-index rest " ")))
           (string->symbol (if space (substring rest 0 space) rest))))))

;; Show NAME as the float and answer its window. An open float takes
;; NAME in place; else the selected window splits, and the new window,
;; second in the tree, floats against SIDE. SELECT? selects the float;
;; otherwise the selection stays where it was. A display that is a look
;; (with-display-preview) covers the float's buffer, and the end of the
;; look puts it back. Any other display replaces it, and the replaced
;; buffer stops floating.
(define (float-show! name side size &optional select?)
  (let ((me (active-window))
        (w (float-window)))
    (window-float-class! name side size)
    (if w
        (let ((was (window-buffer w)))
          (window-show-buffer! w name)
          (when (and was (not (equal? was name)) (not *display-preview*)
                     (buffer-exists? was))
            (window-float-class! was #f)))
        ;; the float is a frame window outside the panes model: the raw
        ;; split, not split-window!, which adds a pane to the model
        (let ((before (map car (window-list)))
              (past (window-prev-buffers (active-window))))
          (builtin-split-window! (if (member side '(top bottom)) 'v 'h) (- 1 size))
          (set! w (find (lambda (x) (not (member x before))) (map car (window-list))))
          ;; the float starts with the past of the window it split from
          (set-window-prev-buffers! w past)
          (window-show-buffer! w name)
          ;; the split made this window: the end of a look deletes it
          (set-window-restore! w '(window #f #f))))
    (select-window! (if (or select? (not (window-exists? me))) w me))
    (window-state-changed!)
    w))

;; The float goes: its buffer stops floating and its window is deleted.
;; The last window of a frame is never deleted.
(define (float-close!)
  (let ((w (float-window)))
    (when w
      (let ((buf (window-buffer w)))
        (when buf (window-float-class! buf #f))
        (when (pair? (cdr (window-list))) (delete-window-id! w))))))

(domain! 'files)
(effects! '(read))

;;; --- a look is not a use ------------------------------------------------------
;;; The MRU ring records the buffers the reader USED. A preview is not a
;;; use: the reader moves down a listing and every row shows for as long
;;; as the point rests on it. The buffer table sorts its rows by the ring,
;;; so a preview that bumped the ring rewrote the list under the point.
;;;
;;; While this flag stands, a display sets the window's buffer through
;;; window-preview-buffer!, which changes the window and leaves the ring
;;; alone. with-display-preview binds it, so every preview of a row goes
;;; this way.

(define *display-preview* #f)

;; show NAME in WIN: the ring records it, unless this is a look
;;; One buffer, one window. A display of NAME in WIN takes NAME away from
;;; every other window of the frame, and each of those reveals what it showed
;;; before — the same move buffer-previous-pane and buffer-next-pane make, done for you.
;;; A preview is a look, not a place, so it never evicts.
(define (window-eviction-buffer win name)
  (let ((action (window-fill-decide
                  (window-fill-snapshot win name 'restore #f 'others #f)
                  (window-fill-buffers))))
    (and (equal? (car action) 'show) (cadr action))))

;; the only buffer in the editor cannot be in two places and nowhere: when
;; there is nothing else to reveal the other window keeps it.
(define (window-release-duplicates! win name)
  (for-each
   (lambda (w)
     (let* ((other (car w))
            (filler (and (not (equal? other win))
                         (window-eviction-buffer other name))))
       (when filler
         (set-window-prev-buffers!
          other
          (filter (lambda (b) (not (equal? b name)))
                  (window-prev-buffers other)))
         (window-set-buffer! other filler))))
   (filter (lambda (w) (equal? (cadr w) name)) (window-list))))

(define (window-show-buffer! win name)
  (if *display-preview*
      (window-preview-buffer! name win)
      (begin (window-set-buffer! win name)
             (window-release-duplicates! win name))))

(define (with-display-preview thunk)
  (let ((was *display-preview*))
    (set! *display-preview* #t)
    (let ((r (thunk)))
      (set! *display-preview* was)
      r)))

;;; --- the frame return stack ----------------------------------------------------
;;; An arrangement that a mode or a prompt puts over the frame and takes
;;; away again is one entry: (TOKEN REASON LAYOUT GROUP), the window
;;; model of the frame's group and the group. arrangement-push! answers the
;;; token. arrangement-pop! draws that model back, focus and layout with it,
;;; and stands in that group again; arrangement-drop! keeps what is on
;;; screen. Either one also ends the entries pushed after it.

(define (arrangements) (or (frame-local 'arrangements) '()))

(define (arrangement-push! reason)
  (let ((token (+ 1 (or (frame-local 'arrangement-last) 0))))
    (set-frame-local! 'arrangement-last token)
    (set-frame-local! 'arrangements
      (cons (list token reason (panes--ensure-layout!) (frame-group))
            (arrangements)))
    token))

;; the token of the newest entry pushed for REASON, or #f
(define (arrangement-for reason)
  (let ((hits (filter (lambda (e) (equal? (cadr e) reason)) (arrangements))))
    (and (pair? hits) (car (car hits)))))

(define (arrangement--take! token)
  (let loop ((s (arrangements)))
    (cond ((null? s) #f)
          ((equal? (car (car s)) token)
           (set-frame-local! 'arrangements (cdr s))
           (car s))
          (else (loop (cdr s))))))

(define (arrangement-drop! token) (and token (arrangement--take! token) #t))

;; LOOK? is kept for the callers: a pop is always a look, nothing is recorded
(define (arrangement-pop! token &optional look?)
  (let ((e (and token (arrangement--take! token))))
    (when e
      ;; a frame derives its group from what it shows: standing where you
      ;; stood is part of giving the frame back
      (unless (equal? (frame-group) (nth 3 e))
        (set-frame-local! 'current-group (nth 3 e))
        (frame-group-label-refresh!))
      (when (nth 2 e) (panes-look! (panes-validate (nth 2 e) buffer-known?) (nth 3 e)))
      (window-state-changed!))
    (and e #t)))

(domain! 'windows)
(effects! '(write))

;;; --- transient frames -------------------------------------------------------
;;; A transient frame mode borrows the frame and gives it back. It records
;;; the arrangement it found on the way in, and leaving puts that
;;; arrangement back EXACTLY: the same panes, the same buffers in them,
;;; and the group the frame stood in.
;;;
;;; This is not window history and it is not quit-restore. Those answer
;;; "what did this one window show before", one window at a time, and a
;;; mode that split, covered or retiled the frame cannot be undone one
;;; window at a time — the window it was invoked in came back holding
;;; whatever the history had, and the pane beside it was simply lost.
;;;
;;; A mode enters by NAME, so two can stand at once without reading each
;;; other's record. Entering twice does not re-record: what a mode gives
;;; back is the arrangement from before it took the frame, never one it
;;; made itself. A mode that stopped standing by some other road — its
;;; buffer was replaced, a layout was applied — abandons its record
;;; instead of restoring a tree of windows that no longer exist.

;; A record is an entry on the frame return stack, pushed for NAME.
(define (transient-frame-standing? name) (and (arrangement-for name) #t))

(define (transient-frame-enter! name)
  (and (not (transient-frame-standing? name)) (arrangement-push! name) #t))

(define (transient-frame-abandon! name)
  (arrangement-drop! (arrangement-for name))
  #f)

;; the mode is standing only while the buffer it took the frame for is on
;; screen. Arriving with a stale record re-arms: the arrangement to give
;; back is the one in front of you now.
(define (transient-frame-rearm! name buf)
  (when (and (transient-frame-standing? name)
             (not (and (string? buf) (buffer-known? buf) (window-showing buf))))
    (transient-frame-abandon! name))
  (transient-frame-enter! name))

(define (transient-frame-exit! name) (arrangement-pop! (arrangement-for name)))

(public! 'transient-frame-enter!
  "(transient-frame-enter! NAME) — record the frame's arrangement so NAME can give it back; #f when NAME already stands")
(public! 'transient-frame-exit!
  "(transient-frame-exit! NAME) — put back exactly the arrangement and group NAME found; #f when NAME never entered")
(public! 'transient-frame-standing?
  "(transient-frame-standing? NAME) — #t while NAME holds an arrangement to give back")
(public! 'transient-frame-rearm!
  "(transient-frame-rearm! NAME BUF) — enter, re-recording when NAME's record is stale because BUF is not on screen")
(public! 'transient-frame-abandon!
  "(transient-frame-abandon! NAME) — drop NAME's record without restoring anything")

;;; --- window records ------------------------------------------------------------
;;; What Scheme keeps about one window: a plist keyed by the window id, in
;;; its frame's frame-local window-records. A layout restore keeps a
;;; window's id, so a record follows its window through one. A write drops
;;; the records of windows the frame no longer has.
;;;   owner    the window that asked for this one (a display, a look)
;;;   history  the buffers it showed before, most recent first
;;;   restore  what quit-window undoes (Emacs quit-restore), as
;;;            (KIND COVERED POINT SHOWN UNDER). It holds while the window
;;;            shows SHOWN. KIND window: a display made the window; other:
;;;            the display covered COVERED; preview: a look covers COVERED,
;;;            and UNDER is the record the look covers.
;;; The doors below keep them: window-set-buffer!, window-switch-buffer!
;;; and window-preview-buffer! show a buffer through the raw primitives and
;;; write the record; a kill gives each window its own past first.

(domain! 'windows)
(effects! '(read))
(define (window--records frame)
  (or (and frame (frame-local-in frame 'window-records)) '()))

(define (window-record win key)
  "(window-record WIN KEY) -> the value of KEY in WIN's record, or #f"
  (let ((e (and win (assoc win (window--records (frame-of-window win))))))
    (and e (plist-get (cadr e) key))))

(define (window-owner win)
  "(window-owner WIN) -> the window that asked for WIN (a preview's or a display's owner), or #f"
  (let ((owner (window-record win 'owner)))
    (and owner (equal? (frame-of-window owner) (frame-of-window win)) owner)))

;; the buffer WIN shows, in any frame
(define (window--buffer-of win)
  (let ((row (assoc win (window-list-all)))) (and row (cadr row))))

(define (window--without x lst) (remove (lambda (y) (equal? x y)) lst))

(define (window--uniq lst)
  (let loop ((l lst) (acc '()))
    (cond ((null? l) (reverse acc))
          ((member (car l) acc) (loop (cdr l) acc))
          (else (loop (cdr l) (cons (car l) acc))))))

;; histories a restart handed back (persist-global! below), by window id:
;; a window reads its own until its record has one
(defvar 'window--saved-histories '())

(define (window--history win)
  (let ((h (window-record win 'history)))
    (if (list? h)
        h
        (let ((e (assoc win window--saved-histories))) (if e (cadr e) '())))))

;; the restore record while it holds: WIN still shows what it put there
(define (window--restore-record win)
  (let ((r (window-record win 'restore)))
    (and (pair? r) (equal? (list-ref r 3) (window--buffer-of win)) r)))

(define (window-prev-buffers &optional win)
  "(window-prev-buffers [WIN]) -> the buffers WIN showed before, most recent first; live, not internal"
  (filter (lambda (b) (and (string? b) (buffer-known? b) (not (string-prefix? " " b))))
          (window--history (or win (active-window)))))
(public! 'window-prev-buffers
  "(window-prev-buffers [WIN]) — the buffers WIN showed before, most recent first; live, not internal")

(define (window-restore win)
  "(window-restore WIN) -> (KIND BUFFER POINT) while WIN still shows what a display or a look put there, else #f. KIND window: the display made WIN; other: it covered BUFFER; preview: a look covers BUFFER"
  (let ((r (window--restore-record win)))
    (and r (list (car r) (cadr r) (caddr r)))))

(effects! '(write))
(define (window-record-set! win key val &rest more)
  "(window-record-set! WIN KEY VAL [KEY VAL ...]) -> #t: each KEY of WIN's record is its VAL; #f when WIN is no window"
  (let ((frame (and win (frame-of-window win))))
    (and frame
         (let* ((ids (map car (filter (lambda (r) (equal? (caddr r) frame)) (window-list-all))))
                (all (window--records frame))
                (e (assoc win all))
                (rest (filter (lambda (e) (and (member (car e) ids) (not (equal? (car e) win)))) all)))
           (set-frame-local-in! frame 'window-records
             (cons (list win (let loop ((p (if e (cadr e) '())) (kv (cons key (cons val more))))
                               (if (null? kv) p (loop (plist-put p (car kv) (cadr kv)) (cddr kv)))))
                   rest))
           #t))))

(define (set-window-owner! win owner)
  "(set-window-owner! WIN OWNER) -> #t: record the window OWNER as the one that asked for WIN; #f clears it"
  (window-record-set! win 'owner (and (integer? owner) owner)))

;; the header line counts the buffers a window holds: the one it shows and
;; the ones under it. The renderer reads the number; Scheme sets it.
(define (window--history-set! win history &rest more)
  (let* ((shown (window--buffer-of win))
         (history (take (window--without shown (window--uniq (filter string? history))) 500)))
    (set! window--saved-histories (alist-delete window--saved-histories win))
    (apply window-record-set! (cons win (cons 'history (cons history more))))
    (window--set-stack! win (+ 1 (length history)))))

(define (set-window-prev-buffers! win prev)
  "(set-window-prev-buffers! WIN PREV) -> #t: WIN's previous buffers are PREV, most recent first; #f when WIN is no window"
  (and (list? prev) (window--buffer-of win) (window--history-set! win prev)))

(define (set-window-restore! win rec)
  "(set-window-restore! WIN RECORD) -> #t: WIN's restore record is RECORD, (KIND BUFFER POINT) as window-restore answers, or #f to clear it"
  (cond ((not rec) (window-record-set! win 'restore #f))
        ((and (pair? rec) (member (car rec) '(window other preview)))
         (window-record-set! win 'restore
           (list (car rec)
                 (and (string? (cadr rec)) (cadr rec))
                 (and (integer? (caddr rec)) (caddr rec))
                 (window--buffer-of win)
                 #f)))
        (else #f)))

;; what a visit reads before the window changes
(define (window--before win)
  (list (window--buffer-of win) (window--restore-record win) (window--history win)))

;; a visit of BUF in WIN: what it showed leads its history (what a look
;; covered, during a look), and the record goes unless BUF is what it
;; already showed
(define (window--visited! win before buf)
  (let* ((shown (car before)) (rec (cadr before)) (history (caddr before))
         (previous (if (and rec (equal? (car rec) 'preview)) (cadr rec) shown))
         (history (if (equal? previous buf)
                      (window--without buf history)
                      (cons previous (window--without previous (window--without buf history)))))
         (keep (and (equal? buf shown) (equal? previous shown))))
    (window--history-set! win history 'restore (and keep (window-record win 'restore)))))

(define (select-window! win &rest more)
  "(select-window! WIN) -> #t: WIN and its frame become active; outside a draw the panes model takes the focus first (panes--focus-follows!)"
  (when (and (boundp 'panes--door?) (panes--door?)) (panes--focus-follows! win))
  (apply raw-select-window! (cons win more)))

;; #t: a show is a use and goes to the top of the buffer list (C-x b).
;; A display that is no use, a list's detail page as you move over its
;; rows, sets it to #f around the show, as Emacs display-buffer does
(define *window-show-records* #t)

(define (window-set-buffer! win buf)
  "(window-set-buffer! WIN BUF) -> #t: WIN shows BUF without being selected; WIN's history records it, and the buffer list too unless *window-show-records* is #f"
  ;; a buffer on screen is no context-only buffer: promote it first, else
  ;; the panes door skips it (fill-candidate?) and the model never learns
  ;; of the show, so the next draw hides BUF behind WIN's own buffer.
  ;; outside a draw the panes model places BUF first: a buffer of another
  ;; mode goes to its own window, and the show lands there, not on WIN
  (when (and (string? buf) (buffer-known? buf) (boundp 'buffer-promote!))
    (buffer-promote! buf))
  (let ((in-sidebar (and (boundp 'sidebar-window?) (sidebar-window? win))))
    (cond
      ;; Only sidebar buffers can occupy the sidebar. Redirect ordinary buffers
      ;; to a pane, or refuse when no pane exists.
      ((and in-sidebar (boundp 'sidebar-buffer?) (not (sidebar-buffer? buf)))
       (let ((target (and (boundp 'sidebar--target-pane) (sidebar--target-pane))))
         (if (and target (not (equal? target win))
                  (not (and (boundp 'sidebar-window?) (sidebar-window? target))))
             (window-set-buffer! target buf)
             #f)))
      ;; A sidebar buffer targeted at the sidebar outside sidebar--placing!
      ;; goes through sidebar-show! so sidebar keys and memory stay in sync.
      ((and in-sidebar (not (and (boundp '*sidebar-placing*) *sidebar-placing*)))
       (and (boundp 'sidebar-show!) (sidebar-show! buf) #t))
      (else
       (let* ((win (or (and (not in-sidebar)
                            (boundp 'panes--door?) (panes--door?)
                            (panes--show-follows! win buf))
                       win))
              (before (window--before win))
              (ok (raw-window-set-buffer! win buf (if *window-show-records* #t 'quiet))))
         (when ok (window--visited! win before buf))
         ok)))))

(define (window-switch-buffer! buf)
  "(window-switch-buffer! BUF) -> BUF: raw switch of the selected window that restores a dormant BUF inline"
  (if (buffer-context?)
      (raw-window-switch-buffer! buf)
      (let ((win (active-window)))
        (if (and (boundp 'sidebar-window?) (sidebar-window? win)
                 (boundp 'sidebar-buffer?) (not (sidebar-buffer? buf)))
            (let ((target (and (boundp 'sidebar--target-pane) (sidebar--target-pane))))
              (if (and target (not (equal? target win))
                       (not (and (boundp 'sidebar-window?) (sidebar-window? target))))
                  (begin (select-window! target)
                         (window-switch-buffer! buf))
                  #f))
            (let* ((before (window--before win))
                   (r (raw-window-switch-buffer! buf)))
              (window--visited! win before buf)
              r)))))

;; a look: BUF shows in WIN with no history and no MRU bump, and the record
;; says what it covers, so the end of the look puts that back
(define (window-preview-buffer! buf &optional win)
  "(window-preview-buffer! BUF [WIN]) -> #t: show BUF in WIN (default: the selected window) without MRU or history changes"
  (let* ((win (or win (active-window)))
         (blocked (and (boundp 'sidebar-window?) (sidebar-window? win)
                       (boundp 'sidebar-buffer?) (not (sidebar-buffer? buf))))
         (shown (and (not blocked) (window--buffer-of win)))
         (raw (and shown (window-record win 'restore)))
         (rec (and shown (window--restore-record win)))
         (point (and shown (window-point win)))
         (ok (and shown (buffer-known? buf) (raw-window-set-buffer! win buf #f))))
    (when ok
      (window-record-set! win 'restore
        (cond ((and rec (equal? (car rec) 'preview) (equal? (cadr rec) buf)) (list-ref rec 4))
              ((and rec (equal? (car rec) 'preview))
               (list 'preview (cadr rec) (caddr rec) buf (list-ref rec 4)))
              ((equal? buf shown) raw)
              (else (list 'preview shown point buf rec)))))
    (and ok #t)))

;; a buffer that dies: each window that shows it goes back to its own
;; past, what a display covered first, when that buffer lives and no other
;; window of the frame shows it. Runs before the core kill, after the
;; model's repair; answers the thunk for after it, which writes every
;; record the death touched. A float that shows it closes in the core.
(define (window-records-release! name)
  (let* ((rows (window-list-all))
         (class (buffer-local-value 'window-class name))
         (float? (and (string? class) (string-prefix? "popup" class)))
         (victims
           (filter (lambda (r)
                     (and (equal? (cadr r) name)
                          (not (and float?
                                    (find (lambda (o) (and (equal? (caddr o) (caddr r))
                                                           (not (equal? (cadr o) name))))
                                          rows)))))
                   rows))
         (backs
           (map (lambda (r)
                  (let* ((win (car r))
                         (rec (window--restore-record win))
                         (history (window--without name (window--history win)))
                         (covered (and rec (cadr rec))))
                    (list win
                          (if (string? covered)
                              (window--without name (cons covered (window--without covered history)))
                              history))))
                victims)))
    (for-each
      (lambda (wb)
        (let* ((win (car wb)) (back (cadr wb))
               (frame (frame-of-window win))
               (shown (map cadr (filter (lambda (o) (and (equal? (caddr o) frame)
                                                         (not (equal? (cadr o) name))))
                                        rows)))
               (side? (and (boundp 'sidebar-window?) (sidebar-window? win frame)))
               (own (find (lambda (b)
                            (and (not (member b shown))
                                 (buffer-exists? b)
                                 (or (not side?)
                                     (and (boundp 'sidebar-buffer?) (sidebar-buffer? b)))))
                          back)))
          (when own (raw-window-set-buffer! win own #f))))
      backs)
    (lambda ()
      (for-each
        (lambda (r)
          (let ((wb (assoc (car r) backs)))
            (cond (wb (when (window--buffer-of (car wb))
                        (window--history-set! (car wb) (cadr wb) 'restore #f)))
                  ((member name (window--history (car r)))
                   (window--history-set! (car r) (window--without name (window--history (car r))))))))
        (window-list-all)))))

;; a renamed buffer keeps its place in every history and record
(define (window-records-renamed! old new)
  (for-each
    (lambda (r)
      (let* ((win (car r))
             (history (window--history win))
             (raw (window-record win 'restore))
             (swap (lambda (b) (if (equal? b old) new b))))
        (when (or (member old history) (pair? raw))
          (window--history-set! win (map swap history)
            'restore (and (pair? raw)
                          (list (car raw) (swap (cadr raw)) (caddr raw) (swap (list-ref raw 3))
                                (let ((u (list-ref raw 4)))
                                  (and (pair? u) (list (car u) (swap (cadr u)) (caddr u)
                                                       (swap (list-ref u 3)) (list-ref u 4))))))))))
    (window-list-all)))
(add-hook! 'buffer-renamed-hook 'window-records-renamed!)

;; histories outlive a restart, keyed by window id: a restored window has
;; its id back (the desktop's 10-tuple)
(persist-global! 'window-histories
  (lambda ()
    (append
      (apply append
        (map (lambda (fr)
               (map (lambda (e) (list (car e) (or (plist-get (cadr e) 'history) '())))
                    (window--records fr)))
             (window--uniq (map caddr (window-list-all)))))
      window--saved-histories))
  (lambda (v) (set! window--saved-histories (if (list? v) v '()))))

(domain! 'files)
(effects! '(read))

;;; --- the preview verb ----------------------------------------------------------
;;; A look shows a buffer for a while without keeping it. It never bumps
;;; the MRU and never moves focus. A frame
;;; holds one look: (BUF WHERE FROM SHOWN DATA TREE). WHERE says where:
;;;   here   the window FROM itself; its leaf records what the look covers
;;;   other  a window FROM owns: the one it owns already, else a display
;;;   float  the card, the one float (see the float section)
;;;   frame  the whole frame: BUF is a procedure that draws the look, and
;;;          TREE is the return-stack token of the arrangement it covers
;;; DATA is the caller's own note. (preview-end KEEP) ends the look: KEEP
;;; #t keeps what is shown (RET twice keeps), #f puts back what was there.

(define (preview-slot) (frame-local 'preview))
(define (preview-buffer) (let ((s (preview-slot))) (and s (car s))))

(define (preview--owned-window owner)
  (let loop ((rows (window-list)))
    (cond ((null? rows) #f)
          ((equal? (window-owner (car (car rows))) owner) (car (car rows)))
          (else (loop (cdr rows))))))

;; show BUF in the look slot; answers the window that shows it
(define (preview-show buf where &optional win data)
  (let* ((me (active-window))
         (from (or win me))
         (slot (preview-slot))
         (same? (and slot (equal? (nth 1 slot) where) (equal? (nth 2 slot) from)))
         (borrowed #f))
    ;; one look per frame: a look from elsewhere ends the last one first
    (when (and slot (not same?)) (preview-end #f))
    (let* ((tree (if same? (nth 5 slot) (and (equal? where 'frame) (arrangement-push! 'preview))))
           (shown
             (cond
               ((equal? where 'here)
                (let ((target (if (and (boundp 'sidebar-window?) (sidebar-window? from)
                                       (boundp 'sidebar-buffer?) (not (sidebar-buffer? buf))
                                       (boundp 'sidebar--target-pane))
                                  (sidebar--target-pane)
                                  from)))
                  (when (and target (window-preview-buffer! buf target)) target)))
               ((equal? where 'other)
                ;; the last look's window is this one's only while it still
                ;; shows that look: once its own buffer came back, the claim
                ;; is spent and the display chain chooses again
                (let* ((owned (preview--owned-window from))
                       (rec (and owned (window-restore owned)))
                       (own (and rec owned))
                       (there (window-showing-other buf from))
                       (w (or own (with-display-preview
                                    (lambda ()
                                      (display-buffer buf '(category preview)))))))
                  ;; the next look takes over the last one's record
                  (when own
                    (window-preview-buffer! buf own)
                    (when rec (set-window-restore! own rec)))
                  ;; a window that showed BUF already is not the look's
                  (if (and w (not own) (equal? w there))
                      (set! borrowed #t)
                      (when w (set-window-owner! w from)))
                  w))
               ;; the side away from the source decides, every time: reusing
               ;; the open float's side left the card at the far edge of a
               ;; wide frame. The card is placed by the PreviewCard hook; the
               ;; side only names the tree slot the float hangs from.
               ((equal? where 'float)
                (float-show! buf (preview-side-away-from from)
                             (plist-get *display-buffer-defaults* 'size)))
               (else (buf) (active-window)))))
      ;; a frame look draws the focus with the frame
      (unless (or (equal? where 'frame) (not (window-exists? me)) (equal? (active-window) me))
        (select-window! me))
      (set-frame-local! 'preview (list buf where from (and (not borrowed) shown) data tree))
      shown)))

;; end the look; KEEP #t keeps what it shows. Answers the slot it ended.
(define (preview-end keep)
  (let ((slot (preview-slot)))
    (set-frame-local! 'preview #f)
    (when slot
      (let ((buf (nth 0 slot)) (where (nth 1 slot)) (w (nth 3 slot)))
        (cond
          ((equal? where 'frame)
           (if keep
               (arrangement-drop! (nth 5 slot))
               (arrangement-pop! (nth 5 slot) #t)))
          ;; the card goes, or gives back the float it covered
          ((equal? where 'float)
           (let ((fw (float-window)))
             (unless (or keep (not fw) (not (equal? (window-buffer fw) buf)))
               (begin (or (window-preview-end! fw) (float-close!))))))
          ((not (and w (window-exists? w) (equal? (window-buffer w) buf))) #f)
          ((equal? where 'here)
           (if keep (window-set-buffer! w buf) (window-preview-end! w)))
          (keep (set-window-owner! w #f) (set-window-restore! w #f))
          (else (set-window-owner! w #f) (window-quit-restore! w)))))
    slot))

(domain! 'files)
(effects! '(read))

;;; --- display-buffer (Emacs window.el) -----------------------------------------
;;; display-buffer shows NAME somewhere and returns the window. It selects
;;; nothing. pop-to-buffer shows and selects. switch-to-buffer! shows in
;;; the selected window. The window model places a buffer (panes-display!,
;;; panes-mode.scm). Only a rule whose action places a buffer itself, off
;;; the panes, runs its actions: the float and the dock ('shaped), the
;;; selected window ('same-window), a popup (popper.scm). Those actions are
;;; *display-buffer-outside-layout*.
;;;
;;; ALIST is a plist the caller passes. 'category names the kind of display,
;;; and a rule (category KIND) matches it.

;; an action is the keyed hook (display-action NAME)
(define (define-display-action! name fn) (add-hook! (list 'display-action name) fn))

(define (display-action-fn name)
  (let ((fs (hook-functions (list 'display-action name))))
    (and (pair? fs) (car fs))))

;;; The modeline names the chosen layout as Markdown: `*layout*:NAME`. The label
;;; is bold and the target reads plainly beside it, with no segment gap between
;;; the two spans. The text is compared before it is set, so the change hook
;;; that calls this on every window move does no work on an unchanged frame.
(define (layout-modeline-text)
  ;; the layout's name, and +N when N panes are hidden
  (let* ((target (panes-current-layout))
         (l (and (boundp 'panes-layout) (panes-layout)))
         (n (if (and l (boundp 'panes-hidden)) (length (panes-hidden l)) 0)))
    (string-append ":" (cond ((not target) "free")
                             ((symbol? target) (symbol->string target))
                             (else target))
                   (if (> n 0) (string-append " +" (number->string n)) ""))))

(define (layout-modeline-shown)
  (let ((entry (assq 'layout-value *global-mode-string*)))
    (and entry (pair? (cadr entry)) (cadr (cadr entry)))))

(define (layout-modeline!)
  (let ((text (layout-modeline-text)))
    (unless (equal? text (layout-modeline-shown))
      (global-mode-string-set! 'layout-label '("ml-segment ml-strong" "layout"))
      (global-mode-string-set! 'layout-value (list "ml-segment ml-tight" text))))
  (global-mode-string-remove! 'layout-ring))

;; A buffer that makes its window a work window. popper.scm answers #f
;; for a popup: a popup window is ordinary, but the layout does not tile
;; it and a display of another buffer does not take it.
(define window-work-buffer? (lambda (buf) #t))

(define (layout-visible-window? row)
  (and (not (float--class? (cadr row)))
       (not (window-outside-panes? (car row)))
       (window-work-buffer? (cadr row))
       (not (window-dock? (car row) (cadr row)))))

;; the modeline names the layout of the group in front of you
(add-hook! 'window-state-change-hook 'layout-modeline!)

;; the actions of NAME's rule, in order; () when no rule names one
(define (display--rule-actions name &optional alist)
  (let ((rule (cadr (display-rule-for name (display--alist-with-category name (or alist '()))))))
    (cond ((null? rule) '())
          ((pair? rule) rule)
          (else (list rule)))))

;;; what a display did to a window, for quit-window: (WIN KIND PREV).
;;; KIND 'window: the display made the window, and quit deletes it.
;;; KIND 'other: the display took a window that showed PREV, and quit
;;; puts PREV back.
;;; The record lives on the window's leaf (Emacs quit-restore) and the
;;; core drops it when the window shows another buffer: (window-restore
;;; WIN) answers (KIND BUF POINT). KIND 'window: the display made the
;;; window, and quit deletes it. KIND 'other: the display took a window
;;; that showed BUF, and quit puts BUF back. KIND 'preview: a look
;;; covers BUF, and the end of the look puts BUF back.
(define (window-display! thunk)
  (let* ((before (map (lambda (row) (list (car row) (cadr row) (window-point (car row))))
                      (window-list)))
         (win (thunk))
         (previous (and win (assoc win before))))
    (when (and win (window-exists? win))
      (cond ((not previous) (set-window-restore! win '(window #f #f)))
            ;; a look records itself
            ((equal? (car (or (window-restore win) '(#f))) 'preview) #t)
            ((not (equal? (cadr previous) (window-buffer win)))
             (set-window-restore! win (list 'other (cadr previous) (caddr previous))))))
    win))

;; end the look in WIN: the buffer it covers comes back. #t when it did.
(define (window-preview-end! win)
  (let ((rec (and win (window-exists? win) (window-restore win))))
    (and rec (equal? (car rec) 'preview) (buffer-known? (cadr rec))
         (window-preview-buffer! (cadr rec) win))))

;; undo what a display did to WIN: delete it, or put back what it
;; showed. #t when something was undone. The last window is never deleted.
(define (window-quit-restore! win)
  (let ((rec (and (window-exists? win) (window-restore win))))
    (cond ((not rec) #f)
          ((equal? (car rec) 'preview) (window-preview-end! win))
          (else
            (set-window-restore! win #f)
            ;; undo the display only: the window it made goes, the buffer it
            ;; covered comes back. Nothing fills from the past or the pool.
            (window-fill-apply! win
              (window-fill-decide
                (window-fill-snapshot win #f 'restore rec 'previous '() 'refill #f
                  'others (and (equal? (car rec) 'window)
                               (other-window-id win)
                               #t))
                (window-fill-buffers)))))))

;;; geometry, from the selected window's measure and the fractional rects

;; the work windows: not the float, not a dock
(define (display--work-windows)
  (let ((float (float-window)))
    (filter (lambda (w) (and (not (equal? w float))
                             (not (window-outside-panes? w))
                             (window-work-buffer? (window-buffer w))
                             (not (window-dock? w (window-buffer w)))))
            (map car (window-list)))))

;; show NAME in window WIN, selecting nothing. A buffer the user can see
;; is a buffer the user can switch to; a floating buffer shown anywhere
;; but the float stops floating.
(define (display-buffer-in-window! win name)
  (when (and (not *display-preview*) (boundp 'buffer-promote!)) (buffer-promote! name))
  ;; A dormant buffer wakes when a window asks for it, and the wake
  ;; queues its runtime rather than building it. switch-to-buffer-here!
  ;; has always made the buffer whole on this path; this one did not, so
  ;; a display could put a buffer on screen with its text and no mode.
  ;; Same rule in both doors: whole, then shown.
  (let ((restoring (not (buffer-exists? name))))
    (let ((float (float-window)))
      (window-show-buffer! win name)
      ;; the window's own wake ran the setup inline (Editor.wake on a
      ;; lane); run it here only when it is still owed
      (when (and restoring (runtime-owed? name)) (restore-buffer-runtime! name))
      (when (and (float--class? name) (not (equal? win float)))
        (window-float-class! name #f))))
  (window-state-changed!)
  win)

;; Where a shaped surface goes: the dock when it is a minibuffer, the
;; float when it is a panel or a modal. A buffer says which with its own
;; 'window-shape, so the rule needs no argument. The float takes the
;; focus: the table is where the reader works.
(define-display-action! 'shaped
  (lambda (name alist)
    (let ((shape (or (buffer-local-value 'window-shape name) minibuffer-default-shape))
          (docked (window-docked name)))
      (cond ((not (equal? shape "minibuffer"))
             (float-show! name (or (float-side-of name) (display-param name 'side))
                          (display-param name 'size) #t))
            ((and docked (window-exists? docked)) (select-window! docked) docked)
            (else (window-dock! name (display-param name 'size)))))))

(define-display-action! 'same-window
  (lambda (name alist)
    (switch-to-buffer-here! name)
    (active-window)))

(define-display-action! 'same (display-action-fn 'same-window))

;; A window prefers the mode of its work buffer. Temporary covers keep the
;; preference of the nearest work buffer in its own history. This uses the
;; history already carried through tiling and desktop restore.
(define (window-mode win)
  (let ((buf (window-buffer win)))
    (and (string? buf) (buffer-local-value 'mode-name buf))))

;; Help is a cover by default; other surfaces may opt in with a buffer local.
(define (window-preference-cover? buf)
  (or (buffer-local-value 'window-preference-cover buf)
      (buffer-derived-mode? buf "help-mode")))

(define (window-preferred-mode win)
  (or (window-mode-preference win)
      (let loop ((buffers (cons (window-buffer win) (window-prev-buffers win))))
        (cond ((null? buffers) (window-mode win))
              ((and (buffer-known? (car buffers))
                    (not (window-preference-cover? (car buffers))))
               (buffer-local-value 'mode-name (car buffers)))
              (else (loop (cdr buffers)))))))

(define (window-prefers-buffer? win buf)
  (let ((mode (window-preferred-mode win)))
    (and (string? mode) (buffer-derived-mode? buf mode))))

;; The selected window comes first, so a command that opens one thing still
;; opens it where you are: you are already in the window of its mode.
(define (window-showing-mode mode &optional except)
  (and (string? mode)
       (let ((me (active-window))
             (work (display--work-windows)))
         (define (fits? w)
           (and (not (equal? w except))
                (or (derived-mode? (window-preferred-mode w) mode)
                    (derived-mode? (window-mode w) mode))))
         (if (and (member me work) (fits? me))
             me
             (let loop ((ws work))
               (cond ((null? ws) #f)
                     ((fits? (car ws)) (car ws))
                     (else (loop (cdr ws)))))))))

;; What the user sees, the last visited first. An agent reads "this" here.
(define (get-visible-buffers)
  (let loop ((ws (window-list)) (seen '()))
    (if (null? ws)
        (map cadr (sort (map (lambda (b) (list (- (or (buffer-last-seen b) 0)) b))
                             seen)))
        (let ((b (cadr (car ws))))
          (loop (cdr ws) (if (member b seen) seen (cons b seen)))))))

;; The window a display for the user goes to, never the active one. While
;; the frame shows fewer panes than its target layout holds, the layout
;; gains a pane with the most recent buffer not on screen, and that pane
;; answers. Otherwise the window whose buffer the user saw longest ago.
(define (get-other-window)
  ;; Pick an existing work pane other than ME (never the sidebar, float,
  ;; dock, or an agent's own chat). Prefer an empty pane, else the pane
  ;; seen longest ago. Never add a new column.
  (let* ((me (active-window))
         (chat (and (boundp 'llm-tool-buffer) (llm-tool-buffer)))
         (others (filter (lambda (r)
                           (not (or (equal? (car r) me)
                                    (window-outside-panes? (car r))
                                    (window-dock? (car r) (cadr r))
                                    (and chat (equal? (cadr r) chat)))))
                         (window-list)))
         (empty (find (lambda (r) (string-prefix? " *pane*" (cadr r))) others)))
    (define (seen r) (or (buffer-last-seen (cadr r)) 0))
    (cond (empty (car empty))
          ((pair? others)
           (let loop ((rs (cdr others)) (best (car others)))
             (cond ((null? rs) (car best))
                   ((< (seen (car rs)) (seen best)) (loop (cdr rs) (car rs)))
                   (else (loop (cdr rs) best)))))
          ((and me
                (not (window-outside-panes? me))
                (not (window-dock? me (window-buffer me)))
                (not (and chat (equal? (window-buffer me) chat))))
           me)
          (else #f))))

;; show NAME where the chain says, selecting nothing; the window, or #f
(define (display-buffer-run-actions name alist actions)
  (if (null? actions)
      #f
      (let* ((fn (display-action-fn (car actions)))
             (win (and fn (fn name alist))))
        (or win (display-buffer-run-actions name alist (cdr actions))))))

;; the actions that place a buffer themselves, off the panes. A package
;; adds its own (popper.scm).
(define *display-buffer-outside-layout* '(shaped same same-window))

;; An agent never puts its work in the user's window by accident. It works
;; on a file buffer, or on a buffer it made, by name. When the user asks to
;; see a buffer, the agent shows it with display-buffer-other-window!,
;; which marks the display 'requested, whoever made the buffer. Any other display of
;; such a buffer gets #f, so the agent can tell nothing was shown.
(define (display-buffer-agent-refuses? name alist)
  (and (agent-edit-author? (current-edit-author))
       (not (plist-get alist 'requested))
       #t))

(define (display-buffer-agent-refusal name)
  ;; Agent editing is silent: never interrupt the user's echo area or windows.
  #f)

(define (display-buffer name &optional alist)
  (if (display-buffer-agent-refuses? name (or alist '()))
      (begin (display-buffer-agent-refusal name) #f)
      (let* ((a (or alist '()))
             (actions (display--rule-actions name a)))
        (if (and (pair? actions) (member (car actions) *display-buffer-outside-layout*))
            (window-display! (lambda () (display-buffer-run-actions name a actions)))
            (panes-display! name)))))

;; show NAME and select its window (Emacs pop-to-buffer)
(define (pop-to-buffer name &optional alist)
  (let ((win (display-buffer name alist)))
    (when (and win (window-exists? win) (not (equal? win (active-window))))
      (select-window! win))
    win))

;; show NAME in a window other than the selected one, point staying put —
;; the display-buffer contract behind Emacs previews (occur/grep/consult):
;; windows are never remembered, they are chosen HERE, at display time.
;; window-set-buffer! takes a window id. switch-to-buffer! cannot do this
;; job: it answers a frame buffer-context before it looks at a window, so
;; an agent asked to show a file moved only its own context and the window
;; never changed. Nothing here selects a window, so point stays put.
;; The one exception is a list's detail window, which is remembered on
;; purpose so every row lands in the same place (packages/detail.scm).
(define (display-buffer-other-window! name)
  ;; an agent shows in the other window, never by mode affinity: a chat
  ;; it shows would take the window of its own chat
  (let ((win (and (boundp 'llm-tool-buffer) (llm-tool-buffer) (get-other-window))))
    (if win
        (and (window-set-buffer! win name) (or (window-showing name) win))
        (display-buffer name '(requested #t)))))
(domain! 'files)
(effects! '(read))

;;; --- previews ----------------------------------------------------------------
;;; Every buffer opens normally, in a window, as your own. A preview is an
;;; overlay: the card a listing floats over the frame for its row
;;; (preview-show ... 'float), or the look a prompt puts in the window you
;;; came from. Nothing marks a buffer as a look and nothing kills it later.

;; the side away from the window a look was asked from: the side the
;; card floats against. A window on the right half of the frame gets
;; the card on the left; any other, the right.
(define (preview-side-away-from win)
  (let ((r (assoc win (window-rects))))
    (if (and r (> (+ (nth 2 r) (* 0.5 (nth 4 r))) 0.5)) 'left 'right)))

;;; --- how big a file a preview opens -----------------------------------------
;;; A preview is not an open. Reading the file costs its bytes, the mode
;;; costs a parse of them, and the window costs one line structure per
;;; line. A listing of machine-generated files can put an 18 MB blob under
;;; the point, and a preview there is seconds of work for a row the reader
;;; passes over. Above the cap a preview shows nothing and says the size.
;;;
;;; The cap holds a PREVIEW only. RET opens the file, whatever its size: the
;;; reader asked for that one. A buffer that is open already is shown as
;;; before, because the work is paid.
;;;
;;; The cap is preview-max-file-size (window-settings.scm).

;; #t when a preview of PATH would open a file too big to preview. A path
;; with a buffer already, a directory, and a remote path all answer #f:
;; file-size reads local files, and a remote stat answers 0. So does a
;; file shown from disk: a preview of a video reads none of it.
(define (preview-too-big? path)
  (and (> preview-max-file-size 0)
       (string? path)
       (not (file-shown-from-disk? path))
       (let ((p (normalize-file-input path)))
         (and (not (buffer-known? p))
              (not (file-directory? p))
              (> (file-size p) preview-max-file-size)))))

;; Say why the window did not change. The size is the whole reason, so the
;; message carries it.
(define (preview-say-too-big! path)
  (let ((p (normalize-file-input path)))
    (message (string-append (cadr (path-split p)) " is " (cadr (file-stat p))
                            ", too big to preview. RET opens it."))
    #f))

;; the buffer the frame's preview overlay shows, while it still shows it
(define (preview-shown)
  (let ((s (preview-slot)))
    (and s (member (nth 1 s) '(other float))
         (window-exists? (nth 3 s)) (equal? (window-buffer (nth 3 s)) (car s))
         (car s))))

;; dismiss the preview on screen: the card goes, or its window gives back
;; what it covered. #t when there was one.
(define (preview-dismiss!)
  (and (preview-shown) (begin (preview-end #f) #t)))

;; any work window that is not ME: the float is not one
(define (other-work-window-id me)
  (let loop ((ws (window-list)))
    (cond ((null? ws) #f)
          ((and (not (equal? (car (car ws)) me))
                (not (window-outside-panes? (car (car ws))))
                (not (window-dock? (car (car ws)) (cadr (car ws)))))
           (car (car ws)))
          (else (loop (cdr ws))))))

;; show NAME as your own beside the listing, never on top of it and never
;; adding a new column. Selects the window it used.
(define (show-in-other-work-window! name)
  (let* ((me (active-window))
         (owner (window-buffer me)))
    (cond ((display-foreign? name) (pop-to-buffer name))
          ((boundp 'panes-display-beside!)
           (let ((w (panes-display-beside! name owner)))
             (when (and w (window-exists? w)) (select-window! w))))
          (else
            (let ((w (other-work-window-id me)))
              (when w (select-window! w))
              (switch-to-buffer-here! name))))
    (active-window)))

;; C-x 4 f: visit a file and show it only in another window (Emacs
;; find-file-other-window). The window you are in keeps its buffer.
(define (find-file-other-window! path)
  "Visit local PATH and show it in another window; answer its buffer."
  (let* ((p (normalize-file-input path))
         (buf (find-file p)))
    (with-current-buffer buf
      (lambda ()
        (auto-mode p)
        (run-hooks 'find-file-hook)))
    (display-buffer-other-window! buf)
    buf))

(define-command "find-file-other-window"
  "Find a file and display it only in another window"
  (lambda ()
    (read-file-name "Find file in other window: " find-file-other-window!)))

(define-key "ctl-x-4-map" "f" "find-file-other-window")
(catalog-meta! 'function "find-file-other-window!" 'domain 'files 'effects '(write display))
(catalog-meta! 'command "find-file-other-window" 'domain 'files 'effects '(write display))

(public! 'find-file-other-window!
  "(find-file-other-window! PATH) — visit PATH and show it only in another window; answers the buffer")
(public! 'window-fill-buffers
  "(window-fill-buffers) — the buffers a window in this frame may be filled with, most recent first: the frame's context, never the raw MRU ring")
(public! 'window-fill-decide
  "(window-fill-decide SNAPSHOT POOL) — the one rule for what fills a window: (delete), (restore BUF), (show BUF) or (blank) from a snapshot plist (restore previous shown dying others refill) and the pool; pure")
(public! 'window-fill-snapshot
  "(window-fill-snapshot WIN DYING &rest MORE) — the live snapshot of WIN for window-fill-decide; MORE overrides keys")
(public! 'window-fill-apply!
  "(window-fill-apply! WIN ACTION) — apply an answer of window-fill-decide to WIN; #t when the window changed")
(public! 'window-fill-blank
  "(window-fill-blank) — context scratch fallback, or #f; fixed target layouts leave spare capacity empty")
(public! 'fill-candidate?
  "(fill-candidate? NAME) — eligible ordinary buffer: known, not hidden, not context-only, not floating")
(public! 'preview-dismiss!
  "(preview-dismiss!) — dismiss the preview overlay on screen; #t when there was one")
(public! 'preview-shown
  "(preview-shown) — the buffer the frame's preview overlay shows, or #f")
(public! 'preview-slot
  "(preview-slot) — the frame's open preview record (BUF WHERE FROM SHOWN DATA TREE), or #f when no preview is open")
(catalog-meta! 'function "preview-slot" 'domain 'windows 'effects '(read))
(public! 'preview-too-big?
  "(preview-too-big? PATH) — #t when a preview of PATH would open a file over preview-max-file-size; a path with a buffer already, a directory, and a remote path answer #f")
(public! 'preview-say-too-big!
  "(preview-say-too-big! PATH) — say that PATH is too big to preview, and answer #f; the message names the size")
(public! 'file-shown-from-disk?
  "(file-shown-from-disk? PATH) — #t when PATH opens in a viewer that reads the file from disk: the buffer holds no bytes, and no size cap applies")
(public! 'buffer-unread-file?
  "(buffer-unread-file? BUF) — #t when BUF is bound to a file it never read; nothing in it stands for the file, so it is never saved over it")
(domain! 'files)
(effects! '(read))

;;; --- mode layouts -------------------------------------------------------------
;;; A display rule says where ONE buffer goes. A mode that owns the frame needs
;;; more: writing mode is a document and its scratch, side by side, and nothing
;;; else. The mode declares that arrangement as data, and this engine puts the
;;; windows there:
;;;
;;;   (define-mode-layout! "writing-mode" '(h 0.62 self scratch-buffer))
;;;
;;; The spec is (DIR RATIO PANE PANE ...), or one PANE alone for a full frame.
;;; DIR is 'h (side by side) or 'v (one above the other). RATIO is the share the
;;; first pane takes. A PANE names a buffer in one of three ways:
;;;
;;;   self       the buffer the mode is on
;;;   SYMBOL     the buffer named by that buffer-local of the anchor
;;;   "NAME"     that buffer, by name
;;;
;;; The engine drops a pane whose buffer does not exist, so a document with no
;;; scratch yet fills the frame alone. It arranges the frame when a mode turns
;;; on in the selected window, and stays out of the way everywhere else: the
;;; desktop rebuilds its own saved windows, a background buffer never replaces
;;; the windows in front of somebody, and the ordinary split and delete commands
;;; still work while the mode is on.

(define (define-mode-layout! mode spec) (mode-put! mode 'layout spec))
(define (mode-layout mode) (mode-get mode 'layout))

;; the layout BUF declares. A minor mode answers before the major mode: it is
;; the more specific statement about the same buffer.
(define (buffer-layout buf)
  (let loop ((names (append (or (buffer-local-value 'minor-modes buf) '())
                            (let ((m (buffer-local-value 'mode-name buf)))
                              (if m (list m) '())))))
    (if (null? names)
        #f
        (let ((spec (mode-layout (car names))))
          (if spec spec (loop (cdr names)))))))

(domain! 'files)
(effects! '(read))

;;; --- the pool: which buffers belong in this frame's windows -------------
;;; One source, the way a completion source answers a prompt. The buffers
;;; a window in this frame may be filled with, most recent first, are the
;;; frame's context: editor.scm knows no groups, so the base answer is the
;;; MRU ring, and groups.scm sets the source to the group's members when
;;; the frame stands in one. Every site that fills a window reads this
;;; and never the ring itself: the columns of a layout, the window a kill
;;; empties, the buffer q falls to. A layout that read the ring pulled
;;; buffers in from other groups.

(domain! 'files)
(effects! '(read))

;; a buffer a window may be filled with: known, not hidden, not floating
(define (fill-candidate? b)
  (and (string? b) (buffer-known? b)
       (not (string-prefix? " " b))
       (not (buffer-local-value 'context-only b))
       (not (float--class? b))
       (not (and (boundp 'sidebar-buffer?) (sidebar-buffer? b)))))

(define window-fill-source (lambda () (buffer-list-mru)))
(define window-fill-member? (lambda (buffer) #t))

;; History permits utility covers, but never another group's content.
;; groups.scm supplies ownership policy separately from layout fill policy.
(define window-history-member? (lambda (win buffer) #t))
(define (window-eligible-history win)
  (filter (lambda (b)
            (and (buffer-known? b) (not (equal? b (window-buffer win)))
                 (window-history-member? win b)))
          (window-prev-buffers win)))

(define (window-fill-buffers)
  (filter fill-candidate? (window-fill-source)))

;;; --- the fill rule: what fills a window ---------------------------------
;;; One pure function answers what fills a window, from a snapshot of the
;;; window and the pool. Every site that empties a pane or adds one asks
;;; it and applies the answer: the window a kill empties, the buffer q
;;; falls to, the pane a moved buffer leaves, the window a split makes,
;;; the columns of a layout. Before it, seven sites each kept their own
;;; precedence and their own eligibility.
;;;
;;; SNAPSHOT is a plist:
;;;   restore   what a display did to the window, (KIND BUF POINT) or #f
;;;   previous  the window's own past, most recent first
;;;   shown     what the other windows of the frame show
;;;   dying     the buffer leaving the window, or #f
;;;   others    #t when the window may go: another window keeps the frame
;;;   refill    #f when the pool only says who is eligible and fills
;;;             nothing itself; #t (the default) when it fills the window
;;;             after the window's own past
;;; POOL is window-fill-buffers, or the pool of the window's own group.
;;;
;;; A buffer is eligible when the pool holds it and it is not the dying
;;; one. The past and the pool never show what another window shows; a
;;; covered buffer comes back even when another window shows it (Q20).
;;; The answer, in order:
;;;   (delete)       the display made the window and another one remains
;;;   (restore BUF)  the display covered BUF, and BUF is eligible
;;;   (show BUF)     the first eligible buffer of the window's past
;;;   (show BUF)     the first eligible buffer of the pool, when refill
;;;   (delete)       nothing to show, and another window remains
;;;   (blank)        nothing to show: the caller's blank, or nothing
(domain! 'windows)
(effects! '(pure))
(define (window-fill-decide snapshot pool)
  (let* ((restore (plist-get snapshot 'restore))
         (previous (or (plist-get snapshot 'previous) '()))
         (shown (or (plist-get snapshot 'shown) '()))
         (dying (plist-get snapshot 'dying))
         (others (plist-get snapshot 'others))
         (refill (let ((m (memq 'refill snapshot))) (if m (cadr m) #t)))
         (eligible? (lambda (b) (and (member b pool) (not (equal? b dying)) #t)))
         (free? (lambda (b) (and (eligible? b) (not (member b shown)))))
         (kind (and (pair? restore) (car restore)))
         (covered (and (pair? restore) (pair? (cdr restore)) (cadr restore)))
         (past (find free? previous))
         (next (and refill (find free? pool))))
    (cond ((and (equal? kind 'window) others) '(delete))
          ((and (equal? kind 'other) covered (eligible? covered)) (list 'restore covered))
          (past (list 'show past))
          (next (list 'show next))
          (others '(delete))
          (else '(blank)))))

;; the buffers the other windows of WIN's frame show
(domain! 'windows)
(effects! '(read))
(define (window-fill-shown-elsewhere win)
  (let ((frame (frame-of-window win)))
    (map cadr
         (filter (lambda (row)
                   (and (equal? (caddr row) frame) (not (equal? (car row) win))))
                 (window-list-all)))))

;; the live snapshot of WIN for window-fill-decide: its restore record,
;; its past, what the frame's other windows show, and whether another
;; window keeps the frame. DYING is the buffer leaving the window. MORE
;; overrides a key: 'restore #f ignores the record, 'others #f keeps the
;; window, 'refill #f keeps the pool out.
(define (window-fill-snapshot win dying &rest more)
  (append more
          (list 'restore (window-restore win)
                'previous (window-prev-buffers win)
                'shown (window-fill-shown-elsewhere win)
                'dying dying
                'others (and (other-window-id win) #t))))

;; apply ACTION, an answer of window-fill-decide, to WIN. #t when the
;; window changed: (blank) leaves it as it is, and so does a (delete) no
;; other window can absorb.
(domain! 'windows)
(effects! '(write display))
(define (window-fill-apply! win action)
  (let ((what (car action)))
    (cond ((member what '(restore show))
           (window-set-buffer! win (cadr action))
           (window-state-changed!)
           #t)
          ((equal? what 'delete)
           (cond ((other-window-id win)
                  (if (equal? win (active-window)) (delete-window!) (delete-window-id! win))
                  #t)
                 (else #f)))
          (else #f))))
(domain! 'files)
(effects! '(read))

;; The blank pane: the buffer a layout shows in a pane the pool cannot
;; fill. editor.scm knows no groups, so the base answer is none, and a
;; layout stays short; scratch.scm sets the source to the group's scratch
;; when the frame stands in a group, so a sealed group's layout keeps its
;; shape without a buffer from outside.
(define window-fill-blank (lambda () #f))

;;; --- the windows of the frame ---------------------------------------------

;; the work windows on screen, as window ids, in screen order
(define (layout-pane-windows)
  (map car (filter layout-visible-window? (window-list))))

;; The windows that wait off the screen and this frame may show, pane by
;; pane. The fill policy decides: a window of another group is not one.
(define (layout-hidden-windows)
  (map car (filter (lambda (row)
                     (and (fill-candidate? (cadr row)) (window-fill-member? (cadr row))))
                   (panes-waiting-windows))))

;; the buffer of a window, on screen or waiting in the model
(define (window-buffer-any win)
  (let ((row (or (assoc win (window-list)) (assoc win (panes-waiting-windows)))))
    (and row (cadr row))))

;; The engine's entry point: a mode turned on in BUF. Arrange the frame only
;; when BUF is the buffer the user is looking at.
(define (layout-enter! buf)
  (let ((spec (buffer-layout buf)))
    (if (and spec
             (not (panes-current-layout))
             (equal? (window-buffer (active-window)) buf))
        (apply-layout! buf spec)
        #f)))

(define-command "reset-layout" "Arrange the frame the way this buffer's mode asks"
  (lambda ()
    (let ((spec (buffer-layout (current-buffer))))
      (if spec
          (apply-layout! (current-buffer) spec)
          (message "This buffer's modes declare no layout")))))

;; Kill every buffer a window holds: the one it shows and its whole
;; history. One question first; a file with unsaved text still asks for
;; itself, and a no keeps that one and goes on with the rest.
(define (window-kill-buffers! &optional win)
  (let* ((win (or win (active-window)))
         (bufs (filter buffer-known?
                       (cons (window-buffer win) (window-prev-buffers win)))))
    (if (null? bufs)
        (message "This window holds no buffers")
        (y-or-n? (string-append "Kill the " (number->string (length bufs))
                                " buffers of this window? ")
          (lambda (yes)
            (when yes
              (let loop ((left bufs) (killed 0))
                (if (null? left)
                    (message (string-append "Killed " (number->string killed) " buffers"))
                    (kill-buffer-confirm! (car left)
                      (lambda (done)
                        (loop (cdr left) (if done (+ killed 1) killed))))))))))))

(define-command "window-kill-buffers"
  "Kill every buffer in this window: the one it shows and its whole history"
  window-kill-buffers!)
(catalog-meta! 'command "window-kill-buffers" 'domain 'windows 'effects '(destroy))
(global-set-key "C-x K" "window-kill-buffers")

(define (window-unwind-or-close! win)
  ;; q never closes a pane: the model steps back in the window's stack
  ;; (panes-quit!); a window the model does not hold steps back in its
  ;; history, else shows the next work buffer
  (let* ((cur (window-buffer win))
         (history (window-eligible-history win)))
    (cond ((and (boundp 'sidebar-window?) (sidebar-window? win)
                (boundp 'sidebar--release-window!))
           (sidebar--release-window! win cur))
          ((panes-quit! win) #t)
          ((pair? history)
           (display-buffer-in-window! win (car history))
           (set-window-restore! win #f)
           (set-window-prev-buffers! win (cdr history))
           #t)
          ((let ((next (find (lambda (b) (and (not (equal? b cur)) (not (window-showing b))))
                             (window-fill-buffers))))
             (and next
                  (begin (display-buffer-in-window! win next)
                         (set-window-restore! win #f)
                         #t))))
          (else (message "No other buffer to show here") #f))))

;; Quit consumes this window's own stack. An exhausted window closes before
;; the buffer dies, so kill repair cannot refill it from group recency.
(define-command "quit-window" "Kill this buffer and go back"
  (lambda ()
    (cond
      ;; a preview on screen goes first: q in the listing that shows
      ;; one takes the preview, then the listing
      ((preview-dismiss!) #t)
      ;; so does the peek of this list's row
      ((and (boundp 'peek-owner) (equal? (peek-owner) (current-buffer)))
       (peek-dismiss! #t) #t)
      (else
        (let ((cur (current-buffer)))
          ;; a file with edits you did not save is not a listing: say so and
          ;; stay. A listing reports itself as modified — it has no path.
          (if (and (buffer-path cur) (buffer-modified? cur))
              (message "Buffer is modified — save it, or C-x k to kill it")
              (when (window-unwind-or-close! (active-window))
                ;; A live process dies only when its buffer can be dismissed.
                (if (process-running? cur) (process-kill! cur))
                (buffer-kill! cur))))))))

;; q quits every buffer you cannot type in. The read-only keymap sits
;; between the buffer's own map and the global one, so a mode that wants q
;; for something else — code-mode's exit, notmuch's search — still wins.
(local-set-key* " *read-only*" "q" "quit-window")

(domain! 'processes)
(effects! '(write execute))
(domain! 'processes)
(effects! '(write execute))

;;; --- winner: layout undo ------------------------------------------------------
;;; C-c <left> and C-c <right> walk the window model's layout history
;;; (panes-history.scm); winner is the Emacs name for the walk.

(define (winner-previous!) (run-command "layout-undo"))
(define (winner-next!) (run-command "layout-redo"))

(define-command "winner-previous" "Put back the previous pane arrangement; the windows keep the buffers they show now (layout-undo)"
  (lambda () (winner-previous!)))
(define-command "winner-next" "Go forward again to the pane arrangement winner-previous left (layout-redo)"
  (lambda () (winner-next!)))
(define-command "winner-undo" "Put back the previous pane arrangement; the windows keep the buffers they show now (layout-undo)"
  (lambda () (winner-previous!)))
(define-command "winner-redo" "Go forward again to the pane arrangement winner-undo left (layout-redo)"
  (lambda () (winner-next!)))

(for-each
  (lambda (name) (catalog-meta! 'command name 'domain 'windows 'effects '(write display)))
  '("winner-previous" "winner-next" "winner-undo" "winner-redo"))

;; C-x 1, C-x 2 and 3, C-x 0 are model edits (panes-mode.scm): the frame
;; shows what the model then says
(define (delete-other-windows!) (panes--delete-other-windows!))

(define (split-window! dir &optional ratio) (panes--split-window! dir))

(define (delete-window!) (panes--delete-window!))

(define (delete-window-id! id)
  (let ((result (builtin-delete-window-id! id)))
    (window-state-changed!)
    result))
(domain! 'processes)
(effects! '(write execute))

;;; --- asking about windows -------------------------------------------------------
;;; (window-list) is ((id buffer) ...) and five places walked it by hand,
;;; each with its own loop and its own idea of what to return when nothing
;;; matched. These are the four questions that were being asked.

;; the window showing NAME, or #f
(define (window-showing name)
  (let ((ws (filter (lambda (w) (equal? (cadr w) name)) (window-list))))
    (if (null? ws) #f (car (car ws)))))

;; ...that is not EXCEPT — for "put it somewhere other than here"
(define (window-showing-other name except)
  (let ((ws (filter (lambda (w) (and (equal? (cadr w) name)
                                     (not (equal? (car w) except))))
                    (window-list))))
    (if (null? ws) #f (car (car ws)))))

;; the buffer a window is showing, or #f
(define (window-buffer id)
  (let ((w (assoc id (window-list))))
    (and w (cadr w))))

;; any window that is not ME, or #f when ME is the only one
(define (other-window-id me)
  (let loop ((ws (window-list)))
    (cond ((null? ws) #f)
          ((not (equal? (car (car ws)) me)) (car (car ws)))
          (else (loop (cdr ws))))))

;; C-c q : ask from anywhere. In a grouped buffer (its chat included) the
;; prompt becomes a turn in the group's one chat; ungrouped, it goes to
;; the global *chat* buffer -- follow-ups with C-c RET.
(domain! 'unknown)
(effects! '(unknown))

;;; --- tiling windows --------------------------------------------------------

;; C-x 2 and C-x 3: an empty pane beside this one, filled by the fill rule
(define (split-window-with-other-buffer! direction)
  (panes--split-window! direction))

(define-command "split-window-below" "Split the window in two, one above the other"
  (lambda () (split-window-with-other-buffer! 'v)))
(define-command "split-window-right" "Split the window in two, side by side"
  (lambda () (split-window-with-other-buffer! 'h)))
(define-command "delete-window" "Delete the selected window"
  (lambda ()
    (if (not (delete-window!)) (message "Attempt to delete sole window"))))
;; `C-x 1` from anywhere makes one window. A float is not one of them:
;; its buffer stops floating rather than float in the one window left.
(define-command "delete-other-windows" "Make the selected window the only one"
  (lambda ()
    (let ((buf (float-buffer)))
      (delete-other-windows!)
      (when buf (window-float-class! buf #f)))))

;; frames: one per attached browser. Deleting the selected frame while its
;; browser is still connected resets it to a fresh single window (the client
;; immediately re-attaches under the same id); deleting a disconnected
;; frame removes it for good.
(define-command "delete-frame" "Delete the selected frame"
  (lambda ()
    (delete-frame!)
    (prune-frame-locals!)))

;; landing in a rich chat/agent window puts point in its input region —
;; the transcript is for reading, the prompt is where typing goes
(define (chat-snap-to-input!)
  (let ((buf (current-buffer)))
    (when (chat-rich-view? buf)
      (when (< (point) (chat-input-start buf))
        (end-of-buffer!)))))

(define-command "other-window" "Select another window in cyclic order"
  (lambda ()
    (other-window!)
    (chat-snap-to-input!)))
(for-each
  (lambda (name) (catalog-meta! 'command name 'domain 'windows 'effects '(write display)))
  '("split-window-below" "split-window-right" "delete-window"
    "delete-other-windows" "other-window"))

(define-command "previous-pane" "Select the previous pane"
  (lambda () (focus-move-safe! 'previous)))
(define-command "next-pane" "Select the next pane"
  (lambda () (focus-move-safe! 'next)))
(define-command "focus-left" "Select the window to the left, across the columns and the sidebar"
  (lambda () (focus-move-safe! 'left)))

(define-command "focus-right" "Select the window to the right, across the columns and the sidebar"
  (lambda () (focus-move-safe! 'right)))

(define-command "focus-up" "Select the window above"
  (lambda () (focus-move-safe! 'up)))
(define-command "focus-down" "Select the window below"
  (lambda () (focus-move-safe! 'down)))

(for-each
  (lambda (spec)
    (let ((name (car spec)) (dir (cadr spec)))
      (define-command name "Move this buffer to the neighboring pane and reveal its previous buffer"
        (lambda () (buffer-move! dir)))
      (catalog-meta! 'command name 'domain 'windows 'effects '(write display))))
  '(("buffer-previous-pane" previous) ("buffer-next-pane" next)))

(define-command "window-previous-pane" "Move this window to the front of the previous pane with its complete buffer stack"
  ;; the window model moves it (panes--shift-window!, panes-mode.scm)
  (lambda () (panes--shift-window! 'left)))
(define-command "window-next-pane" "Move this window to the front of the next pane with its complete buffer stack"
  (lambda () (panes--shift-window! 'right)))

(define-command "window-pane-above" "Move this window to the front of the pane above with its complete buffer stack"
  (lambda () (panes--shift-window! 'up)))

(define-command "window-pane-below" "Move this window to the front of the pane below with its complete buffer stack"
  (lambda () (panes--shift-window! 'down)))
(for-each
  (lambda (name) (catalog-meta! 'command name 'domain 'windows 'effects '(write display)))
  '("previous-pane" "next-pane" "focus-left" "focus-right" "focus-up" "focus-down"
    "window-previous-pane" "window-next-pane"
    "window-pane-above" "window-pane-below"))

(define-command "window-eat" "Eat the neighboring pane and take its space"
  (lambda () (window-eat!)))
(catalog-meta! 'command "window-eat" 'domain 'windows 'effects '(write display))

;; No arrow family has default keys; an installer binds them:
;; (focus-default-keybindings MODIFIERS) binds the arrows to focus-*,
;; (window-default-keybindings MODIFIERS) to window-*, and
;; (buffer-default-keybindings MODIFIERS) to buffer-*. MODIFIERS is one
;; symbol or a list from shift, control, meta, super. The client sends
;; the Cmd-arrows from an editable buffer only in its movement state
;; (before the first key, or after ESC); in the editing state the
;; browser keeps them as line and document start and end.
(define *direction-names* '("left" "right" "up" "down"))

(define (arrow-chord modifiers key)
  (let* ((mods (cond ((or (not modifiers) (null? modifiers)) '(shift))
                     ((symbol? modifiers) (list modifiers))
                     (else modifiers)))
         (has? (lambda (m) (member m mods))))
    (string-append (if (has? 'super) "s-" "")
                   (if (has? 'control) "C-" "")
                   (if (has? 'meta) "M-" "")
                   (if (has? 'shift) "S-" "")
                   key)))

(define (arrow-command family dir)
  "The command FAMILY (focus, window or buffer) runs on the arrow DIR: left
and right walk the panes. The panes are one row, so up and down move only
the focus; #f for a window or a buffer."
  (let ((pane (cond ((equal? dir "left") "previous-pane")
                    ((equal? dir "right") "next-pane")
                    (else #f))))
    (cond ((and (not pane) (equal? family "focus")) (string-append family "-" dir))
          ((not pane) #f)
          ((equal? family "focus") pane)
          (else (string-append family "-" pane)))))

(define (install-arrow-keys! modifiers family)
  (for-each
    (lambda (dir)
      (let ((cmd (arrow-command family dir)))
        (when cmd (global-set-key (arrow-chord modifiers (string-append "<" dir ">")) cmd))))
    *direction-names*))

(define (focus-default-keybindings &optional modifiers)
  (install-arrow-keys! modifiers "focus"))

;; default chords: Cmd-Shift for the window and buffer families
(define (window-default-keybindings &optional modifiers)
  (install-arrow-keys! (or modifiers '(shift super)) "window"))

(define (buffer-default-keybindings &optional modifiers)
  (install-arrow-keys! (or modifiers '(shift super)) "buffer"))

(domain! 'unknown)
(effects! '(unknown))

;; The motion keys of the focus state. Left and right walk the panes:
;; Cmd moves the focus, Cmd-Shift moves the window, Shift moves the buffer.
;; Up and down walk this window's buffers in the minibuffer (switch.scm):
;; Shift walks all of them, Cmd only those of this mode. The editing state
;; keeps these keys for CUA motion and selection.
(for-each
  (lambda (k) (global-set-key (car k) (cadr k)))
  '(("s-<left>" "focus-left")
    ("s-<right>" "focus-right")
    ("s-S-<left>" "pane-move-left")
    ("s-S-<right>" "pane-move-right")
    ("s-S-<up>" "pane-move-up")
    ("s-S-<down>" "pane-move-down")
    ("S-<left>" "window-previous-pane")
    ("S-<right>" "window-next-pane")
    ("S-<up>" "window-pane-above")
    ("S-<down>" "window-pane-below")
    ("s-<up>" "focus-up")
    ("s-<down>" "focus-down")
    ("s-[" "window-previous-mode-buffer")
    ("s-]" "window-next-mode-buffer")
    ;; the client spells Cmd-Opt as s-M-, Cmd outermost
    ("s-M-[" "pane-previous-window")
    ("s-M-]" "pane-next-window")))

;;; --- the public API of this file ----------------------------------------------
;;; The catalog scope of each entry is the one it had in editor.scm.

(domain! 'buffers)
(effects! '(write display))
(category! 'buffers)
(public! 'display-foreign? "(display-foreign? NAME) — #t when a pane on NAME would take the frame out of its group; groups.scm answers")
(domain! 'windows)
(effects! '(read))
(category! 'windows)
(public! 'window-showing "(window-showing NAME) — the window showing NAME, or #f")
(public! 'window-buffer "(window-buffer ID) — the buffer that window shows, or #f")
(public! 'other-window-id "(other-window-id ME) — any window that is not ME, or #f")
(effects! '(write display))
(public! 'split-window! "(split-window! 'h|'v [RATIO]) — ratio = first pane's share")
(public! 'delete-window-id! "(delete-window-id! ID)")
(public! 'delete-other-windows! "Make the active window the only one")
(public! 'display-buffer
  "(display-buffer NAME [ALIST]) — show NAME where the window model places it, or where a rule's own action puts it (the float, the dock, a popup), selecting nothing; returns the window. ALIST is a plist: 'category KIND, 'requested #t (an agent shows what the user asked to see)")
(public! 'pop-to-buffer
  "(pop-to-buffer NAME [ALIST]) — display-buffer, then select the window it used")
(public! 'define-display-action!
  "(define-display-action! NAME FN) — register a display action; FN takes NAME and ALIST and returns a window or #f")
(public! 'window-mode
  "(window-mode WIN) — the major mode of the buffer WIN shows, or #f")
(public! 'window-preferred-mode
  "(window-preferred-mode WIN) — explicit cycle mode, else the nearest work buffer's mode beneath temporary covers")
(public! 'window-prefers-buffer?
  "(window-prefers-buffer? WIN BUF) — whether BUF matches WIN's preferred mode, including derived modes")
(public! 'window-showing-mode
  "(window-showing-mode MODE [EXCEPT]) — the work window preferring or showing MODE, or #f")
(public! 'get-visible-buffers
  "(get-visible-buffers) — the buffers in the user's frame windows, most recently visited first")
(catalog-meta! 'function "get-visible-buffers" 'effects '(read))
(effects! '(write display))
(public! 'get-other-window
  "(get-other-window) — the window to show a buffer in for the user, never the active one; below the layout's capacity the model adds a pane")
(public! 'display-buffer-in-window!
  "(display-buffer-in-window! WIN NAME) — show NAME in window WIN without selecting it; answers WIN")
(effects! '(read))
(public! 'window-quit-restore!
  "(window-quit-restore! WIN) — undo what a display did to WIN: delete the window it made, or put back the buffer it replaced")
(effects! '(write display))
(public! 'display-buffer-other-window! "(display-buffer-other-window! NAME) — show NAME without leaving this window, as the user asked: an agent's way to show a buffer")
(effects! '(read))
(public! 'apply-layout! "(apply-layout! ANCHOR SPEC) — arrange the frame by SPEC, ANCHOR keeping focus")
(public! 'window-buffer-any
  "(window-buffer-any WIN) — the buffer of window WIN, on screen or waiting in the panes model, or #f")
(public! 'window-eat!
  "(window-eat! [DIR]) — the neighboring pane goes away and this window takes its rectangle; DIR is left, right, up or down")
(effects! '(write))
(public! 'add-display-rule!
  "(add-display-rule! PATTERN ACTION [PARAMS]) — set display policy without showing a buffer. PATTERN is a name substring, (category KIND), or a procedure of NAME and ALIST; ACTION is one action name or a list: pop-up-window, reuse-window, use-some-window, same-window")
(public! 'define-mode-layout!
  "(define-mode-layout! MODE '(h|v RATIO PANE ...)) — set a mode layout without applying it")
(effects! '(read))
(public! 'buffer-layout "(buffer-layout NAME) — the layout NAME's modes declare, or #f")
(effects! '(write))
(domain! 'unknown)
(effects! '(unknown))
(category! 'interaction)
(catalog-meta! 'command "reset-layout" 'domain 'windows 'effects '(write display))
(catalog-meta! 'function "define-mode-layout!" 'domain 'windows 'effects '(write))
(category! 'commands)
(public! 'focus-default-keybindings "(focus-default-keybindings &optional MODIFIERS) — bind the arrows with MODIFIERS (shift control meta super; default shift) to previous-pane/next-pane and focus-up/down")
(public! 'window-default-keybindings "(window-default-keybindings &optional MODIFIERS) — bind the arrows with MODIFIERS (default shift super) to window-previous-pane/next-pane; the window moves to the neighboring pane with its complete stack and focus follows")
(public! 'buffer-default-keybindings "(buffer-default-keybindings &optional MODIFIERS) -- bind the arrows with MODIFIERS (default shift super) to buffer-previous-pane/next-pane; the buffer moves to the neighboring pane's window of its mode")
(public! 'arrow-chord "(arrow-chord MODIFIERS KEY) — the key spec for KEY under MODIFIERS, e.g. (arrow-chord '(meta shift) \"<left>\") is \"M-S-<left>\"")

(domain! 'unknown)
(effects! '(unknown))

;; effects stamps for the names declared above without one, so
;; eval-scheme-read takes or refuses them by what they do
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(pure)))
  '(arrow-chord))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write)))
  '(buffer-default-keybindings focus-default-keybindings
    window-default-keybindings))

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'windows)
(effects! '(read))
(public! 'layout-hidden-windows "(layout-hidden-windows) — the windows that wait off the screen")
(public! 'window-work-buffer? "(window-work-buffer? BUF) — #t when BUF makes its window a work window")
(public! 'window-outside-panes? "(window-outside-panes? WIN) — #t when WIN is the float or the sidebar, a window no pane holds")
(public! 'frame-local "(frame-local KEY) — the selected frame's value for KEY, or #f")
(public! 'frame-local-in "(frame-local-in FRAME KEY) — FRAME's value for KEY, or #f")
(effects! '(write display))
(public! 'show-in-other-work-window! "(show-in-other-work-window! NAME) — show NAME beside the listing, never on top of it")
(public! 'window-show-buffer! "(window-show-buffer! WIN NAME) — show NAME in window WIN")
