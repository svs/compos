;;; editor.scm --- text editing: motion, kill ring, mark, folds, font-lock, and input.
;;;
;;; Core runtime, catalog, keymaps, modes, and workbench live in sibling
;;; bootstrap files (catalog.scm, runtime.scm, keymap.scm, modes.scm,
;;; workbench.scm). This file owns text editing and the final public API
;;; and Elixir primitive catalog stamps.

(namespace! 'core)

;;; --- editing commands ------------------------------------------------------

;; (repeat-count N THUNK): THUNK N times; a negative N runs OPPOSITE -N times
(define (repeat-count n thunk &optional opposite)
  (cond ((and (< n 0) opposite) (repeat-count (- n) opposite))
        (else (let loop ((i 0)) (when (< i n) (thunk) (loop (+ i 1)))))))

(define-command "forward-char" "Move point one character forward" (interactive 'p)
  (lambda (n) (repeat-count n forward-char! backward-char!)))
(define-command "backward-char" "Move point one character backward" (interactive 'p)
  (lambda (n) (repeat-count n backward-char! forward-char!)))
;; An app owns its input, and a read-only HTML page is a reader. Scroll those
;; pages instead of moving an invisible source point. A writable HTML preview
;; takes edits, so its motion keys must move through the source.
(define (preview-buffer? buf)
  (let ((rm (buffer-local-value 'render-mode buf)))
    (or (equal? rm "app")
        (and (equal? rm "html") (buffer-read-only? buf)))))

;; #t when it scrolled, so a command can fall through to the point motion
(define (preview-scroll! lines)
  (and (preview-buffer? (current-buffer))
       (begin (scroll-window! (active-window) lines) #t)))

(define (next-line-n! n)
  (repeat-count n
    (lambda () (or (preview-scroll! 3) (visual-next-line!)))
    (lambda () (or (preview-scroll! -3) (visual-previous-line!)))))

(define-command "next-line" "Move point down one line" (interactive 'p)
  (lambda (n) (next-line-n! n)))
(define-command "previous-line" "Move point up one line" (interactive 'p)
  (lambda (n) (next-line-n! (- n))))
(define-command "beginning-of-line" "Move point to the beginning of the line"
  (lambda () (visual-beginning-of-line!)))
(define-command "end-of-line" "Move point to the end of the line"
  (lambda () (visual-end-of-line!)))
(define-command "beginning-of-buffer" "Move point to the beginning of the buffer"
  (lambda () (or (preview-scroll! -1000000) (beginning-of-buffer!))))
(define-command "end-of-buffer" "Move point to the end of the buffer"
  (lambda () (or (preview-scroll! 1000000) (end-of-buffer!))))
(catalog-meta! 'command "beginning-of-buffer" 'domain 'editing 'effects '(write display))
(catalog-meta! 'command "end-of-buffer" 'domain 'editing 'effects '(write display))

(define (preview--positions text needle)
  (let loop ((from 0) (acc (list)))
    (let ((i (string-index text needle from)))
      (if i
          (loop (+ i 1) (cons i acc))
          (reverse acc)))))

;; The nearest position strictly on DIR's side of FROM. DIR is 1 for a key
;; that moves down, -1 for a key that moves up.
(define (preview--toward positions from dir)
  (let ((side (filter (lambda (p) (if (> dir 0) (> p from) (< p from)))
                      positions)))
    (cond ((null? side) #f)
          ((> dir 0) (car side))
          (else (car (reverse side))))))

;; The position nearest FROM, on either side.
(define (preview--nearest positions from)
  (let loop ((ps positions) (best #f))
    (cond ((null? ps) best)
          ((or (not best) (< (abs (- (car ps) from)) (abs (- best from))))
           (loop (cdr ps) (car ps)))
          (else (loop (cdr ps) best)))))

(define (preview--nth lst n)
  (cond ((null? lst) #f)
        ((<= n 0) (car lst))
        (else (preview--nth (cdr lst) (- n 1)))))

;; One rendered fragment names many source positions. A two-character code
;; span such as `-b` sits in the file ten times, so the first hit is almost
;; never the one the reader points at: the cursor jumps to the top of the
;; file, and the next key matches the same first hit again. The cursor then
;; stops moving.
;;
;; So the client also counts, on the page, how many times the fragment
;; comes before the one it means (NTH), and names the direction the key
;; moves (DIR: 1 down, -1 up, 0 for a click). Take the NTH source hit.
;; Rendered text and source text differ, so that count can miss; when it
;; misses, or when DIR says the cursor must move and the NTH hit does not
;; move it, take the nearest hit on DIR's side. A down key then always
;; moves down.
;;
;; string-index rejects an empty pattern, so an empty needle answers #f.
(define (preview--hit text before after nth dir from)
  (let ((needle (string-append before after)))
    (if (equal? needle "")
        #f
        (let* ((starts (preview--positions text needle))
               (b (string-byte-length before))
               (hits (map (lambda (i) (+ i b)) starts))
               (want (preview--nth hits nth))
               (ok (and want (or (= dir 0) (if (> dir 0) (> want from) (< want from))))))
          (cond (ok want)
                ((= dir 0) (preview--nearest hits from))
                (else (or (preview--toward hits from dir)
                          (preview--nearest hits from))))))))

;; A click or a visual-line key in a rendered markdown page. The client
;; sends the text node split at the caret, plus the word run around the
;; caret. Rendered text and source differ (markup is stripped, punctuation
;; is smartened), so try the exact node first and the plain word run
;; second; NTH counts the node, WN counts the word run.
(define (preview-goto! win before after wb wa nth wn dir)
  (mouse-select-window! win)
  (set-mark! #f)
  (let* ((text (buffer-text (current-buffer)))
         (from (point))
         (hit (or (preview--hit text before after nth dir from)
                  (preview--hit text wb wa wn dir from))))
    (when hit (goto-char! hit))))
(public! 'preview-goto!
  "(preview-goto! WIN BEFORE AFTER WB WA NTH WN DIR) — put point where a preview click or visual-line key landed"
  'interaction)

(define (preview-select! win before after wb wa nth wn dir)
  (let ((anchor (or (mark) (point))))
    (preview-goto! win before after wb wa nth wn dir)
    (set-mark! anchor)))
(public! 'preview-select!
  "(preview-select! WIN BEFORE AFTER WB WA NTH WN DIR) — extend the region to a rendered position"
  'interaction)

(define-command "newline" "Insert a newline at point" (interactive 'p)
  (lambda (n) (repeat-count n (lambda () (insert! "\n")))))

;; insert-char reads a code point: hex as Emacs reads it (3bb, #x3bb,
;; U+03BB), or decimal with #d; a single typed character inserts itself
(define (insert-char--parse s)
  (let* ((raw (string-trim s))
         (low (string-downcase raw))
         (strip (lambda (pre) (and (>= (string-length low) (string-length pre))
                                   (equal? (substring low 0 (string-length pre)) pre)
                                   (substring low (string-length pre) (string-length low)))))
         (hex (lambda (h)
                (and h (> (string-length h) 0)
                     (let loop ((i 0) (n 0))
                       (if (= i (string-length h))
                           n
                           (let ((d (string-search (substring h i (+ i 1)) "0123456789abcdef")))
                             (and d (loop (+ i 1) (+ (* n 16) d)))))))))
         (dec (strip "#d")))
    (cond ((= (string-length raw) 0) #f)
          (dec (string->number dec))
          ((strip "#x") (hex (strip "#x")))
          ((strip "u+") (hex (strip "u+")))
          ((hex low) (hex low))
          ((= (string-length raw) 1) (char->integer (string-ref raw 0)))
          (else #f))))

(define-command "insert-char" "Insert a character by its code point, typed in hex (3bb, U+03BB) or #d955; a prefix N inserts it N times"
  (interactive "sInsert character (hex code point): " 'p)
  (lambda (code n)
    (let ((cp (if (number? code) code (insert-char--parse (or code "")))))
      (if (and cp (> cp 0) (< cp 1114112))
          (repeat-count n (lambda () (insert! (list->string (list (integer->char cp))))))
          (message (string-append "Not a code point: " (if (string? code) code "?")))))))

;; quoted-insert: the next key inserts its character, a control key
;; included (C-q C-j a newline, C-q TAB a tab), instead of its binding
(define (quoted-insert--char key)
  (cond ((equal? key "TAB") 9) ((equal? key "RET") 13) ((equal? key "SPC") 32)
        ((equal? key "ESC") 27) ((equal? key "DEL") 127)
        ((= (string-length key) 1) (char->integer (string-ref key 0)))
        ((and (= (string-length key) 3) (equal? (substring key 0 2) "C-"))
         (let ((c (char->integer (string-ref (string-downcase key) 2))))
           (cond ((and (>= c 97) (<= c 122)) (- c 96))
                 ((= c 64) 0) ((= c 91) 27) ((= c 92) 28) ((= c 93) 29)
                 (else #f))))
        (else #f)))

(define *quoted-insert-count* (if (boundp '*quoted-insert-count*) *quoted-insert-count* 1))

(define-command--raw "quoted-insert--key"
  (lambda ()
    (let* ((seq (last-keys))
           (cp (and (= (length seq) 1) (quoted-insert--char (car seq)))))
      (if cp
          (repeat-count *quoted-insert-count*
            (lambda () (insert! (list->string (list (integer->char cp))))))
          (message (string-append "Cannot insert " (string-join seq " ")))))))

(define-command "quoted-insert" "Read the next key and insert its character, a control character included, N times"
  (interactive 'p)
  (lambda (n)
    (set! *quoted-insert-count* n)
    (capture-key! "quoted-insert--key")
    (message "C-q-")))

(define-command "insert-file" "Insert the contents of a file at point; the buffer keeps its own file"
  (interactive "fInsert file: ")
  (lambda (path)
    (let ((text (and (string? path) (read-file (expand-file-name path)))))
      (if text
          (let ((start (point)))
            (insert! text)
            (goto-char! start)
            (set-mark! (+ start (string-length text))))
          (message (string-append "Cannot read " (if (string? path) path "?")))))))
(define (delete-active-region!)
  (if (and (mark) (< (region-beginning) (region-end)))
      (begin
        (delete-region!)
        (set-mark! #f)
        #t)
      #f))

(define-command "delete-backward-char" "Delete the character before point" (interactive 'p)
  (lambda (n)
    (unless (delete-active-region!) (delete-char! (- n)))))
(define-command "delete-char" "Delete the character after point" (interactive 'p)
  (lambda (n)
    (unless (delete-active-region!) (delete-char! n))))

;;; --- the kill ring: a kill after a kill appends -------------------------------
;;; Emacs: a kill command that follows a kill command grows the newest
;;; entry, so C-k C-k C-k yanks back as one piece. A kill that follows
;;; anything else starts an entry.

(define *kill-ring* (if (boundp '*kill-ring*) *kill-ring* '()))  ; the killed texts, the newest first
(define *kill-ring-max* 60)

;; FN: ring -> ring. One writer at a time: a kill on one lane and a
;; kill-append on another never lose each other.
(define (kill-ring--update! fn)
  (with-scheme-lock "kill-ring"
    (lambda () (set! *kill-ring* (take (fn *kill-ring*) *kill-ring-max*)))))

(defun (kill-push! text)
  "put TEXT on the kill ring as its newest entry"
  (declare (domain system) (effects write))
  (kill-ring--update! (lambda (ring) (cons text ring))))

(defun (kill-append! text before?)
  "grow the newest kill-ring entry with TEXT, in front when BEFORE? is true"
  (declare (domain system) (effects write))
  (kill-ring--update!
    (lambda (ring)
      (cond ((null? ring) (list text))
            (before? (cons (string-append text (car ring)) (cdr ring)))
            (else (cons (string-append (car ring) text) (cdr ring)))))))

(defun (kill-ring-size)
  "the number of kill-ring entries"
  (declare (domain system) (effects read))
  (length *kill-ring*))

(defun (kill-nth i)
  "kill-ring entry I, 0 the newest, or \"\" when there is none"
  (declare (domain system) (effects read))
  (if (and (>= i 0) (< i (length *kill-ring*))) (list-ref *kill-ring* i) ""))

(defun (kill-top)
  "the newest kill-ring entry, or \"\" when the ring is empty"
  (declare (domain system) (effects read))
  (kill-nth 0))

(define *kill-commands*
  '("kill-line" "kill-region" "kill-word" "backward-kill-word" "kill-whole-line"
    "kill-sexp" "backward-kill-sexp" "kill-paragraph"))

(define (kill-appends?)
  (and (member (last-command) *kill-commands*) #t))

;; put TEXT on the ring: onto the newest entry after a kill, else as a
;; new entry. BEFORE? puts it in front, for a backward kill.
(define (kill-text! text &optional before?)
  (if (kill-appends?)
      (kill-append! text (if before? #t #f))
      (kill-push! text))
  text)

;; kill-line policy: from point to the line end; at the line end, the
;; newline alone. The buffer only deletes the bytes.
(defun (kill-line!)
  "delete from point to the line end, or the newline; return the text."
  (declare (domain editing) (effects write display))
  (let* ((buf (current-buffer))
         (text (buffer-text buf))
         (p (point))
         (size (string-byte-length text))
         (eol (or (string-index text "\n" p) size))
         (len (if (and (= p eol) (< eol size)) 1 (- eol p))))
    (when (buffer-read-only? buf) (error "Buffer is read-only"))
    (if (= len 0)
        ""
        (let ((killed (substring-bytes text p (+ p len))))
          (delete-range! p len)
          killed))))

;; the Emacs names
(define (kill-new text) (kill-push! text))
(define-command "kill-line" "Kill text from point to end of line" (interactive 'p)
  (lambda (n)
    (let loop ((i 0) (acc ""))
      (if (>= i n)
          (if (equal? acc "") #f (kill-text! acc))
          (let ((killed (kill-line!)))
            (if (equal? killed "")
                (if (equal? acc "") #f (kill-text! acc))
                (loop (+ i 1) (string-append acc killed))))))))

(define-command "undo" "Undo the last change" (interactive 'p)
  (lambda (n)
    (let loop ((i 0))
      (when (< i n)
        (if (undo!)
            (loop (+ i 1))
            (message "No further undo information"))))))

;; Emacs 28's undo-redo: it only replays what undo took back, so pressing it
;; with nothing undone does nothing rather than undo the last edit
(define-command "undo-redo" "Redo the last change undo took back" (interactive 'p)
  (lambda (n)
    (let loop ((i 0))
      (when (< i n)
        (if (redo!)
            (loop (+ i 1))
            (message "No further redo information"))))))
(catalog-meta! 'command "undo-redo" 'domain 'editing 'effects '(write) 'aliases "redo")


;;; --- folds --------------------------------------------------------------------
;;; Folds are tagged, because a buffer has several fold owners: org folds
;;; headlines, the agent transcript folds tool output, diff-mode folds hunks.
;;; Each owner replaces only its own tag. The display hides the union.
;;;
;;; fold-toggle! is for an owner whose state IS the hidden-range list. An
;;; owner that derives its ranges from something else — org from headline
;;; offsets, agent from (start end open?) triples — toggles its own model
;;; and calls fold-set! with the result.

(defun (fold-toggle! buf tag range)
  "add or remove one (START END) in TAG; for owners whose state is the range list itself"
  (declare (domain chat) (effects write))
  (let ((cur (fold-get buf tag)))
    (fold-set! buf tag
      (if (member range cur)
          (filter (lambda (r) (not (equal? r range))) cur)
          (cons range cur)))))

;;; Fold keys. Most owners keep WHICH parts are folded, by a key of their
;;; own: a heading offset (morg), a section key (ibuffer), a card id (the
;;; agent transcript). Each owner names its one buffer-local, and these
;;; calls are the only readers and writers of it. A set of OPEN parts, as
;;; the agent's cards keep, is the same set read the other way.

(defun (fold-keys buf local)
  "the keys of the parts BUF's LOCAL holds folded (or open), '() when none"
  (declare (domain chat) (effects read))
  (or (buffer-local-value local buf) '()))

(defun (fold-key? buf local key)
  "#t when LOCAL holds KEY"
  (declare (domain chat) (effects read))
  (if (member key (fold-keys buf local)) #t #f))

(defun (fold-keys-set! buf local keys)
  "- replace every key LOCAL holds"
  (declare (domain chat) (effects write))
  (buffer-set-local! buf local keys) keys)

(defun (fold-key-set! buf local key on?)
  "- add KEY to LOCAL, or take it out; answers ON?"
  (declare (domain chat) (effects write))
  (let ((keys (fold-keys buf local)))
    (cond ((and on? (not (member key keys))) (fold-keys-set! buf local (cons key keys)))
          ((and (not on?) (member key keys))
           (fold-keys-set! buf local (filter (lambda (k) (not (equal? k key))) keys))))
    on?))

(defun (fold-key-toggle! buf local key)
  "- flip KEY in LOCAL; answers #t when it is in now"
  (declare (domain chat) (effects write))
  (fold-key-set! buf local key (not (fold-key? buf local key))))

;;; --- overlay chrome ----------------------------------------------------------
;;; A chrome attachment draws text the buffer does not hold: a badge, a key
;;; hint, a chip. It stands at one byte, holds zero bytes, and the caret
;;; walks over it. Build one here and put it in an overlay-set! range list
;;; beside the face spans; the renderer draws it as a zero-length island
;;; with the class "chrome-seg CLASS". A before attachment draws ahead of
;;; its byte, an after attachment behind it.

(define (chrome--spec side pos text class click)
  (list pos pos
        (string-append "chrome-" side ":" class ":" (url-encode text)
                       (if click (string-append ":" click) ""))))

(define (chrome-before pos text class &optional click)
  (chrome--spec "b" pos text class click))

(define (chrome-after pos text class &optional click)
  (chrome--spec "a" pos text class click))

(public! 'chrome-before
  "(chrome-before POS TEXT CLASS [CLICK]) — an overlay range that draws TEXT ahead of byte POS as zero-length chrome with the class CLASS; a CLICK id routes through the block-click registry")
(public! 'chrome-after
  "(chrome-after POS TEXT CLASS [CLICK]) — an overlay range that draws TEXT behind byte POS as zero-length chrome with the class CLASS; a CLICK id routes through the block-click registry")


;;; --- the name at point --------------------------------------------------------
;;; Two callers read the name under the cursor and they disagree about the
;;; alphabet, on purpose. `M-.` must not read `foo/2` or `a+b` as one
;;; name, so it stops at the code alphabet. Help also reads Scheme globals
;;; like `*modes*`, so it adds `*`. One scanner, two alphabets.

(define *symbol-chars* "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_?!-")

;; Scan out from point over CHARS and return the name, or #f. Point sits
;; before the character it is on, so a point just after the last character
;; of a name still reads that name — the left scan finds it and the right
;; scan stops at once, the way Emacs answers.
;;
;; The scan reads one byte at a time, and substring-bytes floors both ends
;; to a character boundary. So a one-byte slice of a multi-byte character
;; comes back empty, and an empty slice is not a name character — the scan
;; stops there, which is the correct answer. The guard also matters
;; because string-index rejects an empty pattern.
(defun (symbol-at-point-in chars)
  "the name around point over the alphabet CHARS, or #f"
  (declare (domain editing) (effects read))
  (let* ((text (buffer-text (current-buffer)))
         (size (string-byte-length text))
         (p (point))
         (word? (lambda (c) (and (not (equal? c "")) (string-index chars c)))))
    (let ((s (let loop ((i p))
               (if (and (> i 0) (word? (substring-bytes text (- i 1) i)))
                   (loop (- i 1))
                   i)))
          (e (let loop ((i p))
               (if (and (< i size) (word? (substring-bytes text i (+ i 1))))
                   (loop (+ i 1))
                   i))))
      (and (> e s) (substring-bytes text s e)))))

(defun (symbol-at-point)
  "the name around point, or #f"
  (declare (domain editing) (effects read))
  (symbol-at-point-in *symbol-chars*))


(domain! 'editing)
(effects! '(write))

;;; --- sexp / structural navigation (tree-sitter) ------------------------------

(define (ts-goto op)
  (let ((p (ts-nav op)))
    (if p (goto-char! p) (message "No structural navigation here"))))

(define-command "forward-sexp" "Move forward across one balanced expression"
  (lambda () (ts-goto 'forward)))
(define-command "backward-sexp" "Move backward across one balanced expression"
  (lambda () (ts-goto 'backward)))
(define-command "backward-up-list" "Move backward out of one level of parentheses"
  (lambda () (ts-goto 'up)))
(define-command "down-list" "Move forward down one level of parentheses"
  (lambda () (ts-goto 'down)))

;;; --- word motion & editing ---------------------------------------------------

(define (delete-between! s e)
  (set-mark! e)
  (goto-char! s)
  (delete-region!)
  (set-mark! #f))

;; ONE kill: push S..E to the kill ring, then delete it (dup #30).
;; Returns #t when the range was non-empty.
(define (kill-region-1 s e &optional before?)
  (if (> e s)
      (begin
        (kill-text! (buffer-substring s e) before?)
        (delete-between! s e)
        #t)
      #f))

;; A mode may let one visible region represent a larger source range. Keep
;; that policy here so keyboard copy, keyboard cut, and system copy agree.
(define *region-lifters* (if (boundp '*region-lifters*) *region-lifters* '()))

(define (register-region-lifter! mode fn)
  (set! *region-lifters* (alist-put *region-lifters* mode fn)))

;; A fold hides text from the end of its head line to the end of its last
;; line. A range that reaches the end of the head line takes the hidden
;; text with it, as killing a folded line does in Emacs: the reader chose
;; the line they see, and what it stands for goes with it.
(define (region-lift-hidden buf start end)
  (let ((at-bol? (or (= start 0) (equal? (substring-bytes (buffer-text buf) (- start 1) start) "\n"))))
    (let loop ((hidden (sort (buffer-hidden buf))) (end end))
      (cond ((null? hidden) (list start end))
            ((and (< start end)
                  (<= start (car (car hidden)))
                  (or (> end (car (car hidden)))
                      (and at-bol? (= end (car (car hidden))))))
             (loop (cdr hidden) (max end (cadr (car hidden)))))
            (else (loop (cdr hidden) end))))))

;; what START..END stands for in BUF: the mode's lifter, then the folds
(define (region-lift-bounds buf start end)
  (let* ((hit (assoc (buffer-local-value 'mode-name buf) *region-lifters*))
         (bounds (if (and hit (procedure? (cadr hit)))
                     ((cadr hit) buf start end)
                     (list start end))))
    (region-lift-hidden buf (car bounds) (cadr bounds))))

(define (region-action-bounds)
  (region-lift-bounds (current-buffer) (region-beginning) (region-end)))

(define-command "forward-word" "Move point forward one word" (interactive 'p)
  (lambda (n) (repeat-count n forward-word! backward-word!)))
(define-command "backward-word" "Move point backward one word" (interactive 'p)
  (lambda (n) (repeat-count n backward-word! forward-word!)))

;; N words forward from point, killed as one entry
(define (kill-words! n)
  (let ((s (point)))
    (repeat-count n forward-word!)
    (kill-region-1 s (point))))

(define (backward-kill-words! n)
  (let ((e (point)))
    (repeat-count n backward-word!)
    (kill-region-1 (point) e #t)))

(define-command "kill-word" "Kill characters forward to the end of a word" (interactive 'p)
  (lambda (n) (if (< n 0) (backward-kill-words! (- n)) (kill-words! n))))

(define-command "backward-kill-word" "Kill characters backward to the start of a word" (interactive 'p)
  (lambda (n) (if (< n 0) (kill-words! (- n)) (backward-kill-words! n))))

(define-command "transpose-chars" "Interchange characters around point"
  (lambda ()
    (if (= (point) (buffer-size (current-buffer))) (backward-char!))
    (if (> (point) 0)
        (let ((p (point)))
          (let ((s (backward-char!)))
            (goto-char! p)
            (let ((e (forward-char!)))
              (let ((a (buffer-substring s p))
                    (b (buffer-substring p e)))
                (delete-between! s e)
                (insert! (string-append b a)))))))))

;;; --- yank / yank-pop ----------------------------------------------------------

(define *yank-start* 0)
(define *yank-index* 0)

(define-command "yank" "Reinsert the last killed text at point"
  (lambda ()
    (set! *yank-index* 0)
    (set! *yank-start* (point))
    (insert! (kill-top))))

(define-command "yank-pop" "Replace just-yanked text with an earlier kill"
  (lambda ()
    (if (or (equal? (last-command) "yank") (equal? (last-command) "yank-pop"))
        (let ((n (kill-ring-size)))
          (if (> n 0)
              (begin
                (delete-between! *yank-start* (point))
                (set! *yank-index* (if (= (+ *yank-index* 1) n) 0 (+ *yank-index* 1)))
                (insert! (kill-nth *yank-index*)))))
        (message "Previous command was not a yank"))))

;;; --- misc editing --------------------------------------------------------------

(define-command "indent-for-tab" "Indent by inserting two spaces"
  (lambda () (insert! "  ")))

;;; --- scrolling (viewport) ------------------------------------------------------

(define (move-lines n mover)
  (let loop ((i 0))
    (if (< i n)
        (begin (mover) (loop (+ i 1))))))

;; A page is a screenful of what the reader sees, so it steps by visual
;; rows: a rendered page and a wrapped paragraph draw many rows for one
;; source line, and paging by source lines there jumps several screens.
;; One counted move, not a loop of single moves — see visual-row-move!.
;; With no wrap map to read, the page is source lines again.
(define (visual-page! dir)
  (let ((n (- (window-rows) 2)))
    (or (visual-row-move! dir #f n)
        (move-lines n (if (> dir 0) next-line! previous-line!)))))

;; with an argument, scroll that many lines instead of a screen
(define-command "scroll-up-command" "Scroll text upward nearly a full screen" (interactive 'P)
  (lambda (arg)
    (if arg
        (scroll-window! (active-window) (prefix-numeric-value arg))
        (or (preview-scroll! (- (window-rows) 2))
            (visual-page! 1)))))

(define-command "scroll-down-command" "Scroll text downward nearly a full screen" (interactive 'P)
  (lambda (arg)
    (if arg
        (scroll-window! (active-window) (- (prefix-numeric-value arg)))
        (or (preview-scroll! (- 2 (window-rows)))
            (visual-page! -1)))))

(define-command "recenter-top-bottom" "Recenter point in the window"
  (lambda () (recenter!)))

(define-command "display-line-numbers-mode" "Toggle line numbers in the current buffer"
  (lambda ()
    (let ((cur (buffer-local-value 'line-numbers (current-buffer))))
      (if (equal? cur "off")
          (begin
            (buffer-set-local! (current-buffer) 'line-numbers "on")
            (message "Line numbers enabled"))
          (begin
            (buffer-set-local! (current-buffer) 'line-numbers "off")
            (message "Line numbers disabled"))))))

(define-command "back-to-indentation" "Move point to the first non-space on this line"
  (lambda ()
    (beginning-of-line!)
    (let loop ()
      (let ((p (point)))
        (if (and (< p (buffer-size (current-buffer)))
                 (equal? (buffer-substring p (+ p 1)) " "))
            (begin (forward-char!) (loop)))))))

(define-command "goto-line" "Go to a line number read from the minibuffer"
  (lambda ()
    (minibuffer-read "Goto line: " '()
      (lambda (s)
        (let ((n (string->number s)))
          (if (number? n)
              ;; direct rope lookup — O(log n), not a next-line! walk from
              ;; line 1 (which made jumping deep into a large file cost
              ;; proportional to how far you jumped)
              (goto-char! (line-start-position n))
              (message "Not a number")))))))

(define (buffer-goto-line! buf line)
  "Move BUF's point to the start of LINE without selecting or displaying BUF."
  (let ((n (if (number? line) line (string->number line))))
    (if (and (buffer-known? buf) (number? n) (>= n 1))
        (with-current-buffer buf
          (lambda () (goto-char! (line-start-position n))))
        #f)))

(public! 'buffer-goto-line!
  "(buffer-goto-line! BUF LINE) — move a named buffer's point to LINE without changing focus or windows")
(catalog-meta! 'function "buffer-goto-line!" 'domain 'editing 'effects '(write))

;;; imenu lives in packages/code.scm now, on the outline contract: the
;;; index is (code-outline BUF), so it needs no per-language query table.

;;; --- mark & region ---------------------------------------------------------

;;; --- the mark ring ---------------------------------------------------------
;;; Emacs keeps the marks a buffer had: C-SPC pushes the old mark onto the
;;; buffer's ring and sets a new one, and C-u C-SPC goes back to the mark
;;; and pops the ring. The global mark ring remembers the buffer too, so
;;; C-x C-SPC walks back across buffers. Here a set mark is an active
;;; region, so a pop lands point on the old mark and leaves no region.

(define mark-ring-max 16)
(define *global-mark-ring* (if (boundp '*global-mark-ring*) *global-mark-ring* '()))  ; ((BUF POS) ...), newest first

(define (mark-ring &optional buf)
  (or (buffer-local-value 'mark-ring (or buf (current-buffer))) '()))

(define (global-mark-ring) *global-mark-ring*)

;; the old mark joins the ring, and the global ring when the buffer is
;; not the newest entry's
(defun (push-mark! &optional pos nomsg)
  "the old mark goes on the ring, the mark is set at POS or point"
  (declare (domain commands) (effects write))
  (let* ((buf (current-buffer))
         (old (mark))
         (at (or pos (point))))
    (when old
      (buffer-set-local! buf 'mark-ring (take (cons old (mark-ring buf)) mark-ring-max)))
    (unless (and (pair? *global-mark-ring*) (equal? (car (car *global-mark-ring*)) buf))
      (set! *global-mark-ring* (take (cons (list buf (or old at)) *global-mark-ring*) mark-ring-max)))
    (when (eq? (buffer-local-value 'cua-transient-mark buf) #t)
      (buffer-set-local! buf 'cua-transient-mark #f))
    (set-mark! at)
    (unless nomsg (message "Mark set"))
    at))

;; back to the mark, and the ring turns: the next pop reaches the one
;; before. With no mark the newest ring entry is the target.
(defun (pop-to-mark!)
  "point goes to the mark, the ring turns, no region stays"
  (declare (domain commands) (effects write))
  (let* ((buf (current-buffer))
         (m (mark))
         (ring (mark-ring buf))
         (target (or m (and (pair? ring) (car ring)))))
    (cond ((not target) (message "No mark set in this buffer") #f)
          (else
            (goto-char! target)
            (set-mark! #f)
            (buffer-set-local! buf 'mark-ring
              (if m
                  (append ring (list m))
                  (append (cdr ring) (list target))))
            target))))

(define-command "set-mark-command" "Set the mark where point is; with a prefix, go back to the previous mark"
  (interactive 'P)
  (lambda (arg)
    (if arg (pop-to-mark!) (push-mark!))))

(define-command "pop-global-mark" "Go back to the last mark set in any buffer"
  (lambda ()
    (if (null? *global-mark-ring*)
        (message "No global mark set")
        (let* ((e (car *global-mark-ring*))
               (buf (car e)) (pos (cadr e)))
          (set! *global-mark-ring* (append (cdr *global-mark-ring*) (list e)))
          (if (buffer-known? buf)
              (begin (switch-to-buffer! buf) (goto-char! pos))
              (run-command "pop-global-mark"))))))

(define-command "kill-region" "Kill the text between point and mark"
  (lambda ()
    (let ((bounds (region-action-bounds)))
      (unless (kill-region-1 (car bounds) (cadr bounds))
        (message "The region is empty")))))

(define-command "copy-region-as-kill" "Save the region as if killed, but don't kill it"
  (lambda ()
    (let* ((bounds (region-action-bounds))
           (text (buffer-substring (car bounds) (cadr bounds))))
      (if (equal? text "")
          (message "The region is empty")
          (begin
            (kill-push! text)
            (set-mark! #f)
            (message "Copied"))))))

(define-command "exchange-point-and-mark" "Exchange positions of point and mark"
  (lambda ()
    (if (not (exchange-point-and-mark!))
        (message "No mark set in this buffer"))))

;; Visual narrowing and model context are separate choices. These marker locals
;; make an explicit context restriction follow edits without making ordinary
;; C-x n n change what the model sees.
(define (llm-context-range buf)
  (let ((start (buffer-local-value 'llm-context-start buf))
        (end (buffer-local-value 'llm-context-end buf)))
    (and (number? start) (number? end) (<= start end) (list start end))))

(define (llm-context-text buf text)
  (let ((range (llm-context-range buf)))
    (if range
        (substring-bytes text (car range) (cadr range))
        text)))

(define (llm-context-clear! buf)
  (let ((had (llm-context-range buf)))
    (buffer-set-local! buf 'llm-context-start #f)
    (buffer-set-local! buf 'llm-context-end #f)
    (when (and had (minor-mode-on? buf "llm-mode")
               (boundp (quote llm-mode-reset-runtime!)))
      (llm-mode-reset-runtime! buf #f))
    had))

(define (llm-context-use-narrowing! buf)
  (let ((range (buffer-narrow-range buf)))
    (when range
      (buffer-marker-local! buf 'llm-context-start 'stay)
      (buffer-marker-local! buf 'llm-context-end 'advance)
      (buffer-set-local! buf 'llm-context-start (car range))
      (buffer-set-local! buf 'llm-context-end (cadr range))
      (when (and (minor-mode-on? buf "llm-mode")
                 (boundp (quote llm-mode-reset-runtime!)))
        (llm-mode-reset-runtime! buf #f)))
    range))

(define-command "narrow-to-region" "Show only the text between point and mark"
  (lambda ()
    (if (and (mark) (< (region-beginning) (region-end)))
        (begin
          (buffer-narrow! (current-buffer) (region-beginning) (region-end))
          (message "Narrowed to region"))
        (message "No region — set the mark first (C-SPC)"))))

(define-command "narrow-context-also"
  "Narrow the view and the LLM context to the same region or Morg section"
  (lambda ()
    (let ((buf (current-buffer)))
      (run-command
        (if (buffer-derived-mode? buf "morg-mode") "morg-narrow" "narrow-to-region"))
      (let ((range (llm-context-use-narrowing! buf)))
        (when range
          (message (string-append "Narrowed view and LLM context to "
                                  (number->string (- (cadr range) (car range)))
                                  " bytes")))))))

(define-command "widen" "Show the complete current buffer"
  (lambda ()
    (llm-context-clear! (current-buffer))
    (buffer-widen! (current-buffer))
    (message "Widened buffer")))

(catalog-meta! 'command "narrow-to-region"
  'domain 'buffers 'effects '(write display))
(catalog-meta! 'command "narrow-context-also"
  'domain 'llm 'effects '(write display))

(catalog-meta! 'command "widen"
  'domain 'buffers 'effects '(write display))

;;; --- font-lock keywords -------------------------------------------------------
;;; Emacs's font-lock-keywords for a mode without a grammar: a list of
;;; (REGEXP FACE). Every match in the buffer wears the face, under the
;;; font-lock overlay tag, and the paint follows every change. A derived
;;; mode inherits its parent's keywords. A mode with keywords is painted
;;; from set-mode! on; a package may call font-lock-refontify! itself.

(define *font-lock-keywords* (if (boundp '*font-lock-keywords*) *font-lock-keywords* '()))  ; ((MODE (REGEXP FACE) ...) ...)
(define *font-lock-hooks* (if (boundp '*font-lock-hooks*) *font-lock-hooks* '()))  ; ((BUF HANDLE) ...)

(defun (font-lock-set-keywords! mode keywords)
  "replace MODE's keywords"
  (declare (domain commands) (effects write))
  (set! *font-lock-keywords* (hook--alist-put *font-lock-keywords* mode keywords))
  mode)

;; the keywords of MODE and its parents, the parent's first
(defun (font-lock-keywords mode)
  "the keywords of MODE and its parents"
  (declare (domain commands) (effects read))
  (let loop ((m mode) (acc '()) (seen '()))
    (if (or (not m) (member m seen))
        acc
        (loop (mode-parent m) (append (hook--alist-get *font-lock-keywords* m) acc) (cons m seen)))))

(define (font-lock--spans text keywords)
  (apply append
    (map (lambda (k)
           (map (lambda (r) (list (car r) (cadr r) (cadr k)))
                (re-find* (car k) text)))
         keywords)))

(defun (font-lock-refontify! buf)
  "paint BUF's font-lock keywords now"
  (declare (domain commands) (effects write))
  (when (buffer-exists? buf)
    (let ((kws (font-lock-keywords (buffer-local-value 'mode-name buf))))
      (overlay-set! buf 'font-lock
        (if (null? kws) '() (font-lock--spans (buffer-text buf) kws))))))

;; the reactor binds a rule to one buffer process, so setup replaces the
;; old rule, as markdown-mode does
(defun (font-lock-enable! buf)
  "paint BUF's keywords and repaint on every change"
  (declare (domain commands) (effects write))
  (let ((old (assoc buf *font-lock-hooks*)))
    (when old (remove-on-change! (cadr old)))
    (set! *font-lock-hooks* (alist-put *font-lock-hooks* buf (on-change! buf
                    (lambda (pos inserted deleted source)
                      (unless (equal? source "locals")
                        (buffer-when-visible! buf 'font-lock
                          (lambda () (font-lock-refontify! buf)))))
                    'eager)))
    (buffer-when-shown! buf 'font-lock (lambda () (font-lock-refontify! buf)))))

(defun (font-lock-disable! buf)
  "stop painting BUF's keywords"
  (declare (domain commands) (effects write))
  (let ((old (assoc buf *font-lock-hooks*)))
    (when old
      (remove-on-change! (cadr old))
      (set! *font-lock-hooks* (alist-delete *font-lock-hooks* buf)))
    (overlay-set! buf 'font-lock '())))

(define-command "isearch-forward" "Do incremental search forward"
  (lambda () (isearch #f)))
(define-command "isearch-backward" "Do incremental search backward"
  (lambda () (isearch #t)))


(domain! 'interaction)
(effects! '(write))

;;; --- self-insert-command --------------------------------------------------------
;;; Every printable key and SPC are bound to self-insert-command in the
;;; global map, as in Emacs, so a key that inserts itself reaches that
;;; command through a keymap like any other, and a mode can rebind a
;;; letter. The dispatcher inserts the key itself, with the count and
;;; the region rule; the command body below serves M-x and command-call.

(define self-insert--printables
  (string-append
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"))

(define (self-insert--keys)
  (let loop ((i 0) (acc (list "SPC")))
    (if (>= i (string-length self-insert--printables))
        (reverse acc)
        (loop (+ i 1) (cons (substring self-insert--printables i (+ i 1)) acc)))))

(define-command "self-insert-command" "Insert the character you typed" (interactive 'p)
  (lambda (n)
    (let* ((ks (last-keys))
           (k (if (pair? ks) (car (reverse ks)) ""))
           (ch (cond ((equal? k "SPC") " ")
                     ((= (string-length k) 1) k)
                     (else ""))))
      (repeat-count n (lambda () (insert! ch))))))

(for-each (lambda (k) (global-set-key k "self-insert-command")) (self-insert--keys))
;; and into the completion popup: typing narrows it in place
(for-each (lambda (k) (local-set-key* " *completion*" k "self-insert-command")) (self-insert--keys))

(public! 'interactive "(interactive CODE ...) — a command's argument spec: 'p numeric prefix, 'P raw prefix, 'r region start and end, 'b buffer, 'd point, 'm mark, \"sPrompt: \" a string, \"nPrompt: \" a number, \"fPrompt: \" a file")
(public! 'command-call "(command-call NAME ARG ...) — run a command's function with explicit arguments")
(public! 'command-function "(command-function NAME) — the function behind a command, or #f")
(public! 'commandp "(commandp F) — #t when F is a command: its name, a string or a symbol, or the function define-command bound to that name")
(public! 'command-fn "(command-fn NAME) — the command's closure, or #f")
(catalog-meta! 'function "command-fn" 'effects '(read))
(public! 'call-interactively "(call-interactively NAME) — run NAME as a key would, collecting its arguments from the spec")
(public! 'kill-text! "(kill-text! TEXT [BEFORE?]) — TEXT onto the kill ring: appended to the newest entry after a kill command, else as a new entry")
(public! 'kill-new "(kill-new TEXT) — a new kill-ring entry")
(public! 'prefix-numeric-value
  "(prefix-numeric-value RAW) -> RAW as an integer; #f becomes 1")

(domain! 'unknown)
(effects! '(unknown))

;; A mode does not bind C-g or ESC to leave what it is doing. It says what
;; quitting means for its buffers, and keyboard-quit, on either key, asks
;; it: (mode-quit! MODE FN), FN (BUF) does the quit and answers true, or
;; answers #f when there is nothing of its own to quit. MODE is a major
;; mode, matched with the modes it derives from, or a minor mode that is
;; on. A keymap that binds C-g or ESC itself still wins. quit-hook takes
;; the same (BUF) for what no mode owns.
(define *mode-quits* (if (boundp '*mode-quits*) *mode-quits* '()))   ; ((MODE FN) ...)

(define (mode-quit! mode fn)
  (set! *mode-quits* (alist-put *mode-quits* mode fn))
  mode)

(define (mode-quit-run! buf)
  (and buf (buffer-exists? buf)
       (or (let loop ((qs *mode-quits*))
             (and (pair? qs)
                  (let ((mode (car (car qs))))
                    (or (and (or (minor-mode-on? buf mode) (buffer-derived-mode? buf mode))
                             ((cadr (car qs)) buf))
                        (loop (cdr qs))))))
           (run-hook-with-args-until-success 'quit-hook buf))))

(public! 'mode-quit! "(mode-quit! MODE FN) — what C-g and ESC do in MODE's buffers: FN (BUF) quits and answers true, or #f to leave it to the next")

(define-command "keyboard-quit" "Quit the current operation: cancel the prompt, close the dashboard, or clear the mark"
  (lambda ()
    (editing-quit!)
    (set-mark! #f)
    (cond
      ;; A prompt IS the current operation, and a modal prompt is the
      ;; whole screen. Escape runs this command, so a reader who answers
      ;; a dialog with the key every dialog answers to had the prompt
      ;; stay put: only C-g reached minibuffer-cancel. Quit the prompt
      ;; first, and both keys say the same thing.
      ((minibuffer-active?) (minibuffer-cancel!))
      ;; then what the buffer's modes say quitting means
      ((mode-quit-run! (current-buffer)) #t)
      ;; C-g and ESC close the dashboard panel first, before a reading
      ;; surface's q can take the buffer away under it
      ((dashboard-panel-close! (current-buffer)) (message "Quit"))
      ;; C-g in a popup sends the popup away, whatever its q does
      ((and (boundp 'popper-window) (popper-window)
            (equal? (popper-window) (active-window)))
       (popper-close! (active-window)))
      ;; A reading surface quits with q: a list, a preview, a help
      ;; buffer. C-g is the key every quit answers to, so it does the
      ;; same there. A writable buffer types q, so it keeps the plain quit.
      ((and (buffer-read-only? (current-buffer))
            (let ((cmd (key-binding "q")))
              (and (string? cmd)
                   (not (member cmd '("self-insert-command" "keyboard-quit"))))))
       (run-command (key-binding "q")))
      (else (message "Quit")))))
(catalog-meta! 'command "keyboard-quit" 'domain 'interaction 'effects '(write))

;;; --- the movement state and the editing state ------------------------------
;;; An editable buffer has two states, and neither is a mode. The user lands
;;; on a window in the movement state: the Cmd-arrows move the focus. The first
;;; command that is not keyboard-quit enters the editing state: the state's
;;; maps are in force, ahead of the buffer's maps, and the Cmd-arrows on
;;; editing-caret-map move point to the line and buffer ends. A mode may
;;; refuse a map of the state (editing-state-maps-off!): chat-mode refuses
;;; the caret map, so a chat answers the Cmd-arrows with the window motion
;;; whether it is armed or not. keyboard-quit (ESC,
;;; C-g) returns the buffer to the movement state. A change of the active
;;; window or of its buffer is a new landing. A read-only buffer stays in the
;;; movement state. The client keeps the same state for a contenteditable
;;; surface (layouts.ex editingAfterKey), where the Cmd-arrows are native in
;;; the editing state and never reach this map.
(define-keymap! "editing-state-map")

;; The Cmd-arrows the editing state hands to the caret sit on a map of
;; their own, so a mode can refuse that map and keep the chords for window
;; motion. A chat is such a mode: you type in it without pause, so it would
;; hold the Cmd-arrows for good. The unset drops the bindings a reload left
;; on editing-state-map, which is now the state's marker and nothing else.
(for-each (lambda (k) (keymap-unset! "editing-state-map" k))
          '("s-<left>" "s-<right>" "s-<up>" "s-<down>"))
(define-keymap! "editing-caret-map")
(define-key "editing-caret-map" "s-<left>" "beginning-of-line")
(define-key "editing-caret-map" "s-<right>" "end-of-line")
;; In the focus state Cmd-up and Cmd-down walk this window's buffers
;; (window.scm); in the editing state they go to either end of the buffer.
(define-key "editing-caret-map" "s-<up>" "beginning-of-buffer")
(define-key "editing-caret-map" "s-<down>" "end-of-buffer")

;; The movement state has a map of its own, in force while the buffer is
;; not in the editing state: on a landing, after C-g or ESC, and always in a
;; read-only buffer. The ladder puts it after the buffer's mode map, so a
;; mode that binds a key for itself keeps that key. A package binds the
;; keys of the movement state here: compos-menu binds SPC to the menu bar.
(define-keymap! "movement-state-map")

(define *editing-landing* (if (boundp '*editing-landing*) *editing-landing* '()))  ; ((frame window buffer) ...) the last landing of each frame

(defun (editing-state? buf)
  "#t when BUF is in the editing state: the state's maps are in force, and the Cmd-arrows move point rather than the focus unless the mode refuses editing-caret-map"
  (declare (domain commands) (effects read))
  (if (member "editing-state-map" (buffer-minor-maps buf)) #t #f))

;; The maps the editing state puts in force in the buffer. editing-state-map
;; is the state's marker; editing-caret-map holds the Cmd-arrows; cua.scm
;; adds cua-mode-map, so the Shift selections answer in a buffer you are
;; editing and a buffer you have just landed on keeps the plain meaning of
;; those chords. The ladder reads a minor map's own bindings and not its
;; parents, so a map that must answer here is on this list and not a parent
;; of another.
(define *editing-state-maps* (if (boundp '*editing-state-maps*) *editing-state-maps* '("editing-state-map" "editing-caret-map")))

(define (editing-state-maps! names)
  (for-each (lambda (n)
              (unless (member n *editing-state-maps*)
                (set! *editing-state-maps* (append *editing-state-maps* (list n)))))
            names)
  (cmd-keys-publish!))

(define (editing-state-maps-drop! names)
  (set! *editing-state-maps*
    (remove (lambda (m) (member m names)) *editing-state-maps*))
  (cmd-keys-publish!))

;; every map cmd-keys counts is defined from here: the keymap writes
;; publish it now
(set! *cmd-keys-live* #t)
(cmd-keys-publish!)

;; A mode can refuse one of those maps, by name, for its buffers. The
;; marker map is not refusable: it is what says the buffer is in the state.
(define *editing-state-maps-off* (if (boundp '*editing-state-maps-off*) *editing-state-maps-off* '()))  ; ((MODE (MAP ...)) ...)

(defun (editing-state-maps-off! mode names)
  "MODE's buffers refuse those maps in the editing state; chat-mode refuses editing-caret-map and cua-mode-map, so the Cmd- and Shift-arrows stay the window motion in a chat"
  (declare (domain commands) (effects write))
  (set! *editing-state-maps-off* (alist-put *editing-state-maps-off* mode (remove (lambda (m) (equal? m "editing-state-map")) names))))

(define (editing--maps-for buf)
  (let ((off '()))
    (for-each (lambda (e)
                (when (buffer-derived-mode? buf (car e))
                  (set! off (append off (cadr e)))))
              *editing-state-maps-off*)
    (if (null? off)
        *editing-state-maps*
        (remove (lambda (m) (member m off)) *editing-state-maps*))))

;; A chat keeps the Cmd-arrows on the window motion, armed or not: it is a
;; conversation you type in without pause, and a buffer that never returns
;; to the movement state would never answer the focus chords again. It is
;; not a cua surface either: the Shift chords stay the pane walk, so the
;; window border, which always says focus in a chat, tells the truth.
(editing-state-maps-off! "chat-mode" '("editing-caret-map" "cua-mode-map"))

;; The focus key: the key that returns a buffer from the editing state to
;; the movement state. ESC and C-g do it everywhere; a mode whose buffers
;; need ESC for themselves (a terminal) names another key, and the title
;; shows it while the buffer is in the editing state.
(define *mode-focus-keys* (if (boundp '*mode-focus-keys*) *mode-focus-keys* '()))  ; ((MODE KEY) ...)

(defun (mode-focus-key! mode key)
  "KEY returns MODE's buffers from the editing state to focus; the title shows it while editing. ESC is the default"
  (declare (domain commands) (effects write))
  (set! *mode-focus-keys* (alist-put *mode-focus-keys* mode key))
  (unless (member key '("ESC" "C-g"))
    (define-key (mode-keymap mode) key "keyboard-quit")))

(defun (focus-key buf)
  "the key that returns BUF from the editing state to focus"
  (declare (domain commands) (effects read))
  (let loop ((es *mode-focus-keys*))
    (cond ((null? es) "ESC")
          ((buffer-derived-mode? buf (car (car es))) (cadr (car es)))
          (else (loop (cdr es))))))

;; The state is a fact the presentation carries: the header line's state
;; tag is what the window's ground reads -- a cua window sits, a focus
;; window floats -- and nothing else invalidates that line when the maps go
;; in or out. Without this the window keeps the ground it last drew, so a
;; buffer you had begun to edit went on floating until some unrelated event
;; refreshed its header. The hook carries the buffer.
(define (editing--state-changed! buf)
  (run-hook-with-args 'editing-state-hook buf))

(defun (editing-state-on! buf)
  "enter the editing state in BUF; the first command after a landing does this"
  (declare (domain commands) (effects write))
  (let ((was (editing-state? buf)))
    (unless was
      (buffer-minor-maps! buf (append (editing--maps-for buf) (buffer-minor-maps buf))))
    (unless (equal? (buffer-local-value 'editing-state buf) #t)
      (buffer-set-local! buf 'editing-state #t)
      (desktop-skip! buf 'editing-state))
    (unless was (editing--state-changed! buf))))

(defun (editing-state-off! buf)
  "return BUF to the movement state, where the Cmd-arrows move the focus; keyboard-quit, a window command, and a new landing do this"
  (declare (domain commands) (effects write))
  (let ((was (or (editing-state? buf) (and (buffer-local-value 'editing-state buf) #t))))
    (when (editing-state? buf)
      (buffer-minor-maps! buf
        (remove (lambda (m) (member m *editing-state-maps*)) (buffer-minor-maps buf))))
    (when (buffer-local-value 'editing-state buf)
      (buffer-set-local! buf 'editing-state #f))
    (when was (editing--state-changed! buf))))

(define (editing--landing)
  (let ((w (active-window)))
    (and w (list (selected-frame) w (window-buffer w)))))

;; a new landing starts in the movement state. Each frame keeps its own:
;; a window change in another frame is not a landing here, and with one
;; record for all of them it put the buffer you were typing in back in
;; the movement state at your next key.
(define (editing--check-landing!)
  (let ((here (editing--landing)))
    (when (and here (not (member here *editing-landing*)))
      (set! *editing-landing*
        (cons here (alist-delete *editing-landing* (car here))))
      (let ((buf (caddr here)))
        (when (and buf (buffer-exists? buf))
          (editing-state-off! buf))))))

;; after a command: CMD is the command that ran. A named command is still
;; this-command when post-command-hook runs; a self-insert has finished
;; and is last-command.
(define (editing--command-name)
  (let ((this (this-command)))
    (if (and (string? this) (not (equal? this "")))
        this
        (last-command))))

;; A quit returns the buffer to the movement state. keyboard-quit is one.
;; A command that runs keyboard-quit inside itself (chat-abort when no
;; reply runs) is one too: keyboard-quit sets this flag, and the hook
;; reads it after the outer command, whatever that command is named.
(define *editing-quit* #f)
(defun (editing-quit!)
  "mark the running command as a quit: after it the buffer is in the movement state; keyboard-quit calls this, and a command that aborts something calls it too"
  (declare (domain commands) (effects write))
  (set! *editing-quit* #t))

;; A window command (split, delete, layout, an arrow move) changes what you
;; look at, not the text. It is a landing: the buffer returns to the
;; movement state, and the next Cmd-arrow moves the focus. The catalog's
;; domain says which commands those are. One lookup walks the whole
;; catalog (4ms), so the answer is kept per command name until the
;; catalog changes.
(define *editing--domain-cache* '())
(define *editing--domain-gen* -1)

;; The directional commands are window commands by name, so a
;; redefinition that loses their catalog domain still counts as a landing.
(define *direction-command-names*
  '("previous-pane" "next-pane" "focus-left" "focus-right" "focus-up" "focus-down"
    "window-previous-pane" "window-next-pane"
    "window-pane-above" "window-pane-below"
    "buffer-previous-pane" "buffer-next-pane"))

(define (editing--window-command? cmd)
  (and (string? cmd)
       (or (and (member cmd *direction-command-names*) #t)
           (begin
             (unless (equal? *editing--domain-gen* (catalog-generation))
               (set! *editing--domain-cache* '())
               (set! *editing--domain-gen* (catalog-generation)))
             (let ((hit (assoc cmd *editing--domain-cache*)))
               (if hit
                   (cadr hit)
                   (let* ((e (catalog-entry 'command cmd))
                          (yes (if (and e (equal? (catalog--get e 'domain) "windows")) #t #f)))
                     (set! *editing--domain-cache* (cons (list cmd yes) *editing--domain-cache*))
                     yes)))))))

;; A Shift chord is the selection keys' own chord. Pressing one says
;; nothing about whether you are editing this buffer, so it leaves the
;; state as it found it: cua.scm and groups.scm name the commands those
;; chords run, and every other key still arms the editing state.
(define *editing-neutral-commands* (if (boundp '*editing-neutral-commands*) *editing-neutral-commands* '()))

(defun (editing-neutral-commands! names)
  "mark commands that do not end an editing run"
  (declare (domain commands) (effects write))
  (for-each (lambda (n)
              (unless (member n *editing-neutral-commands*)
                (set! *editing-neutral-commands* (cons n *editing-neutral-commands*))))
            names))

(defun (editing-neutral-command? cmd)
  "#t when CMD is a Shift-chord selection command that leaves the editing state as it found it"
  (declare (domain windows) (effects read))
  (if (and (string? cmd) (member cmd *editing-neutral-commands*)) #t #f))

;; Scrolling the other window does not change whether the user is editing this one.
(editing-neutral-commands! '("scroll-other-window" "scroll-other-window-down"))

(define (editing--after-command! &optional cmd)
  (let ((buf (current-buffer))
        (cmd (or cmd (editing--command-name)))
        (quit *editing-quit*))
    (set! *editing-quit* #f)
    (cond ((not (and buf (buffer-exists? buf))) #t)
          ;; a terminal is read-only text, yet it is a place you type: its
          ;; editing state hands the keyboard to the terminal itself
          ((and (buffer-read-only? buf) (not (buffer-local-value 'takes-keyboard buf)))
           (editing-state-off! buf))
          ((or quit (equal? cmd "keyboard-quit")) (editing-state-off! buf))
          ((editing-neutral-command? cmd) #t)
          ((equal? cmd "self-insert-command") (editing-state-on! buf))
          ((editing--window-command? cmd) (editing-state-off! buf))
          (else (editing-state-on! buf)))))

(add-hook! 'window-configuration-change-hook 'editing--check-landing!)
(add-hook! 'pre-command-hook 'editing--check-landing!)
(add-hook! 'post-command-hook 'editing--after-command!)

(catalog-meta! 'function "editing-state?" 'domain 'windows 'effects '(read))
(catalog-meta! 'function "editing-state-on!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-state-off!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-quit!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-state-maps!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-state-maps-drop!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-state-maps-off!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-neutral-commands!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "editing-neutral-command?" 'domain 'windows 'effects '(read))
(catalog-meta! 'function "mode-focus-key!" 'domain 'windows 'effects '(write))
(catalog-meta! 'function "focus-key" 'domain 'windows 'effects '(read))

;; S-<left>/<right>: walk buffer history — S-<left> goes to the buffer you
;; just left (MRU), pressing again goes deeper; S-<right> walks back. The
;; list freezes for the duration of a run (yank-pop's last-command trick),
;; else each switch would reorder MRU and the walk would toggle forever.
(define *buffer-cycle-ring* '())
(define *buffer-cycle-pos* 0)

(define (buffer-cycle! dir)
  (unless (member (last-command) '("next-buffer" "previous-buffer"))
    (set! *buffer-cycle-ring*
      (cons (current-buffer)
            (filter (lambda (b)
                      (and (not (string-prefix? " " b))
                           (not (buffer-context-only? b))
                           ;; in a group, the ring cycles the group
                           (not (display-foreign? b))
                           (not (equal? b (current-buffer)))))
                    (buffer-list-mru))))
    (set! *buffer-cycle-pos* 0))
  (let ((n (length *buffer-cycle-ring*)))
    (if (< n 2)
        (message "No other buffer")
        (begin
          (set! *buffer-cycle-pos* (modulo (+ *buffer-cycle-pos* dir) n))
          (switch-to-buffer! (list-ref *buffer-cycle-ring* *buffer-cycle-pos*))))))

(define-command "previous-buffer" "Switch to the previously used buffer (again = deeper)"
  (lambda () (buffer-cycle! 1)))
(define-command "next-buffer" "Walk back toward the most recently used buffer"
  (lambda () (buffer-cycle! -1)))
;; Emacs bury-buffer: BUF goes to the end of the buffer list, and the
;; selected window, when it shows BUF, shows the buffer it had before
(define (bury-buffer! buf)
  (buffer-bury! buf)
  (when (equal? (window-buffer (active-window)) buf)
    (let* ((prev (filter (lambda (b) (and (not (equal? b buf)) (buffer-known? b)))
                         (window-prev-buffers)))
           (other (filter (lambda (b) (not (equal? b buf))) (buffer-list-mru)))
           (next (cond ((pair? prev) (car prev))
                       ((pair? other) (car other))
                       (else #f))))
      (when next (switch-to-buffer-here! next)))))

;; Emacs unbury-buffer: switch to the last buffer in the buffer list
(define (unbury-buffer!)
  (let ((bs (buffer-list-mru)))
    (if (null? bs)
        (message "No buffer to unbury")
        (switch-to-buffer! (car (reverse bs))))))

(define-command "bury-buffer" "Put this buffer at the end of the buffer list; its window shows the one before"
  (lambda () (bury-buffer! (current-buffer))))
(define-command "unbury-buffer" "Switch to the last buffer in the buffer list"
  (lambda () (unbury-buffer!)))
(catalog-meta! 'command "bury-buffer" 'domain 'buffers 'effects '(write display))
(catalog-meta! 'command "unbury-buffer" 'domain 'buffers 'effects '(write display))
(catalog-meta! 'command "previous-buffer" 'domain 'buffers 'effects '(write display))
(catalog-meta! 'command "next-buffer" 'domain 'buffers 'effects '(write display))

(define-command "buffer-select" "Toggle selection on the active buffer"
  (lambda ()
    (let* ((buf (current-buffer))
           (selected (not (buffer-local-value 'buffer-selected buf))))
      (buffer-set-local! buf 'buffer-selected selected)
      (message (string-append buf (if selected " selected" " deselected"))))))

(define-command "buffer-unselect" "Clear selection on the active buffer"
  (lambda ()
    (let ((buf (current-buffer)))
      (buffer-set-local! buf 'buffer-selected #f)
      (message (string-append buf " unselected")))))

(define-command "buffer-unselect-all" "Clear selection on every buffer"
  (lambda ()
    (let* ((targets (buffer-find '(selected #t awake #t)))
           (cleared (length targets)))
      (for-each
        (lambda (buf) (buffer-set-local! buf 'buffer-selected #f))
        targets)
      (message (string-append "Unselected " (number->string cleared)
                             " buffer" (if (= cleared 1) "" "s"))))))

;; the UI reports clicks; which window gets focus and what that means
;; (chat focuses its input) is policy
(define (mouse-select-window! id)
  (select-window! id)
  (chat-snap-to-input!))

;; A plain single click, after it put point. What a click means is the
;; buffer's business: a list opens the row (tabulated-list.scm), and a
;; buffer with no answer only keeps the moved point.
(define (mouse-clicked!)
  "a plain click put point in the current buffer; run mouse-click-hook with it"
  (run-hook-with-args 'mouse-click-hook (current-buffer)))

;;; --- Input intents ---------------------------------------------------------
;;; The browser's own text pipeline (input methods, dead keys, dictation,
;;; autocorrect, spellcheck, native selection) reports what the user meant
;;; through `beforeinput`. The client sends each intent as a type, a byte
;;; range, and text. A collapsed intent at point is a key, and KeyDispatch
;;; routes it as one. A ranged intent comes here: what the range means is
;;; policy.

;; (add-hook! (list 'input-intent TYPE) FN): FN takes (from to text) and
;; returns #t when it handled the intent. A mode registers "formatBold" here.

(define (input-intent--replace! from to text)
  (goto-char! from)
  (set-mark! to)
  (delete-region!)
  (set-mark! #f)
  (goto-char! from)
  (when (> (string-length text) 0) (insert! text))
  #t)

;; Text the browser writes without a key (an autocorrect, a word from an
;; input method, a letter typed over a selection) is editing as much as a
;; key is: it arms the editing state, or SPC would lead the menu bar next
(define (input-intent! type from to text)
  (let ((done
    (cond
      ((run-hook-with-args-until-success (list 'input-intent type) from to text) #t)
      ((member type '("insertText" "insertReplacementText" "insertCompositionText"
                      "insertFromPaste" "insertFromDrop" "insertFromYank"
                      "insertTranspose"))
       (input-intent--replace! from to text))
      ((member type '("insertParagraph" "insertLineBreak"))
       (input-intent--replace! from to "\n"))
      ;; a collapsed delete acts at point through the command it stands for
      ((and (= from to) (equal? type "deleteWordBackward"))
       (run-command "backward-kill-word") #t)
      ((and (= from to) (equal? type "deleteWordForward"))
       (run-command "kill-word") #t)
      ((and (= from to) (member type '("deleteSoftLineForward" "deleteHardLineForward")))
       (run-command "kill-line") #t)
      ;; a soft line is the visual row when the wrap map can say
      ((and (= from to) (member type '("deleteSoftLineBackward" "deleteHardLineBackward")))
       (let* ((bol (line-start-position (line-number-at-pos (point))))
              (row (and (equal? type "deleteSoftLineBackward") (visual-row-start (point))))
              (start (if (and row (< row (point))) row bol)))
         (input-intent--replace! start (point) "")))
      ((string-prefix? "delete" type)
       (input-intent--replace! from to ""))
      ((equal? type "historyUndo") (run-command "undo") #t)
      (else
        (message (string-append "Unhandled input intent: " type))
        #f))))
    (when done (editing--after-command! "input-intent"))
    done))

;; one gate for clicks that run a command (dup #24). A transcript button
;; sends a command name; the modeline-info segment sends its buffer. The
;; whitelist lives here: a button runs agent-* commands only, a modeline
;; click runs the buffer's own modeline-info-command.
(define (ui-command! cmd buf)
  (cond ((and (string? cmd) (string-prefix? "agent-" cmd))
         (run-command cmd))
        ;; the modeline's name is the dashboard's click target
        ((equal? cmd "modeline-expand") (run-command cmd))
        ;; the header line's theme word opens the theme picker
        ;; a release of Cmd ends a walk of the window's stack
        ((member cmd '("dismiss-buffer" "listing-preview-dismiss" "load-theme" "window-walk-end"))
         (run-command cmd))
        ;; a link in the echo area's hints runs its own command
        ((and (string? cmd) (string-prefix? "echo:" cmd))
         (let ((c (substring cmd 5 (string-length cmd))))
           (when (echo-hint-command? c) (run-command c))))
        ;; a mode name in the modeline toggles that mode
        ((and (string? cmd) (string-prefix? "mode:" cmd))
         (modeline-toggle-mode! (string-join (cdr (string-split cmd ":")) ":")))
        ((string? buf)
         (let ((c (buffer-local-value 'modeline-info-command buf)))
           (when (string? c) (run-command c))))
        (else #f)))

;; System clipboard delivery stops here. Paste policy belongs to Scheme: a
;; major or minor mode can register a named handler, and user config loaded
;; after the stock packages therefore gets first refusal. A handler receives
;; KIND, DATA, and MIME and returns #t only when it consumed the paste.
;; Replacing a named entry in place is important: reloading a package updates
;; its closure without moving it ahead of later user registrations.
(unless (boundp '*paste-hooks*)
  (set-symbol-value! '*paste-hooks* '()))

(define (paste-mode-name mode)
  (if (symbol? mode) (symbol->string mode) mode))

(define (paste-hook-replace hooks mode name fn)
  (cond ((null? hooks) #f)
        ((and (equal? (car (car hooks)) mode)
              (equal? (cadr (car hooks)) name))
         (cons (list mode name fn) (cdr hooks)))
        (else
          (let ((rest (paste-hook-replace (cdr hooks) mode name fn)))
            (and rest (cons (car hooks) rest))))))

(defun (add-paste-hook! mode name fn)
  "for a major or minor MODE, register named FN(kind data mime); #t consumes the paste"
  (declare (domain commands) (effects write))
  (let* ((mode-name (paste-mode-name mode))
         (replaced (paste-hook-replace *paste-hooks* mode-name name fn)))
    (set! *paste-hooks*
      (if replaced replaced (cons (list mode-name name fn) *paste-hooks*))))
  name)

(defun (remove-paste-hook! mode name)
  "remove a named paste handler"
  (declare (domain commands) (effects write))
  (let ((mode-name (paste-mode-name mode)))
    (set! *paste-hooks*
      (remove
        (lambda (entry)
          (and (equal? (car entry) mode-name)
               (equal? (cadr entry) name)))
        *paste-hooks*)))
  name)

(define (paste-mode-active? buf mode)
  ;; a derived major mode keeps the hooks of the mode it is built from
  (or (buffer-derived-mode? buf mode)
      (minor-mode-on? buf mode)))

(define (run-paste-hooks! kind data mime)
  (let ((buf (current-buffer)))
    (let loop ((hooks *paste-hooks*))
      (cond ((null? hooks) #f)
            ((and (paste-mode-active? buf (car (car hooks)))
                  ((car (cdr (cdr (car hooks)))) kind data mime))
             #t)
            (else (loop (cdr hooks)))))))

(define (clipboard-paste! text)
  (unless (run-paste-hooks! "text" text "text/plain")
    (kill-push! text)
    ;; System paste follows the ordinary editor rule: replace the active
    ;; region, then leave point active rather than continuing selection mode.
    (when (mark) (delete-region!))
    (insert! text)
    (set-mark! #f)
    ;; A prompt is an ordinary buffer, so the text went into it. Only the key
    ;; path tells the prompt what its buffer now says, and a paste arrives off
    ;; that path, so say it here and let the prompt's live filter run.
    (when (minibuffer-active?)
      (minibuffer-change! (buffer-text (minibuffer-buffer))))))

(define (clipboard-image-paste! data mime)
  (unless (run-paste-hooks! "image" data mime)
    (message "No paste hook handled this image")))

;; Cmd-C with no native selection (S12, dup #26): the region when one
;; exists — pushed to the kill ring, Emacs interprogram-cut — else the
;; newest kill
(define (clipboard-copy)
  (let* ((bounds (region-action-bounds))
         (text (buffer-substring (car bounds) (cadr bounds))))
    (if (equal? text "")
        (kill-top)
        (begin (kill-push! text) text))))

;;; Copy, cut and paste on an editable surface name source text, and the
;;; rows the browser draws are not the source: a fold hides lines, a fold
;;; marker and a card add characters. The browser sends its selection as
;;; bytes FROM..TO, and the text is worked out here. No range (-1, or a
;;; text version the browser no longer shows) means the region.

(define (clipboard--bounds from to)
  (let ((buf (current-buffer)))
    (if (and (integer? from) (integer? to) (<= 0 from) (< from to) (<= to (buffer-size buf)))
        (region-lift-bounds buf from to)
        (region-action-bounds))))

(define (clipboard-copy-range from to)
  (let* ((bounds (clipboard--bounds from to))
         (text (buffer-substring (car bounds) (cadr bounds))))
    (unless (equal? text "") (kill-push! text))
    text))

;; the text that went, "" when there was nothing to cut
(define (clipboard-cut-range from to)
  (let* ((bounds (clipboard--bounds from to))
         (s (car bounds)) (e (cadr bounds)))
    (if (< s e)
        (let ((text (buffer-substring s e)))
          (kill-region-1 s e)
          text)
        "")))

;; TEXT over the browser's selection. A caret (FROM = TO) says there is no
;; selection, so a mark the server still holds is not one to paste over.
(define (clipboard-paste-range! text from to)
  (let ((buf (current-buffer)))
    (cond
      ((and (integer? from) (integer? to) (<= 0 from) (< from to) (<= to (buffer-size buf)))
       (let ((bounds (region-lift-bounds buf from to)))
         (goto-char! (car bounds))
         (set-mark! (cadr bounds))))
      ((and (integer? from) (integer? to) (<= 0 from) (= from to))
       (set-mark! #f)))
    (clipboard-paste! text)))



;;; --- buffer search ---------------------------------------------------------
;; Both scan a window and widen it by 4 when it holds no answer, so a large
;; buffer costs what the window costs: each regexp call checks its whole
;; subject, and backward used to list every match in the buffer.
(define (search--check who q from)
  (unless (and (string? q) (integer? from))
    (error (string-append "(" who " Q FROM) searches the current buffer: Q is a string, FROM a byte offset; got")
           q from)))

(define (search--last-before matches from)
  (let loop ((ms matches) (best #f))
    (if (or (null? ms) (>= (caar ms) from)) best (loop (cdr ms) (car ms)))))

(define search--window 65536)

;; A folded query matches the same text in either case, but the regexp
;; engine scans a 5 MB buffer for seconds when the first letter is an ASCII
;; capital, and in milliseconds when it is small. UTF-8 never holds the
;; bytes A-Z inside a longer character.
(define (search--ascii-downcase s)
  (bytes->string (map (lambda (b) (if (and (>= b 65) (<= b 90)) (+ b 32) b)) (string-bytes s))))

(defun (buffer-search q from &optional fold)
  "search forward from byte FROM; return (START END) or #f. FOLD true ignores case."
  (declare (domain editing) (effects read))
  (search--check "buffer-search" q from)
  (let* ((text (buffer-text (current-buffer)))
         (size (string-byte-length text)))
    (cond ((>= from size) #f)
          ((eq? fold #t)
           ;; a folded character can take up to 4 bytes, so a match that
           ;; starts ROOM before the window end is whole
           (let ((pat (regexp-quote (search--ascii-downcase q)))
                 (room (* 4 (string-byte-length q))))
             (let loop ((w search--window))
               (let* ((end (min size (+ from w room)))
                      (m (re-find pat (substring-bytes text from end) 0 "iu")))
                 (cond ((and m (or (= end size) (<= (+ (car m) room) (- end from))))
                        (list (+ from (car m)) (+ from (cadr m))))
                       ((= end size) #f)
                       (else (loop (* w 4))))))))
          (else (let ((s (string-index text q from)))
                  (and s (list s (+ s (string-byte-length q)))))))))

(defun (buffer-search-backward q from &optional fold)
  "search backward from byte FROM; return (START END) or #f. FOLD true ignores case."
  (declare (domain editing) (effects read))
  (search--check "buffer-search-backward" q from)
  (let* ((text (buffer-text (current-buffer)))
         (fold? (eq? fold #t))
         (pat (regexp-quote (if fold? (search--ascii-downcase q) q)))
         (flags (if fold? "iu" ""))
         (size (string-byte-length text))
         ;; the scan stops where a match would have to start at FROM or later
         (scope (max 0 (min size (+ from -1 (* (if fold? 4 1) (string-byte-length q))))))
         ;; a window starts at a line start, where a scan from 0 meets no
         ;; match in progress, so it counts the same matches; a query with
         ;; a newline scans from 0
         (lines? (not (string-contains? q "\n"))))
    (define (scan start)
      (let ((m (search--last-before (re-find* pat (substring-bytes text start scope) flags)
                                    (- from start))))
        (and m (list (+ start (car m)) (+ start (cadr m))))))
    (and (> scope 0)
         (let loop ((w search--window))
           (let* ((nl (and lines? (< w scope) (string-index text "\n" (- scope w))))
                  (start (if (and nl (< (+ nl 1) scope)) (+ nl 1) 0)))
             (or (scan start) (and (> start 0) (loop (* w 4)))))))))


;;; --- jit-lock ------------------------------------------------------------------
;; Emacs jit-lock. Display asks for faces on the lines it builds and on
;; no other lines. The buffer marks the text it handed out with the
;; `fontified` text property, and an edit takes the mark off only the
;; lines it touches. Each function on fontification-functions gets
;; (BUF START END), byte positions on whole lines, and paints that range
;; with overlay-set-range!. A buffer that no window shows costs nothing.
;;
;; The positions hold at one buffer version. An edit before the paint
;; moves the bytes, so a painter reads buffer-version before it reads the
;; text and passes it to overlay-set-range!. The buffer then drops a late
;; paint, takes the mark off that paint's text where it is now, and asks
;; for that text again. The runner drops a range that is late already.
;;
;; `fontified` is not sticky: text typed at the end of a marked span takes
;; no mark, so the next draw fontifies it.
(text-property-default-nonsticky! 'fontified #t)

(domain! 'faces)
(effects! '(write))

(define (jit-lock--fontify buf start end &optional version)
  (when (buffer-exists? buf)
    (if (and version (not (= version (buffer-version buf))))
        (jit-lock-refontify! buf)
        (with-current-buffer buf
          (lambda () (run-hook-with-args 'fontification-functions buf start end))))))

(defun (jit-lock-register! fn)
  "call FN with (BUF START END) for each range a window draws, once per edit of that range"
  (declare (domain system) (effects write))
  (add-hook! 'fontification-functions fn #t)
  (jit-lock-enable! #t)
  fn)

(defun (jit-lock-unregister! fn)
  "stop calling FN for drawn ranges"
  (declare (domain system) (effects write))
  (remove-hook! 'fontification-functions fn)
  (jit-lock-enable! (pair? (hook--global 'fontification-functions)))
  fn)

(defun (jit-lock-refontify-all!)
  "make every buffer fontify its drawn lines again"
  (declare (domain system) (effects write))
  (buffer-invalidate-all! 'jit-lock jit-lock-refontify!))

(public! 'jit-lock-refontify! "(jit-lock-refontify! BUF) — forget what BUF fontified; the next draw fontifies its lines again")
(public! 'overlay-set-range! "(overlay-set-range! BUF TAG START END RANGES [VERSION]) — replace TAG's overlays that start in START..END with (START END FACE) RANGES; #f and no change when BUF is past VERSION")


;; the prompt lives in its own file; it loads last, so every name its
;; forms call at load is bound
(require 'minibuffer)

(message "editor.scm loaded")
