;;; runtime.scm --- commands, hooks, variables, loader, reload, and REPL.
;;;
;;; Core compos runtime mechanics shared by every package and mode.

(namespace! 'core)

;;; --- the landing buffer -------------------------------------------------------
;;; A window always shows a live buffer, and *scratch* is the last place to
;;; land. The core only names it: a new frame, a refill with nothing else
;;; alive, a layout pane whose buffer cannot start. Making it is policy,
;;; so it is here: at boot, and on each window change while a window names
;;; it and it is gone. A *scratch* the user killed and no window shows stays
;;; dead. raw-buffer-create: the boot runs this before buffer-create exists.

(define (scratch--heal!)
  (when (and (not (buffer-exists? "*scratch*"))
             (member "*scratch*" (map cadr (window-list-all))))
    (raw-buffer-create "*scratch*"))
  #t)

(scratch--heal!)


;;; --- interactive: how a command gets its arguments ----------------------------
;;; Emacs's (interactive "p"). A command may take arguments; the spec says
;;; where they come from when a key runs it, and command-call passes them
;;; when Scheme does. Codes: 'p the numeric prefix argument; 'P the raw one;
;;; 'r the region start and end, two arguments; 'b the current buffer; 'd
;;; point; 'm the mark or point; a string "sPrompt: " reads a string from
;;; the minibuffer ("n" a number, "f" a file, "b" a buffer name).
;;;
;;;   (define-command "next-line" "Move point down" (interactive 'p)
;;;     (lambda (n) ...))

(define (interactive &rest codes) (cons 'interactive codes))

(define (interactive-spec? x) (and (pair? x) (equal? (car x) 'interactive)))

(define (interactive--arg code k)
  (cond ((equal? code 'p) (k (prefix-numeric-value (current-prefix-arg))))
        ((equal? code 'P) (k (current-prefix-arg)))
        ((equal? code 'r) (k (list (region-beginning) (region-end))))
        ((equal? code 'b) (k (current-buffer)))
        ((equal? code 'd) (k (point)))
        ((equal? code 'm) (k (or (mark) (point))))
        ;; a procedure collects the arguments itself, as Emacs's
        ;; (interactive (list ...)): it hands K the list of them
        ((procedure? code) (code k))
        ((string? code)
         (let ((kind (substring code 0 1))
               (prompt (substring code 1 (string-length code))))
           (cond ((equal? kind "n")
                  (minibuffer-read prompt '()
                    (lambda (v) (k (let ((n (string->number v))) (if (number? n) n 0))))))
                 ((equal? kind "f") (read-file-name prompt k))
                 ((equal? kind "b") (minibuffer-read prompt (buffer-list) k))
                 (else (minibuffer-read prompt '() k)))))
        (else (k #f))))

;; the arguments collect left to right; a prompt is asynchronous, so the
;; rest of the collection is its continuation
(define (interactive--collect codes acc fn)
  (if (null? codes)
      (apply fn (reverse acc))
      (interactive--arg (car codes)
        (lambda (v)
          (interactive--collect (cdr codes)
                                (if (or (equal? (car codes) 'r) (procedure? (car codes)))
                                    (append (reverse v) acc)
                                    (cons v acc))
                                fn)))))

(define (call-interactively--spec spec fn)
  (interactive--collect (cdr spec) '() fn))

;; (define-command NAME [DOC] [SPEC] FN)
;;
;; A command lives in two places and no more: the Elixir command table,
;; which run-command and the keys reach, and the catalog, which carries
;; its doc and its spec. The closure in the table takes the arguments
;; command-call passes; with none it collects them from the spec.
;; Counts changes to the M-x command table; caches of command rows key on it.
;; A reload keeps the count, so a cache never meets an old number again.
(define *command-generation*
  (if (boundp '*command-generation*) *command-generation* 0))

(define *command-modes* (if (boundp '*command-modes*) *command-modes* '()))

;; A command is also a function of its name, as defun + (interactive) in
;; Emacs: (save-buffer) and (forward-char 3) run from code. A name that
;; already holds a function or a variable keeps it; the command stays in
;; the command table and command-call runs it. A reload rebinds only the
;; names define-command bound. Rows are (NAME CALLABLE ENTRY).
(define *command-functions*
  (if (boundp '*command-functions*) *command-functions* '()))

;; NAME -> the interactive spec define-command took. command-call reads it
;; here: the catalog is metadata, and a declared entry can lack the spec.
(define *command-specs*
  (if (boundp '*command-specs*) *command-specs* '()))

;; what a spec code gives a call from code that leaves the argument out:
;; no prefix, the current buffer, point, the region; a prompt has none
(define (interactive--code-default code)
  (cond ((equal? code 'p) (list 1))
        ((equal? code 'P) (list #f))
        ((equal? code 'b) (list (current-buffer)))
        ((equal? code 'd) (list (point)))
        ((equal? code 'm) (list (or (mark) (point))))
        ((equal? code 'r) (list (region-beginning) (region-end)))
        (else #f)))

;; the function a command's name calls: the arguments given go first,
;; the ones left out take their code's default, and never prompt
(define (command--callable name spec fn)
  (if (or (not spec) (null? (cdr spec)) (pair? (filter procedure? (cdr spec))))
      fn
      (lambda (&rest args)
        (let fill ((codes (cdr spec)) (given args) (acc '()))
          (let ((width (and (pair? codes) (if (equal? (car codes) 'r) 2 1))))
            (cond ((null? codes) (apply fn (append (reverse acc) given)))
                  ((>= (length given) width)
                   (fill (cdr codes) (list-tail given width)
                         (append (reverse (take-n given width)) acc)))
                  ((pair? given)
                   (error (string-append name ": the region needs two arguments")))
                  (else
                   (let ((d (interactive--code-default (car codes))))
                     (if d
                         (fill (cdr codes) '() (append (reverse d) acc))
                         (error (string-append name ": missing argument for "
                                               (if (string? (car codes)) (car codes) "spec"))))))))))))

(define (command--bind! name callable entry fn)
  ;; A name binds when it is free, when it holds this command's last
  ;; callable, or when it already holds the command's own function: the
  ;; function then is the command, one name and one thing. The row
  ;; remembers that function, so undefine-command gives the name back.
  (let* ((sym (string->symbol name))
         (row (assoc name *command-functions*))
         (adopted (if (and row (eq? (symbol-value sym) (cadr row)))
                      (and (pair? (cdddr row)) (cadddr row))
                      (and (boundp sym) (eq? (symbol-value sym) fn) fn))))
    (if (and (procedure? callable)
             (or (not (boundp sym))
                 (eq? (symbol-value sym) fn)
                 (and row (eq? (symbol-value sym) (cadr row)))))
        (begin
          (set-symbol-value! sym callable)
          (set! *command-functions*
                (cons (list name callable entry adopted)
                      (alist-delete *command-functions* name)))
          #t)
        #f)))

;; (commandp F): #t when F is a command name, a string or a symbol, or a
;; function define-command made, as Emacs's commandp
(define (commandp f)
  (cond ((string? f) (if (command-function f) #t #f))
        ((symbol? f) (commandp (symbol->string f)))
        ((procedure? f)
         (let loop ((rs *command-functions*))
           (cond ((null? rs) #f)
                 ((or (eq? (cadr (car rs)) f) (eq? (caddr (car rs)) f)) #t)
                 (else (loop (cdr rs))))))
        (else #f)))

;; (define-command NAME [DOC] [SPEC] FN ['modes '(MODE ...)]): 'modes
;; offers the command in M-x and the palette only in buffers of those
;; modes, as Emacs's (interactive nil MODE ...); without it, everywhere.
(defun (define-command name &rest args)
  "register an M-x command; DOC shows in M-x; 'modes offers it only in buffers of those modes, as Emacs's (interactive nil MODE ...)"
  (declare (domain commands) (effects write))
  (let* ((doc (if (and (pair? args) (string? (car args))) (car args) ""))
         (rest (if (and (pair? args) (string? (car args))) (cdr args) args))
         (spec0 (and (pair? rest) (interactive-spec? (car rest)) (car rest)))
         (fn0 (if spec0 (cadr rest) (car rest)))
         ;; a command defined again on the name's own callable keeps the
         ;; function it was made from, so a reload does not wrap it twice
         (fn (let ((row (assoc name *command-functions*)))
               (if (and row (eq? fn0 (cadr row)) (pair? (cdddr row)) (cadddr row))
                   (cadddr row)
                   fn0)))
         (opts (if spec0 (cddr rest) (cdr rest)))
         (modes (let ((m (memq 'modes opts))) (and m (pair? (cdr m)) (cadr m))))
         ;; 'public #t: offered everywhere when command-public-only is on
         (public (let ((m (memq 'public opts))) (and m (pair? (cdr m)) (cadr m))))
         ;; 'show PROC: run from M-x, the command hands the function's
         ;; answer to PROC, the echo a code caller does not want
         (show (let ((m (memq 'show opts))) (and m (pair? (cdr m)) (cadr m))))
         ;; 'label TEXT: the display name key panels show
         (label (let ((m (memq 'label opts))) (and m (pair? (cdr m)) (cadr m))))
         (spec (or spec0 (and show '(interactive))))
         (interactive-fn (if show (lambda (&rest args) (show (apply fn args))) fn))
         ;; A command with no spec is its own function: run-command calls
         ;; it with no arguments and describe-function shows its body. A
         ;; command with a spec is wrapped: run-command's empty call
         ;; collects the arguments, and command-call passes 'direct first
         ;; so the function runs as given.
         (entry (if spec
                    (lambda (&rest args)
                      (cond ((and (pair? args) (equal? (car args) 'direct))
                             (apply fn (cdr args)))
                            ((null? args) (call-interactively--spec spec interactive-fn))
                            (else (apply fn args))))
                    fn)))
    (if (> (string-length doc) 0)
        (define-command--raw name doc entry)
        (define-command--raw name entry))
    (set! *command-specs*
          (if spec
              (alist-put *command-specs* name spec)
              (alist-delete *command-specs* name)))
    (when modes
      (set! *command-modes* (alist-put *command-modes* name modes)))
    (when label (command-label! name label))
    (when (and public (not (member name *command-public*)))
      (set! *command-public* (cons name *command-public*)))
    (set! *command-generation* (+ *command-generation* 1))
    (let ((bound (command--bind! name (command--callable name spec fn) entry fn)))
      (catalog-register! 'command name doc
        'use (string-append "(run-command \"" name "\")")
        'spec (and spec (map (lambda (c) (if (procedure? c) 'list c)) spec))
        'call (and bound (string-append "(" name ")"))))
    name))

;; the closure behind a command, from the one table
(define (command-function name) (command-fn name))

;; (command-call NAME ARG ...): run the command with ARGS. A command with
;; no spec takes none; with none given, a spec collects them.
(define (command-call name &rest args)
  (let ((fn (command-function name))
        (spec (or (assoc name *command-specs*)
                  (let ((e (catalog-entry 'command name))) (and e (plist-get e 'spec))))))
    (cond ((not fn) (run-command name))
          (spec (apply fn (cons 'direct args)))
          (else (fn)))))

;; Emacs call-interactively: run NAME as a key would
(define (call-interactively name) (run-command name))

(define (undefine-command name)
  (undefine-command--raw name)
  (set! *command-generation* (+ *command-generation* 1))
  (catalog-forget! 'command name)
  ;; the function define-command bound goes with it; one the name held
  ;; before, or got since, stays
  (let ((row (assoc name *command-functions*))
        (sym (string->symbol name)))
    (when (and row (boundp sym) (eq? (symbol-value sym) (cadr row)))
      (let ((adopted (and (pair? (cdddr row)) (cadddr row))))
        (if adopted
            (set-symbol-value! sym adopted)
            (unbind-global! sym))))
    (set! *command-functions* (alist-delete *command-functions* name)))
  (set! *command-specs* (alist-delete *command-specs* name))
  name)

;;; --- registries ---------------------------------------------------------------
;;; One name-to-value table for everything that keeps one: a mode's facts,
;;; a keyed hook's functions, an annotator per category, and in the
;;; packages an endpoint's spec, a database, a GraphQL endpoint, a webhook,
;;; a fence kind. A table is named by any value equal? compares, a symbol
;;; or a list. Registering a name again replaces its value in place, so a
;;; package reload never stacks a second row; a new name goes last, so a
;;; listing reads in the order of registration. The table survives a
;;; reload of this file: a bare define would put every mode back to zero.

(define *registries* (if (boundp '*registries*) *registries* '()))   ; ((TABLE ((NAME VALUE) ...)) ...)

(define (registry--entries table) (or (alist-get *registries* table) '()))

(define (registry--set! table entries)
  (set! *registries* (alist-put *registries* table entries)))

;; (registry-register! TABLE NAME VALUE): NAME holds VALUE in TABLE; the
;; same NAME replaces in place. Answers NAME.
(defun (registry-register! table name value)
  "NAME holds VALUE in the table; the same NAME replaces in place, a new one goes last"
  (declare (domain commands) (effects write))
  (let ((entries (registry--entries table)))
    (registry--set! table
      (if (assoc name entries)
          (map (lambda (e) (if (equal? (car e) name) (list name value) e)) entries)
          (append entries (list (list name value)))))
    name))

;; (registry-lookup TABLE NAME [DEFAULT]): the value under NAME, or DEFAULT
(defun (registry-lookup table name &optional default)
  "the value under NAME, or DEFAULT"
  (declare (domain commands) (effects read))
  (let ((e (assoc name (registry--entries table))))
    (if e (cadr e) default)))

;; (registry-forget! TABLE NAME): drop NAME; #t when it was there
(defun (registry-forget! table name)
  "drop NAME from the table; #t when it was there"
  (declare (domain commands) (effects write))
  (let ((entries (registry--entries table)))
    (and (assoc name entries)
         (begin (registry--set! table (alist-delete entries name)) #t))))

;; (registry-list TABLE): every (NAME VALUE), in the order of registration
(defun (registry-list table)
  "every (NAME VALUE) of the table, in the order of registration"
  (declare (domain commands) (effects read))
  (registry--entries table))

(defun (registry-names table)
  "every NAME of the table, in the order of registration"
  (declare (domain commands) (effects read))
  (map car (registry--entries table)))

;; A command's display name: what a key panel says the key does. M-x,
;; docs and logs keep the real name.
(define (command-label! name label)
  (registry-register! 'command-labels (if (symbol? name) (symbol->string name) name) label))
(define (command-label name)
  (and (string? name) (registry-lookup 'command-labels name #f)))
(public! 'command-label!
  "(command-label! NAME LABEL) — the display name key panels show for command NAME, e.g. (command-label! \"ibuffer-filter-by-name\" \"name (regex)\"); M-x keeps NAME")
(public! 'command-label
  "(command-label NAME) — command NAME's display name, or #f")
(catalog-meta! 'function "command-label!" 'domain 'commands 'effects '(write))
(catalog-meta! 'function "command-label" 'domain 'commands 'effects '(read))

;;; --- hooks (Emacs-style, all Scheme) ----------------------------------------
;;; A hook is a name and a list of functions. add-hook! puts a function on
;;; the list once. Give it the NAME of a function, quoted: the name is
;;; looked up when the hook runs, so a reload that redefines the function
;;; changes what runs, and adding the name again is a no-op. A closure is
;;; a fresh value after every reload, so a closure is added again each
;;; time the file loads; prefer the name.
;;;
;;; A hook with LOCAL set lives on the current buffer, and runs before
;;; the global list. run-hooks calls with no arguments; the
;;; run-hook-with-args family carries arguments and stops on the first
;;; success or the first failure, as in Emacs.
;;;
;;; A KEYED hook holds one function per key: (add-hook! '(block-click
;;; diff) FN) puts FN under the key diff, and the same key replaces, so a
;;; package reload does not stack a second copy. (hook-functions
;;; 'block-click) is the plain list and then every keyed function, newest
;;; key first; (hook-functions '(block-click diff)) is that one function,
;;; so a dispatcher runs one key or all of them with the same run-hook
;;; call. (hook-keys 'block-click) names the keys.

(define *hooks* (if (boundp '*hooks*) *hooks* '()))  ; ((HOOK FN ...) ...)
(define *local-hooks* (if (boundp '*local-hooks*) *local-hooks* '()))  ; ((BUFFER (HOOK FN ...) ...) ...)

(define (hook--alist-get alist key)
  (let ((e (assoc key alist))) (if e (cdr e) '())))

(define (hook--alist-put alist key value)
  (cons (cons key value)
        (filter (lambda (e) (not (equal? (car e) key))) alist)))

(define (hook--global hook) (hook--alist-get *hooks* hook))

(define (hook--set-global! hook fns)
  (set! *hooks* (hook--alist-put *hooks* hook fns)))

(define (hook--local buf hook)
  (hook--alist-get (hook--alist-get *local-hooks* buf) hook))

(define (hook--set-local! buf hook fns)
  (set! *local-hooks*
    (hook--alist-put *local-hooks* buf
      (hook--alist-put (hook--alist-get *local-hooks* buf) hook fns))))

;; a killed buffer takes its local hooks with it
(define (hook--forget-buffer! buf)
  (set! *local-hooks* (filter (lambda (e) (not (equal? (car e) buf))) *local-hooks*)))

;; a name resolves when the hook runs; an unbound name runs nothing
(define (hook--fn f)
  (cond ((procedure? f) f)
        ((symbol? f) (and (boundp f) (symbol-value f)))
        ((string? f) (hook--fn (string->symbol f)))
        (else #f)))

(define (hook--add fns fn at-end)
  (cond ((member fn fns) fns)
        (at-end (append fns (list fn)))
        (else (cons fn fns))))

(define (hook--remove fns fn)
  (filter (lambda (f) (not (equal? f fn))) fns))

;; the keyed functions of HOOK are the registry table (hook HOOK): one
;; function per key, the same key replaces, oldest key first
(define (hook--keyed hook) (registry-list (list 'hook hook)))

(defun (hook-keys hook)
  "the keys of the keyed hook, oldest first"
  (declare (domain commands) (effects read))
  (registry-names (list 'hook hook)))

;; One-shot carry-over for a kernel reload. The keyed functions lived in
;; *keyed-hooks*, ((HOOK ((KEY FN) ...)) ...), until 2026-10-16. A reload
;; of this file into a running daemon redefines the readers above to the
;; registry while the old store still holds every listener, and nothing
;; runs until somebody moves them. Move them here, oldest key first so
;; the run order stays, and empty the old store so a second load does
;; not move them again. A store a kernel reload moves needs this.
(define (hook--carry-keyed!)
  (when (and (boundp '*keyed-hooks*) (pair? (symbol-value '*keyed-hooks*)))
    (for-each
      (lambda (h)
        (for-each (lambda (e) (registry-register! (list 'hook (car h)) (car e) (cadr e)))
                  (reverse (cadr h))))
      (symbol-value '*keyed-hooks*))
    (set-symbol-value! '*keyed-hooks* '())))

(hook--carry-keyed!)

;; A reload runs (add-hook! 'h (lambda ...)) again and makes a new closure,
;; which member cannot tell from the old one: every reload stacked one more
;; copy. During a reload, a closure takes the place of the one an earlier
;; load left with the same source. Closures added within this reload all
;; stay, so a loop that adds several with different values keeps them.
(define *hook-reload-fresh* (if (boundp '*hook-reload-fresh*) *hook-reload-fresh* '()))
(define (hook--reload-replace fns fn)
  (if (and (boundp '*reloading?*) *reloading?* (procedure? fn))
      (let ((src (function-source fn)))
        (set! *hook-reload-fresh* (cons fn *hook-reload-fresh*))
        (filter (lambda (f)
                  (or (not (procedure? f))
                      (memq f *hook-reload-fresh*)
                      (not (equal? (function-source f) src))))
                fns))
      fns))
;; a hook of the shared editor never holds a function from an agent's room
(defun (add-hook! hook fn &optional at-end local)
  "put FN on the hook once; FN is a quoted function name, resolved when the hook runs, or a closure. APPEND puts it last. LOCAL puts it on the current buffer's own list, which runs first"
  (declare (domain commands) (effects write))
  (when (boundp 'room-guard) (room-guard fn "add-hook!"))
  (cond ((pair? hook)
         (registry-register! (list 'hook (car hook)) (cadr hook) fn))
        (local
         (let ((buf (current-buffer)))
           (hook--set-local! buf hook (hook--add (hook--local buf hook) fn at-end))))
        (else (hook--set-global! hook
                (hook--add (hook--reload-replace (hook--global hook) fn) fn at-end))))
  fn)

;; a keyed hook needs no FN: the key names what goes
(defun (remove-hook! hook &optional fn local)
  "take FN off the hook"
  (declare (domain commands) (effects write))
  (cond ((pair? hook)
         (registry-forget! (list 'hook (car hook)) (cadr hook)))
        (local
         (let ((buf (current-buffer)))
           (hook--set-local! buf hook (hook--remove (hook--local buf hook) fn))))
        (else (hook--set-global! hook (hook--remove (hook--global hook) fn))))
  fn)

;; the functions HOOK runs, in order: the current buffer's, the global,
;; then the keyed; a keyed name answers with its one function
(defun (hook-functions hook)
  "the functions the hook runs here, local then global"
  (declare (domain commands) (effects read))
  (if (pair? hook)
      (let ((fn (registry-lookup (list 'hook (car hook)) (cadr hook))))
        (if fn (list fn) '()))
      (append (hook--local (current-buffer) hook) (hook--global hook)
              (map cadr (reverse (hook--keyed hook))))))

(defun (run-hook-with-args hook &rest args)
  "run every function of the hook with ARGS"
  (declare (domain commands) (effects write))
  (for-each (lambda (f)
              (let ((p (hook--fn f)))
                (when p (apply p args))))
            (hook-functions hook))
  #f)

(defun (run-hooks &rest hooks)
  "run the functions on each HOOK"
  (declare (domain commands) (effects write execute))
  (for-each (lambda (h) (run-hook-with-args h)) hooks))

;;; after-init-hook: Emacs's hook of the same name. The Session runs it once
;;; for each boot, after the packages and the user config load and the
;;; interpreter is published. It also waits for the desktop restore of the
;;; shown buffers, at most 30 seconds. Work that the boot does not need goes here:
;;; a warm-up, a scan, a service. A function on the hook can call anything,
;;; because every package is in.
;;;
;;; A file that loads after the boot finds *after-init-done* true. It then
;;; does the work at once: (after-init 'FN) is both cases.
;; a reload of this file keeps the flag: the boot is over only one time
(define *after-init-done* (and (boundp '*after-init-done*) *after-init-done*))

(define (run-after-init-hook!)
  (unless *after-init-done*
    (set! *after-init-done* #t)
    (run-hooks 'after-init-hook)))

(defun (after-init fn)
  "call FN once the boot is complete: on after-init-hook during the boot, at once after it"
  (declare (domain system) (effects write))
  (if *after-init-done*
      (let ((p (hook--fn fn))) (when p (p)))
      (add-hook! 'after-init-hook fn #t))
  fn)

;; the first function that answers a true value ends the run
(defun (run-hook-with-args-until-success hook &rest args)
  "run until one answers a true value; that value"
  (declare (domain commands) (effects write))
  (let loop ((fs (hook-functions hook)))
    (if (null? fs)
        #f
        (let* ((p (hook--fn (car fs)))
               (v (and p (apply p args))))
          (if v v (loop (cdr fs)))))))

;; the first function that answers #f ends the run
(defun (run-hook-with-args-until-failure hook &rest args)
  "run until one answers #f; #t when none did"
  (declare (domain commands) (effects write))
  (let loop ((fs (hook-functions hook)))
    (if (null? fs)
        #t
        (let* ((p (hook--fn (car fs)))
               (v (if p (apply p args) #t)))
          (if v (loop (cdr fs)) #f)))))

;; a client attached a frame: the Elixir side built it fresh, so anything
;; a frame CARRIES for display — the group it stands in, and whatever a
;; package adds later — has to be pushed out again. The client calls this
;; once per mount, inside that frame's input context.
(defun (frame-attached!)
  "a client attached this frame; runs frame-attach-hook so per-frame display state is pushed again"
  (declare (domain commands) (effects write))
  (run-hooks 'frame-attach-hook))

;; a frame's client left and did not come back within the grace the
;; editor keeps: the browser tab is closed. Emacs deletes the frame of a
;; display that is gone; so does this. The sole frame stays. The hook
;; runs first, with the id, so a package can drop what it keeps per frame.
(defun (frame-client-lost! id)
  "a frame's client left for good"
  (declare (domain commands) (effects write))
  (when (and (member id (frame-list)) (> (length (frame-list)) 1))
    (run-hook-with-args 'frame-delete-hook id)
    (delete-frame! id)))

;;; --- the older spellings -------------------------------------------------------
;;; A package outside the repo (the user's own, another checkout) may name a
;;; door by the name it had before the keyed hooks. Each old name is one
;;; line over the new one, so such a package boots; new code uses the new
;;; name, and the catalog lists only that one.

(define (on-block-click! name fn) (add-hook! (list 'block-click name) fn))
(define (on-preview-link! verb fn) (add-hook! (list 'preview-link verb) fn))
(define (on-endpoint-event! name fn) (add-hook! (list 'endpoint-event name) fn))
(define (on-agent-turn-end! name fn) (add-hook! (list 'agent-turn-end name) fn))
(defun (on-input-intent! type fn)
  "add FN to the input-intent hook of TYPE"
  (declare (domain commands) (effects write))
  (add-hook! (list 'input-intent type) fn))
(defun (on-fs-change! fn)
  "add FN to fs-change-hook"
  (declare (domain commands) (effects write))
  (add-hook! 'fs-change-hook fn))
(defun (on-buffer-created! fn)
  "add FN to buffer-created-hook"
  (declare (domain commands) (effects write))
  (add-hook! 'buffer-created-hook fn))
(defun (on-buffer-woken! fn)
  "add FN to buffer-woken-hook"
  (declare (domain commands) (effects write))
  (add-hook! 'buffer-woken-hook fn))
(defun (on-buffer-shown! fn)
  "add FN to buffer-shown-hook"
  (declare (domain commands) (effects write))
  (add-hook! 'buffer-shown-hook fn))
(defun (on-buffer-renamed! fn)
  "add FN to buffer-renamed-hook"
  (declare (domain commands) (effects write))
  (add-hook! 'buffer-renamed-hook fn))

;; refresh when shown (buffer-mark-dirty!): add-hook! is defined only here

(define (take-n lst n) (take lst n))
(public! 'take-n "(take-n LST N) — the first N elements of LST")
(catalog-meta! 'function "take-n" 'domain 'system 'effects '(pure))

;; The first element of LST that PRED holds for, or #f: SRFI-1 find.
(define (find pred lst)
  (cond ((null? lst) #f)
        ((pred (car lst)) (car lst))
        (else (find pred (cdr lst)))))
(public! 'find "(find PRED LST) — the first element of LST that PRED holds for, or #f")
(catalog-meta! 'function "find" 'domain 'system 'effects '(pure))

;; A whole number from 0 up to N, not N. A generator seeded from the clock:
;; enough to pick a file or a row at random, not for secrets. The editor had
;; no random at all, and a model asked to "open a random file" invented one.
(define *random-state* (+ (* 1000 (current-time)) (monotonic-ms)))
(defun (random n)
  "a whole number from 0 up to N, not N; clock-seeded, to pick at random, not for secrets"
  (declare (domain system) (effects read))
  (set! *random-state*
        (modulo (+ (* *random-state* 6364136223846793005) 1442695040888963407)
                18446744073709551616))
  (modulo (quotient *random-state* 65536) n))

;;; --- variables: a default and a buffer-local value --------------------------
;;; Emacs gives a variable one default and, in a buffer that set it, a
;;; local value. Here a global is a Scheme binding and a buffer-local is a
;;; key in the buffer; these forms tie the two together. variable-value
;;; reads the buffer's value when it has one, else the default, and
;;; variable-set! writes locally when the variable is automatically
;;; buffer-local (defvar-local) and globally otherwise.

(define *automatically-local* (if (boundp '*automatically-local*) *automatically-local* '()))
(define *variable-docs* (if (boundp '*variable-docs*) *variable-docs* '()))

(define (variable-doc! name doc)
  (set! *variable-docs* (hook--alist-put *variable-docs* name (list doc)))
  name)

(define (variable-doc name)
  (let ((e (assoc name *variable-docs*))) (and e (cadr e))))

;; (defvar NAME DEFAULT [DOC] ['persist #t]): NAME takes DEFAULT unless it
;; is bound already, as in Emacs; a reload keeps the value a session set.
;; 'persist #t makes the value ride in the desktop under NAME without its
;; stars: a restore puts the saved value back, or DEFAULT when the file
;; holds none (see the savehist section).
(defun (defvar name default &rest opts)
  "NAME takes DEFAULT unless it is bound already"
  (declare (domain commands) (effects write))
  (let ((doc (if (and (pair? opts) (string? (car opts))) (car opts) (plist-get opts 'doc)))
        (persist (plist-get opts 'persist)))
    (unless (boundp name) (set-symbol-value! name default))
    (when doc (variable-doc! name doc))
    (when persist
      (persist-global! (defvar--key name)
        (lambda () (symbol-value name))
        (lambda (v) (set-symbol-value! name (if (equal? v #f) default v)))))
    name))

;; the desktop key of a variable: *minibuffer-history* rides as minibuffer-history
(define (defvar--key name)
  (string->symbol
    (string-join (filter (lambda (s) (not (equal? s "")))
                         (string-split (symbol->string name) "*"))
                 "*")))

(define (make-variable-buffer-local! name)
  (unless (member name *automatically-local*)
    (set! *automatically-local* (cons name *automatically-local*)))
  name)

(define (automatically-local? name)
  (and (member name *automatically-local*) #t))

(defun (defvar-local name default &optional doc)
  "defvar, and variable-set! writes the current buffer's own value"
  (declare (domain commands) (effects write))
  (defvar name default doc)
  (make-variable-buffer-local! name))

(defun (default-value name)
  "the global value, or #f"
  (declare (domain commands) (effects read))
  (and (boundp name) (symbol-value name)))

(defun (set-default! name value)
  "the global value"
  (declare (domain commands) (effects write))
  (set-symbol-value! name value)
  value)

;; #t when BUF holds its own value for NAME. A local set to #f reads as
;; absent, as buffer-local answers #f for both.
(defun (local-variable-p name &optional buf)
  "#t when the buffer holds its own value"
  (declare (domain commands) (effects read))
  (let ((e (assoc name (buffer-locals (or buf (current-buffer))))))
    (and e (cadr e) #t)))

;; The one accessor for a buffer-local, in the Emacs order: the variable
;; first, then the buffer. BUF is a buffer name or a buffer ref. #f and a
;; buffer that does not exist hold no locals, so the answer is #f. A local
;; set to #f reads as absent. The default stands in only for a variable
;; that is automatically buffer-local (defvar-local), as in Emacs. Any
;; other name answers the buffer's own value or #f: in this Lisp-1 a
;; function shares the name of a local, and its procedure is no default.
;; The primitive buffer-local is the same read in the old order.
(defun (buffer-local-value name buf)
  "BUF's own value of NAME, the default for a defvar-local, else #f"
  (declare (domain commands) (effects read))
  (if (and (string? name) (symbol? buf))
      (buffer-local-value buf name)
      (or (buffer-local buf name)
          (and buf (automatically-local? name) (default-value name)))))

(defun (setq-local! name value)
  "the current buffer's own value; answers (own VALUE default D global unchanged)"
  (declare (domain commands) (effects write))
  ;; the answer says the buffer now holds its own value, and the default
  ;; beside it: when the two are equal, the value alone cannot show that
  ;; the setting stayed in this buffer
  (let ((before (default-value name)))
    (buffer-set-local! (current-buffer) name value)
    (list 'own value 'default (default-value name)
          'global (if (equal? before (default-value name)) 'unchanged 'changed))))

(defun (kill-local-variable! name &optional buf)
  "forget the buffer's own value"
  (declare (domain commands) (effects write))
  (buffer-set-local! (or buf (current-buffer)) name #f)
  name)

;; the Emacs variable reference and assignment
(defun (variable-value name)
  "the current buffer's own value, else the default"
  (declare (domain customize) (effects read))
  (or (buffer-local (current-buffer) name) (default-value name)))

(defun (variable-set! name value)
  "locally for a defvar-local, else globally"
  (declare (domain commands) (effects write))
  (if (automatically-local? name)
      (begin (setq-local! name value) value)
      (set-default! name value)))


;;; --- the filesystem-change hook ----------------------------------------------
;;; Elixir holds ONE handler (fs-on-change!) and this dispatcher fans it
;;; out over fs-change-hook, whose functions take the root. Keep the handlers small: they schedule a
;;; refresh, they do not do the work. Watch debounces, but a slow handler
;;; still runs once per burst per root.

;; fs-change-hook: (FN ROOT)
(fs-on-change!
  (lambda (root) (run-hook-with-args 'fs-change-hook root)))


;;; --- connections --------------------------------------------------------------
;;; conn-list, conn-detail and conn-log answer for every connection kind
;;; (mcp, endpoint, web-server, db) with plists. The package of a kind
;;; picks the fields that its rows show.

(domain! 'system)
(effects! '(read))

(define (conn-rows kind fields)
  (map (lambda (c) (map (lambda (f) (plist-get c f)) fields))
       (conn-list kind)))

(public! 'conn-list
  "(conn-list KIND) — one plist per connection of KIND: 'mcp, 'endpoint, 'web-server or 'db")
(public! 'conn-detail
  "(conn-detail KIND NAME) — the status plist of one connection, or #f when it never started")
(public! 'conn-log
  "(conn-log KIND NAME) — the frames both ways as ((time dir text) ...), oldest first; read this when a connection will not start")
(public! 'conn-rows
  "(conn-rows KIND FIELDS) — return one list of the FIELDS values per connection of KIND")
(public! 'on-event!
  "(on-event! KIND HANDLER) — set the ONE handler for events of KIND; the package of KIND owns the slot")
(catalog-meta! 'function "on-event!" 'effects '(write))

;;; --- hot reload -------------------------------------------------------------
;;; A save reloads that file's changed top-level forms into this session.
;;; A new definition alone does not reach a buffer that is already open:
;;; the mode setup fn installed the old keys, overlays and folds, and
;;; nothing re-runs it. That is the one reason a mode change used to need
;;; a restart.
;;;
;;; Session.reload_files/1 brackets every reload with these two fns.
;;; reload-begin! opens a record. define-mode writes its name into it. reload-finish! re-runs setup on every live
;;; buffer that wears one of those modes, and on nothing else — a save in
;;; markdown.scm must not rebuild a shell buffer.
;;;
;;; The work is the work desktop restore does, so the same rule holds: a
;;; setup fn rebuilds presentation from the buffer's locals, and stacks
;;; nothing twice.

(domain! 'system)
(effects! '(write))

(define *reloading?* (if (boundp '*reloading?*) *reloading?* #f))
(define *reload-touched* (if (boundp '*reload-touched*) *reload-touched* '()))

;; Name a mode this reload defined. Outside a reload this records nothing,
;; so boot pays nothing for it.
(define (reload--touch! name)
  (when *reloading?*
    (set! *reload-touched* (cons name *reload-touched*))))

(define (reload-begin!)
  (set! *reloading?* #t)
  (set! *reload-touched* '())
  (set! *hook-reload-fresh* '())
  #t)

(define (reload-finish!)
  (set! *reloading?* #f)
  (when (boundp (quote apropos-reload-finished!))
    (apropos-reload-finished!))
  (let* ((modes *reload-touched*)
         (bufs (begin (reload--bump-modes! modes)
                      (reload--buffers-to-rebuild modes))))
    (set! *reload-touched* '())
    ;; The list is taken before any buffer is rebuilt, and a rebuild can
    ;; outlive a buffer: a chat closed meanwhile is gone by its turn. Check
    ;; each one again at its turn, so a vanished buffer is skipped instead
    ;; of aborting the rest of the rebuild and the redraw.
    (for-each (lambda (b) (when (buffer-exists? b) (restore-buffer-runtime! b)))
              bufs)
    ;; A reload changes what a render would produce, but nothing asks for
    ;; one: a client repaints on an editor event, and evaluating a
    ;; definition is not an event. Without this a new modeline, face, or
    ;; fringe stays on screen exactly as it was until the next keystroke,
    ;; which reads as "the reload did nothing".
    (redraw!)
    (length bufs)))

;; Every buffer in a window, on every frame. A reload names only the modes
;; whose define-mode form changed, and a setup fn calls helpers that the
;; same save can change without touching that form. So rebuild what the
;; person is looking at as well: that is two to five buffers, never the
;; whole buffer list, and it is the difference between a save you can see
;; and a save you cannot. Set this to #f for a session where a mode setup
;; is expensive.
(define *reload-refresh-visible* #t)

(define (reload--visible-buffers)
  (if *reload-refresh-visible*
      (visible-buffers-all)
      '()))

;; The buffers one reload rebuilds immediately: only visible buffers.
;; Hidden buffers wearing a redefined mode are marked stale via
;; *mode-reload-gen* and rebuild lazily on show (runtime--repair-shown!).
(define (reload--buffers-to-rebuild modes)
  (if *reload-refresh-visible*
      (visible-buffers-all)
      (if (null? modes)
          '()
          (filter (lambda (b) (buffer-wears-mode? b modes))
                  (visible-buffers-all)))))

;; Does B wear one of MODES, as its major mode or as a minor mode?
(define (buffer-wears-mode? b modes)
  (let loop ((names (cons (buffer-local-value 'mode-name b)
                          (or (buffer-local-value 'minor-modes b) '()))))
    (cond ((null? names) #f)
          ((and (car names) (member (car names) modes)) #t)
          (else (loop (cdr names))))))

(domain! 'unknown)
(effects! '(unknown))


;;; --- globals that outlive a restart (savehist) ---------------------------------
;;; The desktop saves buffers, windows and buffer-locals. A global was
;;; simply lost: the minibuffer history is a global, so every restart
;;; threw away which commands you use and M-x fell back to alphabetical.
;;;
;;; A variable joins by naming itself once. GET answers with the value to
;;; write; PUT receives it back after a restore. Only the VALUE travels,
;;; so the two closures stay here — a closure in the desktop file restores
;;; as a dangling frame and cannot be called.
;;;
;;;   (persist-global! 'my-thing (lambda () *my-thing*)
;;;                              (lambda (v) (set! *my-thing* v)))
;;;
;;; RULE: the variable behind a persisted global uses defvar, never define.
;;; A reload re-evaluates a top-level define and puts the literal back, so
;;; the live value becomes '() while the daemon runs. The next desktop save
;;; then writes that '() over the good file, and the state is gone for real.
;;; defvar binds only when the name is free, so a reload keeps the value.
;;; A state fn that derives its value from live frames or buffers, as
;;; panes-layouts-state does, holds no such variable and needs nothing.

(define *desktop-globals* (if (boundp '*desktop-globals*) *desktop-globals* '()))  ; ((KEY GET PUT CLEAR) ...)
;; Saved values whose key had no owner when the desktop went back: a file
;; that failed to load at boot. The owner takes its value when it
;; registers, and a save keeps it, so the file never loses it.
(define *desktop-pending* (if (boundp '*desktop-pending*) *desktop-pending* '()))  ; ((KEY VALUE) ...)

(define (persist-global! key get put)
  (let* ((old (assoc key *desktop-globals*))
         (pending (assoc key *desktop-pending*))
         (initial (get))
         ;; A package reload re-registers the variable after it changed.
         ;; Keep the first reset closure instead of adopting that live value.
         (reset (if old
                    (car (cdr (cdr (cdr old))))
                    (lambda () (put initial)))))
    (set! *desktop-globals*
      (cons (list key get put reset)
            (alist-delete *desktop-globals* key)))
    (when pending
      (set! *desktop-pending* (alist-delete *desktop-pending* key))
      (put (cadr pending)))))

;; what the desktop writes
(define (desktop-globals)
  (append (map (lambda (e) (list (car e) ((cadr e)))) *desktop-globals*)
          *desktop-pending*))

;; what the desktop hands back. A key nobody claims waits in
;; *desktop-pending* for its owner, and a save keeps it: a package that
;; failed to load at boot must not cost its saved state. On 2026-11-08 that
;; drop lost groups-v2 and every group with it.
(define (desktop-globals! saved)
  (set! *desktop-pending*
    (filter (lambda (e) (not (assoc (car e) *desktop-globals*))) saved))
  (for-each
    (lambda (e)
      (let ((hit (assoc (car e) saved)))
        (when hit (desktop-global! (car e) (cadr hit)))))
    *desktop-globals*))

;; One key on its own. A restore that raises takes every global after it
;; down with it, and the editor comes up with no groups and no layouts,
;; so the desktop puts them back one at a time when the whole set fails.
(define (desktop-global! key value)
  (let ((e (assoc key *desktop-globals*)))
    (when e ((car (cdr (cdr e))) value))))

(define (desktop-globals-clear!)
  (set! *desktop-pending* '())
  (for-each
    (lambda (e) ((car (cdr (cdr (cdr e))))))
    *desktop-globals*))

;; desktop-clear follows Emacs: remove every non-internal buffer and reset
;; the globals that ride in the desktop. Each modified file gets one question.
;; A saves all remaining files. N explicitly discards all remaining edits.
(define (desktop-clear--finish kept members)
  (let ((doomed (filter (lambda (b) (not (member b kept))) members)))
    (desktop-globals-clear!)
    (for-each
      (lambda (b)
        (when (process-running? b) (process-kill! b))
        (buffer-kill! b))
      doomed)
    ;; Emacs deletes the other windows too. The windows outlived their
    ;; buffers, and each one fell back to the same *scratch*. One window
    ;; is left, and it shows the home page when a package defines one.
    (delete-other-windows!)
    (when (boundp 'compos-home!) (compos-home!))
    (message
      (string-append "Cleared desktop: "
                     (number->string (length doomed)) " buffers"
                     (if (pair? kept)
                         (string-append "; kept "
                                        (number->string (length kept))
                                        " unsaved")
                         "")))))

(define (desktop-clear--save-all dirty members)
  (for-each save-buffer-named! dirty)
  (desktop-clear--finish '() members))

(define (desktop-clear--ask-save dirty kept members)
  (if (null? dirty)
      (desktop-clear--finish kept members)
      (let ((b (car dirty)))
        (read-char-choice
          (string-append "Save " b "? (y, n, A all, N none) ")
          '("y" "n" "A" "N")
          (lambda (ch)
            (cond ((equal? ch "y")
                   (save-buffer-named! b)
                   (desktop-clear--ask-save (cdr dirty) kept members))
                  ((equal? ch "n")
                   (desktop-clear--ask-save (cdr dirty) (cons b kept) members))
                  ((equal? ch "A") (desktop-clear--save-all dirty members))
                  ((equal? ch "N") (desktop-clear--finish '() members))
                  (else #f)))))))

(domain! 'desktop)
(effects! '(destroy))

(define-command "desktop-clear"
  "Empty the desktop, asking whether to save each modified file"
  (lambda ()
    (let* ((members (buffer-list-mru))
           (dirty (filter
                    (lambda (b)
                      (and (buffer-path b) (buffer-modified? b)))
                    members)))
      (desktop-clear--ask-save dirty '() members))))

;; The way back from a boot that brought the windows back and lost the
;; groups. It reads one desktop file and installs only the globals: the
;; group records, the graveyard, the histories. The windows do not move.
;; ~/.compos/desktop-backups holds a copy every ten minutes.
(define-command "desktop-read-globals"
  "Install the globals of a desktop file, leaving the windows alone"
  (lambda ()
    (read-file-name "Desktop file: "
      (lambda (file)
        (let ((globals (desktop-file-globals file)))
          (desktop-globals! globals)
          (desktop-dirty!)
          (message (string-append "Read " (number->string (length globals))
                                  " globals from " file)))))))

(catalog-meta! 'command "desktop-read-globals" 'domain 'desktop 'effects '(read write))

(domain! 'unknown)
(effects! '(unknown))


(domain! 'files)
(effects! '(read))

;;; --- load-path ----------------------------------------------------------------
;;; Where (load NAME) looks for a relative NAME, first match wins: the
;;; editor's own priv tree, the packages and the apps at the project root,
;;; the config home, and the user's packages. An app is nothing special:
;;; scheme/apps is one more place to load and autoload from. A release has
;;; no project root and carries the packages and apps under priv instead. An absolute name loads as it is. The
;;; kernel sets the default; init.scm and the user init load by bare name
;;; and add a directory only for Scheme outside these four.

(defvar 'load-path
  (append (list (compos-priv-dir))
          (let ((root (compos-project-dir)))
            (if root
                (list (string-append root "/scheme/packages") (string-append root "/scheme/apps")
                      (string-append root "/scheme/stdlib"))
                '()))
          ;; a release copies scheme/packages, scheme/apps and scheme/stdlib here; a checkout has nothing here
          (list (string-append (compos-priv-dir) "/packages")
                (string-append (compos-priv-dir) "/apps")
                (string-append (compos-priv-dir) "/stdlib")
                (compos-config-dir)
                (string-append (compos-config-dir) "/packages")))
  "Directories (load NAME) searches for a relative NAME, in order.")

;; Emacs add-to-list: VALUE goes to the front of the list VAR names, once.
(defun (add-to-list! var value &optional at-end)
  "VALUE goes to the front of the list VAR names, or the end with AT-END, once"
  (declare (domain files) (effects write))
  (let ((cur (if (boundp var) (symbol-value var) '())))
    (unless (member value cur)
      (set-symbol-value! var (if at-end (append cur (list value)) (cons value cur))))
    (symbol-value var)))

;; The user's config, in load order: saved customizations load last so
;; they win over init. Boot calls (boot-user-config!) once, after the
;; bundled init.scm. A file that is not there is skipped; a file that
;; fails is reported in *Messages* and costs only itself. Everything
;; defined after it is the user's, and the origin says so.
(define user-config-files '("ai-config.scm" "init.scm" "custom.scm"))

(define (boot-user-config!)
  (for-each (lambda (file)
              (when (file-exists? (string-append (compos-config-dir) "/" file))
                (load-times--timed (string->symbol file) file 'user
                  (lambda () (builtin-load file)))))
            user-config-files)
  (origin! 'user))

;; the file (load NAME) reads, or #f. NAME may omit ".scm".
(defun (locate-library name)
  "the file (load NAME) reads, or #f"
  (declare (domain files) (effects read))
  (if (or (string-prefix? "/" name) (string-prefix? "~" name))
      (and (file-exists? name) name)
      (let loop ((dirs load-path))
        (if (null? dirs)
            #f
            (let* ((plain (string-append (car dirs) "/" name))
                   (scm (string-append plain ".scm")))
              ;; a directory of that name (priv/skills, priv/prompts) is
              ;; not the library
              (cond ((file-exists? scm) scm)
                    ((and (file-exists? plain) (not (file-directory? plain))) plain)
                    (else (loop (cdr dirs)))))))))

(define (load--library-name path)
  (car (string-split (car (reverse (string-split path "/"))) ".scm")))

;; the origin stamp a file gets from where it lives: the editor's own trees
;; are bundled, everything else is the user's
(define (load--origin path)
  (let ((root (compos-project-dir)))
    (if (or (write--under-root? path (compos-priv-dir))
            (and root (write--under-root? path root)))
        'bundled
        'user)))

;; (load NAME) finds NAME on load-path, stamps the catalog package and
;; origin from the file, evaluates it, and puts the stamps back. A nested
;; load therefore never changes the attribution of the file around it.
(define (load--drop-first x lst)
  "LST without its first X"
  (cond ((null? lst) '())
        ((eq? (car lst) x) (cdr lst))
        (else (cons (car lst) (load--drop-first x (cdr lst))))))

;; Load times. Every file the loader evaluates leaves a row (NAME PATH MS
;; SELF ORIGIN): MS spans the whole load, SELF leaves out the files it
;; loaded in turn. The Session logs the slowest at the end of each boot, so
;; a slow boot names its cause. *load-times--open* is the stack of child
;; time of the loads in progress.
(define *load-times* (if (boundp '*load-times*) *load-times* '()))
(define *load-times--open* (if (boundp '*load-times--open*) *load-times--open* '()))
(define *load-times--top* (if (boundp '*load-times--top*) *load-times--top* 0))
(define load-times-max 600)

;; The Session notes each bootstrap file (editor.scm, init.scm) after it
;; ran; the files those loaded are already rows, so its own time leaves out
;; the top-level loads that finished since the last note.
(define (load-time-note! name path ms origin . _)
  (let ((self (- ms *load-times--top*)))
    (set! *load-times--top* 0)
    (load-times--add! name path ms self origin)))

(define (load-times--add! name path ms self origin)
  (begin
    (set! *load-times*
          (let ((rows (cons (list name path ms (max 0 self) origin) *load-times*)))
            (if (> (length rows) load-times-max) (list-head rows load-times-max) rows)))))

(define (load-times--timed name path origin thunk)
  (let ((t0 (monotonic-ms)))
    (set! *load-times--open* (cons 0 *load-times--open*))
    (unwind-protect
      thunk
      (lambda ()
        (let* ((ms (- (monotonic-ms) t0))
               (child (if (pair? *load-times--open*) (car *load-times--open*) 0))
               (outer (if (pair? *load-times--open*) (cdr *load-times--open*) '())))
          (set! *load-times--open*
                (if (pair? outer) (cons (+ (car outer) ms) (cdr outer)) outer))
          (unless (pair? outer) (set! *load-times--top* (+ *load-times--top* ms)))
          (load-times--add! name path ms (- ms child) origin))))))

(define (load-times)
  "the load of every file, slowest own time first: (NAME PATH MS SELF ORIGIN)"
  (map cadr (reverse (sort (map (lambda (r) (list (list-ref r 3) r)) *load-times*)))))

(define (load-times-report n)
  "the N files that cost the most own time, and the total, as one log line"
  (let* ((rows (load-times))
         (total (apply + (map (lambda (r) (list-ref r 3)) rows)))
         (top (if (> (length rows) n) (list-head rows n) rows)))
    (string-append
     "load times: " (number->string (length rows)) " files, "
     (number->string total) "ms own; slowest: "
     (string-join (map (lambda (r)
                         (string-append (value->string (car r)) " "
                                        (number->string (list-ref r 3)) "ms"))
                       top)
                  ", "))))

(defun (load name)
  "find NAME on load-path, evaluate it, and provide its library name"
  (declare (domain files) (effects write))
  (let ((path (locate-library name)))
    (unless path
      (error (string-append "cannot load " name ": not on load-path")))
    (let ((pkg *loading-package*)
          (ns *loading-namespace*)
          (org *loading-origin*)
          (dom *catalog-domain*)
          (eff *catalog-effects*)
          (chain *features-loading*)
          (feature (string->symbol (load--library-name path))))
      (origin! (load--origin path))
      (package! feature)
      (set! *features-loading* (cons feature chain))
      ;; the stamps go back whether the file loads or raises: a file that
      ;; raised must not leave the loader naming it as the package
      (let ((result (unwind-protect
                      (lambda ()
                        (load-times--timed feature path (load--origin path)
                          (lambda () (builtin-load path))))
                      (lambda ()
                        ;; pop this load's own entry, not the chain it saw:
                        ;; two loads in different tasks interleave, and
                        ;; restoring a snapshot put a finished one back
                        (set! *features-loading* (load--drop-first feature *features-loading*))
                        (set! *loading-package* pkg)
                        (set! *loading-namespace* ns)
                        (set! *loading-origin* org)
                        (set! *catalog-domain* dom)
                        (set! *catalog-effects* eff)))))
        ;; the boot loader reports a file that did not load; a load after
        ;; boot raises instead, so the feature stays unprovided either way
        (unless (eq? result 'load-failed) (provide feature))
        result))))

;;; --- features: provide, require, autoload -------------------------------------
;;; Emacs's answer to load order, copied. A file that needs another file
;;; at load time says (require 'name) at its top; init.scm is a manifest,
;;; not a proof. (load NAME) provides the library name when the file
;;; loads, so a (provide ...) line at the end of a file is optional here.
;;; (require F) loads F once: a second require is free. A require of a
;;; file that is loading now is a cycle, and it is an error, as in Emacs.

(defvar '*features* '() "The features the loaded files provide, as symbols.")
(define *features-loading* (if (boundp '*features-loading*) *features-loading* '()))  ; the require chain, innermost first
(define *after-load-thunks* (if (boundp '*after-load-thunks*) *after-load-thunks* '()))  ; ((FEATURE THUNK) ...), newest first

(defun (featurep f)
  "#t when the feature F is provided: its file loaded, or (provide 'F) ran"
  (declare (domain files) (effects read))
  (and (member f *features*) #t))

;; (provide F) records F and runs the thunks waiting on it, in the order
;; with-eval-after-load took them
(defun (provide f)
  "record the feature F and run the thunks waiting on it; (load) does this for the library name"
  (declare (domain files) (effects write))
  (unless (featurep f) (set! *features* (cons f *features*)))
  (let ((waiting (reverse (filter (lambda (e) (equal? (car e) f)) *after-load-thunks*))))
    (set! *after-load-thunks* (alist-delete *after-load-thunks* f))
    (for-each (lambda (e) ((cadr e))) waiting))
  f)

;; catalog.scm loads before provide exists.
(provide 'catalog)

;; (with-eval-after-load F THUNK): THUNK runs now when F is provided, or
;; when F is provided later. The glue between two packages goes here, so
;; neither package needs the other at load time.
(defun (with-eval-after-load f thunk)
  "run THUNK now when F is provided, or when it is"
  (declare (domain files) (effects write))
  (if (featurep f)
      (thunk)
      (set! *after-load-thunks* (cons (list f thunk) *after-load-thunks*)))
  f)

(define (require--chain f)
  (string-join (map symbol->string (reverse (cons f *features-loading*))) " -> "))

;; (require F [FILENAME]) loads F unless it is provided. FILENAME names
;; the file when it is not F.scm on load-path. An error names the
;; chain of requires that reached the missing or cyclic feature.
(defun (require f &optional filename)
  "load F once, from FILENAME or F.scm on load-path; a cycle or a missing file is an error"
  (declare (domain files) (effects write))
  (cond ((featurep f) f)
        ((member f *features-loading*)
         (error (string-append "recursive require: " (require--chain f))))
        (else
         (let ((name (or filename (symbol->string f))))
           (unless (locate-library name)
             (error (string-append "cannot require " (symbol->string f)
                                   ": " name " is not on load-path ("
                                   (require--chain f) ")")))
           (let ((result (load name)))
             (cond ((featurep f) f)
                   ;; the boot loader swallowed the file's own error and
                   ;; said so in *Messages*. A second error here would
                   ;; stop the manifest at this line, and every file
                   ;; after it would go unloaded for one file's fault.
                   ((eq? result 'load-failed) #f)
                   (else
                     (error (string-append "required feature " (symbol->string f)
                                           " was not provided by " name)))))))))

;;; An autoload is a stub under a name. The first call loads FILE, which
;;; defines the name for real, and the call goes on to that definition.
;;; M-x and the catalog see the name before the file loads, so an app the
;;; stock boot leaves out still has its commands.

(define *autoloads* (if (boundp '*autoloads*) *autoloads* '()))  ; ((NAME FILE) ...): NAME a symbol or a command name

(define (autoload--note! name file)
  (set! *autoloads* (alist-put *autoloads* name file)))

(define (autoload--forget! name)
  (set! *autoloads* (alist-delete *autoloads* name)))

;; the file an autoload stub would load for NAME, or #f when NAME is defined
(defun (autoload-file name)
  "the file the autoload stub under NAME would load, or #f when NAME is defined"
  (declare (domain files) (effects read))
  (let ((e (assoc name *autoloads*))) (and e (cadr e))))

;; (autoload 'NAME FILE [DOC]): NAME is a function once FILE loads. The
;; stub loads FILE, then applies the real definition. A file that does
;; not define NAME is an error, not a loop.
(define (autoload--path file)
  ;; a stub can outlive its file: a package that moved to a repo of its own
  ;; leaves the old path behind. Its library name finds it on load-path.
  (if (and (or (string-prefix? "/" file) (string-prefix? "~" file))
           (not (file-exists? file)))
      (or (locate-library (load--library-name file)) file)
      file))

(defun (autoload name file &optional doc)
  "NAME is a stub that loads FILE on its first call, then applies the real definition"
  (declare (domain files) (effects write))
  (unless (boundp name)
    (let ((self #f))
      (set! self
            (lambda (&rest args)
              (autoload--forget! name)
              (load (autoload--path file))
              (let ((fn (and (boundp name) (symbol-value name))))
                (when (or (not fn) (eq? fn self))
                  (error (string-append "autoload: " file " did not define "
                                        (symbol->string name))))
                (apply fn args))))
      (autoload--note! name file)
      (set-symbol-value! name self)
      (when doc
        (catalog-register! 'function (symbol->string name) doc 'autoload file))))
  name)

;; (autoload-command NAME FILE [DOC]): the command NAME exists for M-x and
;; the keys; its first run loads FILE, whose define-command replaces the
;; stub, and runs the command.
(defun (autoload-command name file &optional doc)
  "the command NAME exists for M-x and the keys; its first run loads FILE"
  (declare (domain files) (effects write))
  (unless (command-fn name)
    (let ((self #f))
      (set! self
            (lambda (&rest args)
              (autoload--forget! name)
              (load (autoload--path file))
              (let ((fn (command-fn name)))
                (when (or (not fn) (eq? fn self))
                  (error (string-append "autoload: " file " did not define the command " name)))
                (apply fn args))))
      (autoload--note! name file)
      (define-command name (or doc (string-append "Loads " (load--library-name file) " on first use")) self)
      (catalog-meta! 'command name 'autoload file)))
  name)

;; (autoload-mode NAME FILE): the major mode NAME belongs to FILE. When a
;; buffer enters NAME before FILE loads (a desktop restore, a find-file),
;; set-mode! loads FILE first, as an autoloaded foo-mode does in Emacs.
(defun (autoload-mode name file)
  "the major mode NAME belongs to FILE; a buffer that enters NAME before FILE loads loads FILE first"
  (declare (domain files) (effects write))
  (unless (mode-get name 'kind) (autoload--note! name file))
  name)

;; (autoload-modes "a-mode" ...) is a cookie form: the harvest reads it with
;; the file's path. A plain load of the file runs it here and does nothing,
;; because the file then defines the modes itself.
(define (autoload-modes &rest names) names)

;; load the file an autoload-mode names for NAME; #t when NAME is defined after
(defun (mode-autoload! name)
  "load the file an autoload-mode names for NAME; #t when NAME is defined after"
  (declare (domain files) (effects write))
  (let ((file (autoload-file name)))
    (when file
      (autoload--forget! name)
      (load (autoload--path file)))
    (and (mode-get name 'kind) #t)))

;;; ;;;###autoload cookies: Emacs's loaddefs, read at boot instead of
;;; generated at build time. A line that is exactly ";;;###autoload" marks
;;; the form below it. (autoload-harvest!) scans every file on load-path
;;; whose feature is not provided and installs what the cookies name: a
;;; define-command becomes an autoload-command, a (define (f ...) ...)
;;; becomes an autoload, (autoload-modes "a-mode" ...) makes each mode an
;;; autoload-mode of the file, and any other form runs as it is, so a mode's
;;; auto-mode entry or a list registration exists before its file loads.

;; #t when a define-command form says 'public #t among its options
(define (autoload--public? form)
  (let loop ((xs (cdr form)))
    (cond ((or (null? xs) (not (pair? xs)) (null? (cdr xs))) #f)
          ((and (equal? (car xs) ''public) (eq? (cadr xs) #t)) #t)
          (else (loop (cdr xs))))))

(define (autoload--defun-parts form)
  (let* ((head (and (pair? (cdr form)) (cadr form)))
         (name (cond ((and (pair? head) (symbol? (car head))) (car head))
                     ((symbol? head) head)
                     (else #f)))
         (rest (cond ((and (pair? head) (symbol? (car head))) (cddr form))
                     ((and (symbol? head) (pair? (cddr form))) (cdddr form))
                     (else '()))))
    (and name (pair? rest)
         (let* ((has-doc (and (string? (car rest)) (pair? (cdr rest))))
                (doc (if has-doc (car rest) #f))
                (after-doc (if has-doc (cdr rest) rest)))
           (let loop ((xs after-doc) (inter? #f) (pub? #f))
             (cond ((and (pair? xs) (pair? (cdr xs)) (pair? (car xs)) (eq? (car (car xs)) 'declare))
                    (let ((pub-clause (assoc 'public (cdr (car xs)))))
                      (loop (cdr xs) inter? (or pub? (and pub-clause (pair? (cdr pub-clause)) (eq? (cadr pub-clause) #t))))))
                   ((and (pair? xs) (pair? (cdr xs)) (pair? (car xs)) (eq? (car (car xs)) 'interactive))
                    (loop (cdr xs) #t pub?))
                   (else (list name doc inter? pub?))))))))

(define (autoload-install-form! form file)
  (cond ((and (pair? form) (eq? (car form) 'define-command)
              (pair? (cdr form)) (string? (cadr form)))
         (autoload-command (cadr form) file
                           (and (pair? (cddr form)) (string? (caddr form)) (caddr form)))
         ;; 'public #t in the form: M-x offers the stub before the file loads
         (when (autoload--public? form) (command-public! (cadr form))))
        ((and (pair? form) (eq? (car form) 'define)
              (pair? (cdr form)) (pair? (cadr form)) (symbol? (car (cadr form))))
         (autoload (car (cadr form)) file))
        ((and (pair? form) (eq? (car form) 'defun) (autoload--defun-parts form))
         (let* ((parts (autoload--defun-parts form))
                (name (car parts))
                (doc (cadr parts))
                (interactive? (caddr parts))
                (public? (cadddr parts)))
           (if interactive?
               (begin
                 (autoload-command (symbol->string name) file doc)
                 (when public? (command-public! (symbol->string name))))
               (autoload name file))))
        ;; (autoload-modes "a-mode" ...): the file's major modes, named
        ;; where a spec computes them; the file is this one
        ((and (pair? form) (eq? (car form) 'autoload-modes))
         (for-each (lambda (name) (autoload-mode name file)) (cdr form)))
        (else (eval form))))

;; the autoload files in DIR: every .scm but the tests, as library names
(define (autoload--candidates dir)
  (filter (lambda (name)
            (and (string-suffix? ".scm" name)
                 (not (string-suffix? "-test.scm" name))))
          (list-dir dir)))

;; the stubs of one file carry that file's package and origin, as its
;; definitions will; the cookie proves nothing about effects, so they are
;; unknown until the file loads. The stamps go back after the file.
(define (autoload--install-file! path forms)
  (let ((pkg *loading-package*)
        (ns *loading-namespace*)
        (org *loading-origin*)
        (dom *catalog-domain*)
        (eff *catalog-effects*))
    (unwind-protect
      (lambda ()
        (origin! (load--origin path))
        (package! (string->symbol (load--library-name path)))
        (domain! 'unknown)
        (effects! '(unknown))
        (for-each
         (lambda (form)
           (report-errors (string-append "autoload cookie in " path " did not install")
             (lambda () (autoload-install-form! form path))))
         forms))
      (lambda ()
        (set! *loading-package* pkg)
        (set! *loading-namespace* ns)
        (set! *loading-origin* org)
        (set! *catalog-domain* dom)
        (set! *catalog-effects* eff)))))

;; (autoload-harvest! [DIRS]) installs the cookies of every file in DIRS
;; (load-path by default) whose feature is not provided. Returns the files
;; it read. A file whose cookie form fails to install is reported and
;; skipped; it never stops the harvest.
(defun (autoload-harvest! &optional dirs)
  "install the ;;;###autoload cookies of every unprovided file in DIRS (load-path); returns the files read"
  (declare (domain files) (effects write))
  (let ((read '()))
    (for-each
     (lambda (dir)
       (for-each
        (lambda (name)
          (let ((path (string-append dir "/" name)))
            (unless (featurep (string->symbol (load--library-name path)))
              (let ((forms (autoload-cookies path)))
                (when (pair? forms)
                  (set! read (cons path read))
                  (autoload--install-file! path forms))))))
        (autoload--candidates dir)))
     (or dirs load-path))
    (reverse read)))


(domain! 'unknown)
(effects! '(unknown))

;;; --- M-x and eval ----------------------------------------------------------

;; what a command name means in a prompt: how to reach it, and what it
;; does. Two fields, so the docs line up under each other whether or not
;; the command above them has a binding.
(define (command-annotation c)
  ;; one prompt asks for every command: find the buffer's key table once
  (let ((keys (annotate-once (list 'command-keys (current-buffer))
                             (lambda () (caddr (keymap--flat (current-buffer)))))))
    (list (or (alist-get keys c) "") (command-doc c))))

(define (command-hints names)
  "the M-x hint of each of NAMES, as annotate joins command-annotation: the key padded to the widest key, then the doc"
  ;; one pass, no memo and no generic widths: the first M-x of a mode pays this
  (let* ((keys (caddr (keymap--flat (current-buffer))))
         (ks (map (lambda (c) (or (alist-get keys c) "")) names))
         (w (fold (lambda (m k) (max m (string-length k))) 0 ks)))
    (let loop ((ns names) (ks ks) (out '()))
      (if (null? ns)
          (reverse out)
          (let ((d (command-doc (car ns))) (k (car ks)))
            (loop (cdr ns) (cdr ks)
                  (cons (if (equal? d "") k (string-append (string-pad-right k w) "  " d))
                        out)))))))


(domain! 'commands)
(effects! '(pure))

;; a command whose name holds -- is a package's own helper, such as the
;; one a keymap makes for each key: keys run it, M-x does not list it
(define (command-internal? name)
  (string-contains? name "--"))
(public! 'command-internal? "(command-internal? NAME) — #t when command NAME holds --, a package's own helper that M-x does not list")

(effects! '(read))

;; Mode scoping, as Emacs's (interactive nil MODES): a command names its
;; modes where it is defined, with define-command's 'modes, or later with
;; command-modes!; a command with no modes is offered everywhere. An app's
;; commands are offered in the app alone, its entry command everywhere
;; (apps.scm). M-x and the palette ask command-applicable?, and
;; command-mode-scoping #f turns it off.
;;
;; With command-public-only on, a package's command that names no modes
;; is private: offered only where its package's modes are on or a map of
;; the buffer binds it. Public without a mark: the editor's own commands,
;; mode toggles, app entries, commands the global map binds, and commands
;; marked with define-command's 'public #t or command-public!.

;; NAMES less every name in GONE, sorted: one sort, not a member scan per
;; name. A name in GONE sorts before the same name in NAMES.
(define (names-less names gone)
  (let loop ((rows (sort (append (map (lambda (g) (list g 0)) gone)
                                 (map (lambda (n) (list n 1)) names))))
             (last #f)
             (out '()))
    (cond ((null? rows) (reverse out))
          ((equal? (cadr (car rows)) 0) (loop (cdr rows) (car (car rows)) out))
          ((equal? (car (car rows)) last) (loop (cdr rows) last out))
          (else (loop (cdr rows) last (cons (car (car rows)) out))))))

(define (command--map-commands m)
  (filter string? (map cadr (or (ignore-errors (lambda () (keymap-bindings m))) '()))))

;; every mode name active in BUF, as strings: its major mode, every parent it
;; derives from, and each map in MAPS whose name ends in "-map"
(define (command--active-modes buf maps)
  (let* ((chain (let loop ((m (and (buffer-exists? buf) (buffer-local-value 'mode-name buf))) (seen '()))
                  (if (or (not m) (member m seen))
                      seen
                      (loop (mode-parent m) (cons m seen)))))
         (from-maps (filter (lambda (x) x)
                            (map (lambda (n)
                                   (let ((k (string-length n)))
                                     (if (and (> k 4) (equal? (substring n (- k 4) k) "-map"))
                                         (substring n 0 (- k 4))
                                         #f)))
                                 maps))))
    (append chain from-maps)))

(define (command--mode-in? mode active)
  (member (if (symbol? mode) (symbol->string mode) mode) active))

;; kept across a reload of this file: packages mark their commands once
(define *command-public* (if (boundp '*command-public*) *command-public* '()))
(define *command--private* (list #f '()))

(define (command-public! &rest names)
  (for-each (lambda (n)
              (unless (member n *command-public*)
                (set! *command-public* (cons n *command-public*))))
            (if (and (pair? names) (pair? (car names))) (car names) names))
  (set! *command-generation* (+ *command-generation* 1))
  names)

;; the private commands as ((NAME MODES) ...), MODES its package's modes;
;; built once for each set of commands and catalog
(define (command--private-rows names)
  (let ((key (list *command-generation* (length names)
                   (if (boundp 'catalog-generation) (catalog-generation) 0))))
    (if (equal? (car *command--private*) key)
        (cadr *command--private*)
        (let* ((cat (if (boundp 'catalog) (catalog) '()))
               (pkg-modes (fold (lambda (acc e)
                                  (if (equal? (plist-get e 'kind) "mode")
                                      (let* ((p (plist-get e 'package)) (row (assoc p acc)))
                                        (alist-put acc p (cons (plist-get e 'name) (if row (cadr row) '()))))
                                      acc))
                                '() cat))
               (scopes (if (boundp 'app-command-scopes) (app-command-scopes names) '()))
               (open (append (map car *command-modes*) *command-public*
                             (map car scopes)
                             (if (boundp '*app-entries*) *app-entries* '())
                             (command--map-commands "global")))
               (tagged (sort (append
                               (map (lambda (g) (list g 0)) open)
                               (filter (lambda (x) x)
                                       (map (lambda (e)
                                              (let ((n (plist-get e 'name)))
                                                (and (equal? (plist-get e 'kind) "command")
                                                     (not (equal? (plist-get e 'namespace) "core"))
                                                     (plist-get e 'package)
                                                     (not (string-suffix? "-mode" n))
                                                     (not (command-internal? n))
                                                     (list n 1 (plist-get e 'package)))))
                                            cat)))))
               (private (let loop ((rs tagged) (last #f) (out '()))
                          (cond ((null? rs) (reverse out))
                                ((equal? (cadr (car rs)) 0) (loop (cdr rs) (car (car rs)) out))
                                ((equal? (car (car rs)) last) (loop (cdr rs) last out))
                                (else
                                 (let* ((r (car rs))
                                        (row (assoc (caddr r) pkg-modes)))
                                   (loop (cdr rs) (car r)
                                         (cons (list (car r) (if row (cadr row) '())) out))))))))
          (set! *command--private* (list key private))
          private))))

(define (command--private-out names open active)
  (if (and (boundp 'command-public-only) command-public-only)
      (names-less
        (map car (remove (lambda (row)
                           (any (lambda (m) (command--mode-in? m active)) (cadr row)))
                         (command--private-rows names)))
        open)
      '()))

(define (commands-out-of-scope buf &optional names)
  (if (and (boundp 'command-mode-scoping) (not command-mode-scoping))
      '()
      (let* ((maps (or (ignore-errors (lambda () (buffer-keymaps buf))) '()))
             (active (command--active-modes buf maps))
             (open (apply append (map command--map-commands
                                      (append (list "global") (global-minor-maps) maps))))
             ;; no modes is everywhere
             (named (map car (remove (lambda (row)
                                       (or (null? (cadr row))
                                           (any (lambda (m) (command--mode-in? m active)) (cadr row))))
                                     *command-modes*))))
        ;; an app's commands are offered in the app alone (apps.scm)
        (append named
                (command--private-out (or names (command-names)) open active)
                (if (boundp 'app-commands-out-of-scope) (app-commands-out-of-scope buf open names) '())))))

(define (command-applicable? name &optional buf)
  (not (member name (commands-out-of-scope (or buf (current-buffer))))))

;; the names M-x offers, as vertico sorts them: the shortest first, then
;; A-Z; history-order puts the recent ones before them all. A command of a
;; mode this buffer is not in is left out.
(define *command-tiers* (list -1 '()))  ;; (KEY ((NAME TIER) ...)), sorted by NAME

(define (command--app-packages)
  "The packages that ship as apps: the files of scheme/apps, and of a
   release's apps directory."
  (let ((root (compos-project-dir)))
    (let loop ((dirs (append (if root (list (string-append root "/scheme/apps")) '())
                             (list (string-append (compos-priv-dir) "/apps"))))
               (acc '()))
      (if (null? dirs)
          acc
          (let ((es (ignore-errors (lambda () (directory-entries (car dirs))))))
            (loop (cdr dirs)
                  (append acc
                          (if (and (pair? es) (not (symbol? (car es))))
                              (filter (lambda (n) n)
                                      (map (lambda (en)
                                             (let* ((n (plist-get en 'name)) (k (string-length n)))
                                               (cond ((and (> k 1) (equal? (substring n (- k 1) k) "/")) (substring n 0 (- k 1)))
                                                     ((and (> k 4) (equal? (substring n (- k 4) k) ".scm")
                                                           (not (and (> k 9) (equal? (substring n (- k 9) k) "-test.scm"))))
                                                      (substring n 0 (- k 4)))
                                                     (else #f))))
                                           es))
                              '()))))))))

(define (command--tiers names)
  "Each command's tier for M-x, as ((NAME TIER) ...) sorted by NAME: 0 the
   editor's own (namespace core), 1 a package's, 2 an app's. Built once for
   each set of commands."
  (if (= (car *command-tiers*) (length names))
      (cadr *command-tiers*)
      (let* ((apps (command--app-packages))
             (rows (map (lambda (e)
                          (list (plist-get e 'name)
                                (cond ((equal? (plist-get e 'namespace) "core") 0)
                                      ((member (plist-get e 'package) apps) 2)
                                      (else 1))))
                        (filter (lambda (e) (equal? (plist-get e 'kind) "command"))
                                (if (boundp 'catalog) (catalog) '()))))
             (sorted (sort rows)))
        (set! *command-tiers* (list (length names) sorted))
        sorted)))

(define (command--with-tiers names tiers)
  ;; NAMES sorted, TIERS sorted by name: one walk gives each name its tier;
  ;; a command the catalog does not know is a package's
  (let loop ((ns names) (ts tiers) (acc '()))
    (cond ((null? ns) acc)
          ((or (null? ts) (string<? (car ns) (car (car ts))))
           (loop (cdr ns) ts (cons (list 1 (string-length (car ns)) (car ns)) acc)))
          ((equal? (car ns) (car (car ts)))
           (loop (cdr ns) (cdr ts) (cons (list (cadr (car ts)) (string-length (car ns)) (car ns)) acc)))
          (else (loop ns (cdr ts) acc)))))

(define (command-candidates)
  ;; the editor's own commands first, then the packages', then the apps';
  ;; the shorter name first within each
  (let* ((names (command-names))
         (out (commands-out-of-scope (current-buffer) names))
         (shown (sort (filter (lambda (n) (not (command-internal? n)))
                              (names-less names out)))))
    (map caddr (sort (command--with-tiers shown (command--tiers names))))))

;; The annotated M-x rows, (NAME HINT ...) in command-candidates order. A
;; build walks every command's scope, key and doc, so the rows are kept per
;; buffer until its keymaps, its mode or the command table change. The key
;; holds the buffer's own ladder, not *keymap-generation*: that counts every
;; buffer's keymap facts, and a busy editor moves it many times a minute.
;; The ladder is keyed by what its maps hold, not by the buffer's own map
;; name, so a buffer of the same mode and maps takes the rows already built.
(define *command-rows-cache* '())

(define (command-rows--key buf)
  ;; the editing state adds and drops its maps on every landing and every
  ;; first command after it; the key leaves them out, so a return to a
  ;; buffer does not rebuild the list once per state
  (let* ((ro (and (buffer-exists? buf) (buffer-read-only? buf)))
         (es (map keymap--key *editing-state-maps*))
         (facts (keymap--facts buf))
         (minor (plist-get facts 'minor-maps)))
   (list (let ((own (keymap--key buf)))
          (map (lambda (m) (if (equal? (car m) own) (list 'own (cadr m)) m))
               (remove (lambda (m) (member (car m) es)) (keymap--ladder buf ro))))
        (plist-put facts 'minor-maps (remove (lambda (m) (member m es)) (or minor '())))
        (buffer-local-value 'mode-name buf)
        ro
        *command-generation*
        (if (boundp 'catalog-generation) (catalog-generation) 0)
        (if (boundp '*app-entries*) (length *app-entries*) 0)
        (if (boundp '*list-modes*) (length *list-modes*) 0)
        (length (hook-functions 'candidate-face))
        (and (boundp 'command-mode-scoping) command-mode-scoping)
        (and (boundp 'command-public-only) command-public-only))))

(define (command-rows)
  (let* ((buf (current-buffer))
         (key (command-rows--key buf))
         (mine (alist-get *command-rows-cache* buf))
         (kept (if (and mine (equal? (car mine) key))
                   mine
                   (find (lambda (k) (equal? (car k) key)) (map cadr *command-rows-cache*)))))
    (if kept
        (begin
          (unless (eq? kept mine)
            (set! *command-rows-cache*
              (take (alist-put (alist-delete *command-rows-cache* buf) buf kept) 16)))
          (cdr kept))
        (let ((rows (annotate 'command (command-candidates))))
          (set! *command-rows-cache*
            (take (alist-put (alist-delete *command-rows-cache* buf) buf (cons key rows)) 16))
          rows))))
(public! 'command-rows
  "(command-rows) -- the M-x rows for the current buffer, as the palette and M-x show them; kept per buffer until its keymaps, mode or the command table change")

(public! 'command-candidates
  "(command-candidates) -- the M-x command names for the current buffer, in scope and not internal, the editor's own first, then the packages', then the apps'")

;; ROWS with the names in history KEY first, newest first, like history-order.
(define (command-rows-by-history key rows)
  (let ((hist (filter (lambda (h) (assoc h rows)) (history-items key))))
    (append (map (lambda (h) (assoc h rows)) hist)
            (filter (lambda (r) (not (member (car r) hist))) rows))))

(effects! '(read))
(public! 'command-rows-by-history
  "(command-rows-by-history KEY ROWS) -- ROWS with the ones named in history KEY first, most recent first, then the rest in their order")

(effects! '(write))

(define (command-modes! name modes)
  (set! *command-modes* (alist-put *command-modes* name modes))
  (set! *command-generation* (+ *command-generation* 1))
  name)

;; a generated command a package binds in each mode it installs into
(define (command-modes-add! name mode)
  (let* ((row (assoc name *command-modes*))
         (modes (if row (cadr row) '())))
    (if (member mode modes) name (command-modes! name (append modes (list mode))))))

(public! 'command-modes!
  "(command-modes! NAME '(MODE ...)) -- offer command NAME in M-x and the palette only in buffers of those modes, as define-command's 'modes and Emacs's (interactive nil MODE ...) do; '() offers it in every buffer")
(public! 'command-modes-add!
  "(command-modes-add! NAME MODE) -- add MODE to the modes that offer command NAME; for a generated command a package binds in each mode it sets up")
(public! 'command-public!
  "(command-public! NAME ...) or (command-public! '(NAME ...)) -- offer these commands in M-x everywhere when command-public-only is on, as define-command's 'public #t does")
(public! 'command-private-rows
  "(command-private-rows) -- the commands command-public-only hides outside their package's modes, as ((NAME MODES) ...)")
(define (command-private-rows) (command--private-rows (command-names)))
(public! 'command-applicable?
  "(command-applicable? NAME [BUF]) -- #t when command NAME is for BUF: no modes, or one of its modes is on there")
(public! 'commands-out-of-scope
  "(commands-out-of-scope BUF) -- the commands whose modes are not on in BUF")

(effects! '(read))

(domain! 'processes)
(effects! '(write execute))

(define (command--app-rows rows)
  ;; the apps M-x launches, as ROWS draws their entry commands. Only a phone
  ;; frame shows the Apps/Commands tabs; desktop and web pages show commands only
  (if (or (not (boundp 'app-registry-entries))
          (not (and (boundp 'frame-local) (frame-local 'phone)))
          (and (boundp '*chrome-from-page*) *chrome-from-page*))
      '()
      (map (lambda (e) (or (assoc (car e) rows) e)) (app-registry-entries))))

(define-command "execute-extended-command"
  "Run a command by name; on mobile, show tabs for apps and commands"
  (lambda ()
    ;; M-x itself finishes before its minibuffer callback runs. Preserve the
    ;; raw prefix across that boundary, then consume it after the selected
    ;; command has had the same view it would get from a direct keybinding.
    (let* ((prefix (current-prefix-arg))
           (all (command-rows))
           (rows (command-rows-by-history 'M-x all))
           (apps (command-rows-by-history 'M-x (command--app-rows all)))
           (tabbed? (pair? apps))
           (tab (if tabbed? 'apps 'commands))
           ;; typed text finds the commands too, below the apps it names
           (both (if tabbed? (append apps (remove (lambda (row) (assoc (car row) apps)) rows)) rows))
           (typed "")
           (wide #f)
           (launcher! (lambda ()
                        (set! wide (not (equal? typed "")))
                        (minibuffer-set-candidates! (if wide both apps))))
           (app-left? (lambda ()
                        (any (lambda (row) (assoc (if (pair? row) (car row) row) apps))
                             (minibuffer--filtered))))
           (step! #f)
           ;; #t while the typed text, not the user, chose the Commands tab
           (auto #f)
           (done! (lambda ()
                    (set! *mb-history-key* #f)
                    (when tabbed? (set! *mb-tab-fn* #f) (set! *mb-leader-fn* #f)))))
      (set! *mb-history-key* 'M-x)
      (set! *mb-history-pos* -1)
      (minibuffer-read* "M-x " (if tabbed? apps rows)
        (list (list 'confirm
                (lambda (cmd)
                  (done!)
                  (history-push! 'M-x cmd)
                  (when prefix (set-prefix-arg! prefix))
                  (run-command cmd)
                  (when prefix (set-prefix-arg! #f))))
              (list 'cancel done!)
              ;; a command's name typed at once still runs it: text that is no
              ;; app goes on in Commands, and an empty prompt is back on Apps
              (list 'change
                (lambda (input)
                  (set! typed input)
                  (cond ((not step!) #f)
                        ((equal? input "")
                         (cond (auto (step! 1))
                               ((and wide (eq? tab 'apps)) (launcher!))))
                        ((not (eq? tab 'apps)) #f)
                        ((or (not (app-left?))
                             (and (assoc input rows) (not (assoc input apps))))
                         (step! 1)
                         (set! auto #t))
                        ((not wide) (launcher!)))))
              (list 'style #f)))
      (when tabbed?
        (minibuffer-tabbed! '((apps "Apps") (commands "Commands")) tab
          (lambda (to)
            (set! tab to)
            (set! auto #f)
            (if (eq? to 'apps) (launcher!) (minibuffer-set-candidates! rows))))
        (set! step! *mb-tab-fn*)
        ;; TAB completes the name here, as it always has
        (set! *mb-fold-fn* #f)))))

(domain! 'unknown)
(effects! '(unknown))

;; One form, run and forgotten, is still a form you ran: M-p in this prompt
;; walks it back. The ring is 'scheme-eval, which the *scheme* buffer walks
;; too (repl.scm), so the two surfaces have one past between them.
(define-command "eval-expression" "Evaluate a Scheme expression from the minibuffer"
  (lambda ()
    (completing-read "Eval: " '()
      (lambda (src) (message (value->string (eval-string src))))
      'history 'scheme-eval)))

;;; --- live eval: the editor is its own REPL -----------------------------------

(define (echo-value v) (message (string-append "=> " (value->string v))))

(define (char-before i)
  (if (> i 0) (buffer-substring (- i 1) i) #f))

(define (eval-skip-ws-back i)
  (if (member (char-before i) '(" " "\n" "\t"))
      (eval-skip-ws-back (- i 1))
      i))

;; matching opener for the closer just before i (naive about escaped quotes)
(define (sexp-open-before i depth in-str)
  (if (= i 0) 0
      (let ((c (char-before i)))
        (cond
          (in-str (sexp-open-before (- i 1) depth (not (equal? c "\""))))
          ((equal? c "\"") (sexp-open-before (- i 1) depth #t))
          ((equal? c ")") (sexp-open-before (- i 1) (+ depth 1) #f))
          ((equal? c "(") (if (= depth 1) (- i 1)
                              (sexp-open-before (- i 1) (- depth 1) #f)))
          (else (sexp-open-before (- i 1) depth #f))))))

(define (atom-start i)
  (if (or (= i 0) (member (char-before i) '(" " "\n" "\t" "(" ")")))
      i
      (atom-start (- i 1))))

(define (last-sexp-start p)
  (if (equal? (char-before p) ")")
      (sexp-open-before p 0 #f)
      (atom-start p)))

(define-command "eval-last-sexp" "Evaluate the region, else the sexp before point, and echo the value"
  (lambda ()
    ;; A selection is an explicit statement of what to run, so it wins
    ;; over the sexp before point. With no selection this is the Emacs
    ;; command unchanged. region-action-bounds, not the raw mark, so a
    ;; mode's region lifter still says what its selection covers.
    (let* ((buf (current-buffer))
           (bounds (region-action-bounds))
           (rs (car bounds))
           (re (cadr bounds)))
      (if (< rs re)
          (echo-value (eval-region buf rs re))
          (let* ((p (eval-skip-ws-back (point)))
                 (s (last-sexp-start p)))
            (if (< s p)
                (echo-value (eval-region buf s p))
                (message "No sexp before point")))))))

(define-command "eval-buffer" "Evaluate the current buffer as Scheme"
  (interactive 'b) eval-buffer 'show echo-value)
(catalog-meta! 'command "eval-buffer" 'domain 'commands 'effects '(write execute))

(define-command "eval-region" "Evaluate the region as Scheme"
  (interactive (lambda (k)
                 (if (mark)
                     (k (list (current-buffer) (region-beginning) (region-end)))
                     (message "No region — set the mark first (C-SPC)"))))
  eval-region 'show echo-value)

;; hot-reload a Scheme file into the live session (stdlib included)
(define-command "load-file" "Load a Scheme file into the live session"
  (lambda ()
    (read-file-name "Load file: "
      (lambda (path)
        (load path)
        (message (string-append "Loaded " path))))))


;;; --- daemon control ----------------------------------------------------------

(domain! 'system)
(effects! '(destroy execute))

;; A restart saves the desktop first, so every buffer and window comes back.
;; Interactive use asks once. An agent tool uses the shared permission policy:
;; modes can grant this command with allow-command-when!.
(define (restart-daemon-now!)
  (if (daemon-restart!)
      (message "Restarting…")
      (message "Restart refused")))

(define-command "restart-daemon" "Save the desktop and restart the daemon"
  (lambda ()
    (let ((tool-buf (and (boundp (quote llm-tool-buffer)) (llm-tool-buffer))))
      (if tool-buf
          (let ((verdict
                  (permit? tool-buf "restart-daemon" "command" "")))
            (if (member verdict '(allow allow-always))
                (restart-daemon-now!)
                (error "restart-daemon requires user permission")))
          (y-or-n "Restart the daemon?" restart-daemon-now!)))))

(domain! 'unknown)
(effects! '(unknown))

