;;; diagnostics.scm --- problems in a buffer: underlines, motion, one list.
;;;
;;; A checker hands its findings to diagnostics-set!. This package paints
;;; them, steps through them, and lists them for every open buffer. A
;;; diagnostic is a plist: 'startByte 'endByte 'severity 'message, where
;;; severity is 1 error, 2 warning, 3 info, 4 hint.

(require 'tabulated-list)

(category! 'code)
(domain! 'code)
(effects! '(write))

(define *diagnostics-buffer* "*diagnostics*")

(define *diagnostics-faces*
  '((1 "diagnostic-error") (2 "diagnostic-warning") (3 "diagnostic-info") (4 "diagnostic-hint")))

(define (diagnostics--start d) (or (plist-get d 'startByte) 0))

(define (diagnostics--severity d) (or (plist-get d 'severity) 1))

(define (diagnostics--face d)
  (let ((e (assoc (diagnostics--severity d) *diagnostics-faces*)))
    (if e (cadr e) "diagnostic-info")))

(define (diagnostics--of buf) (or (buffer-local-value 'diagnostics buf) '()))

(define (diagnostics-set! buf ds)
  (when (buffer-exists? buf)
    (desktop-skip! buf 'diagnostics)
    (buffer-set-local! buf 'diagnostics ds)
    (overlay-set! buf 'diagnostics
      (map (lambda (d)
             (list (diagnostics--start d) (or (plist-get d 'endByte) 0) (diagnostics--face d)))
           ds))
    (when (buffer-exists? *diagnostics-buffer*)
      (list-refresh! *diagnostics-buffer*))))

(define-style! 'diagnostics "
.f-diagnostic-error{text-decoration:underline wavy var(--alert-fg,#a83a2b);text-decoration-skip-ink:none}
.f-diagnostic-warning{text-decoration:underline wavy var(--warn-fg,#7a5a1a);text-decoration-skip-ink:none}
.f-diagnostic-info{text-decoration:underline dotted var(--accent-fg,#4a6a8a)}
.f-diagnostic-hint{text-decoration:underline dotted var(--faint-fg,#8a8a86)}
")

;;; --- at point, next, previous --------------------------------------------------

;; (sort LST) has no comparator: sort (START DIAG) pairs by term order
(define (diagnostics--sorted buf)
  (map cadr (sort (map (lambda (d) (list (diagnostics--start d) d)) (diagnostics--of buf)))))

(define (diagnostics--severity-name sev)
  (cond ((equal? sev 1) "error")
        ((equal? sev 2) "warning")
        ((equal? sev 3) "info")
        (else "hint")))

(define (diagnostics--echo d)
  (message (string-append (diagnostics--severity-name (diagnostics--severity d))
                          " — " (or (plist-get d 'message) ""))))

(define (diagnostics--go! hits none)
  (if (null? hits)
      (message none)
      (begin (goto-char! (diagnostics--start (car hits)))
             (diagnostics--echo (car hits)))))

(define-command "next-diagnostic" "Move to the next problem in this buffer"
  (lambda ()
    (let ((p (point)))
      (diagnostics--go! (filter (lambda (d) (> (diagnostics--start d) p))
                                (diagnostics--sorted (current-buffer)))
                        "No next diagnostic"))))

(define-command "previous-diagnostic" "Move to the previous problem in this buffer"
  (lambda ()
    (let ((p (point)))
      (diagnostics--go! (reverse (filter (lambda (d) (< (diagnostics--start d) p))
                                         (diagnostics--sorted (current-buffer))))
                        "No previous diagnostic"))))

(define-command "show-diagnostic" "Echo the problem at point"
  (lambda ()
    (let* ((p (point))
           (hits (filter (lambda (d)
                           (and (<= (diagnostics--start d) p)
                                (<= p (or (plist-get d 'endByte) 0))))
                         (diagnostics--of (current-buffer)))))
      (if (null? hits) (message "No diagnostic at point") (diagnostics--echo (car hits))))))

;;; --- the list ------------------------------------------------------------------

(define (diagnostics--line buf d)
  (length (string-split (substring-bytes (buffer-text buf) 0
                                         (min (diagnostics--start d) (buffer-size buf)))
                        "\n")))

(define (diagnostics--rows list-buf)
  (apply append
    (map (lambda (buf)
           (map (lambda (d)
                  (list 'buf buf
                        'line (diagnostics--line buf d)
                        'sev (diagnostics--severity d)
                        'msg (or (plist-get d 'message) "")
                        'start (diagnostics--start d)))
                (diagnostics--of buf)))
         (filter (lambda (b) (buffer-local-value 'diagnostics b)) (buffer-list)))))

;; a preview shows the buffer the diagnostic names in another window;
;; it exists already, so nothing makes or kills it
(define (diagnostics--visit e select?)
  (let ((buf (plist-get e 'buf)))
    (when (buffer-exists? buf)
      (if select?
          (switch-to-buffer! buf)
          (display-buffer-other-window! buf))
      (buffer-goto! buf (plist-get e 'start)))))

(define-list-mode! "diagnostics-mode"
  (list
    'doc "The problems the checkers found in every open buffer."
    'buffer *diagnostics-buffer*
    'rows diagnostics--rows
    'key (lambda (buf e)
           (string-append (plist-get e 'buf) ":"
                          (number->string (plist-get e 'start)) ":"
                          (plist-get e 'msg)))
    'columns (lambda (buf)
               (list (list "sev" 7)
                     (list "buffer" 28)
                     (list "line" 5 'right)
                     (list "message" #f)))
    'cells (lambda (buf e)
             (list (diagnostics--severity-name (plist-get e 'sev))
                   (buffer-short-label (plist-get e 'buf))
                   (number->string (plist-get e 'line))
                   (plist-get e 'msg)))
    'title (lambda (buf) "Diagnostics")
    'noun "diagnostic"
    'preview (lambda (buf e) (diagnostics--visit e #f))
    'keys '(("RET" "diagnostics-visit")
            ("g" "diagnostics-refresh")
            ("q" "quit-window"))))

(define-command "diagnostics-visit" "Visit the diagnostic on this row"
  (lambda ()
    (let ((e (list-current (current-buffer))))
      (when e (diagnostics--visit e #t))))
  'modes '(diagnostics-mode))

(define-command "diagnostics-refresh" "Refresh the diagnostics list"
  (lambda () (list-refresh! *diagnostics-buffer*))
  'modes '(diagnostics-mode))

(define-command "diagnostics-list" "List the problems in every open buffer"
  (lambda () (list-mode-show! "diagnostics-mode")))

(public! 'diagnostics-set!
  "(diagnostics-set! BUF DIAGNOSTICS) — show a checker's findings in BUF, in place of the last ones; each is a plist of 'startByte 'endByte 'severity (1 error to 4 hint) 'message")
