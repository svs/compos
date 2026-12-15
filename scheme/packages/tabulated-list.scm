;;; tabulated-list.scm --- the one list buffer: rows, marks, flags, filters, pages.
;;;
;;; Emacs calls this tabulated-list-mode. Every list buffer in compos (dired,
;;; ibuffer, *chats*, mcp-hub, notmuch, the app tables) is this mode with a
;;; view: a title, columns, rows and a key bar, declared once with
;;; define-list-mode!. This file loads first from init.scm, before any
;;; package that declares a list.

;; debounce-delay below is a defcustom, and init.scm loads this file before custom
(require 'custom)
(require 'components)

;;; --- tabulated lists -----------------------------------------------------------
;;; Five buffers are the same buffer: dired, ibuffer, *chats*, mcp-hub and
;;; notmuch. Each had its own marks, its own filter stack, its own
;;; point-preserving refresh, its own n/p remap, and its own copy of
;;; "which entry is on the current line" — six copies of that one, with
;;; three different header-offset conventions between them.
;;;
;;; define-list-mode! owns all of it. A caller says where the rows come
;;; from and how one renders; everything else is the same list behaviour it
;;; was always going to need. It registers a real mode, so a restored list
;;; buffer comes back with its keys and its read-only flag instead of inert
;;; (S8), and the setup fn rebuilds from the buffer-locals like every other
;;; mode.
;;;
;;; A mode can have MANY buffers (dired: one per directory): every
;;; callback gets the buffer first, so rows and header can read the
;;; buffer's own locals. State — entries, marks, filters — is
;;; buffer-local already.
;;;
;;; OPTS is a plist:
;;;   buffer  the fixed buffer name, for one-buffer modes (list-mode-show!)
;;;   rows    (buf) -> entries. Any value; render turns one into a line.
;;;   render  (buf entry) -> one line, no trailing newline
;;;   key     (buf entry) -> a string identity, for marks. Default: the entry.
;;;   header  (buf) -> the header line, no trailing newline
;;;   keys    ((KEY COMMAND) ...)
;;;   remap   ((FROM-COMMAND TO-COMMAND) ...)
;;;   doc     what the list is for — "?" shows it above the key table
;;;   category  the marginalia category the entries belong to, so `/`
;;;             matches the annotation too — see list-match?
;;;   match   (buf entry input) -> #t to keep. What `/` means here.
;;;   filter  (buf entry filter) -> #t to keep. The mode's own filter kinds.
;;;   section-label (buf entry) -> the text of a section heading drawn as one whole row, rule and all
;;;   separator? (buf entry) -> #t for a section heading. Headings are not
;;;              choices. Filtering drops a heading when its section is empty.
;;;   section? (buf entry) -> #t for a row that starts a section. Default:
;;;            separator?. A selectable start (a folded section) stays
;;;            when its section is empty and it matches by itself.
;;;   selection-face  face name for the row at point. Omit it for no highlight.
;;;   fold    (buf) -> fold or unfold the section at point. TAB in a
;;;           prompt standing in front of this list calls it.
;;;   regroup (buf) -> cycle what a section is. M-g in that prompt calls it.

;; survives a reload of this file: every mode registered its options once
(define *list-modes* (if (boundp '*list-modes*) *list-modes* '()))

(define (list-mode-opts name)
  (let ((e (assoc name *list-modes*)))
    (if e (car (cdr e)) '())))

;; One draw reads the mode, its options and its profile once. A row reads
;; them many times, and each buffer-local read costs about 35 us, so a draw
;; of 150 rows spent over a second there. The memo is job-local: another
;; lane never sees it, and the draw removes it when it returns.
;; An entry is (BUF MODE OPTS PROFILE DEPTHS PARENTS).
(define (list-draw--entry buf)
  (let ((m (job-local 'list-draw)))
    (and (pair? m) (assoc buf m))))

(define (list-draw--put! buf entry)
  (let ((m (job-local 'list-draw)))
    (job-local-set! 'list-draw
      (cons entry (filter (lambda (e) (not (equal? (car e) buf))) (if (pair? m) m '()))))))

(define (with-list-draw-memo buf thunk)
  (if (list-draw--entry buf)
      (thunk)
      (let* ((old (job-local 'list-draw))
             (mode (buffer-local-value 'list-mode buf))
             (opts (list-mode-opts mode))
             (profile (list-active-layout buf)))
        (list-draw--put! buf (list buf mode opts profile
                                   (buffer-local-value 'list-row-depths buf)
                                   (buffer-local-value 'list-row-parents buf)))
        (unwind-protect thunk (lambda () (job-local-set! 'list-draw old))))))

;; the draw writes the depths and the parents after the nest; the memo
;; follows the write
(define (list-draw--rows! buf depths parents)
  (let ((e (list-draw--entry buf)))
    (when e
      (list-draw--put! buf (list buf (nth 1 e) (nth 2 e) (nth 3 e) depths parents)))))

(define (list-mode-of buf)
  (let ((e (list-draw--entry buf)))
    (if e (nth 1 e) (buffer-local-value 'list-mode buf))))

(define (list-plist-key? pl key)
  (let loop ((rest pl))
    (cond ((or (null? rest) (null? (cdr rest))) #f)
          ((equal? (car rest) key) #t)
          (else (loop (cdr (cdr rest)))))))

(define (list-layout-bound buf profile key)
  (let ((value (plist-get profile key)))
    (if (procedure? value) (value buf) value)))

;; Where narrow starts is the system's answer, not each view's: every
;; list turns at the same width, so a profile that calls itself narrow or
;; compact declares only WHICH columns survive. An explicit min-cols or
;; max-cols still wins. The headline at the top of a window turns at the
;; same two widths, and a mode there declares only WHICH segments survive.
(define narrow-cols 64)
(define compact-cols 100)

(define (list-layout-named-max profile)
  (let ((name (plist-get profile 'name)))
    (cond ((equal? name 'narrow) (- narrow-cols 1))
          ((equal? name 'compact) (- compact-cols 1))
          (else #f))))

(define (list-layout-match? buf profile width)
  (let ((minimum (list-layout-bound buf profile 'min-cols))
        (maximum (or (list-layout-bound buf profile 'max-cols)
                     (list-layout-named-max profile))))
    (or (plist-get profile 'default)
        (and (or minimum maximum)
             (or (not minimum) (>= width minimum))
             (or (not maximum) (<= width maximum))))))

(define (list-select-layout buf layouts width)
  (let loop ((rest layouts))
    (cond ((null? rest) '())
          ((list-layout-match? buf (car rest) width) (car rest))
          (else (loop (cdr rest))))))

;; Select one responsive profile per draw. Every option read then uses it.
(define (list-active-layout buf)
  ;; the cache answers first: working the profile out again means reading
  ;; the mode table and its layouts before finding out nothing changed.
  ;; A buffer's own 'list-view-opts go over the profile: a minor mode
  ;; draws the same rows another way (gallery-mode's tiles in Dired).
  (let* ((width (list-view-width buf))
         (cache (buffer-local-value 'list-layout-cache buf))
         (own (buffer-local-value 'list-view-opts buf))
         (profile (if (and (pair? cache) (equal? (car cache) width))
                      (cadr cache)
                      (let* ((opts (list-mode-opts (list-mode-of buf)))
                             (layouts (or (plist-get opts 'layouts) '()))
                             (p (list-select-layout buf layouts width)))
                        (when (buffer-exists? buf)
                          (buffer-set-local! buf 'list-layout-cache (list width p)))
                        p))))
    (if (pair? own) (append own (or profile '())) profile)))

(define (list-opt buf key)
  (let* ((e (list-draw--entry buf))
         (opts (if e (nth 2 e) (list-mode-opts (list-mode-of buf))))
         (profile (if e (nth 3 e) (list-active-layout buf))))
    (if (list-plist-key? profile key)
        (plist-get profile key)
        (plist-get opts key))))

;; how many lines of header sit above the first entry — a header may be
;; several lines, and every one of the five had hardcoded its own count
(define (list-header-lines buf)
  (length (list-head-lines buf)))

(define (list-header-text buf)
  (string-join (map car (list-head-lines buf)) "\n"))

;; the 0-based index of the entry line BUF's point is on, or #f above the
;; entries. BUF's own point, not (point): a context provider asks about a
;; list buffer while another buffer is current.
;; A buffer that has never been displayed has no point yet, and a list
;; built for a minibuffer prompt is asked about before it ever is. No
;; point is above the entries, the same answer as point 0.
(define (line-index-at buf header-lines)
  (let ((at (buffer-point buf)))
    (and (number? at)
         (let* ((before (substring-bytes (buffer-text buf) 0 at))
                (ln (- (length (string-split before "\n")) 1 header-lines)))
           (and (>= ln 0) ln)))))

(define (list-entries buf) (or (buffer-local-value 'list-entries buf) '()))

(define (list-key buf e)
  (let ((f (list-opt buf 'key)))
    (if f (f buf e) e)))

;; The entry on the current line, or #f when the list has no rows. Point
;; can sit off the rows — a click lands on the header or the key bar, and
;; a mouse click runs no command — so the row at point is the NEAREST
;; row. Every verb reads this one answer, so RET, `k` and a mark all act
;; on the row the highlight then rests on (post-command! moves it there).
(define (list-separator? buf e)
  (let ((f (list-opt buf 'separator?)))
    (and f (f buf e))))

(define (list-selectable? buf e) (not (list-separator? buf e)))

(define (list-current buf)
  (let ((i (list-clamped-index buf))
        (es (list-entries buf)))
    (and i (< i (length es))
         (let ((e (nth i es))) (and (list-selectable? buf e) e)))))

;;; marks — a list of (KEY CHAR), on the list buffer

(define (list-marks buf) (or (buffer-local-value 'list-marks buf) '()))

;; the one writer of 'list-marks: a mode that draws its own selection
;; (notmuch) hands the whole set here
(define (list-marks-set! buf marks) (buffer-set-local! buf 'list-marks marks))

(define (list-mark-of buf e &optional ctx)
  (let* ((key (if ctx
                  (let ((f (list-ctx-key ctx))) (if f (f buf e) e))
                  (list-key buf e)))
         (m (assoc key (if ctx (list-ctx-marks ctx) (list-marks buf)))))
    (if m (car (cdr m)) " ")))

(define (list-mark! buf e ch)
  (let* ((k (list-key buf e))
         (rest (filter (lambda (m) (not (equal? (car m) k))) (list-marks buf))))
    (list-marks-set! buf (if ch (cons (list k ch) rest) rest))))

(define (list-marked buf ch)
  (map car (filter (lambda (m) (equal? (car (cdr m)) ch)) (list-marks buf))))

(define (list-clear-marks! buf) (list-marks-set! buf '()))

;; unmark by the stored KEY — the execute loop holds keys, not entries,
;; and list-mark! would run the mode's 'key fn on one
(define (list-unmark-key! buf k)
  (list-marks-set! buf
    (filter (lambda (m) (not (equal? (car m) k))) (list-marks buf))))

;;; --- flag, then execute ------------------------------------------------------
;;; The dired paradigm, in the mechanism. A list declares what its flags DO:
;;;
;;;   'flags ((KEY CHAR VERB ACTION CONFIRM?) ...)
;;;
;;; KEY flags the entry at point with CHAR. `x` runs every flagged entry
;;; through (ACTION LIST-BUFFER KEY) — the entry's 'key identity, which IS
;;; the entry for a list without a 'key fn. The action answers #t when it
;;; acted and #f when it found nothing to do; `x` reports "VERB N NOUN". CONFIRM?
;;; asks first. The mechanism supplies the rest: SPC marks, `u` unmarks,
;;; `U` drops every mark, and the mark column goes in front of every row.
;;;
;;; Three lists had written their own copy of this and the copies had
;;; drifted: one asked before it acted, one moved point after marking, one
;;; killed a runtime the moment you pressed the key. A list now says only
;;; what its flags mean.

(define *list-mark-char* "*")

(define (list-flags buf) (or (list-opt buf 'flags) '()))

;; a list may refuse to mark some rows (dired: "..")
(define (list-markable? buf e)
  (let ((f (list-opt buf 'markable?)))
    (and (list-selectable? buf e) (if f (f buf e) #t))))

;; a mark needs a column to show in. A list with flags has always had
;; one; a list with columns gets one too, because marking is what every
;; one of them does.
(define (list-marks-column? buf)
  (or (pair? (list-flags buf)) (list-table? buf)))

(define (list-section-label buf heading)
  (let ((f (list-opt buf 'section-label)))
    (cond (f (f buf heading))
          ((and (pair? heading) (string? (car heading))) (car heading))
          (else (string-trim (list-row-text buf heading))))))

(define (list-section-rows buf heading-index)
  "all markable rows belonging to the section heading at HEADING-INDEX"
  (let* ((es (list-entries buf))
         (n (length es)))
    (if (or (not heading-index) (< heading-index 0) (>= heading-index n))
        '()
        (let ((visible
                (let loop ((k (+ heading-index 1)) (out '()))
                  (cond ((>= k n) (reverse out))
                        ((list-section-start? buf (nth k es)) (reverse out))
                        ((list-markable? buf (nth k es)) (loop (+ k 1) (cons (nth k es) out)))
                        (else (loop (+ k 1) out))))))
          (if (pair? visible)
              visible
              (let ((members-fn (list-opt buf 'section-members)))
                (if members-fn
                    (filter (lambda (r) (list-markable? buf r))
                            (members-fn buf (nth heading-index es)))
                    '())))))))

(define (list-mark-section! buf heading-index ch)
  (let ((rows (list-section-rows buf heading-index)))
    (if (null? rows)
        (message "empty section")
        (begin
          (for-each (lambda (r) (list-mark! buf r ch)) rows)
          (list-redraw! buf)
          (when heading-index (list-goto-index! buf heading-index))
          (let ((cnt (number->string (length rows))))
            (message (cond ((not ch) (string-append "unmarked " cnt " rows"))
                           ((equal? ch *list-mark-char*) (string-append "marked " cnt " rows"))
                           (else (string-append "flagged " cnt " rows with " ch)))))))))

(define (list-mark-at-point! ch)
  (let* ((buf (current-buffer))
         (e (list-current buf))
         (i (list-index buf)))
    (cond ((and e i (list-section-start? buf e))
           (list-mark-section! buf i ch))
          ((not (and e (list-markable? buf e)))
           (message "no entry on this line"))
          ;; a mark changes no row — redraw what the list has; a refresh
          ;; would call the source (the network, for sentry) per keypress
          (else
           (list-mark! buf e ch)
           (list-redraw! buf)
           (list-goto-index! buf (+ (or i 0) 1))))))

;; a mark is only as real as the row it sits on. Marks persist with the
;; buffer (durable lifecycle), so after a restart they can name rows the
;; list no longer shows — a verb must act on what the reader SEES.
(define (list-live-marked buf ch)
  ;; A local filter hides source rows; it does not delete them. Keep marks
  ;; valid against the full source so narrowing can build one transaction.
  (let* ((entries (if (list-opt buf 'local-filter)
                      (list-source-entries buf)
                      (list-entries buf)))
         (keys (map (lambda (e) (list-key buf e)) entries)))
    (filter (lambda (k) (member k keys)) (list-marked buf ch))))

(define (list-targets buf)
  ;; Marked actions in a local-filter list use the full source. This lets
  ;; the user mark one row, narrow to another, and act on both together.
  (let* ((m (list-live-marked buf *list-mark-char*))
         (entries (if (list-opt buf 'local-filter)
                      (list-source-entries buf)
                      (list-entries buf))))
    (if (pair? m)
        (filter (lambda (e) (member (list-key buf e) m)) entries)
        (let ((e (list-current buf))) (if e (list e) '())))))
;; This is what makes one key work on one chat and on twelve. ENTRIES,
;; not keys, in both cases: a list whose rows are plists (sentry) marks
;; by key but acts on the row itself.

(define-command "list-mark" "Mark the entry at point"
  (lambda () (list-mark-at-point! *list-mark-char*))
  'modes '(list-mode))

(define-command "list-unmark" "Unmark the entry at point"
  (lambda () (list-mark-at-point! #f))
  'modes '(list-mode))

;; one key that marks and unmarks: a marked or flagged row loses its
;; mark, any other row gets one
(define-command "list-toggle-mark" "Mark the entry at point, or on a section heading mark every row in that section"
  (lambda ()
    (let* ((buf (current-buffer))
           (e (list-current buf))
           (i (list-index buf)))
      (if (and e i (list-section-start? buf e))
          (let* ((rows (list-section-rows buf i))
                 (all-marked?
                   (and (pair? rows)
                        (let loop ((rs rows))
                          (cond ((null? rs) #t)
                                ((equal? (list-mark-of buf (car rs)) *list-mark-char*) (loop (cdr rs)))
                                (else #f))))))
            (list-mark-section! buf i (if all-marked? #f *list-mark-char*)))
          (list-mark-at-point!
            (if (and e (not (equal? (list-mark-of buf e) " "))) #f *list-mark-char*)))))
  'modes '(list-mode))

(define-command "list-unmark-all" "Drop every mark and flag in this list"
  (lambda ()
    (let ((buf (current-buffer)))
      (list-clear-marks! buf)
      (list-redraw! buf)))
  'modes '(list-mode))

;; `*` marks the whole list — the rows you narrowed to, because a filter
;; and a mark say the same thing: these ones
(domain! 'interaction)
(effects! '(write))

(define-command "list-mark-all" "Mark every row this list shows; again unmarks them"
  (lambda ()
    (let* ((buf (current-buffer))
           (i (list-index buf))
           (markable (filter (lambda (e) (list-markable? buf e))
                             (list-entries buf)))
           ;; a second `*` reads as "never mind": every shown row already
           ;; marked means unmark them all
           (all-marked?
             (and (pair? markable)
                  (let loop ((es markable))
                    (cond ((null? es) #t)
                          ((equal? (list-mark-of buf (car es)) *list-mark-char*)
                           (loop (cdr es)))
                          (else #f))))))
      ;; the marks become the rows the filter shows: a mark left on a row
      ;; it hides would ride along unseen into the next command
      (unless all-marked?
        (let ((shown (map (lambda (e) (list-key buf e)) markable)))
          (list-marks-set! buf
            (filter (lambda (m) (or (member (car m) shown)
                                    (not (equal? (car (cdr m)) *list-mark-char*))))
                    (list-marks buf)))))
      (for-each (lambda (e)
                  (list-mark! buf e (if all-marked? #f *list-mark-char*)))
                markable)
      (list-redraw! buf)
      (when i (list-goto-index! buf i))))
  'modes '(switch-mode list-mode))

(domain! 'unknown)
(effects! '(unknown))

;; a keymap binds a command NAME, so each flag char needs a command of its
;; own. The body is the same in every list, so one command per char serves
;; all of them.
(define (list-flag-command ch)
  (let ((name (string-append "list-flag-" ch)))
    (define-command name (string-append "Flag the entry at point with " ch)
      (lambda () (list-mark-at-point! ch))
      'modes '(list-mode))
    name))

;; Every flag that has something flagged, in the order the list declared
;; — and the marked rows go with the FIRST flag. `*` and `m` say WHICH
;; rows; the flag says WHAT to do. A list with one flag needs no second
;; key for it: mark the rows and press `x`. A flagged row keeps its own
;; flag, because a row carries one mark and the two sets cannot overlap.
(define (list-execute-plan buf)
  (let loop ((fs (list-flags buf))
             (marked (list-live-marked buf *list-mark-char*))
             (out '()))
    (if (null? fs)
        (reverse out)
        (let ((rows (append (list-live-marked buf (car (cdr (car fs)))) marked)))
          (loop (cdr fs) '()
                (if (null? rows) out (cons (list (car fs) rows) out)))))))

;; what one row IS, for the prompts: "delete 2 files" reads like a question
;; a person asks. A list that declares no noun gets "row".
(define (list-noun buf n)
  (let ((w (or (list-opt buf 'noun) "row")))
    (if (= n 1) w (string-append w "s"))))

(define (list-plan-label buf plan)
  (string-join (map (lambda (p)
                      (let ((n (length (car (cdr p)))))
                        (string-append (nth 2 (car p)) " "
                                       (number->string n) " "
                                       (list-noun buf n))))
                    plan)
               " · "))

(define (list-plan-asks? plan)
  (let loop ((ps plan))
    (cond ((null? ps) #f)
          ((and (> (length (car (car ps))) 4) (nth 4 (car (car ps)))) #t)
          (else (loop (cdr ps))))))

;; Clear the flag BEFORE the action runs: an action may kill the entry, and
;; a mark on a row that no longer exists outlives every refresh. The report
;; counts what the actions DID — an action answers #f when it found nothing
;; to do, so "kill runtime 0 chats" is a sentence this can say.
(define (list-plan-run! buf plan)
  (let loop ((ps plan) (parts '()))
    (if (null? ps)
        (begin (list-refresh! buf)
               (message (string-join (reverse parts) " · ")))
        (let* ((spec (car (car ps)))
               (action (nth 3 spec))
               (n (let inner ((es (car (cdr (car ps)))) (k 0))
                    (cond ((null? es) k)
                          (else (list-unmark-key! buf (car es))
                                (inner (cdr es)
                                       (if (action buf (car es)) (+ k 1) k)))))))
          (loop (cdr ps)
                (cons (string-append (nth 2 spec) " " (number->string n) " "
                                     (list-noun buf n))
                      parts))))))

(define-command "list-execute" "Run the flags in this list"
  (lambda ()
    (let* ((buf (current-buffer))
           (plan (list-execute-plan buf)))
      (cond ((null? plan) (message "nothing marked"))
            ((list-plan-asks? plan)
             (minibuffer-read (string-append (list-plan-label buf plan) "? ")
                              (list "yes" "no")
                              (lambda (ans)
                                (if (equal? ans "yes")
                                    (list-plan-run! buf plan)
                                    (message "Cancelled")))))
            (else (list-plan-run! buf plan)))))
  'modes '(list-mode))

;; the marking keys. Every list that shows a mark column marks the same
;; way — SPC marks (m as well), `u`, `U` and `*` — and a list that declares flags also gets
;; the flag chars and `x`. They go in before the list's own keys, so a
;; list can still claim any of them for something else.
;; Every list answers the same keys, from one map every list mode's map
;; falls back to: help, the filter, the row motion, the marks, and
;; execute. A list mode's own keys shadow them, because its map is the
;; child. The flag keys a list declares go on its own map when it is
;; defined (define-list-mode!); a layout profile that brings flags of
;; its own binds them on the buffer, since the profile is buffer state.
(define-keymap! "list-mode-map")
(for-each (lambda (p) (define-key "list-mode-map" (car p) (cadr p)))
  '(("?" "list-keys-toggle")
    ("/" "list-filter") ("f" "list-facets") ("\\" "list-filter-pop")
    ("<" "list-cycle-grouping") (">" "list-cycle-sorting")
    ("C-x n n" "list-narrow-section") ("C-x n w" "list-widen-section")
    ("n" "list-next") ("p" "list-prev")
    ("<down>" "list-next") ("<up>" "list-prev")
    ("<next>" "list-page-down")
    ("m" "list-toggle-mark")
    ("u" "list-unmark") ("U" "list-unmark-all") ("*" "list-mark-all")
    ("x" "list-execute") ("g" "list-revert")))
(bind-prefix! "list-mode-map" "SPC" "menu-bar-leader-map")

;; These keys are the grammar of every markable list, not suggestions inherited from
;; the parent map. Install them on each child too, so a mode cannot keep an
;; older local meaning. m always marks the row at point, and SPC leads the
;; menu bar (menu-bar-leader-map, compos-menu.scm).
;;
;; / is the search key everywhere in this editor, so it is the search key
;; in every list: it narrows the rows to what you type. Grouping and
;; sorting are a pair and read as one, on < and >. A list mode that
;; declares / in its own keys does not get it -- these go on last.
(define (list-mode-standard-keys! name)
  (let ((opts (list-mode-opts name)))
    (unless (pair? (filter (lambda (k) (or (equal? (car k) "/") (string-prefix? "/ " (car k))))
                           (or (plist-get opts 'keys) '())))
      (define-key (mode-keymap name) "/" "list-filter"))
    (define-key (mode-keymap name) "<" "list-cycle-grouping")
    (define-key (mode-keymap name) ">" "list-cycle-sorting")
    ;; m toggles: a marked row loses its mark, any other row gets one,
    ;; and point moves down. A mode's mark-command replaces the toggle.
    ;; SPC leads the menu bar. A mode whose own keys take m (the switcher
    ;; types it) keeps its mark on SPC; a mode's own SPC stays.
    (let* ((own (lambda (key) (assoc key (filter pair? (or (plist-get opts 'keys) '())))))
           (mark (or (plist-get opts 'mark-command) "list-toggle-mark"))
           (marks? (not (plist-get opts 'no-marks))))
      (cond ((own "SPC") #f)
            ((and marks? (own "m")) (define-key (mode-keymap name) "SPC" mark))
            (else (bind-prefix! (mode-keymap name) "SPC" "menu-bar-leader-map")))
      (when (and marks? (not (own "m")))
        (define-key (mode-keymap name) "m" mark)))))

;; A hot reload does not re-run the packages that registered their modes.
(for-each (lambda (entry) (list-mode-standard-keys! (car entry))) *list-modes*)

;; the flag keys of one list: (KEY FLAG-CHAR ...) rows become bindings
;; on MAP, buffer or mode
(define (list-flag-keys! bind fs)
  (for-each (lambda (f) (bind (car f) (list-flag-command (car (cdr f))))) fs))

;; a profile's own flags, beyond the mode's, go on the buffer
(define (list-install-mark-keys! buf)
  (let ((fs (or (list-opt buf 'flags) '()))
        (declared (or (plist-get (list-mode-opts (list-mode-of buf)) 'flags) '())))
    (unless (equal? fs declared)
      (list-flag-keys! (lambda (k c) (local-set-key* buf k c)) fs))))

;;; filters — a stack of (LABEL ARG), newest first

(define (list-filters buf) (or (buffer-local-value 'list-filters buf) '()))

(define (list-filter-push! buf f)
  (buffer-set-local! buf 'list-filters (cons f (list-filters buf)))
  (list-redraw! buf))

;; The query is ONE filter, not a stack of them: the text you type IS
;; the narrowing, so deleting it widens and emptying it removes it.
;; A mode's own filter (dired's dotfiles) is a different kind and keeps
;; its place in the stack.
(define (list-query buf)
  (let ((f (assoc "match" (list-filters buf))))
    (if f (car (cdr f)) "")))

(define (list-set-query! buf q &optional fetch)
  ;; A source whose scope depends on the query can fetch and draw once.
  ;; Repeating the same local query has no work to do.
  (when (or fetch (not (equal? q (list-query buf))))
    (let ((rest (filter (lambda (f) (not (equal? (car f) "match")))
                        (list-filters buf))))
      (buffer-set-local! buf 'list-filters
        (if (equal? q "") rest (cons (list "match" q) rest)))
      (list-render! buf fetch))))

;; drop the typed query and keep the mode's own kinds (dired's dotfiles).
;; No refresh: the caller is opening the list and draws it next.
(define (list-clear-query! buf)
  (let* ((before (list-filters buf))
         (rest (filter (lambda (f) (not (equal? (car f) "match"))) before)))
    (buffer-set-local! buf 'list-filters rest)
    ;; #t when it dropped a query, so the caller knows the rows in the
    ;; buffer are narrower than the list now holds
    (not (= (length before) (length rest)))))

(define (list-filter--refreshes? fs)
  (and (or (assoc "hidden" fs) (assoc "attached" fs)) #t))

(define (list-filter-pop! buf)
  (let* ((fs (list-filters buf))
         (dropped (if (null? fs) '() (list (car fs)))))
    (unless (null? fs) (buffer-set-local! buf 'list-filters (cdr fs)))
    (if (list-filter--refreshes? dropped) (list-refresh! buf) (list-redraw! buf))))

(define (list-filter-clear! buf)
  (let ((fs (list-filters buf)))
    (buffer-set-local! buf 'list-filters '())
    (if (list-filter--refreshes? fs) (list-refresh! buf) (list-redraw! buf))))

;;; tab and sort — the view a list shows and the order it shows it in.
;;; One of each per list, on the list's buffer, so they survive a quit
;;; and a reopen the way the filters do. A list names its own values;
;;; DEFAULT answers while none is chosen. Neither redraws: the caller
;;; knows whether a fetch or a plain redraw follows.

(define (list-tab buf &optional default) (or (buffer-local-value 'list-tab buf) default))

(define (list-tab-set! buf tab) (buffer-set-local! buf 'list-tab tab) tab)

(define (list-sort buf &optional default) (or (buffer-local-value 'list-sort buf) default))

(define (list-sort-set! buf by) (buffer-set-local! buf 'list-sort by) by)

;; the item STEP places after ITEM in ITEMS, round the ring; the first
;; when ITEM is not one of them
(define (list-cycle item items step)
  (let loop ((rest items) (i 0))
    (cond ((null? rest) (car items))
          ((equal? (car rest) item) (nth (modulo (+ i step) (length items)) items))
          (else (loop (cdr rest) (+ i 1))))))

(define (list-tab-step! buf tabs step &optional default)
  (list-tab-set! buf (list-cycle (list-tab buf default) tabs step)))

(define (list-sort-step! buf sorts step &optional default)
  (list-sort-set! buf (list-cycle (list-sort buf default) sorts step)))

;; Sorting the list owns. A column that says 'sort NAME is a sort; a mode
;; may name its sorts itself with 'sorts. The mode's rows read the choice
;; with (list-sort-by BUF) and (list-sort-desc? BUF) and answer the rows in
;; that order. The heading of the sorted column carries an arrow, up for
;; ascending and down for descending. > steps to the next sort, ascending;
;; >> (a second > at once) turns the order round instead.
(defcustom 'list-sort-double-ms 400
  "A second > within this many milliseconds turns the sort order round instead of stepping the sort."
  'type 'integer 'group 'tabulated-list)

(define (list-col-sort c) (let ((t (memq 'sort c))) (and t (pair? (cdr t)) (cadr t))))

(define (list-sorts buf)
  (or (list-opt buf 'sorts)
      (let ((d (list-declared-columns buf)))
        (filter (lambda (x) x) (map list-col-sort (if (pair? d) (car d) '()))))))

(define (list-sort-by buf)
  (let ((s (list-sorts buf)))
    (list-sort buf (and (pair? s) (car s)))))

(define (list-sort-desc? buf) (eq? (buffer-local-value 'list-sort-desc buf) #t))

(define (list-sort-mark buf c)
  (let ((s (list-col-sort c)))
    (if (and s (equal? s (list-sort-by buf))) (if (list-sort-desc? buf) " ▼" " ▲") "")))

(define (list-sort-press! buf)
  (let* ((now (monotonic-ms))
         (at (buffer-local-value 'list-sort-at buf))
         (double (and (number? at) (< (- now at) list-sort-double-ms))))
    (if double
        (begin (list-sort-set! buf (or (buffer-local-value 'list-sort-prev buf) (list-sort-by buf)))
               (buffer-set-local! buf 'list-sort-desc (not (buffer-local-value 'list-sort-prev-desc buf)))
               (buffer-set-local! buf 'list-sort-at #f))
        (begin (buffer-set-local! buf 'list-sort-prev (list-sort-by buf))
               (buffer-set-local! buf 'list-sort-prev-desc (list-sort-desc? buf))
               (list-sort-step! buf (list-sorts buf) 1 (list-sort-by buf))
               (buffer-set-local! buf 'list-sort-desc #f)
               (buffer-set-local! buf 'list-sort-at now)))
    (let ((resort (list-opt buf 'resort))) (if resort (resort buf) (list-refresh! buf)))
    (message (string-append "Sorted by " (list-sort-by buf) (if (list-sort-desc? buf) ", descending" ", ascending")))))

;;; --- `/` narrows --------------------------------------------------------------
;;; One filter, for every list. You press `/` and type; the list narrows
;;; on every keystroke to the rows that match. The arrows move the rows
;;; while you type, so you type and then you select. RET keeps the
;;; narrowing and the row you chose, C-g closes the entry, `/` again
;;; narrows the narrowing — the filters stack, and the stack persists with
;;; the buffer. `\` widens by one.
;;;
;;; A row matches on everything you can SEE: its line, and the marginalia
;;; the prompts show beside the same thing (the mode names the category).
;;; So dired finds `elixir-mode` and ibuffer finds a group, and neither
;;; needs a filter of its own. The zoo this replaces — one command and one
;;; chord per field, name, extension, type, mode — asked you to say which
;;; field before you said what you wanted.
;;;
;;; A mode that knows better declares 'match (buf entry input) -> #t.

(define (list-annotation-fields buf e)
  (let* ((cat (list-opt buf 'category))
         (f (and cat (marginalia-for cat))))
    (if f (map string-trim (marginalia-row f e)) '())))

(define (list-annotation buf e)
  (string-join (list-annotation-fields buf e) " "))

;; the whole row as text: the lines you see, and what they mean. A table
;; row matches on its columns, because its columns are what it shows, and
;; a row of two lines matches on both of them.
(define (list-row-text buf e &optional ctx)
  (string-append (string-join (map car (list-row-lines buf e ctx)) " ")
                 " " (list-annotation buf e)
                 ;; a list that declares 'body (buf entry) -> text is
                 ;; searched in full: a word of the body keeps the row
                 (let ((f (list-opt buf 'body))) (if f (string-append " " (or (f buf e) "")) ""))))

;; a list narrows the way a prompt does: one matcher, case-insensitive,
;; every term a substring of the row, and a "(" in the input is a
;; character, not half of a regexp
(define (list-match? buf e input &optional ctx)
  (let ((m (if ctx (nth 7 ctx) (list-matcher buf))))
    (if m (m buf e input) (completion-match? (list-row-text buf e ctx) input 'substring))))

;;; A list defines filters: a word that starts with a declared prefix
;;; matches one field of the row, and the other words match the way the
;;; list always matched. So `s:open acme` in todos keeps the open tasks
;;; that say acme. A mode declares them as 'filters, a list of
;;; (PREFIX FIELD DOC) where FIELD is (buf entry) -> text; anyone adds one
;;; to any list mode with list-define-filter!, and the last one wins.

;; survives a reload of this file, like *list-modes*
(define *list-mode-filters* (if (boundp '*list-mode-filters*) *list-mode-filters* '()))

(define (list-mode-filters name)
  "the filters of list mode NAME as (PREFIX FIELD DOC), the declared ones and the added ones"
  (let* ((added (let ((e (assoc name *list-mode-filters*))) (if e (cdr e) '())))
         (declared (or (plist-get (list-mode-opts name) 'filters) '())))
    (append added (remove (lambda (f) (assoc (car f) added)) declared))))

(define (list-define-filter! mode prefix field &optional doc)
  "give list mode MODE the filter PREFIX: a word PREFIXtext in the filter matches FIELD (buf entry) -> text"
  (let* ((name (if (symbol? mode) (symbol->string mode) mode))
         (e (assoc name *list-mode-filters*))
         (rest (if e (alist-delete (cdr e) prefix) '())))
    (set! *list-mode-filters*
          (cons (cons name (cons (list prefix field (or doc "")) rest))
                (alist-delete *list-mode-filters* name)))
    (list-mode-filters name)))

;; the matcher one draw shares: the mode's own, or the row text, behind
;; the mode's filters. A list without filters keeps its matcher as it was.
(define (list-match-field? hay v)
  (if (equal? v "")
      #t
      (let ((alts (filter (lambda (a) (not (equal? a ""))) (string-split v ","))))
        (if (null? alts)
            #t
            (let ((match-one (lambda (alt)
                               (cond ((string? hay) (completion-match? hay alt 'substring))
                                     ((pair? hay)
                                      (let loop ((hs hay))
                                        (and (pair? hs)
                                             (or (and (string? (car hs))
                                                      (completion-match? (car hs) alt 'substring))
                                                 (loop (cdr hs))))))
                                     (else #f)))))
              (let loop ((as alts))
                (and (pair? as) (or (match-one (car as)) (loop (cdr as))))))))))

(define (list-matcher buf)
  (let ((m (list-opt buf 'match))
        (fs (let ((all (list-mode-filters (list-mode-of buf))))
              ;; the longest prefix answers first, so "p:" wins over "p"
              (map (lambda (k) (assoc (cadr k) all))
                   (sort (map (lambda (f) (list (- 0 (string-byte-length (car f))) (car f))) all))))))
    (lambda (buf e input)
      (let ((match-plain (lambda (q)
                           (if m (m buf e q)
                               (completion-match? (list-row-text buf e) q 'substring)))))
        (if (and (null? fs) (not (string-contains? input "!")))
            (match-plain input)
            (let loop ((ws (string-split input " ")) (plain '()) (negated '()))
              (cond ((null? ws)
                     (let ((q (string-join (reverse plain) " ")))
                       (and (or (equal? q "") (match-plain q))
                            (let check-neg ((ns negated))
                              (cond ((null? ns) #t)
                                    ((match-plain (car ns)) #f)
                                    (else (check-neg (cdr ns))))))))
                    ((equal? (car ws) "") (loop (cdr ws) plain negated))
                    (else
                     (let* ((w (car ws))
                            (neg-pfx? (and (> (string-byte-length w) 1)
                                           (or (string-prefix? "!" w) (string-prefix? "-" w))))
                            (w-body (if neg-pfx? (substring-bytes w 1 (string-byte-length w)) w))
                            (f (find (lambda (f) (string-prefix? (car f) w)) fs))
                            (nf (and (not f) neg-pfx?
                                     (find (lambda (f) (string-prefix? (car f) w-body)) fs))))
                       (cond (f
                              (let ((v (substring-bytes w (string-byte-length (car f)) (string-byte-length w)))
                                    (hay ((cadr f) buf e)))
                                (and (list-match-field? hay v)
                                     (loop (cdr ws) plain negated))))
                             (nf
                              (let ((v (substring-bytes w-body (string-byte-length (car nf)) (string-byte-length w-body)))
                                    (hay ((cadr nf) buf e)))
                                (and (or (equal? v "") (not (list-match-field? hay v)))
                                     (loop (cdr ws) plain negated))))
                             ((and (string-prefix? "!" w) (> (string-byte-length w) 1))
                              (loop (cdr ws) plain (cons (substring-bytes w 1 (string-byte-length w)) negated)))
                             (else (loop (cdr ws) (cons w plain) negated))))))))))))

;; every list gets the "match" kind; the mode's own 'filter fn reads the
;; kinds it invented. A list with neither keeps every row.
(define (list-filter-match? buf e f &optional ctx)
  (cond
   ((equal? (car f) "match")
      (list-match? buf e (car (cdr f)) ctx))
   ((equal? (car f) "section") #t)
   ((equal? (car f) "not")
    (not (list-filter-match? buf e (nth 2 f) ctx)))
   ((equal? (car f) "or")
    (or (list-filter-match? buf e (nth 2 f) ctx)
        (list-filter-match? buf e (nth 3 f) ctx)))
   ;; a column facet keeps the rows whose cell in that column reads the value
   ((and (string? (car f)) (string-prefix? "column:" (car f)))
    (equal? (list-column-text buf e (string->number (substring (car f) 7 (string-length (car f)))))
            (car (cdr f))))
   (else
    (let ((m (if ctx (nth 8 ctx) (list-opt buf 'filter))))
      (if m (m buf e f) #t)))))

;; the rows that survive the stack — the loop each list wrote by hand.
;; The filters and the row context are read once, not once per row.
(define (list-entry-kept? buf e filters ctx)
  (let loop ((fs filters))
    (cond ((null? fs) #t)
          ((list-filter-match? buf e (car fs) ctx) (loop (cdr fs)))
          (else #f))))

;; Split at heading rows before filtering. A heading owns every row up to the
;; next heading. It stays only when at least one row in its section stays.
(define (list-keep-section-emit buf heading rows filters ctx)
  (let ((kept (filter (lambda (e) (list-entry-kept? buf e filters ctx))
                      (reverse rows))))
    (cond ((pair? kept)
           (let ((project (list-opt buf 'filtered-heading)))
             (if heading
                 (cons (if project (project buf heading kept) heading) kept)
                 kept)))
          ;; a heading that is a row of its own (a folded section) stays
          ;; when it matches by itself
          ((and heading
                (list-selectable? buf heading)
                (list-entry-kept? buf heading filters ctx))
           (let ((project (list-opt buf 'filtered-heading)))
             (list (if project (project buf heading #f) heading))))
          (else '()))))

;; a row that starts a section: a heading, or a folded section standing
;; as one selectable row. The mode's 'section? says which; without it,
;; the separators are the only starts.
(define (list-section-start? buf e)
  (let ((f (list-opt buf 'section?)))
    (if f (f buf e) (list-separator? buf e))))

(define (list-keep-sections buf entries filters ctx)
  ;; Each section answers with its own kept rows and the whole is joined
  ;; once. Threading the result so far through append copied every section
  ;; already kept onto the next one, so a table of 41 sections paid for its
  ;; own length again and again -- docs/LISTS.md rule 1.
  ;;
  ;; The section test is one option read, and an option read walks the
  ;; mode table and the layout profile. Asking for it once per entry cost
  ;; 90ms of every keystroke in the filter line of a 277-row table, so it
  ;; is read once, here.
  (let* ((start? (or (list-opt buf 'section?) list-separator?))
         (sec-filter (assoc "section" filters))
         (sec-key (and sec-filter (cadr sec-filter)))
         (row-filters (if sec-filter (alist-delete filters "section") filters))
         (emit (lambda (heading rows)
                 (if (and sec-key
                          (not (and heading (equal? (list-key buf heading) sec-key))))
                     '()
                     (list-keep-section-emit buf heading rows row-filters ctx)))))
    (let walk ((rest entries) (heading #f) (rows '()) (out '()))
      (cond ((null? rest)
             (apply append
               (reverse (cons (emit heading rows) out))))
            ((start? buf (car rest))
             (walk (cdr rest) (car rest) '()
                   (cons (emit heading rows) out)))
            (else (walk (cdr rest) heading (cons (car rest) rows) out))))))

(define (list-keep buf entries)
  (let ((filters (list-filters buf))
        ;; the tab is a filter too: a switch keeps rows, it fetches nothing
        (entries (if (pair? (list-tabs-of buf)) (list-tab-keep buf entries) entries)))
    (let ((ctx (list-row-ctx buf)))
      (if (list-opt buf 'separator?)
          (list-keep-sections buf entries filters ctx)
          (if (null? filters)
              entries
              (filter (lambda (e) (list-entry-kept? buf e filters ctx))
                      entries))))))

;; A list that declares 'local-filter fetches its source once and runs
;; the filters on the cache: a keystroke in `/` must not call the source
;; again. A plain list computes its rows on every draw.
(define (list-source-entries buf)
  (or (buffer-local-value 'list-source-entries buf) '()))

;; A substring filter can only lose matches as the query grows. Keep the
;; previous candidate set outside display state; backspace starts from source.
(define *list-filter-history* '())

(define (list-filter-forget! buf)
  (set! *list-filter-history*
    (filter (lambda (entry) (not (equal? (car entry) buf))) *list-filter-history*)))

(define (list-filter-cached! buf source fetch)
  (let* ((filters (list-filters buf))
         (previous (assoc buf *list-filter-history*))
         (query (assoc "match" filters))
         (old-query (and previous (assoc "match" (cadr previous))))
         (can-extend (list-opt buf 'incremental-query?))
         (extend? (and (not fetch) previous query old-query
                       (or (not can-extend) (can-extend (cadr old-query) (cadr query)))
                       (equal? source (caddr previous))
                       (not (equal? (cadr old-query) ""))
                       (not (string-contains? (cadr query) "!"))
                       (not (string-contains? (cadr query) ","))
                       (not (string-contains? (cadr query) " -"))
                       (not (string-prefix? "-" (cadr query)))
                       (string-prefix? (string-downcase (cadr old-query))
                                       (string-downcase (cadr query)))
                       (equal? (alist-delete filters "match")
                               (alist-delete (cadr previous) "match"))))
         (rows (list-keep buf (if extend? (nth 3 previous) source))))
    (list-filter-forget! buf)
    (set! *list-filter-history*
      (take (cons (list buf filters source rows) *list-filter-history*) 32))
    rows))

(define (list-filter-source buf)
  (let ((f (list-opt buf 'source-filter)) (source (list-source-entries buf)))
    (if f (f buf source) source)))

(define (list-render-rows! buf fetch)
  (if (list-opt buf 'local-filter)
      (begin
        (when (or (equal? fetch #t)
                  (not (buffer-local-value 'list-source-entries buf)))
          (buffer-set-local! buf 'list-source-entries
                             ((list-opt buf 'rows) buf))
          (let ((updated (list-opt buf 'source-refreshed)))
            (when updated (updated buf))))
        (if (list-opt buf 'incremental-filter)
            (list-filter-cached! buf (list-filter-source buf) fetch)
            (list-keep buf (list-filter-source buf))))
      ;; 'cached is the wake path: the rows already in 'list-entries ARE
      ;; the view, and calling the source again would pay its cost (the
      ;; network, for sentry) inside a switcher preview. A filter redraw
      ;; still passes #f and reaches the source, which reads the query.
      (if (and (equal? fetch 'cached)
               (pair? (buffer-local-value 'list-entries buf)))
          (list-entries buf)
          ((list-opt buf 'rows) buf))))

;;; --- the view: a title, columns, rows, a key bar ------------------------------
;;; Every list draws the same shape. A mode says what its columns are and
;;; what one row puts in them; the mechanism pads the cells, colours them,
;;; writes the column labels, shows the narrowing you typed and prints the
;;; key bar. Three lists had each written their own padding and their own
;;; header string, and the three had drifted apart.
;;;
;;;   'title    (buf) -> string             what this list shows
;;;   'meta     (buf) -> string             the counts under the title,
;;;                      or (TEXT SPANS) with its own (OFFSET LENGTH FACE) spans
;;;   'total    (buf) -> number             rows before the filters, for the chip
;;;   'columns  (buf) -> ((LABEL WIDTH ALIGN TRIM) ...)
;;;                      WIDTH #f means the rest of the line.
;;;                      ALIGN is 'left or 'right.
;;;                      TRIM is 'middle (the default), 'end, or a
;;;                      (TEXT WIDTH) -> TEXT fn of the mode's own.
;;;   'cells    (buf entry) -> (CELL ...)   CELL is a string, or (TEXT FACE)
;;;
;;; A row may take more than one line. Such a mode declares the two in
;;; the plural — one column list and one cell list per line of a row:
;;;
;;;   'row-columns (buf) -> (COLUMNS ...)
;;;   'row-cells   (buf entry) -> (CELLS ...)
;;;   'collection semantic collection tag; 'composml (buf entry) -> block
;;;              Optional semantic row projection; keys must be strings.
;;;   'composml-head (buf head) -> (BLOCK ...)
;;;              Optional head of that projection. The default draws the
;;;              head's own lines as text; a mode answering this draws it
;;;              as blocks, so a tab bar can be tabs.
;;;
;;; The mark goes on the first line and the lines under it start where it
;;; does. A two-line row has no single label row, so the head shows none.
;;;   'hide-column-labels #t                no row of column labels over the rows
;;;   'footer   (buf) -> ((KEY WORD) ...)   the key bar under the rows
;;;                                       it renders through the shared ui/keymap
;;;                                       component by default
;;;   'preview  (buf entry)                 what moving the highlight shows, once it rests
;;;   'immediate #t                         show the preview on every move, no wait
;;;   'compact  #t                          merge title and meta; omit rules
;;;   'head-blocks (buf) -> (BLOCK ...) or #f  blocks the window's header
;;;                      line carries at its tail: ui/tabs
;;;   'layouts  ordered profile plists. A profile can override view options.
;;;             min-cols and max-cols select by measured text width.
;;;             A final (default #t ...) profile supplies the fallback.
;;;
;;; A list whose rows come from a slow source (the network) declares the
;;; source through the buffer cache instead of 'rows doing the fetch:
;;;   'cache-fetch (buf k)                  fetch off the UI lane, call (k ROWS);
;;;                                         (k #f) on failure keeps the old rows
;;;   'cache-ttl   SECONDS                  wake refreshes only past this age;
;;;                                         #f fetches only on explicit refresh
;;; 'rows then serves (list-entries buf) — the cache IS the source of the
;;; view — and the mode's `g` calls cache-refresh! instead of list-refresh!.
;;;
;;; A mode that declares 'columns gets the mark column, the m/u/U/* keys
;;; and the clamped n/p for free. A mode that declares 'header and 'render
;;; keeps the plain lines it always had.

(define *list-gap* "  ")

;; the window the list is in, in characters. The client measures its own
;; font and reports it; a list nobody is showing lays out for the active
;; window, and one nobody has measured gets the default. The last column
;; keeps one character clear of the edge, so nothing wraps.
(define (list-view-width buf)
  ;; A dormant list's saved text and semantic ranges share its last width.
  (or (and (not (buffer-exists? buf)) (buffer-local-value 'list-width buf))
      (max 40 (- (buffer-cols buf) 1))))
(public! 'list-view-width "(list-view-width BUF) — the columns list BUF draws in; a dormant list answers its last width" 'ui)
(catalog-meta! 'function "list-view-width" 'effects '(read))

;; A row never wraps for want of width: when the columns do not fit, the
;; lowest-ranked one hides, then the next, until the rest fit. A column's
;; rank is the fifth item of its spec, else its place, so the rightmost
;; goes first. The first column and the one that takes the rest stay.
(define list-flex-min 12)

(define (list-col-hidden? c) (equal? (list-col-width c) 0))

(define (list-col-rank c i)
  (let ((r (list-col-nth c 4 #f))) (if (number? r) r (- 100 i))))

(define (list-columns-need cols)
  (fold (lambda (acc c)
          (cond ((list-col-hidden? c) acc)
                ((list-col-width c) (+ acc 2 (list-col-width c)))
                (else (+ acc 2 list-flex-min))))
        2 cols))

(define (list-drop-victim cols)
  (let loop ((cs cols) (i 0) (best #f) (rank #f))
    (if (null? cs) best
        (let ((c (car cs)))
          (if (and (> i 0) (list-col-width c) (not (list-col-hidden? c))
                   (or (not rank) (< (list-col-rank c i) rank)))
              (loop (cdr cs) (+ i 1) i (list-col-rank c i))
              (loop (cdr cs) (+ i 1) best rank))))))

(define (list-drop-columns cols w)
  (if (<= (list-columns-need cols) w) cols
      (let ((victim (list-drop-victim cols)))
        (if (not victim) cols
            (list-drop-columns
             (let loop ((cs cols) (i 0) (out '()))
               (if (null? cs) (reverse out)
                   (loop (cdr cs) (+ i 1)
                         (cons (if (= i victim)
                                   (list-col-resize (car cs) 0)
                                   (car cs))
                               out))))
             w)))))

;; the column that declares no width takes whatever the others leave, so
;; the table fills the window instead of stopping short of it
(define (list-fit-columns cols w)
  (let* ((cols (list-drop-columns cols w))
         (fixed (fold (lambda (acc c) (if (list-col-hidden? c) acc (+ acc 2 (or (list-col-width c) 0)))) 2 cols))
         (rest (max 8 (- w fixed))))
    (map (lambda (c)
           (if (list-col-width c)
               c
               (list-col-resize c rest)))
         cols)))
(public! 'list-fit-columns "(list-fit-columns COLS W) — COLS fitted to width W: drop what does not fit, give the rest to the columns without a width" 'ui)
(catalog-meta! 'function "list-fit-columns" 'effects '(pure))

;; a mode says its columns once per line of a row. A one-line list says
;; 'columns and means one line; a two-line list says 'row-columns.
(define (list-declared-columns buf)
  (let ((g (list-opt buf 'row-columns))
        (f (list-opt buf 'columns)))
    (cond (g (g buf))
          (f (list (f buf)))
          (else '()))))

;; The mode's columns fn runs once per draw: every later call in the
;; same draw reads the cache. The cache keys on the width, so a resize
;; recomputes. A draw clears the cache first.
;;; The column layout is a cache, not state the frame shows. A buffer
;;; local is a change, and a change is a frame refresh and a render, so
;;; a draw that laid its columns out again refreshed every frame twice
;;; for a table nobody could see change. The cache lives here instead,
;;; one entry per list buffer, keyed by the width it was laid out for.
(define *list-columns-cache* '())

(define (list-columns-forget! buf)
  (set! *list-columns-cache*
        (filter (lambda (e) (not (equal? (car e) buf))) *list-columns-cache*)))

(define (list-column-lines buf)
  (let* ((w (list-view-width buf))
         (cache (assoc buf *list-columns-cache*)))
    (if (and cache (equal? (cadr cache) w))
        (nth 2 cache)
        (let ((cols (map (lambda (cs) (list-fit-columns cs w))
                         (list-declared-columns buf))))
          (list-columns-forget! buf)
          (set! *list-columns-cache*
                (cons (list buf w cols) *list-columns-cache*))
          cols))))

;; the first line's columns — the label row and every caller that means
;; "the columns" reads these
(define (list-columns buf)
  (let ((ls (list-column-lines buf)))
    (if (pair? ls) (car ls) '())))

;; how many lines one row takes. A render reads the mode; motion reads
;; what the last render wrote, so a mode that changed under a stale
;; buffer never moves point to a line that is not there.
(define (list-row-height buf) (max 1 (length (list-column-lines buf))))

(define (list-drawn-row-height buf)
  (or (buffer-local-value 'list-row-height buf) 1))

(define (list-table? buf) (pair? (list-columns buf)))

;; a mode answers with a string, or does not answer at all
(define (list-say buf key)
  (let ((f (list-opt buf key)))
    (if f (or (f buf) "") "")))

(define (list-cell-text c) (if (pair? c) (car c) c))
;; a cell's face is one name, or its own spans; no spans is no face
(define (list-cell-face c)
  (let ((f (and (pair? c) (pair? (cdr c)) (car (cdr c)))))
    (if (null? f) #f f)))

;; a name too long for its column loses its MIDDLE: the head says what
;; the thing is and the tail says which one, and a path or a suffix lives
;; in the tail. The columns after it stay where the labels say they are.
;;
;; A column whose tail says nothing declares 'end instead, and loses the
;; end: a subject and a tag list both read from the left, and a middle
;; cut through a list of words invents a word that is not there.
;; the lines S breaks into at width W: at spaces, and inside a word only
;; when the word alone is wider than W
(define (list-wrap-chunks s w)
  (let loop ((words (string-split s " ")) (line "") (out '()))
    (cond ((null? words) (reverse (if (equal? line "") (if (null? out) (list "") out) (cons line out))))
          ((equal? (car words) "") (loop (cdr words) line out))
          (else
            (let* ((word (car words))
                   (n (string-length word))
                   (joined (if (equal? line "") word (string-append line " " word)))
                   (room (if (equal? line "") w (- w (string-length line) 1))))
              (cond ((<= (string-length joined) w) (loop (cdr words) joined out))
                    ;; a word that fits a line of its own starts one
                    ((<= n w) (loop words "" (cons line out)))
                    ;; a word wider than any line fills this one and goes on
                    ((> room 0)
                     (loop (cons (substring word room n) (cdr words)) ""
                           (cons (if (equal? line "") (substring word 0 room)
                                     (string-append line " " (substring word 0 room)))
                                 out)))
                    (else (loop words "" (cons line out)))))))))

;; the lines a 'wrap column adds below one line of a row: each one holds
;; the next piece of every wrapping cell and blanks the other columns
(define (list-wrap-rest cells cols)
  (let* ((pieces (let zip ((cs cells) (ks cols) (out '()))
                   (if (or (null? cs) (null? ks)) (reverse out)
                       (zip (cdr cs) (cdr ks)
                            (cons (if (and (equal? (list-col-trim (car ks)) 'wrap) (list-col-width (car ks)) (not (list-col-hidden? (car ks))))
                                      (cdr (list-wrap-chunks (list-cell-text (car cs)) (list-col-width (car ks))))
                                      '())
                                  out)))))
         (n (fold (lambda (acc p) (max acc (length p))) 0 pieces)))
    (let loop ((i 0) (out '()))
      (if (>= i n) (reverse out)
          (loop (+ i 1)
                (cons (let cell ((cs cells) (ps pieces) (acc '()))
                        (if (or (null? cs) (null? ps)) (reverse acc)
                            (cell (cdr cs) (cdr ps)
                                  (cons (if (> (length (car ps)) i)
                                            (let ((face (list-cell-face (car cs))))
                                              (if face (list (nth i (car ps)) face) (nth i (car ps))))
                                            "")
                                        acc))))
                      out))))))

(define (list-fit s w trim)
  (cond ((not w) s)
        ((<= (string-length s) w) s)
        ((<= w 3) (substring s 0 w))
        ;; a column that knows what its text IS shortens it itself: the
        ;; tags of a mail thread are words, and every word can lose its
        ;; end and still say which tag it is. The mechanism holds the
        ;; column to its width after the mode had its say.
        ((procedure? trim)
         (let ((out (trim s w)))
           (if (> (string-length out) w) (substring out 0 w) out)))
        ((equal? trim 'end) (string-append (substring s 0 (- w 1)) "…"))
        ;; a wrapping column shows its first line here; list-row-lines
        ;; lays out the rest below it
        ((equal? trim 'wrap) (car (list-wrap-chunks s w)))
        (else
          (let* ((keep (- w 1))
                 (head (quotient (+ keep 1) 2))
                 (tail (- keep head))
                 (n (string-length s)))
            (string-append (substring s 0 head) "…" (substring s (- n tail) n))))))

;; the padding of the last column is only blank space at the end of a line
(define (string-trim-right s)
  (let loop ((n (string-length s)))
    (if (and (> n 0) (equal? (substring s (- n 1) n) " "))
        (loop (- n 1))
        (substring s 0 n))))
(public! 'string-trim-right "(string-trim-right S) — S without its trailing spaces; other whitespace stays" 'ui)
(catalog-meta! 'function "string-trim-right" 'effects '(pure))

(define (list-pad s w align)
  (cond ((not w) s)
        ((equal? align 'right) (string-pad-left s w))
        (else (string-pad-right s w))))

(define (list-col-width c) (car (cdr c)))

;; A column spec is (NAME WIDTH [ALIGN [TRIM [RANK]]]) and may end with
;; 'style STYLE: how the formatted view draws the cell (badge, chip, dim,
;; title, number, date). The bare view ignores it; both read the same text.
(define (list-col-nth c i default)
  (let loop ((cs c) (i i))
    (cond ((or (null? cs) (eq? (car cs) 'style)) default)
          ((= i 0) (car cs))
          (else (loop (cdr cs) (- i 1))))))

(define (list-col-style c)
  (let ((t (memq 'style c))) (and t (pair? (cdr t)) (cadr t))))

;; the same column at another width: its align, trim, rank and style stay
(define (list-col-resize c w) (cons (car c) (cons w (cddr c))))
(define (list-col-align c) (list-col-nth c 2 'left))

;; how the column gives up space: 'middle (the default), 'end, or a fn
;; the mode wrote
(define (list-col-trim c) (list-col-nth c 3 'middle))

;; how wide the table is: the rule and the right-hand chip measure
;; themselves against it, so nothing has to ask the window
;; one row of cells as text plus the faces on it. A span is (OFFSET
;; LENGTH FACE) inside the line, in bytes, so the writer below is the
;; only place that counts absolute offsets.
(define (list-lay-out cells cols &optional fields?)
  (let loop ((cs cells) (ks cols) (text "") (spans '()) (fields '()))
    (cond
     ((or (null? cs) (null? ks))
      (if fields? (list text (reverse spans) (reverse fields))
                  (list text (reverse spans))))
     ;; a hidden column takes no room; its field stays, empty, to keep the order
     ((list-col-hidden? (car ks))
      (loop (cdr cs) (cdr ks) text spans
            (if fields? (cons (list (string-byte-length text) 0) fields) fields)))
     (else
        (let* ((k (car ks))
               (last? (not (any (lambda (c) (not (list-col-hidden? c))) (cdr ks))))
               (fitted (list-fit (list-cell-text (car cs)) (list-col-width k)
                                 (list-col-trim k)))
               ;; the last column is not padded, so the line ends where
               ;; its text ends; a right-aligned last column pads on the
               ;; left, so its text ends at the column's edge
               (align (list-col-align k))
               (padded (if (and last? (not (equal? align 'right)))
                           fitted
                           (list-pad fitted (list-col-width k) align)))
               (face (list-cell-face (car cs)))
               ;; a right-aligned cell's text sits after its padding
               (start (+ (string-byte-length text)
                         (if (equal? align 'right)
                             (- (string-byte-length padded) (string-byte-length fitted))
                             0))))
          (loop (cdr cs) (cdr ks)
                (string-append text padded
                               (if last? "" *list-gap*))
                ;; a face is one name for the whole cell, or the cell's own
                ;; spans, (OFFSET LENGTH FACE) in its text: several pills in
                ;; one cell. A cell the width trimmed loses them.
                (cond ((not face) spans)
                      ((pair? face)
                       (if (equal? fitted (list-cell-text (car cs)))
                           (append (reverse (list-shift-spans face start)) spans)
                           spans))
                      (else (cons (list start (string-byte-length fitted) face) spans)))
                (if fields? (cons (list start (string-byte-length fitted)) fields) fields)))))))

(define (list-shift-spans spans n)
  (map (lambda (s) (list (+ (car s) n) (car (cdr s)) (nth 2 s))) spans))

(define (list-rule-line w) (list (string-repeat "─" w) (list (list 0 (* 3 w) "faint"))))

;; the narrowing, on the right of the title: what you typed and how many
;; rows it left. It shows only while the list is narrowed.
;; how many things this list is showing. A row you cannot mark is not a
;; thing the list holds — dired's ".." is a way out of the directory.
(define (list-count buf)
  (let ((f (list-opt buf 'markable?))
        (separator? (list-opt buf 'separator?))
        (es (list-entries buf)))
    (if (or f separator?)
        (length (filter (lambda (e) (list-markable? buf e)) es))
        (length es))))

;; the chip counts only while the list is narrowed: the count asks the
;; mode about every row, and a wide list of 400 rows paid 200ms per draw
;; to show nothing
(define (list-chip buf)
  (let ((fs (list-filters buf)))
    (if (null? fs)
        ""
        (let* ((n (list-count buf))
               (tf (list-opt buf 'total))
               (total (if tf (tf buf) n)))
          (string-append (list-filters-text buf) "   "
                         (number->string n) " of " (number->string total))))))

;; what you typed reads back as you typed it; a kind the mode invented
;; says its name
(define (list-filter-one-text buf f)
  (cond ((equal? (car f) "match")
         (string-append "/" (car (cdr f))))
        ((equal? (car f) "section")
         (string-append "section: " (if (> (length f) 2) (nth 2 f) (cadr f))))
        ((and (equal? (car f) "not") (> (length f) 2))
         (string-append "!" (list-filter-one-text buf (nth 2 f))))
        ((and (equal? (car f) "or") (> (length f) 3))
         (string-append "(" (list-filter-one-text buf (nth 2 f))
                        " | " (list-filter-one-text buf (nth 3 f)) ")"))
        ((list-facet buf (car f))
         (string-append (plist-get (list-facet buf (car f)) 'label) ": "
                        (list-facet-display buf (car f) (car (cdr f)))))
        (else (string-append (car f) ":" (car (cdr f))))))

(define (list-filters-text buf)
  (string-join (map (lambda (f) (list-filter-one-text buf f))
                    (reverse (list-filters buf)))
               " "))

(define (list-title-line buf w)
  ;; 'title-spans may colour the title: (OFFSET LENGTH FACE) in its text
  (let* ((title (list-say buf 'title))
         (own (let ((f (list-opt buf 'title-spans))) (if f (or (f buf) '()) '())))
         (chip (list-chip buf)))
    (if (equal? chip "")
        (list title own)
        ;; 'title-cells: the extra cells a title drawn in a larger face
        ;; takes, so the chip still ends at the edge instead of wrapping
        (let* ((extra (let ((f (list-opt buf 'title-cells))) (if f (f buf) 0)))
               (gap (max 1 (- w (string-length title) (string-length chip) extra)))
               (text (string-append title (string-repeat " " gap) chip)))
          ;; the chip shows only while the list is narrowed, and it wears
          ;; the same colour as the note under it: one colour says "you
          ;; are not seeing everything"
          (list text
                (append own
                        (list (list (- (string-byte-length text) (string-byte-length chip))
                                    (string-byte-length chip) "warn"))))))))

(define (list-label-line buf cols)
  (let* ((labels (map (lambda (c) (list (string-append (string-upcase (car c)) (list-sort-mark buf c)) "faint")) cols))
         (laid (list-lay-out labels cols)))
    (list (string-trim-right (string-append "  " (car laid)))
          (list-shift-spans (car (cdr laid)) 2))))

;; the rows of ROWS that are items: a section heading is not one, so
;; "22 of 38 shown" counts what the mode's own noun counts
(define (list-item-count buf rows)
  (let loop ((rs rows) (n 0))
    (cond ((null? rs) n)
          ((list-section-start? buf (car rs)) (loop (cdr rs) n))
          (else (loop (cdr rs) (+ n 1))))))

;; A narrowed list looks exactly like a short list, and the mode's own
;; meta counts the rows it can see — "2 buffers" when the editor holds
;; fourteen. So the narrowing says itself here, in the sentence under the
;; title, and it says how to leave.
(define (list-meta-line buf)
  (let* ((said (list-say buf 'meta))
         ;; a mode's meta is a string, or the text and its own spans
         (meta (if (pair? said) (car said) said))
         (own-spans (if (pair? said) (cadr said) #f))
         (meta (if (list-more? buf)
                   (string-append meta (if (equal? meta "") "" " · ")
                                  (number->string (list-item-count buf (list-head (list-entries buf) (list-shown-count buf))))
                                  " of "
                                  (number->string (list-item-count buf (list-entries buf)))
                                  " shown")
                   meta))
         ;; the title line already names the filters
         (note "")
         (text (cond ((equal? note "") meta)
                     ((equal? meta "") note)
                     (else (string-append meta "   ·   " note)))))
    (list text
          (append (cond ((equal? meta "") '())
                        (own-spans own-spans)
                        (else (list (list 0 (string-byte-length meta) "dim"))))
                  (if (equal? note "")
                      '()
                      (list (list (- (string-byte-length text)
                                     (string-byte-length note))
                                  (string-byte-length note) "warn")))))))

;; one label per column says nothing about a row of two lines: the row
;; itself is the only place the two meet, so a two-line list shows none
;; A list that names none of its columns shows no label row: the row
;; itself says what it is, and a bar of blanks is one more line of chrome
;; over the rows.
(define (list-labelled? cols)
  (pair? (filter (lambda (c) (not (equal? (car c) ""))) cols)))

(define (list-label-lines buf cols)
  (if (or (> (list-row-height buf) 1) (not (list-labelled? cols))
          (list-opt buf 'hide-column-labels))
      '()
      (list (list-label-line buf cols))))

(define (list-table-head buf)
  (let* ((cols (list-columns buf))
         (w (list-view-width buf))
         (meta (list-meta-line buf)))
    (if (list-opt buf 'compact)
        (if (and (null? (list-filters buf))
                 (not (equal? (car meta) "")))
            ;; the meta's spans ride along, shifted past the title;
            ;; a line the width trimmed loses them, as the offsets moved
            (append (let* ((title (list-say buf 'title))
                           (text (string-append title "  " (car meta)))
                           (fitted (list-fit text w 'middle)))
                      (list (list fitted
                                  (if (equal? fitted text)
                                      (list-shift-spans (cadr meta)
                                                        (+ (string-byte-length title) 2))
                                      '()))))
                    (list-label-lines buf cols))
            (append (list (list-title-line buf w))
                    (if (equal? (car meta) "") '() (list meta))
                    (list-label-lines buf cols)))
        (append (list (list-title-line buf w))
                (if (equal? (car meta) "") '() (list meta))
                (list (list-rule-line w))
                (list-label-lines buf cols)))))

;; the header as lines. A mode's own 'header is text it wrote itself, so
;; its lines carry no faces, and it replaces the table's head. A 'panel is
;; text too, but it goes above the table's head and keeps it.
(define (list-head-lines buf)
  (let ((f (list-opt buf 'header)))
    (cond (f (list-text-lines (f buf)))
          ((list-table? buf) (append (list-panel-lines buf) (list-table-head buf)))
          (else (list (list "" '()))))))

(define (list-text-lines text) (map (lambda (l) (list l '())) (string-split text "\n")))

(define (list-panel-lines buf)
  (let ((f (list-opt buf 'panel)))
    (if f (list-text-lines (f buf)) '())))

;;; --- the keys card -------------------------------------------------------
;;; The keymap every list-mode buffer carries (docs/DESIGN-PORT.md, stage
;;; 4): a small card floating inside the window at its bottom corner, over
;;; the rows. One line: the main keys the mode declared as its footer, and
;;; `? all N`. `?` grows the card into the whole map, a grid per keymap,
;;; key then verb, read down the columns like describe-keymap; the rows
;;; underneath keep the point. The ui/keys-bar component (components.scm)
;;; draws it; this decides what it holds.

;; the whole map of a list buffer, a grid per keymap: the mode's own map
;; first, then every list's map, a key the mode shadows shown once. Each
;; grid is (TITLE ((KEY COMMAND) ...)).
(define (list-keys-grids buf)
  (if (not (boundp 'keys--expand))
      '()
      (let* ((mode (list-mode-of buf))
             (own (if mode (keys--expand (mode-keymap mode) "" '()) '()))
             (shared (keys--expand "list-mode-map" "" '()))
             (seen (map car own))
             (rest (filter (lambda (e) (not (member (car e) seen))) shared))
             (row (lambda (e)
                    (list (car e) (or (and (boundp 'command-label) (command-label (cadr e))) (cadr e))))))
        (append
          (if (pair? own) (list (list (dashboard--mode-name mode) (map row own))) '())
          (if (pair? rest) (list (list "list" (map row rest))) '())))))

;; What the shared list keys do, for the key panels.
(for-each (lambda (p) (command-label! (car p) (cadr p)))
  '(("list-toggle-mark" "mark") ("list-mark" "mark") ("list-unmark" "unmark")
    ("list-unmark-all" "unmark all") ("list-mark-all" "mark all shown")
    ("list-flag-D" "flag to delete") ("list-execute" "do the flagged")
    ("list-cycle-sorting" "next sort") ("list-cycle-grouping" "next grouping")
    ("list-filter" "filter") ("list-filter-pop" "drop last filter")
    ("list-next" "next row") ("list-keys-toggle" "more keys")
    ("list-cycle-view" "table or text")))

;; the card as blocks: #f when the mode declared no footer
;; the keys that change how the whole list shows, not what a row does:
;; the key bar draws them on a line of their own, under the row keys
(define list-view-footer-keys '("<" ">" "TAB" "f" "/"))

(defcustom 'list-keys-bar #t
  "Show the keys card at the foot of every list: two lines, and ? opens it a little more."
  'group 'appearance)

(define (list-keys-bar-blocks buf)
  (let ((footer (list-opt buf 'footer)))
    (cond
      ((not footer) #f)
      ((not list-keys-bar) '())
      (else
       (and (boundp 'component)
         (let* ((all (filter (lambda (k) (not (equal? (car k) "?"))) (footer buf)))
                (view? (lambda (k) (member (car k) list-view-footer-keys))))
         (list (component 'ui/keys-bar
                 ;; the bar owns ?: a mode that lists it says it twice
                 (list 'main (filter (lambda (k) (not (view? k))) all)
                       'view (filter view? all)
                       'expanded (if (buffer-local-value 'list-keys-expanded buf) #t #f)
                       ;; the whole map only when asked: it costs a walk of the keymaps
                       'all (eq? (buffer-local-value 'list-keys-expanded buf) 'all)
                       'grids (if (eq? (buffer-local-value 'list-keys-expanded buf) 'all)
                                  (list-keys-grids buf)
                                  '()))))))))))

(define-command "list-keys-toggle"
  "Cycle this list's keys card: two lines, a little more, the whole map, and back"
  (lambda ()
    (let* ((buf (current-buffer))
           (was (buffer-local-value 'list-keys-expanded buf))
           ;; a hidden card comes back folded; else folded, more, all
           (now (cond ((not list-keys-bar) #f) ((not was) #t) ((eq? was 'all) #f) (else 'all))))
      (unless list-keys-bar (customize-save! 'list-keys-bar #t))
      (desktop-skip! buf 'list-keys-expanded)
      (buffer-set-local! buf 'list-keys-expanded now)
      (buffer-set-local! buf 'footer-line-blocks (or (list-keys-bar-blocks buf) '()))
      (message (cond ((eq? now 'all) "every key — ? folds them")
                     (now "more keys — ? for every key")
                     (else "keys folded")))))
  'modes '(list-mode))

;; one entry's cells, one list per line of the row
(define (list-row-cells buf e &optional ctx)
  (let ((g (if ctx (list-ctx-row-cells ctx) (list-opt buf 'row-cells)))
        (f (if ctx (list-ctx-cells ctx) (list-opt buf 'cells))))
    (list-tab-tint e
      (list-nest-cells buf e
        (cond (g (g buf e))
              (f (list (f buf e)))
              (else '()))))))

;; a row that is a buffer wears that buffer's tab color: the cells of its
;; first line drawn plain or in the accent take the color; a cell with a
;; face of its own (a state, a time) keeps it
(define (list-tab-tint e cells)
  (let ((face (and (string? e) (pair? cells) (pair? (car cells))
                   (boundp 'buffer-tab-color-face) (buffer-tab-color-face e))))
    (if (not face)
        cells
        (cons (map (lambda (c)
                     (let ((own (list-cell-face c)))
                       (if (or (not own) (equal? own "") (equal? own "accent") (equal? own "default"))
                           (cons (list-cell-text c) (cons face (if (and (pair? c) (pair? (cdr c))) (cddr c) '())))
                           c)))
                   (car cells))
              (cdr cells)))))

;; CTX is the answers every row of one draw shares: the mark column,
;; the column lines, the mode's cells, row-cells, render, and key fns,
;; and the marks. One draw computes it once. Each answer reads the
;; buffer or resolves the layout profile, and a buffer read is a call
;; into the buffer's process: a row that asked ten times cost 6ms, and
;; a draw of 400 rows took seconds.
(define (list-row-ctx buf)
  (list (list-marks-column? buf) (list-column-lines buf)
        (list-opt buf 'cells) (list-opt buf 'row-cells) (list-opt buf 'render)
        (list-marks buf) (list-opt buf 'key)
        (list-matcher buf) (list-opt buf 'filter)))

(define (list-ctx-marks? ctx) (car ctx))
(define (list-ctx-column-lines ctx) (nth 1 ctx))
(define (list-ctx-cells ctx) (nth 2 ctx))
(define (list-ctx-row-cells ctx) (nth 3 ctx))
(define (list-ctx-render ctx) (nth 4 ctx))
(define (list-ctx-marks ctx) (nth 5 ctx))
(define (list-ctx-key ctx) (nth 6 ctx))

;; one entry as its lines. The mark column belongs to the mechanism:
;; three renders were each prepending their own. The mark goes on the
;; first line, and the lines under it start where it does.

(define (list-section-line label w)
  (let* ((head (string-append label " "))
         (rule (max 1 (- w (string-length head)))))
    (list (string-append head (string-repeat "─" rule))
          (list (list 0 (string-byte-length label) "list-section-name")
                (list (string-byte-length head) (+ (string-byte-length head) (* 3 rule)) "faint")))))

(define (list-row-lines buf e &optional ctx cells laid)
  (let ((label (and (list-separator? buf e) (list-opt buf 'section-label))))
    (if label
        (list (list-section-line (label buf e) (list-view-width buf)))
        (list-row-table-lines buf e ctx cells laid))))

(define (list-row-table-lines buf e &optional ctx cells laid)
  ;; LAID is the first line's layout, already worked out by the caller.
  ;; The composml pass needs the same layout to place its field ranges, so
  ;; a draw that did not share it laid every row out twice.
  (let* ((ctx (or ctx (list-row-ctx buf)))
         (marks? (list-ctx-marks? ctx))
         (column-lines (list-ctx-column-lines ctx))
         (mark (if marks? (list-mark-of buf e ctx) "")))
    (if (pair? column-lines)
        (let* ((head (string-append mark " "))
               (blank (string-repeat " " (string-length head))))
          (let loop ((cs (or cells (list-row-cells buf e ctx)))
                     (ks column-lines)
                     (first? #t)
                     (out '()))
            (if (or (null? cs) (null? ks))
                (reverse out)
                (let* ((laid (if (and first? laid) laid (list-lay-out (car cs) (car ks))))
                       (pre (if first? head blank))
                       (n (string-byte-length pre)))
                  (loop (cdr cs) (cdr ks) #f
                        (append
                          (reverse
                            (map (lambda (more)
                                   (let ((l (list-lay-out more (car ks))))
                                     (list (string-trim-right (string-append blank (car l)))
                                           (list-shift-spans (car (cdr l)) (string-byte-length blank)))))
                                 (list-wrap-rest (car cs) (car ks))))
                          (cons (list (string-trim-right (string-append pre (car laid)))
                                      (append (if (or (not first?) (equal? mark " ") (equal? mark ""))
                                                  '()
                                                  (list (list 0 (string-byte-length mark) "alert")))
                                              (list-shift-spans (car (cdr laid)) n)))
                                out)))))))
        (let ((template (list-text-template buf)))
          (list (list (string-append mark
            (if template
                (car (list-format-template (template buf e) (list-pretty? buf)))
                ((list-ctx-render ctx) buf e))) '()))))))

;; the whole view, top to bottom
;; the view: the header, then the rows. The key bar is in the header,
;; under the counts, where the eye lands on an open: at the foot of the
;; text it scrolled away with the rows.
(define (list-view-lines buf rows &optional head prepared)
  (let ((ctx (list-row-ctx buf)))
    (append (or head (list-head-lines buf))
            (apply append
              (if prepared (map cadr prepared)
                  (map (lambda (e) (list-row-lines buf e ctx)) rows))))))

;; write the lines, answer their overlays, and leave every row's byte
;; offset on the buffer — motion and the mode's own overlays then read
;; the same numbers the text has. The text goes in as ONE replace of the
;; whole buffer: a delete and then an append let a render in between
;; see an empty buffer, reset the window's top, and write it back, and
;; the view jumped. The offsets, the head count, and the row height go
;; in as one change too, with the locals the caller adds: every change
;; is a frame refresh and a render, and a draw of twelve changes was
;; twelve of each.
;;; A draw writes only what changed. Every buffer change is a frame
;;; refresh and a render, and a whole-text rewrite is a delete and an
;;; insert: the render between the two sees an empty table. A live list
;;; redraws while its rows hold still -- an age column ticks over, a
;;; token count grows -- so the lines that differ are two of thirty.
;;; Write that run. When the line count itself moves, one whole write
;;; still answers.
(define (list-lines-shared a b)
  (let loop ((x a) (y b) (n 0))
    (if (and (pair? x) (pair? y) (equal? (car x) (car y)))
        (loop (cdr x) (cdr y) (+ n 1))
        n)))

;; the bytes the lines [FROM, TO) hold, each with its newline
(define (list-lines-bytes lines from to)
  (let loop ((ls lines) (i 0) (n 0))
    (cond ((null? ls) n)
          ((and (>= i from) (< i to))
           (loop (cdr ls) (+ i 1) (+ n (string-byte-length (car ls)) 1)))
          (else (loop (cdr ls) (+ i 1) n)))))

(define (list-lines-join lines from to)
  (let loop ((ls lines) (i 0) (acc '()))
    (cond ((null? ls) (string-join (reverse acc) "\n"))
          ((and (>= i from) (< i to))
           (loop (cdr ls) (+ i 1) (cons (car ls) acc)))
          (else (loop (cdr ls) (+ i 1) acc)))))

(define (list-write-text! buf text)
  (let ((old (buffer-text buf)))
    (unless (equal? old text)
      ;; the lines both texts share at the head and the tail stay; only
      ;; the middle is replaced, so a row that came or went is one line
      ;; inserted or removed, not the whole buffer written again
      (let* ((a (string-split old "\n"))
             (b (string-split text "\n"))
             (n (length a))
             (m (length b))
             (p (list-lines-shared a b))
             (s (min (- (min n m) p) (list-lines-shared (reverse a) (reverse b)))))
        (if (> s 0)
            (let* ((start (list-lines-bytes a 0 p))
                   (stop (- (+ (buffer-size buf) 1) (list-lines-bytes a (- n s) n)))
                   (new (if (< p (- m s))
                            (string-append (list-lines-join b p (- m s)) "\n")
                            "")))
              (buffer-replace-range! buf start (- stop start) new))
            (buffer-replace-range! buf 0 (buffer-size buf) text))))))

;;; A local that holds its value is not a change: writing it again is a
;;; refresh and a render for nothing.
(define (list-set-locals! buf plist)
  (let loop ((p plist) (fresh '()))
    (cond ((or (null? p) (null? (cdr p)))
           (unless (null? fresh) (buffer-set-locals! buf fresh)))
          ((equal? (buffer-local-value (car p) buf) (cadr p)) (loop (cddr p) fresh))
          (else (loop (cddr p) (cons (car p) (cons (cadr p) fresh)))))))

(define (list-write! buf lines first-row n-rows per &optional extra-locals heights)
  ;; HEIGHTS is each row's own line count: a wrapped cell makes its row
  ;; taller than PER, and a row's start is where its own lines begin
  (let* ((starts (if (pair? heights)
                     (let loop ((hs heights) (at first-row) (out '()))
                       (if (null? hs) (reverse out) (loop (cdr hs) (+ at (car hs)) (cons at out))))
                     #f))
         ;; the lines come in order, so the starts are walked as they pass
         (row-start? (lambda (i)
                       (if starts
                           (and (pair? starts) (= i (car starts))
                                (begin (set! starts (cdr starts)) #t))
                           (and (>= i first-row) (< i (+ first-row (* n-rows per)))
                                (= 0 (modulo (- i first-row) per)))))))
  (let loop ((ls lines) (i 0) (off 0) (ovs '()) (offsets '()) (texts '()))
    (if (null? ls)
        (begin (list-write-text! buf (string-join (reverse texts) ""))
               (list-set-locals! buf
                 (append (list 'list-offsets (reverse offsets)
                               'list-head-count first-row
                               'list-row-height per)
                         (or extra-locals '())))
               (reverse ovs))
        (let ((text (car (car ls)))
              (spans (car (cdr (car ls)))))
          (loop (cdr ls) (+ i 1)
                (+ off (string-byte-length text) 1)
                (fold (lambda (acc s)
                        (cons (list (+ off (car s))
                                    (+ off (car s) (car (cdr s)))
                                    (nth 2 s))
                              acc))
                      ovs spans)
                ;; one offset per row: a row of two lines answers with
                ;; the line the reader lands on
                (if (row-start? i)
                    (cons off offsets)
                    offsets)
                (cons (string-append text "\n") texts)))))))

;;; --- where point is, in rows ---------------------------------------------------

(define (list-offsets buf) (or (buffer-local-value 'list-offsets buf) '()))

(define (list-imenu-rows buf)
  ;; one imenu row per drawn entry: the first two cells name it, the rest
  ;; are its doc, in full where the drawn line cuts them
  (let ((offs (list-offsets buf)) (es (list-entries buf)))
    (with-current-buffer buf
      (lambda ()
        (let loop ((os offs) (es es) (acc '()))
          (if (or (null? os) (null? es))
              (reverse acc)
              ;; a row the mode draws without cells (a list of cards) names
              ;; nothing, and stays out of the index
              (let* ((rc (list-row-cells buf (car es)))
                     (cells (filter (lambda (s) (and (string? s) (not (equal? (string-trim s) ""))))
                                    (map list-cell-text (if (pair? rc) (car rc) '()))))
                     (name (string-join (if (> (length cells) 2) (list (car cells) (cadr cells)) cells) "  "))
                     (doc (if (> (length cells) 2) (string-join (cddr cells) " · ") "")))
                (loop (cdr os) (cdr es)
                      (if (null? cells)
                          acc
                          (cons (list (line-number-at-pos (car os)) "entry" name doc) acc))))))))))

;; the header count comes off the buffer, not out of a fresh header: the
;; header names the row count, and asking it to count rows that a refresh
;; is halfway through replacing reads the rows that went
(define (list-index buf)
  ;; the row whose drawn start is the last at or before point: rows can be
  ;; of different heights, so a line count divided by one height drifts
  (let ((at (buffer-point buf))
        (offs (list-offsets buf)))
    (if (and (number? at) (pair? offs))
        (and (>= at (car offs)) (list-index-at-pos buf at))
        (let ((ln (line-index-at buf (or (buffer-local-value 'list-head-count buf)
                                         (list-header-lines buf)))))
          (and ln (quotient ln (list-drawn-row-height buf)))))))

(define (list-goto-index! buf i)
  (let ((offs (list-offsets buf)))
    (when (and (>= i 0) (< i (length offs)))
      (let ((p (nth i offs))
            (shown (filter (lambda (w) (equal? (cadr w) buf)) (window-list-all))))
        (if (equal? (current-buffer) buf)
            (goto-char! p)
            (begin
              (buffer-goto! buf p)
              ;; a prompt can move the list from outside: the windows
              ;; showing it keep their own point, and the client keeps each
              ;; window's point line in view, so the row follows on screen
              (for-each (lambda (w) (window-set-point! (car w) p)) shown)))
        ;; the client's own follow scroll reports back and pins the window,
        ;; and only a key IN that window unpins it. Under a prompt the keys
        ;; go to the minibuffer, so a move unpins the windows here.
        (when (pair? shown) (buffer-windows-follow-point! buf))
        (list-update-selection! buf)))))

(define (list-first-selectable-index buf)
  (let loop ((es (list-entries buf)) (i 0))
    (cond ((null? es) #f)
          ((list-selectable? buf (car es)) i)
          (else (loop (cdr es) (+ i 1))))))

(define (list-nearest-selectable-index buf from)
  (let* ((es (list-entries buf))
         (n (length es)))
    (if (= n 0)
        #f
        (let ((start (max 0 (min (- n 1) from))))
          (let forward ((i start))
            (cond ((>= i n)
                   (let backward ((j (- start 1)))
                     (cond ((< j 0) #f)
                           ((list-selectable? buf (nth j es)) j)
                           (else (backward (- j 1))))))
                  ((list-selectable? buf (nth i es)) i)
                  (else (forward (+ i 1)))))))))

(define (list-step-selectable-index buf from step)
  (let* ((es (list-entries buf))
         (n (length es)))
    (let loop ((i (+ from step)))
      (cond ((or (< i 0) (>= i n)) from)
            ((list-selectable? buf (nth i es)) i)
            (else (loop (+ i step)))))))

;; Point is the live selection. Keep its row key as durable state, and paint
;; the complete row when the mode asks for a selection face. A row can use
;; more than one line, so the overlay follows the rendered row height.
(define (list-update-selection! buf)
  (let* ((i (list-clamped-index buf))
         (entries (list-entries buf))
         (offsets (list-offsets buf))
         (face (list-opt buf 'selection-face)))
    (if (and i (< i (length entries)) (< i (length offsets)))
        (let* ((entry (nth i entries))
               (start (nth i offsets))
               ;; Selection uses the geometry already written. Re-rendering
               ;; a row here did expensive cell work on every cursor move.
               ;; 'selection-trim leaves a row's trailing spacer bytes unlit
               (end (- (if (< (+ i 1) (length offsets))
                           (nth (+ i 1) offsets) (buffer-size buf))
                       (or (list-opt buf 'selection-trim) 0))))
          ;; the key is a change, and a change is a refresh: write it
          ;; only when the selection moved
          (let ((key (list-key buf entry))
                (old (buffer-local-value 'list-selection-key buf)))
            (unless (equal? key old)
              (buffer-set-local! buf 'list-selection-key key)
              ;; the highlight moved by any means (a click, a search, M-<),
              ;; not only by the list's motion keys: preview the row it is on.
              ;; A first draw is not a move, and a row already previewed is not
              ;; previewed again.
              (when (and old
                         (list-opt buf 'preview)
                         (not (equal? key (buffer-local-value 'list-preview-key buf)))
                         (equal? (window-buffer (active-window)) buf))
                (list-preview! buf))))
          (if face
              (overlay-set! buf 'list-selection
                (list (list start end face)))
              (overlay-clear! buf 'list-selection)))
        ;; Keep the saved key when rows are temporarily empty. An async reload
        ;; can use it when the rows arrive again.
        (overlay-clear! buf 'list-selection))))

;; the row point sits on, clamped into the rows: below the last one is
;; the key bar, and a list where point can leave the rows has no row at
;; point to act on
(define (list-clamped-index buf)
  (let ((n (length (list-entries buf)))
        (i (list-index buf)))
    (cond ((= n 0) #f)
          ((not i) 0)
          ((>= i n) (- n 1))
          (else i))))

;; the client re-measures its windows after every patch. When one of them
;; changes width, the tables ON SCREEN lay themselves out again — this is
;; the window-configuration change hook, and a visible list is what
;; listens. A hidden list has no width of its own (it would lay out for
;; the active window), and the width check in list-post-command! re-lays
;; it the moment a window shows it.
(define (window-config-changed!)
  (for-each (lambda (w) (list-post-command! (cadr w))) (window-list)))

;; Point never rests in the chrome. A header line and a key bar are not
;; rows, and a verb acts on the row at point — so a click on the key bar
;; made `k` say "killed 0 buffers" and RET say "no buffer here", again
;; and again, because nothing moved point back. The nearest row takes
;; point, and the reader SEES what the next key acts on.
(define (list-snap-point! buf)
  (let ((n (length (list-entries buf))))
    (when (> n 0)
      (let ((i (list-index buf)))
        (let ((target (list-nearest-selectable-index
                        buf (cond ((not i) 0)
                                  ((>= i n) (- n 1))
                                  (else i)))))
          ;; point on a selectable row stays: a move here costs a
          ;; selection redraw and unpins the windows that show the list
          (when (and target (not (and i (= target i))))
            (list-goto-index! buf target)))))))

(define (list-restamp! buf)
  (let ((f (list-opt buf 'stamp)))
    (when f
      (unless (equal? (f buf) (buffer-local-value 'list-stamp buf))
        (list-refresh! buf)))))

;; a table lays out in characters, so a window that changed width means a
;; re-render — of the rows the list already has. A resize never needs new
;; data, so it must not call the source (the network, for sentry); only
;; `g` and the mode's own verbs fetch. After a command is the other
;; moment the width can have moved.
(define (list-post-command! buf)
  (when (list-mode-of buf)
    (when (list-table? buf)
      (let ((w (list-view-width buf)))
        (unless (equal? w (buffer-local-value 'list-width buf))
          (buffer-set-local! buf 'list-width w)
          (list-render! buf 'cached))))
    (list-restamp! buf)
    ;; a key moves nothing in most lists: the list in another window, or
    ;; this one while a key types elsewhere. Point, rows and geometry the
    ;; same as the last pass means the snap and the selection are the same.
    (let ((p (buffer-point buf))
          (e (list-entries buf))
          (o (list-offsets buf))
          (seen (buffer-local-value 'list-post-seen buf)))
      (unless (and seen (eqv? p (car seen)) (eq? e (cadr seen)) (eq? o (caddr seen)))
        (list-snap-point! buf)
        (list-update-selection! buf)
        (desktop-skip! buf 'list-post-seen)
        (buffer-set-local! buf 'list-post-seen
          (list (buffer-point buf) (list-entries buf) (list-offsets buf)))))))

(defcustom 'debounce-delay 250
  "How long the highlight rests on a row before a list shows that row's page beside it, in milliseconds. A held arrow reaches the row you want before one page is drawn or read. 0 shows the page on every move."
  'group 'list 'type 'number)

(define (list-detail-off? buf) (and (buffer-local-value 'list-detail-off buf) #t))

(define (list-preview! buf)
 ;; the phone shows one window: a page the highlight opened would cover the
 ;; list, so there only a tap opens one (phone.scm)
 (unless (or (list-detail-off? buf) (frame-local 'phone))
  ;; Every list's preview waits for the highlight to rest, then shows
  ;; whatever row is current then: a held arrow draws one page, not one per
  ;; row. A mode that must show at once says 'immediate. The row it is for
  ;; is noted, so the selection does not preview it again.
  (let ((e (list-current buf)))
    (buffer-set-local! buf 'list-preview-key (and e (list-key buf e))))
  (let ((f (list-opt buf 'preview))
        (delay (if (list-opt buf 'immediate) 0 debounce-delay)))
    (if (and f (> delay 0))
        ;; the timer fires outside the command: carry the frame the
        ;; highlight moved in, or the detail opens in another frame
        (let ((frame (selected-frame)))
          (debounce! (string-append "list-preview:" buf) delay
            (lambda (b)
              (when (buffer-exists? b)
                (let ((e (list-current b)))
                  (when e
                    (if (and frame (member frame (frame-list)))
                        (with-selected-frame frame (lambda () (f b e)))
                        (f b e))))))
            buf))
        (let ((e (list-current buf)))
          (when (and f e) (f buf e)))))))

;; the mover may not be in the list: the filter prompt is the current
;; buffer while its arrows move the rows of the list behind it
(define (list-move-in! buf step)
  (let ((i (list-clamped-index buf)))
    (when i
      (let ((target (list-step-selectable-index buf i step)))
        ;; A skipped heading can put the target on the next page.
        (when (> step 0) (list-ensure-shown! buf target))
        (list-goto-index! buf target)
        (list-preview! buf)))))

(define (list-move! step) (list-move-in! (current-buffer) step))

(domain! 'interaction)
(effects! '(read))

(define-command "list-next" "Move to the next row of this list"
  (lambda () (list-move! 1))
  'modes '(list-mode))

(define-command "list-prev" "Move to the previous row of this list"
  (lambda () (list-move! -1))
  'modes '(list-mode))

;; a screen down in a paged list: the rows the screen lands on are drawn
;; first, so the page never ends in the key bar with more rows to come
(define-command "list-page-down" "Move a screen down this list; a paged list draws its next page"
  (lambda ()
    (let* ((buf (current-buffer))
           (i (or (list-clamped-index buf) 0)))
      (list-ensure-shown! buf (+ i (window-rows)))
      (move-lines (- (window-rows) 2) next-line!)
      (list-snap-point! buf))))

(domain! 'unknown)
(effects! '(unknown))

;; the first entry's byte offset — the header may be several lines
(define (list-first-entry-pos buf)
  (+ (string-byte-length (list-header-text buf)) 1))

;; a narrow makes the old line meaningless: land on the first row. The
;; filter prompt calls this while the minibuffer is current, so it moves
;; the list's own point rather than the current buffer's.
(define (list-goto-first-entry buf)
  (if (pair? (list-offsets buf))
      (let ((i (list-first-selectable-index buf)))
        (when i (list-goto-index! buf i)))
      (let ((p (min (list-first-entry-pos buf) (buffer-size buf))))
        (if (equal? (current-buffer) buf)
            (goto-char! p)
            (buffer-goto! buf p)))))

(define (list-set-filters! buf fs)
  (buffer-set-local! buf 'list-filters fs)
  (list-refresh! buf)
  (list-goto-first-entry buf))

(domain! 'interaction)
(effects! '(write))

;;; The filter prompt has no candidates of its own: the ROWS are the
;;; candidates, and they live in the list behind the prompt. So the
;;; arrows move the highlight in that list while you type, and RET closes
;;; the prompt on the row you chose. You type, and then you select.
(define *mb-list-buffer* #f)
(define *list-filter-prompt* "Filter: ")
;; the label of the prompt that stands in front of *mb-list-buffer*: the
;; filter's own, or the one a table's prompt form chose
(define *mb-list-prompt* #f)
(define *mb-list-flush* #f)

;; #t means the arrows moved a list. #f means no list stands behind this
;; prompt, so the minibuffer keeps its own arrows. The prompt line is the
;; proof: a prompt can also close behind Scheme's back, and a stale list
;; must never steal the arrows from the next palette.
(define (mb-list-target)
  (let ((buf *mb-list-buffer*)
        (mb (minibuffer-state)))
    (and buf mb (buffer-exists? buf)
         (equal? (plist-get mb 'prompt) (or *mb-list-prompt* *list-filter-prompt*))
         buf)))

(define (mb-list-move! step)
  (let ((buf (mb-list-target)))
    (if buf
        (begin
          (when *mb-list-flush* (*mb-list-flush*))
          (with-invoking-buffer (lambda () (list-move-in! buf step))) #t)
        #f)))

;; The prompt in front of a list drives that list. Each of these answers
;; #t when a list stood behind the prompt and took the key, so the
;; minibuffer's own meaning for the key stays the fallback. What the key
;; MEANS is the list mode's: 'fold and 'regroup are fns of the buffer.
(define (mb-list-call! key)
  (let ((buf (mb-list-target)))
    (and buf
         (let ((f (list-opt buf key)))
           (and f (begin (with-invoking-buffer (lambda () (f buf))) #t))))))

;; the index of the next row that starts a section, walking STEP from
;; the row at point; #f when there is none that way
(define (list-section-index buf from step)
  (let* ((es (list-entries buf))
         (n (length es)))
    (let loop ((i (+ from step)))
      (cond ((or (< i 0) (>= i n)) #f)
            ((list-section-start? buf (nth i es)) i)
            (else (loop (+ i step)))))))

;; the index of the section the row at FROM belongs to: the nearest
;; section start at or above it, or #f above the first one
(define (list-section-here buf from)
  (let ((es (list-entries buf)))
    (let loop ((i from))
      (cond ((< i 0) #f)
            ((list-section-start? buf (nth i es)) i)
            (else (loop (- i 1)))))))

;; A section jump lands on the section's first ROW, not on its heading:
;; the jump is how you reach the rows over there, and RET must visit one.
;; A folded heading stands for its rows, so the jump rests on it.
;; Backwards means the section BEFORE this one, so the walk starts at
;; this section's own heading and not at the row you are on.
;;
;; The key belongs to the list whenever a list stands behind the prompt.
;; At the first section, backwards does nothing — it must not fall
;; through to the history and type a past answer into the filter.
(define (list-move-section! buf step)
  (let* ((i (list-clamped-index buf))
         (from (if (and i (< step 0)) (or (list-section-here buf i) i) i))
         (head (and from (list-section-index buf from step))))
    (when head
      (let* ((entries (list-entries buf))
             (target (if (list-selectable? buf (nth head entries))
                         head
                         (list-step-selectable-index buf head 1))))
        (list-ensure-shown! buf target)
        (list-goto-index! buf target)
        (list-preview! buf)))
    #t))

(define (mb-list-section! step)
  (let ((buf (mb-list-target)))
    (and buf (with-invoking-buffer (lambda () (list-move-section! buf step))))))

;; The narrowing is live, and the input IS it. The prompt opens holding
;; the query the list already has, so `/` edits the narrowing instead of
;; stacking a second one on top of it. Every keystroke narrows, every
;; DEL widens, and an empty input means no query at all. C-g closes
;; the entry while keeping its query; the filter-pop command removes it.
(define (list-filter-live!)
    (let* ((buf (current-buffer))
           (input (list-query buf))
           (delay (or (list-opt buf 'filter-delay-ms) 0))
           (key (string-append "list-filter:" (selected-frame)))
           (generation 0)
           (apply-query (lambda ()
                          (with-buffer-display-update buf
                            (lambda ()
                              (unless (equal? input (list-query buf))
                                (list-set-query! buf input)
                                (list-goto-first-entry buf))))))
           (flush (lambda ()
                    (set! generation (+ generation 1))
                    (debounce-cancel! key)
                    (apply-query)))
           (narrow (lambda (q)
                     (set! input q)
                     (set! generation (+ generation 1))
                     (if (= delay 0) (apply-query)
                         (let ((ticket generation))
                           (debounce! key delay
                             (lambda (ignored)
                               (when (and (= ticket generation)
                                          (equal? (mb-list-target) buf))
                                 (apply-query))) #f)))))
           (done (lambda ()
                   (flush)
                   (set! *mb-list-flush* #f)
                   (set! *mb-list-buffer* #f)
                   (set! *mb-list-prompt* #f))))
      (set! *mb-list-buffer* buf)
      (set! *mb-list-prompt* *list-filter-prompt*)
      (minibuffer-read* *list-filter-prompt* '()
        (list (list 'change narrow)
              (list 'confirm (lambda (q) (set! input q) (done)))
              (list 'cancel done)
              (list 'style "filter")))
      (set! *mb-list-flush* flush)
      (unless (equal? input "") (minibuffer-input! input))))

;;; Facets. A list may declare 'facets: a list of plists, each one a tab of
;;; the filter prompt. 'label names the tab, 'kind the filter it sets,
;;; 'options (buf) gives its choices as (DISPLAY VALUE). Every tab leads
;;; with All, the value #f, which drops the facet. A facet that is not a
;;; filter brings 'get (buf) and 'set (buf value) of its own.
(define (list-facets buf)
  (let ((f (list-opt buf 'facets)))
    (cond ((procedure? f) (f buf))
          ((pair? f) f)
          (else (list-column-facets buf)))))

;; A list that declares no facets still picks from tabs on /: each column
;; whose rows hold a handful of values (a kind, a state, a source) is a tab,
;; and its values are the choices. Free text still narrows the rows.
(define list-facet-max-values 24)

(define (list-column-text buf e i)
  (let ((cells (list-row-cells buf e)))
    (if (and (pair? cells) (< i (length (car cells))))
        (string-trim (list-cell-text (nth i (car cells))))
        "")))

(define (list-column-facets buf)
  (if (not (list-table? buf))
      '()
      (let* ((sep (list-opt buf 'separator?))
             (rows (filter (lambda (e) (not (and sep (sep buf e)))) (list-entries buf))))
        (let loop ((cols (list-columns buf)) (i 0) (out '()))
          (if (null? cols)
              (reverse out)
              (let ((values (fold (lambda (acc e)
                                    (let ((v (list-column-text buf e i)))
                                      (if (member v acc) acc (cons v acc))))
                                  '() rows))
                    (kind (string-append "column:" (number->string i))))
                (loop (cdr cols) (+ i 1)
                      ;; a column that tells rows apart, or says the same of all, is no tab;
                      ;; the one this list is narrowed by stays, to be widened again
                      ;; a tab's values each hold three rows or more, on the whole:
                      ;; a time or a name column is no tab
                      (if (or (assoc kind (list-filters buf))
                              (and (> (length values) 1) (<= (length values) list-facet-max-values)
                                   (<= (* 3 (length values)) (length rows))))
                          (cons (list 'label (car (car cols)) 'kind kind
                                      'options (let ((vs (reverse values)))
                                                 (lambda (buf) (map (lambda (v) (list (if (equal? v "") "(blank)" v) v)) vs))))
                                out)
                          out))))))))

(define (list-facet buf kind)
  (let ((hit (filter (lambda (f) (equal? (plist-get f 'kind) kind)) (list-facets buf))))
    (and (pair? hit) (car hit))))

(define (list-facet-options buf facet)
  (cons (list "All" #f) ((plist-get facet 'options) buf)))

(define (list-filter-of-kind? f kind)
  (or (equal? (car f) kind)
      (and (equal? (car f) "not") (> (length f) 2) (equal? (car (nth 2 f)) kind))))

(define (list-facet-entry buf facet &optional filters)
  (let ((kind (plist-get facet 'kind))
        (fs (if filters filters (list-filters buf))))
    (find (lambda (f) (list-filter-of-kind? f kind)) fs)))

(define (list-facet-value buf facet &optional filters)
  (let ((get (plist-get facet 'get)))
    (if get
        (get buf)
        (let ((f (list-facet-entry buf facet filters)))
          (cond ((not f) #f)
                ((equal? (car f) "not") (cadr (nth 2 f)))
                (else (cadr f)))))))

(define (list-facet-negated? buf facet &optional filters)
  (let ((f (list-facet-entry buf facet filters)))
    (and f (equal? (car f) "not"))))

(define (list-facet-apply-filters buf facet filters value negate?)
  (let* ((kind (plist-get facet 'kind))
         (rest (filter (lambda (f) (not (list-filter-of-kind? f kind))) filters)))
    (if value
        (cons (if negate? (list "not" "exclude" (list kind value)) (list kind value)) rest)
        rest)))

(define (list-facet-set! buf facet value &optional negate?)
  "set FACET of list BUF to VALUE (negated when NEGATE?); #f drops it"
  (let ((set (plist-get facet 'set)))
    (if set
        (begin (set buf value) (list-refresh! buf) (list-goto-first-entry buf))
        (let ((next (list-facet-apply-filters buf facet (list-filters buf) value negate?)))
          (if (list-opt buf 'local-filter)
              (begin (buffer-set-local! buf 'list-filters next)
                     (list-filter-forget! buf)
                     (list-redraw! buf)
                     (list-goto-first-entry buf))
              (list-set-filters! buf next))))))

(define (list-facet-display buf kind value)
  "the DISPLAY of VALUE among the options of facet KIND, else VALUE"
  (let* ((facet (list-facet buf kind))
         (hit (and facet (filter (lambda (o) (equal? (cadr o) value)) (list-facet-options buf facet)))))
    (if (pair? hit) (string-trim (car (car hit))) value)))

(define (list-facet-count buf facet base-filters value)
  (if (or (not value) (plist-get facet 'set) (not (list-opt buf 'local-filter)))
      #f
      (let* ((kind (plist-get facet 'kind))
             (sep (or (list-opt buf 'section?) (list-opt buf 'separator?)))
             (ctx (list-row-ctx buf))
             (other (filter (lambda (f) (not (list-filter-of-kind? f kind))) base-filters))
             (test (list kind value))
             (rows (filter (lambda (e)
                             (and (not (and sep (sep buf e)))
                                  (list-entry-kept? buf e other ctx)
                                  (list-filter-match? buf e test ctx)))
                           (list-filter-source buf))))
        (number->string (length rows)))))

(define (list-facet-prompt! buf)
  (let* ((before-filters (list-filters buf))
         (facets (list-facets buf))
         (labels (map (lambda (f) (plist-get f 'label)) facets))
         (tab (mb-tab-recall (string-append "list-facet:" buf) labels 0))
         (negate? #f)
         (facet (lambda () (nth tab facets)))
         (opts-cache '())
         (get-opts (lambda ()
                     (let ((hit (assoc tab opts-cache)))
                       (if hit (cadr hit)
                           (let ((os (list-facet-options buf (facet))))
                             (set! opts-cache (cons (list tab os) opts-cache))
                             os)))))
         (cands (lambda ()
                  (let* ((f (facet))
                         (now (list-facet-value buf f before-filters))
                         (now-neg (list-facet-negated? buf f before-filters))
                         (os (get-opts)))
                    (if negate?
                        (map (lambda (o)
                               (let* ((meta (if (> (length o) 2) (nth 2 o)
                                                (or (list-facet-count buf f before-filters (cadr o)) "")))
                                      (tag (if (and now-neg (equal? (cadr o) now)) "excluded" "exclude")))
                                 (list (string-append "!" (car o))
                                       (if (equal? meta "") tag (string-append meta " · " tag)))))
                             (filter (lambda (o) (cadr o)) os))
                        (map (lambda (o)
                               (let* ((val (cadr o))
                                      (meta (if (> (length o) 2) (nth 2 o)
                                                (or (list-facet-count buf f before-filters val) "")))
                                      (tag (cond ((not (equal? val now)) "")
                                                 ((not val) "")
                                                 (now-neg "excluded")
                                                 (else "active"))))
                                 (list (car o)
                                       (cond ((equal? tag "") meta)
                                             ((equal? meta "") tag)
                                             (else (string-append meta " · " tag))))))
                             os)))))
         (lookup-opt (lambda (label)
                       (let ((clean (if (and negate? (string-prefix? "!" label))
                                        (substring-bytes label 1 (string-byte-length label))
                                        label)))
                         (assoc clean (get-opts)))))
         (preview-filters! (lambda (fs)
                             (when (list-opt buf 'local-filter)
                               (with-buffer-display-update buf
                                 (lambda ()
                                   (buffer-set-local! buf 'list-filters fs)
                                   (list-filter-forget! buf)
                                   (list-redraw! buf))))))
         (on-select (lambda (label)
                      (let ((f (facet)))
                        (when (and (not (plist-get f 'set)) (string? label))
                          (let ((hit (lookup-opt label)))
                            (when hit
                              (preview-filters!
                                (list-facet-apply-filters buf f before-filters (cadr hit) negate?))))))))
         (on-confirm (lambda (label)
                       (let* ((f (facet))
                              (hit (lookup-opt label))
                              (now (list-facet-value buf f before-filters))
                              (now-neg (list-facet-negated? buf f before-filters)))
                         ;; restore baseline so toggle checks and set! start clean
                         (unless (plist-get f 'set)
                           (buffer-set-local! buf 'list-filters before-filters))
                         (when hit
                           (let* ((val (cadr hit))
                                  (same? (and val (equal? val now) (eq? (not (not negate?)) (not (not now-neg))))))
                             (list-facet-set! buf f (if same? #f val) negate?)))))))
    (minibuffer-read-preview "Filter (! to exclude): " (cands)
      on-select on-confirm
      ;; C-g restores the filters the prompt opened with
      (lambda () (preview-filters! before-filters))
      #f "minibuffer")
    (set! *mb-change-fn*
      (lambda (input)
        (let ((want-neg (string-prefix? "!" (string-trim input))))
          (unless (eq? want-neg negate?)
            (set! negate? want-neg)
            (minibuffer-preview-candidates! (cands) on-confirm)))))
    ;; the shared tab row: side arrows step, SPC KEY jumps, TAB locks
    (minibuffer-tabbed! (map (lambda (l) (list l l)) labels) (nth tab labels)
      (lambda (label)
        (set! tab (let loop ((ls labels) (i 0)) (cond ((null? ls) tab) ((equal? (car ls) label) i) (else (loop (cdr ls) (+ i 1))))))
        (mb-tab-remember! (string-append "list-facet:" buf) label)
        (minibuffer-preview-candidates! (cands) on-confirm)))))

(define-command "list-filter"
  "Search this list: keep the rows whose name or content matches what you type. / is the search key on every list"
  (lambda () (list-filter-live!))
  'modes '(list-mode))

(define-command "list-facets"
  "Narrow this list by a facet (group, project, status) from the tabs when the list has them, else search as / does"
  (lambda ()
    (if (pair? (list-facets (current-buffer)))
        (list-facet-prompt! (current-buffer))
        (list-filter-live!)))
  'modes '(list-mode))

(define (list-cycle-declared! option absent)
  (let* ((buf (current-buffer))
         (cycle (list-opt buf option)))
    (if cycle (cycle buf) (message absent))))

(define (list-clear-section-filter! buf)
  (let ((fs (list-filters buf)))
    (when (assoc "section" fs)
      (buffer-set-local! buf 'list-filters (alist-delete fs "section"))
      (list-filter-forget! buf))))

(define-command "list-narrow-section"
  "Narrow this list to the section at point, keeping other filters"
  (lambda ()
    (let* ((buf (current-buffer))
           (idx (list-section-here buf (or (list-index buf) 0))))
      (if (not idx)
          (message "no section at point")
          (let* ((head (nth idx (list-entries buf)))
                 (key (list-key buf head))
                 (label (list-section-label buf head))
                 (unfold (list-opt buf 'unfold-section))
                 (rest (alist-delete (list-filters buf) "section")))
            (when unfold (unfold buf head))
            (buffer-set-local! buf 'list-filters (cons (list "section" key label) rest))
            (list-filter-forget! buf)
            (list-redraw! buf)
            (list-goto-first-entry buf)
            (message (string-append "narrowed to " label))))))
  'modes '(list-mode))

(define-command "list-widen-section"
  "Show every section in this list, keeping other filters"
  (lambda ()
    (let* ((buf (current-buffer))
           (had-sec (assoc "section" (list-filters buf)))
           (had-ib (buffer-local-value 'ibuffer-narrow-group buf)))
      (if (not (or had-sec had-ib))
          (message "not narrowed to a section")
          (begin
            (when had-ib (buffer-set-local! buf 'ibuffer-narrow-group #f))
            (when had-sec
              (buffer-set-local! buf 'list-filters (alist-delete (list-filters buf) "section")))
            (list-filter-forget! buf)
            (list-redraw! buf)
            (message "widened")))))
  'modes '(list-mode))

(define-command "list-pick-grouping"
  "Pick how this list groups its rows"
  (lambda ()
    (let* ((buf (current-buffer))
           (gs-opt (list-opt buf 'groupings))
           (set-g (list-opt buf 'set-grouping)))
      (if (not (and gs-opt set-g))
          (list-cycle-declared! 'regroup "this list has no grouping")
          (let* ((raw (if (procedure? gs-opt) (gs-opt buf) gs-opt))
                 (cur-opt (list-opt buf 'current-grouping))
                 (cur (and cur-opt (cur-opt buf)))
                 (pairs (map (lambda (g)
                               (if (pair? g) (list (cadr g) (car g))
                                   (list (symbol->string g) g)))
                             raw))
                 (cands (map (lambda (p)
                               (list (car p) (if (equal? (cadr p) cur) "current" "")))
                             pairs)))
            (minibuffer-read-preview "Group by: " cands
              (lambda (label) #f)
              (lambda (label)
                (let ((hit (assoc label pairs)))
                  (when hit
                    (list-clear-section-filter! buf)
                    (set-g buf (cadr hit)))))
              (lambda () #f)
              #f "minibuffer")))))
  'modes '(list-mode))

(define-command "list-cycle-grouping"
  "Cycle through the grouping mechanisms declared by this list; with C-u pick one directly"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (and (current-prefix-arg) (list-opt buf 'groupings) (list-opt buf 'set-grouping))
          (run-command "list-pick-grouping")
          (begin
            (list-clear-section-filter! buf)
            (list-cycle-declared! 'regroup "this list has no grouping")))))
  'modes '(list-mode))

(define-command "list-cycle-sorting"
  "Sort by the next column; pressed twice at once, turn the order round"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (pair? (list-sorts buf))
          (list-sort-press! buf)
          (list-cycle-declared! 'resort "this list has no sorting"))))
  'modes '(list-mode))

(define-command "list-filter-pop" "Drop the most recent filter on this list; with C-u drop every filter"
  (lambda ()
    (let ((buf (current-buffer)))
      (cond ((null? (list-filters buf)) (message "no filter"))
            ((current-prefix-arg)
             (list-filter-clear! buf)
             (list-goto-first-entry buf)
             (message "cleared all filters"))
            (else
             (list-filter-pop! buf)
             (list-goto-first-entry buf)))))
  'modes '(list-mode))

(domain! 'unknown)
(effects! '(unknown))

;;; the refresh every one of them wrote by hand

;; a row may want colour, and colour is byte ranges — so the list tells
;; the row where its line landed rather than making the caller keep its
;; own running offset
(define (list-row-overlays buf rows)
  ;; The row context is what a draw already worked out once: the key
  ;; function and the marks. Asking a row whether it is marked without it
  ;; read the mode option and the marks local again, per row, so a page of
  ;; 60 paid 120 reads to answer "no" 60 times. The context is built here
  ;; and handed down.
  (let ((ovf (list-opt buf 'overlays))
        (ctx (list-row-ctx buf)))
    (if (not ovf)
        '()
        (let loop ((es rows) (offs (list-offsets buf)) (out '()))
          (if (or (null? es) (null? offs))
              (reverse out)
              (loop (cdr es) (cdr offs)
                    (append (reverse (ovf buf (car es) (car offs) ctx)) out)))))))

;; where a row went: a refresh may reorder the rows, and the reader stays
;; on the row rather than on its number
(define (list-index-of buf rows key)
  (let loop ((es rows) (i 0))
    (cond ((null? es) #f)
          ((equal? (list-key buf (car es)) key) i)
          (else (loop (cdr es) (+ i 1))))))

;;; --- pages -------------------------------------------------------------------
;;; A mode with many rows declares 'page-size N. The draw writes the first
;;; page; the reader who moves past its end gets the next page, and the
;;; header says how many rows the page holds of the whole. The entries
;;; keep every row, so the counts, the filters, and the marks see them
;;; all, and the drawn rows are a prefix of the entries, so an index means
;;; the same row in both.

;; 'page-size is a count, or a function of the buffer: a page that
;; follows the window draws what the reader can see and no more
(define (list-page-size buf)
  (let ((size (list-opt buf 'page-size)))
    (if (procedure? size) (size buf) size)))

;; how many rows the next draw writes: the pages opened so far, or one
(define (list-page-limit buf)
  (let ((size (list-page-size buf)))
    (and size (max size (or (buffer-local-value 'list-page-limit buf) 0)))))

(define (list-page-rows buf rows)
  (let ((limit (list-page-limit buf)))
    (if (and limit (> (length rows) limit))
        (let loop ((rs rows) (k limit) (acc '()))
          (if (or (null? rs) (= k 0))
              (reverse acc)
              (loop (cdr rs) (- k 1) (cons (car rs) acc))))
        rows)))

(define (list-shown-count buf)
  (or (buffer-local-value 'list-shown-count buf) (length (list-entries buf))))

;; only a paged list has more: a mode without pages may set its own
;; entries after a draw, and the count of the last draw is not a page
(define (list-more? buf)
  (and (list-page-size buf)
       (< (list-shown-count buf) (length (list-entries buf)))))

;; draw enough pages to show row WANT (an index); nothing when it shows
;; before a draw: raise the page limit so ROWS shows the row of each KEY
(define (list-page-cover! buf rows keys)
  (let ((size (list-page-size buf))
        (want (fold (lambda (acc k)
                      (let ((i (and k (list-index-of buf rows k))))
                        (if (and i (> i acc)) i acc)))
                    -1 keys)))
    (when (and size (>= want (or (list-page-limit buf) 0)))
      (buffer-set-local! buf 'list-page-limit
        (min (length rows) (* (+ 1 (quotient want size)) size))))))

(define (list-ensure-shown! buf want)
  (let ((size (list-page-size buf)))
    (when (and size (list-more? buf) (>= want (list-shown-count buf)))
      (let* ((total (length (list-entries buf)))
             (pages (+ 1 (quotient want size)))
             (limit (min total (* pages size))))
        (buffer-set-local! buf 'list-page-limit limit)
        (list-redraw! buf)))))

(define (list-more! buf)
  (list-ensure-shown! buf (list-shown-count buf)))

;; the row index at byte POS: the last row whose start is at or before it
(define (list-index-at-pos buf pos)
  (let loop ((offs (list-offsets buf)) (i 0) (best #f))
    (cond ((null? offs) best)
          ((<= (car offs) pos) (loop (cdr offs) (+ i 1) i))
          (else best))))

;; the row key at byte POS, or #f in the header
(define (list-key-at-pos buf pos)
  (let ((i (list-index-at-pos buf pos))
        (es (list-entries buf)))
    (and i (< i (length es)) (list-key buf (nth i es)))))

;; Every window showing BUF and the row its own point is on (Emacs
;; dired-save-positions). A window keeps its own point; the buffer's
;; point is only the selected window's. -> ((WIN KEY) ...)
(define (list-window-places buf)
  (fold (lambda (acc w)
          (if (equal? (cadr w) buf)
              (let ((p (window-point (car w))))
                (cons (list (car w) (and (number? p) (list-key-at-pos buf p))) acc))
              acc))
        '()
        (window-list-all)))

;; put each window back on its row after a rewrite (Emacs
;; dired-restore-positions). The rewrite clamped every stored window
;; point to 0; the buffer point alone reaches only the selected window.
(define (list-restore-window-places! buf places rows)
  (let ((offs (list-offsets buf))
        (last (- (list-shown-count buf) 1)))
    (for-each
      (lambda (place)
        (let ((i (and (cadr place) (list-index-of buf rows (cadr place)))))
          (when (and i (>= last 0))
            (let ((at (min i last)))
              (when (< at (length offs))
                (let ((p (nth at offs)))
                  ;; A refresh that left this row at the same byte left the
                  ;; window alone too. Re-setting it still makes the client
                  ;; follow point and repaint the window.
                  (unless (equal? (window-point (car place)) p)
                    (window-set-point! (car place) p))))))))
      places)))

;; Optional semantic projection of the same selectable rows. Text offsets stay
;; authoritative for commands, search, marks, and per-window selection.
;; Field boundaries come from the same layout operation that wrote the text.
(define (list-composml-fields buf row start &optional ctx fields cells laid)
  (let ((fields (or fields (list-opt buf 'composml-fields))))
    (if (not fields) '()
      (let* ((ctx (or ctx (list-row-ctx buf)))
             (prefix (+ (string-byte-length (if (list-ctx-marks? ctx) (list-mark-of buf row ctx) "")) 1))
             ;; the row was laid out once, when its lines were made
             (laid (or laid
                       (list-lay-out (car (or cells (list-row-cells buf row ctx)))
                                     (car (list-ctx-column-lines ctx)) #t))))
        (let loop ((ranges (nth 2 laid)) (descs (fields buf row)) (out '()))
          (if (or (null? ranges) (null? descs)) (reverse out)
            (let* ((r (car ranges)) (a (+ start prefix (car r))))
              (loop (cdr ranges) (cdr descs)
                (if (> (cadr r) 0) (cons (list a (+ a (cadr r)) (car descs)) out) out)))))))))

;; Template layout and semantic columns are shared by all list modes.
(define-style! 'list-template "
.semantic-direct.line {
  display: grid; grid-template-columns: none; grid-auto-columns: 1ch;
  column-gap: 0; align-items: baseline; white-space: nowrap;
}
.semantic-direct > [data-col] {
  grid-row: 1; grid-column: var(--field-column) / span var(--field-width);
  min-width: 0; white-space: pre; overflow: hidden;
}
")

(public! 'list-format-template
  "(list-format-template FIELDS PRETTY?) — format (TEXT CLASS WIDTH TRIM PREFIX) fields as text and relative UTF-8 ranges; WIDTH #f leaves text natural")
(define (list-format-template fields pretty?)
  (let loop ((rest fields) (at 0) (texts '()) (ranges '()))
    (if (null? rest) (list (string-join (reverse texts) "") (reverse ranges))
        (let* ((f (car rest)) (width (nth 2 f))
               (text (string-append (or (nth 4 f) "")
                       (if (and pretty? width)
                           (string-pad-right (list-fit (car f) width (or (nth 3 f) 'end)) width)
                           (car f))))
               (end (+ at (string-byte-length text))))
          (loop (cdr rest) end (cons text texts)
            (if (= at end) ranges
                (cons (list at end (list 'tag "span" 'class (cadr f))) ranges)))))))

(define (list-text-template buf)
  (let ((prepare (list-opt buf 'prepare-template)))
    (if prepare (prepare buf) (list-opt buf 'text-template))))

(define (list-pretty? buf)
  (let ((option (list-opt buf 'pretty)))
    (if (procedure? option) (option buf) option)))

(define (list-relative-fields buf row start ctx block)
  (let ((fields (plist-get block 'relative-fields)))
    (if (not fields) '()
        (let* ((prefix (if (list-ctx-marks? ctx)
                           (string-byte-length (list-mark-of buf row ctx)) 0))
               (base (+ start prefix)))
          (append
            (if (> prefix 0)
                (list (list start base (list 'tag "span" 'class "list-mark"))) '())
            (map (lambda (field)
                   (list (+ base (car field)) (+ base (cadr field)) (nth 2 field))) fields))))))

;; The formatted view. A plain table draws each row as a grid of cells,
;; built from the same columns and cells as the bare text: the columns the
;; width keeps (their ranks drop the rest, as in the bare view), on their
;; widths, in the sans face. A column's 'style says how its cell looks:
;; title, dim, number, date, stars, or badge (a pill). STYLE may be a list,
;; (badge good), or a fn of (BUF ROW) that answers one, so a pill's tone
;; follows its word. A mode that draws its rows itself says 'composml; a
;; mode with 'plain #t, a text template or composml fields keeps the text.
(define (list-style-name s) (if (symbol? s) (symbol->string s) s))

(define (list-grid? buf)
  (and (not (list-opt buf 'plain))
       (not (list-opt buf 'composml-fields))
       (not (list-text-template buf))
       (let ((cl (list-column-lines buf))) (and (pair? cl) (null? (cdr cl))))))

(define (list-own-composml buf)
  (or (list-opt buf 'composml)
      (let ((item-fn (list-opt buf 'item)))
        (and item-fn (lambda (b row) (component 'ui/list-item (item-fn b row)))))
      (and (list-grid? buf) list-grid-row)))

;; a face is the class the text view gives it: f-NAME, the face's own CSS
(define (list-face-class face) (and (string? face) (not (equal? face "")) (string-append "f-" face)))

;; a cell whose face is its own spans, (OFFSET LENGTH FACE) in bytes, draws
;; as segs, so its pills keep their colours in the grid too
(define (list-face-segs text spans)
  (let loop ((ss (sort spans)) (at 0) (out '()))
    (let ((n (string-byte-length text)))
      (if (null? ss)
          (reverse (if (< at n) (cons (list "" (substring-bytes text at n)) out) out))
          (let* ((s (car ss)) (a (max at (car s))) (e (min n (+ (car s) (cadr s)))))
            (if (>= a e) (loop (cdr ss) at out)
                (loop (cdr ss) e
                      (cons (list (or (list-face-class (nth 2 s)) "") (substring-bytes text a e))
                            (if (< at a) (cons (list "" (substring-bytes text at a)) out) out)))))))))

(define (list-grid-cell buf c cell row)
  (let* ((text (or (list-cell-text cell) ""))
         (face (list-cell-face cell))
         (s (list-col-style c))
         (s (if (procedure? s) (s buf row) s))
         (names (filter (lambda (n) n) (cond ((not s) '()) ((pair? s) s) (else (list s)))))
         (kind (and (pair? names) (list-style-name (car names))))
         (class (string-join (append (list "lg-cell")
                                     (if (string? face) (list (list-face-class face)) '())
                                     (if kind (list (string-append "lg-" kind)) '()))
                             " ")))
    (cond ((and (equal? kind "avatar") (not (equal? text "")))
           (if (or (string-prefix? "http://" text) (string-prefix? "https://" text)
                   (string-prefix? "/" text) (string-prefix? "data:" text))
               (list 'tag "span" 'class class
                     'children (list (list 'tag "img" 'class "lg-avatar"
                                           'attrs (list (list "src" text) (list "alt" "") (list "referrerpolicy" "no-referrer")))))
               (list 'tag "span" 'class class
                     'children (list (list 'tag "span" 'class "lg-avatar lg-avatar-tile"
                                           'text (list-item--initials text))))))
          ((and (equal? kind "icon") (not (equal? text "")))
           (if (or (string-prefix? "http://" text) (string-prefix? "https://" text)
                   (string-prefix? "/" text) (string-prefix? "data:" text))
               (list 'tag "span" 'class class
                     'children (list (list 'tag "img" 'class "lg-icon"
                                           'attrs (list (list "src" text) (list "alt" "") (list "referrerpolicy" "no-referrer")))))
               (list 'tag "span" 'class class 'text text)))
          ((and (equal? kind "badge") (not (equal? text "")))
           (list 'tag "span" 'class class
                 'segs (list (list (string-join (cons "c-badge lg-pill" (map list-style-name (cdr names))) " ") text))))
          ((pair? face)
           (list 'tag "span" 'class class 'segs (list-face-segs text face)))
          (else
           (list 'tag "span" 'class class 'text text)))))

(define (list-grid-template cols . flex)
  ;; the visible columns on their widths. FLEX, when given, holds one flag
  ;; per column: the flagged column, the one declared without a width, takes
  ;; what is left; without one, the last column does. A width is the most a
  ;; column takes, not the least: a window narrower than the widths the list
  ;; was laid out for shrinks the columns, and a long cell ends in an
  ;; ellipsis, rather than the row running off the window. The column that
  ;; takes what is left keeps a floor (20ch, or 40% of a very narrow row):
  ;; a grid grows its sized columns to their widths before a 1fr one gets
  ;; any room, so without it the name was the column that shrank to nothing
  (let* ((n (length cols))
         (flags (if (pair? flex) (car flex) '()))
         (fill (let loop ((fs flags) (i 1))
                 (cond ((null? fs) n) ((car fs) i) (else (loop (cdr fs) (+ i 1)))))))
    (string-append "grid-template-columns:"
      (string-join (let loop ((ks cols) (i 1) (out '()))
                     (if (null? ks) (reverse out)
                         (loop (cdr ks) (+ i 1)
                               (cons (if (= i fill) "minmax(min(20ch,40%),1fr)"
                                         (string-append "minmax(0," (number->string (list-col-width (car ks))) "ch)"))
                                     out))))
                   " "))))

(define (list-grid-flex buf)
  ;; one flag per fitted column: #t for the one that takes the spare width.
  ;; That is the column declared without a width; when every column has
  ;; one, it is the first column the list trims to fit (a TRIM procedure,
  ;; as ibuffer's and chat-list's name column), since its width is only a
  ;; character estimate and the grid can give it the real room
  (let* ((declared (let ((d (list-declared-columns buf))) (if (pair? d) (car d) '())))
         (open (map (lambda (c) (not (list-col-width c))) declared)))
    (if (member #t open) open
        (let loop ((cs declared) (found #f) (out '()))
          (if (null? cs) (reverse out)
              (let ((hit (and (not found) (pair? (cdr (car cs))) (pair? (cddr (car cs)))
                              (pair? (cdddr (car cs))) (procedure? (cadddr (car cs))))))
                (loop (cdr cs) (or found hit) (cons (and hit #t) out))))))))

(define (list-grid-row buf row)
  (let* ((cols (car (list-column-lines buf)))
         (cells (let ((cs (list-row-cells buf row))) (if (pair? cs) (car cs) '())))
         (shown (let loop ((ks cols) (cs cells) (fs (list-grid-flex buf)) (out '()))
                  (if (or (null? ks) (null? cs)) (reverse out)
                      (loop (cdr ks) (cdr cs) (if (pair? fs) (cdr fs) '())
                            (if (list-col-hidden? (car ks)) out
                                (cons (list (car ks) (car cs) (and (pair? fs) (car fs))) out)))))))
    ;; a grid has no mark column: the row says it is marked, and the page
    ;; tints the whole row ([marked=true] in composml.css)
    (list 'tag "c-item" 'class "lg-row"
          'attrs (append (list (list "style" (list-grid-template (map car shown) (map caddr shown))))
                         (let ((m (list-mark-of buf row)))
                           (if (equal? m " ") '()
                               (list (list "marked" "true") (list "mark" m)))))
          'children (map (lambda (p) (list-grid-cell buf (car p) (cadr p) row)) shown))))

;; TEXT cut at SPANS ((START LEN FACE) ...), byte offsets in order, into
;; segs ((CLASS TEXT) ...): a span draws in its face, the gaps plain. A
;; span that starts inside the one before it is dropped.
(define (list-spans->segs text spans)
  (let ((end (string-byte-length text)))
    (let loop ((pos 0) (ss spans) (out '()))
      (if (null? ss)
          (reverse (if (< pos end) (cons (list "" (substring-bytes text pos end)) out) out))
          (let* ((st (car (car ss))) (stop (min end (+ st (cadr (car ss))))))
            (if (or (< st pos) (>= st end))
                (loop pos (cdr ss) out)
                (loop stop (cdr ss)
                      (cons (list (string-append "f-" (caddr (car ss))) (substring-bytes text st stop))
                            (if (> st pos) (cons (list "" (substring-bytes text pos st)) out) out)))))))))

;; The grid's head: the narrowing chip, the mode's meta and panel lines,
;; and the column labels on the rows' grid. The list's title is not in
;; it: the header line already names the buffer. Nothing in it wraps; a
;; line too long for the window is cut.
(define (list-grid-head buf head)
  (if (list-opt buf 'header)
      (map (lambda (ln) (list 'tag "div" 'class "lg-head-line" 'text (car ln))) head)
      (let* ((all (car (list-column-lines buf)))
             (flex (let loop ((ks all) (fs (list-grid-flex buf)) (out '()))
                     (if (null? ks) (reverse out)
                         (loop (cdr ks) (if (pair? fs) (cdr fs) '())
                               (if (list-col-hidden? (car ks)) out
                                   (cons (and (pair? fs) (car fs)) out))))))
             (cols (filter (lambda (c) (not (list-col-hidden? c))) all))
             (chip (list-chip buf))
             (meta-line (list-meta-line buf))
             (meta (car meta-line))
             (line (lambda (cls text) (list 'tag "div" 'class cls 'text text))))
        (append
          (map (lambda (ln) (line "lg-head-line" (car ln))) (list-panel-lines buf))
          (if (equal? chip "") '()
              (list (list 'tag "div" 'class "lg-head-title"
                          'children (list (list 'tag "span" 'class "f-warn" 'text chip)))))
          (if (equal? meta "") '()
              (list (list 'tag "div" 'class "lg-head-line f-dim"
                          'segs (list-spans->segs meta (cadr meta-line)))))
          (if (or (list-opt buf 'hide-column-labels) (list-opt buf 'item)) '()
              (list (list 'tag "div" 'class "lg-row lg-head"
                          'attrs (list (list "style" (list-grid-template cols flex)))
                          'children (map (lambda (c) (list 'tag "span" 'class "lg-cell" 'text (string-append (car c) (list-sort-mark buf c)))) cols))))))))

(define-style! 'list-grid "
.lg-row { display: grid; column-gap: 1ch; align-items: center; padding: 3px 0; font-family: var(--font-sans); font-size: calc(var(--list-size, 12.5px) * var(--text-scale-factor, 1)); }
/* a row is also a semantic item: keep the list's own height, not the item's padding */
.semantic-list > .lg-row { padding: 3px 0; column-gap: 1ch; }
/* a marked row is tinted whole: a grid has no mark column to show it */
.lg-row[marked=true] { background: var(--list-marked-bg, color-mix(in srgb, var(--accent-fg, #7aa2f7) 22%, transparent)); }
.lg-row > .lg-cell { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
.lg-avatar { width: 24px; height: 24px; border-radius: 50%; object-fit: cover; display: inline-block; vertical-align: middle; background: var(--hl-line-bg); }
.lg-avatar-tile { display: inline-grid; place-items: center; font-size: 10px; font-weight: 600; background: color-mix(in srgb, var(--accent-fg) 18%, var(--hl-line-bg)); color: var(--accent-fg); }
.lg-icon { width: 20px; height: 20px; border-radius: 4px; object-fit: contain; display: inline-block; vertical-align: middle; background: var(--hl-line-bg); }
.lg-head { color: var(--dim-fg); text-transform: uppercase; border-bottom: 1px solid var(--border-bg); }
/* the header's grid measures as the rows' do (a ch and the 1ch gap are the
   row's font), so its columns sit over theirs; only its text is smaller */
.lg-head > .lg-cell { font-size: calc(11px * var(--text-scale-factor, 1)); letter-spacing: .04em; }
/* the rows sit inside the list's 7px side padding: the header row too */
.semantic-list-header > .lg-head { padding-left: 7px; padding-right: 7px; }
.lg-head-title { display: flex; justify-content: space-between; gap: 2ch; padding: 6px 0 2px; font-family: var(--font-sans); font-weight: 600; white-space: pre; overflow: hidden; }
.lg-head-title > span { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
.lg-head-title > span + span { flex: none; font-weight: 400; }
.lg-head-line { font-family: var(--font-sans); font-size: calc(12px * var(--text-scale-factor, 1)); white-space: pre; overflow: hidden; text-overflow: ellipsis; }
.lg-title { font-weight: 600; color: var(--default-fg); }
.lg-dim, .lg-date { color: var(--dim-fg); }
.lg-number, .lg-date { font-variant-numeric: tabular-nums; }
.lg-number { text-align: right; }
.lg-stars { color: var(--warn-fg); letter-spacing: -1px; font-size: calc(11px * var(--text-scale-factor, 1)); }
.lg-badge { display: flex; align-items: center; }
.lg-pill.c-badge { border-radius: 999px; padding: 0 8px; font-size: calc(10px * var(--text-scale-factor, 1)); font-weight: 600; letter-spacing: .03em; line-height: calc(17px * var(--text-scale-factor, 1)); text-transform: lowercase; color: var(--dim-fg); background: var(--hl-line-bg); max-width: 100%; overflow: hidden; text-overflow: ellipsis; }
.lg-pill.c-badge.good { color: var(--ok-fg); background: color-mix(in srgb, var(--ok-fg) 16%, transparent); }
.lg-pill.c-badge.warn { color: var(--warn-fg); background: color-mix(in srgb, var(--warn-fg) 16%, transparent); }
.lg-pill.c-badge.bad { color: var(--alert-fg); background: color-mix(in srgb, var(--alert-fg) 16%, transparent); }
.lg-pill.c-badge.info { color: var(--accent-fg); background: color-mix(in srgb, var(--accent-fg) 16%, transparent); }
")

;; Semantic text records keep the existing text, faces and line geometry.
(define (list-composml-text! buf rows &optional prepared destination)
  (let ((record (or (list-opt buf 'composml-record)
                    (lambda (b row) (list 'tag "c-item"))))
        (root (or (list-opt buf 'composml-root)
                  (lambda (b) (list 'tag "c-list" 'attrs
                    (list (list "mode" (list-mode-of b))))))))
    (unless (list-own-composml buf)
      (desktop-skip! (or destination buf) 'render-text-root)
      (desktop-skip! (or destination buf) 'render-records)
      ;; the draw's own context and field fn, read once: a row that asked
      ;; for them itself cost this pass twice its time (docs/LISTS.md).
      (let* ((ctx (list-row-ctx buf))
             (fields (list-opt buf 'composml-fields))
             (key-of (list-ctx-key ctx)))
        (list-set-locals! (or destination buf)
          ;; rows-click: a click on a row opens it (list-mouse-open), and
          ;; the page shows a pointer over the rows
          (list 'render-text-root (let ((r (root buf)))
                                    (plist-put r 'attrs (cons (list "rows-click" "true")
                                                              (or (plist-get r 'attrs) '()))))
                'render-records
                (let loop ((rs rows) (offsets (list-offsets buf)) (ps prepared) (out '()))
                  (if (or (null? rs) (null? offsets)) (reverse out)
                    (let* ((row (car rs)) (start (car offsets))
                           (size (fold (lambda (n ln) (+ n (string-byte-length (car ln)) 1))
                                       0 (if (pair? ps) (cadr (car ps)) (list-row-lines buf row ctx))))
                           (block (append
                                    (if (and (pair? ps) (> (length (car ps)) 3))
                                        (list 'relative-fields (nth 3 (car ps))
                                              'layout (if (nth 4 (car ps)) "columns" #f)) '())
                                    (record buf row))))
                      (loop (cdr rs) (cdr offsets) (and (pair? ps) (cdr ps))
                        (cons (list start (+ start size)
                                (append (list 'fields (if fields (list-composml-fields buf row start ctx fields
                                                                (and (pair? ps) (car (car ps)))
                                                                (and (pair? ps) (nth 2 (car ps))))
                                                (list-relative-fields buf row start ctx block))
                                              'attrs (append
                                (list (list "record-id" (let ((key (if key-of (key-of buf row) row)))
                                  (if (string? key) key (value->string key)))))
                                (or (plist-get block 'attrs) '()))) block)) out)))))))))))

;; A list whose 'anchor names its rows declares each drawn row an anchor, so
;; imenu and the outline index them. ('anchor BUF ROW) answers (NAME DATA), or #f
;; for a row that is no stop; DATA's 'kind files the row under a tab of imenu
(define (list-anchors! buf shown)
  (let ((f (list-opt buf 'anchor)))
    (when f
      (let loop ((rs shown) (os (list-offsets buf)) (out '()))
        (if (or (null? rs) (null? os))
            (anchor-index! buf (reverse out))
            (let ((a (f buf (car rs)))
                  (end (if (pair? (cdr os)) (- (cadr os) 1) (buffer-size buf))))
              (loop (cdr rs) (cdr os)
                    (if a (cons (list (car a) (car os) end #f (cadr a)) out) out))))))))

(define (list-composml! buf rows head &optional destination)
  (let ((render (list-own-composml buf))
        (collection (or (list-opt buf 'collection) "c-list")))
    (when (and render collection)
      (desktop-skip! (or destination buf) 'render-blocks)
      (desktop-skip! (or destination buf) 'render-root)
      (let ((per (list-row-height buf)) (first (length head)))
        (list-set-locals! (or destination buf)
          (list 'render-mode "blocks"
                'render-root (let ((root (list-opt buf 'composml-root)))
                               (if root (root buf) (list 'tag "c-buffer")))
                'render-blocks
                (list
                  (list 'tag "c-headerline" 'class "semantic-list-header"
                        ;; the head is text and its faces. A mode that wants
                        ;; its own head -- tabs as tabs, a title as a title --
                        ;; answers 'composml-head with blocks instead.
                        'children (let ((f (list-opt buf 'composml-head)))
                                    (cond (f (f buf head))
                                          ((and (not (list-opt buf 'composml)) (list-grid? buf)) (list-grid-head buf head))
                                          (else (map (lambda (ln) (list 'tag "pre" 'text (car ln))) head)))))
                  (list 'tag collection 'class "semantic-list"
                        'attrs '(("role" "list"))
                        'children
                        (let loop ((rest rows) (i 0) (out '()))
                          (if (null? rest) (reverse out)
                            (let* ((row (car rest))
                                   ;; a mode with no 'key keys a row by the entry
                                   ;; itself; the anchor and the click are text
                                   (key (let ((k (list-key buf row))) (if (string? k) k (value->string k))))
                                   (block (render buf row))
                                   (start (+ first (* i per) 1)))
                              (loop (cdr rest) (+ i 1)
                                (cons
                                  (append
                                    (list 'class (string-append "semantic-item " (or (plist-get block 'class) ""))
                                          'anchor (string-append "list:" (url-encode key))
                                          'click (string-append "list:" key)
                                          'lines (list start (+ start per -1))
                                          'mark "selected"
                                          'attrs (append (list (list "record-id" key) (list "role" "listitem"))
                                                         (or (plist-get block 'attrs) '())))
                                    block)
                                  out)))))))))))))

(define (list-zip-prepared rows prepared)
  (if (null? rows) '()
      (cons (list (car rows) (car prepared))
            (list-zip-prepared (cdr rows) (cdr prepared)))))

(define *list-filter-row-cache* '())

(define (list-filter-row-forget! buf)
  (set! *list-filter-row-cache*
    (alist-delete *list-filter-row-cache* buf)))

;; During a narrowing burst the source is a snapshot. Reuse the previous
;; draw's rows when their layout/marks agree; widening computes missing rows.
;; Same-query redraws (such as fresh transcript hits) recompute their cells.
;;; --- trees: a row under its parent ---------------------------------------
;;; A list says how to find a row's parent with 'parent, (lambda (buf row))
;;; that answers the parent's key or #f. A row whose parent is listed in
;;; the same section follows it, one step deeper, after every filter and
;;; every order. 'nest-cell names the cell of the row's first line that
;;; carries the indent. 'nest-flat? (lambda (buf)) keeps the order as it
;;; is: a row whose parent is listed is indented in its own place.

(define (list-nest-indent depth)
  ;; a step a level, in no-break spaces: a cell drawn as HTML collapses
  ;; plain leading spaces, and every depth past the first looked the same
  (let loop ((n depth) (s "")) (if (<= n 1) (string-append s "└ ") (loop (- n 1) (string-append s "   ")))))

(define (list-row-depths-of buf)
  (let ((e (list-draw--entry buf)))
    (or (if e (nth 4 e) (buffer-local-value 'list-row-depths buf)) '())))

(define (list-row-parents-of buf)
  (let ((e (list-draw--entry buf)))
    (or (if e (nth 5 e) (buffer-local-value 'list-row-parents buf)) '())))

(define (list-row-depth buf row)
  (let ((d (and (list-opt buf 'parent)
                (assoc (list-key buf row) (list-row-depths-of buf)))))
    (if d (cadr d) 0)))

;; a row's children: #f for none, else how many a fold hides (0 when open)
(define (list-row-hidden buf row)
  (let ((p (and (list-opt buf 'parent)
                (assoc (list-key buf row) (list-row-parents-of buf)))))
    (and p (cadr p))))

(define (list-nest-boundary? buf row)
  (or (list-separator? buf row)
      (let ((f (list-opt buf 'section?))) (and f (f buf row) #t))))

;; Fold: a folded row hides every row under it and says how many.
(define (list-fold-toggle! buf key) (fold-key-toggle! buf 'list-folded-rows key))

;; the row TAB folds: the row itself when it has children, else its parent
(define (list-fold-target buf row)
  (cond ((not row) #f)
        ((list-row-hidden buf row) row)
        ((> (list-row-depth buf row) 0)
         (let* ((key ((list-opt buf 'parent) buf row))
                (i (list-index-of buf (list-entries buf) key)))
           (and i (nth i (list-entries buf)))))
        (else #f)))

(define (list-toggle-children! buf)
  (let ((row (list-fold-target buf (list-current buf))))
    (if (not row)
        (message "No rows under this one")
        (let ((key (list-key buf row)))
          (list-fold-toggle! buf key)
          (list-redraw! buf)
          (let ((i (list-index-of buf (list-entries buf) key)))
            (when i (list-goto-index! buf i)))))))

(define (list-toggle-all-children! buf)
  (let* ((parents (or (buffer-local-value 'list-row-parents buf) '()))
         (row (list-fold-target buf (list-current buf)))
         (key (and row (list-key buf row))))
    (fold-keys-set! buf 'list-folded-rows
      (if (pair? (fold-keys buf 'list-folded-rows)) '() (map car parents)))
    (list-redraw! buf)
    (let ((i (and key (list-index-of buf (list-entries buf) key))))
      (when i (list-goto-index! buf i)))))

(define-command "list-toggle-children" "Fold or unfold the rows under this row, or under its parent"
  (lambda () (list-toggle-children! (current-buffer)))
  'modes '(todo-mode))

(define-command "list-toggle-all-children" "Fold every row that has rows under it, or unfold them all"
  (lambda () (list-toggle-all-children! (current-buffer)))
  'modes '(todo-mode))

;; the filter cache keys a row with its depth: a parent the filter drops
;; lifts its child, and the child's cells change with it
(define (list-prep-key buf row)
  (if (list-opt buf 'parent) (list row (list-row-depth buf row) (list-row-hidden buf row)) row))

;; one section: (ROWS DEPTHS), DEPTHS as (KEY DEPTH) for the rows deeper than 0
(define (list-nest-run buf rows parent-of flat? folded)
  ;; member is native and a lambda per pair is not: the keys and the parent
  ;; keys are lists once, and only a row some row names as parent scans for
  ;; its children. A search per row over every pair cost 250 ms at 150 rows.
  (let* ((pairs (map (lambda (r) (list r (list-key buf r) (parent-of buf r))) rows))
         (keys (map cadr pairs))
         (parent-keys (filter (lambda (p) p) (map (lambda (pr) (nth 2 pr)) pairs)))
         (listed? (lambda (p) (and p (member p keys) #t)))
         (kids (lambda (pr)
                 (if (member (cadr pr) parent-keys)
                     (filter (lambda (c) (equal? (nth 2 c) (cadr pr))) pairs)
                     '())))
         (folded? (lambda (pr) (and (member (cadr pr) folded) #t))))
    (cond ((not (find (lambda (pr) (listed? (nth 2 pr))) pairs)) (list rows '() '()))
          (flat?
           (let ((parents (filter (lambda (pr) (pair? (kids pr))) pairs)))
             (list (map car (remove (lambda (pr) (and (listed? (nth 2 pr))
                                                      (member (nth 2 pr) folded)))
                                    pairs))
                   (map (lambda (pr) (list (cadr pr) 1))
                        (filter (lambda (pr) (listed? (nth 2 pr))) pairs))
                   (map (lambda (pr) (list (cadr pr) (if (folded? pr) (length (kids pr)) 0)))
                        parents))))
          (else
           (let ((out '()) (depths '()) (parents '()) (seen '()))
             ;; a folded row's children are seen, never drawn: the count is
             ;; what the row says it holds
             (define (hide pr)
               (if (member (cadr pr) seen) 0
                   (begin (set! seen (cons (cadr pr) seen))
                          (+ 1 (apply + (map hide (kids pr)))))))
             (define (walk pr depth)
               (unless (member (cadr pr) seen)
                 (set! seen (cons (cadr pr) seen))
                 (set! out (cons (car pr) out))
                 (when (> depth 0) (set! depths (cons (list (cadr pr) depth) depths)))
                 (let ((cs (kids pr)))
                   (when (pair? cs)
                     (if (folded? pr)
                         (set! parents (cons (list (cadr pr) (apply + (map hide cs))) parents))
                         (begin (set! parents (cons (list (cadr pr) 0) parents))
                                (for-each (lambda (c) (walk c (+ depth 1))) cs)))))))
             (for-each (lambda (pr) (unless (listed? (nth 2 pr)) (walk pr 0))) pairs)
             ;; a cycle leaves rows no root reaches: they keep their place
             (for-each (lambda (pr) (walk pr 0)) pairs)
             (list (reverse out) depths parents))))))

;; the rows in tree order and their depths, section by section
(define (list-nest buf rows)
  (let ((parent-of (list-opt buf 'parent)))
    (if (not parent-of)
        (list rows '() '())
        (let ((flat? (let ((f (list-opt buf 'nest-flat?))) (and f (f buf))))
              (folded (fold-keys buf 'list-folded-rows))
              (out '()) (depths '()) (parents '()) (run '()))
          (define (flush!)
            (let ((n (list-nest-run buf (reverse run) parent-of flat? folded)))
              (set! out (append (reverse (car n)) out))
              (set! depths (append (cadr n) depths))
              (set! parents (append (caddr n) parents))
              (set! run '())))
          (for-each (lambda (r)
                      (if (list-nest-boundary? buf r)
                          (begin (flush!) (set! out (cons r out)))
                          (set! run (cons r run))))
                    rows)
          (flush!)
          (list (reverse out) depths parents)))))

;; the indent on the cell 'nest-cell names, in the row's first line
;; the text the nest cell starts with: the indent, then what a fold hides
(define (list-tree rows key-of parent-of &optional folded)
  "ROWS as a tree, the way a tree list draws them: ((ROW DEPTH HIDDEN) ...),
each row just before its children. KEY-OF and PARENT-OF take a row; a row
whose parent is not among ROWS is a root. HIDDEN is #f for a row with no
children, 0 when they show, and how many rows a fold hides when its key is
in FOLDED, whose children are then left out. A cycle keeps its rows as roots."
  (let* ((folded (or folded '()))
         (pairs (map (lambda (r) (list r (key-of r) (parent-of r))) rows))
         (keys (map cadr pairs))
         (parent-keys (filter (lambda (p) p) (map caddr pairs)))
         (listed? (lambda (p) (and p (member p keys) #t)))
         (kids (lambda (pr)
                 (if (member (cadr pr) parent-keys)
                     (filter (lambda (c) (equal? (caddr c) (cadr pr))) pairs)
                     '())))
         (out '()) (seen '()))
    (define (hide pr)
      (if (member (cadr pr) seen) 0
          (begin (set! seen (cons (cadr pr) seen))
                 (+ 1 (apply + (map hide (kids pr)))))))
    (define (walk pr depth)
      (unless (member (cadr pr) seen)
        (set! seen (cons (cadr pr) seen))
        (let* ((cs (kids pr))
               (fold? (and (pair? cs) (member (cadr pr) folded) #t)))
          (cond ((null? cs) (set! out (cons (list (car pr) depth #f) out)))
                (fold? (set! out (cons (list (car pr) depth (apply + (map hide cs))) out)))
                (else (set! out (cons (list (car pr) depth 0) out))
                      (for-each (lambda (c) (walk c (+ depth 1))) cs))))))
    (for-each (lambda (pr) (unless (listed? (caddr pr)) (walk pr 0))) pairs)
    (for-each (lambda (pr) (walk pr 0)) pairs)
    (reverse out)))

(public! 'list-tree "(list-tree ROWS KEY-OF PARENT-OF [FOLDED]) — ROWS in tree order as ((ROW DEPTH HIDDEN) ...); HIDDEN is #f without children, 0 open, else how many a fold in FOLDED hides" 'ui)
(catalog-meta! 'function "list-tree" 'effects '(pure))

(defcomponent 'ui/list-view
  "A flat or tree list inside any page, with built-in up/down/n/p and RET navigation via list-view-map. ROWS are plists: KEY, PARENT (optional), CELLS ((TEXT [FACE]) or text), CLICK, LINES, ANCHOR-NAME, and CLASS. Optional COLUMNS sets grid-template-columns, HEADER draws column titles, SELECTED highlights a row by KEY or index, NEST sets the indent column (0), and FOLDED lists folded keys."
  '((rows list required) (columns string optional) (header list optional) (selected any optional) (nest integer optional) (folded list optional) (class string optional))
  '(columns "minmax(0,7ch) minmax(min(20ch,40%),1fr)" nest 1
    rows ((key "a" cells (("doing" "") ("Design" "")))
          (key "b" parent "a" cells (("done" "") ("Wireframes" "")))
          (key "c" cells (("todo" "") ("Build" "")))))
  (lambda (p)
    (let* ((tree (list-tree (component--get p 'rows '())
                            (lambda (r) (plist-get r 'key))
                            (lambda (r) (plist-get r 'parent))
                            (component--get p 'folded '())))
           (nest (component--get p 'nest 0))
           (columns (component--get p 'columns #f))
           (header (component--get p 'header #f))
           (selected (component--get p 'selected #f))
           (nav-rows (filter pair?
                       (map (lambda (cell)
                              (let* ((r (car cell)) (ls (plist-get r 'lines)))
                                (and (pair? ls) (list (car ls) (plist-get r 'click) (plist-get r 'key)))))
                            tree)))
           (nav-data (and (pair? nav-rows) (list 'list-view nav-rows)))
           (head-row (and (pair? header)
                          (list (list 'tag "c-grid-row"
                                      'class "lg-row lg-head c-list-view-head"
                                      'attrs (if columns (list (list "style" (string-append "grid-template-columns:" columns))) '())
                                      'children (map (lambda (h)
                                                       (let ((text (if (pair? h) (car h) h))
                                                             (cls (if (and (pair? h) (pair? (cdr h))) (cadr h) "")))
                                                         (list 'tag "c-label"
                                                               'class (if (equal? cls "") "lg-cell c-dim" (string-append "lg-cell c-dim " cls))
                                                               'text (or text ""))))
                                                     header)))))
           (row-blocks
             (let loop ((cells tree) (idx 0) (out '()))
               (if (null? cells)
                   (reverse out)
                   (let* ((cell (car cells))
                          (r (car cell)) (depth (cadr cell)) (hidden (caddr cell))
                          (sel? (and (not (eq? selected #f))
                                     (or (equal? selected (plist-get r 'key))
                                         (equal? selected idx))))
                          (rcls (plist-get r 'class))
                          (prefix (string-append (if (> depth 0) (list-nest-indent depth) "")
                                                 (if (and hidden (> hidden 0)) (string-append "▸ +" (number->string hidden) " ") ""))))
                     (loop (cdr cells) (+ idx 1)
                           (cons
                             (if (plist-get r 'title)
                                 (let* ((item (component 'ui/list-item
                                                (append r (list 'class (string-append (or rcls "") (if sel? " selected" ""))))))
                                        (base (if (and (plist-get r 'lines) nav-data)
                                                  (append item (list 'anchor-keymap "list-view-map" 'anchor-data nav-data))
                                                  item)))
                                   base)
                                 (append
                                   (list 'tag "c-item"
                                         'class (string-append "lg-row c-list-view-row"
                                                               (if sel? " selected" "")
                                                               (if rcls (string-append " " rcls) ""))
                                         'attrs (append (list (list "role" "treeitem") (list "depth" (number->string depth)))
                                                        (if sel? '(("aria-selected" "true")) '())
                                                        (if columns (list (list "style" (string-append "grid-template-columns:" columns))) '()))
                                         'children
                                         (let cloop ((cs (or (plist-get r 'cells) '())) (i 0) (cout '()))
                                           (if (null? cs) (reverse cout)
                                               (let* ((c (car cs))
                                                      (text (if (pair? c) (car c) c))
                                                      (face (if (and (pair? c) (pair? (cdr c))) (cadr c) "")))
                                                 (cloop (cdr cs) (+ i 1)
                                                        (cons (list 'tag "c-grid-cell"
                                                                    'class (if (equal? face "") "lg-cell" (string-append "lg-cell f-" face))
                                                                    'text (if (= i nest) (string-append prefix (or text "")) (or text "")))
                                                              cout))))))
                                   (if (plist-get r 'click) (list 'click (plist-get r 'click)) '())
                                   (if (plist-get r 'lines) (list 'lines (plist-get r 'lines)) '())
                                   (if (plist-get r 'anchor-name) (list 'anchor-name (plist-get r 'anchor-name)) '())
                                   (if (and (plist-get r 'lines) nav-data)
                                       (list 'anchor-keymap "list-view-map" 'anchor-data nav-data)
                                       '())))
                             out)))))))
      (append
        (list 'tag "c-list"
              'class (string-append "c-list-view semantic-list " (component--get p 'class ""))
              'attrs '(("role" "tree"))
              'children (append (or head-row '()) row-blocks))
        (if nav-data (list 'anchor-keymap "list-view-map" 'anchor-data nav-data) '())))))

(define (list-view--here)
  (let* ((buf (current-buffer))
         (a (and (boundp 'anchor-at) (anchor-at buf (buffer-point buf))))
         (d (and a (anchor-data a))))
    (or (and (pair? d) (plist-get d 'list-view)) '())))

(define (list-view--step! delta)
  (let* ((buf (current-buffer))
         (rows (list-view--here))
         (cur-line (car (buffer-line-at-point buf))))
    (if (null? rows)
        (if (> delta 0) (next-line!) (previous-line!))
        (let* ((n (length rows))
               (i (let loop ((rs rows) (k 0))
                    (cond ((null? rs) 0)
                          ((= (car (car rs)) cur-line) k)
                          (else (loop (cdr rs) (+ k 1))))))
               (target (max 0 (min (- n 1) (+ i delta))))
               (line (car (nth target rows))))
          (buffer-goto-line! buf line)
          (when (and (boundp 'anchor-sync!) (minor-mode-on? buf "anchor-mode"))
            (anchor-sync! buf))))))

(define (list-view--open!)
  (let* ((buf (current-buffer))
         (rows (list-view--here))
         (cur-line (car (buffer-line-at-point buf)))
         (hit (find (lambda (r) (= (car r) cur-line)) rows))
         (click (and hit (cadr hit))))
    (if (string? click)
        (or (run-hook-with-args-until-success 'block-click buf click)
            (and (command-fn click) (begin (run-command click) #t)))
        (message "Nothing to open on this row"))))

(domain! 'ui)
(effects! '(write))
(define-keymap! "list-view-map")
(define-command "list-view-next" "Move to the next row of the ui/list-view at point" (lambda () (list-view--step! 1)))
(define-command "list-view-prev" "Move to the previous row of the ui/list-view at point" (lambda () (list-view--step! -1)))
(define-command "list-view-open" "Open or activate the row at point in the ui/list-view" (lambda () (list-view--open!)))
(for-each (lambda (p) (define-key "list-view-map" (car p) (cadr p)))
  '(("<down>" "list-view-next") ("C-n" "list-view-next") ("n" "list-view-next")
    ("<up>" "list-view-prev") ("C-p" "list-view-prev") ("p" "list-view-prev")
    ("RET" "list-view-open")))

(define-style! 'list-view "
.c-list-view { display: flex; flex-direction: column; }
.c-list-view > .lg-row { padding: 3px 7px; cursor: pointer; }
.c-list-view > .lg-row.selected { background: var(--hl-line-bg); }
.c-list-view > .lg-row > .lg-cell { white-space: pre; }
.c-list-view > .c-list-view-head { cursor: default; border-bottom: 1px solid var(--border-bg); font-weight: 600; }
")

(define (list-nest-prefix buf row)
  (let ((depth (list-row-depth buf row))
        (hidden (list-row-hidden buf row)))
    (string-append (if (> depth 0) (list-nest-indent depth) "")
                   (if (and hidden (> hidden 0)) (string-append "▸ +" (number->string hidden) " ") ""))))

(define (list-nest-cells buf row cells)
  ;; 'nest-cell is an index, or (buf) -> index for a mode whose columns move
  (let* ((i (let ((n (list-opt buf 'nest-cell))) (if (procedure? n) (n buf) n)))
         (pre (if i (list-nest-prefix buf row) "")))
    (if (or (not i) (equal? pre "") (null? cells) (not (pair? (car cells))) (>= i (length (car cells))))
        cells
        (let* ((indent (lambda (c) (cond ((string? c) (string-append pre c))
                                         ((and (pair? c) (string? (car c))) (cons (string-append pre (car c)) (cdr c)))
                                         (else c)))))
          (cons (let loop ((cs (car cells)) (n 0))
                  (cond ((null? cs) '())
                        ((= n i) (cons (indent (car cs)) (cdr cs)))
                        (else (cons (car cs) (loop (cdr cs) (+ n 1))))))
                (cdr cells))))))

(define (list-prepare-rows! buf rows ctx fetch)
  (let* ((cache? (list-opt buf 'incremental-filter))
         (previous (and cache? (assoc buf *list-filter-row-cache*)))
         (q (list-query buf))
         (reuse? (and previous
                      (or (equal? fetch 'view)
                          (and (not fetch) (not (equal? q ""))
                               (not (equal? q (cadr previous)))))
                      (equal? ctx (caddr previous))))
         (old (if reuse? (nth 3 previous) '()))
         (template (list-text-template buf))
         (pretty? (and template (list-pretty? buf)))
         (ks (let ((cl (list-ctx-column-lines ctx))) (and (pair? cl) (car cl))))
         (prepared
           (map (lambda (row)
                  (let ((hit (assoc (list-prep-key buf row) old)))
                    (if (and hit (not template)) (cadr hit)
                        (if template
                            (let* ((spec (template buf row))
                                   (formatted (list-format-template spec pretty?))
                                   (mark (if (list-ctx-marks? ctx) (list-mark-of buf row ctx) "")))
                              (list '() (list (list (string-append mark (car formatted)) '()))
                                    #f (cadr formatted)
                                    #t))
                        ;; one layout per row, kept: the lines and the
                        ;; composml field ranges are two readings of it
                        (let* ((cells (list-row-cells buf row ctx))
                               (laid (and ks (list-lay-out (car cells) ks #t))))
                          (list cells (list-row-lines buf row ctx cells laid) laid))))))
                rows)))
    (when cache?
      (set! *list-filter-row-cache*
        (take
          (cons (list buf q ctx (list-zip-prepared (map (lambda (r) (list-prep-key buf r)) rows) prepared))
                (alist-delete *list-filter-row-cache* buf))
          32)))
    prepared))

(define (list-render! buf fetch)
  ;; a hidden list is not drawn: the render waits for a window, and keeps
  ;; the strongest fetch asked for meanwhile (#t, then 'cached, then #f)
  (let ((was (buffer-local-value 'list-render-fetch buf)))
    (when (buffer-exists? buf)
      (desktop-skip! buf 'list-render-fetch)
      (buffer-set-local! buf 'list-render-fetch
        (cond ((or (eq? was #t) (eq? fetch #t)) #t)
              ((or was fetch) 'cached)
              (else #f))))
    (buffer-when-shown! buf 'list
      (lambda ()
        (let ((f (buffer-local-value 'list-render-fetch buf)))
          (buffer-set-local! buf 'list-render-fetch #f)
          (list-render--now! buf f)))
      (equal? (mb-list-target) buf))))

(define (list-render--now! buf fetch)
  ;; a mode that keeps answers for one draw forgets them here
  (let ((f (list-opt buf 'before-draw))) (when f (f buf)))
  (let* ((before (list-current buf))
         (key (and before (list-key buf before))))
    (with-buffer-display-update buf
      (lambda () (with-list-draw-memo buf (lambda () (list-render-content! buf fetch)))))
    ;; Source changes and filtering can move the highlight without an arrow.
    ;; Preview the settled selection, using the same callback as row motion.
    (when (and (buffer-exists? buf)
               (or (equal? (window-buffer (active-window)) buf)
                   (equal? (mb-list-target) buf))
               (let ((after (list-current buf)))
                 (and after (not (equal? key (list-key buf after))))))
      (list-preview! buf))))

;; A list that moves its rows on its own flickers: a most-recently-used
;; list re-sorted on every background refresh, and the row under the
;; reader jumped. A background draw keeps the order the last draw showed;
;; only a key pressed in the list itself (g, the sort and section keys,
;; an open) sorts it again. A long list pays too much to match its rows,
;; and a long list is a name-sorted one that does not reorder anyway.
(define list-keep-order-limit 400)

(define (list-keep-order? buf prev rows)
  (and (pair? prev)
       (pair? rows)
       (not (equal? prev rows))
       (<= (length rows) list-keep-order-limit)
       (not (and (not (equal? (this-command) ""))
                 (equal? (current-buffer) buf)))))

;; ROWS in the order of OLD: inside each section the rows OLD showed keep
;; OLD's order in the slots they hold in ROWS, and a new row keeps its
;; sorted slot. A row that moved to another section goes with it.
(define (list-stable-order buf old rows)
  (let* ((ktext (lambda (e) (let ((k (list-key buf e))) (if (string? k) k (value->string k)))))
         (sec-fn (list-opt buf 'section?))
         (sep? (lambda (e) (or (list-separator? buf e) (and sec-fn (sec-fn buf e)))))
         (keyed (lambda (es)
                  (let loop ((es es) (i 0) (acc '()))
                    (cond ((null? es) (sort acc))
                          ((sep? (car es)) (loop (cdr es) (+ i 1) acc))
                          (else (loop (cdr es) (+ i 1) (cons (list (ktext (car es)) i) acc)))))))
         ;; (NEW-POS OLD-POS) of every row both draws hold, by new place
         (hits (let walk ((a (keyed old)) (b (keyed rows)) (acc '()))
                 (if (and (pair? a) (pair? b))
                     (let ((x (car a)) (y (car b)))
                       (cond ((string<? (car x) (car y)) (walk (cdr a) b acc))
                             ((string<? (car y) (car x)) (walk a (cdr b) acc))
                             (else (walk (cdr a) (cdr b) (cons (list (cadr y) (cadr x)) acc)))))
                     (sort acc)))))
    ;; tag each row with its old place, or #f for a new row
    (let tag ((es rows) (j 0) (hs hits) (acc '()))
      (if (pair? es)
          (if (and (pair? hs) (= (car (car hs)) j))
              (tag (cdr es) (+ j 1) (cdr hs) (cons (cons (cadr (car hs)) (car es)) acc))
              (tag (cdr es) (+ j 1) hs (cons (cons #f (car es)) acc)))
          (let section ((ts (reverse acc)) (out '()))
            (cond ((null? ts) (reverse out))
                  ((sep? (cdr (car ts))) (section (cdr ts) (cons (cdr (car ts)) out)))
                  (else
                   (let grab ((xs ts) (seg '()))
                     (if (or (null? xs) (sep? (cdr (car xs))))
                         (let* ((seg (reverse seg))
                                (known (map cadr (sort (map (lambda (p) (list (car p) (cdr p)))
                                                            (filter car seg))))))
                           (let fill ((s seg) (kn known) (out out))
                             (cond ((null? s) (section xs out))
                                   ((car (car s)) (fill (cdr s) (cdr kn) (cons (car kn) out)))
                                   (else (fill (cdr s) kn (cons (cdr (car s)) out))))))
                         (grab (cdr xs) (cons (car xs) seg)))))))))))

(define (list-render-content! buf fetch)
  (when (buffer-exists? buf)
    ;; the layout cache needs no reset here: it names the width it was
    ;; laid out for, and a new width misses it
    ;; a rewrite dumps point to 0 — keep the reader's place. The place is
    ;; the ROW the reader is on, not the byte and not the number: a
    ;; reflowed table moves every byte, and a most-recently-used list
    ;; reorders the rows under the cursor.
    (let* ((here (list-current buf))
           (selected-key (or (and here (list-key buf here))
                             (buffer-local-value 'list-selection-key buf)))
           (was (list-index buf))
           ;; each window's own row, before the rows move under it
           (places (list-window-places buf))
           ;; a 'follow-head list: the row on top before this draw, which a
           ;; reader who stays there follows to the new top
           (top-key (let ((es (list-entries buf)))
                      (and (list-opt buf 'follow-head) (pair? es) (list-key buf (car es)))))
           (following? (and (list-opt buf 'follow-head) (or (not was) (= was 0))))
           (prev (list-entries buf))
           (filtered (list-render-rows! buf fetch))
           (order (list-opt buf 'order-filtered))
           (ordered (if order (order buf filtered) filtered))
           ;; a list never moves its rows under the reader: only a key
           ;; pressed in the list itself sorts it again
           (ordered (if (list-keep-order? buf prev ordered)
                        (list-stable-order buf prev ordered)
                        ordered))
           ;; a tree list puts each child under its parent, after the order
           (nested (list-nest buf ordered))
           (rows (car nested))
           (cur? (equal? (current-buffer) buf))
           ;; the buffer's own point: a refresh runs while another buffer
           ;; is current (a hook, a prompt), and that list keeps its place
           (p (buffer-point buf)))
      ;; The rewrite is a programmatic write: buffer-replace-range! bypasses
      ;; read-only on its own. The flag stays where it is. A flip off and
      ;; on reached the browser as two patches when a hook redrew the list
      ;; outside a command, and for the patch between them the read-only
      ;; buffer was editable: the client took the caret, lost its text
      ;; node on the second patch, and reported end-of-buffer as point.
      ;; a paged list draws the first page of its rows; the entries keep
      ;; every row, so the counts and the filters see them all
      ;; a paged list draws as many pages as reach the selected row and
      ;; each window's row: a regroup or a sort can move them past the
      ;; first page, and a row not drawn is a row point cannot stay on
      (list-page-cover! buf rows (cons selected-key (map cadr places)))
      (let* ((shown (list-page-rows buf rows)))
        ;; entries first: the header states the row count. The columns
        ;; lay out against the rows this draw writes: the cache clears
        ;; HERE, not before the fetch. Reading point asks the header how
        ;; many lines it has, and that laid the columns out while the
        ;; rows they must fit were still the last draw's. Every later
        ;; call in this draw reads the cache, so the mode's columns fn
        ;; still runs once. One change for the two, and none when the
        ;; rows this draw found are the rows the last one drew.
        (list-columns-forget! buf)
        (list-set-locals! buf
          (append (list 'list-entries rows
                        'list-shown-count (length shown))
                  (if (list-opt buf 'parent)
                      (list 'list-row-depths (cadr nested) 'list-row-parents (caddr nested))
                      '())))
        (when (list-opt buf 'parent) (list-draw--rows! buf (cadr nested) (caddr nested)))
        (let* (;; the header once: its lines and their count are one answer
               (head (list-head-lines buf))
               (stamp-fn (list-opt buf 'stamp))
               ;; the width and the stamp ride the write's own change: the
               ;; rows are now the rows this render shows, and the stamp
               ;; says so
               (extra (append
                        (if (list-table? buf)
                            (list 'list-width (list-view-width buf))
                            '())
                        (if stamp-fn (list 'list-stamp (stamp-fn buf)) '())))
               ;; Cells and laid-out lines belong to this draw. The semantic
               ;; projection reuses them instead of calling the row again.
               (ctx (list-row-ctx buf))
               (prepared (list-prepare-rows! buf shown ctx fetch))
               (base (list-write! buf (list-view-lines buf shown head prepared)
                                  (length head) (length shown)
                                  (list-row-height buf) extra
                                  (and prepared (map (lambda (p) (length (cadr p))) prepared)))))
          ;; the tag's old ranges go with this set: one change, not a
          ;; clear and then a set
          (overlay-set! buf 'list (append base (list-row-overlays buf shown)))
          ;; the bare view is the text and its faces, nothing drawn over it
          (unless (list-bare? buf)
            (list-composml! buf shown head)
            (list-composml-text! buf shown prepared))
          (list-anchors! buf shown)
          ;; the keys bar at the window's foot is the list's one keymap
          (desktop-skip! buf 'footer-line-blocks)
          (let ((blocks (list-keys-bar-blocks buf)))
            (unless (equal? blocks (buffer-local-value 'footer-line-blocks buf))
              (buffer-set-local! buf 'footer-line-blocks blocks)))
          ;; and the head's tabs or blocks ride the window's header line
          (let ((ht (list-opt buf 'header-tabs)))
            (if ht
                (let ((spec (ht buf)))
                  (cond ((not spec) (header-tabs! buf '()))
                        ((and (pair? spec) (or (null? (car spec)) (and (pair? (car spec)) (pair? (car (car spec))))))
                         (apply header-tabs! buf spec))
                        (else (header-tabs! buf spec))))
                (begin
                  (desktop-skip! buf 'header-line-blocks)
                  (let ((blocks (let ((f (list-opt buf 'head-blocks))) (and f (f buf)))))
                    (unless (equal? blocks (buffer-local-value 'header-line-blocks buf))
                      (buffer-set-local! buf 'header-line-blocks blocks)
                      (dashboard--sync! buf))))))))
      (let ((i (and selected-key (list-index-of buf rows selected-key)))
            (last (- (list-shown-count buf) 1)))
        ;; Restore the buffer's point without moving every window that
        ;; shows it. list-goto-index! deliberately propagates interactive
        ;; motion to those windows; a background refresh must preserve each
        ;; window's independent place instead.
        (let* ((at (cond ((and following? (pair? rows)) 0)
                         ((and i (pair? rows)) (min i last))
                         ((and was (pair? rows)) (min was last))
                         (else #f)))
               (q (if at
                      (nth at (list-offsets buf))
                      (min p (buffer-size buf)))))
          (unless (equal? (buffer-point buf) q)
            (if cur? (goto-char! q) (buffer-goto! buf q)))))
      (list-snap-point! buf)
      (list-update-selection! buf)
      ;; the windows that show this list, each on its own row again
      (list-restore-window-places! buf places rows)
      (when top-key (list-follow-head! buf places top-key)))))

;; A 'follow-head list is a stream, newest first, like tail -f turned
;; over. A window on the top row, or in the head, stays on top as rows
;; arrive: its point goes to the start, so the panel and the column titles
;; stay in sight. Any other window keeps its row, which the restore above
;; already did.
(define (list-follow-head! buf places top-key)
  (let ((following (filter (lambda (place) (or (not (cadr place)) (equal? (cadr place) top-key)))
                           places))
        (active (active-window)))
    (for-each (lambda (place)
                (unless (equal? (window-point (car place)) 0)
                  (window-set-point! (car place) 0)))
              following)
    ;; the buffer's point is the selected window's: it follows too, unless
    ;; the reader is in this list on a row of their own. Left behind, it
    ;; reaches the other windows on the next redraw.
    (when (or (not (equal? (window-buffer active) buf))
              (pair? (filter (lambda (place) (equal? (car place) active)) following)))
      (unless (equal? (buffer-point buf) 0) (buffer-goto! buf 0)))))

;; `g` and every source change fetch again; a filter keystroke only
;; redraws, and a 'local-filter list then reuses its cached source.
(define (list-mode-copies buf)
  "BUF and the copies other groups keep of it, when BUF is the buffer a list mode names"
  (let ((mode (buffer-local-value 'mode-name buf)))
    (if (and mode (equal? buf (plist-get (or (list-mode-opts mode) '()) 'buffer)))
        (cons buf (filter (lambda (b) (and (not (equal? b buf))
                                           (buffer-exists? b)))
                          (buffer-find (list 'modes (list mode)))))
        (list buf))))

;; a package redraws its list by the name it gave the mode; the copies
;; other groups keep redraw with it
(define (list-refresh! buf)
  (for-each (lambda (b) (list-render! b #t)) (list-mode-copies buf)))
(define (list-redraw! buf) (list-render! buf #f))

;; the `g` every list answers: a cached list fetches its source again,
;; a plain one re-reads its rows; a mode's own `g` shadows this one
(define-command "list-revert" "Fetch this list's rows again and redraw"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (buffer-local-value 'cache-spec buf)
          (cache-refresh! buf)
          (list-refresh! buf))))
  'modes '(list-mode))

;;; --- a list mode: declared once, rebuilt from its locals ------------------------
;; a caller that refreshes right after entering the mode (ibuffer-open!)
;; must not have list-mode-init! draw first: that draw is thrown away
;; unread, and on a table of hundreds of rows it is not cheap to throw away
(define *list-mode-skip-render* #f)

(define (with-list-mode-skip-render thunk)
  (let ((was *list-mode-skip-render*))
    (set! *list-mode-skip-render* #t)
    (let ((r (thunk)))
      (set! *list-mode-skip-render* was)
      r)))

;; Everything a list buffer needs to BE one, applied to an explicit
;; buffer. The mode setup calls it with (current-buffer); opening a list
;; calls it with the buffer it just made, so neither has to select first.
(define (list-mode-init! buf name)
  (let ((opts (list-mode-opts name))
        (widened #f))
    (buffer-set-local! buf 'list-mode name)
    (desktop-skip! buf 'list-layout-cache)
    (buffer-set-local! buf 'list-layout-cache #f)
    ;; What the desktop keeps is answered by desktop-skip! above.
    ;; the stamp names the rows of one render — a restart draws new ones
    (desktop-skip! buf 'list-stamp)
    ;; A list opens WIDE. The typed narrowing answers a question you asked
    ;; THIS time; a local persists, so C-x C-b days later opened on a
    ;; three-row list narrowed by a word you no longer remember typing.
    ;; The mode's own kinds (dired's dotfiles) are a setting, and stay.
    ;; ...but a WAKE is not an open. Clearing the query there would leave
    ;; the buffer holding the rows a narrowing kept with no query to
    ;; explain them, and redrawing them from the source is the fetch a
    ;; preview must not pay.
    (unless (buffer-waking?)
      (set! widened (list-clear-query! buf))
      ;; an open shows the first page; the pages you drew were for the
      ;; question you asked last time
      (buffer-set-local! buf 'list-page-limit #f))
    (desktop-skip! buf 'list-shown-count)
    ;; a list buffer's text IS its view. A buffer keeps the locals of the
    ;; mode before it, so dired on a directory that once held a diff kept
    ;; 'render-mode "blocks" and the window drew no rows at all.
    (buffer-set-local! buf 'render-mode #f)
    (buffer-set-local! buf 'render-text-root #f)
    (buffer-set-local! buf 'render-records #f)
    ;; the keys are the mode's map, under list-mode-map (define-list-mode!);
    ;; a layout profile's own flags are buffer state and bind here
    (list-install-mark-keys! buf)
    ;; every list moves the same way: arrows, C-n/C-p, n/p and PgDn walk rows
    (unless (buffer-local-value 'arrow-keys buf)
      (buffer-set-local! buf 'arrow-keys #t))
    (local-remap*! buf "next-line" "list-next")
    (local-remap*! buf "previous-line" "list-prev")
    (local-remap*! buf "scroll-up-command" "list-page-down")
    (for-each (lambda (r) (local-remap*! buf (car r) (car (cdr r))))
              (or (plist-get opts 'remap) '()))
    (buffer-set-read-only! buf #t)
    ;; A wake must not pay the source fetch: the buffer switcher previews
    ;; dormant buffers by re-running this setup, and a list whose rows come
    ;; from the network (sentry) froze the UI for the round trip — then
    ;; went back to sleep. 'cached renders the rows already in the buffer
    ;; and reaches the source only when there are none; `g` refetches.
    ;; ...unless the clear above just widened the list. The rows in the
    ;; buffer are the ones a narrowing kept, so drawing them back would
    ;; open the list on a query it no longer holds: the filters read
    ;; empty and the rows stay narrow, for good. A dired listing that
    ;; matched one file kept showing that file every time it re-opened.
    (unless *list-mode-skip-render*
      (list-render! buf (if widened #t 'cached)))
    ;; list-render! restores the selected row by key. It moves a new list to
    ;; its first row, but it does not reset an existing list during reload.
    ;; a list that declares an off-lane source refreshes through the
    ;; buffer cache: the wake above drew what it had, and new rows land
    ;; when the fetch answers. 'rows keeps serving the cached entries.
    (let ((cf (plist-get opts 'cache-fetch)))
      (when cf
        (cache-declare! buf cf
          (lambda (b rows)
            (buffer-set-local! b 'list-entries rows)
            (list-render! b 'cached))
          (plist-get opts 'cache-ttl))
        (cache-wake! buf)))))

;;; Views. Every list has three: rendered (the default), bare -- the
;;; text and its faces alone, fast -- and source, the buffer under the
;;; view as ComposML, read-only. C-c C-v cycles them in the window you
;;; are in.
(define *list-views* '("rendered" "bare" "source"))

(defcustom 'list-default-view "rendered"
  "The view a list opens in: \"rendered\" (the formatted table) or \"bare\" (the text table). A list mode may set its own 'default-view; C-c C-v changes one list."
  'group 'list 'type 'string)

(define (list-view-of buf)
  (or (buffer-local-value 'list-view buf) (list-opt buf 'default-view) list-default-view "rendered"))

(define (list-bare? buf) (equal? (list-view-of buf) "bare"))

(define (list-drop-render! buf)
  (for-each (lambda (k) (buffer-set-local! buf k #f))
            '(render-mode render-root render-blocks render-text-root render-records)))

(define (list-source-escape s)
  (fold (lambda (s p) (string-replace s (car p) (cadr p))) s '(("&" "&amp;") ("<" "&lt;") (">" "&gt;"))))

(define (list-source-attrs p)
  (string-append
    (let ((c (plist-get p 'class))) (if c (string-append " class=\"" c "\"") ""))
    (apply string-append
      (map (lambda (a) (string-append " " (car a) "=\"" (list-source-escape (format "~a" (cadr a))) "\""))
           (or (plist-get p 'attrs) '())))))

(define (list-source-text buf)
  "the buffer under the list's view: its text, each row wrapped in the record the rendered view draws"
  (let* ((text (buffer-text buf))
         (root (or (buffer-local-value 'render-text-root buf) (list 'tag "c-list")))
         (records (or (buffer-local-value 'render-records buf) '()))
         (tag (lambda (p) (or (plist-get p 'tag) "c-item"))))
    (if (and (null? records) (buffer-local-value 'render-blocks buf))
        (string-append ";; render blocks\n" (value->string (buffer-local-value 'render-blocks buf)))
        (let loop ((rs records) (at 0) (out (list (string-append "<" (tag root) (list-source-attrs root) ">\n"))))
          (if (null? rs)
              (apply string-append
                (reverse (cons (string-append "</" (tag root) ">\n")
                               (cons (list-source-escape (substring-bytes text at (string-byte-length text))) out))))
              (let* ((r (car rs)) (s (car r)) (e (cadr r)) (p (caddr r)))
                (loop (cdr rs) e
                      (cons (string-append "<" (tag p) (list-source-attrs p) ">"
                                           (list-source-escape (substring-bytes text s e))
                                           "</" (tag p) ">")
                            (cons (list-source-escape (substring-bytes text at s)) out)))))))))

(define (list-source-buffer buf) (string-append "*source: " buf "*"))

(define (list-show-source! buf)
  ;; the rendered records first: the source shows what the rendered view draws
  (buffer-set-local! buf 'list-view "rendered")
  (list-refresh! buf)
  (let ((src (list-source-buffer buf)))
    (buffer-create src)
    (when (and (buffer-group buf) (not (equal? (buffer-group src) (buffer-group buf))))
      (buffer-move-to-group! src (buffer-group buf)))
    (with-current-buffer src (lambda () (set-mode! "composml-mode")))
    (buffer-set-local! src 'list-source-of buf)
    (buffer-set-local! buf 'list-view "source")
    (buffer-set-text! src (list-source-text buf) #t)
    (buffer-set-read-only! src #t)
    (with-current-buffer src (lambda () (local-set-key "C-c C-v" "list-cycle-view")))
    (switch-to-buffer-here! src)
    src))

(define (list-cycle-view! buf)
  (let* ((list-buf (or (buffer-local-value 'list-source-of buf) buf))
         (now (list-view-of list-buf))
         (next (list-cycle now *list-views* 1)))
    (cond ((equal? next "source") (list-show-source! list-buf))
          (else
           (buffer-set-local! list-buf 'list-view next)
           (when (equal? next "bare") (list-drop-render! list-buf))
           (list-refresh! list-buf)
           (unless (equal? buf list-buf) (switch-to-buffer-here! list-buf))))
    (message (string-append "List view: " next))
    next))

(define-command "list-cycle-view" "Cycle this list's view: rendered, bare text, and the source under it"
  (lambda () (list-cycle-view! (current-buffer)))
  'modes '(list-mode))

(define-key "list-mode-map" "C-c C-v" "list-cycle-view")

;; the detail follows the highlight until you turn it off; off, the
;; details leave the screen and moving shows nothing until you turn it on
(define-command "list-toggle-detail" "Turn this list's detail on or off"
  (lambda ()
    (let* ((buf (current-buffer))
           (off (not (list-detail-off? buf))))
      (buffer-set-local! buf 'list-detail-off off)
      (if off
          (let ((id (and (boundp 'app-id) (app-id buf))))
            (when id (app-hide-detail-buffers! id)))
          (list-preview! buf))
      (message (if off "Detail off" "Detail on"))))
  'modes '(list-mode))

(define-key "list-mode-map" "C-c v" "list-toggle-detail")

(public! 'list-detail-off? "(list-detail-off? BUF) — #t when list BUF's detail does not follow the highlight")
(public! 'list-view-of "(list-view-of BUF) — the view list BUF draws: rendered, bare or source")
(public! 'list-bare? "(list-bare? BUF) — #t when list BUF draws its bare text view")

(public! 'list-cycle-view! "(list-cycle-view! BUF) — the next view of list BUF: rendered, bare, source; answers its name")
(public! 'list-source-text "(list-source-text BUF) — the buffer under list BUF's view, as ComposML text")

;;; Tabs. An app has tabs across its top. A list declares
;;;   'tabs ((LABEL PRED) ...)    PRED (buf entry) -> #t keeps the row
;;; and the first tab is where it opens. The list draws the tabs with
;;; their counts, keeps the rows of the tab it is on, drops a section
;;; heading left empty, and <left> and <right> step the tabs.
(define (list-tabs-of buf) (or (list-opt buf 'tabs) '()))

(define (list-tab-current buf)
  (let ((tabs (list-tabs-of buf)))
    (or (assoc (list-tab buf (and (pair? tabs) (car (car tabs)))) tabs)
        (and (pair? tabs) (car tabs)))))

(define (list-tab-keep buf rows)
  (let* ((tab (list-tab-current buf))
         ;; the option once, not once per row: list-opt reads the layout each time
         (sep-fn (list-opt buf 'separator?))
         (sep? (if sep-fn (lambda (e) (sep-fn buf e)) (lambda (e) #f)))
         (kept (filter (lambda (e) (or (sep? e) ((cadr tab) buf e))) rows)))
    ;; a heading with no row under it goes
    (let loop ((es kept) (out '()))
      (cond ((null? es) (reverse out))
            ((and (sep? (car es)) (or (null? (cdr es)) (sep? (cadr es)))) (loop (cdr es) out))
            (else (loop (cdr es) (cons (car es) out)))))))

(define (list-tab-rows buf)
  (let ((rows (let ((sep-fn (list-opt buf 'separator?)) (all (or (buffer-local-value 'list-tab-source buf) '())))
                (if sep-fn (filter (lambda (e) (not (sep-fn buf e))) all) all)))
        (here (car (list-tab-current buf))))
    (map (lambda (tab)
           (list (string-append "list-tab:" (car tab))
                 (string-append (car tab) " "
                                (number->string (length (filter (lambda (e) ((cadr tab) buf e)) rows))))
                 (equal? (car tab) here)))
         (list-tabs-of buf))))



(define (list-tab-go! buf label)
  (list-tab-set! buf label)
  ;; a list that keeps its source redraws from it; another reads its rows
  (list-filter-forget! buf)
  ;; a tab may have columns of its own
  (list-columns-forget! buf)
  (list-render! buf (if (list-opt buf 'local-filter) #f #t))
  (list-goto-first-entry buf)
  label)

(define (list-tab-cycle! buf step)
  (let ((labels (map car (list-tabs-of buf))))
    (when (pair? labels)
      (list-tab-go! buf (list-cycle (car (list-tab-current buf)) labels step)))))

(define-command "list-tab-next" "Show the next tab of this list"
  (lambda () (list-tab-cycle! (current-buffer) 1))
  'modes '(webhooks-detail-mode watchers-mode packages-mode))
(define-command "list-tab-prev" "Show the previous tab of this list"
  (lambda () (list-tab-cycle! (current-buffer) -1))
  'modes '(webhooks-detail-mode watchers-mode packages-mode))

(add-hook! (list 'block-click 'list-tabs)
  (lambda (buf id)
    (and (string? id) (string-prefix? "list-tab:" id) (buffer-exists? buf)
         (let ((label (substring id 9 (string-length id))))
           (and (assoc label (list-tabs-of buf))
                (begin (list-tab-go! buf label) #t))))))

;; A click on a row opens it: the row's own RET, as a key would run it.
;; A click above the rows (the head, the tabs) only keeps the moved point.
(define (list-mouse-open buf)
  (when (and (list-mode-of buf) (list-index buf) (list-current buf))
    (let* ((own (assoc "RET" (or (list-opt buf 'keys) '())))
           (cmd (if own (cadr own) (key-binding "RET"))))
      (when (string? cmd) (call-interactively cmd)))))
(add-hook! 'mouse-click-hook 'list-mouse-open)

;; a list with 'tabs gets its rows kept by the tab and the tab row drawn
;; over its own head blocks
(define (list-mode-with-tabs opts)
  (if (not (pair? (plist-get opts 'tabs)))
      opts
      (let* ((rows (plist-get opts 'rows))
             (existing-keys (or (plist-get opts 'keys) '()))
             (opts (plist-put opts 'rows
                     (lambda (buf)
                       (let ((all (rows buf)))
                         (buffer-set-local! buf 'list-tab-source all)
                         all))))
             (opts (plist-put opts 'header-tabs
                     (lambda (buf)
                       (list (list-tab-rows buf) "list-tab-next" "list-tab-prev" 'class "list-tabs"))))
             (extra (filter (lambda (p) (not (assoc (car p) existing-keys)))
                            '(("<right>" "list-tab-next") ("<left>" "list-tab-prev")))))
        (plist-put opts 'keys (append extra existing-keys)))))

(define (define-list-mode! name opts)
  (set! opts (list-mode-with-tabs opts))
  (set! *list-modes* (alist-put *list-modes* name opts))
  ;; the list says what it is once, here — describe-mode reads it back
  (let ((d (plist-get opts 'doc)))
    (when d (mode-doc! name d)))
  ;; a real mode: a restored list buffer gets its keys and its read-only
  ;; flag back from here, not from whatever command first opened it
  (define-mode name (lambda () (list-mode-init! (current-buffer) name)))
  ;; a list is a place you work, like any buffer
  (mode-parent! name "list-mode")
  ;; the list's keys: its own on its map, every list's under it
  (keymap-parent! (mode-keymap name) "list-mode-map")
  (mode-keys! name (or (plist-get opts 'keys) '()))
  (list-flag-keys! (lambda (k c) (define-key (mode-keymap name) k c))
                   (or (plist-get opts 'flags) '()))
  (list-mode-standard-keys! name)
  name)

;; open (or re-open) a list buffer in its mode
(define (list-mode-group-buffer name)
  "the buffer of list mode NAME that the group you are in keeps: the
mode's own buffer when no other group holds it, else a copy BUF<n>"
  (let* ((base (plist-get (list-mode-opts name) 'buffer))
         (here (and (boundp 'group-here) (group-here)))
         (mine? (lambda (b) (let ((g (buffer-group b))) (or (not g) (not here) (equal? g here))))))
    (cond ((not (buffer-known? base)) base)
          ((mine? base) base)
          ((find (lambda (b) (and (equal? (buffer-local-value 'mode-name b) name)
                                  (equal? (buffer-group b) here)))
                 (buffer-list)))
          (else
           (let loop ((n 2))
             (let ((b (string-append base "<" (number->string n) ">")))
               (if (buffer-known? b) (loop (+ n 1)) b)))))))

;; each group opens its own copy of a listing; a list never pulls the
;; frame into the group another copy lives in
(define (list-mode-show! name)
  (let ((buf (list-mode-group-buffer name)))
    (buffer-create buf)
    (let ((here (and (boundp 'group-here) (group-here))))
      (when (and here (not (buffer-group buf)) (boundp 'buffer-move-to-group!))
        (buffer-move-to-group! buf here)))
    ;; every listing starts as an app, so app-dismiss puts it away and its
    ;; pages join it; a package that claims its own keeps its id
    (when (and (boundp 'app-claim!) (not (app-id buf)))
      (app-claim! buf (string-append "list:" buf) 'list))
    ;; an explicit open asks for current rows; a wake does not. The init
    ;; below redraws cached entries when there are any, so fetch here in
    ;; that case — the one place the user chose to look.
    (let ((cached? (pair? (buffer-local-value 'list-entries buf))))
      ;; enter the mode through set-mode!: it attaches the mode's keymap
      ;; (use-local-map!) and runs the setup above. A bare mode-name
      ;; local leaves the list's keys unreachable (S8).
      (with-current-buffer buf (lambda () (set-mode! name)))
      ;; current rows; the row stays where the reader left it. The point
      ;; belongs to the reader, and the draw restores the row by its key.
      (when cached?
        (list-refresh! buf)))
    ;; a listing is opened to work in: the window it takes is selected
    (pop-to-buffer buf)
    buf))

;;; --- the public API of this file ----------------------------------------------
;;; The catalog scope of each entry is the one it had in editor.scm.

(domain! 'unknown)
(effects! '(unknown))
(category! 'commands)
(public! 'define-list-mode!
  "(define-list-mode! NAME OPTS) — create a selectable text-table mode. Read the app-creator skill before writing one: it owns what a list already does for you and what is yours to declare. Set transient to #f for persistent app buffers (default #t). KEYS. Five are TAKEN -- bound on your map after your own keys, so a mode that declares one silently does not get it: / narrows the rows (list-filter), < and > call the optional regroup and resort callbacks, m calls the optional mark-command or list-toggle-mark, and SPC leads the menu bar; a mode whose keys take m keeps its mark on SPC. / is the search key everywhere in this editor and it is the search key here. Another nine are INHERITED from list-mode-map and yours to shadow: f also filters, \\ pops the filter, ? describes the mode, n/p walk, u/U/* unmark and mark-all, x executes the marks, g reverts (most apps shadow g with their own refetch). Give your own verbs the letters none of these use. Responsive layouts are ordered profiles selected by min-cols, max-cols, or default, first match wins; profiles may override columns, cells, footer, and compact, and the chosen profile is cached per width in the list-layout-cache buffer local. A column width of #f takes the rest of the line, so put the widest text last and budget the fixed widths against the narrow, compact and wide turns. Rows are records, not text: keep the parsed value and let cells render it. Every text list exposes c-list/c-item semantic records. FILTERS. 'filters is a list of (PREFIX FIELD DOC), FIELD (buf entry) -> text: in the / filter a word PREFIXtext keeps the rows whose FIELD has text, and the other words match as before; list-define-filter! adds one to any mode. Optional composml-root and composml-record callbacks supply domain tags without changing text layout. Optional collection tag and composml (buf entry) callback project string-keyed rows as semantic blocks; the shared list styles field roles and owns navigation."
  'ui)

;; A list's filters, for a caller that narrows without the prompt: a
;; command written for you, or fast-code writing one.
(domain! 'interaction)
(effects! '(write display))
(public! 'list-filter-push!
  "(list-filter-push! BUF FILTER) — show only some rows of a list buffer (Dired, ibuffer, any list mode) and hide the rest: only the files of a type, only the names with a word. FILTER is (list \"match\" TEXT), e.g. (list \"match\" \".pdf\"); filters stack"
  'ui)
(public! 'list-filter-pop!
  "(list-filter-pop! BUF) — drop the most recent filter on a list buffer"
  'ui)
(public! 'list-filter-clear!
  "(list-filter-clear! BUF) — drop every filter on a list buffer"
  'ui)
(effects! '(read))
(public! 'list-filters
  "(list-filters BUF) — the filters narrowing a list buffer, newest first"
  'ui)
(public! 'list-mode-filters
  "(list-mode-filters MODE) — the prefix filters a list mode understands, as (PREFIX FIELD DOC)"
  'ui)
(public! 'list-mode-opts
  "(list-mode-opts NAME) — the options list mode NAME was defined with, as a plist; () when NAME is no list mode"
  'ui)
(public! 'list-mode-of
  "(list-mode-of BUF) — the name of the list mode BUF draws with; #f when BUF is no list"
  'ui)

(public! 'list-opt
  "(list-opt BUF KEY) — the option KEY of the list in BUF: the active layout profile's value when it holds KEY, else the list mode's"
  'ui)
(public! 'list-say
  "(list-say BUF KEY) — what list BUF's mode says for KEY, such as its title or meta: the string its KEY option answers for BUF, or \"\""
  'ui)
(public! 'list-entries
  "(list-entries BUF) — the rows list BUF holds now, after its filters; () when none"
  'ui)
(public! 'list-offsets
  "(list-offsets BUF) — the byte offset where each drawn row of list BUF starts; () when none"
  'ui)
(public! 'list-current
  "(list-current BUF) — the row at list BUF's point, or #f when there is none or it cannot be selected"
  'ui)
(effects! '(write))
(public! 'list-define-filter!
  "(list-define-filter! MODE PREFIX FIELD [DOC]) — teach any list mode a filter: in its / filter, a word PREFIXtext keeps the rows whose FIELD (buf entry) -> text has text, e.g. (list-define-filter! \"todo-mode\" \"by:\" (lambda (b e) (plist-get e 'by)) \"filed by\")"
  'ui)
(public! 'list-row-depth
  "(list-row-depth BUF ROW) — how deep ROW sits in a tree list: 0 for a root. A list is a tree when its mode names 'parent (buf row -> parent key); 'nest-cell names the cell that takes the indent, 'nest-flat? (buf) keeps the order"
  'ui)
(public! 'list-row-hidden
  "(list-row-hidden BUF ROW) — #f when ROW has no rows under it, else how many a fold hides (0 when open)"
  'ui)
(public! 'list-nest-prefix "(list-nest-prefix BUF ROW) — the text a tree list puts before ROW's nest cell: its indent and its fold count" 'ui)
(public! 'list-nest-indent "(list-nest-indent DEPTH) — the text a row DEPTH deep starts with" 'ui)
(public! 'list-toggle-children! "(list-toggle-children! BUF) — fold or unfold the rows under the row at point, or under its parent" 'ui)
(public! 'list-toggle-all-children! "(list-toggle-all-children! BUF) — fold every parent row, or unfold them all when one is folded" 'ui)
(public! 'list-marks-set! "(list-marks-set! BUF MARKS) - replace a list's marks, a list of (KEY CHAR); list-mark! and list-unmark-key! change one" 'ui)
(public! 'list-unmark-key! "(list-unmark-key! BUF KEY) - drop the mark on the row whose key is KEY" 'ui)
(effects! '(read))
(public! 'list-marks "(list-marks BUF) - a list's marks, a list of (KEY CHAR)" 'ui)
(public! 'list-source-entries "(list-source-entries BUF) - every entry list BUF holds before its filter and folds, or ()" 'ui)
(public! 'list-facets "(list-facets BUF) - the tabs list BUF offers: its facets option, or the columns that sort its rows into a few groups" 'ui)
(public! 'list-grid? "(list-grid? BUF) - #t when list BUF draws its rows as a grid of cells: one line of columns, no plain, template or field view" 'ui)
(public! 'list-row-cells "(list-row-cells BUF ROW [CTX]) - ROW's cells in list BUF, one list of cells per line of the row" 'ui)
(public! 'list-row-lines "(list-row-lines BUF ROW [CTX]) - ROW's lines in list BUF as drawn, each a (TEXT ...) entry; a section row gives its label line" 'ui)
(effects! '(write))
(catalog-meta! 'function "define-list-mode!" 'domain 'ui 'effects '(write))

(domain! 'unknown)
(effects! '(unknown))

(effects! '(read))
(public! 'list-sorts "(list-sorts BUF) - the sorts list BUF offers: its sorts option, or the 'sort NAME of its columns" 'ui)
(public! 'list-sort-by "(list-sort-by BUF) - the sort list BUF shows now; the first of its sorts until one is chosen" 'ui)
(public! 'list-sort-desc? "(list-sort-desc? BUF) - #t when list BUF sorts descending" 'ui)
(effects! '(write))
(public! 'list-sort-press! "(list-sort-press! BUF) - what > does: the next sort, ascending; a second press at once turns the order round" 'ui)
(effects! '(unknown))
(public! 'list-own-composml "(list-own-composml BUF) - the composml renderer list BUF draws its rows with: its composml option, or the grid row renderer for a grid; #f when neither" 'ui)
(public! 'list-mode-copies "(list-mode-copies BUF) - BUF and the copies other groups keep of it, when BUF is the buffer a list mode names" 'ui)

;; effects stamps for the names declared above without one, so
;; eval-scheme-read takes or refuses them by what they do
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(pure)))
  '(list-format-template))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(read)))
  '(list-source-text list-detail-off? list-view-of list-bare? list-own-composml list-mode-copies))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write)))
  '(list-cycle-view!))

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'ui)
(effects! '(read))
(public! 'line-index-at "(line-index-at BUF) — the 0-based entry index of point, or #f")
(public! 'list-row-ctx "(list-row-ctx ...) — what every row of one draw shares")
(public! 'list-sort "(list-sort BUF [DEFAULT]) — the sort of list BUF")
(public! 'list-tab "(list-tab BUF [DEFAULT]) — the tab of list BUF")
(public! 'list-section-rows "(list-section-rows BUF HEADING-INDEX) -- all markable rows in the section at HEADING-INDEX" 'ui)
(effects! '(write))
(public! 'list-more! "(list-more! BUF) — fetch the next page of list BUF")
(public! 'list-refresh! "(list-refresh! BUF) — redraw every copy of list BUF")
(public! 'list-render! "(list-render! BUF FETCH) — draw list BUF once it is shown; FETCH #t reads the rows again, 'cached reuses them, #f redraws only")
(public! 'list-set-query! "(list-set-query! BUF Q [FETCH]) — set the query of list BUF")
(public! 'list-facet-set! "(list-facet-set! BUF FACET VALUE [NEGATE?]) -- set, negate, or clear a list facet" 'ui)
(public! 'list-sort-set! "(list-sort-set! BUF BY) — set the sort of list BUF")
(public! 'list-sort-step! "(list-sort-step! BUF SORTS STEP [DEFAULT]) — step the sort of list BUF")
(public! 'list-tab-set! "(list-tab-set! BUF TAB) — set the tab of list BUF")
(public! 'list-tab-step! "(list-tab-step! BUF TABS STEP [DEFAULT]) — step the tab of list BUF")
(effects! '(write display))
(public! 'list-mode-show! "(list-mode-show! NAME) — open this group's copy of list NAME")
