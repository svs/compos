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
  'group 'windows 'type 'string)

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
(define (sidebar--entry)
  (assoc (sidebar--group) (or (frame-local 'sidebars) '())))

(define (sidebar--remember! buf open)
  (let ((g (sidebar--group))
        (keep (and (sidebar-buffer? buf) buf)))
    (set-frame-local! 'sidebars
      (cons (list g keep (and keep open))
            (filter (lambda (e) (not (equal? (car e) g))) (or (frame-local 'sidebars) '()))))))

;; #t when WIN is the sidebar window of FRAME (default: WIN's frame or the selected frame).
(define (sidebar-window? win &optional frame)
  (and win
       (let* ((f (or frame (and (boundp 'frame-of-window) (frame-of-window win)) (selected-frame)))
              (sw (and f (if (and (boundp 'frame-local-in) (not (equal? f (selected-frame))))
                             (frame-local-in f 'sidebar-window)
                             (frame-local 'sidebar-window)))))
         (and sw (equal? win sw)))))

;; the sidebar window of this frame, while it is on screen for the group
;; the frame shows, else #f
(define (sidebar-window)
  (let ((w (frame-local 'sidebar-window)))
    (and w (assoc w (window-list))
         (equal? (frame-local 'sidebar-group) (sidebar--group))
         w)))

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
            (list (window-id-new!) (cadr e)))))
    ((and (boundp '*group-look-active*) *group-look-active*) #f)
    (else
      (let ((w (sidebar-window)))
        (cond ((and w (sidebar-buffer? (window-buffer w))) w)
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

(define (sidebar--keys! buf on?)
  (when (and (string? buf) (buffer-known? buf))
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
        (when w (sidebar--keys! (window-buffer w) #f))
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
