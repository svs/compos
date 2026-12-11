;;; dismiss.scm --- child-first dismissal and reading surfaces.

;;; The parent and its children are the owner kind of the buffer's
;;; relations (buffer-relations.scm): buffer-parent and buffer-children
;;; read them, and buffer-relations unlinks them on kill and on rename.

(require 'buffer-relations)

(domain! 'windows)
(effects! '(read))

(define (dismiss--descendants buf)
  (fold (lambda (out child)
          (append out (dismiss--descendants child) (list child)))
        '() (buffer-children buf)))

;; Read the normal maps without our q wrapper. The actual fallback command
;; is resolved again with key-binding at dispatch, so remaps remain effective.
(define (dismiss--normal-command buf)
  (let loop ((maps (buffer-keymaps buf)))
    (cond ((null? maps) #f)
          ((equal? (car maps) "dismiss-mode-map") (loop (cdr maps)))
          (else
            (let ((cmd (keymap-lookup (car maps) "q")))
              (if cmd cmd (loop (cdr maps))))))))

;; The table a prompt stands in front of is part of the prompt, not a
;; thing to read: C-x b is the minibuffer's own form. It is read-only and
;; its mode gives it q, which is what a reading surface is made of, so
;; the test above lets it through and the reader gets a Reading bar and a
;; q that means nothing. The prompt takes the whole surface away.
(define (dismiss--prompt-surface? buf)
  (equal? buf *mb-list-buffer*))

(define (dismiss--declared-mode? buf)
  (eq? (mode-inherited (buffer-local-value 'mode-name buf) 'dismissible) #t))

;; A mode that puts 'dismissible 'never keeps plain buffers: no child-first q.
(define (dismiss--refused-mode? buf)
  (eq? (mode-inherited (buffer-local-value 'mode-name buf) 'dismissible) 'never))

(define (buffer-dismissible? buf)
  ;; a peek dismisses with q whatever the buffer is (peek.scm)
  (or (and (boundp 'peek-buffer) (string? buf) (equal? buf (peek-buffer)))
      (buffer--dismissible? buf)))

(define (buffer--dismissible? buf)
  (and (buffer-known? buf) (buffer-read-only? buf)
       (not (minibuffer-buffer? buf))
       (not (dismiss--prompt-surface? buf))
       (let ((cmd (dismiss--normal-command buf)))
         ;; a parent or a child always dismisses; a refusing mode only
         ;; drops the guess that a read-only page wants it
         (or (buffer-parent buf) (pair? (buffer-children buf))
             (and (not (dismiss--refused-mode? buf))
                  (or (dismiss--declared-mode? buf)
                      (member cmd '("quit-window" "dired-quit" "collect-quit"
                                    "switch-quit" "notmuch-back"
                                    "notmuch-quit"))))))
       #t))

(public! 'buffer-dismissible? "(buffer-dismissible? BUF) — whether BUF offers child-first q dismissal")

(effects! '(write display))

(define (buffer-child! parent child)
  (unless (and (buffer-known? parent) (buffer-known? child))
    (error "A buffer relationship needs two known buffers"))
  (when (or (equal? parent child) (member parent (dismiss--descendants child)))
    (error "A buffer cannot be its own descendant"))
  (let ((old (buffer-parent child)))
    (buffer-relate! child 'owner parent)
    (when (and old (not (equal? old parent))) (dismiss--sync! old)))
  (dismiss--sync! parent)
  (dismiss--sync! child)
  child)

;; The other half of buffer-child!: CHILD is its own from here, so the
;; parent's q leaves it alone. A detail that was kept says this
;; (packages/detail.scm).
(define (buffer-unchild! child)
  (let ((parent (buffer-parent child)))
    (buffer-relate! child 'owner #f)
    (when parent (dismiss--sync! parent))
    (dismiss--sync! child)
    child))

;; A reading surface hides its text cursor, but a mode that navigates by
;; point has to show where point stands: in browse-mode RET follows the
;; link at point, and n, p and TAB walk the links. Those modes get caret
;; browsing when they become dismissible, once per mode, so a later
;; M-x caret-browsing-mode is still the reader's answer. A read-only
;; file is browsed by point too, so it shows the caret in every mode.
(define *dismiss-caret-modes* '("browse-mode" "help-mode"))

(define (dismiss-keep-caret! mode)
  (unless (member mode *dismiss-caret-modes*)
    (set! *dismiss-caret-modes* (cons mode *dismiss-caret-modes*))))

(define (dismiss--caret-default! buf)
  (let ((mode (buffer-local-value 'mode-name buf)))
    (unless (equal? (buffer-local-value 'dismiss-caret-default buf) mode)
      (desktop-skip! buf 'dismiss-caret-default)
      (buffer-set-local! buf 'dismiss-caret-default mode)
      (when (and (or (member mode *dismiss-caret-modes*) (buffer-path buf))
                 (not (minor-mode-on? buf "caret-browsing-mode")))
        (enable-minor-mode! buf "caret-browsing-mode")))))

(define (dismiss--sync! buf)
  (when (buffer-exists? buf)
    (let ((on (buffer-dismissible? buf)))
      (desktop-skip! buf 'dismissible)
      (unless (equal? (buffer-local-value 'dismissible buf) on)
        (buffer-set-local! buf 'dismissible on))
      (when on (dismiss--caret-default! buf))
      (cond ((and on (not (minor-mode-on? buf "dismiss-mode")))
             (enable-minor-mode! buf "dismiss-mode"))
            ((and (not on)
                  (or (minor-mode-on? buf "dismiss-mode")
                      (member "dismiss-mode-map" (buffer-minor-maps buf))))
             (disable-minor-mode! buf "dismiss-mode"))))))

(define (dismiss-sync-visible!)
  (for-each (lambda (row) (dismiss--sync! (cadr row))) (window-list)))

(register-minor-mode! "dismiss-mode" (lambda (buf) #t) (lambda (buf) #t))
(minor-mode-keys! "dismiss-mode" '(("q" "dismiss-buffer")))

(register-minor-mode! "caret-browsing-mode" (lambda (buf) #t) (lambda (buf) #t))
(define-command "caret-browsing-mode" "Toggle the text cursor while reading a dismissible buffer"
  (lambda () (toggle-minor-mode! "caret-browsing-mode")))

;; Only descendants owned by this buffer participate. Prefer a visible
;; descendant in this frame, deepest first, before touching hidden children.
(define (dismiss--child-target buf)
  (if (eq? (mode-inherited (buffer-local-value 'mode-name buf) 'dismiss-children) 'never)
      #f
      (dismiss--child-target-of buf)))

;; A mode that puts 'dismiss-children 'never takes q for itself: its own
;; q runs even while it owns open children.
(define (dismiss--child-target-of buf)
  (let* ((shown (map cadr (window-list)))
         (all-shown (map cadr (window-list-all)))
         (children (filter (lambda (child)
                             (and (buffer-dismissible? child)
                                  (or (member child shown) (not (member child all-shown)))))
                           (dismiss--descendants buf))))
    (or (let loop ((rest children))
          (cond ((null? rest) #f)
                ((member (car rest) shown) (car rest))
                (else (loop (cdr rest)))))
        (and (pair? children) (car children)))))

;; Ownership chooses the child. Each destination's history chooses what
;; replaces it. Transient lists and buffers visible elsewhere remain valid.
(define (dismiss--close-child! child)
  (let ((focus (active-window))
        (parent (buffer-parent child)))
    (if (and (equal? (window-buffer (active-window)) child)
             (= (length (window-list)) 1)
             (null? (window-eligible-history (active-window)))
             (not parent))
        (begin (message "No previous buffer; this is the last window") #f)
    (if (and (buffer-path child) (buffer-modified? child))
        (begin (message "Buffer is modified — save it before dismissing") #f)
        (begin
          (for-each
            (lambda (row)
              (when (equal? (cadr row) child)
                (let* ((win (car row)) (rec (window-restore win))
                       ;; q goes back past the parent's other children: closing
                       ;; one mail must not bring up the mail opened before it
                       (past (if parent
                                 (filter (lambda (b) (not (equal? (buffer-parent b) parent)))
                                         (window-eligible-history win))
                                 (window-eligible-history win))))
                  (cond
                    ((equal? win (float-window)) (float-close!))
                    ((and (boundp 'sidebar-window?) (sidebar-window? win)
                          (boundp 'sidebar--release-window!))
                     (sidebar--release-window! win child))
                    ((and rec (equal? (car rec) 'window) (> (length (window-list)) 1))
                     (delete-window-id! win))
                    ((pair? past)
                      (window-set-buffer! win (car past))
                      (set-window-prev-buffers! win (cdr past)))
                    ((> (length (window-list)) 1) (delete-window-id! win))
                    ;; a window with no history of its own, a fresh frame's,
                    ;; still has the parent to go back to
                    (parent (window-set-buffer! win parent))
                    (else (message "No previous buffer; this is the last window")))
                  (set-window-restore! win #f))))
            (window-list))
          ;; A child displayed in another frame remains that frame's view.
          (unless (let loop ((rows (window-list-all)))
                    (and (pair? rows)
                         (or (equal? (cadr (car rows)) child) (loop (cdr rows)))))
            ;; Visible-first may close a child before its hidden descendants.
            ;; Keep those descendants reachable for the parent's next q.
            (when parent
              (for-each (lambda (grandchild) (buffer-child! parent grandchild))
                        (reverse (buffer-children child))))
            (buffer-kill! child))
          (when (window-exists? focus) (select-window! focus))
          (dismiss-sync-visible!)
          #t)))))

(define-command "dismiss-buffer" "Dismiss a child first, otherwise run this buffer's normal q action"
  (lambda ()
    (let* ((buf (current-buffer)) (child (dismiss--child-target buf)))
      (cond ((equal? (listing-preview-owner) buf) (listing-preview-hide!))
            ((and (boundp 'peek-buffer) (equal? (peek-buffer) buf)) (run-command "peek-quit"))
            (child (dismiss--close-child! child))
            ((and (buffer-parent buf) (buffer-dismissible? buf)) (dismiss--close-child! buf))
            (else
              ;; Resolve without our map, then put it back before calling.
              ;; The original command may kill BUF or replace its mode.
              (let ((maps (buffer-minor-maps buf)))
                (buffer-minor-maps! buf (remove (lambda (m) (equal? m "dismiss-mode-map")) maps))
                (let ((cmd (key-binding "q")))
                  (buffer-minor-maps! buf maps)
                  (when (and (string? cmd) (not (equal? cmd "dismiss-buffer")))
                    (run-command cmd))))))))
  'modes '(dismiss-mode))

(define (dismiss--after-mode! &rest args) (dismiss-sync-visible!))
(advice-add! 'set-mode! 'after 'dismiss-presentation 'dismiss--after-mode!)
(advice-add! 'buffer-set-read-only! 'after 'dismiss-presentation 'dismiss--after-mode!)
;; A prompt is not a reading surface, so the flag that makes one never
;; lands there. A mode setup that runs while a prompt is up takes the
;; prompt for the current buffer, and list-mode and collect-mode
;; both end in a read-only flag: that is how q and the Reading bar reached
;; a minibuffer. The mode is the whole test.
(advice-add! 'buffer-set-read-only! 'around 'minibuffer-never-read-only
  (lambda (next &rest args)
    (if (and (pair? args) (pair? (cdr args)) (cadr args)
             (minibuffer-buffer? (car args)))
        #f
        (apply next args))))
;; Every cause of a change already says so: a window shows a different
;; buffer, a mode is set, a read-only flag is flipped, a child is claimed
;; or released, a buffer is renamed or dismissed. A keystroke is not one
;; of them, so this does not run per command: asking every visible buffer
;; whether it is dismissible cost 19ms of every key, and the answer never
;; changed.
(add-hook! 'window-configuration-change-hook 'dismiss-sync-visible!)

(public! 'dismiss-keep-caret! "(dismiss-keep-caret! MODE) — MODE's dismissible buffers show the text cursor, because they navigate by point")
(public! 'buffer-child! "(buffer-child! PARENT CHILD) — register a child for child-first dismissal; reject ownership cycles")
(public! 'buffer-unchild! "(buffer-unchild! CHILD) — release CHILD from its parent, so the parent's q leaves it alone")
(public! 'dismiss-sync-visible! "(dismiss-sync-visible!) — rebuild dismissal cues and maps for visible buffers")

(dismiss-sync-visible!)
