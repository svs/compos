;;; ibuffer.scm --- ONE table for lists of buffers: filter, mark, act.
;;;
;;; C-x C-b and M-x ibuffer open *ibuffer*; C-x c and C-x C-c open
;;; *chat-list*, the same table over the chat buffers. The table shows one
;;; row per buffer under a heading per section. A section is a group, a
;;; mode, or a directory; `;` cycles the grouping. Inside a section the
;;; rows sort by name or by recency; `,` cycles the sort. TAB
;;; folds the section at point, and a folded heading stays as a row that
;;; carries its counts. A row shows a dot, the icon, the directory in dim
;;; and the name in the colour of its kind, and on the right the size,
;;; the mode, and the time since the buffer was last seen. The keys
;;; use the shared list keys: SPC marks, * marks all rows, and d flags
;;; for killing, x executes, u and U unmark, RET visits, g refreshes, and
;;; q quits. / narrows the table by name, mode, or path. RET takes you to
;;; the row's buffer where it lives: the frame enters the group that
;;; holds it, and the buffer takes a pane there. C-. acts on the row, or
;;; on the marks, with the verbs that have no key of their own.
;;;
;;; A VIEW is one table buffer with its own scope: *ibuffer* lists every
;;; workspace buffer, *chats* lists the chats. The window form is an
;;; ordinary buffer in an ordinary window; the minibuffer form (below)
;;; is a dock under the work. A view's mode takes the
;;; template's options and overrides the few that differ (ibuffer-mode-opts).
;;;
;;; A ROW KIND says what a row shows: a buffer, a chat, a file no buffer
;;; holds. The template asks the kind for the dot, the name, the size,
;;; the label under "mode", the age, the match text, and the face. A
;;; package registers its kind with ibuffer-kind!.
;;;
;;; The group buckets (ibuffer-group-buckets) serve the C-x b prompt too:
;;; the prompt is the same rows in the minibuffer, the table is the same
;;; rows in a window.

(require 'format)
(require 'window)
(require 'groups)

(domain! 'buffers)
(effects! '(read))

(defgroup 'buffers "Buffer lists and buffer management.")

(defcustom 'ibuffer-filter-delay-ms 300
  "Idle milliseconds before ibuffer and chat-list filtering. Transcript search waits another 100 ms."
  'group 'buffers 'type 'number)

(defcustom 'ibuffer-compact-cols 100
  "Below this width, ibuffer drops the group column."
  'group 'buffers 'type 'number)

(defcustom 'ibuffer-narrow-cols 64
  "Below this width, ibuffer shows the name and the age alone."
  'group 'buffers 'type 'number)

(defcustom 'ibuffer-default-sorting-mode 'name
  "The order of the rows inside a section: 'name, 'recent, or 'size."
  'group 'buffers 'type 'choice)

(defcustom 'ibuffer-default-grouping 'group
  "What a section is: 'group, 'mode, 'directory, or 'none for one flat list."
  'group 'buffers 'type 'choice)

(define *ibuffer-buffer* "*ibuffer*")

;; the sort modes and the groupings, in the order the toggles cycle
(define *ibuffer-sorts* '(name recent mode))
(define *ibuffer-groupings* '(group mode directory none))

;; A list mode built on this table may add a grouping of its own:
;; ((LIST-MODE NAME SECTIONS-FN DEFAULT?) ...). SECTIONS-FN takes the
;; view and its rows and answers the rows with their headings, as
;; ibuffer-section builds them.
(define *ibuffer-extra-groupings* (if (boundp '*ibuffer-extra-groupings*) *ibuffer-extra-groupings* '()))

(define (ibuffer-define-grouping! list-mode name sections-fn &optional default?)
  "(ibuffer-define-grouping! LIST-MODE NAME SECTIONS-FN [DEFAULT?]) -- views in LIST-MODE may group by NAME; SECTIONS-FN (BUF ROWS) builds the sections; DEFAULT? makes it the mode's first grouping"
  (set! *ibuffer-extra-groupings*
    (cons (list list-mode name sections-fn default?)
          (filter (lambda (g) (not (and (equal? (car g) list-mode) (equal? (cadr g) name))))
                  *ibuffer-extra-groupings*))))

(define (ibuffer-extra-groupings-of buf)
  (let ((mode (list-mode-of buf)))
    (filter (lambda (g) (equal? (car g) mode)) *ibuffer-extra-groupings*)))

(define (ibuffer-groupings-for buf)
  "the groupings view BUF cycles through: its list mode's own first"
  (append (map cadr (ibuffer-extra-groupings-of buf)) *ibuffer-groupings*))

(define (ibuffer-extra-sections-fn buf grouping)
  (let ((g (find (lambda (g) (equal? (cadr g) grouping)) (ibuffer-extra-groupings-of buf))))
    (and g (nth 2 g))))

(define (ibuffer-mode-default-grouping buf)
  (let ((g (find (lambda (g) (nth 3 g)) (ibuffer-extra-groupings-of buf))))
    (and g (cadr g))))

;; the tint under a marked row: a background alone, so the row's own
;; faces show through
(defface! 'ibuffer-marked 'bg "var(--list-marked-bg, color-mix(in srgb, var(--accent-fg, #7aa2f7) 22%, transparent))")

;; A section heading is a BAND, not a highlight on its own text. A face
;; paints the bytes it covers, and a heading's bytes stop where its name
;; does, so the tint stopped a third of the way across the table. A face
;; named row-* covering the start of a line puts its name on the whole
;; line instead (editor_live row_class), and the stylesheet paints the
;; line: the band reaches both edges whatever the heading says.
(define *list-section-row-face* "row-list-section")

;;; --- views --------------------------------------------------------------------
;;; A view is a table buffer. The registry names them, with the defaults
;;; the view wants when its buffer holds none. The tables survive a
;;; reload of this file: the registries keep what other packages put in.

(define *ibuffer-views*
  (if (boundp '*ibuffer-views*) *ibuffer-views* (list (list *ibuffer-buffer*))))

(define (ibuffer-view! buf &rest defaults)
  (set! *ibuffer-views*
    (cons (cons buf defaults)
          (filter (lambda (v) (not (equal? (car v) buf))) *ibuffer-views*))))

(define *ibuffer-view-modes*
  (if (boundp '*ibuffer-view-modes*) *ibuffer-view-modes* '("ibuffer-mode")))

;; a list mode built on this table (mode-list.scm): its buffers are views,
;; never rows, and its rows answer the verbs the way the table's do
(define (ibuffer-view-mode! mode)
  (unless (member mode *ibuffer-view-modes*)
    (set! *ibuffer-view-modes* (cons mode *ibuffer-view-modes*))
    (register-target-provider! mode ibuffer-target-at)))

(define (ibuffer-view? b)
  (and (string? b)
       (or (assoc b *ibuffer-views*)
           (member (buffer-local-value 'mode-name b) *ibuffer-view-modes*))
       #t))

(define (ibuffer-view-default buf key)
  (let ((v (assoc buf *ibuffer-views*)))
    (and v (pair? (cdr v)) (plist-get (cdr v) key))))

;; the view a command means: the table it runs in, else *ibuffer*
(define (ibuffer-view)
  (let ((b (current-buffer)))
    (if (ibuffer-view? b) b *ibuffer-buffer*)))

;;; --- row kinds ----------------------------------------------------------------
;;; A kind is (NAME PLIST). The plist holds fns of one row:
;;;   'when?     (b) -> #t            this kind owns the row
;;;   'dot       (b) -> CELL          the one-character state column
;;;   'icon      (b) -> string        the one-glyph icon column
;;;   'name      (b) -> (DIR BASE)    the name, its dim head and its base
;;;   'size      (b) -> number or #f  what the size column reads
;;;   'label     (b) -> string        the mode column, and the mode grouping key
;;;   'last      (b) -> string        the age label
;;;   'match     (b) -> string        what / reads beside the name
;;;   'face      (b) -> face          the colour of the name
;;;   'modified? (b) -> #t            counts under "modified"
;;; A kind answers the keys it cares about; the buffer kind answers the rest.

(define *ibuffer-kinds* (if (boundp '*ibuffer-kinds*) *ibuffer-kinds* '()))

(define (ibuffer-kind! name plist)
  (set! *ibuffer-kinds* (alist-put *ibuffer-kinds* name plist)))

;; a row with no buffer is a file
(define (ibuffer-row-kind* b)
  (let loop ((ks *ibuffer-kinds*))
    (cond ((null? ks) (if (buffer-known? b) 'buffer 'file))
          (((plist-get (cadr (car ks)) 'when?) b) (car (car ks)))
          (else (loop (cdr ks))))))

;; every cell of a row asks its kind, and each ask reads the buffer's
;; process. A fetch notes the kind of every row once; a draw reads the
;; note. A row the note does not hold (a section a view adds) is asked.
(define *ibuffer-kind-notes* '())

(define (ibuffer-buffer-kind b mode)
  ;; the kind of a known buffer whose mode is MODE: exact 'mode wins,
  ;; then a parent mode it derives from, then a 'buffers? predicate
  (or (let exact ((ks *ibuffer-kinds*))
        (cond ((null? ks) #f)
              ((and (plist-get (cadr (car ks)) 'mode)
                    (equal? (plist-get (cadr (car ks)) 'mode) mode))
               (car (car ks)))
              (else (exact (cdr ks)))))
      (let loop ((ks *ibuffer-kinds*))
        (if (null? ks)
            'buffer
            (let ((p (cadr (car ks))))
              (cond ((and (plist-get p 'mode) (derived-mode? mode (plist-get p 'mode)))
                     (car (car ks)))
                    ((and (plist-get p 'buffers?) ((plist-get p 'when?) b))
                     (car (car ks)))
                    (else (loop (cdr ks)))))))))
(define (ibuffer-page-size buf)
  (let* ((shown (filter (lambda (w) (equal? (nth 1 w) buf)) (window-list-all)))
         (rows (if (pair? shown) (window-rows (car (car shown))) (window-rows))))
    (max 20 (+ (or rows 0) 8))))

(define (ibuffer-note-kinds! rows)
  ;; every buffer's mode in one read; only a name that is no buffer asks
  ;; each kind's when?
  (let ((modes (if (pair? *ibuffer-source-rows*)
                   *ibuffer-source-rows*
                   (cadr (buffer-rows (list 'names (filter string? rows) 'hidden #t 'context-only #t
                                            'fields '(mode))))))
        ;; a mode's kind, decided once: a kind that asks when? of a buffer
        ;; ('buffers?) is decided a row at a time
        (by-mode '())
        (per-row? (pair? (filter (lambda (k) (plist-get (cadr k) 'buffers?)) *ibuffer-kinds*))))
    (set! *ibuffer-kind-notes*
          (map (lambda (b)
                 (let ((m (and (string? b) (assoc b modes))))
                   (list b (cond ((not m) (ibuffer-row-kind* b))
                                 (per-row? (ibuffer-buffer-kind b (cadr m)))
                                 (else (let ((hit (assoc (cadr m) by-mode)))
                                         (if hit
                                             (cadr hit)
                                             (let ((k (ibuffer-buffer-kind b (cadr m))))
                                               (set! by-mode (cons (list (cadr m) k) by-mode))
                                               k))))))))
               rows)))
  (ibuffer-note-locals! rows))

;; the same for the locals a kind's cells read: a kind names them with
;; ibuffer-prefetch-local!, and a fetch reads them for every row in one
;; snapshot, not one buffer-local a row. A row the note does not hold reads
;; the buffer itself.
(defvar '*ibuffer-row-local-keys* '())
(defvar '*ibuffer-row-locals* '())    ; ((BUF VALUE ...) ...), in key order

(define (ibuffer-prefetch-local! key)
  (unless (member key *ibuffer-row-local-keys*)
    (set! *ibuffer-row-local-keys* (append *ibuffer-row-local-keys* (list key)))))

(define *ibuffer-meta-db-key-map*
  '((id . id)
    (agent-slug . agent)
    (subagent-parent . subagent-parent)
    (chat-id . chat-id)
    (chat-log-size . chat-log-size)
    (chat-log-id . chat-log-id)
    (owner-parent . owner-parent)))

(define (ibuffer-note-locals! rows)
  (let ((names (filter string? rows)))
    (set! *ibuffer-row-locals*
          (if (or (null? *ibuffer-row-local-keys*) (null? names))
              '()
              (let* ((fields (map (lambda (k)
                                    (let ((m (assoc k *ibuffer-meta-db-key-map*)))
                                      (and m (cdr m))))
                                  *ibuffer-row-local-keys*)))
                (if (null? (filter (lambda (f) (not f)) fields))
                    (cadr (buffer-rows (list 'names names 'hidden #t 'context-only #t 'fields fields)))
                    (buffer-read-many names '() *ibuffer-row-local-keys*)))))))

(define (ibuffer-row-local b key)
  (let ((row (assoc b *ibuffer-row-locals*))
        (tail (member key *ibuffer-row-local-keys*)))
    (if (and row tail)
        (list-ref row (- (+ (length *ibuffer-row-local-keys*) 1) (length tail)))
        (buffer-local-value key b))))

(define (ibuffer-row-kind b)
  (let ((e (assoc b *ibuffer-kind-notes*)))
    (if e (cadr e) (ibuffer-row-kind* b))))

(define (ibuffer-kind-fn kind key)
  (let ((k (assoc kind *ibuffer-kinds*)))
    (and k (plist-get (cadr k) key))))

(define (ibuffer-ask b key default)
  (let ((f (ibuffer-kind-fn (ibuffer-row-kind b) key)))
    (if f (f b) (default b))))

;;; --- last seen ----------------------------------------------------------------
;;; The editor keeps an MRU order but no clock. The buffer itself carries
;;; the time it was last shown in the active window, as a local, so it
;;; survives a restart and a purge can read it without waking the buffer.

(define (ibuffer-note-seen! b) (buffer-note-seen! b))

(define (ibuffer--seen-hook!)
  (when (and (boundp 'active-window) (boundp 'window-buffer))
    (ibuffer-note-seen! (window-buffer (active-window)))))

(add-hook! 'window-configuration-change-hook 'ibuffer--seen-hook!)

(define (ibuffer-seen-at b) (buffer-last-seen b))

;; the age column; events-list, notifications and the chat list call this
;; name too, so it stays as the door to format-age
(define (ibuffer-age-label age) (format-age age))

(define (ibuffer-last-label b)
  (let ((t (ibuffer-seen-at b)))
    (format-age (and t (- (current-time) t)))))

;;; --- the buffer kind and the file kind ----------------------------------------

(define (ibuffer-short-mode b)
  (let* ((mode (or (buffer-local-value 'mode-name b) "Fundamental"))
         (n (string-length mode)))
    (if (and (> n 5) (string-suffix? "-mode" mode))
        (substring mode 0 (- n 5))
        mode)))

;; a mode family wears one colour: conversations and pages in accent,
;; text and code in ok, mail and terminals in warn
(define *ibuffer-mode-faces*
  '(("chat" "accent") ("browse" "accent") ("mcp-hub" "accent")
    ("doppler" "accent") ("agent" "accent")
    ("scheme" "ok") ("elixir" "ok") ("org" "ok") ("morg" "ok")
    ("markdown" "ok") ("dired" "ok") ("text" "ok")
    ("notmuch" "warn") ("notmuch-show" "warn") ("irc" "warn")
    ("erc" "warn") ("shell" "warn") ("term" "warn")))

(define (ibuffer-mode-family-face mode)
  (let ((e (assoc (if (string-suffix? "-mode" mode)
                      (substring mode 0 (- (string-length mode) 5)) mode) *ibuffer-mode-faces*)))
    (and e (cadr e))))

;; the abbreviated directory and the base name of a path; a directory's
;; path ends in a slash and has no base: it is all name
(define (ibuffer-split-path p)
  (let* ((parts (string-split p "/"))
         (base (car (reverse parts))))
    (if (equal? base "")
        (list "" p)
        (list (substring p 0 (- (string-length p) (string-length base))) base))))

;; the directory in front of a file buffer's name; a buffer with no file
;; is all base. The column trims the middle of a long path itself, so
;; the head of the directory and the whole name stay.
(define (ibuffer-row-name-parts b)
  (let ((p (buffer-path b)))
    (if p (ibuffer-split-path (abbreviate-file-name p)) (list "" b))))

(define (ibuffer-file-age b)
  ;; ignore-errors: a buffer without a file, or a file that went, has no age
  (let ((t (ignore-errors (lambda () (file-mtime b)))))
    (format-age (and (number? t) (- (current-time) t)))))

;; A row's colour says its state, never its identity. Two states earn a
;; mark: a file with edits nobody saved, and a buffer whose process runs.
;; Every other row wears the plain face, so the two that matter stand out.
(define (ibuffer-buffer-state b)
  (cond ((not (buffer-known? b)) #f)
        ((and (buffer-path b) (buffer-modified? b)) 'unsaved)
        ;; ignore-errors: the process may be gone
        ((ignore-errors (lambda () (process-running? b))) 'live)
        (else #f)))

(define (ibuffer-buffer-dot b)
  (let ((state (ibuffer-buffer-state b)))
    (cond ((equal? state 'unsaved) (list "●" "warn"))
          ((equal? state 'live) (list "▸" "ok"))
          (else ""))))

(define (ibuffer-buffer-name b)
  (if (buffer-known? b)
      (ibuffer-row-name-parts b)
      (ibuffer-split-path (abbreviate-file-name b))))

(define (ibuffer-buffer-size b) (and (buffer-known? b) (buffer-size b)))

(define (ibuffer-buffer-label b)
  (if (buffer-known? b) (or (buffer-local-value 'mode-name b) "Fundamental") "file"))

(define (ibuffer-buffer-last b)
  (if (buffer-known? b) (ibuffer-last-label b) (ibuffer-file-age b)))

(define (ibuffer-buffer-match b)
  (if (buffer-known? b)
      (string-append (or (buffer-local-value 'mode-name b) "Fundamental") " "
                     (or (buffer-path b) ""))
      "file"))

(define (ibuffer-buffer-face b)
  (cond ((not (buffer-known? b)) "dim")
        ((equal? (ibuffer-buffer-state b) 'unsaved) "warn")
        (else #f)))

;; what the counts mean by "modified": a file whose buffer holds edits
;; the disk does not have. A buffer with no file reports itself modified
;; from the moment it holds a character, and counting those said nothing.
(define (ibuffer-buffer-modified? b)
  (and (buffer-known? b) (buffer-path b) (buffer-modified? b) #t))

;;; --- what a row shows: the kind's answer, else the buffer's ------------------

(define (ibuffer-row-dot b) (ibuffer-ask b 'dot ibuffer-buffer-dot))
(define (ibuffer-row-name b) (ibuffer-ask b 'name ibuffer-buffer-name))
(define (ibuffer-row-size b) (ibuffer-ask b 'size ibuffer-buffer-size))
(define (ibuffer-row-label b) (ibuffer-ask b 'label ibuffer-buffer-label))
(define (ibuffer-row-last b) (ibuffer-ask b 'last ibuffer-buffer-last))
(define (ibuffer-row-match b) (ibuffer-ask b 'match ibuffer-buffer-match))
(define (ibuffer-row-color b) (ibuffer-ask b 'face ibuffer-buffer-face))
(define (ibuffer-row-modified? b) (ibuffer-ask b 'modified? ibuffer-buffer-modified?))

;;; --- Markdown in a name -------------------------------------------------------
;;; A chat names itself in the words its own summary wrote, and those
;;; words arrive as Markdown: `a name in code`, **a stressed word**, a
;;; [link](to somewhere). A table that draws the markers draws
;;; punctuation nobody typed, and the markers cost width the name needs.
;;; The row takes the text without them and wears the emphasis as a face.
;;;
;;; One star each side is not on the list. A buffer is called *scratch*,
;;; and a table that reads that as emphasis renames every special buffer
;;; it draws.

(define *ibuffer-md-marks* '("`" "**" "_" "["))

(define ibuffer-md--query
  "(code_span) @code (strong_emphasis) @strong (emphasis) @emphasis (inline_link (link_text) @link-text) @link")

;; the inline grammar's constructs in SRC:
;; (KIND START END) -> (START END TEXT FACE), or #f for one the row keeps
(define (ibuffer-md--hit src caps c)
  (let ((kind (car c)) (s (cadr c)) (e (caddr c)))
    (cond
      ((equal? kind "code")
       ;; the delimiter is as many backticks as the span opens with
       (let ((n (cadr (car (re-find* "^`+" (substring-bytes src s e))))))
         (and (> (- e s) (* 2 n))
              (list s e (substring-bytes src (+ s n) (- e n)) "morg-code"))))
      ((equal? kind "strong")
       (list s e (substring-bytes src (+ s 2) (- e 2)) "morg-bold"))
      ;; only _x_: *x* is a buffer's name
      ((and (equal? kind "emphasis") (equal? (substring-bytes src s (+ s 1)) "_"))
       (list s e (substring-bytes src (+ s 1) (- e 1)) "morg-italic"))
      ((equal? kind "link")
       (let ((t (assoc "link-text" (filter (lambda (x) (and (>= (cadr x) s) (<= (caddr x) e))) caps))))
         (and t (list s e (substring-bytes src (cadr t) (caddr t)) "link"))))
      (else #f))))

;; (START END TEXT FACE) for every inline construct in SRC
(define (ibuffer-md--hits src)
  (let ((caps (ts-query-string "markdown-inline" src ibuffer-md--query)))
    (filter (lambda (h) h) (map (lambda (c) (ibuffer-md--hit src caps c)) caps))))

;; the text with the markers gone, and (START LEN FACE) over that text
(define (ibuffer-md-plain src)
  (if (not (fold (lambda (yes m) (or yes (string-contains? src m))) #f *ibuffer-md-marks*))
      (list src '())
      (let loop ((from 0) (out "") (spans '()))
        (let* ((hits (filter (lambda (h) (>= (car h) from)) (ibuffer-md--hits src)))
               (hit (if (null? hits) #f (car (sort hits)))))
          (if (not hit)
              (list (string-append out (substring-bytes src from (string-byte-length src)))
                    (reverse spans))
              (let* ((head (substring-bytes src from (car hit)))
                     (text (nth 2 hit))
                     (at (+ (string-byte-length out) (string-byte-length head))))
                (loop (cadr hit)
                      (string-append out head text)
                      (cons (list at (string-byte-length text) (nth 3 hit)) spans))))))))

(define *ibuffer-md-text-memo* '())
(define (ibuffer-md-text src)
  ;; a pure function of a short name, but a tree-sitter query each call:
  ;; every refresh sorted by it. 512 names, then start over.
  (let ((hit (assoc src *ibuffer-md-text-memo*)))
    (if hit
        (cadr hit)
        (let ((text (car (ibuffer-md-plain src))))
          (set! *ibuffer-md-text-memo*
                (cons (list src text)
                      (if (> (length *ibuffer-md-text-memo*) 512) '() *ibuffer-md-text-memo*)))
          text))))

;; A file's name is a file's name: it says what the disk says, marks and
;; all. Only a name somebody wrote as prose -- a chat's title -- is read
;; as Markdown.
(define (ibuffer-md-row? b)
  (not (and (string? b) (buffer-known? b) (buffer-path b))))

(define *ibuffer-title-memo* '())
(define *ibuffer-title-memo-at* 0)
(define (ibuffer-title-memo-clear!)
  (set! *ibuffer-title-memo* '())
  (set! *ibuffer-title-memo-at* (monotonic-ms)))
(define (ibuffer-row-title-fresh b)
  (let ((parts (ibuffer-row-name b)))
    (if (ibuffer-md-row? b)
        (ibuffer-md-text (string-append (car parts) (cadr parts)))
        (string-append (car parts) (cadr parts)))))
(define (ibuffer-row-title b)
  ;; one refresh asks a row's title ~10 times: the sort over the whole
  ;; scope, the cells, the line names. Each answer holds for one refresh,
  ;; and never longer than half a second.
  (when (> (- (monotonic-ms) *ibuffer-title-memo-at*) 500) (ibuffer-title-memo-clear!))
  (let ((hit (assoc b *ibuffer-title-memo*)))
    (if hit
        (cadr hit)
        (let ((title (ibuffer-row-title-fresh b)))
          (set! *ibuffer-title-memo* (cons (list b title) *ibuffer-title-memo*))
          title))))

(define (ibuffer-buffer-icon b) (if (buffer-known? b) (buffer-icon b) ""))
(define (ibuffer-row-icon b) (ibuffer-ask b 'icon ibuffer-buffer-icon))

(define (ibuffer-row-directory b)
  (let ((p (if (buffer-known? b) (buffer-path b) b)))
    (if p (car (ibuffer-split-path (abbreviate-file-name p))) "no file")))

(define (ibuffer-row-group-label b)
  (if (buffer-known? b) (group-label (buffer-group b)) ""))

(define (ibuffer-group-of b)
  (if (buffer-known? b) (buffer-group b) #f))

;;; --- the source ---------------------------------------------------------------

;; the same rule over a path already read: the snapshot applies it to a
;; row's path without asking the buffer again
(define (ibuffer-workspace-path? path)
  (let ((root (and (boundp (quote daemon-workspace-root))
                   (daemon-workspace-root))))
    (or (not (string? root))
        (not (string? path))
        (equal? path "")
        (equal? path root)
        (string-prefix? (string-append root "/") path))))

(define (ibuffer-workspace-buffer? b)
  (ibuffer-workspace-path?
    (or (buffer-path b)
        (and (string-prefix? "/" b) b))))

(define (ibuffer-row? b)
  (and (buffer-known? b)
       (not (ibuffer-view? b))
       (not (string-prefix? " " b))
       (not (buffer-context-only? b))
       (ibuffer-workspace-buffer? b)))

;; a named scope is a fn of no arguments that answers the buffers; a view
;; keeps the name on its buffer, so the scope survives a restart
(define *ibuffer-scopes* (if (boundp '*ibuffer-scopes*) *ibuffer-scopes* '()))

(define (ibuffer-scope! name thunk)
  (set! *ibuffer-scopes* (alist-put *ibuffer-scopes* name thunk)))

;; a scope that needs to know which list asks: FN gets the list buffer
(define *ibuffer-buffer-scopes*
  (if (boundp '*ibuffer-buffer-scopes*) *ibuffer-buffer-scopes* '()))

(define (ibuffer-scope-for! name fn)
  (set! *ibuffer-buffer-scopes* (alist-put *ibuffer-buffer-scopes* name fn)))

;; #f means the ordinary complete table. A list, including an empty list,
;; is the exact result set that a buffer prompt handed to ibuffer. A
;; symbol names a registered scope. The source keeps MRU order; a
;; section sorts its own rows.
;; the raw scope, unfiltered: the batched table filters on the snapshot it
;; builds, so it reads the names here and applies ibuffer-row? from data it
;; already holds instead of asking every buffer twice
;; C-x C-b and the mode lists carry the tabs of C-x b: every buffer, the
;; current group's, and the ones the window showed before the list. The
;; side arrows step through them; a view without a list-tab has none.
(define (ibuffer-tab buf) (list-tab buf))

(define (ibuffer-tab-keep? buf name)
  (let ((tab (ibuffer-tab buf)))
    (cond ((equal? tab 'group)
           (let ((g (frame-group))) (and g (switch-member? name g))))
          ((equal? tab 'window)
           (let ((w (buffer-local-value 'ibuffer-tab-window buf)))
             (and w (window-exists? w) (member name (window-prev-buffers w)) #t)))
          ((equal? tab 'pane)
           (let ((w (buffer-local-value 'ibuffer-tab-window buf)))
             (and w (window-exists? w) (member name (switch-pane-tab-buffers w)) #t)))
          (else #t))))

(define (ibuffer-tab-filter buf names)
  ;; the group tab asks meta.db for the group's members once, not each
  ;; buffer for its group
  (let ((tab (ibuffer-tab buf)))
    (cond ((equal? tab 'group)
           (let* ((g (frame-group))
                  (in (if g
                          (map car (cadr (meta-query (list 'groups (list g) 'hidden #t 'context-only #t))))
                          '())))
             (filter (lambda (n) (or (not (string? n)) (member n in))) names)))
          ((member tab '(window pane))
           (filter (lambda (n) (or (not (string? n)) (ibuffer-tab-keep? buf n))) names))
          (else names))))

;; each opening starts on the tab C-x b opens on
;; ibuffer's views: All and Group. A pane's or a window's buffers are the
;; windows list zoomed in (C-x w), not tabs of this one. C-x b's
;; switch-buffer-initial-tab may name a tab ibuffer has not (last,
;; window, pane, mode): then the list opens on Group
(define *ibuffer-tabs* '((all "All") (group "Group")))

(define (ibuffer-tab-step-of tab step)
  (list-cycle tab (map car *ibuffer-tabs*) step))

(define (ibuffer-tabs-start! buf from)
  ;; a frame outside every group has no Group tab to show: it would list
  ;; nothing, so the list opens on All
  (let ((tab (if (assoc switch-buffer-initial-tab *ibuffer-tabs*) switch-buffer-initial-tab 'group)))
    (list-tab-set! buf
      (if (and (equal? tab 'group) (not (frame-group))) 'all tab)))
  (buffer-set-local! buf 'ibuffer-tab-window from)
  ;; the tabs are the scope now: no narrowing left over from before them
  (buffer-set-local! buf 'ibuffer-narrow-group #f))

(define (ibuffer-tab-step! buf step)
  (buffer-set-locals! buf (list 'list-tab (ibuffer-tab-step-of (ibuffer-tab buf) step)
                                'ibuffer-narrow-group #f))
  (ibuffer-refresh! buf)
  (ibuffer-goto-first-row! buf))

;; the tabs as ui/tabs in the window's header line, between the two
;; arrow keys that step them; a click on a tab or an arrow is the same
;; move as the key
(define (ibuffer-tab-rows buf)
  (let ((tab (ibuffer-tab buf)))
    (if tab
        (map (lambda (t)
               (list (string-append "ibuffer-tab-" (symbol->string (car t)))
                     (cadr t) (equal? (car t) tab)))
             *ibuffer-tabs*)
        '())))

(define (ibuffer-header-tabs buf)
  (let ((rows (ibuffer-tab-rows buf)))
    (if (pair? rows)
        (list rows "ibuffer-tab-next" "ibuffer-tab-prev" 'class "ibuffer-tabs")
        '())))



(add-hook! (list 'block-click 'ibuffer-tabs)
  (lambda (buf id)
    (and (string? id)
         (string-prefix? "ibuffer-tab-" id)
         (buffer-exists? buf)
         (ibuffer-tab buf)
         (let ((tab (string->symbol (substring id 12 (string-length id)))))
           (and (assoc tab *ibuffer-tabs*)
                (begin (list-tab-set! buf tab)
                       (ibuffer-refresh! buf)
                       (ibuffer-goto-first-row! buf)
                       #t))))))

(define (ibuffer-scope-names buf)
  (let ((scope (buffer-local-value 'ibuffer-scope buf)))
    (ibuffer-tab-filter buf
      (cond ((equal? scope #f) (buffer-list-mru))
            ((symbol? scope)
             (let ((v (assoc scope *ibuffer-buffer-scopes*))
                   (s (assoc scope *ibuffer-scopes*)))
               (cond (v ((cadr v) buf))
                     (s ((cadr s)))
                     (else '()))))
            (else scope)))))

(define *ibuffer-source-rows* '())
(define *ibuffer-source-sort* #f)
(define (ibuffer-source buf)
  ;; one read of the buffer rows: ibuffer-row? over each row's path, mode
  ;; and context-only, in the order the view sorts. The rows stay for the
  ;; kinds and the name ranks of this draw, so neither reads them again.
  ;; A context-only buffer, an agent's own work, stays out until the list
  ;; is asked to show the hidden ones (ibuffer-toggle-hidden).
  (let* ((sort-by (if (equal? (ibuffer-sort buf) 'recent) 'recent 'name))
         (rows (filter (lambda (r)
                         (ibuffer-workspace-path? (or (nth 2 r) (and (string-prefix? "/" (car r)) (car r)))))
                       (cadr (buffer-rows (list 'names (filter string? (ibuffer-scope-names buf))
                                                'exclude-names (map car *ibuffer-views*)
                                                'exclude-modes *ibuffer-view-modes*
                                                'context-only (ibuffer-show-hidden? buf)
                                                'sort sort-by
                                                'fields '(mode path)))))))
    (set! *ibuffer-source-rows* rows)
    (set! *ibuffer-source-sort* sort-by)
    (map car rows)))

(define (ibuffer-show-hidden? buf)
  ;; #t when a hidden:on filter is in force, as dired's dot filter is: the
  ;; list shows its context-only buffers too
  (and (assoc "hidden" (list-filters buf)) #t))

;; The number the chip reads as "N of M". Working M out again means
;; asking every buffer in the scope five questions, and the scope cannot
;; change while a filter narrows, so the source build leaves it behind.
(define (ibuffer-total buf)
  (let ((f (ibuffer-source-facts buf)))
    (if f (nth 1 f) (length (ibuffer-source buf)))))

;;; --- the view state: sort, grouping, folds -----------------------------------
;;; The three live on the view's buffer, so they survive a quit and a
;;; reopen the way the filters do. BUF defaults to the view a command
;;; runs in.

(define (ibuffer-sort &optional buf)
  (let ((buf (or buf (ibuffer-view))))
    (or (list-sort buf)
        (ibuffer-view-default buf 'sort)
        ibuffer-default-sorting-mode)))

(define (ibuffer-grouping &optional buf)
  (let ((buf (or buf (ibuffer-view))))
    (or (buffer-local-value 'ibuffer-grouping buf)
        (and (member (list-mode-of buf) '("ibuffer-mode" "ibuffer-pretty-mode"))
             (ibuffer-render-option buf 'group-by ibuffer-group-by))
        (ibuffer-view-default buf 'grouping)
        (ibuffer-mode-default-grouping buf)
        ibuffer-default-grouping)))

(define (ibuffer-collapsed &optional buf)
  (fold-keys (or buf (ibuffer-view)) 'ibuffer-collapsed))

(define (ibuffer-cycle-after item items) (list-cycle item items 1))

;; A redraw leaves the highlight where the reader left it. The one
;; exception is the top of the table: a list drawn from its first row
;; opens on a row, never on the heading over it, because nothing has
;; been chosen yet.
;; A redraw leaves the highlight where the reader left it. Landing it
;; somewhere else would draw the row it lands on, and a row can name a
;; buffer that has just been killed -- a refresh must not be the thing
;; that brings one back. The open path picks the first row itself.
(define (ibuffer-refresh! &optional buf)
  (list-refresh! (or buf (ibuffer-view))))

(define (ibuffer-set-sort! mode &optional buf)
  (let ((buf (or buf (ibuffer-view))))
    (list-sort-set! buf mode)
    (when (buffer-known? buf) (ibuffer-refresh! buf))))

(define (ibuffer-set-grouping! mode &optional buf)
  (let ((buf (or buf (ibuffer-view))))
    (buffer-set-locals! buf (list 'ibuffer-grouping mode 'ibuffer-collapsed '()
                                'ibuffer-narrow-group #f))
    (when (buffer-known? buf) (ibuffer-refresh! buf))))

(define (ibuffer-folded? key &optional buf)
  (fold-key? (or buf (ibuffer-view)) 'ibuffer-collapsed key))

(define (ibuffer-fold-source rows key folded?)
  (cond ((null? rows) '())
        ((and (ibuffer-heading? (car rows))
              (equal? (ibuffer-heading-key (car rows)) key))
         (let* ((head (car rows))
                (updated (append (take head 2)
                                 (list (if folded? "folded" "separator"))
                                 (cdr (cdr (cdr head)))))
                (tail (let skip ((rest (cdr rows)))
                        (if (or (null? rest) (ibuffer-heading? (car rest))) rest
                            (skip (cdr rest))))))
           (append (list updated)
                   (if folded? '() (ibuffer-heading-members head)) tail)))
        (else (cons (car rows) (ibuffer-fold-source (cdr rows) key folded?)))))

(define (ibuffer-toggle-fold! key &optional buf)
  (let* ((buf (or buf (ibuffer-view)))
         (folded? (fold-key-toggle! buf 'ibuffer-collapsed key)))
    ;; The source already holds ordered members and heading statistics.
    ;; Folding changes only their visibility; do not refetch or sort them.
    (buffer-set-local! buf 'list-source-entries
      (ibuffer-fold-source (list-source-entries buf) key folded?))
    (list-filter-forget! buf)
    (list-render! buf 'view)))

;; every section at once: folds them all, or opens them all when they
;; already are, as org's S-TAB cycles the whole outline
(define (ibuffer-toggle-fold-all! &optional buf)
  (let* ((buf (or buf (ibuffer-view)))
         (keys (map ibuffer-heading-key (filter ibuffer-heading? (list-source-entries buf))))
         (folded? (not (null? (filter (lambda (k) (not (ibuffer-folded? k buf))) keys)))))
    (fold-keys-set! buf 'ibuffer-collapsed (if folded? keys '()))
    (buffer-set-local! buf 'list-source-entries
      (fold (lambda (rows k) (ibuffer-fold-source rows k folded?))
            (list-source-entries buf) keys))
    (list-filter-forget! buf)
    (list-render! buf 'view)))

;;; --- sorting ------------------------------------------------------------------

(define *ibuffer-name-ranks* #f)
(define (ibuffer-note-name-ranks! rows)
  ;; the order of every buffer by title, from the buffer rows: a section
  ;; sorts by rank, and builds no title to do it. A source read sorted by
  ;; name already holds that order.
  (set! *ibuffer-name-ranks*
        (let loop ((names (if (equal? *ibuffer-source-sort* 'name)
                              (map car *ibuffer-source-rows*)
                              (map car (cadr (buffer-rows (list 'names (filter string? rows)
                                                                'hidden #t 'context-only #t
                                                                'sort 'name))))))
                   (i 0) (acc '()))
          (if (null? names) acc (loop (cdr names) (+ i 1) (cons (list (car names) i) acc))))))
(define (ibuffer-sort-names rows)
  (map (lambda (k) (list-ref k 2))
       (sort (map (lambda (row)
                    (let ((rank (and *ibuffer-name-ranks* (assoc row *ibuffer-name-ranks*))))
                      (if rank
                          (list 0 (cadr rank) row)
                          (list 1 (string-downcase (ibuffer-row-title row)) row))))
                  rows))))

;; Nesting is list-mode's ('parent in *ibuffer-opts*): a row whose parent
;; is listed follows it, indented. The parent is the kind's 'parent, else
;; the buffer's dismissal parent.
(set! *ibuffer-row-local-keys* (remove (lambda (k) (eq? k 'relations)) *ibuffer-row-local-keys*))
(ibuffer-prefetch-local! 'id)
(ibuffer-prefetch-local! 'owner-parent)
(define (ibuffer-buffer-parent b)
  (and (buffer-known? b)
       (let ((p (ibuffer-row-local b 'owner-parent)))
         (and (string? p) (buffer-known? p) p))))
(define (ibuffer-row-parent b) (ibuffer-ask b 'parent ibuffer-buffer-parent))
;; the activity order keeps every row in its own place: a child is not
;; pulled under its parent, it only wears the nesting mark
(define (ibuffer-nest-flat? buf)
  (and (equal? (ibuffer-grouping buf) 'none) (equal? (ibuffer-sort buf) 'activity)))

(define (ibuffer-sort-modes rows)
  (map (lambda (k) (list-ref k 2))
       (sort (map (lambda (row)
                    (list (string-downcase (ibuffer-row-label row))
                          (string-downcase (ibuffer-row-title row))
                          row))
                  rows))))

;; the row whose kind did something last comes first; a kind answers
;; 'activity with a time, and a row with none keeps its recent place
(define (ibuffer-sort-activity rows)
  (let loop ((rs rows) (i 0) (keyed '()))
    (if (null? rs)
        (map (lambda (k) (nth 2 k)) (sort keyed))
        (let ((t (ibuffer-ask (car rs) 'activity (lambda (b) #f))))
          (loop (cdr rs) (+ i 1)
                (cons (list (if (number? t) (- 0 t) 0) i (car rs)) keyed))))))

(define (ibuffer-sort-rows buf rows)
  (let ((mode (ibuffer-sort buf)))
    (ibuffer-starred-first
      (cond ((equal? mode 'recent) rows)
            ((equal? mode 'activity) (ibuffer-sort-activity rows))
            ((equal? mode 'mode) (ibuffer-sort-modes rows))
            (else (ibuffer-sort-names rows))))))

;; a row its kind calls 'starred goes to the top of its section, and the
;; order holds among the starred and among the rest
(define (ibuffer-starred-first rows)
  (let loop ((rs rows) (up '()) (down '()))
    (cond ((null? rs) (if (null? up) rows (append (reverse up) (reverse down))))
          ((ibuffer-ask (car rs) 'starred (lambda (b) #f))
           (loop (cdr rs) (cons (car rs) up) down))
          (else (loop (cdr rs) up (cons (car rs) down))))))

;;; --- headings -----------------------------------------------------------------
;;; A heading row is a list: (LABEL "" KIND KEY COUNT MODIFIED BYTES FACE
;;; MEMBERS). KIND is "separator" for an open section, whose rows follow
;;; it, or "folded" for a closed one, whose rows it stands for. A folded
;;; heading is a row of its own: the narrowing keeps it when a member
;;; matches, the highlight can rest on it, and RET or TAB opens it.

(define (ibuffer-heading label key kind members face)
  (list label "" kind key
        (length members)
        (length (filter ibuffer-row-modified? members))
        (fold (lambda (n b) (+ n (or (ibuffer-row-size b) 0))) 0 members)
        face
        members))

(define (ibuffer-heading? row) (and (pair? row) (> (length row) 2)))
(define (ibuffer-heading-label row) (car row))
(define (ibuffer-heading-key row) (nth 3 row))
(define (ibuffer-heading-count row) (nth 4 row))
(define (ibuffer-heading-modified row) (nth 5 row))
(define (ibuffer-heading-bytes row) (nth 6 row))
(define (ibuffer-heading-face row) (nth 7 row))
(define (ibuffer-heading-members row) (nth 8 row))
(define (ibuffer-heading-folded? row) (equal? (nth 2 row) "folded"))

;; In a management table a heading is a row: it takes the highlight, and
;; a verb on it reads every row under it. A picker is the other case --
;; there you are choosing one buffer, a section name is not a choice,
;; and the highlight steps over it. A view says which it is when it
;; opens; nothing said means a picker.
(define (ibuffer-separator? buf row)
  (and (ibuffer-heading? row)
       (or (equal? (nth 2 row) "match")
           (and (not (buffer-local-value 'ibuffer-heading-rows buf))
                (equal? (nth 2 row) "separator")))))

;; a section: its heading, then its members in the view's order. AS-IS?
;; keeps the order the members came in: the saved chats come newest first
;; and have no name to sort by.
(define (ibuffer-section buf label key members face &optional as-is?)
  (if (null? members)
      '()
      (let ((ordered (if as-is? members (ibuffer-sort-rows buf members))))
        (if (ibuffer-folded? key buf)
            (list (ibuffer-heading label key "folded" ordered face))
            (cons (ibuffer-heading label key "separator" ordered face) ordered)))))

;;; --- buckets by group ---------------------------------------------------------
;;; The rows in buckets by group: the current group first, then the
;;; other groups by name, then the rows no group claims. A row belongs to
;;; one bucket. The current group wins; otherwise the first group by name
;;; owns the row. A bucket is (LABEL KEY MEMBERS FACE); an empty one is
;;; left out. GROUP-OF answers a row's group. The C-x b prompt
;;; reads the same buckets, so the two surfaces section alike.

(define (ibuffer-groups-many rows group-of)
  ;; every row's group, in order. The buffer rows give each row's group
  ;; key in one read; a key that is a group's own id is the answer,
  ;; and anything else (a name, a stale id, a legacy row) asks GROUP-OF.
  ;; A row that is no buffer name, or a daemon with no index, asks it too.
  (let ((keys (and (eq? group-of ibuffer-group-of)
                   (null? (filter (lambda (r) (not (string? r))) rows))
                   ;; a row that is no buffer has no key: it asks
                   (let ((got (cadr (buffer-rows (list 'names rows 'hidden #t 'context-only #t
                                                       'fields '(group))))))
                     (map (lambda (r) (let ((hit (assoc r got))) (if hit (cadr hit) 'ask))) rows))))
        (records *group-records*))
    (if (not keys)
        (map group-of rows)
        (let walk ((rs rows) (ks keys) (out '()))
          (if (null? rs)
              (reverse out)
              (walk (cdr rs) (cdr ks)
                    (cons (cond ((not (car ks)) #f)
                                ((and (string? (car ks)) (assoc (car ks) records)) (car ks))
                                (else (group-of (car rs))))
                          out)))))))

(define (ibuffer-group-buckets rows current group-of &optional order)
  ;; ORDER 'recent puts the other groups most recently used first; any
  ;; other ORDER puts them by name
  (let* ((others (lambda (ids) (filter (lambda (id) (not (equal? id current))) ids)))
         (named (if (equal? order 'recent)
                    (others (group-ids-mru-all))
                    (map cadr (sort (map (lambda (id)
                                           (list (string-downcase (or (group-name id) "")) id))
                                         (others (group-ids)))))))
         (ordered (append (if current (list current) '()) named))
         (last (length ordered))
         ;; (ID RANK) once, so a row's place is one assoc, not a walk of
         ;; every group asking whether the row is in it
         (ranks (let number ((gs ordered) (i 0) (out '()))
                  (if (null? gs) out (number (cdr gs) (+ i 1) (cons (list (car gs) i) out)))))
         (rank-of (lambda (id)
                    (let ((r (and id (assoc id ranks))))
                      (if r (cadr r) last))))
         ;; one sort by (section, arrival) puts every row where it belongs
         ;; and keeps the order it came in. Filtering the rows once per
         ;; group walked 300 rows 50 times on an open of the switcher.
         (placed (sort (let mark ((rs rows) (gs (ibuffer-groups-many rows group-of))
                                  (i 0) (out '()))
                         (if (null? rs) out
                           (mark (cdr rs) (cdr gs) (+ i 1)
                                 (cons (list (rank-of (car gs)) i (car rs)) out))))))
         (runs (let walk ((ps placed) (out '()))
                 (if (null? ps) (reverse out)
                   (let ((r (car (car ps))))
                     (let take ((q ps) (acc '()))
                       (if (or (null? q) (not (equal? (car (car q)) r)))
                           (walk q (cons (list r (reverse acc)) out))
                         (take (cdr q) (cons (nth 2 (car q)) acc))))))))
         (buckets (map (lambda (run)
                         (let ((id (nth (car run) ordered)))
                           ;; every section wears the name of its group.
                           ;; The current one leads the table, and that is
                           ;; what says it is current: a row that answers
                           ;; "in this group" makes the reader work out
                           ;; which group that is.
                           (list (or (group-name id) id)
                                 (string-append "group:" id)
                                 (cadr run)
                                 (group-color-face id))))
                       (filter (lambda (run) (< (car run) last)) runs)))
         (rest (let ((tail (filter (lambda (run) (equal? (car run) last)) runs)))
                 (if (pair? tail) (cadr (car tail)) '()))))
    (append buckets
            (if (null? rest) '() (list (list "ungrouped" "group:" rest "faint"))))))

(define (ibuffer-group-sections buf rows current)
  ;; One pass, no growing prefix. Folding with append copied every section
  ;; built so far onto each new one, so the last of 41 buckets paid for the
  ;; 40 before it -- docs/LISTS.md rule 1, in the source this time.
  (apply append
    (map (lambda (bucket)
           (ibuffer-section buf (car bucket) (nth 1 bucket) (nth 2 bucket) (nth 3 bucket)))
         (ibuffer-group-buckets rows current ibuffer-group-of (ibuffer-sort buf)))))

;; the rows bucketed by a key fn, one section per key, keys by name;
;; LAST names the key that goes at the end whatever its name
(define (ibuffer-keyed-sections buf rows key-of face-of last)
  (let* ((keys (dedupe-names (map key-of rows)))
         (named (map cadr
                     (sort (map (lambda (k) (list (string-downcase k) k))
                                (filter (lambda (k) (not (equal? k last))) keys)))))
         (ordered (append named (if (member last keys) (list last) '()))))
    (fold (lambda (out k)
            (append out
              (ibuffer-section buf k k
                (filter (lambda (row) (equal? (key-of row) k)) rows)
                (face-of k))))
          '() ordered)))

;; the mode grouping keys on the row's label: the mode of a buffer, the
;; state of a chat
(define (ibuffer-row-major-mode b)
  (if (buffer-known? b) (ibuffer-buffer-label b) (ibuffer-row-label b)))

(define (ibuffer-mode-sections buf rows)
  (ibuffer-keyed-sections buf rows ibuffer-row-major-mode ibuffer-mode-family-face #f))

(define (ibuffer-directory-sections buf rows)
  (ibuffer-keyed-sections buf rows ibuffer-row-directory (lambda (k) "accent")
                          "no file"))

;; The list fetches its rows on open and on g. A mark or a narrowing
;; redraws the rows it already has, so the cursor stays stable.
(define (ibuffer-rows buf)
  (ibuffer-columns-clear!)
  (ibuffer-title-memo-clear!)
  (let ((rows (ibuffer-source buf))
        (grouping (ibuffer-grouping buf)))
    (ibuffer-note-kinds! rows)
    (if (equal? (ibuffer-sort buf) 'recent)
        (set! *ibuffer-name-ranks* #f)
        (ibuffer-note-name-ranks! rows))
    (cond ((ibuffer-extra-sections-fn buf grouping) ((ibuffer-extra-sections-fn buf grouping) buf rows))
          ((equal? grouping 'mode) (ibuffer-mode-sections buf rows))
          ((equal? grouping 'directory) (ibuffer-directory-sections buf rows))
          ;; 'none says the table is one list: no heading, no section, the
          ;; rows in the view's own order. The switch prompts read this way
          ;; -- what you want is the buffer you used last, not its group.
          ((equal? grouping 'none)
           (ibuffer-sort-rows buf rows))
          (else (ibuffer-group-sections
                  buf rows (frame-group))))))

(define (ibuffer-visible &optional buf)
  (let ((buf (or buf (ibuffer-view))))
    (list-keep buf (ibuffer-rows buf))))

;;; --- one row's words ----------------------------------------------------------

(define (ibuffer-size-label b)
  (let ((n (ibuffer-row-size b)))
    (if (number? n) (format-bytes n 'short 1) "")))

(define (ibuffer-noun buf n)
  (let ((noun (or (list-opt buf 'noun) "buffer")))
    (string-append (number->string n) " " noun (if (= n 1) "" "s"))))

;; A heading carries how many rows it stands for, and how many of them
;; hold edits the disk does not have. The bytes belong to the whole
;; table, and the meta line says them once. The modified count does not:
;; it says which section holds the work you have not saved. A view that
;; knows a better note -- a chat list counting the live chats -- gives
;; one through the 'section-note option.
(define (ibuffer-heading-note buf row)
  (let ((own (list-opt buf 'section-note)))
    (if (equal? (nth 2 row) "match") ""
    (if own
        (own buf (ibuffer-heading-members row))
        (let ((dirty (ibuffer-heading-modified row)))
          (if (> dirty 0)
              (string-append (number->string dirty) " modified")
              ""))))))

;; A bare digit after a name says nothing about what it counts. The
;; tally names the view's own noun -- "3 chats", "3 buffers" -- and the
;; view adds what else is worth saying about the rows it stands for.
(define (ibuffer-heading-details buf row)
  (let ((note (ibuffer-heading-note buf row)))
    (string-append (ibuffer-noun buf (ibuffer-heading-count row))
                   (if (equal? note "") "" (string-append " · " note)))))

(define (ibuffer-chevron row)
  (cond ((equal? (nth 2 row) "match") "")
        ((ibuffer-heading-folded? row) "▸") (else "▾")))

;;; --- columns and cells --------------------------------------------------------

;; the details take a third of a narrow window and no more than 30
;; columns of a wide one; the name keeps the rest
;;; Every column is a column: one field per cell, in its own width, so a
;;; reader's eye has a vertical anchor. The name takes what the fields
;;; leave. The three widths are three specs, not one spec squeezed: a
;;; narrow window drops the fields it cannot align rather than folding
;;; them into one right-aligned sentence. No column is named, so the
;;; table shows no label row.

;; The name column is as wide as the longest name it has to show, and no
;; wider: a flexible name column pushed the fields to the window's edge
;; and left a desert between them and the rows. It still gives ground
;; first when the window is too narrow for every field.
;; A heading asks the column for the whole line it has to draw: its
;; name, its kind and its tally. The column still never takes room a
;; field needs, so a heading widens it only into space that was empty.
(define (ibuffer-row-line-name buf row)
  (if (ibuffer-heading? row)
      (ibuffer-heading-plain buf row)
      (string-append (list-nest-prefix buf row) (ibuffer-row-title row))))

;; The width the names ask for. A window with room to spare shows every
;; name whole: trimming a name while forty columns of the window stand
;; empty throws the window away, and the name is what the row is for.
;; Only a window too narrow for the names it has to show trims, and then
;; it trims in the middle, where the head of a path is dim already.
;;
;; The old rule capped the column at *ibuffer-name-max* and at the width
;; nine names in ten fit in, to keep one long path from pushing the
;; fields to the window's edge. The room the fields leave already does
;; that: the name never takes a column a field needs.
(define *ibuffer-name-max* 40)

(define (ibuffer-name-fit buf)
  ;; The page is what the columns have to fit. Sizing from every row made
  ;; a table of 245 measure 245 names to lay out 60, and let a buffer you
  ;; cannot see set the width of the one you can.
  (fold (lambda (n row) (max n (string-length (ibuffer-row-line-name buf row))))
        0
        (list-page-rows buf (list-entries buf))))

;; the room the fields and the fixed head leave: the mark, the dot, the
;; icon, one gap after each column, and every field's own width
(define (ibuffer-name-room buf fields)
  (let ((gap (string-length *list-gap*)))
    ;; the room list-drop-columns grants: what list-columns-need counts for
    ;; the mark, the dot and the fields, less the name's own gap
    (- (list-view-width buf) gap
       (list-columns-need (append (list (list "" 1) (list "" 1)) fields)))))

(define (ibuffer-name-width buf fields)
  (max 12 (min (ibuffer-name-room buf fields) (ibuffer-name-fit buf))))

;; a name too long for its column gives up its "kind: " prefix first, so
;; *travel-hotel: Pride Plaza Aerocity* reads "…Pride Plaza Aerocity*" and
;; not "*travel-hote…za Aerocity*"; a name without one loses its middle
(define (ibuffer-name-trim s w)
  (let* ((lead (if (string-prefix? "└ " s) "└ " ""))
         (parts (string-split (substring s (string-length lead) (string-length s)) ": ")))
    (if (null? (cdr parts))
        (list-fit s w 'middle)
        (list-fit (string-append lead "…" (string-join (cdr parts) ": ")) w 'end))))

;; The dot says what a row is doing. A chat list wide enough for its
;; STATE column says it there in words, so the dot would say it twice.
(define (ibuffer-dot? buf tags)
  (not (and (equal? (list-mode-of buf) "chat-list-mode") (memq 'mode tags))))

;; the field tags the active layout shows
(define (ibuffer-layout-tags buf)
  (let* ((layout (plist-get (list-active-layout buf) 'name))
         (all (cond ((equal? layout 'narrow) *ibuffer-narrow-fields*)
                    ((equal? layout 'compact) *ibuffer-compact-fields*)
                    (else *ibuffer-wide-fields*))))
    (map ibuffer-field-tag (ibuffer-fields buf all))))

(define (ibuffer-columns buf fields &optional no-dot?)
  (append (if no-dot? '() (list (list "" 1)))
          (list (list "" 1)
                (list (if (equal? (list-mode-of buf) "chat-list-mode") "CHAT" "NAME")
                      (ibuffer-name-width buf fields) 'left ibuffer-name-trim))
          fields))

;;; A FIELD is one narrow column beside the name: (TAG WIDTH ALIGN TRIM).
;;; A field says one thing, so it gives up its end, not its middle. A
;;; field the sections already say is dropped: with a section per mode,
;;; every row in it wears that mode, and the column repeats it down the
;;; whole table.

(define *ibuffer-narrow-fields*
  '((last 4 right end)))

(define *ibuffer-compact-fields*
  '((size 6 right end) (mode 10 left end) (cost 6 right end) (last 4 right end)))

(define *ibuffer-wide-fields*
  '((size 7 right end) (mode 14 left end) (group 16 left end)
    (cost 6 right end) (turn 10 right end) (last 4 right end)))

;; Fields that only some rows can fill: what a chat cost, and what its
;; last turn read. A view shows them only when it names them in its
;; 'show-fields option, so the buffer list carries no column of dashes.
(define *ibuffer-opt-in-fields* '(cost turn))

;; The width a field declares is the width it needs at least. A window
;; with room to spare gives each field the width its longest cell asks
;; for, so "Fundamental" reads as itself and not as "Fundament…".
(define *ibuffer-name-floor* 24)

(define (ibuffer-field-tag f) (car f))

(define (ibuffer-field-column f &optional buf)
  (list (ibuffer-field-title (car f) buf) (nth 1 f) (nth 2 f) (nth 3 f)))

;; the column header names each field; a chat's mode column shows its state
(define (ibuffer-field-title tag buf)
  (let ((chat? (and buf (equal? (list-mode-of buf) "chat-list-mode"))))
    (cond ((equal? tag 'mode) (if chat? "STATE" "MODE"))
          ((equal? tag 'size) (if chat? "TOKENS" "SIZE"))
          ((equal? tag 'last) "LAST")
          (else (string-upcase (symbol->string tag))))))

(define (ibuffer-field-fit buf f)
  ;; the page sizes the column, for the same reason ibuffer-name-fit does
  (let ((tag (ibuffer-field-tag f)))
    (fold (lambda (n row)
            (if (ibuffer-heading? row)
                n
                (max n (string-length (ibuffer-field-cell row tag)))))
          (nth 1 f)
          (list-page-rows buf (list-entries buf)))))

(define (ibuffer-field-grown buf f)
  (list (car f) (ibuffer-field-fit buf f) (nth 2 f) (nth 3 f)))

;; The fields take their content's width when the names can still be
;; read at their own floor; otherwise every field keeps the width it
;; declares, and the names give the rest of the ground, as before.
(define (ibuffer-fields-fitted buf fields)
  (let ((grown (map (lambda (f) (ibuffer-field-grown buf f)) fields)))
    (if (>= (ibuffer-name-room buf (map ibuffer-field-column grown))
            (min *ibuffer-name-floor* (ibuffer-name-fit buf)))
        grown
        fields)))

(define (ibuffer-field-live? buf tag)
  (let ((g (ibuffer-grouping buf)))
    (not (or (and (equal? tag 'mode) (equal? g 'mode))
             (and (equal? tag 'group) (equal? g 'group))
             ;; a view leaves out the fields that say nothing about its rows
             (memq tag (or (list-opt buf 'hide-fields) '()))
             (and (memq tag *ibuffer-opt-in-fields*)
                  (not (memq tag (or (list-opt buf 'show-fields) '()))))))))

(define *ibuffer-fields-memo* '())

;; the live fields depend on the buffer's grouping, not on the row, yet
;; every row's cells asked: 25 rows paid 7ms for one answer. One draw
;; computes it once; the rows fn clears the memo as a draw opens.
(define (ibuffer-fields buf all)
  (let* ((key (list buf (length all)))
         (hit (assoc key *ibuffer-fields-memo*)))
    (if hit
        (cadr hit)
        (let ((live (filter (lambda (f) (ibuffer-field-live? buf (ibuffer-field-tag f))) all)))
          (set! *ibuffer-fields-memo* (cons (list key live) *ibuffer-fields-memo*))
          live))))

;; A draw asks for the same cell twice: once to measure the column, once
;; to fill it. The answers can cost a syscall -- a chat's size is a stat
;; of its log file -- so they are kept for the length of one draw and
;; dropped with the column widths.
(define *ibuffer-cell-memo* '())

(define (ibuffer-field-cell b tag)
  (let* ((key (list b tag))
         (hit (assoc key *ibuffer-cell-memo*)))
    (if hit
        (cadr hit)
        (let ((v (cond ((equal? tag 'size) (ibuffer-size-label b))
                       ((equal? tag 'mode) (ibuffer-row-label b))
                       ((equal? tag 'group) (ibuffer-row-group-label b))
                       ;; an opt-in field is the kind's own, or empty
                       ((memq tag *ibuffer-opt-in-fields*)
                        (ibuffer-ask b tag (lambda (b) "")))
                       (else (ibuffer-row-last b)))))
          (set! *ibuffer-cell-memo* (cons (list key v) *ibuffer-cell-memo*))
          v))))

;; Fitting the columns walks every row, and a heading asks for them
;; again to know where its tally sits: a table of forty sections used to
;; walk its rows forty times over. The widths hold for one draw, so one
;; draw computes them once. The rows fn clears the memo as a draw opens.
(define *ibuffer-columns-memo* '())

(define (ibuffer-columns-clear!)
  (set! *ibuffer-columns-memo* '())
  (set! *ibuffer-fields-memo* '())
  (set! *ibuffer-cell-memo* '()))

;; a redraw keeps the fitted columns and asks every cell again
(define (ibuffer-cells-clear!) (set! *ibuffer-cell-memo* '()))

(define (ibuffer-columns-for buf all)
  ;; the width is in the key: a resize redraws from the cached rows, and
  ;; columns laid out for the old width drop the name column
  (let* ((key (list buf (length all) (list-view-width buf)))
         (hit (assoc key *ibuffer-columns-memo*)))
    (if hit
        (cadr hit)
        (let* ((fields (ibuffer-fields buf all))
               (cols (ibuffer-columns buf
                       (map (lambda (f) (ibuffer-field-column f buf))
                            (ibuffer-fields-fitted buf fields))
                       (not (ibuffer-dot? buf (map ibuffer-field-tag fields))))))
          (set! *ibuffer-columns-memo* (cons (list key cols) *ibuffer-columns-memo*))
          cols))))

;; A field with nothing to say leaves a hole where a column was, and
;; two holes in a row read as a shorter row. A dash says nothing and
;; keeps the column.
(define (ibuffer-field-fill cell) (if (equal? cell "") "—" cell))

(define (ibuffer-cells-for buf b all)
  (let ((fields (ibuffer-fields buf all)))
    (if (ibuffer-heading? b)
        (let ((cells (ibuffer-heading-cells buf b (length fields))))
          (if (ibuffer-dot? buf (map ibuffer-field-tag fields)) cells (cdr cells)))
        ;; the mode says what a buffer is, so it reads as metadata (dim);
        ;; the size and the age are the quiet columns (faint)
        (append (let ((head (ibuffer-cell-head buf b)))
                  (if (ibuffer-dot? buf (map ibuffer-field-tag fields)) head (cdr head)))
                (map (lambda (f)
                       (list (ibuffer-field-fill
                               (ibuffer-field-cell b (ibuffer-field-tag f)))
                             (if (equal? (ibuffer-field-tag f) 'mode) "dim" "faint")))
                     fields)))))

(define (ibuffer-narrow-columns buf) (ibuffer-columns-for buf *ibuffer-narrow-fields*))
(define (ibuffer-compact-columns buf) (ibuffer-columns-for buf *ibuffer-compact-fields*))
(define (ibuffer-wide-columns buf) (ibuffer-columns-for buf *ibuffer-wide-fields*))

;; A row keeps its own head: the state dot, its icon, its name. The
;; spine that marks it as a member of the section above is drawn, not
;; spelled -- the rendered row carries in-section, and the style rules
;; put a hairline down its left edge.
(define (ibuffer-cell-head buf b)
  (list (ibuffer-row-dot b)
        (list (ibuffer-row-icon b) "faint")
        (list (ibuffer-row-title b) (ibuffer-row-color b))))

;; A section name reads as a name, in one accent, whatever the section
;; is, and in a register no row uses: upper case, the kind of thing it
;; is beside it, the tally at the far end of the name cell. A heading
;; set like a row is read as a row. The chevron in front of it carries
;; the section's own colour: the group keeps its identity in one glyph
;; instead of shouting it across the row. Everything stays in the name
;; cell: a count in the size column stood a name column away from the
;; name it counted, and the band under the heading stopped there.
;; the name of a section: this package's default, which a theme may
;; take over. It is a register of its own, so it is a colour of its own
(defface! 'list-section-name 'inherit '("accent" "bold"))

(define (ibuffer-section-starred? label)
  (let ((n (string-length label)))
    (and (> n 1)
         (equal? (substring label 0 1) "*")
         (equal? (substring label (- n 1) n) "*"))))

;; The stars around a buffer name say "buffer" in punctuation, and a
;; heading that wears them reads as one more row. The heading drops them
;; and says the word instead.
(define (ibuffer-section-label row)
  (let ((label (ibuffer-heading-label row)))
    (string-upcase (if (ibuffer-section-starred? label)
                       (substring label 1 (- (string-length label) 1))
                       label))))

;; what kind of thing this section is: the word the grouping groups by
(define (ibuffer-section-kind buf row)
  (let ((label (ibuffer-heading-label row))
        (grouping (ibuffer-grouping buf)))
    (cond ((equal? (ibuffer-heading-key row) "archived") "saved")
          ((ibuffer-section-starred? label) "buffer")
          ((equal? grouping 'mode) "mode")
          ((equal? grouping 'directory) "directory")
          ((equal? grouping 'state) "state")
          ((equal? grouping 'model) "model")
          (else "group"))))

(define (ibuffer-heading-name buf row)
  (if (equal? (nth 2 row) "match") (ibuffer-section-label row)
      (string-append (ibuffer-section-label row) "  " (ibuffer-section-kind buf row))))

;; The name cell holds the whole heading: what the section is on the
;; left, what it holds on the right, and the space between them is the
;; rule. A tally hard against the name reads as a suffix of it.
(define (ibuffer-heading-plain buf row)
  (string-append (ibuffer-heading-name buf row) "  "
                 (ibuffer-heading-details buf row)))

;; The name cell holds the whole heading: what the section is on the
;; left, what it holds on the right, and the space between them is the
;; rule. A tally hard against the name reads as a suffix of it. The
;; width the column settled on decides the gap, so only the drawn cell
;; asks for it: the fitting pass reads the plain form, and a heading
;; that asked the column how wide it is while the column was asking the
;; heading how wide it is never came back.
(define (ibuffer-heading-text buf row)
  (let* ((label (ibuffer-section-label row))
         (name (ibuffer-heading-name buf row))
         (tally (ibuffer-heading-details buf row))
         (cols (list-columns buf))
         (width (and (> (length cols) 2) (list-col-width (nth 2 cols))))
         ;; the space between what the section is and what it holds is a
         ;; rule, the way a heading is ruled off from its rows in print
         (set-out (lambda (head)
                    (let ((gap (- width (string-length head) (string-length tally) 2)))
                      (string-append head " "
                                     (if (> gap 0) (string-repeat "─" gap) "")
                                     " " tally)))))
    (cond ((not width) (ibuffer-heading-plain buf row))
          ;; the name, its kind, the rule, and the tally at the far end
          ((>= width (+ (string-length name) 4 (string-length tally))) (set-out name))
          ;; too narrow for the kind: the tally outranks it
          ((>= width (+ (string-length label) 4 (string-length tally))) (set-out label))
          ;; too narrow for both: a heading is its name before it is
          ;; anything else, and a name cut in half says nothing
          (else label))))

;; The chevron sits against the name it opens, in the section's own
;; colour: the group keeps its identity in one glyph.
(define (ibuffer-heading-head buf row)
  (list ""
        (list (ibuffer-chevron row) (or (ibuffer-heading-face row) "dim"))
        (list (ibuffer-heading-text buf row) "list-section-name")))

;; a heading says nothing in the field columns
(define (ibuffer-heading-cells buf row fields)
  (append (ibuffer-heading-head buf row)
          (map (lambda (i) "") (iota fields))))

(define (ibuffer-narrow-cells buf b) (ibuffer-cells-for buf b *ibuffer-narrow-fields*))
(define (ibuffer-compact-cells buf b) (ibuffer-cells-for buf b *ibuffer-compact-fields*))
(define (ibuffer-wide-cells buf b) (ibuffer-cells-for buf b *ibuffer-wide-fields*))

;; the directory in front of a file name is dim: a span over the head of
;; the buffer cell. The cell sits after the mark and the two one-character
;; columns; the dot and the icon can be multibyte, so the span counts
;; their bytes and not their columns.
(define (ibuffer-prefix-chars a b)
  (string-length (common-prefix (list a b))))

(define (ibuffer-row-bytes buf b)
  (fold (lambda (n line) (+ n (string-byte-length (car line)) 1))
        0 (list-row-lines buf b)))

(define (ibuffer-band buf b off face)
  (list (list off (+ off (ibuffer-row-bytes buf b) -1) face)))

;; A heading wears no band. A band was how a heading said it was not a
;; row while it was set like one; now it says so in its own register --
;; the name in upper case, the kind beside it, a rule out to the tally
;; -- and a bar of colour on top of that only reads as a selection.
(define (ibuffer-row-overlays buf b off &optional ctx)
  (cond ((ibuffer-heading? b) (ibuffer-count-overlay buf b off))
        ((not (equal? (list-mark-of buf b ctx) " "))
         (append (ibuffer-band buf b off "ibuffer-marked")
                 (ibuffer-dir-overlay buf b off)
                 (ibuffer-md-overlay buf b off)
                 (ibuffer-query-overlay buf b off)))
        (else (append (ibuffer-dir-overlay buf b off)
                      (ibuffer-md-overlay buf b off)
                      (ibuffer-query-overlay buf b off)))))

;; what you typed in the filter is lit wherever a row shows it: in the
;; name, and in the words a transcript search put in place of the state.
;; You see at once why the row is there.
(define (ibuffer-query-spans lines off q)
  (let ((n (string-length q)))
    (if (< n 2)
        '()
        (let loop ((ls lines) (at off) (acc '()))
          (if (null? ls)
              (reverse acc)
              (let* ((text (car (car ls)))
                     (low (string-downcase text)))
                (loop (cdr ls) (+ at (string-byte-length text) 1)
                      (if (not (= (string-length low) (string-length text)))
                          acc
                          (let find ((i 0) (acc acc))
                            (let ((hit (string-search q low i)))
                              (if hit
                                  (let ((s (+ at (string-byte-length (substring text 0 hit)))))
                                    (find (+ hit n)
                                          (cons (list s (+ s (string-byte-length (substring text hit (+ hit n))))
                                                      "match")
                                                acc)))
                                  acc)))))))))))

(define (ibuffer-query-overlay buf b off)
  (let ((q (string-downcase (string-trim (or (list-query buf) "")))))
    (if (< (string-length q) 2)
        '()
        (ibuffer-query-spans (list-row-lines buf b) off q))))

(define (ibuffer-cell-text cell) (if (pair? cell) (car cell) cell))

;; the name is the only lit part of a heading: the kind and the tally
;; after it are faint, one span over the tail of the name cell. The cell
;; sits after the mark, the empty dot column, and the chevron, which is
;; multibyte. A name too long for the column loses its middle, and the
;; tail with it; then there is no span.
(define (ibuffer-count-overlay buf row off)
  (let* ((text (ibuffer-heading-text buf row))
         (label (ibuffer-section-label row))
         (head (+ off 2 1 2 (string-byte-length (ibuffer-chevron row)) 2)))
    (if (equal? text label)
        '()
        (list (list (+ head (string-byte-length label))
                    (+ head (string-byte-length text))
                    "faint")))))

;; the name column starts after the mark, the dot and the icon, each
;; with a gap; every overlay over the name measures from there
(define (ibuffer-name-start buf b off)
  (let ((dot (if (ibuffer-dot? buf (ibuffer-layout-tags buf))
                 (let ((d (ibuffer-cell-text (ibuffer-row-dot b))))
                   (string-append (if (equal? d "") " " d) "  "))
                 ""))
        (icon (let ((i (ibuffer-row-icon b))) (if (equal? i "") " " i))))
    (+ off 2 (string-byte-length dot) (string-byte-length icon) 2
       (string-byte-length (list-nest-prefix buf b)))))

;; the emphasis a Markdown name carries, as faces over the drawn name.
;; A name too long for its column loses its middle, and the spans with
;; it: a face over the wrong half of a name is worse than no face.
(define (ibuffer-md-overlay buf b off)
  (let* ((parts (if (ibuffer-md-row? b) (ibuffer-row-name b) (list "" "")))
         (plain (ibuffer-md-plain (string-append (car parts) (cadr parts))))
         (spans (cadr plain)))
    (if (null? spans)
        '()
        (let* ((cols (list-columns buf))
               (width (and (> (length cols) 2) (list-col-width (nth 2 cols))))
               (pre (list-nest-prefix buf b))
               (fitted (if width (list-fit (string-append pre (car plain)) width 'middle)
                           (string-append pre (car plain)))))
          (if (not (equal? fitted (string-append pre (car plain))))
              '()
              (let ((start (ibuffer-name-start buf b off)))
                (map (lambda (s)
                       (list (+ start (car s)) (+ start (car s) (cadr s)) (nth 2 s)))
                     spans)))))))

(define (ibuffer-dir-overlay buf b off)
  (let* ((parts (ibuffer-row-name b))
         (dir (car parts)))
    (if (equal? dir "")
        '()
        (let* ((cols (list-columns buf))
               (width (and (> (length cols) 2) (list-col-width (nth 2 cols))))
               (fitted (list-fit (string-append dir (cadr parts)) width 'middle))
               (dim (substring fitted 0 (ibuffer-prefix-chars fitted dir)))
               (start (ibuffer-name-start buf b off)))
          (if (equal? dim "")
              '()
              (list (list start (+ start (string-byte-length dim)) "dim")))))))

;;; --- the head and the key bar -------------------------------------------------

;; the pieces of a line with their faces, as the text and its spans
(define (ibuffer-join-parts parts)
  (let loop ((ps parts) (text "") (spans '()))
    (if (null? ps)
        (list text (reverse spans))
        (let* ((t (car (car ps)))
               (f (cadr (car ps)))
               (at (string-byte-length text)))
          (loop (cdr ps)
                (string-append text t)
                (if f (cons (list at (string-byte-length t) f) spans) spans))))))

;; a row of choices: the label, then every choice, the current one lit
(define (ibuffer-chips label items current)
  (cons (list label "faint")
        (let loop ((is items) (out '()))
          (if (null? is)
              (reverse out)
              (loop (cdr is)
                    (cons (list (car is) (if (equal? (car is) current) "accent" "dim"))
                          (cons (list (if (null? out) " " " · ") "dim") out)))))))

;; the counts say "modified" only when something is: with the count
;; honest, a zero there is a word that never changes
;; A query that matches nothing leaves an empty table under a head that
;; says "0 buffers". The reader typed those letters: say them back, so
;; the empty table reads as an answer and not as a broken list.
(define (ibuffer-counts-parts buf n dirty bytes)
  (if (and (= n 0) (not (equal? (list-query buf) "")))
      (list (list (string-append "no " (or (list-opt buf 'noun) "buffer")
                                 " matches " (list-query buf))
                  "warn"))
      (ibuffer-counts-text buf n dirty bytes)))

;; DIRTY and BYTES stay in the shape the layout lines share, and are not
;; counted: a total over the whole workspace cost a question per row to
;; describe rows the page does not show.
(define (ibuffer-counts-text buf n dirty bytes)
  (list (list (ibuffer-noun buf n) "dim")))

;; the wide head says the choices as chips; the compact one says the
;; current ones in four words
(define (ibuffer-wide-meta-line buf n dirty bytes)
  (ibuffer-join-parts
    (append (ibuffer-counts-parts buf n dirty bytes)
            (list (list "   " #f))
            (ibuffer-chips "GROUP" (map symbol->string (ibuffer-groupings-for buf))
                           (symbol->string (ibuffer-grouping buf)))
            (list (list "   " #f))
            (ibuffer-chips "SORT" (map symbol->string *ibuffer-sorts*)
                           (symbol->string (ibuffer-sort buf))))))

;; the current grouping and order, each a badge after its key word
(defface! 'list-badge 'fg "var(--default-fg)" 'bg "var(--hl-line-bg)")
(define-style! 'list-badge ".f-list-badge { padding: 0 .6ch; border-radius: 3px; box-shadow: inset 0 0 0 1px var(--border-bg); }")

(define (ibuffer-compact-meta-line buf n dirty bytes)
  (ibuffer-join-parts
    (append (ibuffer-counts-parts buf n dirty bytes)
            (list (list " · by: " "dim")
                  (list (symbol->string (ibuffer-grouping buf)) "list-badge")
                  (list "  sort: " "dim")
                  (list (symbol->string (ibuffer-sort buf)) "list-badge")))))

(define (ibuffer-meta-with buf line)
  ;; The header counts rows. It does not weigh them: a size is a question
  ;; for the row it is printed beside, and asking every row in the
  ;; workspace made a chat stat its log file twice to put one number in a
  ;; line about buffers you are not looking at.
  (let loop ((rows (list-entries buf)) (n 0))
    (cond ((null? rows)
           (let ((rendered (line buf n 0 0))
                 (scope (buffer-local-value 'ibuffer-narrow-group buf)))
             (if scope
                 (list (string-append (car rendered) " · group: " (cadr scope))
                       (cadr rendered))
                 rendered)))
          ((ibuffer-heading? (car rows))
           (let ((row (car rows)))
             (loop (cdr rows)
                   (if (ibuffer-heading-folded? row)
                       (+ n (ibuffer-heading-count row))
                       n))))
          (else (loop (cdr rows) (+ n 1))))))

(define (ibuffer-compact-meta buf) (ibuffer-meta-with buf ibuffer-compact-meta-line))
(define (ibuffer-wide-meta buf) (ibuffer-meta-with buf ibuffer-wide-meta-line))
(define (ibuffer-meta buf) (ibuffer-compact-meta buf))

;; No key bar. Eight hints, permanently on, were a bar of chrome as tall
;; as four rows and louder than any of them. ? shows every key with the
;; mode's own words, and the meta line says so.
(define (ibuffer-compact-footer buf) (ibuffer-wide-footer buf))
(define (ibuffer-wide-footer buf)
  '(("p" "preview") ("m" "mark") ("u" "unmark") ("U" "unmark all")
    ("d" "flag") ("x" "execute") ("k" "kill")
    ("g" "refresh") ("M-↓/↑" "next/previous group")
    ("<" "group") (">" "sort") ("TAB" "fold")
    ("f" "filter") ("/" "filter by…") ("?" "all bindings")))

;; Searchable marginalia is a snapshot of the list source. Query changes
;; reuse it instead of asking every buffer process for the same fields.
(define *ibuffer-search-cache* '())

(define (ibuffer-search-forget! buf)
  (set! *ibuffer-search-cache*
    (alist-delete *ibuffer-search-cache* buf)))

;; The header is a function of the source, and typing in the filter line
;; cannot change the source. Asking each row its size and modified flag,
;; and deriving the unfiltered count again, cost 121ms of every keystroke
;; in a table of 237 buffers. Both are worked out once, here, when the
;; source is built.
;;
;; It lives beside the search cache and not in the buffer's locals: a
;; local is published to every reader on write, and this is scaffolding
;; for one line of a header.
(define *ibuffer-source-facts* '())

(define (ibuffer-source-facts! buf)
  (set! *ibuffer-source-facts* (alist-put *ibuffer-source-facts* buf (length (remove ibuffer-heading?
                                    (or (buffer-local-value 'list-source-entries buf) '()))))))

(define (ibuffer-source-facts buf) (assoc buf *ibuffer-source-facts*))

(define (ibuffer-search-row buf row)
  (let* ((view (assoc buf *ibuffer-search-cache*))
         (entries (if view (cadr view) '()))
         (hit (assoc row entries)))
    (if hit (cdr hit)
        (let* ((mode (or (buffer-local-value 'mode-name row) ""))
               (text (string-append row " " (ibuffer-row-title row) " " mode " "
                                    (ibuffer-row-match row) " "
                                    (or (buffer-path row) "") " "
                                    (ibuffer-size-label row) " " (ibuffer-row-last row)))
               (data (list mode text)))
          (ibuffer-search-forget! buf)
          (set! *ibuffer-search-cache*
            (take (cons (list buf (take (cons (cons row data) entries) 2048))
                          *ibuffer-search-cache*) 16))
          data))))

;; what `/` reads: the name and what the row's kind adds — the mode and
;; the path of a buffer, the summary and the state of a chat
(define (ibuffer-match? buf row input)
  (if (ibuffer-heading? row)
      (let loop ((ms (ibuffer-heading-members row)))
        (and (pair? ms)
             (or (ibuffer-match? buf (car ms) input) (loop (cdr ms)))))
      (let* ((data (ibuffer-search-row buf row))
             (mode (car data))
             (q (string-downcase (string-trim input))))
        ;; A complete mode name denotes that mode, not a substring of a
        ;; different one (chat-mode must not match whatsapp-chat-mode).
        (if (and (string-suffix? "-mode" q) (not (string-index q " ")))
            (equal? (string-downcase mode) q)
            (completion-match?
              (cadr data) input 'substring)))))

;; Put the highlight back on the section KEY names, so one key folds and
;; unfolds the same section. A folded heading is a row of its own and
;; takes the highlight; an open one is not, so the first row under it does.
(define (ibuffer-goto-section! buf key)
  (let loop ((es (list-entries buf)) (i 0))
    (cond ((null? es) #f)
          ((and (ibuffer-heading? (car es))
                (equal? (ibuffer-heading-key (car es)) key))
           (list-goto-index! buf
             (if (list-selectable? buf (car es))
                 i
                 (list-step-selectable-index buf i 1))))
          (else (loop (cdr es) (+ i 1))))))

(define (ibuffer-current &optional buf) (list-current (or buf (ibuffer-view))))

;; The rows a verb acts on. A heading is not one row among its members:
;; it stands for all of them, so a verb on a heading is that verb on the
;; whole section. A table whose headings are separators never hands one
;; over, so this reads the same as list-targets there.
(define (ibuffer-targets &optional buf)
  (let ((buf (or buf (ibuffer-view))))
    (fold (lambda (out row)
            (append out (if (ibuffer-heading? row)
                            (filter string? (ibuffer-heading-members row))
                            (list row))))
          '()
          (list-targets buf))))

;; the first row the list holds, never the heading over it: a table opens
;; on something you can act on, and folding a section is not an opening
;; act
;; M-o on a list of buffers is M-o on its rows, as on the todo list: the
;; row at point, or every marked row. A chat row is its own chat; a buffer
;; row gets its companion chat, made quietly when it has none. The first
;; one shows; the rest wait in their groups.
(define (ibuffer-companion-of row)
  (cond ((not (and (string? row) (buffer-known? row))) #f)
        ((chat-buffer? row) row)
        (else (let* ((got (llm-companion-ensure! row))
                     (chat (car got))
                     (opening (and (cadr got) (chat-opening-prompt row))))
                (when opening (agent-continue! chat opening))
                chat))))

(define-command "ibuffer-companion" "Go to the chat of the buffer at point or of each marked buffer"
  (lambda ()
    (let* ((buf (current-buffer))
           (chats (filter string? (map ibuffer-companion-of (ibuffer-targets buf)))))
      (cond ((null? chats) (message "no buffer here"))
            (else (when (pair? (list-marked buf *list-mark-char*))
                    (list-clear-marks! buf)
                    (list-redraw! buf))
                  (pop-to-buffer (car chats))
                  (when (pair? (cdr chats))
                    (message (string-append (number->string (length chats))
                                            " chats ready; this is the first")))))))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define (ibuffer-goto-first-row! &optional buf)
  (let* ((buf (or buf (ibuffer-view)))
         (es (list-entries buf)))
    (list-goto-first-entry buf)
    (let loop ((i 0) (rest es))
      (cond ((null? rest) #f)
            ((string? (car rest)) (list-goto-index! buf i))
            (else (loop (+ i 1) (cdr rest)))))))
(define (ibuffer-filter-push! f &optional buf) (list-filter-push! (or buf (ibuffer-view)) f))

;;; --- / filters, as Emacs ibuffer has them -----------------------------------
;;; / m mode, / M derived mode, / n name, / f filename, / F directory,
;;; / . extension, / c contents, / * starred, / v visiting a file, / i
;;; modified. They stack on the list's filter stack; / ! negates the top
;;; one, / | joins the top two with or, / p pops one and / / drops them
;;; all. The regexes fold case, as case-fold-search does.

(define (ibuffer-row-path n)
  (or (buffer-path n) (and (string-prefix? "/" n) n)))

(define (ibuffer-dir-of p)
  (let ((i (string-rindex p "/"))) (if i (substring p 0 i) "")))

(define (ibuffer-re? pat s) (and (string? s) (re-match? (string-append "(?i)" pat) s)))

(define (ibuffer-regex-ok? pat)
  (equal? (car (eval-string-safe (format "(re-match? ~s \"\")" pat))) 'ok))

(define (ibuffer-filter-label f) (string-append (car f) ":" (cadr f)))

(define (ibuffer-filter-row? buf e f)
  (if (not (string? e)) #t
      (let ((kind (car f)) (arg (cadr f)))
        (cond ((equal? kind "mode")
               (let ((m (or (buffer-local-value 'mode-name e) "Fundamental")))
                 (or (equal? m arg) (and (derived-mode? m arg) #t))))
              ((equal? kind "derived") (and (buffer-derived-mode? e arg) #t))
              ((equal? kind "group") (equal? (ibuffer-row-group-label e) arg))
              ((equal? kind "state")
               (cond ((equal? arg "modified") (and (buffer-path e) (buffer-modified? e) #t))
                     ((equal? arg "visiting") (and (buffer-path e) #t))
                     ((equal? arg "starred") (string-prefix? "*" e))
                     (else #f)))
              ((equal? kind "name") (ibuffer-re? arg e))
              ((equal? kind "file") (ibuffer-re? arg (ibuffer-row-path e)))
              ((equal? kind "dir") (let ((p (ibuffer-row-path e))) (and p (ibuffer-re? arg (ibuffer-dir-of p)))))
              ((equal? kind "ext") (let ((p (ibuffer-row-path e))) (and p (string-suffix? (string-append "." arg) p) #t)))
              ((equal? kind "content") (and (member e (nth 2 f)) #t))
              ((equal? kind "starred") (string-prefix? "*" e))
              ((equal? kind "visiting") (and (buffer-path e) #t))
              ((equal? kind "modified") (and (buffer-path e) (buffer-modified? e) #t))
              ((equal? kind "not") (not (list-filter-match? buf e (nth 2 f))))
              ((equal? kind "or") (or (list-filter-match? buf e (nth 2 f))
                                        (list-filter-match? buf e (nth 3 f))))
              (else #t)))))

(define (ibuffer-filter-add! buf f)
  (list-filter-push! buf f)
  (list-goto-first-entry buf)
  (message (string-append "Filter: " (list-filters-text buf))))

(define (ibuffer-filter-rows buf) (filter string? (list-source-entries buf)))

(define (ibuffer-read-regex! what k)
  (let ((buf (current-buffer)))
    (read-string (string-append "Filter by " what " (regexp): ")
      (lambda (pat)
        (cond ((or (not (string? pat)) (equal? pat "")) #f)
              ((not (ibuffer-regex-ok? pat)) (message (string-append "Bad regexp: " pat)))
              (else (k buf pat)))))))

(define (ibuffer-read-mode! k)
  (let* ((buf (current-buffer))
         (modes (let loop ((ns (ibuffer-filter-rows buf)) (out '()))
                  (if (null? ns) (sort out)
                      (let ((m (or (buffer-local-value 'mode-name (car ns)) "Fundamental")))
                        (loop (cdr ns) (if (and (string? m) (not (member m out))) (cons m out) out))))))
         (here (let ((r (list-current buf))) (and (string? r) (or (buffer-local-value 'mode-name r) "Fundamental")))))
    (completing-read "Filter by mode: " modes
      (lambda (m) (when (and (string? m) (not (equal? m ""))) (k buf m)))
      'default (or here ""))))

;; the rows whose text matches: a loaded buffer is read where it lives,
;; unsaved changes and all; a sleeping file is read off the disk by one
;; ripgrep over all of them, in a task, so the lane never waits on it
(define (ibuffer-content-hits! buf pat k)
  (let* ((rows (ibuffer-filter-rows buf))
         (live (filter (lambda (n) (and (buffer-exists? n) (ibuffer-re? pat (buffer-text n)))) rows))
         (asleep (filter (lambda (n) (and (not (buffer-exists? n))
                                          ;; a directory row is dired's: its text is a listing, not a file
                                          (let ((p (ibuffer-row-path n))) (and p (file-exists? p) (not (file-directory? p))))))
                         rows)))
    (if (null? asleep)
        (k live)
        (task-run!
          (lambda ()
            (let ((out (shell-command->string
                         (string-append project-ripgrep-program " -l -i --no-messages -e " (sh-quote pat) " --"
                                        (apply string-append
                                          (map (lambda (n) (string-append " " (sh-quote (ibuffer-row-path n)))) asleep)))
                         "/")))
              (filter (lambda (f) (not (equal? f ""))) (string-split out "\n"))))
          (lambda (ok? files)
            (k (append live
                       (if ok? (filter (lambda (n) (member (ibuffer-row-path n) files)) asleep) '()))))))))

;; the heading of the section the highlight is in: the row itself when it
;; is a heading, else the nearest heading above it
(define (ibuffer-section-at &optional buf)
  (let* ((buf (or buf (ibuffer-view)))
         (i (list-clamped-index buf))
         (es (list-entries buf)))
    (and i
         (let loop ((k (min i (- (length es) 1))))
           (cond ((< k 0) #f)
                 ((ibuffer-heading? (nth k es)) (nth k es))
                 (else (loop (- k 1))))))))

;; Scope the source by section key before text filtering. Keep the complete
;; source snapshot so widening never needs to refetch or lose the query.
(define (ibuffer-narrow-source buf source)
  (let ((scope (buffer-local-value 'ibuffer-narrow-group buf)))
    (if (not scope) source
        (let loop ((rows source) (inside #f) (out '()))
          (cond ((null? rows) (reverse out))
                ((ibuffer-heading? (car rows))
                 (let ((keep (equal? (ibuffer-heading-key (car rows)) (car scope))))
                   (loop (cdr rows) keep (if keep (cons (car rows) out) out))))
                (else (loop (cdr rows) inside (if inside (cons (car rows) out) out))))))))

(define-command "ibuffer-narrow-group" "Narrow this list to the section at point"
  (lambda ()
    (with-current-buffer (ibuffer-view) (lambda () (run-command "list-narrow-section")))))

(define-command "ibuffer-widen-group" "Show every section, keeping other filters"
  (lambda ()
    (with-current-buffer (ibuffer-view) (lambda () (run-command "list-widen-section")))))

(domain! 'buffers)
(effects! '(read))

;; the wall time of the last ibuffer-open!, one span per step: setup
;; (create/clear), display (display-buffer and the window pick), set-mode,
;; refresh (the fetch and the draw), goto-first
(define *ibuffer-open-timings* '())

(effects! '(write))

;; Reuse a buffer by group, never by the window displaying it.
(define (ibuffer-group-view! mode base)
  (let* ((group (frame-group))
         (here (window-buffer (active-window)))
         (fits? (lambda (b)
                  (and (buffer-known? b)
                       (equal? (buffer-local-value 'mode-name b) mode)
                       (equal? (buffer-group b) group))))
         ;; meta.db: this group's views in that mode, last used first
         (existing (filter fits?
                     (map car (cadr (meta-query (list 'modes (list mode)
                                                      'groups (if group (list group) '())
                                                      'hidden #t 'context-only #t)))))))
    (cond ((fits? here) here)
          ((pair? existing) (car existing))
          (else
            (let loop ((n 1))
              (let ((name (if (= n 1) base
                              (string-append base "<" (number->string n) ">"))))
                (if (buffer-known? name) (loop (+ n 1))
                    (begin
                      (buffer-create name)
                      (buffer-move-to-group! name group)
                      (ibuffer-view! name)
                      name))))))))

;; A listing previews its row as a peek: the real buffer in a window of
;; the layout (peek.scm). A row it cannot peek, as one of another group,
;; shows nothing.
(define (listing-preview! owner target)
  (when (and (buffer-known? owner) (buffer-known? target)
             (not (equal? owner target))
             (not (buffer-local-value 'ibuffer-prompt-home-window owner))
             (not (buffer-local-value 'listing-preview-disabled owner))
             (or (equal? (window-buffer (active-window)) owner)
                 (equal? (mb-list-target) owner))
             (not (equal? (buffer-local-value 'listing-preview-dismissed-row owner) target)))
    (listing-peek! owner target)))

(define (listing-preview-owner) (peek-owner))
(define (listing-preview-target) (peek-buffer))

(define-command "listing-preview-open-other" "Open the selected preview in another work window"
  (lambda ()
    (let* ((owner (listing-preview-owner))
           (target (listing-preview-target)))
      (if (and owner target)
          (begin
            (listing-preview-dismiss! owner)
            (let ((group (buffer-group target)))
              (when (and group (not (equal? group (frame-group))))
                (switch-to-group! group)))
            (show-in-other-work-window! target))
          (run-command "other-window"))))
  'modes '(list-mode))

(define (listing-preview-schedule! owner target)
  (let ((ticket (+ 1 (or (frame-local 'listing-preview-ticket) 0)))
        (key (string-append "listing-preview:" (selected-frame))))
    (set-frame-local! 'listing-preview-ticket ticket)
    (debounce-cancel! key)
    (unless (equal? target (buffer-local-value 'listing-preview-dismissed-row owner))
      (buffer-set-local! owner 'listing-preview-dismissed-row #f))
    (unless (and (string? target) (buffer-known? target))
      (listing-preview-dismiss! owner))
    (when (and (not (buffer-local-value 'listing-preview-disabled owner))
               (string? target) (buffer-known? target))
      (unless (equal? target (buffer-local-value 'listing-preview-dismissed-row owner))
        (buffer-set-local! owner 'listing-preview-dismissed-row #f)
        ;; The wait is for the first peek of a list: opening one lays the
        ;; frame out, and that should not happen while the user is still
        ;; travelling. Once the peek is up for this same list, the next row
        ;; only swaps its buffer, so it follows the point almost at once.
        (let ((delay (if (equal? (listing-preview-owner) owner) 40 180)))
          (debounce! key delay (lambda (ignored)
            (when (and (= ticket (or (frame-local 'listing-preview-ticket) 0))
                       (buffer-known? owner) (equal? (list-current owner) target))
              (listing-preview! owner target))) #f))))))

(define-command "ibuffer-toggle-preview" "Toggle automatic previews in this listing"
  (lambda ()
    (let* ((owner (ibuffer-view))
           (disabled (not (buffer-local-value 'listing-preview-disabled owner))))
      (buffer-set-local! owner 'listing-preview-disabled disabled)
      (listing-preview-dismiss! owner)
      (unless disabled
        (buffer-set-local! owner 'listing-preview-dismissed-row #f)
        (listing-preview! owner (list-current owner)))
      (message (if disabled "Previews off" "Previews on"))))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define (listing-preview-hide!)
  (let ((owner (listing-preview-owner)))
    (when owner
      (buffer-set-local! owner 'listing-preview-dismissed-row (listing-preview-target))
      (listing-preview-dismiss! owner))))

(define-command "listing-preview-dismiss" "Dismiss the peek; keep focus in its list"
  listing-preview-hide!)


(define (listing-preview-dismiss! owner)
  (set-frame-local! 'listing-preview-ticket (+ 1 (or (frame-local 'listing-preview-ticket) 0)))
  (debounce-cancel! (string-append "listing-preview:" (selected-frame)))
  (when (and owner (equal? owner (peek-owner)))
    (peek-dismiss! #t)))

(define (listing-quit! buf)
  (listing-preview-dismiss! buf)
  (when (equal? (window-buffer (active-window)) buf)
    ;; The listing remains available for reuse. Ordinary history owns return.
    (begin (window-unwind-or-close! (active-window)))))

(define (listing-preview--kept? view target)
  ;; RET on the row the peek shows keeps the peek and goes there
  (and (equal? view (peek-owner)) (equal? target (peek-buffer))
       (begin (peek-keep! #t) #t)))

(define (listing-visit! view target)
  ;; Leave the listing on the invoking window's history for q.
  (unless (listing-preview--kept? view target)
    (listing-preview-dismiss! view)
    (cond ((buffer-known? target)
           (let ((group (buffer-group target)))
             (when (and group (not (equal? group (frame-group)))) (switch-to-group! group)))
           (switch-to-buffer-in-chosen-pane! target))
          ((and (string? target) (file-exists? target)) (visit-in-group target (frame-group))))
    (when (and (equal? (current-buffer) target)
               (equal? (buffer-group view) (buffer-group target)))
      (let ((win (active-window)))
        (set-window-prev-buffers! win
          (cons view (filter (lambda (b) (not (equal? b view))) (window-prev-buffers win))))
        (set-window-restore! win #f)))))

(public! 'ibuffer-group-view! "(ibuffer-group-view! MODE BASE) — reuse a listing buffer owned by this group, or create one")
(public! 'listing-preview-schedule! "(listing-preview-schedule! OWNER TARGET) — debounce a peek of the selected row of OWNER")
(public! 'listing-preview! "(listing-preview! OWNER TARGET) — peek TARGET, the row of list OWNER, beside it; focus stays in the list")
(public! 'listing-preview-dismiss! "(listing-preview-dismiss! OWNER) — dismiss OWNER's peek")
(public! 'listing-preview-owner "(listing-preview-owner) -> the list whose peek is showing in this frame, or #f")
(catalog-meta! 'function "listing-preview-owner" 'effects '(read))
(public! 'listing-visit! "(listing-visit! VIEW TARGET) — leave VIEW and visit TARGET in its owning group")

(define (listing-visit-beside! view target)
  ;; the list stays where it is: the pick goes to the window already
  ;; showing it, else another one, split off when the list stands alone.
  ;; RET forgets the arrangement the list took; q no longer gives it back.
  ;; A list in the popup window is a utility: the pick goes to the window
  ;; you called it from, and the popup goes away.
  (transient-frame-abandon! 'ibuffer)
  (let* ((home (window-showing view))
         (popup (and home (boundp 'popper-window) (popper-window)))
         (popup (and popup (equal? popup home) popup)))
    (unless (listing-preview--kept? view target)
      (listing-preview-dismiss! view)
      (let* ((shown (and (buffer-known? target) (window-showing target)))
             ;; the list picks the pane, so mode affinity is the list's to keep:
             ;; a window of the pick's mode takes it before the other window,
             ;; which is often the empty pane a split or column-add just made.
             ;; A pane you choose yourself (an empty pane's actions) is not this.
             (mode (and (buffer-known? target) (buffer-local-value 'mode-name target)))
             (kin (and mode (find (lambda (w) (and (not (equal? w home)) (equal? (window-mode w) mode)))
                                  (map car (window-list))))))
        (cond (shown (select-window! shown))
              (popup (select-window! (or (popper-return-window)
                                         (begin (select-window! home) (get-other-window)))))
              (kin (select-window! kin))
              (home (select-window! home) (select-window! (get-other-window)))))
      (listing-visit! view target))
    ;; a kept peek is the pick too: the popup goes either way
    (when popup (popper-dismiss! popup))))

(public! 'listing-visit-beside! "(listing-visit-beside! VIEW TARGET) — visit TARGET in another window and keep VIEW where it is")
(public! 'listing-quit! "(listing-quit! BUFFER) — return through the invoking window's history and retain the listing")

;; open (or re-open) a view on SCOPE: *ibuffer* in ibuffer-mode unless a
;; view and its mode are named
(define (listing--come-here! buf)
  ;; The window that holds BUF moves to the front of the pane the user is
  ;; in, with its id and its history. Mode affinity would raise it in the
  ;; pane it was left in, and the list opened away from the user.
  (let* ((l (panes-layout))
         (here (and l (panes--selected-pane l)))
         (k (and here (let ((ks (panes-windows-holding l buf))) (and (pair? ks) (car ks))))))
    (when (and k (not (equal? (panes-pane-of l k) here)))
      (panes-apply! (panes-set-focus (panes-show (panes-move-window l k here) k buf) here)))))

(define (ibuffer-open! scope &optional view mode picker? options)
  (let* ((from (active-window))
         (buf (or view (ibuffer-group-view! (or mode "ibuffer-mode") *ibuffer-buffer*)))
         (t0 (monotonic-ms))
         (_a (buffer-create buf))
         ;; a closed view must not fall asleep: waking it cost 110-190 ms,
         ;; only for the refresh below to redraw it from nothing.
         (_p (buffer-set-local! buf 'buffer-pinned #t))
         (_b (buffer-set-local! buf 'ibuffer-scope scope))
         ;; Typed narrowing is temporary. Keep any mode-specific filters.
         (_c (list-clear-query! buf))
         ;; Drop any queued hidden redraw before displaying the buffer: the
         ;; refresh below draws it once, so showing it must not draw it twice.
         (_cl (begin (buffer-clear-dirty! buf 'list)
                     (buffer-set-local! buf 'list-render-fetch #f)))
         (t1 (monotonic-ms))
         ;; the window form is a transient frame mode: it takes the window
         ;; it was invoked in and gives the whole arrangement back on the
         ;; way out. Window history could not do that — quitting put the
         ;; history's buffer in this pane and lost what stood beside it.
         ;; The minibuffer form floats a shaped popup and takes no window,
         ;; so it records nothing.
         ;; a sidebar buffer opens in the sidebar, never in the user's pane
         (side? (and (not (buffer-local-value 'window-shape buf))
                     (boundp 'sidebar-buffer?) (sidebar-buffer? buf)))
         (_t (unless (or side? (buffer-local-value 'window-shape buf))
               (transient-frame-rearm! 'ibuffer buf)))
         ;; a list a command opens comes to the pane the user is in
         (_m (unless (or side? (buffer-local-value 'window-shape buf)) (listing--come-here! buf)))
         (_d (cond
               (side?
                 (let ((w (sidebar-show! buf)))
                   (if w (select-window! w) (switch-to-buffer-here! buf))))
               ((buffer-local-value 'window-shape buf)
                 (begin
                   (display-buffer buf)
                   (let ((w (window-showing-other buf from)))
                     (if w (select-window! w) (switch-to-buffer-here! buf)))))
               (else (switch-to-buffer-here! buf))))
         (t2 (monotonic-ms))
         ;; the mode goes on the VIEW, whatever buffer is current: a prompt
         ;; can be current here, and a floated switch leaves the work buffer
         ;; current. A set-mode! in the current buffer once turned a chat
         ;; into a read-only table. The refresh right below draws the
         ;; table; entering the mode must not draw it a first time.
         (_f (with-current-buffer buf
               (lambda ()
                 (with-list-mode-skip-render
                   (lambda () (set-mode! (or mode "ibuffer-mode")))))))
         (t3 (monotonic-ms))
         ;; a management table's headings are rows; a picker's are not
         (_i (buffer-set-local! buf 'ibuffer-heading-rows
                                (and (not picker?)
                                     (member (or mode "ibuffer-mode")
                                             (cons "ibuffer-pretty-mode" *ibuffer-view-modes*))
                                     #t)))
         (_opts (buffer-set-local! buf 'ibuffer-render-options (or options '())))
         (_tabs (if (plist-get (or options '()) 'tabs)
                    (ibuffer-tabs-start! buf from)
                    (list-tab-set! buf #f)))
         (_g (ibuffer-refresh! buf))
         (t4 (monotonic-ms))
         (_h (ibuffer-goto-first-row! buf))
         (t5 (monotonic-ms)))
    (set! *ibuffer-open-timings*
      (list 'setup (- t1 t0) 'display (- t2 t1) 'set-mode (- t3 t2)
            'refresh (- t4 t3) 'goto-first (- t5 t4)))
    buf))

(define (ibuffer-open-timings) *ibuffer-open-timings*)

(define (ibuffer-open-buffers! buffers)
  (ibuffer-open! (dedupe-names (filter buffer-known? buffers)))
  (list-preview! (ibuffer-view)))

;;; --- the minibuffer form ------------------------------------------------------
;;; C-x b and C-x c draw the same table in the minibuffer's form: the
;;; view opens in a popup under the work, and its filter line opens at
;;; once. You type and the rows narrow; C-n and C-p move the highlight;
;;; M-n and M-p jump section to section; TAB folds the section at hand;
;;; M-g cycles the grouping; RET takes the row you are on; C-g closes the
;;; table and puts the window back. RET on a heading folds or unfolds it
;;; and leaves the table open. The form has its own view buffer, so the
;;; sort and the folds of the window form stay what you set them to.
;;;
;;; The popup wears no chrome. A switcher you close in one keystroke
;;; needs no line numbers, no dashboard line and no modeline: the rows
;;; and the filter line are the whole surface.

(define *ibuffer-prompt-buffer* " *buffers*")
(add-display-rule! *ibuffer-prompt-buffer* 'shaped '(side bottom size 0.4))
(ibuffer-view! *ibuffer-prompt-buffer* 'sort 'recent)

(define-style! 'ibuffer-semantic-list "
/* The rows of a section sit in from the name that opens them. The text
   stays flush -- the nesting is drawn, not spelled -- so a copy of the
   table is still a table. No rule runs down the side: it clashed with
   the state dots. */
:is(buffers, chat-list) > .semantic-direct[level] {
  padding-left: 1.6ch;
}
:is(buffers, chat-list) > .semantic-direct[marked=true] {
  background: var(--list-marked-bg, color-mix(in srgb, var(--accent-fg, #7aa2f7) 22%, transparent));
}

/* A chat that is running says so without a word, and says it by colour.
   The dot does not breathe: a table is a thing to read, and nothing in
   it moves on its own. */

/* A heading leaves the grid: it is the line that opens a section, not a
   row of it, so it can wear its own tracking and weight. The tracking
   goes on the name alone -- the rule after it is drawn with box
   characters, and letter-spacing would break the line into dashes. */
:is(buffers, chat-list) > c-headline.line,
:is(buffers, chat-list) > c-headline .line { padding-top: 7px; white-space: pre; }
:is(buffers, chat-list) > c-headline.line-content,
:is(buffers, chat-list) > c-headline .line-content {
  white-space: pre; word-break: normal; overflow-wrap: normal;
  overflow: hidden; text-overflow: ellipsis; min-width: 0; max-width: 100%;
}
:is(buffers, chat-list) > c-headline c-label {
  display: inline; white-space: pre; word-break: normal; overflow-wrap: normal;
}
:is(buffers, chat-list) > c-headline c-text.accent {
  letter-spacing: 0.16em;
  font-weight: 600;
}
:is(buffers, chat-list) > c-headline c-text.faint { opacity: 0.6; }
")

(define-style! 'ibuffer-prompt "
.window.bare .dash-top { display: none; }
.window.bare .modeline { display: none; }
.window.bare .buf { padding-top: 2px; }
")

;; the keys the filter line answers while the table stands behind it
(define *ibuffer-prompt-legend*
  '(("C-n/C-p" "move") ("M-n/M-p" "section") ("TAB" "fold")
    ("M-g" "regroup") ("RET" "visit") ("C-g" "close")))

;; C-g ends the prompt, so the table it stood in front of goes with it:
;; the dock goes, the float goes, and a window that still shows the
;; table gives back what it covered.
(define (ibuffer-prompt-close! view &optional keep)
  (listing-preview-dismiss! view)
  ;; a dock is a pane of the frame: deleting it gives its rows back to
  ;; the windows it took them from, and the tree is as it was
  (window-undock! view)
  (when (equal? (float-buffer) view) (float-close!))
  (let ((w (window-showing view)))
    (when w (window-quit-restore! w)))
  (when (buffer-known? view) (buffer-kill! view))
  (set! *ibuffer-table-snapshots*
    (alist-delete *ibuffer-table-snapshots* view)))

;; the wall time of the last ibuffer-prompt-line!, the minibuffer setup
;; alone: (ibuffer-prompt-line-ms) reads it back
(define *ibuffer-prompt-line-ms* #f)

;; the filter line in front of VIEW, whose RET calls (PICK ROW CLOSE!):
;; CLOSE! puts the table away, and PICK says when
(define (ibuffer-prompt-line! view label pick)
  (let* ((t0 (monotonic-ms))
         (input (list-query view))
         (generation 0)
         (key (string-append "ibuffer-filter:" (selected-frame)))
         (apply-query (lambda ()
                        (with-buffer-display-update view
                          (lambda ()
                            (unless (equal? input (list-query view))
                              (list-set-query! view input)
                              (list-goto-first-entry view)
                              (ibuffer-preview! view))))))
         (flush (lambda ()
                  (set! generation (+ generation 1))
                  (debounce-cancel! key)
                  (apply-query)))
         (narrow (lambda (q)
                   (set! input q)
                   (set! generation (+ generation 1))
                   (let ((ticket generation))
                     (debounce! key ibuffer-filter-delay-ms
                       (lambda (ignored)
                         (when (and (= ticket generation) (equal? (mb-list-target) view))
                           (apply-query))) #f))))
         (done (lambda ()
                 (set! generation (+ generation 1))
                 (debounce-cancel! key)
                 (set! *mb-list-flush* #f)
                 (set! *mb-list-buffer* #f)
                 (set! *mb-list-prompt* #f))))
    (set! *mb-list-buffer* view)
    (set! *mb-list-prompt* label)
    (minibuffer-read* label '()
      (list (list 'change narrow)
            (list 'confirm
                  (lambda (q)
                    (set! input q)
                    (flush)
                    (done)
                    (let ((row (list-current view)))
                      (cond ((ibuffer-heading? row)
                             (ibuffer-toggle-fold! (ibuffer-heading-key row) view))
                            (else
                             (list-clear-query! view)
                             (pick row (lambda () (ibuffer-prompt-close! view row))))))))
            (list 'cancel
                  (lambda ()
                    (done)
                    (list-clear-query! view)
                    (ibuffer-prompt-close! view)))
            (list 'legend
                  (if (equal? (list-mode-of view) "ibuffer-mode")
                      (append *ibuffer-prompt-legend*
                        '(("C-c i" "info") ("C-c p" "pretty")))
                      *ibuffer-prompt-legend*))
            (list 'style "filter")))
    (set! *mb-list-flush* flush)
    (set! *ibuffer-prompt-line-ms* (- (monotonic-ms) t0))))

(define (ibuffer-prompt-line-ms) *ibuffer-prompt-line-ms*)

;; open VIEW on SCOPE in MODE as a popup, then its prompt line. The
;; classes and the line numbers go on before the display rule floats the
;; buffer: window-float-class! reads them when it writes the class.
(define (ibuffer-prompt! scope view mode label pick &optional shape options)
  (let ((home (active-window)))
    (buffer-create view)
    ;; the shape goes on before the display: the display reads it
    (buffer-set-locals! view
      (list 'line-numbers "off" 'window-classes "bare"
            'window-shape (or shape minibuffer-default-shape)))
    (ibuffer-open! scope view mode #t options)
    ;; Mode setup clears ordinary locals, so remember the invoking window
    ;; after the prompt view has been opened and initialized. The preview
    ;; borrows that window, and the window's leaf records what it covers.
    (buffer-set-local! view 'ibuffer-prompt-home-window home)
    ;; The prompt previews in a floating card, like the window form: its
    ;; invoking pane is the user's, not the preview's.
    ;; Cancel anything queued while initializing the prompt view.
    (listing-preview-dismiss! view)
    (let ((owner (listing-preview-owner)))
      (when owner (listing-preview-dismiss! owner)))
    (ibuffer-prompt-line! view label pick)
    (ibuffer-preview! view)))

;; what RET does with a row, in the window form and in the minibuffer
;; form alike: the table closes (CLOSE!), the frame enters the group that
;; holds the row, and the buffer takes a pane there. A row of the group
;; at hand, and a row no group holds, open where they are. A file no
;; buffer holds is visited where the table came from.
(define (ibuffer-pick! row close! &optional where)
  (cond ((not (string? row)) (message "no buffer here"))
        ;; the window form: a row you open from a list lands where you
        ;; were looking at it — the window beside the list, never the
        ;; window the list was using. End the preview first, or
        ;; CLOSE! spends itself on the preview and leaves the table up
        ((and (equal? where 'other) (buffer-known? row))
         (let ((w (window-showing row)))
           (when (preview-shown) (preview-end #t))
           (close!)
           (if (and w (window-exists? w) (equal? (window-buffer w) row))
               (select-window! w)
               (show-in-other-work-window! row))
           (group-current-recalculate!)))
        ((and (equal? where 'other) (file-exists? row))
         (preview-dismiss!)
         (close!)
         (let ((w (other-work-window-id (active-window))))
           (when w (select-window! w)))
         (visit-in-group row (group-here)))
        ;; the preview goes first: quit-window takes a preview before it
        ;; takes the table, so a table that shows one must end it here
        ;; or CLOSE! spends itself on the preview and leaves the table up.
        ;; Then the table closes: the arrangement the group it leaves
        ;; saves must not hold the window this table was in
        ((buffer-known? row)
         (preview-dismiss!)
         (close!)
         (switch-to-buffer-in-chosen-pane! row))
        ((file-exists? row)
         (preview-dismiss!)
         (close!)
         (visit-in-group row (group-here)))
        (else (message "no buffer here"))))

(define-command "ibuffer" "List buffers by group in a buffer"
  (lambda () (ibuffer-open! #f #f #f #f '(pretty #f info #t group-by group tabs #t))))

(define-command "ibuffer-tab-next" "Show the next tab of the list: all, group"
  (lambda ()
    (if (ibuffer-tab (current-buffer))
        (ibuffer-tab-step! (current-buffer) 1)
        (run-command "forward-char")))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define-command "ibuffer-tab-prev" "Show the previous tab of the list: all, group"
  (lambda ()
    (if (ibuffer-tab (current-buffer))
        (ibuffer-tab-step! (current-buffer) -1)
        (run-command "backward-char")))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define-command "ibuffer-pretty" "List buffers with the pretty table presentation"
  (lambda () (ibuffer-open! #f #f "ibuffer-pretty-mode" #f '(pretty #t))))

;; RET in the window form and RET in the minibuffer form are one act
;; (ibuffer-pick!). Only the presentation differs.
(define-command "ibuffer-visit"
  "Enter the selected buffer's group and show it; on a folded heading unfold it, on an open heading narrow to it"
  (lambda ()
    (let ((b (ibuffer-current)) (view (ibuffer-view)))
      (cond ((and (ibuffer-heading? b) (ibuffer-heading-folded? b))
             (ibuffer-toggle-fold! (ibuffer-heading-key b)))
            ((ibuffer-heading? b)
             (with-current-buffer view (lambda () (run-command "list-narrow-section"))))
            (else
             ;; RET opens the pick beside the table; only q leaves it
             (listing-visit-beside! view b)))))
  'modes '(ibuffer-mode ibuffer-pretty-mode))

(define-command "ibuffer-quit" "Dismiss the preview, else give the frame back"
  (lambda ()
    (let ((popup (and (boundp 'popper-window) (popper-window))))
      (cond ((equal? (listing-preview-owner) (ibuffer-view))
             (listing-preview-hide!))
            ;; a list in the popup is a utility: q sends the popup away,
            ;; and an arrangement the list recorded before is no longer due
            ((and popup (equal? popup (window-showing (ibuffer-view))))
             (transient-frame-abandon! 'ibuffer)
             (popper-close! popup))
            (else
             (listing-preview-dismiss! (ibuffer-view))
             ;; a transient frame mode gives the arrangement back whole;
             ;; with nothing recorded — the minibuffer form, or a table
             ;; that stopped standing — the ordinary quit still answers
             (unless (transient-frame-exit! 'ibuffer)
               (listing-quit! (ibuffer-view)))))))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define-command "ibuffer-refresh" "Refresh the buffer table"
  (lambda () (ibuffer-refresh!))
  'modes '(ibuffer-mode ibuffer-pretty-mode))

(define-command "ibuffer-toggle-filter-group"
  "Fold or unfold the rows under the row at point, else the section at point"
  (lambda ()
    (let* ((buf (ibuffer-view))
           (here (list-current buf)))
      (if (and (string? here) (list-row-hidden buf here))
          (list-toggle-children! buf)
          (let ((row (ibuffer-section-at)))
            (if row
                (ibuffer-toggle-fold! (ibuffer-heading-key row))
                (message "no section here"))))))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define-command "ibuffer-toggle-all-filter-groups"
  "Fold every section, or open them all when all are folded"
  (lambda () (ibuffer-toggle-fold-all!))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define-keymap! "ibuffer-filter-map")
(for-each (lambda (p) (define-key "ibuffer-filter-map" (car p) (cadr p)))
  '(("m" "ibuffer-filter-by-mode") ("M" "ibuffer-filter-by-derived-mode")
    ("n" "ibuffer-filter-by-name") ("f" "ibuffer-filter-by-filename")
    ("F" "ibuffer-filter-by-directory") ("." "ibuffer-filter-by-file-extension")
    ("c" "ibuffer-filter-by-content") ("*" "ibuffer-filter-by-starred-name")
    ("v" "ibuffer-filter-by-visiting-file") ("i" "ibuffer-filter-by-modified")
    ("!" "ibuffer-negate-filter") ("|" "ibuffer-or-filter")
    ("p" "ibuffer-pop-filter") ("/" "ibuffer-filter-disable")))

;; Key panels name what each filter keeps, not the command behind it.
(for-each (lambda (p) (command-label! (car p) (cadr p)))
  '(("ibuffer-filter-by-name" "name (regex)") ("ibuffer-filter-by-content" "contents (regex)")
    ("ibuffer-filter-by-mode" "mode") ("ibuffer-filter-by-derived-mode" "mode, derived too")
    ("ibuffer-filter-by-filename" "file path") ("ibuffer-filter-by-directory" "directory")
    ("ibuffer-filter-by-file-extension" "extension") ("ibuffer-filter-by-starred-name" "*special* names")
    ("ibuffer-filter-by-visiting-file" "files only") ("ibuffer-filter-by-modified" "unsaved")
    ("ibuffer-negate-filter" "negate last") ("ibuffer-or-filter" "or last two")
    ("ibuffer-pop-filter" "drop last") ("ibuffer-filter-disable" "clear all")))
(for-each (lambda (p) (command-label! (car p) (cadr p)))
  '(("ibuffer-visit" "visit") ("ibuffer-kill" "kill buffer") ("ibuffer-group-kill" "kill group")
    ("ibuffer-quit" "quit") ("ibuffer-refresh" "refresh") ("ibuffer-toggle-preview" "preview")
    ("ibuffer-toggle-filter-group" "fold section") ("ibuffer-toggle-all-filter-groups" "fold all")
    ("ibuffer-next-group" "next section") ("ibuffer-previous-group" "previous section")
    ("ibuffer-tab-next" "next tab") ("ibuffer-tab-prev" "previous tab")
    ("ibuffer-toggle-pretty" "pretty view") ("ibuffer-toggle-info" "info column")))

(define-command "ibuffer-filter-by-mode" "Keep the buffers in one major mode"
  (lambda () (ibuffer-read-mode! (lambda (buf m) (ibuffer-filter-add! buf (list "mode" m))))))

(define-command "ibuffer-filter-by-derived-mode" "Keep the buffers in a mode or a mode derived from it"
  (lambda () (ibuffer-read-mode! (lambda (buf m) (ibuffer-filter-add! buf (list "derived" m))))))

(define-command "ibuffer-filter-by-name" "Keep the buffers whose name matches a regexp"
  (lambda () (ibuffer-read-regex! "name" (lambda (buf p) (ibuffer-filter-add! buf (list "name" p))))))

(define-command "ibuffer-filter-by-filename" "Keep the buffers whose file name matches a regexp"
  (lambda () (ibuffer-read-regex! "filename" (lambda (buf p) (ibuffer-filter-add! buf (list "file" p))))))

(define-command "ibuffer-filter-by-directory" "Keep the buffers whose directory matches a regexp"
  (lambda () (ibuffer-read-regex! "directory" (lambda (buf p) (ibuffer-filter-add! buf (list "dir" p))))))

(define-command "ibuffer-filter-by-file-extension" "Keep the buffers whose file has an extension"
  (lambda ()
    (let ((buf (current-buffer)))
      (read-string "Filter by extension: "
        (lambda (x)
          (when (and (string? x) (not (equal? x "")))
            (ibuffer-filter-add! buf (list "ext" (if (string-prefix? "." x) (substring x 1 (string-length x)) x)))))))))

(define-command "ibuffer-filter-by-content" "Keep the buffers whose text matches a regexp; a sleeping file is searched with ripgrep"
  (lambda ()
    (ibuffer-read-regex! "content"
      (lambda (buf p)
        (message "Searching the buffers...")
        (ibuffer-content-hits! buf p
          (lambda (hits) (ibuffer-filter-add! buf (list "content" p hits))))))))

(define-command "ibuffer-filter-by-starred-name" "Keep the buffers whose name starts with *"
  (lambda () (ibuffer-filter-add! (current-buffer) (list "starred" "*"))))

(define-command "ibuffer-filter-by-visiting-file" "Keep the buffers that visit a file"
  (lambda () (ibuffer-filter-add! (current-buffer) (list "visiting" "file"))))

(define-command "ibuffer-filter-by-modified" "Keep the file buffers with unsaved changes"
  (lambda () (ibuffer-filter-add! (current-buffer) (list "modified" "unsaved"))))

(define-command "ibuffer-negate-filter" "Turn the newest filter into its opposite"
  (lambda ()
    (let* ((buf (current-buffer)) (fs (list-filters buf)))
      (if (null? fs) (message "no filter")
          (begin (buffer-set-local! buf 'list-filters (cdr fs))
                 (ibuffer-filter-add! buf (list "not" (ibuffer-filter-label (car fs)) (car fs))))))))

(define-command "ibuffer-or-filter" "Join the two newest filters: keep a buffer either one keeps"
  (lambda ()
    (let* ((buf (current-buffer)) (fs (list-filters buf)))
      (if (< (length fs) 2) (message "or needs two filters")
          (let ((a (cadr fs)) (b (car fs)))
            (buffer-set-local! buf 'list-filters (cddr fs))
            (ibuffer-filter-add! buf (list "or" (string-append (ibuffer-filter-label a) " | " (ibuffer-filter-label b)) a b)))))))

(define-command "ibuffer-pop-filter" "Drop the newest filter"
  (lambda () (run-command "list-filter-pop")))

(define-command "ibuffer-filter-disable" "Drop every filter"
  (lambda ()
    (let ((buf (current-buffer)))
      (list-filter-clear! buf)
      (list-goto-first-entry buf)
      (message "Filters off"))))

(define-command "ibuffer-toggle-sorting-mode"
  "Cycle the order inside a section: name, recent, size"
  (lambda ()
    (let ((next (ibuffer-cycle-after (ibuffer-sort) *ibuffer-sorts*)))
      (ibuffer-set-sort! next)
      (message (string-append "sorted by " (symbol->string next))))))

(define-command "ibuffer-do-sort-by-alphabetic" "Order the rows of a section by name"
  (lambda () (ibuffer-set-sort! 'name)))

(define-command "ibuffer-do-sort-by-recency" "Order the rows of a section by last use"
  (lambda () (ibuffer-set-sort! 'recent)))

(define-command "ibuffer-toggle-grouping"
  "Cycle what a section is: group, mode, directory"
  (lambda ()
    (let ((next (ibuffer-cycle-after (ibuffer-grouping) (ibuffer-groupings-for (ibuffer-view)))))
      (ibuffer-set-grouping! next)
      (message (string-append "grouped by " (symbol->string next))))))

;; Both listing forms preview an isolated text copy in the popup.
(define *ibuffer-preview-generation* 0)
(define *ibuffer-preview-requests* '())

;; Row motion schedules an isolated card; it never visits the source buffer.
(define (ibuffer-preview! &optional buf b)
  (let* ((owner (or buf (ibuffer-view)))
         ;; the prompt view can be gone already: a cancel closes it, and
         ;; the close kills it, while the open is still returning
         (target (and (buffer-known? owner) (or b (ibuffer-current owner)))))
    ;; A section is navigation, not a request to clear the last preview.
    (when (and target (not (ibuffer-heading? target)))
      ;; Explicit row navigation can reopen a dismissed card.
      (buffer-set-local! owner 'listing-preview-dismissed-row #f)
      (listing-preview-schedule! owner target))))

(define-command "ibuffer-next-group" "Move to the next group in this buffer list"
  (lambda () (list-move-section! (ibuffer-view) 1))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))
(define-command "ibuffer-previous-group" "Move to the previous group in this buffer list"
  (lambda () (list-move-section! (ibuffer-view) -1))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(define-command "ibuffer-next" "Move down to the next buffer"
  (lambda () (list-move! 1)))

(define-command "ibuffer-prev" "Move up to the previous buffer"
  (lambda () (list-move! -1)))


;;; --- C-. on a row: the verbs the row has no key for ---------------------------
;;; The row at point is a typed target, so the stock embark menu offers
;;; the buffer verbs. A verb acts on the marked rows when the table has
;;; marks, and on the row at point when it has none: the rule every list
;;; follows. "here" always means the group the frame stands in.

(effects! '(write))

;; every table that draws ibuffer rows answers with the same target
(define (ibuffer-target-at buf)
  (let ((row (list-current buf)))
    (and (string? row) (list 'buffer row row))))

(register-target-provider! "ibuffer-mode" ibuffer-target-at)

;; the buffers a C-. verb acts on: the table's targets in a table, else
;; the one row the menu named
(define (ibuffer-act-buffers id)
  (let ((buf (current-buffer)))
    (filter buffer-known?
            (if (ibuffer-view? buf)
                (filter string? (ibuffer-targets buf))
                (list id)))))

(define (ibuffer-act-refresh!)
  (let ((buf (current-buffer)))
    (when (ibuffer-view? buf) (list-refresh! buf))))

;; a verb that takes the whole selection; ACT reads the buffer names
(define (ibuffer-act act)
  (lambda (id)
    (let ((targets (ibuffer-act-buffers id)))
      (if (null? targets)
          (message "no buffer here")
          (begin (act targets) (ibuffer-act-refresh!))))))

(register-actions! 'buffer
  (list
    (list "go"
          (lambda (id)
            (ibuffer-pick! id (lambda () (run-command "quit-window")) 'other)))
    (list "move here" (ibuffer-act group-move-buffers-here!))
    (list "split window"
          (ibuffer-act
            (lambda (targets) (panes-split-off! targets))))
    ;; the two that ask for a group are the commands themselves: they
    ;; read the same marks the table shows
    (list "add to group" (lambda (id) (run-command "group-add")))
    (list "move to group" (lambda (id) (run-command "group-move")))
    (list "remove here"
          (ibuffer-act
            (lambda (targets)
              (let ((id (group-here)))
                (if id
                    (begin
                      (for-each (lambda (b) (buffer-remove-group! b id)) targets)
                      (run-hooks 'group-membership-hook)
                      (message (string-append "Removed " (number->string (length targets))
                                              " from " (group-name id))))
                    (message "There is no group here"))))))
    (list "save"
          (ibuffer-act
            (lambda (targets)
              (for-each (lambda (b)
                          (with-current-buffer b (lambda () (buffer-save!))))
                        (filter buffer-path targets))
              (message "saved"))))
    (list "kill"
          (lambda (id)
            (let ((buf (current-buffer)))
              (ibuffer-kill-targets! buf (ibuffer-act-buffers id) 0 0))))))

(effects! '(destroy))

(define (ibuffer-kill-targets! view targets killed kept)
  ;; Confirm serially: one minibuffer question at a time, and every target
  ;; goes through the same high-level policy as C-x k. The layout is
  ;; frozen, so the frame is repaired once for the batch; a question
  ;; thaws it, and the answer freezes it again for the rest.
  (with-layout-freeze (lambda () (ibuffer-kill-targets--step! view targets killed kept))))

(define (ibuffer-kill-targets--step! view targets killed kept)
  (if (null? targets)
      (begin
        (when (buffer-known? view) (list-refresh! view))
        (message
          (string-append "killed " (number->string killed) " buffers"
                         (if (> kept 0)
                             (string-append "; kept " (number->string kept))
                             ""))))
      (let ((target (car targets)))
        (if (not (and (string? target) (buffer-known? target)))
            (ibuffer-kill-targets! view (cdr targets) killed kept)
            (kill-buffer-confirm! target
              (lambda (killed?)
                (when (and killed? (buffer-known? view))
                  (list-unmark-key! view target)
                  ;; The card is a separate buffer: killing its original
                  ;; cannot remove the copy or its floating window.
                  (let ((copy (preview-buffer)))
                    (when (and (equal? (listing-preview-owner) view)
                               (equal? (buffer-local-value 'listing-preview-source copy) target))
                      (listing-preview-dismiss! view))))
                (ibuffer-kill-targets! view
                                      (cdr targets)
                                      (+ killed (if killed? 1 0))
                                      (+ kept (if killed? 0 1)))))))))

;; k on a group row is the group's kill: every member, then the group
;; itself. Killing the members one by one would leave the group behind,
;; empty, which is not what the row you are on stands for.
(define-command "ibuffer-kill" "Kill the marked buffers or the row at point; on the heading of a group, ask, then kill the group"
  ;; on a group heading with no marks, k is the group kill: it asks first,
  ;; because it takes every member and the group itself. On any other
  ;; heading it takes the members the filter shows.
  (lambda ()
    (let* ((view (current-buffer))
           (row (ibuffer-current view))
           (g (and (ibuffer-heading? row)
                   (equal? (ibuffer-grouping view) 'group)
                   (equal? (list-targets view) (list row))
                   (ibuffer-group-at view))))
      (if g
          (y-or-n (string-append "Kill group " (group-display-name g) " and its "
                                 (number->string (length (filter string? (ibuffer-heading-members row))))
                                 " buffers? ")
                  (lambda () (run-command "ibuffer-group-kill")))
          (ibuffer-kill-targets! view (ibuffer-targets view) 0 0))))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

;; the group at point: under group sectioning, the section's group;
;; otherwise the group of the buffer on the row
(define (ibuffer-group-at &optional buf)
  (let* ((buf (or buf (ibuffer-view)))
         (row (ibuffer-current buf))
         (heading (ibuffer-section-at buf)))
    (cond ((and (equal? (ibuffer-grouping buf) 'group) heading)
           (let ((key (ibuffer-heading-key heading)))
             (and (string-prefix? "group:" key)
                  (> (string-length key) 6)
                  (substring key 6 (string-length key)))))
          ((and (string? row) (buffer-known? row)) (buffer-group row))
          (else #f))))

(define-command "ibuffer-group-kill"
  "Kill the group at point: every member, then the group itself"
  (lambda ()
    (let ((g (ibuffer-group-at))
          (view (ibuffer-view)))
      (if g
          (begin (group-kill! g)
                 (when (buffer-known? view) (ibuffer-refresh! view)))
          (message "no group here"))))
  'modes '(ibuffer-mode chat-list-mode isubagents-mode ibuffer-pretty-mode))

(effects! '(read))

;;; --- the template -------------------------------------------------------------
;;; Every view is one list mode built from these options. A view's own
;;; mode overrides a few: its buffer, its title, its noun, its rows, its
;;; flags. Its keys ADD to the template's, and a flag key binds last, so
;;; a view's flag wins over the template's command on the same key.

;; a view's own key bar, else the template's
(define (ibuffer-footer buf default)
  (let ((own (ibuffer-view-default buf 'footer)))
    (if own (own buf) (default buf))))

;; Every fn here is called by NAME through a lambda: the plist is built
;; once, and a hot reload that redefines a fn must reach the mode. A
;; procedure stored by value stays the old one, and the old cells fn
;; calling a new heading fn was an arity error in the live editor.
;; A section with no edge is a run of rows that happen to follow a
;; name. Its members hang off a spine, and the row says it belongs to
;; one. A grouped table puts every live row under a heading; a flat one
;; has headings only over rows that are not buffers, the saved chats.
(define (ibuffer-row-in-section? buf entry)
  (or (not (equal? (ibuffer-grouping buf) 'none))
      (not (buffer-known? entry))))

;; The id a buffer row keys by: the buffer's registry id, which a rename
;; keeps; a row that names no buffer (a saved chat's path) is its own key.
(define (ibuffer-row-id b)
  (if (string? b)
      (or (let ((row (assoc b *ibuffer-row-locals*))
                (tail (member 'id *ibuffer-row-local-keys*)))
            (and row tail
                 (list-ref row (- (+ (length *ibuffer-row-local-keys*) 1) (length tail)))))
          (let ((rows (cadr (buffer-rows (list 'names (list b) 'hidden #t 'context-only #t 'fields '(id))))))
            (and (pair? rows) (cadr (car rows))))
          b)
      b))

;; The renderer keeps a whitelist of attribute names, so a row says how
;; deep it sits with 'level -- a name the whitelist already carries --
;; and the style rules hang the spine and the indent off that.
(define (ibuffer-composml-record buf entry)
  (if (ibuffer-heading? entry) (list 'tag "c-headline" 'layout "columns" 'attrs '(("face" "fixed-pitch")))
    (list 'tag (if (equal? (list-mode-of buf) "chat-list-mode") "chat-entry" "buffer") 'layout "columns"
          'attrs (append (list (list "name" entry)
                               (list "modified" (if (ibuffer-row-modified? entry) "true" "false"))
                               (list "marked" (if (equal? (list-mark-of buf entry) " ") "false" "true")))
            ;; only a row that sits under a heading says so, so the style
            ;; rules can ask for the attribute itself and never a value
            (if (ibuffer-row-in-section? buf entry) (list (list "level" "1")) '())
            (if (buffer-exists? entry)
              (list (list "mode" (or (buffer-local-value 'mode-name entry) ""))
                    (list "bytes" (buffer-size entry))) '())))))

(define (ibuffer-composml-fields buf entry)
  (let* ((chat? (equal? (list-mode-of buf) "chat-list-mode"))
         (layout (plist-get (list-active-layout buf) 'name))
         (all (cond ((equal? layout 'narrow) *ibuffer-narrow-fields*)
                    ((equal? layout 'compact) *ibuffer-compact-fields*)
                    (else *ibuffer-wide-fields*))))
    (map (lambda (tag) (if (string? tag) (list 'tag tag) tag))
      (append (list (if chat? "chat-state" "buffer-state") "buffer-icon"
                    (if (ibuffer-heading? entry)
                        (list 'tag "c-label" 'class "f-bold")
                        (if chat? "chat-name" "buffer-name")))
        (map (lambda (f)
          (cond
            ((equal? (car f) 'size) (if chat? "chat-tokens" "buffer-size"))
            ((equal? (car f) 'mode) (if chat? "chat-state" "buffer-mode"))
            ((equal? (car f) 'group) "buffer-group")
            ((memq (car f) *ibuffer-opt-in-fields*) "chat-tokens")
            (else "buffer-activity"))) (ibuffer-fields buf all))))))

(define (ibuffer--source-buffers buf)
  (filter (lambda (r) (and (string? r) (buffer-known? r)))
          (or (list-filter-source buf) (list-entries buf) '())))

(define (ibuffer-mode-facet-options buf)
  (let* ((bufs (ibuffer--source-buffers buf))
         (modes (dedupe-names (map ibuffer-buffer-label bufs)))
         (sorted (map cadr (sort (map (lambda (m) (list (string-downcase m) m)) modes))))
         (parent-in-set (lambda (m)
                          (let loop ((p (mode-parent m)) (seen (list m)))
                            (cond ((or (not p) (member p seen)) #f)
                                  ((member p sorted) p)
                                  (else (loop (mode-parent p) (cons p seen)))))))
         (roots (filter (lambda (m) (not (parent-in-set m))) sorted))
         (children-of (lambda (p) (filter (lambda (m) (equal? (parent-in-set m) p)) sorted)))
         (count-of (lambda (m)
                     (length (filter (lambda (b)
                                       (let ((bm (ibuffer-buffer-label b)))
                                         (or (equal? bm m) (derived-mode? bm m))))
                                     bufs)))))
    (let walk ((ms roots) (depth 0))
      (apply append
        (map (lambda (m)
               (let ((label (if (= depth 0) m
                                (string-append (make-string (* (- depth 1) 2) " ") "  └ " m)))
                     (cnt (number->string (count-of m))))
                 (cons (list label m cnt)
                       (walk (children-of m) (+ depth 1)))))
             ms)))))

(define (ibuffer-group-facet-options buf)
  (let* ((bufs (ibuffer--source-buffers buf))
         (groups (dedupe-names (filter (lambda (g) (not (equal? g "")))
                                       (map ibuffer-row-group-label bufs))))
         (sorted (map cadr (sort (map (lambda (g) (list (string-downcase g) g)) groups)))))
    (map (lambda (g)
           (list g g (number->string (length (filter (lambda (b) (equal? (ibuffer-row-group-label b) g)) bufs)))))
         sorted)))

(define (ibuffer-dir-facet-options buf)
  (let* ((bufs (ibuffer--source-buffers buf))
         (dirs (dedupe-names (filter string?
                                     (map (lambda (b) (let ((p (ibuffer-row-path b))) (and p (ibuffer-dir-of p)))) bufs))))
         (sorted (map cadr (sort (map (lambda (d) (list (string-downcase d) d)) dirs)))))
    (map (lambda (d)
           (list d d (number->string (length (filter (lambda (b) (let ((p (ibuffer-row-path b))) (and p (equal? (ibuffer-dir-of p) d)))) bufs)))))
         sorted)))

(define (ibuffer-state-facet-options buf)
  (let ((bufs (ibuffer--source-buffers buf)))
    (list (list "modified" "modified"
                (number->string (length (filter (lambda (b) (and (buffer-path b) (buffer-modified? b))) bufs))))
          (list "visiting file" "visiting"
                (number->string (length (filter (lambda (b) (buffer-path b)) bufs))))
          (list "starred" "starred"
                (number->string (length (filter (lambda (b) (string-prefix? "*" b)) bufs)))))))

(define (ibuffer-facets buf)
  (list (list 'label "Mode" 'kind "mode" 'options ibuffer-mode-facet-options)
        (list 'label "Group" 'kind "group" 'options ibuffer-group-facet-options)
        (list 'label "Directory" 'kind "dir" 'options ibuffer-dir-facet-options)
        (list 'label "State" 'kind "state" 'options ibuffer-state-facet-options)))

(define *ibuffer-inline-filters*
  (list
    (list "m:" (lambda (buf e)
                 (if (not (string? e)) ""
                     (if (buffer-known? e)
                         (mode-ancestors (ibuffer-buffer-label e))
                         (list (ibuffer-row-label e)))))
          "major or derived mode")
    (list "g:" (lambda (buf e) (if (string? e) (ibuffer-row-group-label e) "")) "group")
    (list "d:" (lambda (buf e)
                 (let ((p (and (string? e) (ibuffer-row-path e))))
                   (if p (ibuffer-dir-of p) "")))
          "directory")
    (list "is:" (lambda (buf e)
                  (if (not (string? e)) ""
                      (string-join
                        (filter string?
                                (list (and (buffer-path e) (buffer-modified? e) "modified")
                                      (and (buffer-path e) "file")
                                      (and (string-prefix? "*" e) "starred")))
                        " ")))
          "state: modified, file, starred")))

(define *ibuffer-opts*
  (list
    ;; no face of its own: the rows draw in the font every list grid uses
    'composml-root (lambda (buf) (list 'tag "buffers"))
    'composml-record (lambda (buf entry) (ibuffer-composml-record buf entry))
    ;; no composml-fields: the rows draw as the grid todo draws, a title,
    ;; a column header and cells
    'doc (string-append
           "A traditional buffer management table. A section is a group, "
           "a mode, or a directory; < cycles the grouping. Rows inside a "
           "section sort by name or recency; > cycles the sort. "
           "TAB folds the rows under a row that has children, else the section at point. A narrow window shows the "
           "name and the age; a wider one adds the size and the mode, and "
           "a wide one the group. / searches the table by name, mode, or path, "
           "and \\ widens it. f filters as Emacs ibuffer's / does: f m mode, f n name, f f filename, f F directory, f . extension, f c contents (regexps fold case), f ! negates the newest filter, f | ors the two newest, f p pops one and f / drops them all. S-TAB folds every section. <left> and <right> switch the tabs: all and group; the buffers of a window or a pane are in the windows list, C-x w. "
           "M-o goes to the chat of the row at point, or of each marked row. SPC marks one row, * marks all shown rows, u "
           "unmarks one row, and U clears all marks. k kills now. d flags "
           "rows for killing, and x executes the flags. G puts the targets "
           "in a group, and K kills the group at point. RET enters the "
           "group of the row and focuses its buffer. C-. offers the "
           "verbs with no key: move here, remove here, add to "
           "group, move to group, save. A buffer is in one group, so moving is joining. g refreshes, and q quits.")
    'buffer *ibuffer-buffer*
    'category 'buffer
    'rows (lambda (buf) (ibuffer-rows buf))
    ;; the cells are kept for one draw: a redraw asks the rows again
    'before-draw (lambda (buf) (ibuffer-cells-clear!))
    'separator? (lambda (buf b) (ibuffer-separator? buf b))
    'section? (lambda (buf b) (ibuffer-heading? b))
    'section-members (lambda (buf head) (if (ibuffer-heading? head) (ibuffer-heading-members head) '()))
    'section-label (lambda (buf head) (if (ibuffer-heading? head) (ibuffer-heading-label head) ""))
    'unfold-section (lambda (buf head)
                      (when (and (ibuffer-heading? head) (ibuffer-heading-folded? head))
                        (ibuffer-toggle-fold! (ibuffer-heading-key head) buf)))
    'groupings (lambda (buf) (ibuffer-groupings-for buf))
    'current-grouping (lambda (buf) (ibuffer-grouping buf))
    'set-grouping (lambda (buf g)
                    (ibuffer-set-grouping! g buf)
                    (message (string-append "grouped by " (symbol->string g))))
    'facets ibuffer-facets
    'filters *ibuffer-inline-filters*
    ;; a row sits under its listed parent; the name cell takes the indent
    'parent (lambda (buf b) (let ((p (and (string? b) (ibuffer-row-parent b)))) (and p (list-key buf p))))
    ;; the name cell: after the dot and the icon, or the icon alone
    'nest-cell (lambda (buf) (if (ibuffer-dot? buf (ibuffer-layout-tags buf)) 2 1))
    'nest-flat? (lambda (buf) (ibuffer-nest-flat? buf))
    'markable? (lambda (buf b) (string? b))
    ;; a buffer row keys by the buffer's id, never its name: a rename
    ;; keeps the id, and a mark stays on the buffer it was put on. A row
    ;; that names no buffer keys by itself.
    'key (lambda (buf b)
           (if (ibuffer-heading? b)
               (string-append "section:" (ibuffer-heading-key b))
               (ibuffer-row-id b)))
    'match (lambda (buf row input) (ibuffer-match? buf row input))
    ;; what TAB and M-g mean to a prompt standing in front of this table
    'fold (lambda (buf)
            (let ((row (ibuffer-section-at buf)))
              (if row
                  (let ((key (ibuffer-heading-key row)))
                    (ibuffer-toggle-fold! key buf)
                    (ibuffer-goto-section! buf key))
                  (message "no section here"))))
    'regroup (lambda (buf)
               (let ((next (ibuffer-cycle-after (ibuffer-grouping buf)
                                                (ibuffer-groupings-for buf))))
                 (ibuffer-set-grouping! next buf)
                 (message (string-append "grouped by " (symbol->string next)))))
    'resort (lambda (buf)
              (let ((next (ibuffer-cycle-after (ibuffer-sort buf)
                                               *ibuffer-sorts*)))
                (ibuffer-set-sort! next buf)
                (message (string-append "sorted by " (symbol->string next)))))
    'overlays (lambda (buf b off ctx) (ibuffer-row-overlays buf b off ctx))
    'incremental-query?
      (lambda (old new)
        (or (equal? old new)
            (not (string-suffix? "-mode" (string-downcase (string-trim old))))))
    'source-refreshed (lambda (buf)
                        (ibuffer-search-forget! buf)
                        (ibuffer-source-facts! buf))
    'source-filter ibuffer-narrow-source
    'filter-delay-ms ibuffer-filter-delay-ms
    'filtered-heading
      ;; The filters and the row context are only wanted when MEMBERS is #f
      ;; and this has to work the visible rows out itself. Reading them
      ;; eagerly built one row context per section and threw it away: 41
      ;; sections at about 1.7ms each, on every draw of the table, which is
      ;; the same waste docs/LISTS.md rule 1 names.
      (lambda (buf head members)
        (let* ((visible (or members
                            (let ((filters (list-filters buf))
                                  (ctx (list-row-ctx buf)))
                              (filter (lambda (b) (list-entry-kept? buf b filters ctx))
                                      (ibuffer-heading-members head))))))
          (if (equal? visible (ibuffer-heading-members head)) head
              (ibuffer-heading (ibuffer-heading-label head) (ibuffer-heading-key head)
                               (nth 2 head) visible (ibuffer-heading-face head)))))
    'local-filter #t
    'incremental-filter #t
    'stamp (lambda (buf) (car (buffer-rows '(limit 0))))
    'layouts
      (list
        (list 'name 'narrow
              'max-cols (lambda (buf) (- ibuffer-narrow-cols 1))
              'columns (lambda (buf) (ibuffer-narrow-columns buf))
              'cells (lambda (buf b) (ibuffer-narrow-cells buf b))
              'meta (lambda (buf) (ibuffer-compact-meta buf))
              'footer (lambda (buf) (ibuffer-footer buf ibuffer-compact-footer)))
        (list 'name 'compact
              'max-cols (lambda (buf) (- ibuffer-compact-cols 1))
              'columns (lambda (buf) (ibuffer-compact-columns buf))
              'cells (lambda (buf b) (ibuffer-compact-cells buf b))
              'meta (lambda (buf) (ibuffer-compact-meta buf))
              'footer (lambda (buf) (ibuffer-footer buf ibuffer-compact-footer)))
        (list 'name 'wide
              'default #t
              'columns (lambda (buf) (ibuffer-wide-columns buf))
              'cells (lambda (buf b) (ibuffer-wide-cells buf b))
              'meta (lambda (buf) (ibuffer-wide-meta buf))
              'footer (lambda (buf) (ibuffer-footer buf ibuffer-wide-footer))))
    'title (lambda (buf) "Buffers")
    'meta (lambda (buf) (ibuffer-meta buf))
    'total (lambda (buf) (ibuffer-total buf))
    'compact #t
    ;; the rows the window can show and a few more: a row past them is
    ;; drawn when the reader moves there
    'page-size (lambda (buf) (ibuffer-page-size buf))
    'flags (list (list "d" "D" "kill"
                       (lambda (buf b)
                         (and (string? b)
                              (buffer-known? b)
                              (begin (buffer-kill! b) #t)))))
    'noun "buffer"
    'preview (lambda (buf b) (ibuffer-preview! buf b))
    'header-tabs (lambda (buf) (ibuffer-header-tabs buf))
    'filter (lambda (buf e f) (ibuffer-filter-row? buf e f))
    'keys '(("M-<down>" "ibuffer-next-group") ("M-<up>" "ibuffer-previous-group")
            ("<right>" "ibuffer-tab-next") ("<left>" "ibuffer-tab-prev")
            ;; / searches inline (with m:, g:, d:, is:, !, comma OR); f opens the facet picker
            ("/" "list-filter") ("f" "list-facets")
            ("M-n" "ibuffer-next-group") ("M-p" "ibuffer-previous-group")
            ("C-c i" "ibuffer-toggle-info") ("C-c p" "ibuffer-toggle-pretty")
            ("C-x o" "listing-preview-open-other") ("s-RET" "listing-preview-open-other")
            ("RET" "ibuffer-visit") ("M-o" "ibuffer-companion")
            ("C-c v" "ibuffer-toggle-preview")
            ;; p turns the row preview off
            ;; and on; C-p and <up> still move to the row above
            ("p" "ibuffer-toggle-preview")
            ("k" "ibuffer-kill")
            ("TAB" "ibuffer-toggle-filter-group") ("S-TAB" "ibuffer-toggle-all-filter-groups")
            ("G" "group-add") ("g" "ibuffer-refresh")
            ("q" "ibuffer-quit"))))

(define (ibuffer-plist-put plist key value)
  (let loop ((ps plist) (out '()) (found #f))
    (cond ((null? ps)
           (append (reverse out) (if found '() (list key value))))
          ((equal? (car ps) key)
           (loop (cddr ps) (cons value (cons key out)) #t))
          (else (loop (cddr ps) (cons (cadr ps) (cons (car ps) out)) found)))))

(define (ibuffer-mode-opts overrides)
  (let loop ((os overrides) (opts *ibuffer-opts*))
    (if (null? os)
        opts
        (let ((key (car os)) (value (cadr os)))
          (loop (cddr os)
                (ibuffer-plist-put opts key
                  (if (equal? key 'keys)
                      ;; a mode's own key wins over the template's, and the
                      ;; merged table still names every key once
                      (append value
                              (filter (lambda (p) (not (assoc (car p) value)))
                                      (plist-get opts 'keys)))
                      value)))))))

(mode-icon! "ibuffer-mode" "")


(domain! 'buffers)
(effects! '(write))

(defcustom 'ibuffer-info #t
  "Show mode, group, and unsaved changes in buffer lists."
  'group 'buffers 'type 'boolean)

(defcustom 'ibuffer-group-by 'group
  "Group buffer lists by 'group, 'mode, 'directory, or 'none."
  'group 'buffers 'type 'choice)

(defcustom 'ibuffer-pretty #t
  "Align buffer list names and metadata."
  'group 'buffers 'type 'boolean)

(define (ibuffer-render-option buf key fallback)
  (let ((options (buffer-local-value 'ibuffer-render-options buf)))
    (if (and options (list-plist-key? options key)) (plist-get options key) fallback)))

(define (ibuffer-pretty? buf) (ibuffer-render-option buf 'pretty ibuffer-pretty))
(define (ibuffer-info? buf) (ibuffer-render-option buf 'info ibuffer-info))

(define (ibuffer-set-render-option! buf key value)
  (buffer-set-local! buf 'ibuffer-render-options
    (ibuffer-plist-put (or (buffer-local-value 'ibuffer-render-options buf) '()) key value)))

;; Keep immutable display data outside buffer locals. Each source refresh
;; reads the required fields in one host call; filtering and formatting read
;; this snapshot. Never copy transcripts or render caches into the picker.
(define *ibuffer-table-snapshots* '())

;; Group labels depend on group/name configuration, not on a buffer refresh.
;; Share this immutable projection between snapshot loading and sectioning.
(define *ibuffer-table-group-label-cache* #f)
(define (ibuffer-table-group-labels)
  (let ((key (list *group-records* group-name-format *name-icons*)))
    (if (and *ibuffer-table-group-label-cache*
             (equal? key (car *ibuffer-table-group-label-cache*)))
        (cadr *ibuffer-table-group-label-cache*)
        (let ((labels (map (lambda (g)
                        (list (car g) (name-text (group-name-segments (car g)))))
                      *group-records*)))
          (set! *ibuffer-table-group-label-cache* (list key labels))
          labels))))


(define (ibuffer-table-load! buf names)
  (let* ((current (frame-group))
         (groups (ibuffer-table-group-labels))
         (db-rows (if (null? names)
                      '()
                      (cadr (buffer-rows (list 'names names
                                               'exclude-names (map car *ibuffer-views*)
                                               'exclude-modes *ibuffer-view-modes*
                                               'fields '(path modified size mode title summary group))))))
         (ordered (filter (lambda (r) r) (map (lambda (n) (assoc n db-rows)) names)))
         (eligible (filter (lambda (r)
                             (ibuffer-workspace-path? (nth 1 r)))
                           ordered))
         (rows
           (map (lambda (r)
             (let* ((name (car r)) (path (nth 1 r)) (mode (or (nth 4 r) ""))
                    (title (nth 5 r)) (summary (nth 6 r))
                    (chat? (derived-mode? mode "chat-mode"))
                    (label (if (and chat? (string-prefix? "*" name))
                               (cond ((and (string? title) (not (equal? title "")) (not (equal? title name))) title)
                                     ((string? summary) summary)
                                     (else name))
                               (if path (abbreviate-file-name path) name)))
                    (id (let ((held (nth 7 r))) (and (string? held) held)))
                    (group (if id (let ((g (assoc id groups))) (if g (cadr g) id)) "")))
               ;; NAME TITLE MODE GROUP MODIFIED PATH GROUP-ID SIZE. The template and
               ;; matcher consume only this value, never a live buffer.
               (list name label mode group (and path (nth 2 r)) (or path "")
                     id
                     (or (nth 3 r) 0)))) eligible)))
    (set! *ibuffer-table-snapshots*
      (take (cons (cons buf rows)
                    (alist-delete *ibuffer-table-snapshots* buf)) 16))))

(define (ibuffer-table-data buf name)
  (let ((view (assoc buf *ibuffer-table-snapshots*)))
    (and view (assoc name (cdr view)))))

(effects! '(pure))
(public! 'ibuffer-format
  "(ibuffer-format ROW INFO? [GROUP?]) — describe buffer columns as shared list-mode template fields")
(define (ibuffer-format row info? &optional group?)
  (if (not info?)
      (list (list (nth 1 row) "ibuffer-name" 84 'middle ""))
      (append
        (list
          (list (if (nth 4 row) "* " ". ") "ibuffer-info ibuffer-modified f-warn" #f 'end "")
          (list (nth 1 row) "ibuffer-name" 38 'middle "")
          (list (let ((size (nth 7 row)))
                  (if (number? size) (format-bytes size 'short 1) (or size "")))
                "ibuffer-info ibuffer-size f-dim" 8 'end "  ")
          (list (nth 2 row) "ibuffer-info ibuffer-mode f-dim" 24 'middle "  ")
          (list (let ((path (nth 5 row)))
                  (if (and path (not (equal? path ""))) (abbreviate-file-name path) "—"))
                "ibuffer-info ibuffer-file f-dim" 48 'middle "  "))
        (if group?
            (list (list (nth 3 row) "ibuffer-info ibuffer-group f-dim" 22 'end "  ")) '()))))

;; Headings carry member identities for folding and group actions. Drawing
;; one does not sum buffer sizes or read modified state again.
(define (ibuffer-table-heading label key kind members)
  (list label "" kind key (length members) 0 0 #f members))

(effects! '(read))
(define (ibuffer-table-sections buf data grouping)
  (if (equal? grouping 'none) (map car data)
      (let* ((current (frame-group))
             (groups (ibuffer-table-group-labels))
             (folded (ibuffer-collapsed buf))
             (ranked
               (sort (let loop ((rs data) (i 0) (out '()))
                 (if (null? rs) out
                   (let* ((r (car rs)) (id (nth 6 r))
                          (record (and id (assoc id groups)))
                          (label (cond ((equal? grouping 'mode) (nth 2 r))
                                       ((equal? grouping 'directory)
                                        (if (equal? (nth 5 r) "") "no file"
                                            (car (ibuffer-split-path (nth 5 r)))))
                                       (else (if record (cadr record) (or id "ungrouped")))))
                          (key (if (equal? grouping 'group) (string-append "group:" (or id "")) label))
                          (rank (if (equal? grouping 'group)
                                    (cond ((and id (equal? id current)) 0) (id 1) (else 2)) 0)))
                     (loop (cdr rs) (+ i 1)
                       (cons (list rank (string-downcase label) key i (car r) label) out))))))))
        (let runs ((rs ranked) (out '()))
          (if (null? rs) (apply append (reverse out))
              (let ((key (nth 2 (car rs))) (label (nth 5 (car rs))))
                (let take ((rest rs) (names '()))
                  (if (and (pair? rest) (equal? (nth 2 (car rest)) key))
                      (take (cdr rest) (cons (nth 4 (car rest)) names))
                      (let* ((members (reverse names)) (closed? (member key folded))
                             (head (ibuffer-table-heading label key
                                     (if closed? "folded" "separator") members)))
                        (runs rest (cons (if closed? (list head) (cons head members)) out)))))))))))

(define (ibuffer-table-rows buf)
  (let ((names (ibuffer-scope-names buf)) (order (ibuffer-sort buf)))
    (ibuffer-table-load! buf names)
    (let* ((data (cdr (assoc buf *ibuffer-table-snapshots*)))
           (ordered
             (cond ((equal? order 'recent) data)
                   (else (map cadr (sort (map (lambda (r) (list (string-downcase (nth 1 r)) r)) data)))))))
      (ibuffer-table-sections buf ordered (ibuffer-grouping buf)))))

(define (ibuffer-table-plain-template row info?)
  (if (not info?)
      (list (list (nth 1 row) "ibuffer-name" #f 'end ""))
      (list
        (list (if (nth 4 row) "* " "  ") "ibuffer-info ibuffer-modified f-warn" #f 'end "")
        (list (nth 1 row) "ibuffer-name" #f 'end "")
        (list (nth 2 row) "ibuffer-info ibuffer-mode f-dim" #f 'end "  ")
        (list (nth 3 row) "ibuffer-info ibuffer-group f-dim" #f 'end "  "))))

(define (ibuffer-table-header buf)
  (if (not (ibuffer-pretty? buf))
      (if (ibuffer-info? buf) "Name  Mode  Group" "Name")
      (let ((group? (not (equal? (ibuffer-grouping buf) 'group))))
        (string-append "Buffers\n"
          (if (ibuffer-info? buf)
              (car (list-format-template
                (cons (list "  " "ibuffer-info" #f 'end "")
                  (cdr (ibuffer-format '("" "Buffer" "Mode" "Group" #f "File" #f "Size") #t group?)))
                #t)) "Buffer")))))

(define (ibuffer-table-prepare-template buf)
  (let* ((snapshot (assoc buf *ibuffer-table-snapshots*))
         (data (if snapshot (cdr snapshot) '()))
         (pretty? (ibuffer-pretty? buf))
         (info? (ibuffer-info? buf))
         (group? (and pretty? (not (equal? (ibuffer-grouping buf) 'group)))))
    (lambda (buf row) (ibuffer-table-template row data group? info? pretty?))))

(define (ibuffer-table-template row data group? info? pretty?)
  (if (ibuffer-heading? row)
      (if (not pretty?)
          (list (list (ibuffer-heading-label row) "ibuffer-heading f-accent" #f 'end ""))
          (list
        (list (string-append "[ " (ibuffer-heading-label row) " ]") "ibuffer-heading f-accent f-bold" #f 'end "")
        (list (string-append (number->string (length (ibuffer-heading-members row))) " buffers")
              "ibuffer-section-info f-dim" #f 'end "  ")))
      (let* ((r (or (assoc row data) (list row row "" "" #f "" #f 0)))
             ;; Keep the file column separate from the display name.
             (r (if (or (not pretty?) (equal? (nth 5 r) "")) r
                    (cons (car r) (cons (cadr (ibuffer-split-path (nth 1 r))) (cddr r))))))
        (if pretty?
            (ibuffer-format r info? group?)
            (ibuffer-table-plain-template r info?)))))

(define (ibuffer-table-name buf row)
  (car (list-format-template ((ibuffer-table-prepare-template buf) buf row) (ibuffer-pretty? buf))))

(define (ibuffer-table-record buf row)
  (list 'tag (if (ibuffer-heading? row) "c-headline" "buffer")
        'attrs (if (and (ibuffer-heading? row) (ibuffer-pretty? buf)) '(("face" "header-line")) '())))

(define-style! 'ibuffer-picker "
/* Colors, selection and typography come from the theme's existing faces. */
buffers[profile=pretty] > c-headline.line { padding-top: 0; }
buffers[profile=pretty] > c-headline.line { display: flex; align-items: baseline; }
buffers[profile=pretty] .ibuffer-heading { display: flex; flex: 1; align-items: baseline; gap: 1ch; }
buffers[profile=pretty] .ibuffer-heading::after { content: ''; flex: 1; border-bottom: 1px dotted; }
buffers[profile=pretty] .ibuffer-section-info { padding-right: 1ch; }
")

(define (ibuffer-table-match? buf row input)
  (if (ibuffer-heading? row)
      (let loop ((members (ibuffer-heading-members row)))
        (and (pair? members) (or (ibuffer-table-match? buf (car members) input)
                                (loop (cdr members)))))
      (let* ((r (or (ibuffer-table-data buf row) (list row row "" "" #f "" #f 0)))
             (q (string-downcase (string-trim input))))
        (and r
          (if (and (string-suffix? "-mode" q) (not (string-index q " ")))
              (equal? (string-downcase (nth 2 r)) q)
              (completion-match?
                (string-join (list (car r) (nth 1 r) (nth 2 r) (nth 3 r) (nth 5 r)) " ")
                input 'substring))))))

(effects! '(write))
(define (ibuffer-table-redraw!)
  (let ((buf (or (mb-list-target) (current-buffer))))
    (when (member (list-mode-of buf) '("ibuffer-mode" "ibuffer-pretty-mode")) (list-redraw! buf))))

(define-command "ibuffer-toggle-info" "Toggle metadata in this buffer list"
  (lambda ()
    (let ((buf (or (mb-list-target) (current-buffer))))
      (ibuffer-set-render-option! buf 'info (not (ibuffer-info? buf)))
      (ibuffer-table-redraw!)))
  'modes '(ibuffer-mode chat-list-mode minibuffer-mode isubagents-mode ibuffer-pretty-mode))

(define-command "ibuffer-toggle-hidden" "Show the hidden buffers in this list too, or put them away"
  ;; the switch is a filter, hidden:on, the way dired-filter-dotfiles keeps
  ;; its dot filter: it reads in the filter line, / p pops it, / / drops it
  (lambda ()
    (let* ((buf (or (mb-list-target) (current-buffer)))
           (fs (list-filters buf)))
      (if (assoc "hidden" fs)
          (buffer-set-local! buf 'list-filters
            (filter (lambda (f) (not (equal? (car f) "hidden"))) fs))
          (list-filter-push! buf (list "hidden" "on")))
      ;; the filter changes what the source reads, so the rows are read again
      (list-refresh! buf)
      (list-goto-first-entry buf)
      (message (string-append "Filter: " (list-filters-text buf)))))
  'modes '(chat-list-mode))
(define-command "ibuffer-toggle-pretty" "Toggle this list's formatting and report redraw milliseconds"
  (lambda ()
    (let* ((buf (or (mb-list-target) (current-buffer)))
           (pretty? (not (ibuffer-pretty? buf)))
           (start (monotonic-ms)))
      (ibuffer-set-render-option! buf 'pretty pretty?)
      (ibuffer-table-redraw!)
      (message (string-append "Pretty " (if pretty? "on" "off")
                             " · redraw " (number->string (- (monotonic-ms) start)) " ms"))))
  'modes '(ibuffer-mode chat-list-mode minibuffer-mode isubagents-mode ibuffer-pretty-mode))

(define-list-mode! "ibuffer-mode" *ibuffer-opts*)
(mode-dismissible! "ibuffer-mode")
(mode-dismissible! "ibuffer-pretty-mode")

(define-list-mode! "ibuffer-pretty-mode"
  (ibuffer-mode-opts
    (list 'doc "A buffer picker. Type to narrow, RET to visit, C-g to cancel. Info and Pretty control its Scheme formatter; Group by chooses its sections."
          'rows ibuffer-table-rows
          'match ibuffer-table-match?
          'layouts '()
          'render ibuffer-table-name
          'prepare-template ibuffer-table-prepare-template
          'pretty ibuffer-pretty?
          'header ibuffer-table-header
          'filtered-heading
            (lambda (buf head members)
              (ibuffer-table-heading (ibuffer-heading-label head) (ibuffer-heading-key head)
                (nth 2 head) (or members (filter (lambda (row)
                  (ibuffer-table-match? buf row (list-query buf))) (ibuffer-heading-members head)))))
          ;; The formatter's switches may change without changing the query.
          'incremental-filter #f
          'overlays #f
          'composml-root (lambda (buf) (list 'tag "buffers" 'attrs
            (list (list "profile" (if (ibuffer-pretty? buf) "pretty" "plain")))))
          'composml-record ibuffer-table-record
          'composml-fields #f)))

(mode-keys! "minibuffer-mode"
  '(("C-c i" "ibuffer-toggle-info") ("C-c p" "ibuffer-toggle-pretty")))

(define-key "ctl-x-map" "C-b" "ibuffer")

(category! 'buffers)
(catalog-meta! 'command "ibuffer-kill" 'domain 'buffers 'effects '(destroy))
(catalog-meta! 'command "ibuffer-group-kill" 'domain 'buffers 'effects '(destroy))
(public! 'ibuffer-refresh! "(ibuffer-refresh! [BUF]) — rebuild the table BUF, else the view at hand")
(public! 'ibuffer-open! "(ibuffer-open! SCOPE [VIEW MODE]) — open a table on SCOPE: #f for every buffer, a list, or a scope name")
(public! 'ibuffer-open-buffers! "(ibuffer-open-buffers! BUFFERS) — open ibuffer on exactly these known buffers")
(public! 'ibuffer-set-sort! "(ibuffer-set-sort! MODE [BUF]) — order the rows of a section by 'name, 'recent, or 'mode (mode, then name)")
(public! 'ibuffer-set-grouping! "(ibuffer-set-grouping! MODE [BUF]) — section the table by 'group, 'mode, or 'directory")
(public! 'ibuffer-toggle-fold! "(ibuffer-toggle-fold! KEY [BUF]) — fold or unfold the section KEY names")
(public! 'ibuffer-age-label "(ibuffer-age-label SECONDS) — \"now\", \"40s\", \"5m\", \"2h\", \"3d\", or \"\" for #f")
(public! 'ibuffer-kind! "(ibuffer-kind! NAME PLIST) — register a row kind: 'when? 'dot 'icon 'name 'size 'label 'last 'match 'face 'modified? 'parent fns of a row; a row follows its listed parent, indented")
(public! 'ibuffer-scope! "(ibuffer-scope! NAME THUNK) — register a named scope; a view's 'ibuffer-scope local names it")
(public! 'ibuffer-view! "(ibuffer-view! BUF . DEFAULTS) — register a table buffer with its default 'sort, 'grouping, and 'footer fn")
(public! 'ibuffer-define-grouping! "(ibuffer-define-grouping! LIST-MODE NAME SECTIONS-FN [DEFAULT?]) -- a list mode's own grouping: SECTIONS-FN (BUF ROWS) answers the rows under headings built with ibuffer-section; DEFAULT? makes it the mode's first")
(public! 'ibuffer-mode-opts "(ibuffer-mode-opts OVERRIDES) — the template's list-mode options with OVERRIDES; 'keys replace the template's by key, and add the rest")
(public! 'ibuffer-prompt! "(ibuffer-prompt! SCOPE VIEW MODE LABEL PICK) — the table in the minibuffer form: a bottom popup with its filter line; RET calls (PICK ROW CLOSE!)")
(public! 'ibuffer-pick! "(ibuffer-pick! ROW CLOSE! [WHERE]) — open a row: WHERE 'other keeps it in the window that previewed it, else the window the table leaves; CLOSE! closes the table")
(public! 'ibuffer-group-buckets "(ibuffer-group-buckets ROWS CURRENT GROUP-OF [ORDER]) — rows in (LABEL KEY MEMBERS FACE) buckets: this group, the others by name (ORDER 'recent: most recently used first), ungrouped")

(effects! '(read))
(public! 'ibuffer-starred-first "(ibuffer-starred-first ROWS) — ROWS with the starred ones first, each part in its order; ROWS itself when none is starred")
(public! 'ibuffer-grouping "(ibuffer-grouping [BUF]) — how the table BUF, else the view at hand, is sectioned: 'group, 'mode, 'directory, 'none, or a list mode's own key")
(public! 'ibuffer-groupings-for "(ibuffer-groupings-for BUF) — the groupings view BUF cycles through: its list mode's own first, then 'group 'mode 'directory 'none")
