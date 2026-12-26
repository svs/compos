;;; panes-board.scm --- the window lists: the model as a board, and the ring.
;;;
;;; The board: groups, their panes, the
;;; panes' windows, the windows' buffers. C-x w lists them. Two views: All,
;;; a section for every group as ibuffer has, and Group, this group's model. + zooms one
;;; level towards the row at point, - zooms back out; the verbs edit the model
;;; and the frame follows.
;;;
;;; The ring (M-x windows-list-ring, at the end): every window of the
;;; frame in one flat list, on screen and waiting.

(require 'panes-mode)
(require 'tabulated-list)

(domain! 'windows)
(effects! '(write display))

(define *panes-board-buffer* "*panes*")

;; one window list per group, a member of it like any buffer: the one shown
;; here, else the group's own, made the first time
(define (panes-board-buffer)
  (let ((here (current-buffer)) (g (frame-group)))
    (if (and here (buffer-derived-mode? here "panes-list-mode"))
        here
        (or (let ((hits (buffer-find (append '(modes ("panes-list-mode") awake #t)
                                                     (if g (list 'groups (list g)) '(ungrouped #t))))))
                  (and (pair? hits) (car hits)))
            (let loop ((n 1))
              (let ((name (if (= n 1) *panes-board-buffer* (string-append *panes-board-buffer* "<" (number->string n) ">"))))
                (if (buffer-known? name)
                    (loop (+ n 1))
                    (begin (buffer-create name)
                           (when g (buffer-move-to-group! name g))
                           (with-current-buffer name (lambda () (set-mode! "panes-list-mode")))
                           name))))))))

;; the model the board shows: the group's, else the frame read in
(define (panes-board-layout) (or (panes-layout) (panes-adopt)))

;; row ids: g|GROUP, p|GROUP|PANE, w|GROUP|KEY, b|GROUP|KEY|BUFFER
(define (panes-board--gs g) (if (symbol? g) (symbol->string g) g))
(define (panes-board--g s) (if (equal? s "none") 'none s))
(define (panes-board--id kind g &rest more)
  ;; a window key is a frame window id, a number
  (string-join (cons kind (cons (panes-board--gs g) (map (lambda (x) (if (number? x) (number->string x) x)) more))) "|"))
(define (panes-board--split id)
  ;; at most four parts: a buffer name may hold the separator itself
  (let ((ps (string-split id "|")))
    (if (> (length ps) 4)
        (append (list-head ps 3) (list (string-join (list-tail ps 3) "|")))
        ps)))

(define (panes-board-kind id) (car (panes-board--split id)))
(define (panes-board-group id) (panes-board--g (cadr (panes-board--split id))))
;; the pane id of a p row, the window key of a w or b row: a window key
;; is a frame window id, so it reads back as a number
(define (panes-board-key id)
  (let ((ps (panes-board--split id)))
    (and (> (length ps) 2)
         (let ((s (caddr ps))) (if (member (car ps) '("p" "c" "h")) s (or (string->number s) s))))))
(define (panes-board-buffer-of id) (let ((ps (panes-board--split id))) (and (> (length ps) 3) (cadddr ps))))

(define (panes-board-here-group) (panes--group-key))
(define panes-board--layouts-store #f)
(define panes-board--layouts '())
(define panes-board--panes '())
(define (panes-board-layout-of g)
  (let ((store (panes--store)))
    (unless (eq? store panes-board--layouts-store)
      (set! panes-board--layouts-store store)
      (set! panes-board--layouts '())
      (set! panes-board--panes '()))
    (let ((hit (assoc g panes-board--layouts)))
      (if hit
          (cadr hit)
          (let ((l (if (equal? g (panes-board-here-group)) (panes-board-layout) (panes-layout-of g))))
            (set! panes-board--layouts (cons (list g l) panes-board--layouts))
            l)))))
(public! 'panes-board-layout-of "(panes-board-layout-of GROUP) — the panes layout of GROUP, cached for one draw")
(catalog-meta! 'function "panes-board-layout-of" 'domain 'windows 'effects '(read))
(define (panes-board-row-layout id) (panes-board-layout-of (panes-board-group id)))

(define (panes-board-pane-of id)
  (let ((kind (panes-board-kind id)))
    (cond ((equal? kind "p") (panes-board-key id))
          ;; panes-pane-of normalizes and walks the whole tree, ~2 ms; a row asks
          ;; several times a draw, so remember it as long as the layouts are
          ((member kind '("w" "b"))
           (let* ((l (panes-board-row-layout id)) (at (list (panes-board-group id) (panes-board-key id)))
                  (hit (assoc at panes-board--panes)))
             (if hit
                 (cadr hit)
                 (let ((pid (and l (panes-pane-of l (panes-board-key id)))))
                   (set! panes-board--panes (cons (list at pid) panes-board--panes))
                   pid))))
          (else #f))))

(define (panes-board-view buf) (or (buffer-local-value 'panes-board-view buf) 'all))
(define (panes-board-root buf) (buffer-local-value 'panes-board-root buf))

;; every group, as ibuffer lists them: this one first, then the rest most
;; recent first; a group with no model yet is a heading with nothing under it
(define (panes-board--groups)
  (let* ((here (panes-board-here-group))
         (all (append (group-ids-mru-all)
                      (filter (lambda (g) (panes-layout-of g)) (map car (panes--store))))))
    (cons here (reverse (fold (lambda (acc g) (if (or (equal? g here) (member g acc)) acc (cons g acc))) '() all)))))

(define (panes-board--open? buf id) (and (member id (or (buffer-local-value 'panes-board-open buf) '())) #t))
(define (panes-board--shut? buf id) (and (member id (or (buffer-local-value 'panes-board-shut buf) '())) #t))

(define (panes-board--toggle! buf var x)
  (let ((xs (or (buffer-local-value var buf) '())))
    (buffer-set-local! buf var (if (member x xs) (filter (lambda (y) (not (equal? y x))) xs) (cons x xs)))))

(define (panes-board--window-rows buf g l k force)
  (let ((id (panes-board--id "w" g k)))
    (cons id (if (or force (panes-board--open? buf id))
                 (map (lambda (b) (panes-board--id "b" g k b)) (panes-window-buffers l k))
                 '()))))

(define (panes-board--pane-rows buf g l pid force)
  (let ((id (panes-board--id "p" g pid)))
    (cons id (if (and (not force) (panes-board--shut? buf id))
                 '()
                 (apply append (map (lambda (k) (panes-board--window-rows buf g l k #f))
                                    (panes-pane-keys l pid)))))))

(define (panes-board--group-rows buf g)
  (let ((l (panes-board-layout-of g)))
    (if (not l)
        '()
        (append (apply append (map (lambda (c) (panes-board--column-rows buf g l c #f)) (panes-columns l)))
                (panes-board--float-rows g)
                ;; the hidden panes wait after the row, the last hidden first
                (map (lambda (p) (panes-board--id "h" g (plist-get p 'id))) (panes-hidden l))))))

;; a column of stacked panes is a row of its own, its panes under it; a
;; column of one pane is that pane's row. Its key is its top pane's id
(define (panes-board--column-rows buf g l col force)
  (if (null? (cdr col))
      (panes-board--pane-rows buf g l (plist-get (car col) 'id) force)
      (let ((id (panes-board--id "c" g (plist-get (car col) 'id))))
        (cons id (if (and (not force) (panes-board--shut? buf id))
                     '()
                     (apply append (map (lambda (p) (panes-board--pane-rows buf g l (plist-get p 'id) #f)) col)))))))

(define (panes-board--column-of l pid)
  (and l pid (find (lambda (c) (member pid (map (lambda (p) (plist-get p 'id)) c))) (panes-columns l))))

(define (panes-board--stacked? l pid)
  (let ((c (panes-board--column-of l pid))) (and c (pair? (cdr c)))))

(define (panes-board--column-row id)
  ;; the column row above a pane, window or buffer row, or #f
  (let* ((l (panes-board-row-layout id))
         (pid (and (member (panes-board-kind id) '("p" "w" "b")) (panes-board-pane-of id))))
    (and (panes-board--stacked? l pid)
         (panes-board--id "c" (panes-board-group id) (plist-get (car (panes-board--column-of l pid)) 'id)))))

(define (panes-board--float-rows g)
  ;; the floating preview is its own entry: a window of the frame, in no pane
  (let ((w (and (equal? g (panes-board-here-group)) (boundp 'float-window) (float-window))))
    (if w (list (panes-board--id "f" g w)) '())))

(define (panes-board--root-valid? root)
  (let* ((kind (panes-board-kind root)) (l (panes-board-row-layout root)))
    (cond ((equal? kind "g") (and l #t))
          ((equal? kind "c") (and l (panes-board--stacked? l (panes-board-key root)) #t))
          ((equal? kind "p") (and l (panes-pane l (panes-board-key root)) #t))
          ((equal? kind "w") (and l (panes-window l (panes-board-key root)) #t))
          (else #f))))

;; the rows of the view, or of what it is zoomed to
(define (panes-board-ids buf)
  (let ((root (panes-board-root buf)))
    (cond ((and root (not (panes-board--root-valid? root)))
           ;; what it zoomed to is gone: back to the whole view
           (buffer-set-local! buf 'panes-board-root #f)
           (panes-board-ids buf))
          (root
           (let* ((kind (panes-board-kind root)) (g (panes-board-group root)) (l (panes-board-layout-of g)))
             (cond ((equal? kind "g") (cons root (panes-board--group-rows buf g)))
                   ((equal? kind "c") (panes-board--column-rows buf g l (panes-board--column-of l (panes-board-key root)) #t))
                   ((equal? kind "p") (panes-board--pane-rows buf g l (panes-board-key root) #t))
                   (else (panes-board--window-rows buf g l (panes-board-key root) #t)))))
          ((equal? (panes-board-view buf) 'all)
           (apply append
             (map (lambda (g)
                    (let ((id (panes-board--id "g" g)))
                      (cons id (if (panes-board--shut? buf id) '() (panes-board--group-rows buf g)))))
                  (panes-board--groups))))
          (else (panes-board--group-rows buf (panes-board-here-group))))))

;;; --- zoom ------------------------------------------------------------------------

;; the way from the top of the view down to a row: g p w. A buffer row's way
;; ends at its window
(define (panes-board--chain buf id)
  (let* ((kind (panes-board-kind id)) (g (panes-board-group id))
         (top (if (equal? (panes-board-view buf) 'all) (list (panes-board--id "g" g)) '()))
         (col (let ((c (panes-board--column-row id))) (if c (list c) '()))))
    (cond ((equal? kind "g") (list id))
          ((member kind '("c" "f")) (append top (list id)))
          ((equal? kind "p") (append top col (list id)))
          (else (let ((pid (panes-board-pane-of id)))
                  (append top col (if pid (list (panes-board--id "p" g pid)) '())
                          (list (panes-board--id "w" g (panes-board-key id)))))))))

;; one level below the root on the way to the row; a buffer row in a view not
;; zoomed at all goes straight to its window
(define (panes-board-zoom-target buf id)
  (let* ((chain (panes-board--chain buf id))
         (root (panes-board-root buf))
         (below (if root (let ((m (member root chain))) (and m (cdr m))) chain)))
    (cond ((and (equal? (panes-board-kind id) "b") (not root)) (car (reverse chain)))
          ((pair? below) (car below))
          (else #f))))

(define (panes-board-zoom-parent buf root)
  (let ((kind (panes-board-kind root)) (g (panes-board-group root)))
    (cond ((equal? kind "w") (let ((pid (panes-board-pane-of root))) (and pid (panes-board--id "p" g pid))))
          ((and (equal? kind "p") (panes-board--column-row root)) (panes-board--column-row root))
          ((member kind '("p" "c")) (and (equal? (panes-board-view buf) 'all) (panes-board--id "g" g)))
          (else #f))))

(define (panes-board--label id)
  (let ((kind (panes-board-kind id)) (l (panes-board-row-layout id)))
    (cond ((equal? kind "g") (let ((g (panes-board-group id))) (or (and (string? g) (group-name g)) "no group")))
          ((equal? kind "c") (let ((i (and l (panes--index-of #t (map (lambda (c) (equal? (plist-get (car c) 'id) (panes-board-key id))) (panes-columns l))))))
                                (if i (string-append "column " (number->string (+ 1 i))) "column")))
          ;; a row drawn after its pane went, from a list not yet refreshed, says pane
          ((equal? kind "p") (let ((i (and l (panes--index-of (panes-board-key id) (panes-pane-ids l)))))
                                (if i (string-append "pane " (number->string (+ 1 i))) "pane")))
          (else (let* ((k (panes-board-key id)) (h (panes-handle l k)))
                  ;; a name the user gave, else the model's mode: window-name works out
                  ;; every window's default name from the frame, ~7 ms a row
                  (or (and h (boundp 'window-given-name) (window-given-name h))
                      (let ((m (panes-board--short (panes-window-mode l k)))) (and (not (equal? m "")) m))
                      k))))))

;; the trail from the view down to the root, for the title
(define (panes-board-trail buf)
  (let loop ((r (panes-board-root buf)) (acc '()))
    (if (not r) acc (loop (panes-board-zoom-parent buf r) (cons (panes-board--label r) acc)))))

(define (panes-board--level id)
  ;; how deep a row sits in the whole tree; a stacked pane is one deeper
  (let* ((kind (panes-board-kind id))
         (s (if (and (member kind '("p" "w" "b")) (panes-board--column-row id)) 1 0)))
    (cond ((equal? kind "g") 0) ((member kind '("c" "f" "h")) 1) ((equal? kind "p") (+ 1 s)) ((equal? kind "w") (+ 2 s)) (else (+ 3 s)))))

(define panes-board--nbsp (list->string (list (integer->char 160))))

(define (panes-board--depth buf id)
  ;; how far in a row sits below the top of what is shown
  (let* ((root (panes-board-root buf))
         (top (cond (root (panes-board--level root))
                    ((equal? (panes-board-view buf) 'all) 0)
                    (else 1))))
    (max 0 (- (panes-board--level id) top))))

(define (panes-board--indent buf id)
  ;; two columns a level, in no-break spaces: the list cell collapses plain
  ;; leading spaces in the browser
  (let loop ((n (* 2 (panes-board--depth buf id))) (s ""))
    (if (<= n 0) s (loop (- n 1) (string-append s panes-board--nbsp)))))

(define (panes-board--pct share) (string-append (number->string (round (* 100 share))) "%"))

(define (panes-board--short mode)
  (let ((m (or mode "")))
    (if (string-suffix? "-mode" m) (substring m 0 (- (string-length m) 5)) m)))

(define (panes-board--share l col pid)
  ;; PID's height in a stacked COL, else COL's width; 0 when it is gone
  (let ((ci (and col (panes--index-of col (panes-columns l))))
        (ri (and col pid (panes--index-of pid (map (lambda (p) (plist-get p 'id)) col)))))
    (cond ((not ci) 0)
          ((and ri (pair? (cdr col))) (list-ref (panes-vshares col) ri))
          (else (let ((ws (panes-layout-shares l #t))) (if (< ci (length ws)) (list-ref ws ci) 0))))))

(define (panes-board-cells buf id)
  (let* ((kind (panes-board-kind id))
         (g (panes-board-group id))
         (here? (equal? g (panes-board-here-group)))
         (l (panes-board-layout-of g))
         (pad (panes-board--indent buf id)))
    (cond ((equal? kind "g")
           ;; a section heading, as ibuffer draws one
           (list (list (if (or (not l) (panes-board--shut? buf id)) "▸" "▾") (if here? "ok" "dim"))
                 (list (string-append pad (panes-board--label id)) "list-section-name")
                 (list (if here? "this group" "") "faint")
                 (list (if l
                           (string-append (number->string (length (panes-window-keys l))) " windows")
                           "no layout yet")
                       "dim")))
          ((equal? kind "f")
           (let* ((w (panes-board-key id)) (b (and (window-exists? w) (window-buffer w))))
             (list (list (if (equal? w (active-window)) "●" "◆") "ok")
                   (list (string-append pad "floating") (if (equal? w (active-window)) "accent" #f))
                   (list (if b (buffer-modeline-name b) "") "dim")
                   (list "preview" "faint"))))
          ((equal? kind "h")
           (let* ((p (find (lambda (p) (equal? (plist-get p 'id) (panes-board-key id))) (if l (panes-hidden l) '())))
                  (ws (if p (plist-get p 'windows) '()))
                  (front (and (pair? ws) (pair? (plist-get (car ws) 'buffers))
                              (panes--name (car (plist-get (car ws) 'buffers))))))
             (list (list "◌" "faint")
                   (list (string-append pad "hidden pane" (if front (string-append " · " front) "")) "faint")
                   (list "" #f)
                   (list (string-append (number->string (length ws)) " windows") "dim"))))
          ((not l) (list (list "" #f) (list id "faint") (list "" #f) (list "" #f)))
          ((equal? kind "c")
           (let* ((col (panes-board--column-of l (panes-board-key id)))
                  (me (and here? col (any (lambda (p) (any (lambda (k) (equal? (panes-handle l k) (active-window))) (panes-keys p))) col))))
             (list (list (if here? "■" "□") (if here? "ok" "faint"))
                   (list (string-append pad (if (panes-board--shut? buf id) "▸ " "▾ ") (panes-board--label id)) (if me "accent" #f))
                   (list (panes-board--pct (panes-board--share l col #f)) "faint")
                   (list (string-append (number->string (if col (length col) 0)) " panes") "dim"))))
          ((equal? kind "p")
           (let* ((pid (panes-board-key id))
                  (p (panes-pane l pid))
                  (col (panes-board--column-of l pid))
                  ;; as the frame draws it: a stacked pane's height in its column,
                  ;; else its column's width, the layout's shares included
                  (share (panes-board--share l col pid))
                  (me (and here? (any (lambda (k) (equal? (panes-handle l k) (active-window))) (panes-keys p)))))
             (list (list (if here? "■" "□") (if here? "ok" "faint"))
                   (list (string-append pad (if (panes-board--shut? buf id) "▸ " "▾ ") (panes-board--label id)) (if me "accent" #f))
                   (list (panes-board--pct share) "faint")
                   (list (let ((n (length (panes-keys p)))) (if (= n 0) "empty" (string-append (number->string n) " windows"))) "dim"))))
          ((equal? kind "w")
           (let* ((k (panes-board-key id))
                  (h (and here? (panes-handle l k)))
                  (on (and here? (member k (panes-top-windows l))))
                  (me (and h (equal? h (active-window)))))
             (list (list (cond (me "●") (on "■") (else "□")) (if on "ok" "faint"))
                   (list (string-append pad (if (or (panes-board--open? buf id) (equal? id (panes-board-root buf))) "▾ " "▸ ") (panes-board--label id)) (if me "accent" #f))
                   (list (panes-board--short (panes-window-mode l k)) "dim")
                   (list (string-append (number->string (length (panes-window-buffers l k))) " buffers") "faint"))))
          (else
            (let* ((k (panes-board-key id))
                   (b (panes-board-buffer-of id))
                   (top (equal? b (panes-window-buffer l k)))
                   (me (and top here? (equal? (panes-handle l k) (active-window)))))
              (list (list (if top "·" "") "faint")
                    (list (string-append pad (if (buffer-known? b) (buffer-modeline-name b) b)) (cond (me "accent") (top #f) (else "faint")))
                    (list (panes-board--short (panes--buffer-mode b)) "dim")
                    (list (if (and (buffer-known? b) (buffer-modified? b)) "modified" "") "faint")))))))

;; narrow, the name is the row: the mode column goes, and a name too long
;; gives up its "kind: " prefix before its end, never its middle
(define (panes-board-narrow-cells buf id)
  ;; narrow, the name is the row; a window row says how many buffers its fold holds
  (let* ((cells (panes-board-cells buf id))
         (name (nth 1 cells)))
    (list (nth 0 cells)
          (if (equal? (panes-board-kind id) "w")
              (let ((n (length (panes-window-buffers (panes-board-row-layout id) (panes-board-key id)))))
                (list (string-append (car name) " (" (number->string n) ")") (cadr name)))
              name))))

(define (panes-board--trim s w)
  (let loop ((i 0))
    (if (and (< i (string-length s)) (member (substring s i (+ i 1)) (list " " panes-board--nbsp "▸" "▾")))
        (loop (+ i 1))
        (let* ((lead (substring s 0 i))
               (parts (string-split (substring s i (string-length s)) ": ")))
          (list-fit (if (null? (cdr parts)) s (string-append lead "…" (string-join (cdr parts) ": ")))
                    w 'end)))))

(define (panes-board-refresh!) (list-refresh! (panes-board-buffer)))

;; edit the model with FN (layout id) -> layout, lay the frame out, redraw. Only
;; this group's model edits: another group's is drawn when that group is entered
(define (panes-board-edit! fn &optional row)
  (let ((id (or row (list-current (panes-board-buffer)))))
    (cond ((not id) (message "no row here"))
          ((not (equal? (panes-board-group id) (panes-board-here-group)))
           (message "That is another group's layout; enter the group to change it"))
          (else
            (let* ((l (panes-board-layout))
                   (next (fn l id)))
              (when (and next (not (equal? next l)))
                ;; the draw may hand the old window to the moved buffer,
                ;; so the focus comes back to the board, wherever it is now
                (let ((me (active-window)) (board (panes-board-buffer)))
                  (panes-apply! next)
                  (let ((w (window-showing board)))
                    (cond (w (select-window! w))
                          ((window-exists? me) (select-window! me))))))
              (panes-board-refresh!))))))

;;; --- the verbs -------------------------------------------------------------------

(define-command "panes-board-visit" "Show this window, or this buffer in its window, and go there"
  (lambda ()
    (let ((id (list-current (panes-board-buffer))))
      (cond ((not id) (message "no row here"))
            ((not (equal? (panes-board-group id) (panes-board-here-group)))
             (message "That window is in another group"))
            ((equal? (panes-board-kind id) "g") (message "This is the group you are in"))
            ((equal? (panes-board-kind id) "f")
             (let ((w (panes-board-key id)))
               (if (window-exists? w) (select-window! w) (message "The floating preview is gone"))))
            ((equal? (panes-board-kind id) "h")
             (panes-board-edit! (lambda (l id) (car (panes-restore-pane l (panes-board-key id))))))
            (else
              (let* ((l (panes-board-layout))
                     (kind (panes-board-kind id))
                     (key (if (member kind '("p" "c"))
                              (let ((ks (panes-pane-keys l (panes-board-key id)))) (and (pair? ks) (car ks)))
                              (panes-board-key id)))
                     ;; here: the pane the list stands in; the window takes its place
                     (me (panes-key-of-handle l (active-window)))
                     (pid (and me (panes-pane-of l me)))
                     (l (if (and me key (not (equal? me key))) (car (panes-pop l me)) l))
                     (moved (if (and pid key (panes-pane l pid))
                                (if (and (boundp 'pane-shift-merge-same-mode) (not pane-shift-merge-same-mode))
                                    (list (panes-move-window l key pid 0) key)
                                    (panes-move-window-to-pane l key pid))
                                (list l key)))
                     (l (car moved))
                     (key (cadr moved))
                     (next (cond ((not key) l)
                                 ((equal? kind "b") (panes-show l key (panes-board-buffer-of id)))
                                 (else (panes-raise l key)))))
                (when key
                  (let* ((applied (panes-apply! next))
                         (h (panes-handle applied key)))
                    (when (and h (window-exists? h)) (select-window! h)))))))))
  'modes '(panes-list-mode))

;; move the window on this row one pane over, on top of that pane's windows; a
;; pane row moves the pane. At the edge a window takes a new pane while there is room
(define (panes-board-shift! dir)
  (panes-board-edit!
    (lambda (l id)
      (let ((kind (panes-board-kind id)))
        (cond ((member kind '("g" "h")) l)
              ((member kind '("p" "c")) (panes-move-column l (panes-board-key id) dir))
              (else
                (let* ((key (panes-board-key id))
                       (from (panes-pane-of l key))
                       (ids (panes-pane-ids l))
                       (i (+ dir (panes--index-of from ids))))
                  (cond ((and (>= i 0) (< i (length ids)))
                         (if (and (boundp 'pane-shift-merge-same-mode) (not pane-shift-merge-same-mode))
                             (panes-move-window l key (list-ref ids i))
                             (car (panes-move-window-to-pane l key (list-ref ids i)))))
                        ((not (panes-under-capacity? l)) (message "no pane that way") l)
                        (else
                          (let ((added (panes-add-pane l (if (< i 0) 0 (length ids)))))
                            (panes-move-window (car added) key (cadr added))))))))))))

(define-command "panes-board-left" "Move this window to the pane on its left; a pane row moves the pane"
  (lambda () (panes-board-shift! -1)))
(define-command "panes-board-right" "Move this window to the pane on its right; a pane row moves the pane"
  (lambda () (panes-board-shift! 1)))

(define (panes-board-move-targets l id)
  "Destination keys for the window or buffer row, excluding its current home."
  (let ((kind (panes-board-kind id)) (key (panes-board-key id)))
    (cond ((equal? kind "w")
           (filter (lambda (p) (not (equal? p (panes-pane-of l key)))) (panes-pane-ids l)))
          ((equal? kind "b")
           (filter (lambda (k) (not (equal? k key))) (panes-window-keys l)))
          (else '()))))

(define (panes-board-move-row l id target)
  "Move one row, or leave the layout unchanged when its source or target is stale."
  (let ((kind (panes-board-kind id)) (key (panes-board-key id)))
    (if (and (panes-window l key) (member target (panes-board-move-targets l id)))
        (cond ((equal? kind "w")
               (if (and (boundp 'pane-shift-merge-same-mode) (not pane-shift-merge-same-mode))
                   (panes-move-window l key target)
                   (car (panes-move-window-to-pane l key target))))
              ((and (equal? kind "b")
                    (member (panes-board-buffer-of id) (panes-window-buffers l key)))
               (panes-move-buffer l (panes-board-buffer-of id) target))
              (else l))
        l)))

(define-command "panes-board-move" "Move this window to a pane, or this buffer to a window"
  (lambda ()
    (let* ((id (list-current (panes-board-buffer)))
           (g (and id (panes-board-group id))))
      (cond ((not id) (message "no row here"))
            ((not (equal? g (panes-board-here-group)))
             (message "That is another group's layout; enter the group to change it"))
            ((not (member (panes-board-kind id) '("w" "b")))
             (message "Choose a window or buffer row to move"))
            (else
              (let* ((l (panes-board-layout))
                     (window? (equal? (panes-board-kind id) "w"))
                     (rows (map
                             (lambda (key)
                               (let* ((pid (if window? key (panes-pane-of l key)))
                                      (n (+ 1 (panes--index-of pid (panes-pane-ids l)))))
                                 (list (string-append "Pane " (number->string n)
                                         (if window? "" (string-append " / " (or (panes-window-buffer l key) "empty")))
                                         " [" key "]") key)))
                             (panes-board-move-targets l id))))
                (if (null? rows)
                    (message "No destination available")
                    (completing-read (if window? "Move window to pane: " "Move buffer to window: ")
                      (map car rows)
                      (lambda (choice)
                        (let ((row (assoc choice rows)))
                          (when row
                            (panes-board-edit!
                              (lambda (current source) (panes-board-move-row current source (cadr row))) id))))
                      'require-match #t)))))))
  'modes '(panes-list-mode))

(define-command "panes-board-close"
  "Close this window (its buffers stay open), take this buffer out of its window, or remove this pane"
  (lambda ()
    (let ((id (list-current (panes-board-buffer))))
      ;; the floating preview closes as a preview does; no layout changes
      (if (and id (equal? (panes-board-kind id) "f"))
          (begin (if (preview-slot) (preview-end #f) (float-close!)) (panes-board-refresh!))
          (panes-board-close--pane!))))
  'modes '(panes-list-mode))

(define (panes-board-close--pane!)
    (panes-board-edit!
      (lambda (l id)
        (let ((kind (panes-board-kind id)))
          (cond ((member kind '("g" "c")) l)
                ((equal? kind "p") (panes-remove-pane l (panes-board-key id)))
                ;; a hidden pane is forgotten; its buffers stay open
                ((equal? kind "h")
                 (panes--put l 'hidden (filter (lambda (p) (not (equal? (plist-get p 'id) (panes-board-key id)))) (panes-hidden l))))
                ((equal? kind "w") (panes-remove-window l (panes-board-key id)))
                (else
                  (let* ((key (panes-board-key id)) (b (panes-board-buffer-of id))
                         (left (panes--without b (panes-window-buffers l key))))
                    (if (null? left) (panes-remove-window l key) (panes-set-buffers l key left)))))))))

(define-command "panes-board-add-pane" "Add an empty pane after the pane on this row"
  (lambda ()
    (panes-board-edit! (lambda (l id) (car (panes-add-empty-pane l (panes-board-pane-of id))))))
  'modes '(panes-list-mode))

(define-command "panes-board-kill" "Kill the buffer on this row"
  (lambda ()
    (let ((id (list-current (panes-board-buffer))))
      (if (and id (equal? (panes-board-kind id) "b"))
          (kill-buffer-confirm! (panes-board-buffer-of id) (lambda (done) (panes-board-refresh!)))
          (message "K on a buffer row kills it"))))
  'modes '(panes-list-mode))

(define-command "panes-board-consolidate" "Give every mode one window"
  (lambda ()
    (panes-board-edit! (lambda (l id) (panes-consolidate l panes--buffer-mode))))
  'modes '(panes-list-mode))

(define (panes-board-resize! factor)
  (panes-board-edit!
    (lambda (l id)
      (let* ((pid (panes-board-pane-of id))
             (p (and pid (panes-pane l pid)))
             (share (and p (let ((s (plist-get p 'share))) (if (and (number? s) (> s 0)) s 1)))))
        (if p (panes-set-share l pid (* share factor)) l)))))

(define-command "panes-board-wider" "Give this pane more of the width" (lambda () (panes-board-resize! 1.25))
  'modes '(panes-list-mode))
(define-command "panes-board-narrower" "Give this pane less of the width" (lambda () (panes-board-resize! 0.8))
  'modes '(panes-list-mode))
(define-command "panes-board-equalize" "Every pane an equal share"
  (lambda () (panes-board-edit! (lambda (l id) (panes-equalize l))))
  'modes '(panes-list-mode))
(define-command "panes-board-refresh" "Redraw the board" (lambda () (panes-board-refresh!))
  'modes '(panes-list-mode))

(define-command "panes-board-fold" "Fold or unfold the group, pane or window on this row"
  (lambda ()
    (let* ((buf (panes-board-buffer))
           (id (list-current buf)))
      (when id
        (let ((kind (panes-board-kind id)))
          (cond ((member kind '("g" "c" "p")) (panes-board--toggle! buf 'panes-board-shut id))
                ((equal? kind "w") (panes-board--toggle! buf 'panes-board-open id))
                (else (panes-board--toggle! buf 'panes-board-open (panes-board--id "w" (panes-board-group id) (panes-board-key id))))))
        (panes-board-refresh!))))
  'modes '(panes-list-mode))

(define-command "panes-board-fold-all" "Fold every row below the top level of the zoom, or unfold them all when some are folded"
  (lambda ()
    (let* ((buf (panes-board-buffer))
           (ids (panes-board-ids buf))
           (body (if (panes-board-root buf) (cdr ids) ids))
           (top (if (pair? body) (apply min (map panes-board--level body)) 0))
           (below? (any (lambda (id) (> (panes-board--level id) top)) body)))
      (if below?
          (begin
            (buffer-set-local! buf 'panes-board-open '())
            (buffer-set-local! buf 'panes-board-shut
              (filter (lambda (id) (member (panes-board-kind id) '("g" "c" "p")))
                      (filter (lambda (id) (= (panes-board--level id) top)) body))))
          (begin
            (buffer-set-local! buf 'panes-board-shut '())
            (buffer-set-local! buf 'panes-board-open
              (apply append
                (map (lambda (g) (let ((l (panes-board-layout-of g)))
                                   (if l (map (lambda (k) (panes-board--id "w" g k)) (panes-window-keys l)) '())))
                     (panes-board--groups))))))
      (panes-board-refresh!)))
  'modes '(panes-list-mode))

(define (panes-board--rezoom! buf root keep)
  ;; the row KEEP stays under the cursor when it is still shown
  (buffer-set-local! buf 'panes-board-root root)
  (when keep (buffer-set-local! buf 'list-selection-key keep))
  (list-refresh! buf))

(define-command "panes-board-zoom-in" "Zoom one level towards this row: a pane, a window"
  (lambda ()
    (let* ((buf (panes-board-buffer))
           (id (list-current buf))
           (target (and id (panes-board-zoom-target buf id))))
      (if target
          (panes-board--rezoom! buf target id)
          (message "Zoomed in as far as it goes"))))
  'modes '(panes-list-mode))

(define-command "panes-board-zoom-out" "Zoom back out one level"
  (lambda ()
    (let* ((buf (panes-board-buffer))
           (root (panes-board-root buf)))
      (if root
          (panes-board--rezoom! buf (panes-board-zoom-parent buf root) root)
          (message "Zoomed out as far as it goes"))))
  'modes '(panes-list-mode))

(define (panes-board--set-view! buf view)
  (buffer-set-local! buf 'panes-board-view view)
  (buffer-set-local! buf 'panes-board-root #f)
  (list-refresh! buf))

(define-command "panes-board-next-group" "Go to the next group's heading"
  (lambda () (list-move-section! (panes-board-buffer) 1))
  'modes '(panes-list-mode))
(define-command "panes-board-previous-group" "Go to the previous group's heading"
  (lambda () (list-move-section! (panes-board-buffer) -1))
  'modes '(panes-list-mode))

(define (panes-board--header-tabs buf)
  (let ((v (panes-board-view buf)))
    (list (list (list "panes-board-view:all" "All" (equal? v 'all) "a")
                (list "panes-board-view:group" "Group" (equal? v 'group) "g"))
          "panes-board-view-next" "panes-board-view-next"
          'class "panes-board-tabs")))

(add-hook! (list 'block-click 'panes-board-tabs)
  (lambda (buf id)
    (cond ((equal? id "panes-board-view:all") (panes-board--set-view! buf 'all) #t)
          ((equal? id "panes-board-view:group") (panes-board--set-view! buf 'group) #t)
          (else #f))))

(define-command "panes-board-view-next" "Switch between the views: All, Group"
  (lambda () (let ((buf (panes-board-buffer)))
               (panes-board--set-view! buf (if (equal? (panes-board-view buf) 'all) 'group 'all))))
  'modes '(panes-list-mode))

(define-list-mode! "panes-list-mode"
  (list
    'doc (string-append
           "The windows as the model holds them, one section for every group, as ibuffer has: this group first, then the rest most recent first. `<left>`/`<right>` switch to Group, this group's panes alone, and back to All. `n`/`p` go from group to group. "
           "A pane holds windows (■ on screen, ● the one you are in, □ behind) and a window its buffers (· the one it shows). A hidden pane (◌) waits after the row with its windows: `RET` brings it back, `k` forgets it. "
           "`+` zooms one level towards the row: a pane, then a window; on a buffer row it zooms to its window. `-` zooms back out. "
           "`<left>`/`<right>` switch the view. `TAB` folds a row, `S-TAB` every window. `RET` goes there, `m` moves a window to a pane or a buffer to a window, `k` closes a window or takes a buffer out of one, `K` kills a buffer, `c` gives every mode one window, `a` adds an empty pane, `{`/`}` resize a pane, `=` equalizes.")
    'buffer *panes-board-buffer*
    'header-tabs panes-board--header-tabs
    'rows panes-board-ids
    'section? (lambda (buf id) (equal? (panes-board-kind id) "g"))
    'layouts (list (list 'name 'wide 'min-cols 70
                         'columns (lambda (buf) (list (list "" 2) (list "what" 38) (list "mode" 16) (list "" #f)))
                         'cells panes-board-cells)
                   (list 'name 'narrow 'default #t
                         'columns (lambda (buf) (list (list "" 2) (list "what" #f 'left panes-board--trim)))
                         'cells panes-board-narrow-cells))
    'cells panes-board-cells
    'title (lambda (buf) (string-join (cons (if (equal? (panes-board-view buf) 'all) "Panes · All" "Panes · Group")
                                            (panes-board-trail buf))
                                      " › "))
    'meta (lambda (buf) (let ((l (panes-board-layout)))
                          (string-append (number->string (panes-pane-count l)) " panes, "
                                         (number->string (length (panes-window-keys l))) " windows here")))
    'total (lambda (buf) (length (list-source-entries buf)))
    'no-marks #t
    'local-filter #t
    'footer (lambda (buf)
              '(("RET" "go") ("+/-" "zoom") ("<left>/<right>" "view") ("n/p" "group") ("TAB" "fold") ("k" "close")
                ("K" "kill") ("m" "move") ("a" "add pane") ("c" "consolidate") ("{/}" "resize") ("q" "quit")))
    'keys '(("RET" "panes-board-visit") ("+" "panes-board-zoom-in") ("-" "panes-board-zoom-out")
            ("<left>" "panes-board-view-next") ("<right>" "panes-board-view-next")
            ("TAB" "panes-board-fold") ("S-TAB" "panes-board-fold-all")
            ("n" "panes-board-next-group") ("p" "panes-board-previous-group") ("M-n" "panes-board-next-group") ("M-p" "panes-board-previous-group")
            ("m" "panes-board-move") ("k" "panes-board-close") ("K" "panes-board-kill") ("a" "panes-board-add-pane") ("c" "panes-board-consolidate")
            ("}" "panes-board-wider") ("{" "panes-board-narrower") ("=" "panes-board-equalize")
            ("g" "panes-board-refresh") ("q" "quit-window"))))

;; the list opened on VIEW, zoomed to ROOT (#f: the whole view)
(define (panes-board-open! view root)
  (let ((buf (panes-board-buffer))
        (here (and (panes-layout) (panes-key-of-handle (panes-layout) (active-window)))))
    (buffer-create buf)
    ;; the view and root first: the mode draws the rows when it starts, and
    ;; a root left from an older model is not a row it can draw
    (buffer-set-local! buf 'panes-board-view view)
    (buffer-set-local! buf 'panes-board-root root)
    ;; a board already in its mode draws once, below; set-mode! would draw too
    (unless (buffer-derived-mode? buf "panes-list-mode")
      (with-current-buffer buf (lambda () (set-mode! "panes-list-mode"))))
    ;; a buffer like any other: it opens in this window, and q goes back
    (switch-to-buffer! buf)
    (list-refresh! buf)
    ;; drawn on the frame as it is now: the follow after this command has nothing to add
    (set! panes-board--drawn (panes-board--key))
    ;; the list opens on the window you are in
    (let ((i (and here (list-index-of buf (list-entries buf) (panes-board--id "w" (panes-board-here-group) here)))))
      (when i (list-goto-index! buf i)))
    buf))

(define-command "panes-list" "List this group's panes and their windows; - zooms out to every group, + zooms in, <left>/<right> switch to Group"
  (lambda () (panes-board-open! 'all (panes-board--id "g" (panes-board-here-group)))))

;; the board follows the frame while it is on screen
(define panes-board--drawn #f)
(define (panes-board--key)
  (list (selected-frame) (panes--group-key) (active-window) (window-list) (frame-local 'panes-layouts)))
(define (panes-board-follow!)
  ;; the board is a projection of the models, the group and the focus: a
  ;; window change that moved none of them draws nothing (a draw is ~70 ms).
  ;; Only a board the frame shows follows; this runs on every window change,
  ;; so it reads the shown windows, never every buffer, and makes no board.
  (let ((board (find (lambda (b) (and (string? b) (buffer-derived-mode? b "panes-list-mode")))
                     (map (lambda (w) (window-buffer (car w))) (window-list)))))
    (when board
      (let ((key (panes-board--key)))
        (unless (equal? key panes-board--drawn)
          (set! panes-board--drawn key)
          (list-refresh! board))))))
(add-hook! 'window-state-change-hook 'panes-board-follow!)

;;; The flat window list. M-x windows-list-ring opens *windows*: the windows of the
;;; selected frame in ring order, the ones on screen filled, the ones
;;; waiting off it hollow. RET goes to one, k closes it, c consolidates
;;; from it, r names it.

(domain! 'windows)
(effects! '(write display))

(define *windows-list-buffer* "*windows*")

(defface! 'win-on 'fg "#2e6b45" 'weight "600")
(defface! 'win-off 'fg "#8a857a")
(defface! 'win-name 'fg "#26356b" 'weight "600")

(define (windows-list-ids buf)
  ;; the windows on screen first, left to right; then the waiting ones
  ;; the sidebar, a window no pane holds, comes first
  (let ((side (and (boundp 'sidebar-window) (sidebar-window))))
    (map number->string (append (if side (list side) '()) (layout-pane-windows) (layout-hidden-windows)))))

(define (windows-list-window id)
  (let ((win (string->number id)))
    (and win (or (window-exists? win) (assoc win (panes-waiting-windows))) win)))

(define (windows-list-pane win)
  (if (and win (boundp 'sidebar-window) (equal? win (sidebar-window)))
      "sidebar"
      (windows-list--pane win)))

(define (windows-list--pane win)
  (let* ((l (panes-layout))
         (k (and l win (panes-key-of-handle l win))))
    (or (and k (panes-pane-of l k)) "")))

(define (windows-list-narrow-cells buf id)
  (let ((cells (windows-list-cells buf id)))
    (list (nth 0 cells) (nth 1 cells) (nth 4 cells) (nth 5 cells))))

(define (windows-list-cells buf id)
  ;; ● the window you are in, ■ on screen, □ waiting behind its pane
  (let* ((win (windows-list-window id))
         (on (and win (or (member win (layout-pane-windows)) (window-outside-panes? win)) #t))
         (here (and win (equal? win (active-window))))
         (top (if win (or (window-buffer-any win) "") ""))
         (l (panes-layout))
         (more (cond ((not win) 0)
                     ((and l (panes-window l win)) (max 0 (- (length (panes-window-buffers l win)) 1)))
                     (else (length (window-prev-buffers win))))))
    (list (list (cond (here "●") (on "■") (else "□")) (if on "ok" "faint"))
          (list (if win (window-name win) "") #f)
          (list (windows-list-pane win) "faint")
          (list (if (equal? top "") "" (buffer-modeline-name top)) "faint")
          (list (let ((m (or (and win (mode-consolidate-window-mode win)) "")))
                  (if (string-suffix? "-mode" m) (substring m 0 (- (string-length m) 5)) m))
                "dim")
          (list (if win (number->string (+ 1 more)) "") "faint"))))

(define (windows-list-on-current fn)
  (let* ((id (list-current *windows-list-buffer*))
         (win (and id (windows-list-window id))))
    (if win (fn win) (message "no window on this line — g refreshes"))))

(define (windows-list-take! win)
  ;; the chosen window comes to the front of its pane and takes the focus
  (panes-raise-window! win))

;; { and } on a row: the sidebar changes its width, a window its pane's
;; share; the focus stays in the list
(define (panes-window-resize! win factor delta)
  (if (and (boundp 'sidebar-window) (equal? win (sidebar-window)))
      (sidebar-resize! delta)
      (let* ((l (panes-layout))
             (k (and l (panes-key-of-handle l win)))
             (pid (and k (panes-pane-of l k)))
             (p (and pid (panes-pane l pid))))
        (if (not p)
            (message "This window is in no pane")
            (let ((me (active-window))
                  (s (plist-get p 'share)))
              (panes-apply! (panes-set-share l pid (* (if (and (number? s) (> s 0)) s 1) factor)))
              (when (and (window-exists? me) (not (equal? me (active-window))))
                (select-window! me)))))))

(define (windows-list-resize! factor delta)
  (windows-list-on-current (lambda (win) (panes-window-resize! win factor delta))))

(define-command "windows-list-wider" "Make the window on this line wider: its pane, or the sidebar"
  (lambda () (windows-list-resize! 1.25 0.02))
  'modes '(windows-mode))
(define-command "windows-list-narrower" "Make the window on this line narrower: its pane, or the sidebar"
  (lambda () (windows-list-resize! 0.8 -0.02))
  'modes '(windows-mode))

;; } and { in the movement state (and the Layouts menu) resize the selected
;; window's pane, as they resize a row's window in the windows list.
(define-command "window-wider" "Make this window wider: its pane, or the sidebar"
  (lambda () (panes-window-resize! (active-window) 1.25 0.02)))
(define-command "window-narrower" "Make this window narrower: its pane, or the sidebar"
  (lambda () (panes-window-resize! (active-window) 0.8 -0.02)))
(define-key "movement-state-map" "}" "window-wider")
(define-key "movement-state-map" "{" "window-narrower")
(editing-neutral-commands! '("window-wider" "window-narrower"))

(define-command "windows-list-visit" "Show the window on this line in the list's pane"
  (lambda () (windows-list-on-current windows-list-take!))
  'modes '(windows-mode))

(define-command "windows-list-close" "Close the window on this line"
  (lambda ()
    (windows-list-on-current
      (lambda (win)
        (let* ((l (panes--ensure-layout!)) (k (panes-key-of-handle l win)))
          (when k (panes-apply! (panes-remove-window l k))))
        (list-refresh! *windows-list-buffer*))))
  'modes '(windows-mode))

(define-command "windows-list-consolidate"
  "Give every major mode one window, from the window on this line; visible panes keep their modes"
  (lambda ()
    (windows-list-on-current
      (lambda (win)
        (let ((list-win (active-window)))
          (begin
              ;; the panes model consolidates every window it holds, shown or not
              (when (member win (map car (window-list))) (select-window! win))
              (consolidate!))
          (when (window-exists? list-win) (select-window! list-win))
          (list-refresh! *windows-list-buffer*)))))
  'modes '(windows-mode))

(define-command "windows-list-refresh" "Redraw the window list"
  (lambda () (list-refresh! *windows-list-buffer*))
  'modes '(windows-mode))

(define-command "windows-list-rename" "Name the window on this line"
  (lambda ()
    (windows-list-on-current
      (lambda (win)
        (window-rename-prompt! win (lambda () (list-refresh! *windows-list-buffer*))))))
  'modes '(windows-mode))

(define-list-mode! "windows-mode"
  (list
    'doc (string-append
           "The windows of this frame, pane by pane, or in ring order without panes. ● is the window you are in, "
           "■ one on screen, □ one waiting behind its pane; the last column counts its buffers. `RET` shows the "
           "window in the list's pane, `k` closes it, `c` gives every major mode one window from the window on the line, `r` names the window, `{`/`}` resize it, the sidebar too.")
    'buffer *windows-list-buffer*
    'rows windows-list-ids
    ;; a narrow window keeps the mark, the name and the count; the pane and
    ;; the buffer it shows come back past 80 columns
    'layouts (list (list 'name 'wide
                         'min-cols 80
                         'columns (lambda (buf)
                                    (list (list "" 1) (list "window" 20) (list "pane" 7)
                                          (list "showing" 40) (list "mode" 18) (list "bufs" #f)))
                         'cells windows-list-cells)
                   (list 'name 'narrow
                         'default #t
                         'columns (lambda (buf) (list (list "" 1) (list "window" #f) (list "mode" 18) (list "bufs" 4)))
                         'cells windows-list-narrow-cells))
    'cells windows-list-cells
    'title (lambda (buf) "Windows")
    'meta (lambda (buf)
            (string-append (number->string (length (list-entries buf))) " windows"))
    'total (lambda (buf) (length (list-source-entries buf)))
    'no-marks #t
    'local-filter #t
    'footer (lambda (buf)
              '(("RET" "go") ("k" "close") ("{/}" "resize") ("c" "consolidate") ("r" "rename") ("/" "filter")
                ("g" "refresh") ("q" "quit")))
    'keys '(("RET" "windows-list-visit") ("k" "windows-list-close") ("}" "windows-list-wider") ("{" "windows-list-narrower") ("c" "windows-list-consolidate") ("r" "windows-list-rename")
            ("g" "windows-list-refresh") ("q" "quit-window"))))

(define-command "windows-list-ring"
  "List the windows of this frame's ring in one flat list, on screen and waiting"
  (lambda ()
    ;; a list that waits behind a pane comes to this one: popping to it
    ;; would leave it hidden in its own window
    (let ((waiting (find (lambda (w) (equal? (window-buffer-any w) *windows-list-buffer*))
                         (map car (panes-waiting-windows)))))
      (if waiting
          (begin (windows-list-take! waiting) (list-refresh! *windows-list-buffer*))
          ;; else it opens in this pane: popping lets display send it to another group's window
          (let ((buf *windows-list-buffer*))
            (buffer-create buf)
            (with-current-buffer buf (lambda () (set-mode! "windows-mode")))
            (window-set-buffer! (active-window) buf)
            (list-refresh! buf))))))

;; C-x w opens the board (panes-list above)
(define-key "ctl-x-map" "w" "panes-list")

;; The list follows the ring while it is on screen.
(define (windows-list-follow!)
  ;; only a list on screen follows: a window waiting behind a pane with
  ;; the list does not count as showing it
  (when (and (buffer-known? *windows-list-buffer*)
             (find (lambda (w) (equal? (cadr w) *windows-list-buffer*)) (window-list)))
    (list-refresh! *windows-list-buffer*)))

(add-hook! 'window-state-change-hook 'windows-list-follow!)
