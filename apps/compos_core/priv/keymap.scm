;;; keymap.scm --- keymaps, key dispatch, prefix maps, and default bindings.

(namespace! 'core)

;;; --- keymaps ------------------------------------------------------------------
;;; Keymaps are Scheme data. A keymap is a name, its own bindings and a
;;; parent. A binding maps a key sequence (a list of key strings) to a
;;; command name, or to (keymap NAME): a prefix key that leads to that
;;; keymap, as C-x leads to ctl-x-map in Emacs. A buffer's own map is the
;;; keymap named after the buffer; use-local-map! gives it the mode's map
;;; as its parent. A key resolves down this ladder:
;;;
;;;   the frame's overriding map (Transient, the prefix argument's map);
;;;     locked, an unbound key is undefined
;;;   the keymap of the thing at point (a block)
;;;   the buffer's minor-mode maps, first wins
;;;   the global minor-mode maps (cua-mode)
;;;   the buffer's own map, then its parents
;;;   the read-only map, when the buffer is read-only
;;;   the global map
;;;
;;; An exact hit anywhere wins over a prefix anywhere: Emacs's
;;; minor-mode-map-alist, local map and global map, in that order.
;;; Elixir keeps one call: the dispatcher asks key-binding-dispatch for a
;;; sequence and acts on the answer; the frame's overriding map and the
;;; pending prefix are dispatch state and stay with the frame.

(domain! 'keys)
(effects! '(write))

(define *keymaps* (if (boundp '*keymaps*) *keymaps* '()))  ; NAME -> (BINDINGS PARENT)
;; NAME -> (PREFIXES LEADS): every proper prefix of a bound key, and the
;; bindings whose value is a keymap, longest key first. Built on the
;; first lookup after a change, so a key resolves with builtins alone.
(define *keymap-index* (if (boundp '*keymap-index*) *keymap-index* '()))
(define *global-minor-maps* (if (boundp '*global-minor-maps*) *global-minor-maps* '()))
(define *buffer-key-facts* (if (boundp '*buffer-key-facts*) *buffer-key-facts* '()))  ; BUF -> (minor-maps LIST at-point-map NAME remaps ALIST)
(define keymap--minibuf " *minibuf*")
(define keymap--read-only " *read-only*")
;; the map of the movement state: in force while BUF is not in the editing
;; state, after the buffer's mode map
(define keymap--movement "movement-state-map")

;; any frame's minibuffer buffer shares one local keymap
(define (keymap--key name)
  (let ((n (if (symbol? name) (symbol->string name) name)))
    (if (and (string? n) (string-prefix? " *minibuf" n)) keymap--minibuf n)))

(define (keymap--seq seq)
  (cond ((string? seq) (filter (lambda (k) (not (equal? k ""))) (string-split seq " ")))
        ((null? seq) '())
        ((pair? seq) (map (lambda (k) (if (symbol? k) (symbol->string k) k)) seq))
        ((symbol? seq) (list (symbol->string seq)))
        (else (list seq))))

;; a binding's value: a command name, or (keymap NAME)
(define (keymap--prefix-value? v) (and (pair? v) (equal? (car v) 'keymap)))
(define (keymap--value v)
  (if (keymap--prefix-value? v) (list 'keymap (keymap--key (cadr v))) v))

(define (keymap--entry name) (alist-get *keymaps* (keymap--key name)))

;; every write bumps the generation; a cached ladder is good while it holds
(define *keymap-generation* (if (boundp '*keymap-generation*) *keymap-generation* 0))
(define *keymap-memo* (if (boundp '*keymap-memo*) *keymap-memo* '()))  ; (BUF OVER SEQ GENERATION) -> answer
(define *keymap-flat* (if (boundp '*keymap-flat*) *keymap-flat* '()))  ; KEY -> (GENERATION ROWS INDEX)
(define *keymap-ladders* (if (boundp '*keymap-ladders*) *keymap-ladders* '()))  ; BUF -> (GENERATION READ-ONLY? LADDER)
(define (keymap--changed!)
  (set! *keymap-generation* (+ *keymap-generation* 1))
  (set! *keymap-ladders* '())
  (set! *keymap-memo* '())
  (set! *keymap-flat* '()))

(define (keymap--put! name bindings parent)
  (keymap--changed!)
  (set! *keymap-index* (alist-delete *keymap-index* (keymap--key name)))
  (set! *keymaps* (alist-put *keymaps* (keymap--key name) (list bindings parent))))

;; the proper prefixes of KEYS: (C-x 4 f) has (C-x) and (C-x 4)
(define (keymap--prefixes-of keys)
  (let loop ((n 1) (out '()))
    (if (>= n (length keys)) out (loop (+ n 1) (cons (take keys n) out)))))

(define (keymap--index name)
  (let ((key (keymap--key name)))
    (or (alist-get *keymap-index* key)
        (let* ((bindings (keymap--bindings key))
               (prefixes (fold (lambda (acc e) (append (keymap--prefixes-of (car e)) acc)) '() bindings))
               (leads (keymap--by-length-desc
                        (filter (lambda (e) (keymap--prefix-value? (cadr e))) bindings)))
               (index (list prefixes leads)))
          (set! *keymap-index* (alist-put *keymap-index* key index))
          index))))

(define (keymap--bindings name)
  (let ((e (keymap--entry name))) (if e (car e) '())))

(define (keymap--update! name fn)
  (let* ((e (or (keymap--entry name) (list '() #f))))
    (keymap--put! name (fn (car e)) (cadr e))))

;; NAME's bindings and its parents', nearest first; a parent loop ends
(define (keymap--chain name)
  (let loop ((n (and name (keymap--key name))) (seen '()) (acc '()))
    (let ((e (and n (not (member n seen)) (keymap--entry n))))
      (if (not e)
          (reverse acc)
          (loop (cadr e) (cons n seen) (cons (list n (car e)) acc))))))

(define (keymap--facts buf) (or (alist-get *buffer-key-facts* (keymap--key buf)) '()))
(define (keymap--fact buf key)
  (let ((f (keymap--facts buf))) (and (pair? f) (plist-get f key))))
(define (keymap--fact! buf key val)
  (keymap--changed!)
  (set! *buffer-key-facts*
    (alist-put *buffer-key-facts* (keymap--key buf) (plist-put (keymap--facts buf) key val))))

;; the (NAME BINDINGS) that answer for BUF, in precedence order; the
;; ladder is kept per buffer until the next keymap write
(define (keymap--ladder buf read-only? &optional movement?)
  (let* ((key (keymap--key buf))
         (kept (alist-get *keymap-ladders* key))
         (state (list read-only? (and movement? #t))))
    (if (and kept (equal? (car kept) *keymap-generation*) (equal? (cadr kept) state))
        (caddr kept)
        (let* ((minor (append (or (keymap--fact buf 'minor-maps) '()) *global-minor-maps*))
               (at (keymap--fact buf 'at-point-map))
               (ladder (append (if at (keymap--chain at) '())
                               (apply append (map keymap--chain minor))
                               (keymap--chain key)
                               (if read-only? (keymap--chain keymap--read-only) '())
                               (if movement? (keymap--chain keymap--movement) '())
                               (keymap--chain "global"))))
          (set! *keymap-ladders*
            (alist-put *keymap-ladders* key (list *keymap-generation* state ladder)))
          ladder))))

;; SEQ is a proper prefix of KEYS
(define (keymap--proper-prefix? seq keys)
  (and (< (length seq) (length keys)) (equal? seq (take keys (length seq)))))

;; (NAME VALUE) of the exact binding for SEQ, nearest map first, or #f
(define (keymap--exact ladder seq)
  (let loop ((ms ladder))
    (if (null? ms)
        #f
        (let ((hit (assoc seq (cadr (car ms)))))
          (if hit (list (car (car ms)) (cadr hit)) (loop (cdr ms)))))))

;; longest key first
(define (keymap--by-length-desc entries)
  (let loop ((rest entries) (out '()))
    (if (null? rest)
        out
        (loop (cdr rest)
              (let ins ((ys out))
                (cond ((null? ys) (list (car rest)))
                      ((> (length (car (car rest))) (length (car (car ys)))) (cons (car rest) ys))
                      (else (cons (car ys) (ins (cdr ys))))))))))

;; (command NAME MAP), prefix, or none
(define (keymap--resolve ladder seq)
  (let ((exact (keymap--exact ladder seq)))
    (cond ((and exact (keymap--prefix-value? (cadr exact))) 'prefix)
          (exact (list 'command (cadr exact) (car exact)))
          (else (keymap--resolve-through ladder seq)))))

;; the keymap-valued bindings whose key is a proper prefix of SEQ, nearest
;; map first, longest key first; the rest of SEQ resolves in that keymap
(define (keymap--resolve-through ladder seq)
  (if (null? seq)
      ;; the empty sequence is a prefix of every binding
      (if (let loop ((ms ladder)) (and (pair? ms) (or (pair? (cadr (car ms))) (loop (cdr ms)))))
          'prefix
          'none)
      (keymap--resolve-through* ladder seq)))

(define (keymap--resolve-through* ladder seq)
  (let ((hit
          (let loop ((ms ladder))
            (if (null? ms)
                #f
                (let ((found
                        (let try ((ps (cadr (keymap--index (car (car ms))))))
                          (cond ((null? ps) #f)
                                ((not (keymap--proper-prefix? (car (car ps)) seq)) (try (cdr ps)))
                                (else
                                  (let ((r (keymap--resolve
                                             (keymap--chain (cadr (cadr (car ps))))
                                             (list-tail seq (length (car (car ps)))))))
                                    (if (equal? r 'none) (try (cdr ps)) r)))))))
                  (or found (loop (cdr ms))))))))
    (cond (hit hit)
          ((let loop ((ms ladder))
             (and (pair? ms)
                  (or (and (member seq (car (keymap--index (car (car ms))))) #t)
                      (loop (cdr ms)))))
           'prefix)
          (else 'none))))

;; every binding reachable from BINDINGS, the keys of a prefix keymap
;; joined under their prefix: what describe-bindings and where-is see.
;; Rows are (KEYS VALUE), KEYS a list; a prefix keymap's own row carries
;; "keymap:NAME".
(define (keymap--flatten bindings &optional prefix seen)
  (let ((prefix (or prefix '())) (seen (or seen '())))
    (apply append
      (map (lambda (e)
             (let ((keys (append prefix (car e))) (v (cadr e)))
               (if (keymap--prefix-value? v)
                   (let ((m (cadr v)))
                     (if (member m seen)
                         '()
                         (cons (list keys (string-append "keymap:" m))
                               (apply append
                                 (map (lambda (nb) (keymap--flatten (cadr nb) keys (cons m seen)))
                                      (keymap--chain m))))))
                   (list (list keys v)))))
           bindings))))

;; the buffer's command remaps applied to a resolved command (Emacs
;; [remap COMMAND]): every key bound to FROM runs TO in this buffer
(define (keymap--remap buf name)
  (let ((r (assoc name (or (keymap--fact buf 'remaps) '()))))
    (if r (cadr r) name)))

;; the map NAME answers SEQ: it binds SEQ or a key that leads to SEQ, as a
;; prefix map bound on SPC leads to SPC f
(define (keymap--answers? name seq)
  (let ((bs (keymap--bindings name)))
    (or (member seq (car (keymap--index name)))
        (let loop ((n 1))
          (cond ((> n (length seq)) #f)
                ((assoc (take seq n) bs) #t)
                (else (loop (+ n 1))))))))

(define (keymap--read-only-hit? buf seq)
  (and (keymap--answers? keymap--read-only seq)
       (buffer-exists? buf)
       (buffer-read-only? buf)))

;; BUF is in the movement state: it exists and is not in the editing state
(define (keymap--movement? buf)
  (and (string? buf) (buffer-exists? buf) (not (editing-state? buf))))

(define (keymap--movement-hit? buf seq)
  (and (keymap--answers? keymap--movement seq) (keymap--movement? buf)))

;; the buffer a key acts on: the frame's minibuffer while a prompt is
;; up, else the buffer of the selected window. Not the current buffer:
;; an eval runs in a context buffer of its own, and a key never does.
;; key-context answers it with the overriding map in one editor call.
(define (keymap--frame-buffer) (car (key-context)))

;; the frame's ladder for SEQ: the overriding map OVER ((KEYMAP LOCK?) or
;; #f) first, and alone when it is locked
(define (keymap--frame-ladder buf over seq)
  (let ((base (lambda () (keymap--ladder buf (keymap--read-only-hit? buf seq) (keymap--movement-hit? buf seq)))))
    (cond ((not over) (base))
          ((cadr over) (keymap--chain (car over)))
          (else (append (keymap--chain (car over)) (base))))))

;; a resolved sequence is kept per buffer, overriding map and keymap
;; generation: the second press of a key is one table hit
(define (keymap--lookup-here seq)
  ;; a buffer whose mode setup never ran in this daemon run has none of
  ;; its keys: run the restore first, so the lookup reads its maps
  (let ((owed (car (key-context))))
    (when (runtime-owed? owed) (restore-buffer-runtime! owed)))
  (let* ((ctx (key-context))
         (buf (car ctx))
         (memo-key (list (keymap--key buf) (cadr ctx) seq *keymap-generation*))
         (kept (assoc memo-key *keymap-memo*)))
    (if kept
        (cadr kept)
        (let* ((r (keymap--resolve (keymap--frame-ladder buf (cadr ctx) seq) seq))
               (answer (if (and (pair? r) (equal? (car r) 'command))
                           (list 'command (keymap--remap buf (cadr r)) (caddr r))
                           r)))
          ;; a bounded memo: the newest 400 answers
          (set! *keymap-memo* (take (cons (list memo-key answer) *keymap-memo*) 400))
          answer))))

;; modifier order in a key spec: s- C- M- BASE
(define (keymap--add-meta key)
  (let* ((sup (if (string-prefix? "s-" key) "s-" ""))
         (k1 (if (equal? sup "") key (substring key 2 (string-length key))))
         (ctl (if (string-prefix? "C-" k1) "C-" ""))
         (k2 (if (equal? ctl "") k1 (substring k1 2 (string-length k1)))))
    (if (string-prefix? "M-" k2) key (string-append sup ctl "M-" k2))))

;; ESC is Meta when nothing binds it directly (Emacs: ESC x runs M-x): a
;; sequence ending in ESC k asks again for M-k
(define (keymap--esc-meta seq)
  (let ((r (reverse seq)))
    (and (pair? r) (pair? (cdr r)) (equal? (cadr r) "ESC")
         (not (equal? (car r) "ESC"))
         (reverse (cons (keymap--add-meta (car r)) (cddr r))))))

(effects! '(read))
(public! 'key-binding-dispatch
  "(key-binding-dispatch SEQ) — the dispatcher's one lookup: (\"command\" NAME), (\"prefix\") or (\"none\") for the key sequence SEQ in the frame's buffer; an unbound ESC cancels the prefix before it; an unbound one runs the buffer's 'undefined-key-command when it has one")
(define (key-binding-dispatch seq)
  (let* ((seq (keymap--seq seq))
         (answer (lambda (r)
                   (cond ((equal? r 'prefix) (list "prefix"))
                         ((and (pair? r) (equal? (car r) 'command)) (list "command" (cadr r)))
                         (else (list "none")))))
         (r (keymap--lookup-here seq)))
    (cond ((and (pair? r)
                (equal? (car r) 'command)
                (equal? (cadr r) "self-insert-command")
                (boundp 'detail-forward-dispatch)
                (detail-forward-dispatch seq)))
          ((not (equal? r 'none)) (answer r))
          ;; ESC after a prefix cancels it, as C-g would; ESC that starts a
          ;; sequence is Meta (ESC f runs M-f)
          ((and (pair? seq) (pair? (cdr seq)) (equal? (car (reverse seq)) "ESC")) (list "command" "keyboard-quit"))
          ;; a lone unbound ESC pends as Meta for the next key
          ((and (pair? seq) (null? (cdr seq)) (equal? (car seq) "ESC")) (list "prefix"))
          ((keymap--esc-meta seq) (answer (keymap--lookup-here (keymap--esc-meta seq))))
          ((and (boundp 'detail-forward-dispatch) (detail-forward-dispatch seq)))
          (else (keymap--undefined)))))

;; A buffer can take the keys no map binds: its 'undefined-key-command runs,
;; and reads the sequence from last-keys. A terminal sends them to its
;; program. A locked overriding map (Transient) keeps its keys undefined.
(define (keymap--undefined)
  (let* ((ctx (key-context))
         (over (cadr ctx))
         (cmd (and (not (and (pair? over) (pair? (cdr over)) (cadr over)))
                   (car ctx)
                   (buffer-local-value 'undefined-key-command (car ctx)))))
    (if (string? cmd) (list "command" cmd) (list "none"))))

(public! 'key-binding
  "(key-binding SEQ) — the command SEQ runs in this buffer: a name, 'prefix, or #f. SEQ is a list of keys or a string.")

;;; --- the frame's key facts ----------------------------------------------------
;; The frame keeps what the key loop needs between keys; frame--get and
;; frame--put! read and write one fact, and #f is unset.

(define (last-command) (or (frame--get 'last-command) ""))
(public! 'last-command "(last-command) — return the name of the last command that ran.")

(define (this-command) (or (frame--get 'this-command) ""))
(public! 'this-command "(this-command) — the name of the command now running; \"\" outside a command.")

(define (last-keys) (or (frame--get 'last-keys) '()))
(public! 'last-keys "(last-keys) — return the key sequence whose keymap lookup ran the current command.")

(define (current-prefix-arg) (frame--get 'prefix-arg))
(public! 'current-prefix-arg "(current-prefix-arg) — return this frame's raw one-shot prefix argument, or #f.")

(effects! '(write))
(define (set-this-command! name) (frame--put! 'this-command name))
(public! 'set-this-command! "(set-this-command! NAME) — what the next command sees as last-command; yank-pop sets \"yank\".")

(define (set-prefix-arg! arg) (frame--put! 'prefix-arg arg))
(public! 'set-prefix-arg! "(set-prefix-arg! VALUE) — set this frame's raw one-shot prefix argument; #f clears it.")

(define (capture-key! command) (frame--put! 'key-capture command))
(public! 'capture-key! "(capture-key! COMMAND) — the next key sequence runs COMMAND instead of its own binding; COMMAND reads it with (last-keys). #f disarms.")

(define (set-echo! text) (frame--put! 'echo (if (symbol? text) (symbol->string text) text)))
(public! 'set-echo! "(set-echo! TEXT) — set the echo area's text; an empty string clears it.")

(define (set-pending! seq)
  (frame--put! 'pending (if (list? seq) seq '()))
  (when (pair? seq) (run-hook-with-args 'pending-keys-hook seq)))
(public! 'set-pending! "(set-pending! SEQ) — set this frame's pending key prefix; a prefix runs pending-keys-hook with SEQ.")

(define (set-last-keys! seq) (frame--put! 'last-keys (if (list? seq) seq '())))
(public! 'set-last-keys! "(set-last-keys! SEQ) — record the key sequence whose lookup ran the current command.")
(effects! '(read))

;;; --- the key loop -------------------------------------------------------------
;; KeyDispatch hands every key event to (key-dispatch! KEY). What a key means
;; is here: the routing ladder, prefix accumulation, the prefix argument,
;; self-insert, and running a command as a key runs it. Elixir keeps only
;; the transport.

(define key-loop--named
  '("RET" "DEL" "TAB" "SPC" "ESC" "<delete>" "<left>" "<right>" "<up>" "<down>" "<home>" "<end>"))

(define key-loop--prefix-commands
  '("universal-argument" "digit-argument" "negative-argument"))

(define (key-loop--echo text) (set-echo! text))

;; one key-trace row per phase while trace-keys! collects (a job-local list,
;; newest first): the buffer, its point and size, and the chat mark locals
(define (key-loop--note phase name)
  (let ((rows (job-local 'key-trace)))
    (when rows
      (let* ((buf (current-buffer))
             (alive (buffer-exists? buf)))
        (job-local-set! 'key-trace
          (cons (list 'phase phase 'name name 'buffer buf
                      'point (if alive (buffer-point buf) 0)
                      'size (if alive (buffer-size buf) 0)
                      'mark (and alive (buffer-local-value 'agent-saved-mark buf))
                      'marker-bytes (and alive (buffer-local-value 'agent-marker-bytes buf)))
                rows))))))

(define (key-loop--printable? key)
  (and (not (member key key-loop--named))
       (not (string-prefix? "C-" key))
       (not (string-prefix? "M-" key))
       (= (string-length key) 1)))

(define (key-loop--prefix-text)
  (let ((raw (current-prefix-arg)))
    (cond ((and (pair? raw) (number? (car raw)))
           (string-append "C-u " (number->string (car raw))))
          ((number? raw) (number->string raw))
          ((equal? raw '-) "-")
          (else "C-u"))))

(define (key-loop--show-prefix) (key-loop--echo (key-loop--prefix-text)))

(define (key-loop--post-command)
  (when (boundp 'post-command!) (ignore-errors (lambda () (post-command!)))))

(define (key-loop--pre-command!)
  (when (boundp 'pre-command!) (ignore-errors (lambda () (pre-command!)))))

(define (key-loop--self-insert text prefix-arg)
  ;; while a prompt is up the letter is the prompt's. The frame redirects
  ;; current-buffer there, but a buffer a caller pinned with
  ;; with-current-buffer (a tool eval, a test) outranks the redirect, and
  ;; the first letters after M-x typed into the buffer underneath.
  (let ((pb (and (minibuffer-active?) (minibuffer-buffer))))
    (if (and pb (buffer-exists? pb) (not (equal? pb (current-buffer))))
        (with-current-buffer pb (lambda () (key-loop--self-insert-here text prefix-arg)))
        (key-loop--self-insert-here text prefix-arg))))

(define (key-loop--self-insert-here text prefix-arg)
  (let* ((count (prefix-numeric-value prefix-arg))
         (inserted (if (> count 0) (string-repeat text count) "")))
    (key-loop--note "self-insert" text)
    (set-this-command! "self-insert-command")
    (key-loop--pre-command!)
    (key-loop--note "pre-command" "pre-command!")
    ;; a printable key replaces an active region, as in Emacs
    (let ((region (region-text)))
      (when (and (string? region) (> (string-length region) 0))
        (let ((r (key-run-command "delete-backward-char")))
          (when (equal? (car r) 'ok) (key-loop--post-command)))))
    (if (ignore-errors (lambda () (insert! inserted)))
        (finish-command! "self-insert-command" #f)
        (begin
          (finish-command! "self-insert-command" #f)
          (key-loop--echo "Buffer is read-only")))
    (key-loop--post-command)
    (key-loop--note "after-command" "self-insert-command")))

(define (key-loop--run name)
  (set-this-command! name)
  (key-loop--pre-command!)
  (key-loop--note "pre-command" "pre-command!")
  (let* ((buf (current-buffer))
         (grouped (and (not (undo-exempt? name)) (buffer-exists? buf))))
    (when grouped
      (break-undo-chain!)
      (undo-group! buf #t))
    ;; one command is one undo step, and a command that changes the buffer
    ;; at all ends the run of undos that redo reverses
    (unwind-protect
      (lambda ()
        (key-loop--note "command" name)
        (let ((r (key-run-command name)))
          (if (equal? (car r) 'ok)
              (begin
                (key-loop--post-command)
                (let ((keep (if (member name key-loop--prefix-commands) #t #f)))
                  (finish-command! name keep)
                  (when keep (key-loop--show-prefix))))
              (begin
                (finish-command! name #f)
                (message (string-append name ": " (cadr r)) "error"))))
        (key-loop--note "after-command" name))
      (lambda ()
        (when (and grouped (buffer-exists? buf))
          (undo-group! buf #f))))))

;; THE lookup ladder: append the key to the pending prefix, look the sequence
;; up, and fall through. A command runs; a prefix accumulates and echoes; a
;; printable no map binds still inserts, so a mode that unbinds a letter does
;; not lose the letter. INSERT? #f (Transient) keeps an unbound printable
;; from inserting.
(define (key-loop--resolve-and-run key pending undefined prefix-arg insert?)
  (let* ((seq (append pending (list key)))
         (r (key-binding-dispatch seq)))
    (cond ((equal? r (list "command" "self-insert-command"))
           (set-pending! '())
           (set-last-keys! seq)
           (key-loop--self-insert (if (equal? key "SPC") " " key) prefix-arg))
          ((equal? (car r) "command")
           (set-pending! '())
           (set-last-keys! seq)
           (when (pair? pending) (key-loop--echo ""))
           (key-loop--run (cadr r)))
          ((equal? r (list "prefix"))
           (set-pending! seq)
           (key-loop--echo (string-append (string-join seq " ") "-")))
          (else
           (set-pending! '())
           (cond ((and insert? (null? pending) (equal? key "SPC"))
                  (key-loop--self-insert " " prefix-arg))
                 ((and insert? (null? pending) (key-loop--printable? key))
                  (key-loop--self-insert key prefix-arg))
                 (else (undefined seq)))))))

(define (key-loop--buffer-key key pending)
  (user-acted!)
  (key-loop--echo "")
  (key-loop--resolve-and-run
    key pending
    (lambda (seq)
      (set-prefix-arg! #f)
      (key-loop--echo (string-append (string-join seq " ") " is undefined")))
    (current-prefix-arg)
    #t))

;; Scheme owns the active Transient keymap and resolves the sequence. The
;; loop keeps the pending chord and invokes the command.
(define (key-loop--transient-key key pending)
  (user-acted!)
  (key-loop--echo "")
  (key-loop--resolve-and-run
    key pending
    (lambda (seq)
      (key-loop--echo (string-append (string-join seq " ") " is not a transient suffix")))
    #f
    #f))

;; The minibuffer is a buffer: keys go through the normal keymap machinery,
;; and any edit to its backing buffer fires the prompt's change handler.
(define (key-loop--minibuffer-key key pending)
  (if (equal? key "M-x")
      (let ((r (key-run-command "minibuffer-cancel")))
        (when (equal? (car r) 'ok) (key-loop--post-command)))
      (begin
        (key-loop--resolve-and-run key pending (lambda (seq) #t) #f #t)
        (ignore-errors (lambda () (minibuffer-sync-input!))))))

;; What the popup's keys MEAN is the popup's own map. An unbound printable
;; keeps narrowing; SPC ends the word, so it ends the completion and leaves
;; by the ordinary key path.
(define (key-loop--completion-key key pending)
  (if (equal? key "SPC")
      (begin
        (completion-dismiss!)
        (key-loop--buffer-key "SPC" pending))
      (let ((cmd (keymap-lookup " *completion*" (list key))))
        (cond ((equal? cmd "self-insert-command")
               (key-loop--self-insert key #f)
               (completion-requery!))
              ((string? cmd) (key-loop--run cmd))
              (else
               (completion-dismiss!)
               (key-loop--buffer-key key pending))))))

;; Scheme arms a one-shot key capture (describe-key does). The next complete
;; sequence runs the armed command instead, and that command reads the
;; sequence back with (last-keys).
(define (key-loop--capture-key key pending command)
  (user-acted!)
  (let* ((seq (append pending (list key)))
         (r (key-binding-dispatch seq)))
    (cond ((equal? r (list "prefix"))
           (set-pending! seq)
           (key-loop--echo (string-append (string-join seq " ") "-")))
          ((equal? r (list "none"))
           ;; the capture stays armed: the next key tries again
           (set-pending! '())
           (key-loop--echo (string-append (string-join seq " ") ": editor busy, key dropped")))
          (else
           (set-pending! '())
           (capture-key! #f)
           (set-last-keys! seq)
           (key-loop--echo "")
           (key-loop--run command)))))

(define (trace-keys! keys)
  (job-local-set! 'key-trace '(start))
  (unwind-protect
    (lambda ()
      (for-each (lambda (k) (key-dispatch! k))
                (cond ((string? keys) (list keys))
                      ((pair? keys) keys)
                      (else (list keys))))
      (reverse (filter pair? (job-local 'key-trace))))
    (lambda () (job-local-set! 'key-trace #f))))

(define *help-routed-context* #f)

(define (key-loop--help-everywhere! state pending)
  (let* ((mb (and (plist-get state 'minibuffer) (ignore-errors (lambda () (minibuffer-state)))))
         (tr (and (plist-get state 'transient) (boundp 'transient--active) (transient--active)))
         (surface (cond (mb 'minibuffer)
                        ((plist-get state 'completion) 'completion)
                        (tr 'transient)
                        ((pair? pending) 'prefix)
                        (else 'buffer))))
    (set! *help-routed-context*
          (list 'surface surface
                'pending pending
                'prompt (and mb (plist-get mb 'prompt))
                'input (and mb (plist-get mb 'input))
                'transient (and tr (if (pair? tr) (plist-get tr 'name) #f))))
    (set-pending! '())
    (when (plist-get state 'completion) (ignore-errors (lambda () (completion-dismiss!))))
    (when tr (ignore-errors (lambda () (run-command "transient-quit-all"))))
    (when mb (ignore-errors (lambda () (minibuffer-cancel!))))
    (let ((cmd (if (command-fn "help-guide") "help-guide" "contextual-help")))
      (key-loop--run cmd))))

(define (key-dispatch! key)
  (key-loop--note "key" key)
  (let* ((state (key-routing))
         (pending (plist-get state 'pending))
         (capture (plist-get state 'capture)))
    (cond (capture (key-loop--capture-key key pending capture))
          ((and (equal? key "M-?")
                (or (plist-get state 'minibuffer)
                    (plist-get state 'completion)
                    (plist-get state 'transient)
                    (pair? pending)))
           (key-loop--help-everywhere! state pending))
          ((plist-get state 'minibuffer) (key-loop--minibuffer-key key pending))
          ((plist-get state 'completion) (key-loop--completion-key key pending))
          ((plist-get state 'transient) (key-loop--transient-key key pending))
          (else (key-loop--buffer-key key pending)))))

(public! 'key-dispatch!
  "(key-dispatch! KEY) — dispatch one key event: route it to the key capture, the minibuffer, the completion popup, a Transient, or the buffer, then run what the key means")

(define (key-binding seq)
  (let ((r (keymap--lookup-here (keymap--seq seq))))
    (cond ((equal? r 'prefix) 'prefix)
          ((and (pair? r) (equal? (car r) 'command)) (cadr r))
          (else #f))))

(public! 'key-binding-source
  "(key-binding-source SEQ) — (COMMAND KEYMAP-NAME) for the binding SEQ resolves to here, 'prefix, or #f.")
(define (key-binding-source seq)
  (let ((r (keymap--lookup-here (keymap--seq seq))))
    (cond ((equal? r 'prefix) 'prefix)
          ((and (pair? r) (equal? (car r) 'command)) (list (cadr r) (caddr r)))
          (else #f))))

(public! 'keymap-lookup
  "(keymap-lookup KEYMAP SEQ) — what SEQ means in the named keymap and its parents: a name, 'prefix, or #f.")
(define (keymap-lookup name seq)
  (let ((r (keymap--resolve (keymap--chain name) (keymap--seq seq))))
    (cond ((equal? r 'prefix) 'prefix)
          ((and (pair? r) (equal? (car r) 'command)) (cadr r))
          (else #f))))

;;; --- the which-key rows: what a pending prefix can still become ---------------

(define keymap--modifier-order '("C" "M" "S" "s"))
(define keymap--shifted-printable
  '("!" "@" "#" "$" "%" "^" "&" "*" "(" ")" "_" "+" "{" "}" "|" ":" "\"" "<" ">" "?" "~"))

;; (MODIFIERS BASE): the explicit X- modifiers of KEY, and Shift when the
;; base is a shifted printable or an upper-case letter
(define (keymap--modifiers key)
  (let loop ((k key) (found '()))
    (if (and (>= (string-length k) 2)
             (equal? (substring k 1 2) "-")
             (member (substring k 0 1) keymap--modifier-order))
        (loop (substring k 2 (string-length k)) (cons (substring k 0 1) found))
        (let* ((shifted (and (= (string-length k) 1)
                             (or (member k keymap--shifted-printable)
                                 (not (equal? (string-downcase k) k)))))
               (mods (if shifted (cons "S" found) found)))
          (list (filter (lambda (m) (member m mods)) keymap--modifier-order) k)))))

(define (keymap--modifier-label mods)
  (if (null? mods)
      "Unmodified"
      (string-join (map (lambda (m)
                          (cond ((equal? m "C") "Control")
                                ((equal? m "M") "Meta")
                                ((equal? m "S") "Shift")
                                (else "Super")))
                        mods)
                   " + ")))

(define which-key--off-modes '())
(public! 'which-key-off-in-mode!
  "(which-key-off-in-mode! MODE) — the buffers of MODE, and of the modes derived from it, never show the which-key panel")
(define (which-key-off-in-mode! mode)
  (unless (member mode which-key--off-modes)
    (set! which-key--off-modes (cons mode which-key--off-modes)))
  mode)
(public! 'which-key-off?
  "(which-key-off? BUF) — #t when BUF shows no which-key panel: its buffer-local which-key-off, or a mode given to which-key-off-in-mode!")
(define (which-key-off? buf)
  (and buf
       (or (and (buffer-local-value 'which-key-off buf) #t)
           (let loop ((ms which-key--off-modes))
             (and (pair? ms) (or (buffer-derived-mode? buf (car ms)) (loop (cdr ms))))))))

(public! 'which-key-rows
  "(which-key-rows PENDING) — the keys the pending prefix PENDING can still complete to, as (KEY COMMAND MODIFIERS MODIFIER-LABEL) rows, unmodified keys first; none when which-key-off? is true of the buffer")
(public! 'which-key-groups
  "(which-key-groups PENDING) — the which-key panel for PENDING as (COUNT GROUPS), each group (LABEL MODIFIERS ((KEY COMMAND) ...)) in panel order; #f when no key completes it")
(define (which-key-rows pending)
  (let* ((pending (keymap--seq pending))
         (buf (keymap--frame-buffer))
         (rows (if (which-key-off? buf) '() (car (keymap--flat buf))))
         (under (filter (lambda (r) (keymap--proper-prefix? pending (car r))) rows))
         (items (map (lambda (r)
                       (let* ((keys (list-tail (car r) (length pending)))
                              (mb (keymap--modifiers (car keys)))
                              (mods (car mb)))
                         (list (string-join keys " ") (cadr r) mods (keymap--modifier-label mods)
                               ;; the sort key: unmodified first, then the label, then the base
                               (list (if (null? mods) 0 1) (keymap--modifier-label mods)
                                     (cons (string-downcase (cadr mb)) (cdr keys))
                                     (string-join keys " ")))))
                     under))
         (unique (let loop ((is items) (seen '()) (out '()))
                   (cond ((null? is) (reverse out))
                         ((member (car (car is)) seen) (loop (cdr is) seen out))
                         (else (loop (cdr is) (cons (car (car is)) seen) (cons (car is) out))))))
         (ordered (map cadr (sort (map (lambda (i) (list (list-ref i 4) i)) unique)))))
    (map (lambda (i) (take i 4)) ordered)))

;; the panel as it draws: the rows in their groups of one modifier set
(define (which-key--labelled pending row)
  ;; (KEY TEXT) for one panel row: TEXT is the buffer's own label for the
  ;; whole sequence when its 'which-key-labels has one, else the command.
  ;; A key that takes one of many things (a tab, a profile) names the thing
  (let* ((buf (car (key-context)))
         (labels (and buf (buffer-local-value 'which-key-labels buf)))
         (seq (string-append (if (string? pending) pending (string-join pending " ")) " " (car row)))
         (hit (and (pair? labels) (assoc seq labels))))
    (list (car row) (if hit (cadr hit) (or (command-label (cadr row)) (cadr row))))))

(define (which-key-groups pending)
  "(COUNT GROUPS) for PENDING: the which-key-rows in runs of one modifier set, each group (LABEL MODIFIERS ((KEY COMMAND) ...)); #f when there are none. COMMAND is the buffer's 'which-key-labels text for the sequence when it has one"
  (let loop ((rows (which-key-rows pending)) (n 0) (out '()))
    (cond ((null? rows)
           (and (> n 0)
                (list n (reverse (map (lambda (g) (list (car g) (cadr g) (reverse (caddr g)))) out)))))
          ((and (pair? out) (equal? (cadr (car out)) (caddr (car rows))))
           (let ((g (car out)))
             (loop (cdr rows) (+ n 1)
                   (cons (list (car g) (cadr g) (cons (which-key--labelled pending (car rows)) (caddr g))) (cdr out)))))
          (else
           (let ((r (car rows)))
             (loop (cdr rows) (+ n 1)
                   (cons (list (list-ref r 3) (caddr r) (list (which-key--labelled pending r))) out)))))))

;;; --- the API packages write keys with -----------------------------------------

(effects! '(write))
(public! 'define-keymap!
  "(define-keymap! NAME [PARENT]) — a named keymap; PARENT answers the keys NAME does not bind. A buffer's own map is the keymap named after the buffer.")
(define (define-keymap! name &optional parent)
  (let ((e (keymap--entry name)))
    (keymap--put! name (if e (car e) '())
                  (cond (parent (keymap--key parent))
                        (e (cadr e))
                        (else #f)))
    (keymap--key name)))

(public! 'define-key
  "(define-key KEYMAP SEQ COMMAND) — bind SEQ to COMMAND in the named keymap. COMMAND may be (keymap NAME): SEQ is then a prefix key that leads to that keymap.")
(define (define-key name seq command)
  (let ((r (keymap--update! name
             (lambda (b)
               (if command
                   (alist-put b (keymap--seq seq) (keymap--value command))
                   (alist-delete b (keymap--seq seq)))))))
    (cmd-keys--touched! name seq)
    r))

(public! 'keymap-unset!
  "(keymap-unset! KEYMAP SEQ) — drop the named keymap's own binding for SEQ.")
(define (keymap-unset! name seq)
  (let ((r (keymap--update! name (lambda (b) (alist-delete b (keymap--seq seq))))))
    (cmd-keys--touched! name seq)
    r))

(public! 'keymap-parent!
  "(keymap-parent! KEYMAP PARENT) — PARENT (or #f) answers the keys KEYMAP does not bind.")
(define (keymap-parent! name parent)
  (let ((e (or (keymap--entry name) (list '() #f))))
    (keymap--put! name (car e) (and parent (keymap--key parent)))))

(effects! '(read))
(public! 'keymap-parent "(keymap-parent KEYMAP) — the parent's name, or #f.")
(define (keymap-parent name)
  (let ((e (keymap--entry name))) (and e (cadr e))))

(public! 'keymap-bindings
  "(keymap-bindings KEYMAP) — ((KEYS COMMAND) ...), the keymap's own bindings, KEYS as one string; a prefix key's COMMAND reads \"keymap:NAME\".")
(define (keymap-bindings name)
  (keymap--rows
    (map (lambda (e)
           (list (car e)
                 (if (keymap--prefix-value? (cadr e))
                     (string-append "keymap:" (cadr (cadr e)))
                     (cadr e))))
         (keymap--bindings name))))

(public! 'keymap-names "(keymap-names) — every keymap the editor holds.")
(define (keymap-names) (map car *keymaps*))

(effects! '(write))
(defun (global-set-key seq command)
  "bind the key sequence SEQ to COMMAND globally."
  (declare (domain system) (effects write))
  (define-key "global" seq command))

(defun (global-unset-key seq)
  "remove the global binding for the key sequence SEQ."
  (declare (domain system) (effects write))
  (keymap-unset! "global" seq))

(public! 'use-local-map! "(use-local-map! BUF KEYMAP) — BUF's own map takes KEYMAP as its parent: the mode's map.")
(define (use-local-map! buf name) (keymap-parent! buf name))

(effects! '(read))
(public! 'buffer-local-map "(buffer-local-map BUF) — the parent of BUF's own map, or #f.")
(define (buffer-local-map buf) (keymap-parent buf))

(effects! '(write))
(public! 'clear-local-map! "(clear-local-map! BUF) — forget BUF's own bindings, parent, and remaps.")
(define (clear-local-map! buf)
  (keymap--changed!)
  (set! *keymaps* (alist-delete *keymaps* (keymap--key buf)))
  (keymap--fact! buf 'remaps '()))

(defun (local-set-key seq command)
  "bind SEQ to COMMAND in the current buffer."
  (declare (domain system) (effects write))
  (define-key (current-buffer) seq command))

(public! 'local-set-key* "(local-set-key* BUF SEQ COMMAND) — bind SEQ to COMMAND in buffer BUF.")
(define (local-set-key* buf seq command) (define-key buf seq command))

(public! 'local-unset-key* "(local-unset-key* BUF SEQ) — drop BUF's own binding for SEQ.")
(define (local-unset-key* buf seq) (keymap-unset! buf seq))

(defun (local-remap! from to)
  "in the current buffer, every key bound to FROM runs TO."
  (declare (domain system) (effects write))
  (local-remap*! (current-buffer) from to))

(defun (local-remap*! buf from to)
  "in buffer BUF, every key bound to FROM runs TO; #f removes the remap."
  (declare (domain system) (effects write))
  (let* ((cur (or (keymap--fact buf 'remaps) '()))
         (was (assoc from cur)))
    (cond ((not to)
           (when was (keymap--fact! buf 'remaps (alist-delete cur from))))
          ((and was (equal? (cadr was) to)) #f)
          (else (keymap--fact! buf 'remaps (alist-put cur from to))))))

(public! 'buffer-minor-maps!
  "(buffer-minor-maps! BUF NAMES) — the minor-mode keymaps in force in BUF, first wins, ahead of its own map.")
(define (buffer-minor-maps! buf names)
  (keymap--fact! buf 'minor-maps (map keymap--key names)))

(effects! '(read))
(public! 'buffer-minor-maps "(buffer-minor-maps BUF) — the minor-mode keymaps in force in BUF.")
(define (buffer-minor-maps buf) (or (keymap--fact buf 'minor-maps) '()))

(effects! '(write))
(public! 'global-minor-maps!
  "(global-minor-maps! NAMES) — the minor-mode keymaps in force in every buffer, after the buffer's own minor maps.")
(define (global-minor-maps! names)
  (keymap--changed!)
  (set! *global-minor-maps* (map keymap--key names))
  (cmd-keys-publish!))

(effects! '(read))
(public! 'global-minor-maps "(global-minor-maps) — the keymaps in force in every buffer.")
(define (global-minor-maps) *global-minor-maps*)

;; The browser keeps a Cmd chord unless a keymap binds it. app.js sends
;; a Cmd key only when its base rides the frame chrome as cmd-keys: s-P
;; gives P, s-k s-\\ gives k, C-s-<left> gives <left>. The maps that
;; count are the ones that can answer in some buffer: global, the global
;; minor maps, the editing-state maps and every major mode's map. A map
;; a global toggle puts in force, such as vscode-mode-map, counts only
;; while it is in force. Nothing publishes until the kernel has loaded
;; the editing-state maps (*cmd-keys-live*), and a publish that finds
;; the same keys sends nothing.
(define *cmd-keys-live* (if (boundp '*cmd-keys-live*) *cmd-keys-live* #f))
(define *cmd-keys-last* (if (boundp '*cmd-keys-last*) *cmd-keys-last* #f))

(define (cmd-keys--base key)
  (if (and (> (string-length key) 2)
           (member (substring key 0 2) '("C-" "M-" "S-" "s-")))
      (cmd-keys--base (substring key 2 (string-length key)))
      key))

;; a key that holds Cmd: s- among its modifiers
(define (cmd-keys--chord? key)
  (and (string? key)
       (> (string-length key) 2)
       (let ((m (substring key 0 2)))
         (cond ((equal? m "s-") #t)
               ((member m '("C-" "M-" "S-"))
                (cmd-keys--chord? (substring key 2 (string-length key))))
               (else #f)))))

(define (cmd-keys--counted? name)
  (or (equal? name "global")
      (and (member name *global-minor-maps*) #t)
      (and (member name *editing-state-maps*) #t)
      (and (string? name)
           (string-suffix? "-map" name)
           (eq? (mode-get (substring name 0 (- (string-length name) 4)) 'kind) 'major))))

(define (cmd-keys--maps)
  (append (list "global") *global-minor-maps* *editing-state-maps*
          (map mode-keymap (mode-names 'major))))

(define (cmd-keys--add rows out)
  (if (null? rows)
      out
      (let ((first (car (keymap--seq (car (car rows))))))
        (cmd-keys--add (cdr rows)
          (let ((base (cmd-keys--base first)))
            (if (and (cmd-keys--chord? first) (not (member base out)))
                (cons base out)
                out))))))

(effects! '(read))
(public! 'cmd-keys "(cmd-keys) — the base keys of the Cmd chords a keymap binds: global, the global minor maps, the editing-state maps and the major modes' maps; the browser hands these over")
(define (cmd-keys)
  (let loop ((maps (cmd-keys--maps)) (out '()))
    (if (null? maps)
        (reverse out)
        (loop (cdr maps) (cmd-keys--add (keymap-bindings (car maps)) out)))))

(effects! '(write display))
(public! 'cmd-keys-publish! "(cmd-keys-publish!) — send cmd-keys to every frame when they changed; the keymap writes call it")
(define (cmd-keys-publish!)
  (when *cmd-keys-live*
    (let ((keys (cmd-keys)))
      (unless (equal? keys *cmd-keys-last*)
        (set! *cmd-keys-last* keys)
        (frame-chrome-set! "cmd-keys" keys)))))

;; a write to map NAME at SEQ: publish when SEQ starts with a Cmd key in a
;; map that counts
(define (cmd-keys--touched! name seq)
  (when (and *cmd-keys-live*
             (let ((ks (keymap--seq seq))) (and (pair? ks) (cmd-keys--chord? (car ks))))
             (cmd-keys--counted? name))
    (cmd-keys-publish!)))

(effects! '(write))
(public! 'buffer-at-point-map!
  "(buffer-at-point-map! BUF KEYMAP) — the keymap of the thing at point in BUF (a block), ahead of the minor maps; #f clears it. Emacs's overlay keymap.")
(defun (buffer-at-point-map! buf name)
  "the keymap of the thing at point in BUF (a block), ahead of the minor maps; #f clears it. Emacs's overlay keymap."
  (declare (domain system) (effects write))
  (keymap--fact! buf 'at-point-map (and name (keymap--key name))))

(effects! '(read))
(public! 'buffer-at-point-map "(buffer-at-point-map BUF) — the keymap at point in BUF, or #f.")
(define (buffer-at-point-map buf) (keymap--fact buf 'at-point-map))

(public! 'buffer-keymaps
  "(buffer-keymaps BUF) — the keymap names that answer for BUF, in precedence order, \"global\" last.")
(define (buffer-keymaps buf)
  (map car (keymap--ladder buf (and (buffer-exists? buf) (buffer-read-only? buf)) (keymap--movement? buf))))

;; the flattened ladder of BUF (or the global map alone for #f), and
;; its reverse index COMMAND -> ((KEYS) ...), kept until the next keymap
;; write: M-x asks key-for-command once per command, and a flatten per
;; ask is a heap of garbage
(define (keymap--flat buf)
  (let* ((key (if (string? buf) (keymap--key buf) "global"))
         (kept (alist-get *keymap-flat* key)))
    (if (and kept (equal? (car kept) *keymap-generation*))
        (cdr kept)
        (let* ((ladder (if (string? buf)
                           (keymap--ladder buf (and (buffer-exists? buf) (buffer-read-only? buf)) (keymap--movement? buf))
                           (keymap--chain "global")))
               (rows (apply append (map (lambda (m) (keymap--flatten (cadr m))) ladder)))
               (index (fold (lambda (acc r)
                              (alist-put acc (cadr r) (cons (car r) (or (alist-get acc (cadr r)) '()))))
                            '() rows))
               ;; the tersest key of each command, found once per index:
               ;; key-for-command is one native lookup, not a sort per call
               (best (map (lambda (e)
                            (list (car e)
                                  (car (keymap--tersest
                                         (map (lambda (ks) (string-join ks " ")) (cadr e))))))
                          index))
               (entry (list *keymap-generation* rows index best)))
          (set! *keymap-flat* (alist-put *keymap-flat* key entry))
          (cdr entry)))))

;; every (KEYS COMMAND) of COMMAND across the ladder of BUF, or the global map alone
(define (keymap--keys-of command buf)
  (map (lambda (keys) (list keys command))
       (reverse (or (alist-get (cadr (keymap--flat buf)) command) '()))))

;; tersest first: the shortest spelling, then the alphabet
(define (keymap--tersest specs)
  (map cadr (sort (map (lambda (s) (list (list (string-length s) s) s)) specs))))

(public! 'where-is-internal
  "(where-is-internal COMMAND [BUF]) — every key sequence bound to COMMAND, tersest first.")
(define (where-is-internal command &optional buf)
  (let loop ((ks (keymap--tersest (map (lambda (r) (string-join (car r) " "))
                                       (keymap--keys-of command (or buf (current-buffer))))))
             (out '()))
    (cond ((null? ks) (reverse out))
          ((member (car ks) out) (loop (cdr ks) out))
          (else (loop (cdr ks) (cons (car ks) out))))))

(public! 'key-for-command
  "(key-for-command COMMAND [BUF]) — return the tersest key sequence bound to COMMAND, in BUF's keymap and the global one, or \"\".")
(defun (key-for-command command &optional buf)
  "return the tersest key sequence bound to COMMAND, in BUF's keymap and the global one, or \"\"."
  (declare (domain commands) (effects read))
  (or (alist-get (caddr (keymap--flat (or buf (current-buffer)))) command) ""))

;; ((KEYS COMMAND) ...) with the keys spelled as one string and a prefix
;; keymap as "keymap:NAME"
(define (keymap--rows rows)
  (map (lambda (r) (list (string-join (car r) " ") (cadr r))) rows))

(public! 'global-keys "(global-keys) — return ((KEYS COMMAND) ...) for every global key binding.")
(define (global-keys) (keymap--rows (keymap--flatten (keymap--bindings "global"))))

(public! 'local-keys
  "(local-keys BUF) — return ((KEYS COMMAND) ...) for every binding that answers in BUF besides the global ones; a nearer map wins.")
(define (local-keys buf)
  (let* ((ladder (filter (lambda (m) (not (equal? (car m) "global")))
                         (keymap--ladder buf (and (buffer-exists? buf) (buffer-read-only? buf)) (keymap--movement? buf))))
         (merged (fold (lambda (acc m)
                         (fold (lambda (acc r) (alist-put acc (car r) (cadr r))) acc (keymap--flatten (cadr m))))
                       '()
                       (reverse ladder))))
    (keymap--rows merged)))

(define-keymap! "global")

;; a renamed buffer keeps its own map and its facts under the new name
(define (keymap--buffer-renamed! old new)
  (let ((e (keymap--entry old)))
    (when e
      (keymap--changed!)
      (set! *keymaps* (alist-delete *keymaps* (keymap--key old)))
      (keymap--put! new (car e) (cadr e))))
  (let ((f (alist-get *buffer-key-facts* old)))
    (when f
      (set! *buffer-key-facts*
        (alist-put (alist-delete *buffer-key-facts* old) new f)))))
(add-hook! 'buffer-renamed-hook 'keymap--buffer-renamed!)

;; a killed buffer leaves no map and no facts behind; every minibuffer
;; shares one key, so a minibuffer kill keeps that map
(define (keymap--forget-buffer! buf)
  (let ((k (keymap--key buf)))
    (unless (equal? k keymap--minibuf)
      (keymap--changed!)
      (set! *keymaps* (alist-delete *keymaps* k))
      (set! *buffer-key-facts* (alist-delete *buffer-key-facts* k)))))


(domain! 'interaction)
(effects! '(write))

(define (prefix-numeric-value raw)
  (cond ((number? raw) raw)
        ((and (pair? raw) (number? (car raw))) (car raw))
        ((equal? raw '-) -1)
        (else 1)))

(define-command "universal-argument" "Start or multiply the next command's prefix argument"
  (lambda ()
    (run-hooks 'universal-argument-hook)
    (let ((raw (current-prefix-arg)))
      (set-prefix-arg!
        (cond ((number? raw) (list (* raw 4)))
              ((and (pair? raw) (number? (car raw))) (list (* (car raw) 4)))
              ((equal? raw '-) (list -4))
              (else (list 4)))))))

(define-command "digit-argument" "Add a digit to the next command's prefix argument"
  (lambda ()
    (run-hooks 'universal-argument-hook)
    (let* ((raw (current-prefix-arg))
           (key (car (reverse (last-keys))))
           ;; "1" after C-u, or "M-1" on its own: the digit is the last character
           (digit (string->number (substring key (- (string-length key) 1) (string-length key))))
           (negative? (or (equal? raw '-) (and (number? raw) (< raw 0))))
           (base (if (number? raw) (abs raw) 0))
           (value (+ (* base 10) digit)))
      (set-prefix-arg! (if negative? (- value) value)))))

(define-command "negative-argument" "Negate the next command's prefix argument"
  (lambda ()
    (run-hooks 'universal-argument-hook)
    (let ((raw (current-prefix-arg)))
      (set-prefix-arg!
        (cond ((number? raw) (- raw))
              ((equal? raw '-) 1)
              (else '-))))))

(undo-exempt! "universal-argument")
(undo-exempt! "digit-argument")
(undo-exempt! "negative-argument")

;; Emacs's universal-argument-map: while a prefix argument is pending, the
;; digits, - and C-u come from this map, the frame's overriding map until
;; the next command. Every prefix command arms it.
(define-keymap! "universal-argument-map")
(for-each (lambda (d) (define-key "universal-argument-map" d "digit-argument"))
          '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9"))
(define-key "universal-argument-map" "-" "negative-argument")
(define-key "universal-argument-map" "C-u" "universal-argument")

(define (universal-argument--arm!)
  (overriding-map! "universal-argument-map" #f #t))

(add-hook! 'universal-argument-hook 'universal-argument--arm!)

;; M-1 .. M-9, M-0 and M-- are the digit arguments, as in Emacs
(for-each (lambda (d) (global-set-key (string-append "M-" d) "digit-argument"))
          '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9"))
(global-set-key "M--" "negative-argument")

;;; --- the prefix keymaps -------------------------------------------------------
;;; A prefix key leads to a keymap, as C-x leads to ctl-x-map in Emacs: the
;;; binding's value is (keymap NAME), and the rest of the sequence resolves
;;; in that keymap. A package binds into the map its keys belong to and
;;; never writes the global map; the global map belongs to the user's
;;; init. The names are Emacs's where Emacs has them.

(defun (define-prefix-command name)
  "a keymap a prefix key leads to"
  (declare (domain commands) (effects write))
  (define-keymap! name)
  name)

;; (bind-prefix! MAP KEYS NAME): in MAP, KEYS leads to the keymap NAME
(defun (bind-prefix! map keys name)
  "in MAP (\"global\" for the global map), KEYS leads to the keymap NAME"
  (declare (domain commands) (effects write))
  (define-prefix-command name)
  (if (equal? map "global")
      (global-set-key keys (list 'keymap name))
      (define-key map keys (list 'keymap name))))

(bind-prefix! "global" "C-x" "ctl-x-map")
(bind-prefix! "global" "C-c" "mode-specific-map")
(bind-prefix! "global" "C-h" "help-map")
(bind-prefix! "global" "M-g" "goto-map")
(bind-prefix! "global" "M-s" "search-map")
(bind-prefix! "ctl-x-map" "r" "ctl-x-r-map")
(bind-prefix! "ctl-x-map" "4" "ctl-x-4-map")
(bind-prefix! "ctl-x-map" "p" "project-prefix-map")
(bind-prefix! "ctl-x-map" "v" "vc-prefix-map")
(bind-prefix! "ctl-x-map" "C-g" "buffer-group-map")
(bind-prefix! "mode-specific-map" "a" "agent-map")
(bind-prefix! "mode-specific-map" "!" "annotate-map")


(domain! 'unknown)
(effects! '(unknown))

;;; --- default keymap --------------------------------------------------------

;; Cmd-p is intent search; M-x remains literal command-name completion.
(global-set-key "s-p" "command-palette")
;; winner: any layout change is one keystroke from undone
(global-set-key "C-c <left>" "winner-previous")
(global-set-key "C-c <right>" "winner-next")
;; the modeline, expanded — also a click on the modeline's name
(global-set-key "C-x ?" "modeline-expand")

(global-set-key "C-f" "forward-char")
(global-set-key "C-b" "backward-char")
(global-set-key "C-n" "next-line")
(global-set-key "C-p" "previous-line")
(global-set-key "C-a" "beginning-of-line")
(global-set-key "C-e" "end-of-line")
(global-set-key "M-<" "beginning-of-buffer")
(global-set-key "M->" "end-of-buffer")
(global-set-key "<left>" "backward-char")
(global-set-key "<right>" "forward-char")
(global-set-key "<up>" "previous-line")
(global-set-key "<down>" "next-line")
(global-set-key "<home>" "beginning-of-line")
(global-set-key "<end>" "end-of-line")
;; word motion on the arrow chords, the Emacs default; a mode map may
;; take C-<right>/C-<left> for itself (paredit slurps with them)
(global-set-key "C-<right>" "forward-word")
(global-set-key "C-<left>" "backward-word")
(global-set-key "M-<right>" "forward-word")
(global-set-key "M-<left>" "backward-word")

(global-set-key "RET" "newline-or-send")
(global-set-key "DEL" "delete-backward-char")
(global-set-key "<delete>" "delete-char")
(global-set-key "C-d" "delete-char")
(global-set-key "C-k" "kill-line")
(global-set-key "C-y" "yank")
(global-set-key "C-/" "undo")
(global-set-key "C-x u" "undo")
(global-set-key "C-x h" "cua-select-all")
(global-set-key "s-a" "cua-select-all")
(global-set-key "C-?" "undo-redo")
(global-set-key "C-M-_" "undo-redo")
(global-set-key "C-q" "quoted-insert")
(global-set-key "C-x 8 RET" "insert-char")
(global-set-key "C-x i" "insert-file")
(global-set-key "C-g" "keyboard-quit")
(global-set-key "C-u" "universal-argument")
;; ESC quits, like C-g. Emacs makes a lone ESC the Meta prefix; here it
;; echoed "ESC-" and waited, and the user presses ESC to leave the editing
;; state of a buffer (layouts.ex editingAfterKey). Meta is the Option key.
;; Dispatch still translates an unbound ESC k to M-k in a map that leaves
;; ESC unbound.
(global-set-key "ESC" "keyboard-quit")

(global-set-key "M-f" "forward-word")
(global-set-key "M-b" "backward-word")
(global-set-key "M-d" "kill-word")
(global-set-key "M-DEL" "backward-kill-word")
(global-set-key "M-y" "yank-pop")
(global-set-key "TAB" "indent-for-tab")
(global-set-key "M-g g" "goto-line")
(global-set-key "M-g M-g" "goto-line")
(global-set-key "M-m" "back-to-indentation")
(global-set-key "C-c l" "copy-buffer-link")
(global-set-key "C-c C-v" "preview-mode")
(global-set-key "C-c C-a" "app-preview")
(global-set-key "C-c C-r" "app-reload")
(global-set-key "C-M-v" "scroll-other-window")
(global-set-key "C-M-S-v" "scroll-other-window-down")
;; The other window, without leaving this one: M-<down> and M-<up> scroll or
;; step anchors in the other window everywhere, and buffer modes leave them free.
(global-set-key "M-<down>" "scroll-other-window")
(global-set-key "M-<up>" "scroll-other-window-down")
(global-set-key "C-v" "scroll-up-command")
(global-set-key "M-v" "scroll-down-command")
(global-set-key "<next>" "scroll-up-command")
(global-set-key "<prior>" "scroll-down-command")
;; C-l is the LLM prefix: C-l l changes this chat's preset and tools in a
;; popup, C-l C-l opens the AI app: setup, prompts, connectors and models.
(global-set-key "C-l l" "vscode-llm")
(global-set-key "C-l C-l" "ai")
(global-set-key "C-M-i" "completion-at-point")
(global-set-key "M-/" "completion-at-point")
(global-set-key "C-M-f" "forward-sexp")
(global-set-key "C-M-b" "backward-sexp")
(global-set-key "C-M-u" "backward-up-list")
(global-set-key "C-M-d" "down-list")

(global-set-key "C-SPC" "set-mark-command")
;; macOS gives C-SPC to the input-source switch, so the mark has a second
;; key. Emacs' own M-SPC (cycle-spacing) is not bound here.
(global-set-key "M-SPC" "set-mark-command")
(global-set-key "C-w" "kill-region")
(global-set-key "M-w" "copy-region-as-kill")
(global-set-key "C-x C-x" "exchange-point-and-mark")
(global-set-key "C-x C-SPC" "pop-global-mark")
(global-set-key "C-s" "isearch-forward")
(global-set-key "C-r" "isearch-backward")
(global-set-key "M-%" "query-replace")

(global-set-key "C-x C-f" "find-file")
(global-set-key "C-x C-s" "save-buffer")
(global-set-key "C-x C-w" "write-file")
(global-set-key "C-x k" "kill-buffer")
(global-set-key "C-x n n" "narrow-to-region")
(global-set-key "C-x n N" "narrow-context-also")
(global-set-key "C-x n w" "widen")

(global-set-key "M-x" "execute-extended-command")
(global-set-key "M-:" "eval-expression")
(global-set-key "C-x C-e" "eval-last-sexp")

(global-set-key "C-x 2" "split-window-below")
(global-set-key "C-x 3" "split-window-right")
(global-set-key "C-x 0" "delete-window")
(global-set-key "C-x 1" "delete-other-windows")
(global-set-key "C-x e" "window-eat")
(global-set-key "C-x o" "other-window")
;; Layout selection has its own prefix; l retains the preview chooser.
(define-key "ctl-x-map" "l" "window-layout")
(for-each
  (lambda (binding) (define-key "layout-map" (car binding) (cadr binding)))
  '(("l" "window-layout")
    ("1" "window-layout-single")
    ("2" "window-layout-two-pane")
    ("=" "window-layout-halves")
    ("c" "window-layout-columns")
    ("+" "window-layout-two-chat")
    ;; the arrows walk the stack of this pane
    ("<right>" "layout-forward")
    ("<left>" "layout-backward")))
;; The arrows with Cmd or Shift are the pane motion keys (window.scm)
(global-set-key "C-x <left>" "previous-buffer")
(global-set-key "C-x <right>" "next-buffer")

