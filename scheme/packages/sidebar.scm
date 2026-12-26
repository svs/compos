;;; sidebar.scm --- the sidebar: one fixed column on an edge of the frame.
;;;
;;; A popup floats over the panes and moves from edge to edge. The sidebar
;;; does not move: it is one column on sidebar-side, sidebar-width of the
;;; frame wide, and the panes share the rest. It stays through a change of
;;; layout and a change of group: the layout draw keeps it in the line
;;; (panes--draw!, sidebar-line). It is no pane, so the layout does not
;;; tile it and a display of another buffer does not take it.
;;;
;;; The list sidebar-buffers names the buffers that show in the sidebar, as
;;; popper-reference-buffers names popups: a string is a regexp on the
;;; buffer name, a symbol is a major mode, a procedure takes the name.
;;; sidebar-toggle-type puts one buffer in, or takes it out.
;;;
;;; A display into the sidebar keeps the focus where it is. sidebar-select
;;; goes into the sidebar and back. sidebar-toggle closes it and opens it
;;; again on the buffer it showed last.
;;;
;;; The sidebar holds every buffer shown in it as a window holds its stack:
;;; in the sidebar, Cmd-[ ] and Cmd-Shift-[ ] both walk all of them, and
;;; sidebar-next-buffer / sidebar-previous-buffer walk them from any window.
;;; The one walked to is the one it opens on again.

(require 'groups)
(require 'window)
(require 'popper)
(require 'switch)

(domain! 'windows)
(effects! '(read))

(defcustom 'sidebar-buffers '()
  "The buffers that show in the sidebar. A string is a regexp on the buffer name, a symbol is a major mode, and a procedure takes the name. sidebar-toggle-type adds or removes one buffer's exact name. Example: '(\"\\\\*chat-list\\\\*\" dired-mode)."
  'group 'windows 'type 'list)

(defcustom 'sidebar-side "left"
  "The edge of the frame the sidebar stands on: \"left\" or \"right\"."
  'group 'windows 'type 'string
  'set (lambda (_) (when (boundp 'sidebar--sync-side!) (sidebar--sync-side!))))

(defcustom 'sidebar-width 0.2
  "The share of the frame's width the sidebar takes, from 0.1 to 0.5."
  'group 'windows 'type 'number)

;; the sidebar's share of the width, kept in its bounds
(define (sidebar--share)
  (max 0.1 (min 0.5 (if (number? sidebar-width) sidebar-width 0.2))))

;; the sidebar window of this frame, while it is on screen, else #f
;; the group the frame shows, else #f
(define (sidebar--group) (and (boundp 'frame-group) (frame-group)))

;; Each group keeps its own sidebar: 'sidebars holds (GROUP BUFFER OPEN)
;; for every group that had one in this frame, the buffer it showed last
;; and whether it is open.
(defvar '*sidebar-pending-state* '())

(define (sidebar--apply-pending!)
  (when (pair? *sidebar-pending-state*)
    (let ((live (frame-list))
          (applied #f)
          (rest '()))
      (for-each
        (lambda (entry)
          (if (and (pair? entry) (member (car entry) live) (>= (length entry) 4))
              (let ((f (car entry))
                    (w (list-ref entry 1))
                    (g (list-ref entry 2))
                    (sb (list-ref entry 3)))
                (set-frame-local-in! f 'sidebar-window w)
                (set-frame-local-in! f 'sidebar-group g)
                (set-frame-local-in! f 'sidebars (or sb '()))
                (set! applied #t))
              (set! rest (cons entry rest))))
        *sidebar-pending-state*)
      (set! *sidebar-pending-state* (reverse rest))
      (when applied (sidebar--sync-windows!)))))

(add-hook! 'window-configuration-change-hook 'sidebar--apply-pending!)

(define (sidebar--entry)
  (when (pair? *sidebar-pending-state*) (sidebar--apply-pending!))
  (assoc (sidebar--group) (or (frame-local 'sidebars) '())))

(define (sidebar--remember! buf open)
  (let ((g (sidebar--group))
        (keep (and (sidebar-buffer? buf) buf)))
    (set-frame-local! 'sidebars
      (cons (list g keep (and keep open))
            (filter (lambda (e) (not (equal? (car e) g))) (or (frame-local 'sidebars) '()))))))

;; #t when WIN is the sidebar window of FRAME (default: WIN's frame or the selected frame).
(define (sidebar-window? win &optional frame)
  (when (pair? *sidebar-pending-state*) (sidebar--apply-pending!))
  (and win
       (let* ((f (or frame (and (boundp 'frame-of-window) (frame-of-window win)) (selected-frame)))
              (sw (and f (if (and (boundp 'frame-local-in) (not (equal? f (selected-frame))))
                             (frame-local-in f 'sidebar-window)
                             (frame-local 'sidebar-window)))))
         (and sw (equal? win sw)))))

;; the sidebar window of this frame, while it is on screen for the group
;; the frame shows, else #f
(define (sidebar-window)
  (when (pair? *sidebar-pending-state*) (sidebar--apply-pending!))
  (let ((w (frame-local 'sidebar-window)))
    (and w (assoc w (window-list))
         (equal? (frame-local 'sidebar-group) (sidebar--group))
         w)))

;; Persist per-frame sidebar state across restarts so (sidebar-window) still
;; recognizes a restored sidebar window and focus-left/right can reach it.
(define (sidebar--state-save)
  (let* ((live (frame-list))
         (live-entries
           (map (lambda (frame)
                  (list frame
                        (frame-local-in frame 'sidebar-window)
                        (frame-local-in frame 'sidebar-group)
                        (or (frame-local-in frame 'sidebars) '())))
                live))
         (pending (filter (lambda (e) (and (pair? e) (not (member (car e) live))))
                          *sidebar-pending-state*)))
    (append live-entries pending)))

(define (sidebar--state-restore! saved)
  (set! *sidebar-pending-state* '())
  (for-each (lambda (frame)
              (set-frame-local-in! frame 'sidebar-window #f)
              (set-frame-local-in! frame 'sidebar-group #f)
              (set-frame-local-in! frame 'sidebars '()))
            (frame-list))
  (let ((live (frame-list))
        (pending '()))
    (for-each (lambda (entry)
                (cond ((and (pair? entry) (member (car entry) live) (>= (length entry) 4))
                       (let ((f (car entry))
                             (w (list-ref entry 1))
                             (g (list-ref entry 2))
                             (sb (list-ref entry 3)))
                         (set-frame-local-in! f 'sidebar-window w)
                         (set-frame-local-in! f 'sidebar-group g)
                         (set-frame-local-in! f 'sidebars (or sb '()))))
                      ((and (pair? entry) (>= (length entry) 4))
                       (set! pending (cons entry pending)))))
              (or saved '()))
    (set! *sidebar-pending-state* (reverse pending))))

(when (boundp 'persist-global!)
  (persist-global! 'sidebar-state sidebar--state-save sidebar--state-restore!))

;; The arrange item for this group's sidebar, for panes--draw! to include in
;; its single window-arrange! pass: the live sidebar window id, or (ID BUF)
;; when this group remembers an open sidebar not yet on screen.
(define (sidebar-arrange-item)
  ;; a group look (C-x g preview) draws the group it looks at, and to a
  ;; look the sidebar is just another buffer of that group: the group's own
  ;; open sidebar, in a window of the look's own that nothing records, or
  ;; none. The look's end puts the frame you came from back.
  (cond
    ((and (boundp '*group-look-group*) *group-look-group*)
     (let ((e (assoc *group-look-group* (or (frame-local 'sidebars) '()))))
       (and e (caddr e) (string? (cadr e)) (sidebar-buffer? (cadr e))
            (begin
              (sidebar--class! (cadr e) #t)
              (list (window-id-new!) (cadr e))))))
    ((and (boundp '*group-look-active*) *group-look-active*) #f)
    (else
      (let ((w (sidebar-window)))
        (cond ((and w (sidebar-buffer? (window-buffer w)))
               (sidebar--class! (window-buffer w) #t)
               w)
              (w
               (sidebar--keys! (window-buffer w) #f)
               (set-frame-local! 'sidebar-window #f)
               #f)
              (else
               (let ((stale (frame-local 'sidebar-window)))
                 (when (and stale (assoc stale (window-list)))
                   (sidebar--keys! (window-buffer stale) #f)))
               (let ((e (sidebar--entry)))
                 (and e (caddr e) (string? (cadr e)) (sidebar-buffer? (cadr e))
                      (let ((id (window-id-new!))
                            (buf (cadr e)))
                        (sidebar--keys! buf #t)
                        (set-frame-local! 'sidebar-window id)
                        (set-frame-local! 'sidebar-group (sidebar--group))
                        (list id buf))))))))))

;; the buffer the sidebar shows, else #f
(define (sidebar-buffer)
  (let ((w (sidebar-window))) (and w (window-buffer w))))

;; The layout's line with the sidebar in it: WIN on its edge at its share,
;; the columns COLS sharing the rest by SHARES. Answers (SHARES COLS).
(define (sidebar-line win shares cols)
  (let* ((s (sidebar--share))
         (rest (map (lambda (x) (* x (- 1 s))) shares)))
    (if (equal? sidebar-side "right")
        (list (append rest (list s)) (append cols (list win)))
        (list (cons s rest) (cons win cols)))))

;; the list's answer for BUF
(define (sidebar--listed? buf)
  (let ((mode (buffer-local-value 'mode-name buf)))
    (let loop ((refs sidebar-buffers))
      (cond ((null? refs) #f)
            ((cond ((string? (car refs)) (re-match? (car refs) buf))
                   ((symbol? (car refs))
                    (and (string? mode) (derived-mode? mode (symbol->string (car refs)))))
                   ((procedure? (car refs)) ((car refs) buf))
                   (else #f))
             #t)
            (else (loop (cdr refs)))))))

;; A sidebar buffer. The buffer's own status wins over the list:
;; sidebar-toggle-type writes 'sidebar-status, 'sidebar or 'raised.
(define (sidebar-buffer? buf)
  (and (string? buf) (buffer-known? buf)
       (not (string-prefix? " " buf))
       (let ((status (buffer-local-value 'sidebar-status buf)))
         (cond ((equal? status 'sidebar) #t)
               ((equal? status 'raised) #f)
               (else (sidebar--listed? buf))))))

;; the frame drawn again as its layout, which places the sidebar; the
;; focus stays where it was, also in the sidebar
(define (sidebar--redraw!)
  (let ((me (active-window)))
    (when (and (boundp 'panes-apply!) (panes-layout))
      (panes-apply! (panes-layout)))
    (when (and me (window-exists? me) (not (equal? me (active-window))))
      (select-window! me))))

;; In the sidebar, { and } change its width. Only a read-only buffer takes
;; the keys: in a buffer you type in they stay braces.
(register-minor-mode! "sidebar-window-mode" (lambda (buf) #t) (lambda (buf) #t))
(minor-mode-keys! "sidebar-window-mode" '(("{" "sidebar-narrower") ("}" "sidebar-wider")))

(define (sidebar--side-class)
  (if (equal? sidebar-side "right") "sidebar-right" "sidebar-left"))

(define (sidebar--strip-classes raw)
  (if (string? raw)
      (filter (lambda (c)
                (and (not (equal? c ""))
                     (not (equal? c "sidebar"))
                     (not (equal? c "sidebar-left"))
                     (not (equal? c "sidebar-right"))))
              (string-split raw " "))
      '()))

;; Stamp or remove the sidebar window classes while preserving other classes.
(define (sidebar--class! buf on?)
  (when (and (string? buf) (buffer-known? buf))
    (let* ((raw (buffer-local-value 'window-class buf))
           (rest (sidebar--strip-classes raw))
           (next (if on? (append rest (list "sidebar" (sidebar--side-class))) rest))
           (want (if (null? next) #f (string-join next " "))))
      (unless (equal? raw want)
        (buffer-set-local! buf 'window-class want)))))

;; Sync the sidebar class on every frame that holds a live sidebar window.
(define (sidebar--sync-windows!)
  (when (and (boundp 'frame-list) (boundp 'window-list))
    (let ((run-all
            (lambda ()
              (let ((cur-frame (selected-frame)))
                (for-each
                  (lambda (f)
                    (let ((sw (if (equal? f cur-frame)
                                  (frame-local 'sidebar-window)
                                  (and (boundp 'frame-local-in) (frame-local-in f 'sidebar-window)))))
                      (when sw
                        (let ((run (lambda ()
                                     (when (window-exists? sw)
                                       (sidebar--class! (window-buffer sw) #t)))))
                          (if (equal? f cur-frame)
                              (run)
                              (unwind-protect
                                (lambda () (select-frame! f) (run))
                                (lambda () (when (member cur-frame (frame-list))
                                             (select-frame! cur-frame)))))))))
                  (frame-list))))))
      (if (and (boundp 'buffer-context?) (buffer-context?) (boundp 'with-frame-windows))
          (with-frame-windows run-all)
          (run-all)))))

(define (sidebar--sync-side!)
  (sidebar--sync-windows!)
  (let ((redraw (lambda () (when (sidebar-window) (sidebar--redraw!)))))
    (if (and (boundp 'buffer-context?) (buffer-context?) (boundp 'with-frame-windows))
        (with-frame-windows redraw)
        (redraw))))

(define (sidebar--keys! buf on?)
  (when (and (string? buf) (buffer-known? buf))
    (sidebar--class! buf on?)
    (if (and on? (buffer-read-only? buf))
        (enable-minor-mode! buf "sidebar-window-mode")
        (when (minor-mode-on? buf "sidebar-window-mode")
          (disable-minor-mode! buf "sidebar-window-mode")))))

;; Set sidebar-width to WIDTH (kept from 0.1 to 0.5). Redraws and
;; echoes the width unless QUIET? is true. Answers the clamped width.
(define (sidebar-set-width! width &optional quiet?)
  (let ((w (max 0.1 (min 0.5 (if (number? width) width (sidebar--share))))))
    (customize-save! 'sidebar-width w)
    (unless quiet?
      (when (sidebar-window) (sidebar--redraw!))
      (message (string-append "Sidebar " (number->string (inexact->exact (round (* 100 w)))) "% wide")))
    w))

;; The sidebar wider by DELTA of the frame, narrower when DELTA is
;; negative, kept from 0.1 to 0.5; sidebar-width keeps it. Answers the width.
(define (sidebar-resize! delta)
  (sidebar-set-width! (+ (sidebar--share) delta)))

;; BUF leaves the panes model: a sidebar buffer has no window in a pane, so
;; previous-buffer and the pane's window cycle never bring it out of the
;; sidebar. The pane shows what stood behind it, or closes when BUF was its
;; only buffer (the last pane stays). Answers #t when the layout changed.
(define (sidebar--unpane! buf)
  (let* ((l (and (boundp 'panes-layout) (panes-layout)))
         (had (if l
                  (map (lambda (p) (plist-get p 'id))
                       (filter (lambda (p) (pair? (panes-keys p))) (panes-panes l)))
                  '()))
         (l2 (and l (panes-remove-buffer l buf)))
         (l3 (and l2
                  (fold (lambda (acc pid)
                          (let ((p (panes-pane acc pid)))
                            (if (and p (null? (panes-keys p)))
                                (panes-remove-pane acc pid)
                                acc)))
                        l2 had))))
    (and l3 (not (equal? l l3))
         (begin (panes-layout-set! l3) #t))))

;; Show BUF in the sidebar, making the sidebar when there is none. The
;; focus stays where it was. Answers the sidebar window.
(define *sidebar-placing* #f)

(define (sidebar--placing! thunk)
  (let ((was *sidebar-placing*))
    (set! *sidebar-placing* #t)
    (unwind-protect thunk (lambda () (set! *sidebar-placing* was)))))

(define (sidebar--target-pane)
  ;; A real pane window to receive a buffer instead of the sidebar.
  (or (sidebar--return-window)
      (let ((ws (display--work-windows))) (and (pair? ws) (car ws)))
      (let ((non-side (filter (lambda (r)
                                (and (not (window-outside-panes? (car r)))
                                     (not (window-dock? (car r) (cadr r)))))
                              (window-list))))
        (and (pair? non-side) (car (car non-side))))))

(define (sidebar-show! buf)
  (if (not (sidebar-buffer? buf))
      #f
      (let ((me (active-window))
            (w (sidebar-window))
            (stale (frame-local 'sidebar-window))
            (unpaned (sidebar--unpane! buf))
            (created #f))
        (when (and w (not (equal? (window-buffer w) buf)))
          (sidebar--keys! (window-buffer w) #f))
        (sidebar--keys! buf #t)
        ;; another group's sidebar the draw did not take away goes first
        (when (and (not w) stale (assoc stale (window-list)) (pair? (cdr (window-list))))
          (delete-window-id! stale))
        (if w
            (unless (equal? (window-buffer w) buf)
              (sidebar--placing! (lambda () (window-set-buffer! w buf))))
            ;; the raw split, not split-window!, which adds a pane to the
            ;; model; the draw then puts the new window on its edge
            (let ((before (map car (window-list))))
              (builtin-split-window! 'h (- 1 (sidebar--share)))
              (set! w (find (lambda (x) (not (member x before))) (map car (window-list))))
              (when w
                (set-frame-local! 'sidebar-window w)
                (set-frame-local! 'sidebar-group (sidebar--group))
                (sidebar--placing! (lambda () (window-set-buffer! w buf)))
                (set! created #t))))
        (sidebar--remember! buf #t)
        (when (or created unpaned) (sidebar--redraw!))
        (when (and me (window-exists? me) (not (equal? me w))) (select-window! me))
        (window-state-changed!)
        w)))

;; Close the sidebar. The focus goes back to the window it came from when
;; it was in the sidebar.
(define (sidebar-close!)
  (let ((w (sidebar-window)))
    (when w
      (let ((had-focus (equal? (active-window) w))
            (back (sidebar--return-window)))
        (sidebar--remember! (window-buffer w) #f)
        (sidebar--keys! (window-buffer w) #f)
        (set-frame-local! 'sidebar-window #f)
        (sidebar--redraw!)
        ;; a draw that could not arrange leaves the window: it goes anyway
        (when (and (assoc w (window-list)) (pair? (cdr (window-list))))
          (delete-window-id! w))
        (when (and had-focus back) (select-window! back))
        (window-state-changed!)
        #t))))

;; the window the user left for the sidebar, while it lives
(define (sidebar--return-window)
  (let ((back (frame-local 'sidebar-return)))
    (and back (assoc back (window-list)) (not (equal? back (sidebar-window))) back)))

;; the buffer the sidebar opens on: the one it showed last, else the
;; latest sidebar buffer
(define (sidebar--latest)
  (let* ((e (sidebar--entry)) (last (and e (cadr e))))
    (if (and last (sidebar-buffer? last))
        last
        (find sidebar-buffer? (buffer-list-mru)))))

;; The frame entered another group (group-layout-enter!): the draw left
;; the sidebar of the group it left behind, and the group it entered gets
;; its own back when it had one open.
;; Live sidebar buffers in WIN's history, excluding EXCLUDE.
(define (sidebar--prev-sidebar-buffers win &optional exclude)
  (filter (lambda (b)
            (and (string? b)
                 (not (equal? b exclude))
                 (sidebar-buffer? b)))
          (window-prev-buffers win)))

;; Release the sidebar window from DYING (default: its current buffer).
;; Shows the previous sidebar buffer in WIN, or closes the sidebar when none exists.
(define (sidebar--release-window! win &optional dying)
  (let ((cur (or dying (window-buffer win))))
    (cond
      ((equal? win (sidebar-window))
       (let ((rest (sidebar--prev-sidebar-buffers win cur)))
         (if (pair? rest)
             (let ((next (car rest)))
               (sidebar--keys! cur #f)
               (sidebar--placing! (lambda () (window-set-buffer! win next)))
               (sidebar--keys! next #t)
               (set-window-prev-buffers! win (cdr rest))
               (set-window-restore! win #f)
               (sidebar--remember! next #t)
               (window-state-changed!)
               #t)
             (begin
               (sidebar-close!)
               (not (window-exists? win))))))
      ((equal? win (frame-local 'sidebar-window))
       (sidebar--keys! cur #f)
       (set-frame-local! 'sidebar-window #f)
       (when (and (assoc win (window-list)) (pair? (cdr (window-list))))
         (delete-window-id! win))
       (not (window-exists? win)))
      (else #f))))

;; Before NAME dies, release any sidebar window showing NAME so neither
;; group kill repair nor Elixir's fallback places an ordinary buffer there.
(define (sidebar--kill-repair! name)
  (let ((run-all
          (lambda ()
            (let ((cur-frame (selected-frame)))
              (for-each
                (lambda (f)
                  (let ((sw (if (equal? f cur-frame)
                                (frame-local 'sidebar-window)
                                (and (boundp 'frame-local-in) (frame-local-in f 'sidebar-window)))))
                    (when sw
                      (let ((run (lambda ()
                                   (when (and (window-exists? sw) (equal? (window-buffer sw) name))
                                     (sidebar--release-window! sw name))
                                   (when (and (window-exists? sw)
                                              (member name (window-prev-buffers sw)))
                                     (set-window-prev-buffers! sw
                                       (filter (lambda (b) (not (equal? b name)))
                                               (window-prev-buffers sw)))))))
                        (if (equal? f cur-frame)
                            (run)
                            (unwind-protect
                              (lambda () (select-frame! f) (run))
                              (lambda () (when (member cur-frame (frame-list))
                                           (select-frame! cur-frame)))))))))
                (frame-list))))))
    (if (and (boundp 'buffer-context?) (buffer-context?) (boundp 'with-frame-windows))
        (with-frame-windows run-all)
        (run-all)))
  #f)

(add-hook! '(buffer-kill-repair sidebar) 'sidebar--kill-repair!)

(define (sidebar-group-entered!)
  (let ((e (sidebar--entry)))
    (when (and e (caddr e) (string? (cadr e)) (sidebar-buffer? (cadr e)) (not (sidebar-window)))
      (sidebar-show! (cadr e)))))

;;; --- the display ---------------------------------------------------------------

;; A display of a sidebar buffer that is not a look goes to the sidebar,
;; from any group: the sidebar belongs to the frame.
(define (sidebar-display-control? name alist)
  (and (not *display-preview*)
       (not (equal? (plist-get alist 'category) 'preview))
       (sidebar-buffer? name)))

(define-display-action! 'sidebar
  (lambda (name alist) (sidebar-show! name)))

;; one rule, also after a reload
(set! *display-buffer-alist*
  (remove (lambda (r) (equal? (cadr r) 'sidebar)) *display-buffer-alist*))
(add-display-rule! sidebar-display-control? 'sidebar)
(set! *display-buffer-outside-layout*
  (cons 'sidebar (remove (lambda (a) (equal? a 'sidebar)) *display-buffer-outside-layout*)))

;; the layout does not tile a sidebar buffer, nor a popup
(let ((prior window-work-buffer?))
  (set! window-work-buffer?
    (lambda (buf) (and (prior buf) (not (sidebar-buffer? buf))))))

;; A walk in the sidebar (Cmd-[ ], Cmd-Shift-[ ]) goes through every buffer
;; it held, whatever its mode: the one it lands on is the sidebar's buffer, with its keys, and
;; the one sidebar-toggle opens on again. The original is kept for a reload.
(define sidebar--walk-prior
  (if (boundp 'sidebar--walk-prior) sidebar--walk-prior window-walk!))

(set! window-walk!
  (lambda (step mode-only)
    (let ((w (sidebar-window)))
      (if (and w (equal? (active-window) w))
          (let ((from (window-buffer w)))
            (sidebar--placing! (lambda () (sidebar--walk-prior step #f)))
            (let ((to (window-buffer w)))
              (unless (equal? from to)
                (sidebar--keys! from #f)
                (sidebar--keys! to #t)
                (sidebar--remember! to #t))))
          (sidebar--walk-prior step mode-only)))))

;; Walk the sidebar's buffers by STEP from any window; the focus stays.
(define (sidebar-walk! step)
  (let ((w (sidebar-window)) (me (active-window)))
    (if (not w)
        (message "No sidebar")
        (begin
          (unless (equal? me w) (select-window! w))
          (window-walk! step #f)
          (when (and me (window-exists? me) (not (equal? me w))) (select-window! me))))))

;;; --- commands ----------------------------------------------------------------------

(define-command "sidebar-toggle" "Close the sidebar, or open it again on the buffer it showed last"
  (lambda ()
    (cond ((sidebar-window) (sidebar-close!))
          ((sidebar--latest) (sidebar-show! (sidebar--latest)))
          (else (message "No sidebar buffer: sidebar-toggle-type puts this buffer there")))))

(define-command "sidebar-next-buffer" "Show the next buffer the sidebar holds; in the sidebar, Cmd-] does it"
  (lambda () (sidebar-walk! 1)))
(define-command "sidebar-previous-buffer" "Show the previous buffer the sidebar holds; in the sidebar, Cmd-[ does it"
  (lambda () (sidebar-walk! -1)))

(define-command "sidebar-select" "Go into the sidebar, or back to the window you came from"
  (lambda ()
    (let ((w (sidebar-window)))
      (cond ((not w) (message "No sidebar"))
            ((equal? (active-window) w)
             (let ((back (sidebar--return-window)))
               (if back (select-window! back) (run-command "other-window"))))
            (else (set-frame-local! 'sidebar-return (active-window))
                  (select-window! w))))))

;; the choice of sidebar-toggle-type outlives the buffer: it is saved in
;; sidebar-buffers as the buffer's exact name, so a recreated buffer or a
;; new session keeps it
(define (sidebar--name-ref buf) (string-append "^" (regexp-quote buf) "$"))
(define (sidebar--save-listed! buf on?)
  (let* ((ref (sidebar--name-ref buf))
         (rest (filter (lambda (r) (not (equal? r ref))) sidebar-buffers)))
    (customize-save! 'sidebar-buffers (if on? (append rest (list ref)) rest))))

;; Make BUF an ordinary buffer (not a sidebar buffer) and save the choice.
;; Releases the sidebar window when BUF is shown there, else cleans BUF from
;; the sidebar's history.
(define (sidebar--raise-buffer! buf)
  (let ((sw (sidebar-window)))
    (buffer-set-local! buf 'sidebar-status 'raised)
    (sidebar--save-listed! buf #f)
    (when sw
      (if (equal? (window-buffer sw) buf)
          (sidebar--release-window! sw buf)
          (set-window-prev-buffers! sw
            (filter (lambda (b) (not (equal? b buf))) (window-prev-buffers sw)))))))

;; Put this buffer in the sidebar, or take the sidebar's buffer out: it
;; shows in the window you came from and the sidebar steps back or closes.
(define-command "sidebar-toggle-type" "Put this buffer in the sidebar, or make the sidebar's buffer an ordinary one"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (sidebar-buffer? buf)
          (let ((was-shown (equal? (sidebar-buffer) buf)))
            (sidebar--raise-buffer! buf)
            (when was-shown
              (switch-to-buffer-here! buf))
            (message (string-append buf " is an ordinary buffer now")))
          (begin
            (buffer-set-local! buf 'sidebar-status 'sidebar)
            (sidebar--save-listed! buf #t)
            ;; sidebar-show! takes it out of its pane, which shows what
            ;; stood behind it: never another sidebar buffer
            (sidebar-show! buf)
            (message (string-append buf " is in the sidebar now")))))))

;; M-x offers them everywhere, also when command-public-only is on
(define-command "sidebar-wider" "Make the sidebar wider"
  (lambda () (sidebar-resize! 0.02)))
(define-command "sidebar-narrower" "Make the sidebar narrower"
  (lambda () (sidebar-resize! -0.02)))

(command-public! '("sidebar-toggle" "sidebar-select" "sidebar-toggle-type" "sidebar-wider" "sidebar-narrower" "sidebar-next-buffer" "sidebar-previous-buffer"))

(global-set-key "M-s-b" "sidebar-toggle")
(global-set-key "M-s-0" "sidebar-select")

(for-each (lambda (c) (catalog-meta! 'command c 'domain 'windows 'effects '(write display)))
          '("sidebar-toggle" "sidebar-select" "sidebar-toggle-type" "sidebar-wider" "sidebar-narrower" "sidebar-next-buffer" "sidebar-previous-buffer"))

;;; --- visual style --------------------------------------------------------------
;;; The sidebar sits recessed behind the workspace plane on its frame edge.
;;; A continuous top-to-bottom cast shadow falls across its inner seam from the
;;; elevated workspace, its header and footer integrate into the recessed rail,
;;; and its width remains unconstrained.

(define (sidebar--dark?)
  (and (boundp 'theme-dark?) (theme-dark?)))

(define (sidebar--hex-val ch)
  (let ((c (char->integer (char-downcase ch))))
    (cond ((and (>= c 48) (<= c 57)) (- c 48))
          ((and (>= c 97) (<= c 102)) (+ 10 (- c 97)))
          (else #f))))

(define (sidebar--hex-lum hex)
  (and (string? hex) (= (string-length hex) 7) (equal? (substring hex 0 1) "#")
       (let ((r1 (sidebar--hex-val (string-ref hex 1)))
             (r2 (sidebar--hex-val (string-ref hex 2)))
             (g1 (sidebar--hex-val (string-ref hex 3)))
             (g2 (sidebar--hex-val (string-ref hex 4)))
             (b1 (sidebar--hex-val (string-ref hex 5)))
             (b2 (sidebar--hex-val (string-ref hex 6))))
         (and r1 r2 g1 g2 b1 b2
              (/ (+ (* (+ (* r1 16) r2) 299)
                    (* (+ (* g1 16) g2) 587)
                    (* (+ (* b1 16) b2) 114))
                 1000)))))

(define (sidebar--face-lum face)
  (let ((bg (and (boundp 'face-attribute) (face-attribute face 'bg))))
    (or (sidebar--hex-lum bg)
        (let ((spec (and (boundp 'theme-face-spec) (theme-face-spec face))))
          (and spec (sidebar--hex-lum (plist-get (cdr spec) 'bg)))))))

;; Choose the 3D lighting model from theme luminance:
;; - 'light: recessed darker drawer well with dark overhang shadow and bright bevels
;; - 'recessed-dark: mid-dark themes (emacs-dark, zenburn) with headroom below paper-bg
;; - 'sculpted-dark: near-black dark themes (compos-dark, paper-night, beginner) where
;;   stepping darker hits black; the rail rises as a sculpted 3D slate panel casting
;;   an outward shadow across the workspace seam with crisp specular bevels.
(define (sidebar--surface-mode)
  (if (not (sidebar--dark?))
      'light
      (let ((dl (sidebar--face-lum 'default))
            (pl (sidebar--face-lum 'paper)))
        (if (or (and dl (< dl 25)) (and pl (< pl 25)))
            'sculpted-dark
            'recessed-dark))))

(define (sidebar--css)
  (let* ((mode (sidebar--surface-mode))
         (dark? (not (eq? mode 'light)))
         (sculpted? (eq? mode 'sculpted-dark))
         (ground (if sculpted?
                     "var(--sidebar-bg, color-mix(in srgb, oklch(from var(--paper-bg) calc(l + 0.052) c h) 96%, var(--accent-fg)))"
                     "var(--sidebar-bg, oklch(from var(--paper-bg) calc(max(0.04, l - 0.048)) c h))"))
         (ground-outer (if sculpted?
                           "var(--sidebar-bg, color-mix(in srgb, oklch(from var(--paper-bg) calc(l + 0.072) c h) 95%, var(--accent-fg)))"
                           "var(--sidebar-bg, oklch(from var(--paper-bg) calc(max(0.05, l - 0.030)) c h))"))
         (ground-inner (if sculpted?
                           "color-mix(in srgb, oklch(from var(--paper-bg) calc(l + 0.032) c h) 97%, var(--accent-fg))"
                           "oklch(from var(--sidebar-ground) calc(max(0.02, l - 0.026)) c h)"))
         (edge (if sculpted?
                   "color-mix(in srgb, var(--border-bg) 55%, rgba(255, 255, 255, 0.30))"
                   "color-mix(in srgb, var(--border-bg) 85%, var(--default-fg) 15%)"))
         (shadow-edge (if dark? "rgba(0, 0, 0, 0.78)" "rgba(0, 0, 0, 0.22)"))
         (shadow-near (if dark? "rgba(0, 0, 0, 0.62)" "rgba(0, 0, 0, 0.16)"))
         (shadow-far (if dark? "rgba(0, 0, 0, 0.38)" "rgba(0, 0, 0, 0.09)"))
         (shadow-top (if dark? "rgba(0, 0, 0, 0.44)" "rgba(0, 0, 0, 0.12)"))
         (bevel-hi (cond (sculpted? "rgba(255, 255, 255, 0.11)")
                         (dark? "rgba(255, 255, 255, 0.07)")
                         (else "rgba(255, 255, 255, 0.72)")))
         (bevel-lo (cond (sculpted? "rgba(0, 0, 0, 0.56)")
                         (dark? "rgba(0, 0, 0, 0.48)")
                         (else "rgba(0, 0, 0, 0.12)")))
         (chrome-bg (if sculpted? "rgba(0, 0, 0, 0.22)" "transparent"))
         (left-box-shadow (if sculpted?
                              "2px 0 6px rgba(0, 0, 0, 0.80), 10px 0 26px rgba(0, 0, 0, 0.85), 22px 0 42px -10px rgba(0, 0, 0, 0.65)"
                              "none"))
         (right-box-shadow (if sculpted?
                               "-2px 0 6px rgba(0, 0, 0, 0.80), -10px 0 26px rgba(0, 0, 0, 0.85), -22px 0 42px -10px rgba(0, 0, 0, 0.65)"
                               "none"))
         (left-overlay (if sculpted?
                           "inset -1px 0 0 rgba(255, 255, 255, 0.16), inset -10px 0 18px -14px rgba(255, 255, 255, 0.08), inset 0 1px 0 rgba(255, 255, 255, 0.12), inset 1px 0 0 rgba(255, 255, 255, 0.06), inset 0 -1px 0 rgba(0, 0, 0, 0.55)"
                           "inset -1px 0 0 var(--sidebar-shadow-edge), inset -8px 0 14px -6px var(--sidebar-shadow-near), inset -28px 0 32px -20px var(--sidebar-shadow-far), inset 0 8px 12px -8px var(--sidebar-shadow-top), inset 1px 0 0 var(--sidebar-bevel-hi)"))
         (right-overlay (if sculpted?
                            "inset 1px 0 0 rgba(255, 255, 255, 0.16), inset 10px 0 18px -14px rgba(255, 255, 255, 0.08), inset 0 1px 0 rgba(255, 255, 255, 0.12), inset -1px 0 0 rgba(255, 255, 255, 0.06), inset 0 -1px 0 rgba(0, 0, 0, 0.55)"
                            "inset 1px 0 0 var(--sidebar-shadow-edge), inset 8px 0 14px -6px var(--sidebar-shadow-near), inset 28px 0 32px -20px var(--sidebar-shadow-far), inset 0 8px 12px -8px var(--sidebar-shadow-top), inset -1px 0 0 var(--sidebar-bevel-hi)"))
         (left-active-overlay (if sculpted?
                                  "inset -1px 0 0 color-mix(in srgb, var(--accent) 45%, rgba(255, 255, 255, 0.22)), inset 0 1px 0 rgba(255, 255, 255, 0.14), inset 2px 0 0 var(--accent), inset 0 -1px 0 rgba(0, 0, 0, 0.55)"
                                  "inset -1px 0 0 var(--sidebar-shadow-edge), inset -6px 0 10px -6px var(--sidebar-shadow-near), inset -20px 0 24px -18px var(--sidebar-shadow-far), inset 0 6px 10px -8px var(--sidebar-shadow-top), inset 2px 0 0 var(--accent)"))
         (right-active-overlay (if sculpted?
                                   "inset 1px 0 0 color-mix(in srgb, var(--accent) 45%, rgba(255, 255, 255, 0.22)), inset 0 1px 0 rgba(255, 255, 255, 0.14), inset -2px 0 0 var(--accent), inset 0 -1px 0 rgba(0, 0, 0, 0.55)"
                                   "inset 1px 0 0 var(--sidebar-shadow-edge), inset 6px 0 10px -6px var(--sidebar-shadow-near), inset 20px 0 24px -18px var(--sidebar-shadow-far), inset 0 6px 10px -8px var(--sidebar-shadow-top), inset -2px 0 0 var(--accent)"))
         (left-grad (if sculpted? "155deg" "to right"))
         (right-grad (if sculpted? "205deg" "to left"))
         (row-bg (cond (sculpted? "color-mix(in srgb, var(--hl-line-bg) 78%, rgba(255, 255, 255, 0.10))")
                       (dark? "color-mix(in srgb, var(--hl-line-bg) 82%, rgba(255, 255, 255, 0.06))")
                       (else "color-mix(in srgb, var(--window-bg) 86%, var(--hl-line-bg))")))
         (row-active-bg (if dark?
                            "color-mix(in srgb, var(--hl-line-bg) 88%, var(--accent-fg) 12%)"
                            "color-mix(in srgb, var(--window-bg) 90%, var(--accent-fg) 10%)"))
         (row-hover-bg (if dark? "rgba(255, 255, 255, 0.045)" "rgba(0, 0, 0, 0.035)"))
         (row-shadow (cond (sculpted? "inset 0 1px 0 rgba(255, 255, 255, 0.14), 0 2px 6px rgba(0, 0, 0, 0.55)")
                           (dark? "inset 0 1px 0 rgba(255, 255, 255, 0.08), 0 1px 3px rgba(0, 0, 0, 0.42)")
                           (else "inset 0 1px 0 rgba(255, 255, 255, 0.85), 0 1px 3px rgba(0, 0, 0, 0.10)")))
         (row-active-shadow (cond (sculpted? "inset 2px 0 0 var(--accent), inset 0 1px 0 rgba(255, 255, 255, 0.16), 0 2px 8px rgba(0, 0, 0, 0.60)")
                                  (dark? "inset 2px 0 0 var(--accent), inset 0 1px 0 rgba(255, 255, 255, 0.10), 0 2px 6px rgba(0, 0, 0, 0.48)")
                                  (else "inset 2px 0 0 var(--accent), inset 0 1px 0 rgba(255, 255, 255, 0.90), 0 2px 5px rgba(0, 0, 0, 0.12)"))))
    (string-append
      ":root {\n"
      "  --sidebar-ground: " ground ";\n"
      "  --sidebar-ground-outer: " ground-outer ";\n"
      "  --sidebar-ground-inner: " ground-inner ";\n"
      "  --sidebar-edge: " edge ";\n"
      "  --sidebar-shadow-edge: " shadow-edge ";\n"
      "  --sidebar-shadow-near: " shadow-near ";\n"
      "  --sidebar-shadow-far: " shadow-far ";\n"
      "  --sidebar-shadow-top: " shadow-top ";\n"
      "  --sidebar-bevel-hi: " bevel-hi ";\n"
      "  --sidebar-bevel-lo: " bevel-lo ";\n"
      "  --sidebar-chrome-bg: " chrome-bg ";\n"
      "  --sidebar-row-bg: " row-bg ";\n"
      "  --sidebar-row-active-bg: " row-active-bg ";\n"
      "  --sidebar-row-hover-bg: " row-hover-bg ";\n"
      "  --sidebar-row-shadow: " row-shadow ";\n"
      "  --sidebar-row-active-shadow: " row-active-shadow ";\n"
      "}\n"
      "/* Dock flush to the frame edges in gap themes and elevate stacking for outward shadows. */\n"
      ".split.h > .split-child:has(> c-window.window.sidebar) {\n"
      "  position: relative;\n"
      "  z-index: var(--z-raise, 1);\n"
      "}\n"
      ".split.h > .split-child:has(> c-window.window.sidebar-left) {\n"
      "  margin: calc(-1 * var(--chrome-gap, 0px)) 0 calc(-1 * var(--chrome-gap, 0px)) calc(-1 * var(--chrome-gap, 0px));\n"
      "}\n"
      ".split.h > .split-child:has(> c-window.window.sidebar-right) {\n"
      "  margin: calc(-1 * var(--chrome-gap, 0px)) calc(-1 * var(--chrome-gap, 0px)) calc(-1 * var(--chrome-gap, 0px)) 0;\n"
      "}\n"
      (if sculpted?
          ""
          (string-append
            ".split.h > .split-child:has(> c-window.window.sidebar-left) + .split-child {\n"
            "  border-left: 1px solid var(--sidebar-bevel-hi);\n"
            "}\n"
            ".split.h > .split-child:has(+ .split-child > c-window.window.sidebar-right) {\n"
            "  border-right: 1px solid var(--sidebar-bevel-hi);\n"
            "}\n"))
      ".split.h > .split-child:has(> c-window.window.sidebar-right) {\n"
      "  border-left-width: 0;\n"
      "}\n"
      "/* Rail surface with directional 3D lighting. */\n"
      "c-window.window.sidebar,\n"
      "c-window.window.sidebar.inactive,\n"
      "c-window.window.sidebar.active,\n"
      "c-window.window.sidebar.active:has(> .dash-top .dash-state-focus),\n"
      "c-window.window.sidebar.active:has(> .dash-top .dash-state-editing) {\n"
      "  --surface-pane: var(--sidebar-ground);\n"
      "  --surface-chrome: var(--sidebar-chrome-bg);\n"
      "  --surface-sunken: var(--sidebar-ground-inner);\n"
      "  --surface-select: var(--sidebar-row-bg);\n"
      "  --edge: var(--sidebar-edge);\n"
      "  --edge-soft: var(--sidebar-bevel-lo);\n"
      "  border: 0;\n"
      "  border-radius: 0;\n"
      "  box-shadow: none;\n"
      "  outline: 0;\n"
      "  background: var(--sidebar-ground);\n"
      "}\n"
      "c-window.window.sidebar.sidebar-left,\n"
      "c-window.window.sidebar.sidebar-left.inactive,\n"
      "c-window.window.sidebar.sidebar-left.active,\n"
      "c-window.window.sidebar.sidebar-left.active:has(> .dash-top .dash-state-focus),\n"
      "c-window.window.sidebar.sidebar-left.active:has(> .dash-top .dash-state-editing) {\n"
      "  background: linear-gradient(" left-grad ", var(--sidebar-ground-outer) 0%, var(--sidebar-ground) 65%, var(--sidebar-ground-inner) 100%);\n"
      "  border-right: 1px solid var(--sidebar-edge);\n"
      "  box-shadow: " left-box-shadow ";\n"
      "}\n"
      "c-window.window.sidebar.sidebar-right,\n"
      "c-window.window.sidebar.sidebar-right.inactive,\n"
      "c-window.window.sidebar.sidebar-right.active,\n"
      "c-window.window.sidebar.sidebar-right.active:has(> .dash-top .dash-state-focus),\n"
      "c-window.window.sidebar.sidebar-right.active:has(> .dash-top .dash-state-editing) {\n"
      "  background: linear-gradient(" right-grad ", var(--sidebar-ground-outer) 0%, var(--sidebar-ground) 65%, var(--sidebar-ground-inner) 100%);\n"
      "  border-left: 1px solid var(--sidebar-edge);\n"
      "  box-shadow: " right-box-shadow ";\n"
      "}\n"
      "c-window.window.sidebar.inactive {\n"
      "  --text-strong: var(--body-fg);\n"
      "  --text-body: var(--body-fg);\n"
      "  --text-soft: var(--modeline-fg);\n"
      "  --text-faint: var(--dim-fg);\n"
      "  --accent: var(--accent-fg);\n"
      "  --ok: var(--ok-fg);\n"
      "  --warn: var(--warn-fg);\n"
      "}\n"
      "/* Continuous 3D bevel and shadow overlay across header, rows, and footer. */\n"
      "c-window.window.sidebar.sidebar-left:not(.workspace-pending)::before,\n"
      "c-window.window.sidebar.sidebar-right:not(.workspace-pending)::before {\n"
      "  content: \"\";\n"
      "  position: absolute;\n"
      "  inset: 0;\n"
      "  pointer-events: none;\n"
      "  z-index: var(--z-window-chip, 4);\n"
      "}\n"
      "c-window.window.sidebar.sidebar-left:not(.workspace-pending)::before {\n"
      "  box-shadow: " left-overlay ";\n"
      "}\n"
      "c-window.window.sidebar.sidebar-right:not(.workspace-pending)::before {\n"
      "  box-shadow: " right-overlay ";\n"
      "}\n"
      "c-window.window.sidebar.sidebar-left.active:not(.workspace-pending)::before {\n"
      "  box-shadow: " left-active-overlay ";\n"
      "}\n"
      "c-window.window.sidebar.sidebar-right.active:not(.workspace-pending)::before {\n"
      "  box-shadow: " right-active-overlay ";\n"
      "}\n"
      "/* Integrated rail header with etched 3D groove. */\n"
      "c-window.window.sidebar .dash-top,\n"
      "c-window.window.sidebar.active .dash-top {\n"
      "  background: transparent;\n"
      "  border-bottom: 0;\n"
      "}\n"
      "c-window.window.sidebar c-headerline.dash-persistent,\n"
      "c-window.window.sidebar.inactive c-headerline.dash-persistent,\n"
      "c-window.window.sidebar.active c-headerline.dash-persistent {\n"
      "  background: var(--sidebar-chrome-bg);\n"
      "  color: var(--text-soft);\n"
      "  padding: 6px 12px;\n"
      "  border-top: 1px solid transparent;\n"
      "  border-bottom: 1px solid var(--sidebar-bevel-lo);\n"
      "  box-shadow: 0 1px 0 var(--sidebar-bevel-hi);\n"
      "  --dash-ink: var(--text-soft);\n"
      "}\n"
      "c-window.window.sidebar.active c-headerline.dash-persistent {\n"
      "  background: color-mix(in srgb, var(--accent) 10%, var(--sidebar-chrome-bg));\n"
      "  color: var(--text-strong);\n"
      "  border-top: 1px solid color-mix(in srgb, var(--accent) 55%, transparent);\n"
      "  --dash-ink: var(--text-strong);\n"
      "}\n"
      "c-window.window.sidebar c-headerline.dash-persistent .dseg-chat-title .dseg-v,\n"
      "c-window.window.sidebar c-headerline.dash-persistent .dseg-chat-title.dseg-title-mono .dseg-v {\n"
      "  font-family: var(--font-mono);\n"
      "  font-size: calc(11px * var(--text-scale-factor, 1));\n"
      "  font-weight: 600;\n"
      "  letter-spacing: 0.08em;\n"
      "  text-transform: uppercase;\n"
      "  color: var(--text-soft);\n"
      "}\n"
      "c-window.window.sidebar.active c-headerline.dash-persistent .dseg-chat-title .dseg-v,\n"
      "c-window.window.sidebar.active c-headerline.dash-persistent .dseg-chat-title.dseg-title-mono .dseg-v {\n"
      "  color: var(--text-strong);\n"
      "}\n"
      "c-window.window.sidebar c-headerline.semantic-list-header,\n"
      "c-window.window.sidebar.active c-headerline.semantic-list-header,\n"
      "c-window.window.sidebar c-headerline.buffer-header,\n"
      "c-window.window.sidebar.active c-headerline.buffer-header {\n"
      "  background: transparent;\n"
      "  color: var(--text-faint);\n"
      "  border-bottom: 1px solid var(--sidebar-bevel-lo);\n"
      "  box-shadow: 0 1px 0 var(--sidebar-bevel-hi);\n"
      "  padding: 4px 12px;\n"
      "  font-size: var(--fs-label);\n"
      "}\n"
      "/* Integrated keys bar and slim footer strip so workspace modelines stop at the seam. */\n"
      "c-window.window.sidebar .buffer-footer {\n"
      "  background: var(--sidebar-chrome-bg);\n"
      "  border-top: 1px solid var(--sidebar-bevel-lo);\n"
      "  box-shadow: inset 0 1px 0 var(--sidebar-bevel-hi);\n"
      "  color: var(--text-faint);\n"
      "  font-size: var(--fs-label);\n"
      "}\n"
      "c-window.window.sidebar c-modeline.modeline,\n"
      "c-window.window.sidebar.inactive c-modeline.modeline,\n"
      "c-window.window.sidebar.active c-modeline.modeline {\n"
      "  background: var(--sidebar-chrome-bg);\n"
      "  color: var(--text-faint);\n"
      "  border-top: 1px solid var(--sidebar-bevel-lo);\n"
      "  border-bottom: 0;\n"
      "  box-shadow: inset 0 1px 0 var(--sidebar-bevel-hi);\n"
      "  padding: 2px 12px;\n"
      "  font-size: var(--fs-micro);\n"
      "  opacity: 0.85;\n"
      "}\n"
      "c-window.window.sidebar.active c-modeline.modeline {\n"
      "  color: var(--text-soft);\n"
      "  opacity: 1;\n"
      "}\n"
      "c-window.window.sidebar c-modeline.modeline .ml-pos {\n"
      "  display: none;\n"
      "}\n"
      "/* Tactile lifted selection plate inside the sidebar. */\n"
      "c-window.window.sidebar .semantic-item.selected,\n"
      "c-window.window.sidebar .lg-row.selected,\n"
      "c-window.window.sidebar .line.hl-line {\n"
      "  background: var(--sidebar-row-bg);\n"
      "  box-shadow: var(--sidebar-row-shadow);\n"
      "  position: relative;\n"
      "}\n"
      "c-window.window.sidebar.active .semantic-item.selected,\n"
      "c-window.window.sidebar.active .lg-row.selected,\n"
      "c-window.window.sidebar.active .line.hl-line {\n"
      "  background: var(--sidebar-row-active-bg);\n"
      "  box-shadow: var(--sidebar-row-active-shadow);\n"
      "}\n"
      "c-window.window.sidebar .semantic-item:hover:not(.selected),\n"
      "c-window.window.sidebar .lg-row:hover:not(.selected) {\n"
      "  background: var(--sidebar-row-hover-bg);\n"
      "}\n")))

(define (sidebar--publish-style!)
  (when (boundp 'define-style!)
    (define-style! 'sidebar (sidebar--css))))

(add-hook! 'theme-change-hook 'sidebar--publish-style!)
(sidebar--publish-style!)
(sidebar--sync-windows!)

(public! 'sidebar-buffer?
  "(sidebar-buffer? NAME) — #t when NAME shows in the sidebar: its own status, else sidebar-buffers")
(public! 'sidebar-window
  "(sidebar-window) — the sidebar window of this frame, or #f")
(public! 'sidebar-window?
  "(sidebar-window? WIN [FRAME]) - #t when WIN is the sidebar window of FRAME")
(public! 'sidebar-buffer
  "(sidebar-buffer) — the buffer the sidebar shows, or #f")

(public! 'sidebar-display-control?
  "(sidebar-display-control? NAME ALIST) — #t when a display of NAME goes to the sidebar: a sidebar buffer, not a preview, no category")
(effects! '(write display))
(public! 'sidebar-show!
  "(sidebar-show! NAME) — show NAME in the sidebar, opening it; the focus stays")
(public! 'sidebar-set-width!
  "(sidebar-set-width! WIDTH [QUIET?]) - set sidebar-width to WIDTH (0.1 to 0.5), redrawing unless QUIET?")
(public! 'sidebar-resize!
  "(sidebar-resize! DELTA) — the sidebar wider by DELTA of the frame, narrower when negative; keeps it in sidebar-width")
(public! 'sidebar-close!
  "(sidebar-close! ) — close the sidebar")
