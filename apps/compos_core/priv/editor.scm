;;; editor.scm --- the editor, in Scheme.
;;;
;;; The Elixir core knows nothing about what keys mean or what commands do.
;;; Everything here is userland: redefine any of it from init.scm or M-:.

;;; --- wrapping a function once -----------------------------------------------
;;; The editor wraps a function by defining a wrapper under the wrapped
;;; name, and calling the original under a second name. Scheme must capture
;;; the original ONE time. A whole-file reload evaluates the capturing form
;;; again, and the wrapped name then holds the wrapper: a second capture
;;; points the wrapper at itself, and the next call recurses until the heap
;;; bound stops it. On 2026-09-10 define-command--raw took that path, and
;;; the daemon could define no command again.
;;;
;;; So a capture keeps its first value, the way defvar keeps a variable.
;;;
;;; A wrapped PRIMITIVE needs no capture at all: `Compos.Core.SchemeRawNames`
;;; registers the raw name in Elixir, which also keeps it repairable with
;;; `M-x reload-scheme`. Use alias-once! to wrap a Scheme function, the way
;;; custom.scm wraps load-theme.

(define (alias-once! name target)
  (unless (boundp name) (set-symbol-value! name (symbol-value target)))
  name)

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

;;; --- package context and the shared catalog ---------------------------------
;;; Scheme's callable globals deliberately stay flat.  These two stamps are
;;; metadata: the loader changes them while evaluating a file so every public
;;; thing can say who owns it and which vocabulary it belongs to.

(define *loading-package* 'editor)
(define *loading-namespace* 'core)
(define *loading-origin* 'bundled)
(define *catalog-domain* 'unknown)
(define *catalog-effects* '(unknown))

(define (package! name &optional namespace)
  (set! *loading-package* name)
  (set! *loading-namespace* (or namespace name))
  (set! *catalog-domain* 'unknown)
  (set! *catalog-effects* '(unknown))
  name)

(define (namespace! name) (set! *loading-namespace* name))
(define (origin! name) (set! *loading-origin* name))
(define (domain! name) (set! *catalog-domain* name))
(define (effects! effects) (set! *catalog-effects* effects))

;; Catalog entries are plists.  KIND says how to use an entry; PACKAGE says
;; who may replace it on reload; NAMESPACE is its stable display vocabulary;
;; DOMAIN is the subject area; EFFECTS say what invoking it may do.
(define *catalog* '())

;; Once the editor settles the catalog moves out of the environment table
;; into a frozen term that is read in place, and *catalog* holds '(). So no
;; caller ever sees the frozen form: every reader asks catalog--entries and
;; every writer calls catalog--thaw! first. The key is this session's own,
;; and survives a reload of this form, so a reload never hides the catalog.
(define *catalog--frozen-key*
  (if (boundp '*catalog--frozen-key*)
      *catalog--frozen-key*
      (list 'catalog (monotonic-ms))))

(define (catalog--entries)
  "every catalog entry, newest first, frozen or not"
  (let ((f (and (boundp 'frozen) (frozen *catalog--frozen-key*))))
    (if (and (pair? f) (eq? (car f) 'catalog)) (cdr f) *catalog*)))

(define (catalog--thaw!)
  "bring a frozen catalog back into *catalog* before a write"
  (let ((f (and (boundp 'frozen) (frozen *catalog--frozen-key*))))
    (when (and (pair? f) (eq? (car f) 'catalog))
      (set! *catalog* (cdr f))
      (frozen-put! *catalog--frozen-key* #f))))

(define (catalog-freeze!)
  "move the catalog out of the environment table; answer the entry count"
  (when (and (pair? *catalog*) (boundp 'frozen-put!))
    (frozen-put! *catalog--frozen-key* (cons 'catalog *catalog*))
    (set! *catalog* '()))
  (length (catalog--entries)))

;; Deriving an index from the catalog costs more than reading it, so a
;; reader caches what it built and checks this counter to know the cache
;; still answers. Every write to *catalog* moves it.
(define *catalog-gen* 0)

(define (catalog-generation) *catalog-gen*)

(define (catalog--touch!) (set! *catalog-gen* (+ *catalog-gen* 1)))

;; One key string per live entry, for the registration fast path. The
;; `member` builtin runs in Elixir, so a fresh load asks "seen before?"
;; without an interpreted scan; only a re-registration pays the rebuild.
;; Load-time registration was O(n^2) in interpreted frames without this —
;; the whole 15s boot.
(define *catalog-keys* '())

;; What catalog-meta! declared, by catalog key. A redefinition registers the
;; name again from the scope in force; these declarations go back on top, so
;; a partial reload that skips the trailing catalog-meta! keeps the stamp.
(define *catalog-overrides* '())

(define (catalog--source entry)
  (catalog--put entry 'metadata-source
    (if (and (not (equal? (catalog--get entry 'domain) "unknown"))
             (not (member "unknown" (catalog--get entry 'effects))))
        "declared" "unknown")))

(define (catalog--key k n qualified)
  (string-append k ":" (if (equal? k "component") qualified n)))

(define catalog--get plist-get)
(define catalog--put plist-put)

(define (catalog--string x)
  (cond ((string? x) x)
        ((symbol? x) (symbol->string x))
        (else (value->string x))))

;; The entry computes these keys, so a copy in meta made the same key
;; appear twice. plist-get reads the first, so the duplicate was invisible
;; to a reader and visible to anything that walks the entry.
(define catalog--computed-keys
  '(kind name qualified-name package namespace origin domain effects
    metadata-source doc))

(define (catalog--strip-computed pl)
  (cond ((or (null? pl) (null? (cdr pl))) '())
        ((member (car pl) catalog--computed-keys)
         (catalog--strip-computed (cdr (cdr pl))))
        (else (cons (car pl)
                    (cons (cadr pl) (catalog--strip-computed (cdr (cdr pl))))))))

(define (catalog-register! kind name doc &rest meta)
  (let* ((n (catalog--string name))
         (k (catalog--string kind))
         (ns (or (catalog--get meta 'namespace) *loading-namespace*))
         (pkg (or (catalog--get meta 'package) *loading-package*))
         (qualified (or (catalog--get meta 'qualified-name)
                        (string-append (catalog--string ns) "/" n)))
         (domain (or (catalog--get meta 'domain) *catalog-domain*))
         (effects (or (catalog--get meta 'effects) *catalog-effects*))
         ;; The source declares the metadata, or the entry says it does not
         ;; know. A guess here becomes a permission input, so there is none.
         (declared? (and (not (equal? domain 'unknown))
                         (not (member 'unknown effects))))
         (entry (append
                  (list 'kind k 'name n
                        'qualified-name qualified 'package (catalog--string pkg)
                        'namespace (catalog--string ns)
                        'origin (catalog--string *loading-origin*)
                        'domain (catalog--string domain)
                        'effects (map catalog--string effects)
                        'metadata-source (if declared? "declared" "unknown")
                        'doc doc)
                  (catalog--strip-computed meta))))
    (let* ((key (catalog--key k n qualified))
           (override (assoc key *catalog-overrides*))
           (entry (if override (catalog--source (catalog--merge entry (cdr override))) entry)))
      (catalog--thaw!)
      (if (member key *catalog-keys*)
          (set! *catalog*
            (cons entry
                  (if (equal? k "component")
                      (remove-plists *catalog* 'kind k 'qualified-name qualified)
                      (remove-plists *catalog* 'kind k 'name n))))
          (begin
            (set! *catalog* (cons entry *catalog*))
            (set! *catalog-keys* (cons key *catalog-keys*))))
      (catalog--changed! entry))))

;; every write ends here: the generation moves and apropos hears about it
(define (catalog--changed! entry)
  (catalog--touch!)
  ;; A burst of writes, such as a package load, freezes once it is over.
  (when (boundp 'debounce!)
    (debounce! "catalog-freeze" 3000 (lambda (_) (catalog-freeze!)) #f))
  (when (boundp (quote apropos-catalog-changed!))
    (apropos-catalog-changed! entry))
  entry)

;; drop one entry, and its key; a name the catalog does not hold costs nothing
(define (catalog-forget! kind name)
  (let ((e (catalog-entry kind name)))
    (when e
      (let ((k (catalog--string kind)))
        (set! *catalog-keys*
          (remove (lambda (x) (equal? x (catalog--key k (catalog--get e 'name)
                                                        (catalog--get e 'qualified-name))))
                  *catalog-keys*))
        (let ((key (catalog--key k (catalog--get e 'name) (catalog--get e 'qualified-name))))
          (set! *catalog-overrides*
            (alist-delete *catalog-overrides* key)))
        (catalog--thaw!)
        (set! *catalog*
          (remove-plists *catalog* 'kind k 'qualified-name (catalog--get e 'qualified-name)))
        (catalog--changed! #f)))
    (and e #t)))

(define (catalog) (reverse (catalog--entries)))

(define (catalog-entry kind name)
  (let ((k (catalog--string kind)) (n (catalog--string name)))
    (if (and (equal? k "component") (string-contains? n "/"))
        (find-plist (catalog--entries) 'kind k 'qualified-name n)
        (find-plist (catalog--entries) 'kind k 'name n))))

(define (catalog--merge entry meta)
  (if (or (null? meta) (null? (cdr meta)))
      entry
      (catalog--merge (catalog--put entry (car meta) (cadr meta))
                      (cdr (cdr meta)))))

;; domain and effects reach an entry as strings, whichever door they come
;; through. A symbol here made the same domain appear twice in a facet list.
(define (catalog--normalise-meta meta)
  (cond ((or (null? meta) (null? (cdr meta))) meta)
        ((equal? (car meta) 'domain)
         (cons 'domain (cons (catalog--string (cadr meta))
                             (catalog--normalise-meta (cdr (cdr meta))))))
        ((equal? (car meta) 'effects)
         (cons 'effects (cons (map catalog--string (cadr meta))
                              (catalog--normalise-meta (cdr (cdr meta))))))
        (else (cons (car meta) (cons (cadr meta)
                                     (catalog--normalise-meta (cdr (cdr meta))))))))

;; An explicit declaration wins over the scope in force. Packages use this for
;; one entry in a mixed section, and the entry then counts as declared.
(define (catalog-meta! kind name &rest meta)
  (let ((old (catalog-entry kind name)))
    (if (not old)
        #f
        (let* ((meta (catalog--normalise-meta meta))
               (updated (catalog--source (catalog--merge old meta)))
               (key (catalog--key (catalog--get old 'kind) (catalog--get old 'name)
                                  (catalog--get old 'qualified-name)))
               (before (assoc key *catalog-overrides*)))
          (set! *catalog-overrides*
            (cons (cons key (catalog--merge (if before (cdr before) '()) meta))
                  (alist-delete *catalog-overrides* key)))
          (catalog--thaw!)
          (set! *catalog*
            (cons updated
                  (remove-plists *catalog* 'kind (catalog--get old 'kind)
                                 'qualified-name (catalog--get old 'qualified-name))))
          (catalog--changed! updated)))))

;; Commands are an Elixir registry underneath, but this wrapper gives every
;; declaration the same package/domain/effect metadata as Scheme APIs.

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
(define (define-command name &rest args)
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

;;; --- public API registry -----------------------------------------------------
;;; The supported surface, curated: name + one-line doc. Everything else in
;;; the global namespace is implementation detail — callable, but private by
;;; convention. The LLM's apropos searches this registry by default, so
;;; the model discovers a documented API instead of hundreds of internals.
;;; Declare yours next to its definition: (public! 'my-fn "what it does").

;;; Every entry is (NAME DOC SIG CATEGORY).
;;;
;;; The signature comes out of the doc, because the house convention
;;; already writes one: "(fn ARGS) — what it does". Ninety-five of these
;;; were written that way before anything parsed them, so public! splits
;;; the string rather than making every caller say it twice. A doc with no
;;; leading form gets "(name)".
;;;
;;; The category comes from (category! 'name), which holds until the next
;;; one — declared once per section instead of once per entry. An agent
;;; asking "what can I do with windows" wants the category, not a regex.

(define *public-category* 'unknown)

(define (category! name)
  (set! *public-category* name)
  (domain! name))

;; the balanced leading form of DOC, and the rest with its dash removed
(define (public--split doc)
  (if (not (string-prefix? "(" doc))
      (list #f doc)
      (let loop ((i 0) (depth 0))
        (cond
          ((>= i (string-byte-length doc)) (list #f doc))
          ((equal? (substring-bytes doc i (+ i 1)) "(") (loop (+ i 1) (+ depth 1)))
          ((equal? (substring-bytes doc i (+ i 1)) ")")
           (if (= depth 1)
               (list (substring-bytes doc 0 (+ i 1))
                     (public--undash
                       (substring-bytes doc (+ i 1) (string-byte-length doc))))
               (loop (+ i 1) (- depth 1))))
          (else (loop (+ i 1) depth))))))

(define (public--undash rest)
  (let ((s (string-trim rest)))
    (cond ((string-prefix? "— " s) (string-trim (substring-bytes s 4 (string-byte-length s))))
          ((string-prefix? "-> " s) (string-trim (substring-bytes s 3 (string-byte-length s))))
          ((string-prefix? "-- " s) (string-trim (substring-bytes s 3 (string-byte-length s))))
          (else s))))

;; A public function is a catalog entry of kind function, nothing more:
;; the doc, the signature split out of it, and the category it was
;; declared under. public-api and public-entry read the catalog back in
;; the shape their callers know: (NAME DOC SIG CATEGORY).
(define (public! name doc &optional category)
  (let* ((n (symbol->string name))
         (parts (public--split doc))
         (sig (or (car parts) (string-append "(" n ")")))
         (text (car (cdr parts)))
         (cat (or category *public-category*)))
    (catalog-register! 'function n text
      'domain cat 'category cat 'signature sig 'use sig)))

(define (public--tuple e)
  (list (catalog--get e 'name) (catalog--get e 'doc)
        (catalog--get e 'signature)
        (or (catalog--get e 'category) (string->symbol (catalog--get e 'domain)))))

(define (public-api)
  (map public--tuple
       (filter (lambda (e) (equal? (catalog--get e 'kind) "function")) (catalog))))

(define (public-entry name)
  (let ((e (catalog-entry 'function name)))
    (and e (public--tuple e))))

(define (public-categories)
  (let loop ((es (public-api)) (acc '()))
    (cond ((null? es) (reverse acc))
          ((member (nth 3 (car es)) acc) (loop (cdr es) acc))
          (else (loop (cdr es) (cons (nth 3 (car es)) acc))))))

;;; --- the buffer cache: content fetched from a slow source ---------------------
;;; A buffer that shows external data (an HTTP API, a slow command) keeps
;;; what it fetched — rendered text, list entries — and these helpers keep
;;; the bookkeeping: when the data arrived, whether it is stale, and one
;;; refresh in flight at a time. The fetch must leave the UI lane: FETCH
;;; receives a continuation and calls it with the data when it has it, so
;;; a shell fetch uses the callback form of shell-command->string and the
;;; lane moves on. A wake draws the cache it has and refreshes only when
;;; the declared TTL has passed.
;;;
;;;   'cache-time      seconds at the last successful render — persists,
;;;                    so a restart knows the age of what it restored
;;;   'cache-spec      (fetch FN render FN ttl SECONDS) — holds closures,
;;;                    so the mode setup re-declares it on every wake
;;;   'cache-inflight  one refresh at a time — runtime state

;; Derived state is written to buffers the writer does not own, and another
;; lane can kill one between the check and the write. That write has nothing
;; left to do. Any other error goes on, also on a buffer that still lives.
(define (unless-buffer-gone buf thunk)
  (let ((r (try-call thunk)))
    (cond ((eq? (car r) 'ok) (cadr r))
          ((buffer-known? buf) (error (cadr r)))
          (else #f))))

;; a local the desktop must not save: derived state a wake rebuilds
(define (desktop-skip! buf key)
  (let ((cur (or (buffer-local-value 'desktop-skip-locals buf) '())))
    (unless (member key cur)
      (unless-buffer-gone buf
        (lambda () (buffer-set-local! buf 'desktop-skip-locals (cons key cur)))))))

;; The modeline's derived state is one local, 'modeline-cache, a flat plist:
;; name, name-segments, file, project, facts, group, group-color, expanded,
;; dash-blocks, dash-fp. Everything in it is rebuilt from the buffer, so the
;; desktop skips it. What a mode writes for the modeline itself
;; (modeline-info, modeline-info-command, modeline-preset) stays its own local.
(define (modeline-cache buf) (or (buffer-local-value 'modeline-cache buf) '()))

(define (modeline-cache-get buf key) (plist-get (modeline-cache buf) key))

;; KEY replaced where it stands, so an unchanged value gives an equal plist
(define (modeline-cache--put plist key val)
  (cond ((null? plist) (list key val))
        ((eq? (car plist) key) (cons key (cons val (cddr plist))))
        (else (cons (car plist) (cons (cadr plist) (modeline-cache--put (cddr plist) key val))))))

(define (modeline-cache-with buf kvs)
  (let loop ((xs kvs) (acc (modeline-cache buf)))
    (if (or (null? xs) (null? (cdr xs)))
        acc
        (loop (cddr xs) (modeline-cache--put acc (car xs) (cadr xs))))))

;; one write, and none when nothing changed: a render reads this local
(define (modeline-cache-set! buf &rest kvs)
  (let* ((old (modeline-cache buf))
         (new (modeline-cache-with buf kvs)))
    (unless (equal? new old)
      (desktop-skip! buf 'modeline-cache)
      (unless-buffer-gone buf (lambda () (buffer-set-local! buf 'modeline-cache new))))
    new))

;; one table of change watches per buffer, (KEY ID) rows in 'change-watches:
;; KEY names the watch, so a mode that runs again keeps the one it has. The
;; ids die with the daemon, so the desktop does not save the table.
(define (buffer-watch-change! buf key cb)
  (let* ((cur (or (buffer-local-value 'change-watches buf) '()))
         (hit (assoc key cur)))
    (if hit
        (cadr hit)
        (let ((id (on-change! buf cb)))
          (desktop-skip! buf 'change-watches)
          (buffer-set-local! buf 'change-watches (alist-put cur key id))
          id))))

(define (buffer-unwatch-change! buf key)
  (let* ((cur (or (buffer-local-value 'change-watches buf) '()))
         (hit (assoc key cur)))
    (when hit
      (remove-on-change! (cadr hit))
      (buffer-set-local! buf 'change-watches
        (filter (lambda (row) (not (equal? (car row) key))) cur)))))

(define (buffer-find &optional spec)
  ;; every buffer SPEC selects, awake and asleep, from meta.db: SPEC is
  ;; buffer-rows' plist, and 'awake #t keeps only the awake ones
  (let* ((spec (or spec '()))
         (rows (map car (cadr (buffer-rows (append (list 'hidden #t 'context-only #t) spec))))))
    (if (plist-get spec 'awake)
        (filter buffer-exists? rows)
        rows)))

(define (chat-list &optional spec)
  ;; every chat SPEC selects, awake and asleep; 'chat-ids finds chats by id
  (buffer-find (append (or spec '()) (list 'modes (mode-family "chat-mode")))))

(define (cache-declare! buf fetch render ttl)
  (desktop-skip! buf 'cache-spec)
  (desktop-skip! buf 'cache-inflight)
  (buffer-set-local! buf 'cache-inflight #f)
  (buffer-set-local! buf 'cache-spec
    (list 'fetch fetch 'render render 'ttl ttl)))

(define (cache-stamp! buf)
  (buffer-set-local! buf 'cache-time (current-time)))

;; seconds since the last successful render, or #f before the first
(define (cache-age buf)
  (let ((t (buffer-local-value 'cache-time buf)))
    (and t (- (current-time) t))))

;; #t when the buffer never rendered, or its TTL has passed. A declared
;; TTL of #f means the data never goes stale by age: only an explicit
;; cache-refresh! fetches again.
(define (cache-stale? buf)
  (let ((spec (buffer-local-value 'cache-spec buf)))
    (and spec
         (let ((age (cache-age buf))
               (ttl (plist-get spec 'ttl)))
           (cond ((not age) #t)
                 ((not ttl) #f)
                 (else (> age ttl)))))))

;; "just now", "40s ago", "5m ago", "2h ago" — for a header or modeline
(define (cache-age-label buf)
  (let ((age (cache-age buf)))
    (cond ((not age) #f)
          ((< age 10) "just now")
          ((< age 60) (string-append (number->string age) "s ago"))
          ((< age 3600) (string-append (number->string (quotient age 60)) "m ago"))
          (else (string-append (number->string (quotient age 3600)) "h ago")))))

;; Fetch and re-render. The buffer shows what it has until the data
;; lands; a fetch already in flight is not doubled. A #f from the fetch
;; leaves the cache as it was — the stale rows beat an empty view.
(define (cache-refresh! buf)
  (let ((spec (buffer-local-value 'cache-spec buf)))
    (when (and spec (not (buffer-local-value 'cache-inflight buf)))
      (buffer-set-local! buf 'cache-inflight #t)
      ((plist-get spec 'fetch) buf
       (lambda (data)
         (when (buffer-known? buf)
           (buffer-set-local! buf 'cache-inflight #f)
           (when data
             ((plist-get spec 'render) buf data)
             ;; a render may retire its own buffer — browse hands a PDF to
             ;; the file's own mode and kills the tab — so the stamp asks
             ;; again whether there is still a buffer to stamp
             (when (buffer-known? buf) (cache-stamp! buf)))))))))

;; the wake rule: show the cache, and fetch only past the TTL
(define (cache-wake! buf)
  (when (cache-stale? buf) (cache-refresh! buf)))

;;; --- refresh when shown -------------------------------------------------------
;;; A package that skips work on a hidden buffer marks it dirty under its own
;;; KEY. The 'dirty? local holds the pending keys. When a window shows the
;;; buffer, buffer-refresh-hook runs one time with (BUFFER KEYS), and each
;;; handler acts on its own key. A handler that must wait marks again.

(domain! 'buffers)
(effects! '(write))

;; note that KEY's work is pending on BUF until a window shows it
(define (buffer-mark-dirty! buf key)
  (let ((keys (or (buffer-local-value 'dirty? buf) '())))
    (unless (memq key keys)
      (desktop-skip! buf 'dirty?)
      (buffer-set-local! buf 'dirty? (cons key keys)))))

(effects! '(read))
;; #t when BUF has pending work: KEY's, or any key without KEY
(define (buffer-dirty? buf &optional key)
  (let ((keys (buffer-local-value 'dirty? buf)))
    (and (pair? keys) (or (not key) (and (memq key keys) #t)))))

(effects! '(write))
;; drop KEY's pending work: the package did it some other way
(define (buffer-clear-dirty! buf key)
  (let ((keys (buffer-local-value 'dirty? buf)))
    (when (and (pair? keys) (memq key keys))
      (buffer-set-local! buf 'dirty? (filter (lambda (k) (not (eq? k key))) keys)))))

;; run buffer-refresh-hook for BUF when it has pending work; the keys go
;; first, so a handler that marks again stays pending
(unless (boundp '*shown-epochs*) (set-symbol-value! '*shown-epochs* '()))

(effects! '(read))
;; unique live buffers currently shown in any window of any frame
(define (visible-buffers-all)
  (let loop ((ws (window-list-all)) (acc '()))
    (if (null? ws)
        (reverse acc)
        (let ((b (cadr (car ws))))
          (if (or (member b acc) (not (buffer-exists? b)))
              (loop (cdr ws) acc)
              (loop (cdr ws) (cons b acc)))))))

(effects! '(write))
;; stamp BUF as current for epoch KEY so showing BUF later skips re-running it
(define (buffer-epoch-current! buf key)
  (let ((spec (alist-get *shown-epochs* key)))
    (when (and spec (buffer-exists? buf))
      (let* ((gen (car spec))
             (seen (or (buffer-local-value 'shown-epochs buf) '())))
        (unless (equal? (alist-get seen key) gen)
          (desktop-skip! buf 'shown-epochs)
          (buffer-set-local! buf 'shown-epochs (alist-put seen key gen)))))))

(define (buffer-epochs--sync! buf)
  (when (and (pair? *shown-epochs*) (buffer-exists? buf))
    (let ((seen (or (buffer-local-value 'shown-epochs buf) '())))
      (for-each
        (lambda (entry)
          (let* ((key (car entry))
                 (spec (cadr entry))
                 (gen (car spec))
                 (fn (cadr spec)))
            (unless (equal? (alist-get seen key) gen)
              (set! seen (alist-put seen key gen))
              (desktop-skip! buf 'shown-epochs)
              (buffer-set-local! buf 'shown-epochs seen)
              (when (buffer-exists? buf)
                (fn buf)))))
        *shown-epochs*))))

;; bump epoch KEY, run FN on every visible buffer now, and defer hidden buffers until shown
(define (buffer-invalidate-all! key fn)
  (let* ((prev (alist-get *shown-epochs* key))
         (gen (+ 1 (if prev (car prev) 0))))
    (set! *shown-epochs* (alist-put *shown-epochs* key (list gen fn)))
    (for-each
      (lambda (buf)
        (let ((seen (alist-put (or (buffer-local-value 'shown-epochs buf) '()) key gen)))
          (desktop-skip! buf 'shown-epochs)
          (buffer-set-local! buf 'shown-epochs seen))
        (when (buffer-exists? buf)
          (fn buf)))
      (visible-buffers-all))
    gen))

(define (buffer-refresh-pending! buf)
  (when (buffer-exists? buf)
    (let ((keys (buffer-local-value 'dirty? buf)))
      (when (pair? keys)
        (buffer-set-local! buf 'dirty? '())
        (run-hook-with-args 'buffer-refresh-hook buf keys)))
    (buffer-epochs--sync! buf)))

(define (buffer-refresh-visible!)
  (for-each buffer-refresh-pending! (visible-buffers-all)))

;; A hidden buffer is not drawn. Work that only changes how a buffer looks
;; runs when a window in some frame shows it: the newest THUNK for KEY waits,
;; and the show runs it once. Work in the current buffer runs at once, and
;; so does NOW?, for a buffer that is seen without a window (the
;; minibuffer's list). A window shows a buffer on the editor's commit, after
;; the command, so a command that makes a buffer and reads it works in it.
(define (buffer-shown? buf)
  (and (member buf (map cadr (window-list-all))) #t))

(define (buffer-when-shown! buf key thunk &optional now?)
  (cond ((not (buffer-exists? buf)) #f)
        ;; code that works in BUF is about to use it
        ((or now? (equal? (current-buffer) buf) (buffer-shown? buf))
         (buffer-set-local! buf 'shown-thunks
           (filter (lambda (e) (not (eq? (car e) key))) (or (buffer-local-value 'shown-thunks buf) '())))
         (buffer-clear-dirty! buf key)
         (thunk)
         #t)
        (else
         (desktop-skip! buf 'shown-thunks)
         (buffer-set-local! buf 'shown-thunks
           (alist-put (or (buffer-local-value 'shown-thunks buf) '()) key thunk))
         (buffer-mark-dirty! buf key)
         #f)))

;; Like buffer-when-shown!, but strictly visible in some window of some frame.
;; An agent or background job running with BUF current must not paint a hidden buffer.
(define (buffer-when-visible! buf key thunk)
  (cond ((not (buffer-exists? buf)) #f)
        ((buffer-shown? buf)
         (buffer-set-local! buf 'shown-thunks
           (alist-delete (or (buffer-local-value 'shown-thunks buf) '()) key))
         (buffer-clear-dirty! buf key)
         (thunk)
         #t)
        (else
         (desktop-skip! buf 'shown-thunks)
         (buffer-set-local! buf 'shown-thunks
           (alist-put (or (buffer-local-value 'shown-thunks buf) '()) key thunk))
         (buffer-mark-dirty! buf key)
         #f)))

(define (buffer-request-refresh! buf key thunk)
  ;; Sources request a reload; a 500 ms tick consumes the latest request.
  ;; Hidden buffers retain their request until shown. No source data is copied.
  (when (buffer-exists? buf)
    (let ((pending (memq key (or (buffer-local-value 'dirty? buf) '()))))
      (desktop-skip! buf 'shown-thunks)
      (buffer-set-local! buf 'shown-thunks
        (alist-put (or (buffer-local-value 'shown-thunks buf) '()) key thunk))
      (buffer-mark-dirty! buf key)
      (when (and (not pending) (buffer-shown? buf))
        (debounce! "buffer-refresh-visible" 500
          (lambda (_) (buffer-refresh-visible!)) #f)))))

(define (buffer-when-shown--run! buf keys)
  (let ((waiting (or (buffer-local-value 'shown-thunks buf) '())))
    (for-each (lambda (key)
                (let ((thunk (alist-get waiting key)))
                  (when thunk
                    (buffer-set-local! buf 'shown-thunks
                      (filter (lambda (e) (not (eq? (car e) key))) (or (buffer-local-value 'shown-thunks buf) '())))
                    (thunk))))
              keys)))

(domain! 'unknown)
(effects! '(unknown))

;;; --- plists ------------------------------------------------------------------
;;; Flat plists — (key value key value ...) with symbol keys — are the house
;;; record shape: events, configs, conversation turns. This dialect has no
;;; dotted pairs, so there are no alists to confuse them with.

;; plist-get is a builtin: the flat plist read is the hottest list read.

;; list-ref by its Emacs name; list-ref is a builtin
(define (nth n l) (list-ref l n))
(public! 'nth "(nth N L) — the element of L at 0-based index N; an error past the end")
(catalog-meta! 'function "nth" 'domain 'system 'effects '(pure))

(public! 'catalog-generation "(catalog-generation) - return the catalog generation counter")
(catalog-meta! 'function "catalog-generation" 'domain 'discovery 'effects '(read))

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

(define *kill-ring* '())        ; the killed texts, the newest first
(define *kill-ring-max* 60)

;; FN: ring -> ring. One writer at a time: a kill on one lane and a
;; kill-append on another never lose each other.
(define (kill-ring--update! fn)
  (with-scheme-lock "kill-ring"
    (lambda () (set! *kill-ring* (take (fn *kill-ring*) *kill-ring-max*)))))

(define (kill-push! text)
  (kill-ring--update! (lambda (ring) (cons text ring))))

(define (kill-append! text before?)
  (kill-ring--update!
    (lambda (ring)
      (cond ((null? ring) (list text))
            (before? (cons (string-append text (car ring)) (cdr ring)))
            (else (cons (string-append (car ring) text) (cdr ring)))))))

(define (kill-ring-size) (length *kill-ring*))

(define (kill-nth i)
  (if (and (>= i 0) (< i (length *kill-ring*))) (list-ref *kill-ring* i) ""))

(define (kill-top) (kill-nth 0))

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
(define (kill-line!)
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
(define (registry-register! table name value)
  (let ((entries (registry--entries table)))
    (registry--set! table
      (if (assoc name entries)
          (map (lambda (e) (if (equal? (car e) name) (list name value) e)) entries)
          (append entries (list (list name value)))))
    name))

;; (registry-lookup TABLE NAME [DEFAULT]): the value under NAME, or DEFAULT
(define (registry-lookup table name &optional default)
  (let ((e (assoc name (registry--entries table))))
    (if e (cadr e) default)))

;; (registry-forget! TABLE NAME): drop NAME; #t when it was there
(define (registry-forget! table name)
  (let ((entries (registry--entries table)))
    (and (assoc name entries)
         (begin (registry--set! table (alist-delete entries name)) #t))))

;; (registry-list TABLE): every (NAME VALUE), in the order of registration
(define (registry-list table) (registry--entries table))

(define (registry-names table) (map car (registry--entries table)))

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

(define *hooks* '())                    ; ((HOOK FN ...) ...)
(define *local-hooks* '())              ; ((BUFFER (HOOK FN ...) ...) ...)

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

(define (hook-keys hook) (registry-names (list 'hook hook)))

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
(define *hook-reload-fresh* '())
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
(define (add-hook! hook fn &optional at-end local)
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
(define (remove-hook! hook &optional fn local)
  (cond ((pair? hook)
         (registry-forget! (list 'hook (car hook)) (cadr hook)))
        (local
         (let ((buf (current-buffer)))
           (hook--set-local! buf hook (hook--remove (hook--local buf hook) fn))))
        (else (hook--set-global! hook (hook--remove (hook--global hook) fn))))
  fn)

;; the functions HOOK runs, in order: the current buffer's, the global,
;; then the keyed; a keyed name answers with its one function
(define (hook-functions hook)
  (if (pair? hook)
      (let ((fn (registry-lookup (list 'hook (car hook)) (cadr hook))))
        (if fn (list fn) '()))
      (append (hook--local (current-buffer) hook) (hook--global hook)
              (map cadr (reverse (hook--keyed hook))))))

(define (run-hook-with-args hook &rest args)
  (for-each (lambda (f)
              (let ((p (hook--fn f)))
                (when p (apply p args))))
            (hook-functions hook))
  #f)

(define (run-hooks &rest hooks)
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

(define (after-init fn)
  (if *after-init-done*
      (let ((p (hook--fn fn))) (when p (p)))
      (add-hook! 'after-init-hook fn #t))
  fn)

;; the first function that answers a true value ends the run
(define (run-hook-with-args-until-success hook &rest args)
  (let loop ((fs (hook-functions hook)))
    (if (null? fs)
        #f
        (let* ((p (hook--fn (car fs)))
               (v (and p (apply p args))))
          (if v v (loop (cdr fs)))))))

;; the first function that answers #f ends the run
(define (run-hook-with-args-until-failure hook &rest args)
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
(define (frame-attached!)
  (run-hooks 'frame-attach-hook))

;; a frame's client left and did not come back within the grace the
;; editor keeps: the browser tab is closed. Emacs deletes the frame of a
;; display that is gone; so does this. The sole frame stays. The hook
;; runs first, with the id, so a package can drop what it keeps per frame.
(define (frame-client-lost! id)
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
(define (on-input-intent! type fn) (add-hook! (list 'input-intent type) fn))
(define (on-fs-change! fn) (add-hook! 'fs-change-hook fn))
(define (on-buffer-created! fn) (add-hook! 'buffer-created-hook fn))
(define (on-buffer-woken! fn) (add-hook! 'buffer-woken-hook fn))
(define (on-buffer-shown! fn) (add-hook! 'buffer-shown-hook fn))
(define (on-buffer-renamed! fn) (add-hook! 'buffer-renamed-hook fn))

;; refresh when shown (buffer-mark-dirty!): add-hook! is defined only here
(add-hook! 'buffer-shown-hook 'buffer-refresh-pending!)
(add-hook! 'buffer-refresh-hook 'buffer-when-shown--run!)
(add-hook! 'window-configuration-change-hook 'buffer-refresh-visible!)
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
(define (random n)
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

(define *automatically-local* '())
(define *variable-docs* '())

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
(define (defvar name default &rest opts)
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

(define (defvar-local name default &optional doc)
  (defvar name default doc)
  (make-variable-buffer-local! name))

(define (default-value name)
  (and (boundp name) (symbol-value name)))

(define (set-default! name value)
  (set-symbol-value! name value)
  value)

;; #t when BUF holds its own value for NAME. A local set to #f reads as
;; absent, as buffer-local answers #f for both.
(define (local-variable-p name &optional buf)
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
(define (buffer-local-value name buf)
  (if (and (string? name) (symbol? buf))
      (buffer-local-value buf name)
      (or (buffer-local buf name)
          (and buf (automatically-local? name) (default-value name)))))

(define (setq-local! name value)
  ;; the answer says the buffer now holds its own value, and the default
  ;; beside it: when the two are equal, the value alone cannot show that
  ;; the setting stayed in this buffer
  (let ((before (default-value name)))
    (buffer-set-local! (current-buffer) name value)
    (list 'own value 'default (default-value name)
          'global (if (equal? before (default-value name)) 'unchanged 'changed))))

(define (kill-local-variable! name &optional buf)
  (buffer-set-local! (or buf (current-buffer)) name #f)
  name)

;; the Emacs variable reference and assignment
(define (variable-value name)
  (or (buffer-local (current-buffer) name) (default-value name)))

(define (variable-set! name value)
  (if (automatically-local? name)
      (begin (setq-local! name value) value)
      (set-default! name value)))

;;; --- folds --------------------------------------------------------------------
;;; Folds are tagged, because a buffer has several fold owners: org folds
;;; headlines, the agent transcript folds tool output, diff-mode folds hunks.
;;; Each owner replaces only its own tag. The display hides the union.
;;;
;;; fold-toggle! is for an owner whose state IS the hidden-range list. An
;;; owner that derives its ranges from something else — org from headline
;;; offsets, agent from (start end open?) triples — toggles its own model
;;; and calls fold-set! with the result.

(define (fold-toggle! buf tag range)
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

(define (fold-keys buf local) (or (buffer-local-value local buf) '()))

(define (fold-key? buf local key) (if (member key (fold-keys buf local)) #t #f))

(define (fold-keys-set! buf local keys) (buffer-set-local! buf local keys) keys)

(define (fold-key-set! buf local key on?)
  (let ((keys (fold-keys buf local)))
    (cond ((and on? (not (member key keys))) (fold-keys-set! buf local (cons key keys)))
          ((and (not on?) (member key keys))
           (fold-keys-set! buf local (filter (lambda (k) (not (equal? k key))) keys))))
    on?))

(define (fold-key-toggle! buf local key)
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

;;; --- the filesystem-change hook ----------------------------------------------
;;; Elixir holds ONE handler (fs-on-change!) and this dispatcher fans it
;;; out over fs-change-hook, whose functions take the root. Keep the handlers small: they schedule a
;;; refresh, they do not do the work. Watch debounces, but a slow handler
;;; still runs once per burst per root.

;; fs-change-hook: (FN ROOT)
(fs-on-change!
  (lambda (root) (run-hook-with-args 'fs-change-hook root)))

;;; --- marginalia ---------------------------------------------------------------
;;; What a candidate MEANS, beside the candidate. A prompt names the
;;; CATEGORY its candidates belong to; an annotator turns one candidate
;;; into the text next to it. The prompt does not know the annotation and
;;; the annotator does not know the prompt, so a package can annotate a
;;; category it did not write, and every prompt over that category gains
;;; the annotation at once.
;;;
;;;   (marginalia! 'file (lambda (name) (or (auto-mode-for name) "")))
;;;   (annotate 'file (list-dir dir))   ->   ((NAME HINT) ...)
;;;
;;; Three prompts each built their own (LABEL HINT) pairs inline, so a new
;;; prompt over the same things showed nothing. They all call `annotate`
;;; now. The core matches, ranks and confirms on the LABEL alone, so an
;;; annotation changes what you read and never what you get.
;;;
;;; An annotator answers with one string, or with a LIST of fields:
;;;
;;;   (marginalia! 'file (lambda (n) (list (mode n) (size n) (date n))))
;;;
;;; `annotate` measures each field over the whole candidate set and pads
;;; it, so field N lines up with field N on every other row and the
;;; annotation reads as a table. A field that wants its text on the right
;;; (a size) pads itself — the mechanism only makes the columns.

;; Packages can attach a face to a candidate label through the keyed hook
;; (candidate-face KEY): the first answer wins, none means no face. The
;; candidate renderer carries the face without knowing why that name has
;; that color.
(define (candidate-face-for category name &optional fns)
  (let loop ((fs (or fns (hook-functions 'candidate-face))))
    (if (null? fs)
        #f
        (let* ((p (hook--fn (car fs))) (v (and p (p category name))))
          (or v (loop (cdr fs)))))))

;; the faces of commands, ((NAME FACE-OR-#F) ...): each asked once per
;; command table and face hooks, not once per prompt
(define *command-faces* #f)
(define (command-faces fns names)
  (let* ((known (if (and *command-faces*
                         (equal? (car *command-faces*) *command-generation*)
                         (equal? (cadr *command-faces*) fns))
                    (caddr *command-faces*)
                    '()))
         (new (filter (lambda (n) (not (assoc n known))) names)))
    (if (null? new)
        known
        (let ((faces (append (map (lambda (n) (list n (candidate-face-for 'command n fns))) new)
                             known)))
          (set! *command-faces* (list *command-generation* fns faces))
          faces))))

;; the annotator of CATEGORY is the registry table marginalia: one per
;; category, and the same category replaces
(define (marginalia! category fn) (registry-register! 'marginalia category fn))

(define (marginalia-for category) (registry-lookup 'marginalia category))

;; one candidate's fields — a single string is a list of one
(define (marginalia-row f n)
  (let ((v (f n)))
    (cond ((string? v) (list v))
          ((pair? v) v)
          (else '()))))

;; the width of every column, over the whole set. A row with fewer fields
;; than the widest keeps the columns it does not reach.
(define (marginalia-widths rows)
  (fold (lambda (ws r)
          (let loop ((fs r) (old ws) (out '()))
            (if (null? fs)
                (append (reverse out) old)
                (loop (cdr fs)
                      (if (null? old) '() (cdr old))
                      (cons (max (string-length (car fs))
                                 (if (null? old) 0 (car old)))
                            out)))))
        '() rows))

;; a row whose last fields say nothing ends early — padding a column that
;; is empty to the end only makes an annotation out of blanks
(define (marginalia-trim fields)
  (let loop ((fs (reverse fields)))
    (cond ((null? fs) '())
          ((equal? (car fs) "") (loop (cdr fs)))
          (else (reverse fs)))))

;; the fields as the one string the core carries. The last field goes in
;; unpadded: trailing blanks would only pad the end of the line.
(define (marginalia-join fields widths)
  (let loop ((fs fields) (ws widths) (out ""))
    (if (null? fs)
        out
        (let ((txt (if (null? (cdr fs))
                       (car fs)
                       (string-pad-right (car fs) (if (null? ws) 0 (car ws))))))
          (loop (cdr fs)
                (if (null? ws) '() (cdr ws))
                (if (equal? out "") txt (string-append out "  " txt)))))))

;; One annotate pass works a label out once for each key it depends on: a
;; prompt over a thousand buffers names a handful of groups, modes and
;; folders. An annotator or a face asks with (annotate-once KEY THUNK);
;; outside a pass the thunk just runs.
(define *annotate-memo* #f)

;; KEY is (KIND K): one short list per kind, so a lookup walks the few
;; groups, not every label the pass has seen.
(define (annotate-once key thunk)
  (if (not *annotate-memo*)
      (thunk)
      (let* ((kind (car key))
             (k (cadr key))
             (bucket (assq kind *annotate-memo*))
             (hit (and bucket (assoc k (cadr bucket)))))
        (if hit
            (cadr hit)
            (let ((v (thunk)))
              (set! *annotate-memo*
                    (cons (list kind (cons (list k v) (if bucket (cadr bucket) '())))
                          (if bucket
                              (filter (lambda (b) (not (eq? (car b) kind))) *annotate-memo*)
                              *annotate-memo*)))
              v)))))

;; a category with no annotator hands its candidates back as plain labels;
;; buffers read theirs from meta.db (buffer-annotations-db)
(define (annotate category names)
  (let ((f (marginalia-for category))
        (outer *annotate-memo*))
    (cond
      ((not f) names)
      ((eq? category 'buffer) (buffer-annotations-db names))
      (else
        (begin
          (set! *annotate-memo* '())
          (unwind-protect
            (lambda ()
              ;; the face hooks are read once: hook-functions is a lookup per call
              ;; the stock command annotator has a one-pass path
              (let* ((hints (if (and (eq? category 'command) (boundp 'command-hints)
                                     (eq? f command-annotation))
                                (command-hints names)
                                (let* ((rows (map (lambda (n) (marginalia-row f n)) names))
                                       (ws (marginalia-widths rows)))
                                  (map (lambda (r) (marginalia-join (marginalia-trim r) ws)) rows))))
                     (face-fns (hook-functions 'candidate-face))
                     (cmd-faces (if (and (eq? category 'command) (pair? face-fns))
                                    (command-faces face-fns names)
                                    '())))
                (let loop ((ns names) (hs hints) (out '()))
                  (if (null? ns)
                      (reverse out)
                      (let* ((name (car ns))
                             (hint (car hs))
                             (face (cond ((not (pair? face-fns)) #f)
                                         ((eq? category 'command) (alist-get cmd-faces name))
                                         (else (candidate-face-for category name face-fns)))))
                        (loop (cdr ns) (cdr hs)
                              (cons (if face
                                        (list name hint "candidate" '() face)
                                        (list name hint))
                                    out)))))))
            (lambda () (set! *annotate-memo* outer))))))))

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

(define *reloading?* #f)
(define *reload-touched* '())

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

(define *keymaps* '())                 ; NAME -> (BINDINGS PARENT)
;; NAME -> (PREFIXES LEADS): every proper prefix of a bound key, and the
;; bindings whose value is a keymap, longest key first. Built on the
;; first lookup after a change, so a key resolves with builtins alone.
(define *keymap-index* '())
(define *global-minor-maps* '())
(define *buffer-key-facts* '())        ; BUF -> (minor-maps LIST at-point-map NAME remaps ALIST)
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
(define *keymap-generation* 0)
(define *keymap-memo* '())              ; (BUF OVER SEQ GENERATION) -> answer
(define *keymap-flat* '())              ; KEY -> (GENERATION ROWS INDEX)
(define *keymap-ladders* '())          ; BUF -> (GENERATION READ-ONLY? LADDER)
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
(public! 'global-set-key "(global-set-key SEQ COMMAND) — bind the key sequence SEQ to COMMAND globally.")
(define (global-set-key seq command) (define-key "global" seq command))

(public! 'global-unset-key "(global-unset-key SEQ) — remove the global binding for the key sequence SEQ.")
(define (global-unset-key seq) (keymap-unset! "global" seq))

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

(public! 'local-set-key "(local-set-key SEQ COMMAND) — bind SEQ to COMMAND in the current buffer.")
(define (local-set-key seq command) (define-key (current-buffer) seq command))

(public! 'local-set-key* "(local-set-key* BUF SEQ COMMAND) — bind SEQ to COMMAND in buffer BUF.")
(define (local-set-key* buf seq command) (define-key buf seq command))

(public! 'local-unset-key* "(local-unset-key* BUF SEQ) — drop BUF's own binding for SEQ.")
(define (local-unset-key* buf seq) (keymap-unset! buf seq))

(public! 'local-remap! "(local-remap! FROM TO) — in the current buffer, every key bound to FROM runs TO.")
(define (local-remap! from to) (local-remap*! (current-buffer) from to))

(public! 'local-remap*! "(local-remap*! BUF FROM TO) — in buffer BUF, every key bound to FROM runs TO; #f removes the remap.")
(define (local-remap*! buf from to)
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
(define *cmd-keys-live* #f)
(define *cmd-keys-last* #f)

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
(define (buffer-at-point-map! buf name)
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
(define (key-for-command command &optional buf)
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

;;; --- modes ------------------------------------------------------------------
;;; A major mode = mode-name buffer-local + a setup fn (local keys, vars).
;;; The registry table mode holds every fact about every mode, major and
;;; minor, a plist under the name. mode-put! writes one fact, mode-get
;;; reads the mode's own fact, and mode-inherited reads the nearest
;;; ancestor's.
;;; The facts: 'kind (major or minor), 'setup, 'teardown, 'keymap,
;;; 'parent, 'doc, 'icon, 'link-syntax, 'layout, 'headline, 'dismissible.
;;; A package may state a fact before the mode is defined; define-mode
;;; keeps it.

(define (mode-entry name) (or (registry-lookup 'mode name) '()))
(public! 'mode-get "(mode-get NAME KEY) — the mode's own fact KEY, such as 'doc or 'parent, or #f.")
(define (mode-get name key) (and name (plist-get (mode-entry name) key)))

;; the mode's own fact, or the nearest ancestor's. The walk carries what
;; it has seen, so a parent loop ends instead of hanging the editor.
(define (mode-inherited name key)
  (let loop ((m name) (seen '()))
    (cond ((or (not m) (member m seen)) #f)
          (else (let ((v (mode-get m key)))
                  (if v v (loop (mode-get m 'parent) (cons m seen))))))))

;; the keymap a mode owns: MODE-map. set-mode! makes it the parent of
;; the buffer's own map, so a binding made once on the mode's map answers
;; in every buffer that wears the mode, and a buffer's own binding wins.
(define (mode-keymap name) (string-append name "-map"))

(define (mode-put! name key val)
  (registry-register! 'mode name (plist-put (mode-entry name) key val))
  (cond ((equal? key 'parent)
         ;; the child's map falls back to the parent's
         (keymap-parent! (mode-keymap name) (mode-keymap val)))
        ((equal? key 'doc) (mode--catalog-doc! name val)))
  name)

(define (mode-forget! name)
  (registry-forget! 'mode name))

;; (define-mode NAME SETUP 'parent P 'doc D 'icon I ...): every fact in
;; the same form. 'minor #t makes a minor mode: SETUP and 'teardown take
;; the buffer, and 'keymap names a map that answers while the mode is on,
;; as minor-mode-map-alist does in Emacs.
(define (define-mode name setup &rest opts)
  (let ((minor (plist-get opts 'minor)))
    (mode-put! name 'kind (if minor 'minor 'major))
    (mode-put! name 'setup setup)
    (let loop ((o opts))
      (when (and (pair? o) (pair? (cdr o)))
        (unless (or (equal? (car o) 'minor) (not (cadr o)))
          (mode-put! name (car o) (cadr o)))
        (loop (cddr o))))
    (cond (minor (let ((map (mode-get name 'keymap))) (when map (define-keymap! map))))
          (else
            (define-keymap! (mode-keymap name))
            ;; a map bound before its mode was: its Cmd keys count now
            (when (and *cmd-keys-live*
                       (pair? (cmd-keys--add (keymap-bindings (mode-keymap name)) '())))
              (cmd-keys-publish!))
            ;; every mode is an M-x command, like Emacs, and like Emacs the
            ;; command puts the buffer in the mode; running it again keeps
            ;; it there. The modeline click is the toggle.
            (define-command name (lambda () (major-mode-set! name)))
            (unless (mode-get name 'doc)
              (catalog-register! 'mode name "Major mode"
                'use (string-append "(run-command \"" name "\")")))))
    (reload--touch! name)
    name))

;; (register-minor-mode! NAME SETUP TEARDOWN KEYMAP): define-mode's minor form
(define (register-minor-mode! name setup &optional teardown keymap)
  (define-mode name setup 'minor #t 'teardown teardown 'keymap keymap))

;; (define-derived-mode NAME PARENT SETUP): NAME is PARENT with SETUP on
;; top. Its keymap falls back to PARENT-map, its setup runs PARENT's
;; setup first, and set-mode! runs PARENT-hook before NAME-hook, as
;; Emacs's define-derived-mode does.
(define (define-derived-mode name parent setup)
  (define-mode name (lambda () (mode-setup! parent) (setup)) 'parent parent))

(define (mode-parent! name parent) (mode-put! name 'parent parent))
(define (mode-parent name) (mode-get name 'parent))

;; A mode declares dismissal independently of its parent or q command.
(define (mode-dismissible! mode) (mode-put! mode 'dismissible #t))

(public! 'mode-dismissible! "(mode-dismissible! MODE) — declare that MODE and its derived modes support dismissal; dismiss-mode supplies child-first q and window chrome")

;; the hooks a mode runs, the root's first: fundamental has none
(define (mode-hook-chain name)
  (let loop ((m name) (acc '()) (seen '()))
    (if (or (not m) (member m seen))
        (map (lambda (n) (string->symbol (string-append n "-hook"))) acc)
        (loop (mode-parent m) (cons m acc) (cons m seen)))))
(public! 'mode-hook-chain "(mode-hook-chain MODE) — the hook symbols run when MODE turns on, root ancestor first, e.g. (prog-mode-hook elixir-mode-hook)")
(catalog-meta! 'function "mode-hook-chain" 'domain 'buffers 'effects '(read))

;; #t when MODE is NAME, or descends from it
(define (derived-mode? mode name)
  (let loop ((m mode) (seen '()))
    (cond ((not m) #f)
          ((equal? m name) #t)
          ((member m seen) #f)
          (else (loop (mode-parent m) (cons m seen))))))

(define (buffer-derived-mode? buf name)
  (derived-mode? (buffer-local-value 'mode-name buf) name))

(define (mode-ancestors name)
  (let loop ((m name) (acc '()) (seen '()))
    (if (or (not m) (member m seen))
        (reverse acc)
        (loop (mode-parent m) (cons m acc) (cons m seen)))))

(define (mode-family name)
  (let ((all (filter (lambda (m) (derived-mode? m name)) (registry-names 'mode))))
    (if (member name all) all (cons name all))))

;; Run a major mode's setup. A derived mode inherits the behavior instead
;; of copying it, so the two cannot drift apart.
;; A mode whose package did not load is not a mode. The buffer used to
;; come back from it silently half-alive: set-mode! writes the mode-name
;; local and installs an EMPTY local map, mode-setup! finds no setup and
;; does nothing, and the buffer claims a mode it does not have -- no keys,
;; no overlays, no folds. A restored chat whose RET fell through to the
;; global map is this, and it reads as "the restart lost chat-mode".
;;
;; Boot no longer dies of one bad package (Session.load_stdlib!), which is
;; right, so this path is now reachable rather than theoretical. It must
;; never be quiet: say which mode is missing, in the buffer it happened to.
(define (mode-setup! name)
  (cond ((equal? (mode-get name 'kind) 'major)
         ((mode-get name 'setup)))
        ((not (mode-get name 'kind))
         (message (string-append "mode " name " is not defined, so "
                                 (current-buffer) " has none of its keys: "
                                 "its package did not load — see *Messages*")
                  "error"))
        (else #f)))

;; What a mode is for, in the mode's own words. describe-mode prints it
;; above the key table. A mode without one still gets its keys.
(define (mode-doc! name doc) (mode-put! name 'doc doc))
(define (mode-doc name) (mode-get name 'doc))

(define (mode--catalog-doc! name doc)
  (let ((e (catalog-entry 'mode name)))
    (if e
        (catalog-register! 'mode name doc
          'package (string->symbol (catalog--get e 'package))
          'namespace (string->symbol (catalog--get e 'namespace))
          'domain (string->symbol (catalog--get e 'domain))
          'effects (map string->symbol (catalog--get e 'effects))
          'use (string-append "(run-command \"" name "\")"))
        (catalog-register! 'mode name doc))))

;;; --- mode icons ---------------------------------------------------------------
;;; One glyph names a mode, and every list that shows a mode shows it:
;;; dired, ibuffer, the buffer prompt and the file prompt. A mode declares
;;; its own icon; a mode that declares none reads as a plain document. An
;;; icon is ONE character: a Nerd Font glyph, or a plain Unicode character
;;; where one says it better — λ names a Scheme file. Never an emoji, which
;;; draws two cells and colours a column that must stay quiet.

(define *default-mode-icon* "")

(define (mode-icon! name icon) (mode-put! name 'icon icon))

(define (mode-icon name)
  (let loop ((ms (if (string? name) (mode-ancestors name) '())))
    (cond ((null? ms) *default-mode-icon*)
          ((mode-own-icon (car ms)))
          (else (loop (cdr ms))))))

;; The icon MODE registered for itself, or #f. A mode that never registered
;; one answers #f rather than the generic default, and a mode that registered
;; the empty string has said it wants no glyph. A caller that means to show
;; the icon INSTEAD of the name must ask this one: the default glyph says
;; nothing, so it can never stand in for a name.
(define (mode-own-icon name)
  (let ((i (mode-get name 'icon)))
    (and i (not (equal? i "")) i)))

;; the icon a buffer wears is its mode's
(define (buffer-icon b)
  (mode-icon (buffer-local-value 'mode-name b)))

;; the icon a file NAME wears is the icon of the mode it would open in. A
;; directory opens in Dired, and a listing marks one with a trailing "/".
(define (file-icon name)
  (if (string-suffix? "/" name)
      (mode-icon "Dired")
      (mode-icon (auto-mode-for name))))

;; a mode name with its icon in front, for a column that shows the mode
(define (mode-label name)
  (string-append (mode-icon name) " " (or name "Fundamental")))

;; the modes this file defines. A package stamps its own icons.
(mode-icon! "Dired" "")
(mode-icon! "text-mode" "")
(mode-icon! "scheme-mode" "λ")
(mode-icon! "elixir-mode" "")
(mode-icon! "json-mode" "")
(mode-icon! "rust-mode" "")
(mode-icon! "html-mode" "")
(mode-icon! "chat-mode" "")
(mode-icon! "term-mode" "")
(mode-icon! "comint-shell-mode" "")
(mode-icon! "tail-mode" "")
(mode-icon! "collect-mode" "")

;;; --- mode link syntax ---------------------------------------------------------
;;; How a mode writes a link to a file: Markdown writes [LABEL](PATH), Org
;;; writes [[file:PATH][LABEL]]. A mode declares its own syntax, and a child
;;; mode inherits its parent's. A mode that declares none writes the path
;;; alone, which is a link in every buffer (goto-address.scm).

(define (mode-link-syntax! name fn) (mode-put! name 'link-syntax fn))

;; the syntax of MODE or of its nearest ancestor: (lambda (PATH LABEL) TEXT),
;; or #f when the mode writes the path alone
(define (mode-link-syntax mode) (mode-inherited mode 'link-syntax))

;; The buffers whose mode setup ran in this daemon run. A buffer that
;; comes back from a checkpoint carries its mode-name but none of the
;; keys, overlays or folds its setup builds; restore-buffer-runtime! does
;; that work. A boot queues it without waiting, and a queued job that
;; fails is lost, so a key looked up in a buffer this set does not name
;; runs the restore first (keymap--lookup-here). The set lives in memory
;; only: a restart starts it empty.
(define *runtime-restored* '())
(defvar '*mode-reload-gen* '())

(define (runtime--mode-gen name)
  (or (alist-get *mode-reload-gen* name) 0))

(define (reload--bump-modes! modes)
  (for-each (lambda (m)
              (set! *mode-reload-gen*
                (alist-put *mode-reload-gen* m (+ 1 (runtime--mode-gen m)))))
            modes))

(define (runtime--stamp-mode! buf name)
  (let ((g (runtime--mode-gen name)))
    (when (and (> g 0) (buffer-exists? buf))
      (let ((seen (or (buffer-local-value 'runtime-mode-gens buf) '())))
        (unless (equal? (alist-get seen name) g)
          (desktop-skip! buf 'runtime-mode-gens)
          (buffer-set-local! buf 'runtime-mode-gens (alist-put seen name g)))))))

(define (runtime--modes-stale? buf)
  (if (or (null? *mode-reload-gen*) (not (buffer-exists? buf)))
      #f
      (let ((seen (or (buffer-local-value 'runtime-mode-gens buf) '()))
            (names (cons (buffer-local-value 'mode-name buf)
                         (or (buffer-local-value 'minor-modes buf) '()))))
        (let loop ((ns names))
          (cond ((null? ns) #f)
                ((and (car ns)
                      (> (runtime--mode-gen (car ns))
                         (or (alist-get seen (car ns)) 0)))
                 #t)
                (else (loop (cdr ns))))))))

(define (runtime--mark! buf)
  (unless (member buf *runtime-restored*)
    (set! *runtime-restored* (cons buf *runtime-restored*))))

;; a woken buffer whose rebuild is queued owes its setup again
(define (runtime--unmark! buf)
  (set! *runtime-restored* (filter (lambda (b) (not (equal? b buf))) *runtime-restored*)))

(define (runtime-owed? buf)
  (and (string? buf)
       (or (and (buffer-local-value 'mode-name buf)
                (not (member buf *runtime-restored*)))
           (runtime--modes-stale? buf))))
(public! 'runtime-owed? "(runtime-owed? BUF) — #t when BUF has a mode but its mode setup has not run in this daemon run")
(catalog-meta! 'function "runtime-owed?" 'domain 'buffers 'effects '(read))

;; A buffer on screen is whole. A wake off a lane queues the mode setup on
;; the buffer's own lane, and a busy lane (a chat reviving its agent) kept
;; the buffer in its window with its text and no mode until a key lookup on
;; focus ran the restore. Every change of the windows runs it now for each
;; shown buffer that still owes it.
(define (runtime--repair-shown!)
  (for-each (lambda (w)
              (let ((buf (cadr w)))
                (when (runtime-owed? buf) (restore-buffer-runtime! buf))))
            (window-list-all)))
(add-hook! 'window-configuration-change-hook 'runtime--repair-shown!)

(define (runtime-restored--buffer-renamed! old new)
  (when (member old *runtime-restored*)
    (set! *runtime-restored*
      (cons new (filter (lambda (b) (not (equal? b old))) *runtime-restored*)))))
(add-hook! 'buffer-renamed-hook 'runtime-restored--buffer-renamed!)

(define (set-mode! name)
  (let* ((buf (current-buffer))
         (old (buffer-local-value 'mode-name buf))
         (changed (and old (not (equal? old name)))))
    (runtime--mark! buf)
    (runtime--stamp-mode! buf name)
    (when changed (run-hooks 'change-major-mode-hook))
    ;; a change of major mode starts the buffer's own map afresh, as
    ;; use-local-map does in Emacs. The mode's setup puts its keys back,
    ;; and the minor modes put theirs back after it.
    (when changed
      (clear-local-map! buf)
      ;; Semantic projections belong to the old mode; the new setup rebuilds them.
      (for-each (lambda (key) (buffer-set-local! buf key #f))
                '(render-root render-text-root render-records header-line-blocks footer-line-blocks)))
    (define-keymap! (mode-keymap name))
    (use-local-map! buf (mode-keymap name))
    (buffer-set-local! buf 'mode-name name)
    ;; a mode of a package that is not loaded yet: its autoload loads it now
    (unless (mode-get name 'kind) (mode-autoload! name))
    (mode-setup! name)
    (when changed (restore-minor-modes! buf))
    ;; a mode with font-lock keywords is painted from here on
    (when (pair? (font-lock-keywords name)) (font-lock-enable! buf))
    ;; the parent's hook runs before the child's, as in Emacs
    (apply run-hooks (mode-hook-chain name))
    (run-hooks 'after-change-major-mode-hook)
    ;; the mode is on: if it declares a layout, the engine arranges the frame
    (layout-enter! buf)))

;; the M-x form of a major mode: enter it, and say so. Running it in a
;; buffer that wears the mode already keeps the mode.
(define (major-mode-set! name)
  (set-mode! name)
  (message (string-append name " on")))

;;; --- kill-all-local-variables ---------------------------------------------------
;;; Emacs forgets a buffer's locals when the major mode changes, and keeps
;;; the ones marked permanent-local. Here a local can hold what a buffer
;;; IS (a chat's identity, its file), so set-mode! does not call this. It
;;; is the mechanism for a mode or a command that wants a clean buffer.

(define *permanent-locals* '(mode-name minor-modes))

(define (permanent-local! name)
  (unless (member name *permanent-locals*)
    (set! *permanent-locals* (cons name *permanent-locals*))))

(define (permanent-local? name)
  (or (member name *permanent-locals*)
      (member name chat-identity-locals)))

;; forget every local that is not permanent, and the buffer's own keys
(define (kill-all-local-variables! buf)
  (for-each
    (lambda (entry)
      (unless (permanent-local? (car entry))
        (buffer-set-local! buf (car entry) #f)))
    (buffer-locals buf))
  (clear-local-map! buf)
  buf)

;; desktop restore's entry: set BUF's mode with BUF current, so the setup
;; fn rebuilds presentation from the locals restore already laid down.
(define (desktop-apply-mode! buf mode)
  (begin
      (with-current-buffer buf (lambda () (set-mode! mode)))
      ;; The compact dashboard is derived state. Rebuild it during restore so
      ;; a saved desktop shows it before the first command runs.
      (when (boundp (quote dashboard--sync!))
        (dashboard--sync! buf))))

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

(define *desktop-globals* '())   ; ((KEY GET PUT CLEAR) ...)
;; Saved values whose key had no owner when the desktop went back: a file
;; that failed to load at boot. The owner takes its value when it
;; registers, and a save keeps it, so the file never loses it.
(define *desktop-pending* '())   ; ((KEY VALUE) ...)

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

;;; --- minor modes --------------------------------------------------------------
;;; A minor mode = its name in the buffer-local 'minor-modes list + an
;;; idempotent setup fn taking the buffer. Desktop restore re-runs the
;;; setup (restore-minor-modes!) after locals come back, the same way
;;; set-mode! re-runs major-mode setup — so setup fns must rebuild
;;; presentation from the locals they find, never stack hooks twice.

(define (minor-mode-keymap name) (mode-get name 'keymap))

;; give a registered minor mode its keymap after the fact
(define (minor-mode-keymap! name map)
  (define-keymap! map)
  (mode-put! name 'keymap map))

;; (mode-keys! MODE ((KEYS COMMAND) ...)): bind once on MODE's map, at
;; load; every buffer that wears the mode answers, and a buffer's own
;; binding still wins
(define (mode-keys! mode pairs)
  (define-keymap! (mode-keymap mode))
  (for-each (lambda (p) (define-key (mode-keymap mode) (car p) (cadr p))) pairs)
  mode)

;; (minor-mode-keys! NAME ((KEYS COMMAND) ...)): the minor mode's map,
;; NAME-map, in force while the mode is on and gone when it is off
(define (minor-mode-keys! name pairs)
  (let ((map (string-append name "-map")))
    (minor-mode-keymap! name map)
    (for-each (lambda (p) (define-key map (car p) (cadr p))) pairs)
    map))

;; the mode's map joins the buffer's minor maps, first
(define (minor-mode--attach-map! buf name)
  (let ((map (minor-mode-keymap name)))
    (when map
      (buffer-minor-maps! buf
        (cons map (remove (lambda (m) (equal? m map)) (buffer-minor-maps buf)))))))

(define (minor-mode--detach-map! buf name)
  (let ((map (minor-mode-keymap name)))
    (when map
      (buffer-minor-maps! buf
        (remove (lambda (m) (equal? m map)) (buffer-minor-maps buf))))))

(define (minor-mode-on? buf name)
  (let ((ms (buffer-local-value 'minor-modes buf)))
    (if (and ms (member name ms)) #t #f)))

(define (enable-minor-mode! buf name)
  (let ((cur (or (buffer-local-value 'minor-modes buf) '())))
    (unless (member name cur)
      (buffer-set-local! buf 'minor-modes (cons name cur))))
  (minor-mode--attach-map! buf name)
  (runtime--stamp-mode! buf name)
  (let ((setup (mode-get name 'setup)))
    (when setup (setup buf)))
  ;; NAME-hook runs in the buffer, as a minor mode's hook does in Emacs
  (with-current-buffer buf
    (lambda () (run-hooks (string->symbol (string-append name "-hook")))))
  ;; anything that shows the buffer's modes hears of it (the dash panel)
  (run-hook-with-args 'minor-mode-change-hook buf name)
  ;; the setup fn named the buffers its layout wants; now place them
  (layout-enter! buf))

(define (disable-minor-mode! buf name)
  (buffer-set-local! buf 'minor-modes
    (remove (lambda (n) (equal? n name))
            (or (buffer-local-value 'minor-modes buf) '())))
  (minor-mode--detach-map! buf name)
  (let ((teardown (mode-get name 'teardown)))
    (when teardown (teardown buf)))
  (run-hook-with-args 'minor-mode-change-hook buf name))

(define (toggle-minor-mode! name)
  (let ((buf (current-buffer)))
    (if (minor-mode-on? buf name)
        (begin (disable-minor-mode! buf name) #f)
        (begin (enable-minor-mode! buf name) #t))))

;;; --- globalized minor modes ---------------------------------------------------
;;; (define-globalized-minor-mode! GLOBAL LOCAL ELIGIBLE?): the command
;;; GLOBAL turns LOCAL on in every buffer ELIGIBLE? accepts, now and as
;;; buffers appear, and off everywhere. Emacs's define-globalized-minor-mode.

(define *globalized-minor-modes* '())   ; ((global local eligible? on?) ...)

(define (globalized-minor-mode-on? global)
  (let ((e (assoc global *globalized-minor-modes*)))
    (and e (nth 3 e))))

(define (globalized-minor-mode--set! global on?)
  (let ((e (assoc global *globalized-minor-modes*)))
    (when e
      (set! *globalized-minor-modes*
        (cons (list global (nth 1 e) (nth 2 e) on?)
              (alist-delete *globalized-minor-modes* global))))))

(define (globalized-minor-mode--apply! e buf)
  (let ((local (nth 1 e)) (eligible? (nth 2 e)))
    (when (and (eligible? buf) (not (minor-mode-on? buf local)))
      (enable-minor-mode! buf local))))

(define (globalized-minor-mode-on! global)
  (globalized-minor-mode--set! global #t)
  (let ((e (assoc global *globalized-minor-modes*)))
    (when e (for-each (lambda (b) (globalized-minor-mode--apply! e b)) (buffer-list)))))

(define (globalized-minor-mode-off! global)
  (globalized-minor-mode--set! global #f)
  (let ((e (assoc global *globalized-minor-modes*)))
    (when e
      (for-each (lambda (b)
                  (when (minor-mode-on? b (nth 1 e))
                    (disable-minor-mode! b (nth 1 e))))
                (buffer-list)))))

;; a buffer that appears while a globalized mode is on gets the mode
(define (globalized-minor-mode--new-buffer! name)
  (for-each (lambda (e) (when (nth 3 e) (globalized-minor-mode--apply! e name)))
            *globalized-minor-modes*))

(define (globalized-minor-mode--find-file-hook!)
  (globalized-minor-mode--new-buffer! (current-buffer)))

(add-hook! 'buffer-created-hook 'globalized-minor-mode--new-buffer!)
(add-hook! 'find-file-hook 'globalized-minor-mode--find-file-hook!)

(define (define-globalized-minor-mode! global local eligible? &optional doc)
  (set! *globalized-minor-modes*
    (cons (list global local eligible? (globalized-minor-mode-on? global))
          (alist-delete *globalized-minor-modes* global)))
  (define-command global (or doc (string-append "Toggle " local " in every buffer"))
    (lambda ()
      (if (globalized-minor-mode-on? global)
          (begin (globalized-minor-mode-off! global)
                 (message (string-append global " disabled")))
          (begin (globalized-minor-mode-on! global)
                 (message (string-append global " enabled")))))))

;; Fundamental, the state a buffer has before any mode claims it. Nothing
;; remembers the mode you left, as in Emacs. normal-mode reads the file
;; name again and the mode comes back. The echo area states each result.

(define (major-mode-off! buf name)
  (buffer-set-local! buf 'render-mode #f)
  (buffer-set-local! buf 'preview-renderer #f)
  ;; the grammar is the mode's: no mode, no colours
  (buffer-set-local! buf 'ts-lang #f)
  (buffer-set-read-only! buf #f)
  (buffer-set-local! buf 'mode-name #f))

;; Emacs's normal-mode: the mode the file name asks for, applied again.
(define-command "normal-mode"
  "Set the major mode the buffer's file name asks for"
  (lambda ()
    (let* ((buf (current-buffer))
           (path (buffer-path buf))
           (m (and path (auto-mode-for path))))
      (if m
          (begin (set-mode! m) (message (string-append m " on")))
          (message "no mode for this buffer")))))

;;; --- global-mode-string ------------------------------------------------------
;;; The segments at the right edge of the frame modeline, as Emacs's
;;; global-mode-string. A package owns one segment by key. A segment is a
;;; string, a (FACE-CLASS TEXT) pair, or a thunk that returns one of those;
;;; #f or "" removes it. The registry composes every segment into the
;;; frame's extra text; the client draws one span per segment.

(define *global-mode-string* '()) ; ((key value) ...) in insertion order

(define (global-mode-string--segment value)
  (let ((v (if (procedure? value) (value) value)))
    (cond ((and (string? v) (not (equal? v ""))) (list "ml-segment" v))
          ((and (pair? v) (string? (cadr v)) (not (equal? (cadr v) ""))) (list (car v) (cadr v)))
          (else #f))))

(define (global-mode-string-segments)
  (filter (lambda (x) x)
          (map (lambda (e) (global-mode-string--segment (cadr e))) *global-mode-string*)))

(define (global-mode-string-refresh!)
  (set-modeline-extra! (global-mode-string-segments)))

(define (global-mode-string-set! key value)
  (let ((rest (alist-delete *global-mode-string* key)))
    (set! *global-mode-string*
      (if (or (not value) (equal? value ""))
          rest
          (append rest (list (list key value)))))
    (global-mode-string-refresh!)))

(define (global-mode-string-remove! key)
  (global-mode-string-set! key #f))

(define (modeline-toggle-mode! name)
  (let* ((buf (current-buffer))
         (major (or (buffer-local-value 'mode-name buf) "Fundamental")))
    (cond
      ;; a minor mode toggles in place
      ((equal? (mode-get name 'kind) 'minor)
       (if (member name (command-names))
           (run-command name)
           (toggle-minor-mode! name))
       (message (string-append name
                               (if (minor-mode-on? buf name)
                                   " enabled"
                                   " disabled"))))
      ;; the buffer is in another mode: enter this one
      ((not (equal? name major))
       (set-mode! name)
       (message (string-append name " on")))
      ;; Fundamental is no mode: there is nothing to leave, so read the
      ;; file name again. This is the way back for a file buffer.
      ((equal? major "Fundamental")
       (run-command "normal-mode"))
      (else
        (major-mode-off! buf name)
        (message (string-append name " off"))))))

;; the minor maps live in the editor, not in the locals: put them back
;; with the setup
(define (restore-minor-modes! buf)
  (for-each
    (lambda (name)
      (minor-mode--attach-map! buf name)
      (runtime--stamp-mode! buf name)
      (let ((setup (mode-get name 'setup)))
        (when setup (setup buf))))
    (reverse (or (buffer-local-value 'minor-modes buf) '()))))

;; Every mode the editor knows, sorted: (mode-names) names them all,
;; (mode-names 'major) or (mode-names 'minor) one kind. A name with facts
;; but no definition yet is not a mode.
(define (mode-names &optional kind)
  (sort (map car (filter (lambda (e)
                           (let ((k (plist-get (cadr e) 'kind)))
                             (and k (or (not kind) (equal? k kind)))))
                         (registry-list 'mode)))))
(public! 'mode-names "(mode-names [KIND]) — every mode name, sorted; KIND 'major or 'minor gives one kind")
(catalog-meta! 'function "mode-names" 'domain 'modes 'effects '(read))

;; Put the current buffer in the mode NAME. This is the same toggle the
;; modeline click and the mode's own M-x command run, so a major mode
;; enters and a minor mode flips.
(define (load-mode! name)
  (modeline-toggle-mode! name))

(domain! 'modes)
(effects! '(write))
(define-command "load-mode" "Choose a mode by name and put this buffer in it"
  (lambda ()
    (minibuffer-read "Mode: " (mode-names)
      (lambda (name)
        (if (member name (mode-names))
            (load-mode! name)
            (message (string-append "no mode named " name)))))))
(domain! 'unknown)
(effects! '(unknown))

;; #t while a wake rebuilds a buffer's runtime. A wake is not an open:
;; the switcher previews a dormant buffer by re-running its mode setup,
;; and a list whose rows come from the network must not pay that fetch
;; inside a preview. list-mode-init! reads this. It belongs to the job that
;; wakes the buffer: lanes wake buffers at the same time, and one shared flag
;; that each saved and put back could stay on for good.
(define (buffer-waking?) (and (job-local 'buffer-waking) #t))

(define (with-buffer-waking thunk)
  ;; unwind-protect: a setup that raises must not leave the rest of the job
  ;; believing it wakes a buffer
  (let ((was (job-local 'buffer-waking)))
    (job-local-set! 'buffer-waking #t)
    (unwind-protect thunk (lambda () (job-local-set! 'buffer-waking was)))))

;; A dormant buffer wakes with literal persisted locals but none of the
;; runtime machinery those locals describe. Re-run both setup layers with a
;; logical current buffer: restoration must not display or select BUF.
(define (restore-buffer-runtime! buf)
  (runtime--mark! buf)
  ;; A setup that raises does not end the wake. A Scheme file whose language
  ;; server was not there raised here, the owners below never ran, and the
  ;; buffer kept a text older than its file. The error goes to the log.
  (report-errors (string-append "restore-buffer-runtime! " buf)
    (lambda ()
      (with-current-buffer buf
        (lambda ()
          (with-buffer-waking
            (lambda ()
              ;; the one-shot migrations run first: a mode setup reads the
              ;; shape they write (migrations.scm)
              (run-hook-with-args 'buffer-restore-hook buf)
              (let ((mode (buffer-local-value 'mode-name buf)))
                (when mode (set-mode! mode)))
              (restore-minor-modes! buf)))))))
  ;; The modeline is derived state. Rebuild it here so a restored desktop
  ;; shows its top line and its short name before the first command runs.
  (when (boundp (quote dashboard--sync!))
    (dashboard--sync! buf))
  ;; The buffer is whole again, so an owner can act on it. Outside
  ;; with-buffer-waking on purpose: the wake is over, and a list an owner
  ;; opens here is an open.
  (buffer-woken! buf))

;;; --- renaming a buffer ---------------------------------------------------------
;;; buffer-rename! is the mechanism: the buffer keeps its process, so text,
;;; point, locals, overlays and undo all survive. What does NOT survive is
;;; state OTHER things key by the old name — a change hook, a pointer from
;;; another buffer. Each owner fixes its own, here.

;; buffer-renamed-hook: (FN OLD NEW)
;; the rename the editor uses: mechanism, then every owner of name-keyed
;; state. Returns the new name, or #f when the name is taken.
(define (rename-buffer! old new)
  (let ((done (buffer-rename! old new)))
    (when done
      (run-hook-with-args 'buffer-renamed-hook old new))
    done))

(define-command "buffer-rename" "Rename the current buffer without changing its file"
  (lambda ()
    (let ((old (current-buffer)))
      (minibuffer-read (string-append "Rename buffer " old " to: ") '()
        (lambda (input)
          (let ((new (string-trim input)))
            (cond
              ((equal? new "") (message "Buffer needs a name"))
              ((equal? new old) (message (string-append "Buffer is already named " old)))
              ((buffer-known? new)
               (message (string-append "Buffer " new " already exists")))
              ((rename-buffer! old new)
               (message (string-append "Renamed buffer " old " to " new)))
              (else
               (message (string-append "Could not rename buffer " old))))))))))

;;; --- detaching a buffer from its file ------------------------------------------
;;; buffer-detach! is the mechanism (Emacs: set-visited-file-name with no
;;; name): the buffer keeps its text, point, locals and undo, and forgets
;;; its path. A buffer that adopted a file through (buffer-save! PATH) by
;;; mistake writes nothing there after this; a save asks for a path again.

(domain! 'buffers)
(effects! '(write))

;; Returns #t, or #f when no buffer has that name.
(define (detach-buffer! name)
  (and (buffer-known? name)
       (buffer-detach! name)))

(public! 'detach-buffer!
  "(detach-buffer! NAME) — forget NAME's file and keep its text; #t, or #f when no buffer has that name")

(define-command "buffer-detach" "Forget the current buffer's file; keep its text"
  (lambda ()
    (let ((name (current-buffer)))
      (if (buffer-path name)
          (begin
            (detach-buffer! name)
            (message (string-append "Buffer " name " no longer visits a file")))
          (message (string-append "Buffer " name " visits no file"))))))

(domain! 'unknown)
(effects! '(unknown))

;; Packages derive policy from the accepted window state through this seam.
;; Preview uses a different primitive and does not call it.

;; the window state changed: a package that derives state from the windows
;; (groups.scm recalculates the current group) listens on this hook
(define (window-state-changed!)
  (run-hooks 'window-state-change-hook)
  #t)

;; Emacs window-configuration-change-hook. The editor calls this once for
;; each change of a frame's windows or their buffers, whoever made it: a
;; command, a kill that dropped a window onto its next buffer, an agent.
;; The window commands below call window-state-changed! themselves too,
;; so their own modeline is right before they return; this is the answer
;; for every other path.
(define (window-configuration-changed!)
  (scratch--heal!)
  (window-state-changed!)
  (run-hooks 'window-configuration-change-hook))

;; The primitive changes the window and wakes the process; Scheme owns the
;; mode closures, so it also completes runtime restoration in this same
;; interpreter turn. A caller never sees the buffer between those two steps.
;; A switch to a buffer from outside the frame's group switches the group
;; (the owner's ruling, 2026-09-19): the frame enters the buffer's home
;; group, and the buffer opens there as a member. An ungrouped buffer
;; takes the selected window, and the frame leaves its group by the
;; derived rule. A list (ibuffer, ichat) may still float the row it
;; chose; a switch never floats. The same-window action calls
;; switch-to-buffer-here!; the window actions set a window's buffer by
;; id. Emacs: switch-to-buffer-obey-display-actions.
;; A mechanism that puts a buffer in a window it chose — a layout, a
;; swap, a restore, a borrowed window — calls switch-to-buffer-here!.
(define (switch-to-buffer! buf)
  ;; An agent on the frame's real windows (with-frame-windows) does not put
  ;; its work in the selected window. window.scm owns the rule. Restored
  ;; 2026-10-17: 9b0cc4ad dropped it with unrelated pending work.
  (if (and (not (buffer-context?)) (boundp 'display-buffer-agent-refuses?)
           (display-buffer-agent-refuses? buf '()))
      (begin (display-buffer-agent-refusal buf) #f)
      (switch-to-buffer--show! buf)))

(define (switch-to-buffer--show! buf)
  ;; A user visit promotes quiet file loads before deciding target eligibility.
  ;; Logical and agent buffer switches remain headless.
  (when (and (not (buffer-context?)) (boundp 'buffer-promote!)
             (not (agent-edit-author? (current-edit-author))))
    (buffer-promote! buf))
  ;; A buffer opens in the current group: it joins the group it was launched
  ;; from on the way in, so the layout in front of you never changes under
  ;; you and the frame never follows a buffer home (docs/groups.md, "A buffer
  ;; opens in the current group").
  (when (and (not (buffer-context?)) (boundp 'buffer-join-here!))
    (buffer-join-here! buf))
  (cond ((buffer-context?) (switch-to-buffer-here! buf))
        ;; A sidebar buffer always opens in the sidebar, never in a pane.
        ((and (boundp 'sidebar-buffer?) (sidebar-buffer? buf)
              (boundp 'sidebar-show!))
         (let ((win (sidebar-show! buf)))
           (when (and win (window-exists? win))
             (unless (and (boundp 'sidebar-window?) (sidebar-window? (active-window)))
               (set-frame-local! 'sidebar-return (active-window)))
             (select-window! win))
           buf))
        ;; The window model places it (panes-mode.scm). The visit records the
        ;; use on the window that landed it: BUF leads the recent order, as
        ;; switch-to-buffer! promised before the order had its own store, also
        ;; when the draw moved no window. The raw door changes no model and
        ;; selects nothing; the draw records a window it changed by itself.
        ((boundp 'panes-visit!)
         (let ((win (panes-visit! buf)))
           (when (and win (window-exists? win) (boundp 'raw-window-set-buffer!))
             (raw-window-set-buffer! win buf #t))
           buf))
        ;; at boot, before the model loads, the selected window shows it
        (else
          (window-display!
            (lambda ()
              (switch-to-buffer-here! buf)
              (active-window)))
          buf)))

;; the switch itself: the selected window shows BUF, whatever its group
(define (switch-to-buffer-here! buf)
  ;; Only sidebar buffers can occupy the sidebar: step into a real pane first.
  (when (and (not (buffer-context?))
             (boundp 'sidebar-window?)
             (sidebar-window? (active-window))
             (boundp 'sidebar-buffer?)
             (not (sidebar-buffer? buf))
             (boundp 'sidebar--target-pane))
    (let ((target (sidebar--target-pane)))
      (when (and target (not (equal? target (active-window)))
                 (not (sidebar-window? target)))
        (select-window! target))))
  (if (and (not (buffer-context?))
           (boundp 'sidebar-window?)
           (sidebar-window? (active-window))
           (boundp 'sidebar-buffer?)
           (not (sidebar-buffer? buf)))
      #f
      (begin
        ;; the window model places BUF first (panes-mode.scm)
        (when (and (boundp 'panes--show-here!)
                   (not (and (boundp 'sidebar-window?) (sidebar-window? (active-window)))))
          (panes--show-here! buf))
        (let ((restoring (not (buffer-exists? buf)))
              (float (float-window)))
          (window-switch-buffer! buf)
          (when restoring (restore-buffer-runtime! buf))
          ;; a buffer floats only in the float: shown anywhere else it is an
          ;; ordinary buffer again, whatever class it carried
          (when (and (float--class? buf) (not (equal? (active-window) float)))
            (window-float-class! buf #f))
          (unless (buffer-context?) (window-state-changed!))
          buf))))

(define *auto-mode-alist*
  '((".scm" "scheme-mode") (".el" "scheme-mode")
    (".ex" "elixir-mode") (".exs" "elixir-mode")
    (".json" "json-mode") (".rs" "rust-mode")
    (".html" "html-mode") (".htm" "html-mode")
    (".md" "morg-mode") (".markdown" "morg-mode")
    (".txt" "text-mode") (".org" "org-mode")
    (".chat" "chat-mode")))

;; the mode a file name would open in, without switching anything —
;; dired filters by it, and (auto-mode) applies it
;; an entry is a suffix (".scm") or a regexp ("\\.scm$", "^Makefile"), as
;; auto-mode-alist takes a regexp in Emacs. A pattern with a regexp
;; character is a regexp; a plain suffix compares case-insensitively.
(define (auto-mode--regexp? pattern)
  (or (string-contains? pattern "\\")
      (string-contains? pattern "^")
      (string-contains? pattern "$")
      (string-contains? pattern "[")
      (string-contains? pattern "(")
      (string-contains? pattern "*")
      (string-contains? pattern "?")))

(define (auto-mode--matches? pattern name)
  (if (auto-mode--regexp? pattern)
      (re-match? pattern name)
      (string-suffix? (string-downcase pattern) (string-downcase name))))

(define (auto-mode--lookup alist name)
  (let loop ((es alist))
    (cond ((null? es) #f)
          ((auto-mode--matches? (car (car es)) name) (car (cdr (car es))))
          (else (loop (cdr es))))))

(define (auto-mode-for name)
  (auto-mode--lookup *auto-mode-alist* name))

;; the mode for a script by the interpreter its first line names:
;; #!/usr/bin/env guile, #!/bin/sh. Emacs's interpreter-mode-alist.
(define *interpreter-mode-alist*
  '(("guile" "scheme-mode") ("scheme" "scheme-mode") ("chibi-scheme" "scheme-mode")
    ("elixir" "elixir-mode")))

;; the mode for a buffer by a regexp on its first line: Emacs's
;; magic-mode-alist. Empty by default; a package adds its own.
(define *magic-mode-alist* '())

(define (auto-mode--first-line buf)
  (let* ((size (buffer-size buf))
         (text (with-current-buffer buf
                 (lambda () (buffer-substring 0 (if (< size 256) size 256)))))
         (lines (string-split text "\n")))
    (if (pair? lines) (car lines) "")))

;; the program a shebang names: the last word of the line, after the
;; last slash. "#!/usr/bin/env guile" and "#!/usr/local/bin/guile" both
;; answer guile.
(define (auto-mode--interpreter line)
  (and (string-prefix? "#!" line)
       (let* ((words (filter (lambda (w) (> (string-length w) 0))
                             (string-split (substring line 2 (string-length line)) " ")))
              (last (if (pair? words) (car (reverse words)) ""))
              (prog (car (reverse (string-split last "/")))))
         (let loop ((es *interpreter-mode-alist*))
           (cond ((null? es) #f)
                 ((equal? (car (car es)) prog) (car (cdr (car es))))
                 (else (loop (cdr es))))))))

;; the mode a buffer would open in: its first line first (magic, then the
;; interpreter), then its name
(define (auto-mode-for-buffer buf &optional name)
  (let ((line (auto-mode--first-line buf)))
    (or (let loop ((es *magic-mode-alist*))
          (cond ((null? es) #f)
                ((re-match? (car (car es)) line) (car (cdr (car es))))
                (else (loop (cdr es)))))
        (auto-mode--interpreter line)
        (auto-mode-for (or name buf)))))

;; A buffer that already wears the mode its name implies is done: the
;; setup fn ran when the buffer opened. Re-running it re-parses the whole
;; buffer, and a preview calls auto-mode on every step. One 18 MB file
;; under the point cost 950 ms per keystroke before this guard.
;; A caller that WANTS the setup fn again (a reload, a desktop restore)
;; calls set-mode! by name; auto-mode only decides a new buffer's mode.
(define (auto-mode path)
  (let ((m (auto-mode-for-buffer (current-buffer) path)))
    (when (and m (not (buffer-derived-mode? (current-buffer) m)))
      (set-mode! m))))

;; The directory the file candidates come from. A candidate is a bare
;; name, so the annotator cannot stat it on its own; the file prompt sets
;; this as it lists, through file-candidates below.
(define *marginalia-file-dir* "")

;; what a file name means in a prompt: the mode it would OPEN in, then its
;; size and its date, the same three dired shows. A directory opens in
;; Dired, and the stat says which entries are directories — a listing
;; marks them with a trailing "/", dired's ".." carries no mark, and both
;; read the same. A name no entry above claims opens in Fundamental, which
;; is a mode like any other — so the column stays full and says something
;; true. The size pads itself: a size reads right-aligned, and only the
;; field knows that.
;; This lambda is the file prompt's hot loop: it runs once for every entry
;; in the directory. Read the stat once, and scan auto-mode-alist once —
;; the icon column and the mode column both want the mode, and file-icon
;; would scan the alist a second time to find it.
(marginalia! 'file
  (lambda (name)
    (let* ((st (file-stat (string-append *marginalia-file-dir* name)))
           (dir? (string-prefix? "d" (car st)))
           (mode (and (not dir?) (auto-mode-for name))))
      (list (if dir? (mode-icon "Dired") (mode-icon mode))
            (if dir? "Dired" (or mode "Fundamental"))
            (string-pad-left (car (cdr st)) 6)
            (car (cdr (cdr st)))))))

(define-mode "text-mode" (lambda () #t))

;; The base every language mode is built from, the way Emacs builds one.
;; It adds no keys and no setup of its own. What it gives is one ancestor
;; to ask about — (buffer-derived-mode? BUF "prog-mode") is "is this
;; buffer source code" — one map to hang a key every source buffer wants
;; on, and prog-mode-hook, which runs before the language's own hook.
(define-mode "prog-mode" (lambda () #t))
(define-derived-mode "scheme-mode" "prog-mode" (lambda () #t))   ; scheme grammar pending

(mode-doc! "prog-mode"
  "The base of every language mode. It adds no keys of its own: `prog-mode-map` and `prog-mode-hook` are where a key or a setting for every source buffer goes.")

(mode-doc! "text-mode"
  "Plain prose: `.txt`. The mode adds no keys. `C-c C-v` renders the file, because the renderer reads the extension.")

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
(define (symbol-at-point-in chars)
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

(define (symbol-at-point) (symbol-at-point-in *symbol-chars*))

;;; --- context providers --------------------------------------------------------
;;; Every chat and agent send says what the user is looking at: one line for
;;; each visible buffer, the last focused first, with its mode and the line
;;; its window shows point on. Only the name rides, never the text, so
;;; "this" in a chat means the thing in the other window and the agent reads
;;; it itself. A mode adds what a line cannot say with
;;; (register-context-provider! "notmuch-mode" fn), where fn takes the
;;; buffer name and returns a short description or #f.

;; the provider of a mode is the keyed hook (context-provider MODE)
(define (register-context-provider! mode fn)
  (add-hook! (list 'context-provider mode) fn))

(define (buffer-context buf)
  (run-hook-with-args-until-success
    (list 'context-provider (or (buffer-local-value 'mode-name buf) "")) buf))

;; the snapshot is on unless editor-context-snapshot is #f; then only the
;; providers speak. agent-session defines the setting, which loads later.
(define (editor-context-snapshot?)
  (not (and (boundp 'editor-context-snapshot) (not editor-context-snapshot))))

;; BUF's selected text as a fenced block under its line, or #f when nothing is selected
(define (editor-context-selection buf)
  (let ((text (or (ignore-errors (lambda () (with-current-buffer buf (lambda () (region-text))))) "")))
    (and (not (equal? (string-trim text) ""))
         (string-append "\n  selected:\n```\n" text "\n```"))))

;; BUF as one line: its name, its mode and the line POS is on, then what
;; its mode's provider adds, then its selection; with the snapshot off, the provider's text or #f
(define (editor-context-section buf line)
  ;; the imenu entry that holds LINE: the last one starting at or above it.
  ;; Picking a section in imenu moves point there, so that is how the user
  ;; points the agent at one. The page's tabs are no place in the text, and
  ;; a list can count all its rows to label them: only the own rows are read.
  (let* ((rows (or (ignore-errors (lambda () (imenu--own-rows buf))) '()))
         (best (fold (lambda (best r)
                       (if (and (integer? (car r)) (<= (car r) line)
                                (or (not best) (>= (car r) (car best))))
                           r best))
                     #f rows)))
    (and best (string? (caddr best))
         (string-append ", section \"" (caddr best) "\""
                        (if (and (string? (cadr best)) (not (equal? (cadr best) "")))
                            (string-append " (" (cadr best) ")") "")))))

(define (editor-context-line buf pos)
  (let ((ctx (buffer-context buf)))
    (if (not (editor-context-snapshot?))
        ctx
        (let ((line (and pos (with-current-buffer buf (lambda () (line-number-at-pos pos)))))
              (sel (editor-context-selection buf)))
          (string-append "- " (editor-context-name buf) " (" (or (buffer-local-value 'mode-name buf) "fundamental-mode") ")"
                         (if line (string-append ", line " (number->string line)) "")
                         (or (and line (editor-context-section buf line)) "")
                         (if ctx (string-append ": " ctx) "")
                         (or sel ""))))))

;; what an agent calls BUF: a chat goes by its id, and its name, which a
;; title changes, is only a label; any other buffer goes by its name
(define (editor-context-name buf)
  (let ((id (and (buffer-known? buf) (buffer-local-value 'chat-id buf))))
    (if id (string-append id " " (format "~s" buf)) buf)))

;; one line for every visible buffer except EXCLUDE (the chat itself) and
;; SKIP, deduped, the last focused first; "" when none has a line
(define (editor-context exclude &optional skip)
  (let loop ((ws (window-list)) (seen '()) (acc '()))
    (if (null? ws)
        (string-join (map cadr (sort acc)) "\n")
        (let ((win (car (car ws))) (buf (cadr (car ws))))
          (if (or (equal? buf exclude) (equal? buf skip) (member buf seen))
              (loop (cdr ws) seen acc)
              (let ((line (editor-context-line buf (window-point win))))
                (loop (cdr ws) (cons buf seen)
                      (if line
                          (cons (list (- (or (buffer-last-seen buf) 0)) line) acc)
                          acc))))))))

;;; --- targets & actions (embark) -----------------------------------------------
;;; The thing at point is a typed TARGET: (type id label). Modes register
;;; a provider; types register ACTIONS ((name fn) ...). One table serves
;;; every consumer: C-. pops the action menu, and the act tool lets the
;;; model drive the same verbs the keyboard does.

;; the provider of a mode is the keyed hook (target-provider MODE);
;; FN: buf -> target or #f
(define (register-target-provider! mode fn)
  (add-hook! (list 'target-provider mode) fn))

(define (target-at buf)
  (run-hook-with-args-until-success
    (list 'target-provider (or (buffer-local-value 'mode-name buf) "")) buf))

(define *embark-actions* '())     ; ((type ((name fn) ...)) ...)

(define (register-actions! type actions)
  (set! *embark-actions* (alist-put *embark-actions* type actions)))

(define (actions-for type)
  (let ((e (assoc type *embark-actions*)))
    (if e (cadr e) '())))

(define-command "embark-act" "Act on the thing at point"
  (lambda ()
    (let ((t (target-at (current-buffer))))
      (if (not t)
          (message "nothing at point to act on")
          (let* ((type (car t)) (id (cadr t)) (label (caddr t))
                 (acts (actions-for type)))
            (if (null? acts)
                (message (string-append "no actions for "
                                        (symbol->string type)))
                (minibuffer-read
                  (string-append (symbol->string type) " · " label " → ")
                  (map (lambda (a) (list (car a) "")) acts)
                  (lambda (name)
                    (let ((a (assoc name acts)))
                      (when a ((cadr a) id)))))))))))

(global-set-key "C-." "embark-act")

(category! 'targets)
(public! 'register-target-provider! "(register-target-provider! MODE FN) — FN buf -> (type id label) target at point, or #f")
(public! 'register-actions! "(register-actions! 'type '((name fn)...)) — verbs for a target type; C-. and the act tool use them")
(public! 'target-at "(target-at BUF) — the typed target at BUF's point, or #f")

;; the paragraph chat/agent sends prepend. A command that asks the chat
;; EXCLUDE from another buffer (C-c RET) leaves (BUF POS) in its local
;; editor-context-source; that buffer goes first, for this one send.
(define (editor-context-preamble exclude)
  (let* ((src (and (buffer-exists? exclude) (buffer-local-value 'editor-context-source exclude)))
         (src (and src (buffer-exists? (car src)) src))
         (asked (and src (editor-context-line (car src) (cadr src))))
         (rest (editor-context exclude (and src (car src))))
         (ctx (cond ((and asked (equal? rest "")) (string-append asked " (asked from here)"))
                    (asked (string-append asked " (asked from here)\n" rest))
                    (else rest))))
    (when src (buffer-set-local! exclude 'editor-context-source #f))
    (if (equal? ctx "")
        ""
        (string-append
          "[Editor context — what the user is looking at right now, the last focused first:\n" ctx
          "\n" (editor-context-this-chat exclude)
          "\nWhen the user says \"this chat\" they mean the one marked this chat."
          " Any other \"this\" is the first item above.]\n\n"))))

;; the chat the user types in: the context lists leave it out, so name it
(define (editor-context-this-chat chat)
  (string-append "- " (editor-context-name chat) " (this chat, where the user types)"))

(define (ts-mode lang)
  (lambda () (buffer-set-local! (current-buffer) 'ts-lang lang)))

(mode-doc! "html-mode"
  "HTML, parsed. You get the colours, and `C-M-f` and `C-M-b` step over whole elements. `C-c C-v` shows the rendered page, because the renderer reads the extension. `C-c C-a` runs the page as an app: its own scripts, its own storage, and the files beside it. A save reloads it, and `C-g` gives the keyboard back.")

;; revert-buffer: re-read the file from disk (discards buffer edits).
;; Kill + re-visit so modes, hooks and fontification re-apply cleanly.
(define-command "revert-buffer" "Re-read the current buffer's file from disk"
  (lambda ()
    (let* ((buf (current-buffer))
           (path (buffer-path buf))
           (p (point)))
      (if (not path)
          (message "Buffer is not visiting a file")
          (begin
            (buffer-kill! buf)
            (visit path)
            (goto-char! (min p (buffer-size (current-buffer))))
            (message "Reverted"))))))

;;; --- apps --------------------------------------------------------------
;;; preview-mode renders a page the way eww does: themed, and inert. An app
;;; needs the opposite. It keeps the colours the author wrote, it runs its
;;; own JavaScript, it keeps its own storage, and it loads the files beside
;;; it. So an app window draws a frame on the app origin — a different port,
;;; which the browser reads as a different origin — and that origin serves
;;; this buffer's live text plus the directory its file lives in.
;;;
;;; The two are separate commands on purpose. A downloaded .html that you
;;; open to read must not run anything; `C-c C-v` reads it, `C-c C-a` runs
;;; it, and the difference is a key you press.

;; The app itself lives in packages/preview.scm, which defines every one
;; of these and hooks the save. Both copies loaded and both hooks ran, so
;; one save reloaded every app twice. A package owns the app; this file
;; keeps the keys, and preview.scm binds the same three.

(define-mode "elixir-mode" (ts-mode "elixir"))
(define-mode "rust-mode" (ts-mode "rust"))

;; A language mode sets one buffer-local: `ts-lang`. That local starts the
;; incremental parser, and the parser supplies the colours, the sexp
;; motion and imenu. The mode adds no keys of its own — the global keys do
;; the work, and they need the parser to answer.
(mode-doc! "elixir-mode"
  "Elixir, parsed. You get the colours, `C-M-f` and `C-M-b` over forms, and `M-g i` for the definitions in the file.")
(mode-doc! "json-mode"
  "JSON, parsed. You get the colours, and `C-M-f` and `C-M-b` step over whole objects and arrays.")
(mode-doc! "rust-mode"
  "Rust, parsed. You get the colours, `C-M-f` and `C-M-b` over forms, and `M-g i` for the definitions in the file.")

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
(define *region-lifters* '())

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
(define *global-mark-ring* '())    ; ((BUF POS) ...), newest first

(define (mark-ring &optional buf)
  (or (buffer-local-value 'mark-ring (or buf (current-buffer))) '()))

(define (global-mark-ring) *global-mark-ring*)

;; the old mark joins the ring, and the global ring when the buffer is
;; not the newest entry's
(define (push-mark! &optional pos nomsg)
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
(define (pop-to-mark!)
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

(define *font-lock-keywords* '())     ; ((MODE (REGEXP FACE) ...) ...)
(define *font-lock-hooks* '())        ; ((BUF HANDLE) ...)

(define (font-lock-set-keywords! mode keywords)
  (set! *font-lock-keywords* (hook--alist-put *font-lock-keywords* mode keywords))
  mode)

;; the keywords of MODE and its parents, the parent's first
(define (font-lock-keywords mode)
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

(define (font-lock-refontify! buf)
  (when (buffer-exists? buf)
    (let ((kws (font-lock-keywords (buffer-local-value 'mode-name buf))))
      (overlay-set! buf 'font-lock
        (if (null? kws) '() (font-lock--spans (buffer-text buf) kws))))))

;; the reactor binds a rule to one buffer process, so setup replaces the
;; old rule, as markdown-mode does
(define (font-lock-enable! buf)
  (let ((old (assoc buf *font-lock-hooks*)))
    (when old (remove-on-change! (cadr old)))
    (set! *font-lock-hooks* (alist-put *font-lock-hooks* buf (on-change! buf
                    (lambda (pos inserted deleted source)
                      (unless (equal? source "locals")
                        (buffer-when-visible! buf 'font-lock
                          (lambda () (font-lock-refontify! buf)))))
                    'eager)))
    (buffer-when-shown! buf 'font-lock (lambda () (font-lock-refontify! buf)))))

(define (font-lock-disable! buf)
  (let ((old (assoc buf *font-lock-hooks*)))
    (when old
      (remove-on-change! (cadr old))
      (set! *font-lock-hooks* (alist-delete *font-lock-hooks* buf)))
    (overlay-set! buf 'font-lock '())))

(define-command "isearch-forward" "Do incremental search forward"
  (lambda () (isearch #f)))
(define-command "isearch-backward" "Do incremental search backward"
  (lambda () (isearch #t)))

;;; --- files & buffers -------------------------------------------------------

;; Every owner can apply policy to one truly new buffer. Waking a dormant
;; buffer does not run these hooks because that buffer already has state.
;; buffer-created-hook: (FN NAME)
(define (buffer-created! name)
  (when (string? name) (buffer-set-local! name 'created-at (current-time)))
  (run-hook-with-args 'buffer-created-hook name)
  name)

;; A buffer carries the two times that say whether anyone still wants it:
;; when it was made, and when the user last had it in front of them. Both
;; are locals, so a checkpoint keeps them, and a local reads out of a
;; dormant buffer without waking it. Nothing else can answer the question:
;; the MRU ring holds names with no times, and it pads its tail with every
;; other known buffer in alphabetical order.
(define buffer-seen-coarse-seconds 60)
(define *buffer-seen-stamps* '())

(define (buffer-seen-memo b)
  (let ((e (assoc b *buffer-seen-stamps*))) (and e (cadr e))))

(define (buffer-seen-memo! b t)
  (set! *buffer-seen-stamps* (alist-put *buffer-seen-stamps* b t)))

;; when the local was last written; the memo itself stays exact
(define *buffer-seen-written* '())

(define (buffer-note-seen! b)
  ;; the memo moves on every focus, so "last focused first" orders
  ;; right; the local gets one write a minute. The hook behind this runs
  ;; on every window configuration change, and a local write is a call
  ;; into the buffer's own process.
  (when (and (string? b) (buffer-known? b))
    (let* ((now (current-time))
           (e (assoc b *buffer-seen-written*))
           (was (and e (cadr e))))
      (buffer-seen-memo! b now)
      (when (or (not (number? was)) (> (- now was) buffer-seen-coarse-seconds))
        (set! *buffer-seen-written* (alist-put *buffer-seen-written* b now))
        (buffer-set-local! b 'last-seen now))))
  b)

(define (buffer-last-seen b)
  ;; the memo answers a drawn list without touching the buffer; a miss
  ;; reads the local once and keeps it, so a table pays this per boot.
  (let ((memo (buffer-seen-memo b)))
    (or memo
        (and (buffer-known? b)
             (let ((t (buffer-local-value 'last-seen b)))
               (when (number? t) (buffer-seen-memo! b t))
               (and (number? t) t))))))

;; The other half. A dormant buffer is absent from (buffer-list), so a
;; pass over the open buffers cannot reach it while it sleeps, and it
;; missed every seam that ran meanwhile. This is where an owner catches
;; that buffer up. It runs on a desktop restore too, which is the same
;; event: state came back from a checkpoint, not from nothing.
;; buffer-woken-hook: (FN NAME)
(define (buffer-woken! name)
  (run-hook-with-args 'buffer-woken-hook name)
  name)

;; A new buffer inherits the directory of the buffer that made it (Emacs:
;; default-directory is buffer-local and copied from the current buffer at
;; creation). Without this, every non-file buffer — chat, shell, agent
;; thread, listing — answers "~" and C-x C-f from it loses your place.

;; A buffer name that is a file on disk names that file. An empty buffer
;; under such a name holds a lie, and the first save turns the lie into
;; a clobber: an agent made ~/.compos/init.scm that way and wrote seven
;; lines over a hundred. A directory name is not a file: a Dired listing
;; is a plain buffer named by its directory.
(define (buffer-shadows-file? name)
  (and (string? name)
       (string-prefix? "/" name)
       (not (remote-path? name))
       (not (buffer-path name))
       (file-exists? name)
       (not (file-directory? name))))

(define (buffer-create name)
  (if (and (not (buffer-known? name)) (buffer-shadows-file? name))
      ;; the name is a file: load it, so the buffer starts as the file
      (find-file name)
      (let ((fresh (not (buffer-exists? name)))
            (new (not (buffer-known? name))))
        (raw-buffer-create name)
        (when (and fresh (boundp (quote default-directory)))
          (buffer-set-local! name 'default-directory (default-directory)))
        (when new (buffer-created! name))
        name)))

;;; --- write policy ----------------------------------------------------------
;; Two primitives put text on disk: write-file! and buffer-save!. Every write
;; this editor makes goes through one of them, so they are the one door, and
;; this is the one guard on it. Elixir supplies the raw write. The rules here
;; decide which writes happen.
;;
;; A rule is a record: a name, a reason, a confirmable flag, and a predicate.
;; The predicate reads the target PATH and the SOURCE buffer, and answers #t
;; to refuse. SOURCE is #f when a program writes a file it owns (a theme file,
;; a cache, a test fixture), and the rules that need a buffer pass on those.
;;
;; The list is data: write-rules reads it, a package appends to it. This is
;; why there is no policy language here. A rule needs buffer-path, the buffer
;; locals and the file system, and Scheme already reads all three. A language
;; that could express this rule would have to reach the same three things,
;; and then it would be Scheme with worse spelling.
;;
;; The rule that exists first: on 2026-09-09 layouts.ex, 3982 lines, became
;; the 730-line transcript of a chat buffer. The daemon then could not boot,
;; because a clobbered .ex fails the compile.

(domain! 'files)
(effects! '(pure))

(defvar '*write-rules* '())

;; a one-shot permit, and it names the file it permits. The door spends it,
;; so an error on the way cannot leave the rules off, and a permit for one
;; file can never carry a write to another.
(defvar '*write-permit* #f)

;; raw-write-file! and raw-buffer-save! are the primitives under the doors
;; below; Compos.Core.SchemeRawNames registers them.

;; REASON is a string, or a procedure of (PATH SOURCE) that answers one.
;; CONFIRMABLE? says whether a human answering a question can set this rule
;; aside. A rule about clobbering is confirmable, because overwriting a file
;; on purpose is a real gesture. A rule about where a kind of file may live
;; is not: no answer makes a .scm belong outside a Scheme root.
(define (defwrite-rule! name reason confirmable? pred)
  (set! *write-rules*
        (append (alist-delete *write-rules* name)
                (list (list name reason confirmable? pred))))
  name)

(define (write-rules) *write-rules*)

(define (write-rule-name r) (car r))
(define (write-rule-reason r) (cadr r))
(define (write-rule-confirmable? r) (caddr r))
(define (write-rule-pred r) (cadr (cddr r)))

;; #f when the write is allowed, else the reason it is not.
(define (write-refusal path source permitted?)
  (let loop ((rules *write-rules*))
    (cond ((null? rules) #f)
          ((and permitted? (write-rule-confirmable? (car rules)))
           (loop (cdr rules)))
          (((write-rule-pred (car rules)) path source)
           (let ((reason (write-rule-reason (car rules))))
             (string-append (if (procedure? reason) (reason path source) reason)
                            " [" (symbol->string (write-rule-name (car rules))) "]")))
          (else (loop (cdr rules))))))

;; Let the next write to PATH set the confirmable rules aside. Only a human
;; answer reaches this: the overwrite question in write-file. An agent never
;; sees that question, so an agent never gets the permit.
(define (allow-one-write! path)
  (set! *write-permit* path)
  path)

;; the door. Spend the permit whatever the verdict, so it never outlives the
;; write it was given for.
(define (write-check! path source)
  (let ((permitted? (equal? *write-permit* path)))
    (set! *write-permit* #f)
    (write-refusal path source permitted?)))

(define (write-refuse! path reason)
  (error (string-append "Refused to write " (abbreviate-file-name path)
                        ": " reason)))

(effects! '(write))

;; PATH is the file; TEXT is what goes in it; SOURCE is the buffer whose text
;; this is, or absent when a program writes a file it owns.
(define (write-file! path &optional text source)
  (let ((no (write-check! path (if source source #f))))
    (if no
        (write-refuse! path no)
        (raw-write-file! path text))))

;; the same door for a write that adds to the end of a file: a log, a ledger
(define (append-file! path text &optional source)
  (let ((no (write-check! path (if source source #f))))
    (if no
        (write-refuse! path no)
        (raw-append-file! path text))))

;; the same door for a secret: one step, and its owner alone can read it
(define (write-private-file! path bytes)
  (let ((no (write-check! path #f)))
    (if no
        (write-refuse! path no)
        (raw-write-private-file! path bytes))))

(define (buffer-save! &optional path)
  (let* ((source (current-buffer))
         (target (if path path (buffer-path source))))
    (if (not target)
        (raw-buffer-save!)
        (let ((no (write-check! target source)))
          (cond (no (write-refuse! target no))
                (path (raw-buffer-save! path))
                (else (raw-buffer-save!)))))))

(effects! '(read))

;; #t when writing OLD to P replaces a file that OLD is not already the
;; buffer for. This is the question write-file asks a person.
(define (write-overwrites? old p)
  (and (file-exists? p)
       (not (file-directory? p))
       (not (equal? (buffer-path old) p))))

(define (write--under-root? path root)
  (and (string? root)
       (let ((r (file-realpath root)))
         (or (equal? path r)
             (string-prefix? (string-append r "/") path)))))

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
(define (add-to-list! var value &optional at-end)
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
(define (locate-library name)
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
(define *load-times* '())
(define *load-times--open* '())
(define *load-times--top* 0)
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

(define (load name)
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
(define *features-loading* '())   ; the require chain, innermost first
(define *after-load-thunks* '())  ; ((FEATURE THUNK) ...), newest first

(define (featurep f) (and (member f *features*) #t))

;; (provide F) records F and runs the thunks waiting on it, in the order
;; with-eval-after-load took them
(define (provide f)
  (unless (featurep f) (set! *features* (cons f *features*)))
  (let ((waiting (reverse (filter (lambda (e) (equal? (car e) f)) *after-load-thunks*))))
    (set! *after-load-thunks* (alist-delete *after-load-thunks* f))
    (for-each (lambda (e) ((cadr e))) waiting))
  f)

;; (with-eval-after-load F THUNK): THUNK runs now when F is provided, or
;; when F is provided later. The glue between two packages goes here, so
;; neither package needs the other at load time.
(define (with-eval-after-load f thunk)
  (if (featurep f)
      (thunk)
      (set! *after-load-thunks* (cons (list f thunk) *after-load-thunks*)))
  f)

(define (require--chain f)
  (string-join (map symbol->string (reverse (cons f *features-loading*))) " -> "))

;; (require F [FILENAME]) loads F unless it is provided. FILENAME names
;; the file when it is not F.scm on load-path. An error names the
;; chain of requires that reached the missing or cyclic feature.
(define (require f &optional filename)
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

(define *autoloads* '())   ; ((NAME FILE) ...): NAME a symbol or a command name

(define (autoload--note! name file)
  (set! *autoloads* (alist-put *autoloads* name file)))

(define (autoload--forget! name)
  (set! *autoloads* (alist-delete *autoloads* name)))

;; the file an autoload stub would load for NAME, or #f when NAME is defined
(define (autoload-file name)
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

(define (autoload name file &optional doc)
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
(define (autoload-command name file &optional doc)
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
(define (autoload-mode name file)
  (unless (mode-get name 'kind) (autoload--note! name file))
  name)

;; (autoload-modes "a-mode" ...) is a cookie form: the harvest reads it with
;; the file's path. A plain load of the file runs it here and does nothing,
;; because the file then defines the modes itself.
(define (autoload-modes &rest names) names)

;; load the file an autoload-mode names for NAME; #t when NAME is defined after
(define (mode-autoload! name)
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
(define (autoload-harvest! &optional dirs)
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

;; Where a .scm file may live: every load-path directory, the home, and
;; whatever the user adds here to work on Scheme somewhere else.
(defvar '*scheme-write-roots* '())

(define (scheme-write-roots)
  (append load-path (list (compos-home) (compos-cache-dir) (compos-temp-dir))
          *scheme-write-roots*))

(effects! '(pure))

;; 1. The disaster rule. A buffer writes the file it read, or a file that is
;;    not there yet. It never writes over a file whose text it never held:
;;    that text is not the file plus edits, it is a replacement.
(defwrite-rule! 'buffer-reads-what-it-writes
  "the file is there and this buffer never read it" #t
  (lambda (path source)
    (and source (write-overwrites? source path))))

;; A directory that already holds a .scm file is a Scheme directory. This is
;; what lets the rule below leave every worktree and every other project
;; alone, while a stray .scm still cannot appear in a directory that has
;; none. The scan runs only when the file is not there yet.
(define (scheme-directory? dir)
  (let loop ((names (list-dir dir)))
    (cond ((null? names) #f)
          ((string-suffix? ".scm" (car names)) #t)
          (else (loop (cdr names))))))

(define (under-scheme-root? path)
  (let ((real (file-realpath path)))
    (let loop ((roots (scheme-write-roots)))
      (cond ((null? roots) #f)
            ((write--under-root? real (car roots)) #t)
            (else (loop (cdr roots)))))))

;; 2. A Scheme file is source, and source belongs where the source is. A .scm
;;    may join a directory that already holds one, and it may start a new one
;;    under a Scheme root. It may not appear anywhere else. No answer to a
;;    question changes where a kind of file lives, so this rule is absolute:
;;    to work on Scheme somewhere new, name the directory in
;;    *scheme-write-roots*.
(defwrite-rule! 'scheme-files-in-scheme-roots
  "a .scm file belongs beside other Scheme, or under a Scheme root; see *scheme-write-roots*" #f
  (lambda (path source)
    (and source
         (string-suffix? ".scm" path)
         (not (file-exists? path))
         (not (under-scheme-root? path))
         (not (scheme-directory? (path-directory path))))))

;; 3. A chat buffer holds a rendering of a conversation. The only files it
;;    can become are the ones that read back as one. No answer to a question
;;    puts a transcript in a source file, so this rule is absolute too.
(defwrite-rule! 'chat-writes-chat-files
  "a chat buffer writes only a .chat or a .md file" #f
  (lambda (path source)
    (and source
         (buffer-local-value 'agent-slug source)
         (not (string-suffix? ".chat" path))
         (not (string-suffix? ".md" path)))))

(effects! '(read))

(define-command "write-rules" "List the rules that decide which writes happen"
  write-rules
  'show (lambda (rules)
          (for-each
            (lambda (r)
              (message (string-append (symbol->string (write-rule-name r))
                                      (if (write-rule-confirmable? r)
                                          " (a person can confirm past it): "
                                          " (absolute): ")
                                      (write-rule-reason r))))
            rules)
          (message (string-append (number->string (length rules))
                                  " write rules; see *messages*"))))

;; The end of every save path: the buffer matches the file, the hooks
;; run, and the echo area names the file.
(define (save-done! path)
  (buffer-mark-saved! (current-buffer))
  (run-hooks 'after-save-hook)
  (message (string-append "Wrote " path)))

;; The client placed point or a pointer selection with no command to run
;; post-command-hook: record the landing, arm editing state on writable
;; buffers so the caret shows and Shift-selection works immediately, then
;; run point-motion-hook.
(define (client-point-moved! buf)
  (editing--check-landing!)
  (when (and (buffer-exists? buf) (not (buffer-read-only? buf)))
    (editing-state-on! buf))
  (run-hook-with-args 'point-motion-hook buf))

;; remote buffers save over ssh, never through the local filesystem
(define (save-remote-buffer! bpath)
  (let ((hp (remote-parse bpath)))
    (let ((r (remote-write (car hp) (cadr hp) (buffer-text (current-buffer)))))
      (if (pair? r)   ; (error MSG)
          (message (string-append "Write failed: " (cadr r)))
          (save-done! bpath)))))

(define-command "save-buffer" "Save the current buffer to its file"
  (lambda ()
    (run-hooks 'before-save-hook)
    (let ((bpath (buffer-path (current-buffer))))
      (cond ((and bpath (remote-path? bpath)) (save-remote-buffer! bpath))
            ;; a rich chat's buffer text is a rendering (cards, folds, the
            ;; input marker); what belongs in the FILE is its identity plus
            ;; the portable transcript, which is what an opened .chat reads
            ((and bpath (boundp (quote chat-file-text))
                  (chat-file-text (current-buffer)))
             (write-file! bpath (chat-file-text (current-buffer))
                          (current-buffer))
             (save-done! bpath))
            (else (save-local-buffer!))))))

(define (save-local-buffer!)
    (let* ((buf (current-buffer))
           (bpath (buffer-path buf))
           (named-path (and (string-prefix? "/" buf)
                            (not (remote-path? buf))
                            buf))
           (path (or bpath named-path)))
      (cond
        ;; Never overwrite a file-backed name that was opened without
        ;; reading it. That requires the explicit write-file gesture.
        ((buffer-shadows-file? buf)
         (error (string-append
                  (abbreviate-file-name buf)
                  " exists on disk and this buffer never read it."
                  " Use write-file to write over it.")))
        ;; Pass the known target explicitly. The raw save primitive requires
        ;; that target in this path and adopts it as the buffer's file path.
        (path
         (let ((p (buffer-save! path)))
           (unless (buffer-local-value 'mode-name buf)
             (auto-mode p))
           (save-done! p)))
        ;; no file name at all: C-x C-s falls through to write-file
        (else (run-command "write-file")))))

;; write-file makes the buffer BECOME the file buffer: visit reads the
;; file back and auto-mode applies — a chat saved as .chat opens as a
;; chat, forever after C-x C-s just saves.
;; An answer that names a directory writes the buffer's own name into
;; it, as Emacs does. A chat that a person writes somewhere on purpose
;; works there from then on: the directory is chat identity, and the
;; .chat header carries it across a restart.
(define (write-file-target old path0)
  (let ((p (expand-path (normalize-file-input (string-trim path0)))))
    (if (file-directory? p)
        (string-append p "/" (write-file-default-name old))
        p)))

;; C-x C-w over a file that is already there is a real gesture, so a person
;; may do it. The question is the only way past the confirmable write rules,
;; and the answer buys exactly one write, to exactly this file. An agent
;; never sees a question, so this door does not open for one.
(define (write-buffer-to-file! old path0)
  (unless (equal? (string-trim path0) "")
    (let ((p (write-file-target old path0)))
      (if (write-overwrites? old p)
          (y-or-n (string-append (abbreviate-file-name p) " is a file. Replace it with "
                                 old "?")
                  (lambda ()
                    (allow-one-write! p)
                    (write-buffer-to-file-now! old p)))
          (write-buffer-to-file-now! old p)))))

(define (write-buffer-to-file-now! old p)
  (if (equal? p old)
          ;; the buffer already carries this name: adopt, do not re-visit
          (begin
            (buffer-save! p)
            (save-done! p))
          (let ((g (buffer-group old))
                (record (buffer-local-value 'chat-wire-turns old))
                (chat? (buffer-local-value 'agent-slug old)))
            (when chat?
              (buffer-set-local! old 'chat-directory (path-directory p)))
            (write-file! p (or (chat-file-text old) (buffer-text old)) old)
            (visit p)
            (when g (buffer-set-local! (current-buffer) 'group g))
            (when record
              (buffer-set-local! (current-buffer) 'chat-wire-turns record))
            (when chat?
              (buffer-set-local! (current-buffer) 'chat-directory
                                 (path-directory p)))
            (buffer-kill! old)
            (save-done! p))))

;; A pathless buffer still has a useful name and mode. Use both when C-x C-w
;; asks for a destination. Outer stars are editor notation, not filename
;; characters. The mode supplies an extension only when the name has none
;; that the editor already recognizes.
(define (write-file-buffer-stem name)
  (let ((n (string-length name)))
    (let ((stem (if (and (> n 1)
                         (string-prefix? "*" name)
                         (string-suffix? "*" name))
                    (substring name 1 (- n 1))
                    name)))
      (if (equal? (string-trim stem) "") "untitled" stem))))

(define (write-file-mode-extension mode)
  (let loop ((entries *auto-mode-alist*))
    (cond ((or (not mode) (null? entries)) "")
          ((equal? mode (cadr (car entries))) (car (car entries)))
          (else (loop (cdr entries))))))

(define (write-file-default-name buf)
  (let* ((stem (write-file-buffer-stem buf))
         (mode (buffer-local-value 'mode-name buf))
         (ext (if (auto-mode-for stem)
                  ""
                  (write-file-mode-extension mode))))
    (string-append stem ext)))

(define (write-file-default-path buf)
  (let ((path (buffer-path buf)))
    (if (and (string? path) (not (equal? path "")))
        path
        (string-append (default-directory) (write-file-default-name buf)))))

;;; --- delete-file ---------------------------------------------------------------
;;; Emacs delete-file, as a command. The prompt starts on this buffer's
;;; file, and a yes-or-no question stands between RET and the disk. The
;;; file goes to the trash (Emacs delete-by-moving-to-trash); a prefix
;;; argument deletes it for good. A buffer that visits the file stays:
;;; its text is still yours, as in Emacs.

;; what the prompt offers first: this buffer's file, else the directory
(define (delete-file-default buf)
  (or (buffer-path buf) (default-directory)))

;; trash or delete PATH. -> the path acted on, or #f when nothing is there
(define (delete-file-path! path permanent?)
  (let ((full (expand-path (normalize-file-input path))))
    (cond ((not (or (file-exists? full) (file-directory? full))) #f)
          (permanent? (delete-file! full) full)
          (else (trash-file! full) full))))

(define (delete-file--ask! path permanent?)
  (let ((full (expand-path (normalize-file-input path))))
    (if (not (or (file-exists? full) (file-directory? full)))
        (message (string-append "No such file: " (abbreviate-file-name full)))
        (yes-or-no?
          (string-append (if permanent? "Delete permanently " "Move to trash ")
                         (abbreviate-file-name full) "?")
          (lambda (yes)
            (if (not yes)
                (message "Cancelled")
                (begin
                  (delete-file-path! full permanent?)
                  (message (string-append (if permanent? "Deleted " "Trashed ")
                                          (abbreviate-file-name full))))))))))

(define-command "delete-file"
  "Delete a file, this buffer's by default: to the trash, or for good with a prefix argument"
  (interactive 'P)
  (lambda (arg)
    (read-file-name-initial "Delete file: " (delete-file-default (current-buffer))
      (lambda (input) (delete-file--ask! input (and arg #t))))))

(public! 'delete-file-path!
  "(delete-file-path! PATH PERMANENT?) — move PATH to the trash, or delete it when PERMANENT?; the path, or #f when nothing is there")

(define-command "write-file" "Write the buffer to a file; the buffer becomes that file's buffer"
  (lambda ()
    (let ((old (current-buffer)))
      ;; the answer names a NEW file: RET writes the typed text, and a
      ;; fuzzy match on a file already there does not take the write.
      ;; C-n and TAB still pick a candidate on purpose.
      (read-file-name-initial (string-append "Write " old " to file: ")
        (write-file-default-path old)
        (lambda (p) (write-buffer-to-file! old p))
        (list (list 'preselect 'prompt))))))

;; Save a buffer that is not the current one. save-buffer acts on the
;; current buffer, and it must: the remote, chat and no-file branches all
;; read it. So the save borrows the window and gives it back. A caller
;; that saves a whole set — save-some-buffers, project-kill-all — needs
;; exactly this and nothing more.
(define (save-buffer-named! b)
  (let ((here (current-buffer)))
    (switch-to-buffer-here! b)
    (run-command "save-buffer")
    (when (buffer-exists? here) (switch-to-buffer-here! here))))

;; Filename completion — pure Scheme over list-dir/string primitives.
;; A completion fn maps input -> (list new-input candidates).
;; Emacs' double-slash rule: "~/foo//etc" means "/etc" — typing an absolute
;; path over the default-directory prefill just works.
(define (normalize-file-input input)
  (let ((i (string-rindex input "//")))
    (if i
        (substring input (+ i 1) (string-length input))
        input)))

;; The host file primitive creates a buffer below the Scheme buffer-create
;; wrapper. Wrap it here so file buffers use the same creation event.
;;
;; UNREAD? binds the buffer to the file without reading it. The file is
;; shown from disk by its own viewer, so the buffer holds no bytes: see
;; file-shown-from-disk? below and browser-file-mode.
(define (find-file path &optional session-only? unread?)
  (let* ((name (expand-path (normalize-file-input path)))
         (new (not (buffer-known? name)))
         (buf (raw-find-file name (not session-only?) (not unread?))))
    (when new
      (buffer-created! buf)
      ;; find-file is the quiet loading boundary used by agent read/edit
      ;; tools: mark context-only before auto-mode runs any mode hooks.
      ;; A real user visit below promotes this canonical buffer.
      (when (boundp (quote buffer-context-only!))
        (buffer-context-only! buf))
      ;; a buffer has a mode from the moment it holds the file, shown
      ;; or not: meta.db, the panes and the lists read it, and the visit
      ;; that shows it later finds the mode already set
      (unless unread?
        (ignore-errors (lambda () (with-current-buffer buf (lambda () (auto-mode name)))))))
    buf))

(define (path-split input)
  (let ((idx (string-rindex input "/")))
    (if idx
        (list (substring input 0 (+ idx 1))
              (substring input (+ idx 1) (string-length input)))
        (list "" input))))

;; A candidate is a bare name and the annotator stats a path, so the
;; listing says which directory it listed. Every file prompt goes through
;; here, and nothing else has to know the annotator needs it.
;; A prompt shows eight rows at a time. Annotating every entry to show
;; eight is the file prompt's worst case: the annotator stats the file and
;; reads auto-mode-alist for each one, so 5000 entries cost 1.8s on the
;; :ui lane and the editor stops between keystrokes. Past this many
;; entries a person does not read the listing, they type to narrow it, so
;; hand over bare names and let the typing do the work. The core takes
;; plain strings wherever it takes (NAME HINT) pairs.
(define *file-annotate-limit* 500)

(define (file-candidates dir names)
  (set! *marginalia-file-dir* dir)
  (if (> (length names) *file-annotate-limit*)
      names
      (annotate 'file names)))

;; (file-complete input selected) -> (list new-input candidates)
;; selected: a candidate the user arrowed onto — inserted into the path,
;; directories auto-descend and list their contents.
(define (file-complete input0 selected)
  (if selected
      ;; insert the arrowed-onto candidate verbatim: directories descend to
      ;; their listing, files complete to themselves — no further chaining
      (let ((parts (path-split (normalize-file-input input0))))
        (let ((ni (string-append (car parts) selected)))
          (if (string-suffix? "/" selected)
              (list ni (file-candidates ni (list-dir ni)))
              (list ni (file-candidates (car parts) (list selected))))))
      (let ((input (normalize-file-input input0)))
        (let ((parts (path-split input)))
          (let ((dir (car parts))
                (base (cadr parts)))
            (let ((entries (list-dir dir)))
              (let ((matches (filter (lambda (e) (string-prefix? base e)) entries)))
                (if (null? matches)
                    (list input (file-candidates dir entries))
                    (let ((ni (string-append dir (common-prefix matches))))
                      (if (and (null? (cdr matches))
                               (string-suffix? "/" (car matches)))
                          ;; unique directory: descend and list (stop there —
                          ;; don't chain-complete into a lone file)
                          (list ni (file-candidates ni (list-dir ni)))
                          (list ni (file-candidates dir matches))))))))))))

;; live listing while typing (vertico-style) — but only re-list when the
;; DIRECTORY part changes; basename narrowing is the core's display filter.
;; Re-listing big directories on every keystroke stats thousands of files.
(define *file-nav-dir* #f)

(define (file-nav-change inp)
  (let ((dir (car (path-split (normalize-file-input inp)))))
    (if (equal? dir *file-nav-dir*)
        #t
        (begin
          (set! *file-nav-dir* dir)
          (minibuffer-set-candidates! (file-candidates dir (list-dir dir)))))))

;; ONE file prompt (dup #17): minibuffer with filename completion. INITIAL
;; chooses its starting directory and text. K receives the confirmed text
;; exactly as typed. OPTS is an alist of extra prompt options, such as
;; (preselect prompt).
;; match-hint: the annotation names the mode the file opens in, so "dired"
;; narrows the listing to the directories and "elixir" to the .ex files.
(define (read-file-name-initial prompt initial k &optional opts)
  (let* ((dd (default-directory))
         (seed (if (and (string? initial) (not (equal? initial ""))) initial dd))
         (seed-dir (car (path-split (normalize-file-input seed))))
         (dir (if (equal? seed-dir "") dd seed-dir)))
    (set! *file-nav-dir* dir)
    (let ((cands (file-candidates dir (list-dir dir))))
      (minibuffer-read* prompt cands
        (append
          (list (list 'complete file-complete)
                (list 'change file-nav-change)
                (list 'initial seed)
                ;; the icon leads the annotation, so the mode is the second
                ;; field: both must be in reach for "dired" to find a directory
                (list 'match-hint 2)
                (list 'style #f)
                (list 'confirm k))
          (or opts '()))))))

(define (read-file-name prompt k)
  (read-file-name-initial prompt (default-directory) k))

;; Emacs' abbreviate-file-name: the home directory is "~". A modeline or a
;; prompt says the short form; the buffer keeps the absolute path.
(define (abbreviate-file-name path)
  (let ((home (getenv "HOME")))
    (cond ((not (string? path)) path)
          ((not (and (string? home) (> (string-length home) 1))) path)
          ((equal? path home) "~")
          ((string-prefix? (string-append home "/") path)
           (string-append "~" (substring path (string-length home)
                                         (string-length path))))
          (else path))))

;; Files one call writes and then forgets (a page body, a mail part, a curl
;; config) go to the system temp folder, which the OS clears by itself.
(define (compos-temp-dir)
  (let ((user (getenv "HOME"))
        (home (compos-home)))
    (if (equal? home (string-append (or user "") "/.compos"))
        (let ((tmp (or (getenv "TMPDIR") "/tmp")))
          (string-append (if (string-suffix? "/" tmp)
                             (substring tmp 0 (- (string-length tmp) 1))
                             tmp)
                         "/compos"))
        (string-append home "/tmp"))))

;; NAME in the temp folder, the folder made.
(define (compos-temp-file name)
  (let ((dir (compos-temp-dir)))
    (unless (file-directory? dir) (make-directory! dir))
    (string-append dir "/" name)))

;;; --- visiting a file --------------------------------------------------------
;;; visit is the one door: a path becomes a buffer, joins a group, and a
;;; path under /ssh: goes through tramp.scm. find-file is its prompt.

(define (agent-edit-author? author)
  (and (string? author) (string-prefix? "agent:" author)))

(define (visit-apply-group! buf group existing)
  (when (and buf group)
    (if existing
        (buffer-add-group! buf group)
        (buffer-move-to-group! buf group))))

;;; A file too big to open
;;;
;;; Emacs asks before it visits a large file (large-file-warning-threshold,
;;; 10 MB). Here the read is the small half of the cost. The text becomes a
;;; rope, the rope becomes a checkpoint on disk, the checkpoint restores at
;;; every boot, and the renderer builds segments for every line. A 189 MB
;;; screen recording opened by accident wrote a 361 MB checkpoint, pinned
;;; the Editor for seven seconds on each boot, and through that took the
;;; desktop's own globals down with it.
;;;
;;; So a visit REFUSES, and the reader who means it answers a question. The
;;; refusal is the mechanism, the question is the policy, and a caller that
;;; cannot ask one — an agent, a restore, a preview — gets the refusal.
;;;
;;; layouts.scm makes the variable customizable.

(define large-file-warning-threshold 10485760)

;; #t when PATH opens in a viewer that reads the file from disk itself: a
;; picture, a sound, a video. The buffer is bound to the path and holds no
;; bytes, so the size of the file costs the editor nothing and no cap here
;; applies to it. file-view.scm answers which files those are.
(define (file-shown-from-disk? path)
  (and (string? path)
       (boundp (quote browser-file-path?))
       (browser-file-path? (normalize-file-input path))
       #t))

;; #t when the buffer was bound to its file and never read it. Nothing in
;; it stands for the file: it must not be saved over it, and following the
;; file would read the bytes the viewer exists to avoid.
(define (buffer-unread-file? buf)
  (and (buffer-known? buf)
       (buffer-local-value 'unread-file buf)
       #t))

;; #t when opening PATH would cost more than a file should. A path with a
;; buffer already answers #f: the work is paid. A directory and a remote
;; path answer #f, because file-size reads local files only. A file shown
;; from disk answers #f whatever its size: it is never read.
(define (file-too-big? path)
  (and (> large-file-warning-threshold 0)
       (string? path)
       (not (file-shown-from-disk? path))
       (let ((p (normalize-file-input path)))
         (and (not (buffer-known? p))
              (not (remote-path? p))
              (not (file-directory? p))
              (> (file-size p) large-file-warning-threshold)))))

;; Say the size, and say the way in. The reader reaches the file through
;; the question, so the message names the command that asks it.
(define (file-too-big-message path)
  (let ((p (normalize-file-input path)))
    (string-append (cadr (path-split p)) " is " (cadr (file-stat p))
                   ", over large-file-warning-threshold. "
                   "M-x find-file asks before it opens it.")))

;; The way in. The buffer is not persistent: it holds the file for this
;; session, writes no checkpoint, and is not there at the next boot. That
;; is the whole point — one yes must not cost every later boot.
(define (visit-anyway path0 &optional group)
  (let* ((path (normalize-file-input path0))
         (existing (buffer-known? path))
         ;; session-only: no checkpoint, and no work at the next boot
         (file-buffer (find-file path #t)))
    (visit-apply-group! file-buffer group existing)
    (switch-to-buffer! file-buffer)
    (auto-mode path)
    (run-hooks 'find-file-hook)
    (message (string-append (cadr (path-split path))
                            " is open for this session only; it is not saved across a restart."))
    (current-buffer)))

(define (visit path0 &optional group)
  (let* ((path (normalize-file-input path0))
         ;; A directory answers to one buffer name whatever the prompt
         ;; spelled: file completion offers "/dir/" and Dired names the
         ;; buffer "/dir". Reading existence from the raw path calls a
         ;; live buffer new, and a new buffer takes the other path into
         ;; its group (visit-apply-group!).
         (existing (or (buffer-known? path)
                       (and (boundp (quote dired-normalize-dir))
                            (file-directory? path)
                            (buffer-known? (dired-normalize-dir path)))))
         (buf
           (cond
             ((remote-path? path) (remote-visit path))
             ((file-directory? path) (dired-open path))
             ((file-too-big? path) (message (file-too-big-message path)) #f)
             ;; An agent on the frame's real windows loads the file and
             ;; shows nothing. It shows the buffer in the other window.
             ((and (not (buffer-context?))
                   (agent-edit-author? (current-edit-author)))
              (visit-quietly path group))
             (else
               (let ((file-buffer (find-file path #f (file-shown-from-disk? path))))
                 ;; An explicit destination is joined before display, and a
                 ;; buffer holds one group, so a live buffer moves there. The
                 ;; derived current group never sees a half-placed buffer.
                 (visit-apply-group! file-buffer group existing)
                 (switch-to-buffer! file-buffer)
                 (auto-mode path)
                 (run-hooks 'find-file-hook)
                 (current-buffer))))))
    ;; A user visit reveals the canonical buffer with all unsaved state.
    ;; Agent visits keep context-only buffers out of user-facing lists.
    (when (and buf
               (boundp (quote buffer-promote!))
               (not (agent-edit-author? (current-edit-author))))
      (buffer-promote! buf))
    ;; A named destination overrides the inherited frame group for new work.
    ;; A buffer belongs to one group, so existing work moves to the
    ;; destination (ruling 2026-10-16).
    (visit-apply-group! buf group existing)
    buf))

;; The same open, without a window: the buffer is made, joins the
;; group, and takes its mode with the buffer current but not shown. A
;; preview opens this way, so the selected window never shows the file on
;; its way to the look (find-file-noselect).
(define (visit-quietly path0 &optional group)
  (let* ((path (normalize-file-input path0))
         (existing (buffer-known? path)))
    (if (or (remote-path? path) (file-directory? path))
        (visit path group)
      (if (file-too-big? path)
          (begin (message (file-too-big-message path)) #f)
        (let ((file-buffer (find-file path #f (file-shown-from-disk? path))))
          (visit-apply-group! file-buffer group existing)
          ;; a file an agent opens is context: no listing, no pane, no window
          (unless existing (buffer-set-local! file-buffer 'context-only #t))
          (with-current-buffer file-buffer
            (lambda ()
              (auto-mode path)
              (run-hooks 'find-file-hook)))
          file-buffer)))))

;; Compatibility name for packages and user config.
(define (visit-in-group path group) (visit path group))

;; A package supplies the prefix reader through the keyed hook
;; (find-file-group-reader KEY). Its callback receives the chosen group.
;; Without one the frame's group is the answer. This keeps the prefix
;; mechanism separate from file completion.
(define (find-file-group-reader receive)
  (let ((fs (hook-functions 'find-file-group-reader)))
    (if (pair? fs) ((car fs) receive) (receive (frame-group)))))

(define (find-file-read &optional group)
  (read-file-name "Find file: "
    (lambda (path)
      (let* ((normalized (normalize-file-input path))
             (existing (buffer-known? normalized)))
        (if (file-too-big? normalized)
            ;; the reader is here, so the reader can answer
            (y-or-n?
              (string-append (cadr (path-split normalized)) " is "
                             (cadr (file-stat normalized))
                             ". Open it for this session only?")
              (lambda (yes)
                (when yes (visit-anyway normalized (if existing #f group)))))
            (visit normalized (if existing #f group)))))))

(define-command "find-file" "Visit a file, prompting with filename completion"
  (lambda ()
    (if (current-prefix-arg)
        (find-file-group-reader find-file-read)
        (find-file-read (frame-group)))))
(catalog-meta! 'command "find-file" 'domain 'buffers 'effects '(write display))

;; the project a buffer belongs to, as a short name for the prompt.
;; project.scm supplies the real answers through the keyed hooks
;; (buffer-project-label KEY) and (buffer-project-root KEY); without the
;; package every buffer is projectless. A workspace package adds one
;; concise identity column to C-x b through (buffer-workspace-label KEY).
(define (buffer-project-label b)
  (or (run-hook-with-args-until-success 'buffer-project-label b) ""))

(define (buffer-workspace-label b)
  (or (run-hook-with-args-until-success 'buffer-workspace-label b) ""))

;; ...and as the ROOT, for context switching (a project is also a group)
(define (buffer-project-root b)
  (or (run-hook-with-args-until-success 'buffer-project-root b) ""))

;; what a buffer name means in a prompt: its mode, its group, its
;; project, then the file it is visiting. The group and project columns
;; show which buffers belong together, and the prompt matches on them
;; (match-hint), so a group or project name finds every member.
(marginalia! 'buffer
  (lambda (b)
    (let ((mode (or (buffer-local-value 'mode-name b) "Fundamental"))
          (path (buffer-path b)))
      (list (buffer-icon b)
            mode
            (annotate-once (list 'group (buffer-color-group b))
                           (lambda () (buffer-group-summary b)))
            (buffer-project-label b)
            (buffer-workspace-label b)
            ;; a chat has no file: its last column is the group's
            ;; metadata, so the group says what it is for
            (or path
                (and (chat-buffer? b)
                     (let ((g (buffer-group b)))
                       (and g (annotate-once (list 'meta g) (lambda () (group-meta g))))))
                "")))))

;; meta.db holds a row for every buffer, which core keeps (MetaDb). Scheme
;; adds what only it knows: a buffer's icon, project and workspace, written
;; when core reports the buffer changed, and each group's label, face and
;; note. A buffer prompt then reads its annotations in one query, not by
;; working out every column of every buffer each time it opens.
(define (buffer-meta-label! names)
  (let ((known (filter buffer-known? names)))
    (unless (null? known)
      (meta-db-labels!
        (map (lambda (b)
               (list b (buffer-icon b) (buffer-project-label b) (buffer-workspace-label b)))
             known)))))

(buffer-meta-handler! (lambda (batch) (buffer-meta-label! (map car batch))))

(define (meta-db-groups-sync!)
  (meta-db-groups!
    (map (lambda (r)
           (let ((id (group-record-id r))
                 (note (group-record-meta r)))
             (list id (group-short-name id) (group-color-face id)
                   (if (string? note) note #f))))
         *group-records*)))

;; the buffer annotator's rows, from meta.db; a buffer with no labels yet
;; gets them now, once
(define (buffer-annotations-db names)
  (meta-db-rows (lambda () (meta-db-annotations names))))

;; the columns of a meta.db row (meta-db-annotations), as `marginalia!
;; 'buffer` writes them; PINNED is the group the frame pins
(define (meta-db-columns r pinned)
  (apply (lambda (name icon mode gid label face note project workspace path)
           (list icon
                 (or mode "Fundamental")
                 (cond ((not (and (string? gid) (string? label))) "ungrouped")
                       ((and (equal? gid pinned) (not (equal? label "")))
                        (string-append label " " *group-pin-icon*))
                       (else label))
                 (or project "")
                 (or workspace "")
                 (cond ((string? path) path)
                       ((and (derived-mode? mode "chat-mode") (string? gid) (string? note)) note)
                       (else ""))))
         r))

;; a buffer in a group wears the group's colour; a group gone, none
(define (meta-db-face r)
  (and (string? (list-ref r 3)) (string? (list-ref r 4)) (or (list-ref r 5) "accent")))

;; a row with no labels yet: no icon, or no row at all
(define (meta-db-bare? r) (not (and (pair? (cdr r)) (cadr r))))

;; ASK answers meta.db rows; a buffer with no labels yet gets them now,
;; once, and ASK runs again. Each hint is padded to the widest of each
;; column over the whole set.
(define (meta-db-rows ask)
  (meta-db-groups-sync!)
  (let* ((rows (ask))
         (bare (map car (filter meta-db-bare? rows)))
         (rows (if (null? bare) rows (begin (buffer-meta-label! bare) (ask))))
         (pinned (or (group-pinned-in (selected-frame)) #f))
         (labelled (filter (lambda (r) (not (meta-db-bare? r))) rows))
         (hints (string-columns (map (lambda (r) (meta-db-columns r pinned)) labelled) "  ")))
    (let loop ((rs rows) (ls labelled) (hs hints) (out '()))
      (cond ((null? rs) (reverse out))
            ((and (pair? ls) (eq? (car rs) (car ls)))
             (let ((face (meta-db-face (car rs))))
               (loop (cdr rs) (cdr ls) (cdr hs)
                     (cons (if face
                               (list (caar rs) (car hs) "candidate" '() face)
                               (list (caar rs) (car hs)))
                           out))))
            (else (loop (cdr rs) ls hs (cons (list (caar rs) "") out)))))))

;; ONE candidate shape for every buffer prompt (dup #6): the name, the
;; marginalia annotator supplies the rest, MRU-ordered — the recency
;; stream, whatever context each buffer lives in. Containers (groups)
;; ride ABOVE this stream in the switcher; see switch-to-buffer.
;; Internals (space-prefixed) stay hidden, as ibuffer hides them.
(define (buffer-candidates-all)
  (meta-db-rows
    (lambda () (meta-db-candidates '()))))

;; current excluded: first candidate = the buffer you just left, so
;; C-x b RET toggles between two buffers (Emacs buffer ring)
(define (buffer-candidates)
  (meta-db-rows
    (lambda () (meta-db-candidates (list 'exclude-names (list (current-buffer)))))))

;; the buffer prompt's extension seam (dup #6). The command calls this
;; at prompt open with the base candidates; it returns (pool standing
;; pick). POOL is the full candidate list. STANDING is where you are
;; now, and therefore the one place RET must never mean. PICK sees the
;; choice first and returns #t when it handled it. chrome adds browser
;; tabs through this seam instead of redefining the command.
(define (switch-buffer-source cands)
  (let ((fs (hook-functions 'switch-buffer-source)))
    (if (pair? fs)
        ((car fs) cands)
        (list cands (current-buffer) (lambda (picked) #f)))))

;; RET with nothing typed takes the FIRST candidate, so the top of the
;; pool IS the default — the prompt must advertise exactly that.
;; containers: every group answers as ONE candidate above the recency
;; stream — the container first, its buffers after. The label is
;; [name]; RET on it switches to the group and restores its layout.
(define (group-container-label g) (string-append "[" (group-label g) "]"))

;; a buffer's short name for a chip: the last path segment. A starred
;; name wrapping a path (*writing:/long/path.md*) shortens the same
;; way and keeps its closing star, so the chip still reads as special.
(define (buffer-short-label b)
  (if (string-contains? b "/")
      (car (reverse (string-split b "/")))
      b))

;; a container renders as its own row shape: kind "container", the
;; group's members as chips, the metadata as the annotation
(define (group-container-candidate g)
  (list (group-container-label g)
        (string-append "group  "
          (number->string (length (group-buffers g))) " buffers"
          (let ((m (group-meta g))) (if m (string-append "  ·  " m) "")))
        "container"
        (map buffer-short-label (take (group-buffers-mru g) 4))))

;; C-RET: the picked buffer's CONTEXT comes up — its group, or its
;; project materialized as one. A project is also a group: the first
;; context switch tags the project's open buffers and founds it.
(define (buffer-context-switch! b)
  (let ((focus (lambda ()
                 (let ((w (window-showing b)))
                   (if w (select-window! w) (switch-to-buffer! b)))))
        (bg (buffer-group b)))
    (cond
      (bg (switch-to-group! bg) (focus))
      (else
        (let ((root (buffer-project-root b)))
          (if (equal? root "")
              (begin
                ;; no context to enter — say so instead of a silent
                ;; plain switch that reads as "C-RET did nothing"
                (switch-to-buffer! b)
                (message (string-append b " has no group and no project — plain switch")))
              (begin
                (for-each (lambda (x)
                            (when (and (not (buffer-group x))
                                       (equal? (buffer-project-root x) root))
                              (buffer-set-local! x 'group root)))
                          (buffer-find '(ungrouped #t awake #t)))
                (switch-to-group! root)
                (focus))))))))

;; ONE history: buffers and groups woven by recency. A group switch
;; was itself an entry (mru-note-group!), so its card sits exactly
;; where history puts it — above the members its restore bumped. The
;; group's card and its buffers all match the group's name, so one
;; search shows the context and its contents together.
(define (switch-history-pool my-group)
  (let* ((bufs (filter (lambda (b)
                              (and (not (string-prefix? " " b))
                                   (not (buffer-context-only? b))))
                            (buffer-list-mru)))
         (annotated (annotate 'buffer bufs)))
    (let loop ((rows (mru-list)) (out '()))
      (if (null? rows)
          ;; buffers never woven (unvisited, or visited but filtered)
          ;; trail behind in their annotated order
          (let ((woven (reverse out)))
            (append woven
                    (filter (lambda (c) (not (member c woven))) annotated)))
          (let* ((r (car rows))
                 (kind (car r))
                 (name (car (cdr r))))
            (cond
              ((and (equal? kind "group")
                    (not (equal? name my-group))
                    (pair? (group-buffers name)))
               (loop (cdr rows) (cons (group-container-candidate name) out)))
              ((equal? kind "buffer")
               (let ((c (assoc name annotated)))
                 (loop (cdr rows) (if c (cons c out) out))))
              (else (loop (cdr rows) out))))))))

;; Packages can repair windows after the core releases a killed buffer.
;; The callback returns a thunk because its policy must inspect the old buffer
;; before the core removes it, then repair the surviving windows afterwards.
;; buffer-kill-raw! is the primitive; Compos.Core.SchemeRawNames registers it.
;; the repair a kill runs after the buffer is gone: the keyed hook
;; (buffer-kill-repair KEY) answers with a thunk, none means nothing to do
(define (buffer-kill-repair name)
  (or (run-hook-with-args-until-success 'buffer-kill-repair name) (lambda () #f)))

;; An editor always has somewhere live to land. A kill of the last live
;; buffer makes *scratch* first, so the windows fall to it; *scratch* that
;; is itself the last stays. A minibuffer is no place to land: a name with
;; a leading space does not count.
(define (scratch--last-kill? name)
  (and (buffer-exists? name)
       (null? (filter (lambda (b) (not (or (equal? b name) (string-prefix? " " b))))
                      (buffer-list)))))

(define (buffer-kill! buf)
  (let ((name (buffer-ref-name buf)))
    (cond ((not name) #f)
          ((and (equal? name "*scratch*") (scratch--last-kill? name)) #t)
          (else
           (when (and (scratch--last-kill? name) (not (buffer-exists? "*scratch*")))
             (raw-buffer-create "*scratch*"))
           (buffer-kill--now! name)))))

(define (buffer-kill--now! name)
  (let* ((repair (buffer-kill-repair name))
         ;; after the model's repair, each window still on NAME goes back to
         ;; its own past (window.scm); the core fills what is left
         (release (and (boundp 'window-records-release!) (window-records-release! name))))
    ;; the buffer's process (a tail, a shell) dies with it, as in Emacs
    (when (process-running? name) (process-kill! name))
    ;; its change handlers go with it, before the name stops resolving: a
    ;; rule on a dead buffer never fires again, and its rooted callback
    ;; kept every frame it captured for the daemon's life
    (when (boundp 'remove-buffer-on-change!) (remove-buffer-on-change! name))
    (buffer-kill-raw! name)
    (keymap--forget-buffer! name)
    (hook--forget-buffer! name)
    (when release (release))
    (when repair (repair))))

(define (kill-buffer-confirm! target done)
  ;; The high-level named-buffer kill: process policy, modified-file
  ;; confirmation, user feedback, and completion all live here.
  (let* ((finish (lambda (killed?)
                   (when done (done killed?))))
         (kill! (lambda ()
                  (if (process-running? target) (process-kill! target))
                  (buffer-kill! target)
                  (message (string-append "Killed " target))
                  (finish #t))))
    (cond
      ((not (buffer-known? target))
       (message (string-append "Buffer already gone: " target))
       (finish #f))
      ((and (buffer-path target) (buffer-modified? target))
       (y-or-n (string-append "Buffer " target " modified; kill anyway?")
               kill!
               (lambda ()
                 (message "Not killed")
                 (finish #f))))
      (else (kill!)))))

(define-command "kill-buffer" "Kill a buffer, defaulting to the current one"
  (lambda ()
    (let* ((cur (current-buffer))
           (head (list (list cur "current"))))
      ;; current buffer is the default: first candidate, RET kills it
      ;; the annotation matches too: a mode, group, project or workspace
      ;; name finds every buffer in it
      (minibuffer-read* (string-append "Kill buffer (default " cur "): ")
        (append head (buffer-candidates))
        (list (list 'confirm
                    (lambda (name)
                      (kill-buffer-confirm! (if (equal? name "") cur name)
                                            (lambda (killed?) #t))))
              (list 'match-hint 5)
              (list 'style #f))))))

(domain! 'processes)
(effects! '(write execute))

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

(marginalia! 'command command-annotation)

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

(define (define-prefix-command name)
  (define-keymap! name)
  name)

;; (bind-prefix! MAP KEYS NAME): in MAP, KEYS leads to the keymap NAME
(define (bind-prefix! map keys name)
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

(define *editing-landing* '())  ; ((frame window buffer) ...) the last landing of each frame

(define (editing-state? buf)
  (if (member "editing-state-map" (buffer-minor-maps buf)) #t #f))

;; The maps the editing state puts in force in the buffer. editing-state-map
;; is the state's marker; editing-caret-map holds the Cmd-arrows; cua.scm
;; adds cua-mode-map, so the Shift selections answer in a buffer you are
;; editing and a buffer you have just landed on keeps the plain meaning of
;; those chords. The ladder reads a minor map's own bindings and not its
;; parents, so a map that must answer here is on this list and not a parent
;; of another.
(define *editing-state-maps* '("editing-state-map" "editing-caret-map"))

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
(define *editing-state-maps-off* '())   ; ((MODE (MAP ...)) ...)

(define (editing-state-maps-off! mode names)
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
(define *mode-focus-keys* '())   ; ((MODE KEY) ...)

(define (mode-focus-key! mode key)
  (set! *mode-focus-keys* (alist-put *mode-focus-keys* mode key))
  (unless (member key '("ESC" "C-g"))
    (define-key (mode-keymap mode) key "keyboard-quit")))

(define (focus-key buf)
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

(define (editing-state-on! buf)
  (let ((was (editing-state? buf)))
    (unless was
      (buffer-minor-maps! buf (append (editing--maps-for buf) (buffer-minor-maps buf))))
    (unless (equal? (buffer-local-value 'editing-state buf) #t)
      (buffer-set-local! buf 'editing-state #t)
      (desktop-skip! buf 'editing-state))
    (unless was (editing--state-changed! buf))))

(define (editing-state-off! buf)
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
(define (editing-quit!) (set! *editing-quit* #t))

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
(define *editing-neutral-commands* '())

(define (editing-neutral-commands! names)
  (for-each (lambda (n)
              (unless (member n *editing-neutral-commands*)
                (set! *editing-neutral-commands* (cons n *editing-neutral-commands*))))
            names))

(define (editing-neutral-command? cmd)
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

(define (add-paste-hook! mode name fn)
  (let* ((mode-name (paste-mode-name mode))
         (replaced (paste-hook-replace *paste-hooks* mode-name name fn)))
    (set! *paste-hooks*
      (if replaced replaced (cons (list mode-name name fn) *paste-hooks*))))
  name)

(define (remove-paste-hook! mode name)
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

;;; --- buffer links ----------------------------------------------------------
;;; A link is one string that points at a buffer, and two readers follow it.
;;; A person opens BASE/b/NAME and this editor shows the buffer at the line.
;;; A terminal or an agent reads BASE/raw/NAME and gets the text. The name is
;;; one percent-encoded segment, so a file buffer keeps the slashes in its
;;; path. The line rides in the query string, because a fragment never
;;; reaches this daemon.

(domain! 'buffers)
(effects! '(read))

(define (buffer-link-base)
  (let ((url (editor-url))
        (host (system-name)))
    (if (and (string? host) (> (string-length host) 0))
        (string-replace url "://localhost" (string-append "://" host))
        url)))

(define (buffer-link &optional buf line)
  (let ((name (or buf (current-buffer)))
        (n (or line (if buf #f (line-number-at-pos (point))))))
    (string-append (buffer-link-base) "/b/" (url-encode name)
                   (if n (string-append "?line=" (number->string n)) ""))))

(define (compos-link &optional buf line)
  (let ((name (or buf (current-buffer)))
        (n (or line (if buf #f (line-number-at-pos (point))))))
    (string-append "compos://open?path=" (url-encode name)
                   "&socket=" (url-encode (compos-socket-path))
                   (if n (string-append "&line=" (number->string n)) ""))))

(effects! '(write))

(define-command "copy-buffer-link"
  "Copy a link with this machine's host, port, buffer, and line to the clipboard"
  (lambda ()
    (let ((link (buffer-link)))
      ;; the kill ring too: a client with no clipboard permission still
      ;; pastes it with C-y
      (kill-push! link)
      (clipboard-put! link)
      (message link))))

;; What a link means when a browser opens it. An open buffer wins, because
;; the link names a buffer. A name that is also a file path opens that file
;; — a link outlives the buffer it came from.
(define (open-buffer-link! name line)
  (cond ((buffer-known? name) (switch-to-buffer! name))
        ((file-exists? name) (visit name))
        (else (message (string-append "Dead link: no buffer " name))))
  (when (and line (buffer-exists? name))
    (goto-char! (line-start-position line))
    (recenter!)))

(domain! 'unknown)
(effects! '(unknown))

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

;;; --- the public API ----------------------------------------------------------
;;; The supported, documented surface — what apropos shows the LLM (and
;;; anyone) by default. One line each; keep it curated, not exhaustive.
;;; Each section opens with (category! 'name): the category is how an agent
;;; asks for the shape of an area instead of guessing at a search.

(category! 'buffers)
;; The scope declares what each name costs. It was a guess in a generated
;; artifact before, and a guess must not reach the permission policy.
(domain! 'buffers)
(effects! '(read))
(public! 'buffer-list "All buffer names")
(public! 'buffer-list-mru "Buffer names, most recently used first")
(public! 'buffer-exists? "(buffer-exists? NAME) -> bool")
(public! 'buffer-ref "(buffer-ref BUF) — immutable handle for buffer-local reads and writes across renames, or #f if unknown")
(public! 'buffer-ref-name "(buffer-ref-name BUF) — the current name of BUF, a buffer ref or a name; #f for a ref no buffer has")
(unless (boundp 'buffer-id)
  (define (buffer-id buf)
    (let ((rows (and (string? buf)
                     (cadr (buffer-rows (list 'names (list buf) 'hidden #t 'context-only #t 'fields '(id)))))))
      (and (pair? rows) (cadr (car rows))))))
(public! 'buffer-id "(buffer-id BUF) — the immutable persisted id of BUF, live or dormant, or #f if unknown")
(public! 'buffer-ids->names "(buffer-ids->names IDS) — the name of each buffer id, live or dormant, in order; #f for an unknown id. A rename keeps the id")
(public! 'buffer-known? "(buffer-known? NAME) -> bool: live OR dormant. A list shows dormant buffers, so a verb asks this one")
(catalog-meta! 'function "buffer-known?" 'domain 'buffers 'effects '(read))
(effects! '(write))
(public! 'buffer-sleep! "(buffer-sleep! NAME) — checkpoint NAME and stop its process; the buffer stays known. #f when NAME is on screen, busy, or pinned")
(catalog-meta! 'function "buffer-sleep!" 'domain 'buffers 'effects '(write))
(public! 'buffer-last-seen "(buffer-last-seen NAME) — unix seconds when NAME was last shown in the active window, or #f; reads without waking a dormant buffer")
(catalog-meta! 'function "buffer-last-seen" 'domain 'buffers 'effects '(read))
(public! 'buffer-note-seen! "(buffer-note-seen! NAME) — stamp NAME as seen now, at most one write a minute")
(catalog-meta! 'function "buffer-note-seen!" 'domain 'buffers 'effects '(write))
(public! 'buffer-watch-change! "(buffer-watch-change! BUF KEY CB) — watch BUF's changes under KEY; a second call with KEY keeps the first watch; return its id")
(catalog-meta! 'function "buffer-watch-change!" 'domain 'buffers 'effects '(write))
(public! 'modeline-cache "(modeline-cache BUF) — BUF's derived modeline state as one plist: name, name-segments, file, project, facts, group, group-color, expanded, dash-blocks, dash-fp")
(public! 'modeline-cache-get "(modeline-cache-get BUF KEY) — one value of BUF's modeline cache; #f when absent")
(public! 'modeline-cache-with "(modeline-cache-with BUF KVS) — BUF's modeline cache with the KEY VALUE pairs of KVS put in; writes nothing")
(public! 'unless-buffer-gone "(unless-buffer-gone BUF THUNK) — THUNK's value; #f when it raises because BUF was killed meanwhile. For derived state written to a buffer another lane may kill")
(catalog-meta! 'function "unless-buffer-gone" 'domain 'buffers 'effects '(write))
(public! 'modeline-cache-set! "(modeline-cache-set! BUF KEY VALUE ...) — put KEY VALUE pairs into BUF's modeline cache; no write when nothing changed")
(catalog-meta! 'function "modeline-cache" 'domain 'buffers 'effects '(read))
(domain! 'buffers)
(effects! '(read))
(public! 'buffer-rows "(buffer-rows [SPEC]) — (TOTAL ROWS): the rows of a buffer listing, live and dormant, from one SQL query on meta.db; SPEC is a plist (names, modes, groups, match, sort, limit, fields, ...)")
(catalog-meta! 'function "modeline-cache-get" 'domain 'buffers 'effects '(read))
(catalog-meta! 'function "modeline-cache-with" 'domain 'buffers 'effects '(read))
(catalog-meta! 'function "modeline-cache-set!" 'domain 'buffers 'effects '(write))
(public! 'buffer-unwatch-change! "(buffer-unwatch-change! BUF KEY) — stop the change watch KEY on BUF")
(public! 'buffer-find "(buffer-find [SPEC]) — the buffers SPEC selects, awake and asleep, from meta.db; SPEC is buffer-rows' plist (names, chat-ids, modes, groups, match, sort, ...), and 'awake #t keeps only the awake ones")
(catalog-meta! 'function "buffer-find" 'effects '(read))
(public! 'buffer-read-many "(buffer-read-many NAMES FIELDS LOCAL-KEYS) — one metadata snapshot per buffer; rows are (NAME FIELD-VALUES... LOCAL-VALUES...). Missing values are #f. Dormant buffers stay asleep. Fields: path, size, modified, read_only, point, mark, id.")
(catalog-meta! 'function "buffer-read-many" 'domain 'buffers 'effects '(read))
(public! 'chat-list "(chat-list [SPEC]) — the chats SPEC selects, awake and asleep: buffer-find in chat-mode; (chat-list '(chat-ids (ID))) finds a chat by its id")
(catalog-meta! 'function "chat-list" 'effects '(read))
(catalog-meta! 'function "buffer-unwatch-change!" 'domain 'buffers 'effects '(write))
(effects! '(read))
(public! 'buffer-text "(buffer-text NAME) -> the buffer's full text")
(public! 'buffer-size "(buffer-size NAME) -> size in bytes")
(effects! '(write))
(public! 'buffer-create "(buffer-create NAME) — create if missing")
(effects! '(destroy))
(public! 'buffer-kill! "(buffer-kill! NAME) — kill a buffer; repoint its windows first")
(public! 'kill-buffer-confirm! "(kill-buffer-confirm! NAME DONE) — confirm before discarding modified file text, then call DONE with #t when killed")
(catalog-meta! 'function "kill-buffer-confirm!" 'domain 'buffers 'effects '(destroy))
(effects! '(write))
(public! 'buffer-append! "(buffer-append! NAME TEXT) — append; the usual way to add text")
(public! 'buffer-insert! "(buffer-insert! NAME BYTE-POS TEXT)")
(public! 'buffer-delete-range! "(buffer-delete-range! NAME BYTE-POS BYTE-LEN)")
(effects! '(read))
(public! 'buffer-authors "(buffer-authors NAME) -> (START END AUTHOR) spans: who wrote each byte range")
(public! 'buffer-author-lines "(buffer-author-lines NAME) -> (LINE AUTHOR BYTES) rows: who wrote each line, and how much of it")
(public! 'buffer-edit-log "(buffer-edit-log NAME) -> (VERSION AUTHOR POS INS DEL) records, newest first")
(public! 'buffer-saved-version "(buffer-saved-version NAME) -> the version at the last save; buffer-edit-log records after it are unsaved")
(public! 'buffer-provenance-status "(buffer-provenance-status NAME) -> the durable recording state and accepted head")
(public! 'buffer-history "(buffer-history NAME) -> every change to the buffer, oldest first, with its actor")
(effects! '(write))
(public! 'buffer-provenance-start! "(buffer-provenance-start! NAME [ACTOR REASON POLICY]) -> start or resume recording")
(public! 'buffer-provenance-stop! "(buffer-provenance-stop! NAME [ACTOR REASON POLICY]) -> stop without deleting history")
(public! 'buffer-provenance-checkpoint! "(buffer-provenance-checkpoint! NAME) -> close the current changeset")
(public! 'with-edit-author "(with-edit-author AUTHOR THUNK) — attribute THUNK's buffer edits to AUTHOR")
(public! 'current-edit-author "(current-edit-author) — the caller process's edit author string, or #f")
(catalog-meta! 'function "current-edit-author" 'domain 'buffers 'effects '(read))
(public! 'current-principal "(current-principal) — who this call acts for: \"user\", \"agent:SLUG\", \"system:SOURCE\" or \"nobody\"; host-held, no Scheme call sets it")
(catalog-meta! 'function "current-principal" 'domain 'system 'effects '(read))
(public! 'principal-unowned "(principal-unowned) — calls that reached a lane with no principal, as ((LANE LABEL COUNT) ...)")
(catalog-meta! 'function "principal-unowned" 'domain 'diagnostics 'effects '(read))
(public! 'room-names "(room-names [SLUG]) — the names agent SLUG's own code has bound in its room; the calling agent's by default")
(catalog-meta! 'function "room-names" 'domain 'system 'effects '(read))
(public! 'room-guard "(room-guard VALUE WHAT) — VALUE, or an error naming WHAT when VALUE is a function from an agent's room")
(catalog-meta! 'function "room-guard" 'domain 'system 'effects '(read))
(effects! '(read))
(public! 'buffer-path "(buffer-path NAME) -> file path or #f")
(public! 'buffer-modified? "(buffer-modified? NAME) -> unsaved changes?")
(public! 'buffer-local "(buffer-local BUF KEY) -> BUF's own value or #f; the old order of buffer-local-value, which new code uses")
(public! 'buffer-locals "(buffer-locals BUF) -> ((KEY VALUE) ...) for every buffer-local, sorted by name")
(effects! '(write))
(public! 'buffer-set-local! "(buffer-set-local! NAME KEY VALUE) — locals persist with the desktop")
(effects! '(read))
(public! 'current-buffer "Name of the buffer point is in")
(effects! '(read external))
(public! 'find-file "(find-file PATH [PERSISTENT?] [READ?]) -- open PATH in a buffer and return its name; PERSISTENT? #f opens it for this session only, READ? #f binds the buffer to the path without reading it")
(effects! '(write display))
(public! 'switch-to-buffer! "(switch-to-buffer! NAME) — show in the active window; a buffer of another group switches the frame to that group first; an ungrouped buffer takes the window and the frame leaves its group")
(public! 'switch-to-buffer-here! "(switch-to-buffer-here! NAME) — show in the active window whatever the group: the mechanism a layout, a swap, or a restore uses")
(public! 'visit "(visit PATH [GROUP]) — open a file; GROUP joins it to that context; /ssh:HOST:/PATH opens over ssh")
(public! 'find-file-read "(find-file-read [GROUP]) — prompt for a file and join it to GROUP; no GROUP keeps it ungrouped")
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'buffers 'effects '(write display)))
  '("switch-to-buffer!" "visit" "find-file-read"))
(domain! 'unknown)
(effects! '(read))
(public! 'buffer-link "(buffer-link [NAME] [LINE]) -> a URL that opens the buffer here; no NAME means this buffer at point")
(public! 'compos-link "(compos-link [NAME] [LINE]) -> an compos:// URL for the buffer and line; no NAME means this buffer at point")
(effects! '(write))
(public! 'open-buffer-link! "(open-buffer-link! NAME LINE) — show the buffer a link names; LINE may be #f")
(catalog-meta! 'function "open-buffer-link!" 'domain 'buffers 'effects '(write display))
(domain! 'files)
(effects! '(write))
(public! 'buffer-save! "(buffer-save! [PATH]) — save the current buffer to its path; with PATH, save there and adopt PATH")
(effects! '(read))
(public! 'write-rules "(write-rules) — the rules that decide which writes happen, as (NAME REASON CONFIRMABLE? PRED) records")
(effects! '(write))
(public! 'defwrite-rule! "(defwrite-rule! 'NAME REASON CONFIRMABLE? PRED) — add or replace a write rule; PRED reads (PATH SOURCE) and answers #t to refuse")
(effects! '(read))
(public! 'write-refusal "(write-refusal PATH SOURCE PERMITTED?) — #f when the write is allowed, else the reason it is not")
(effects! '(write))
(public! 'allow-one-write! "(allow-one-write! PATH) — let the next write to PATH set the confirmable rules aside; a person's answer buys this, and it is spent once")
(domain! 'files)
(effects! '(read))
(public! '*scheme-write-roots* "extra directories where a buffer may start a new .scm file")
(catalog-meta! 'function "*scheme-write-roots*" 'domain 'files 'effects '(read))
(public! 'save-buffer-named! "(save-buffer-named! NAME) — save another buffer; the window goes back where it was")
(catalog-meta! 'function "save-buffer-named!" 'domain 'files 'effects '(write))
(catalog-meta! 'command "write-file" 'domain 'files 'effects '(write))

(domain! 'editing)
(effects! '(read))

;; Search policy. The buffer stores text; what counts as a match is decided
;; here. FOLD #t makes case not count: the query becomes an escaped regexp
;; that knows Unicode. Backward answers the last match that starts before
;; FROM, with the matches counted left to right without overlap, the way a
;; forward scan meets them.
;;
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

(define (buffer-search q from &optional fold)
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

(define (buffer-search-backward q from &optional fold)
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

(domain! 'unknown)
(effects! '(unknown))

(category! 'editing)
(public! 'point "Point as a byte offset")
(public! 'buffer-point "(buffer-point NAME) — a named buffer's point as a byte offset")
(public! 'buffer-line-at-point
         "(buffer-line-at-point NAME) — (LINE TEXT) at the named buffer's point")
(catalog-meta! 'function "buffer-line-at-point" 'domain 'editing 'effects '(read))
(public! 'json-parse "(json-parse STR) — JSON to Scheme: objects become plists with symbol keys, null becomes #f; #f on bad input")
(public! 'json-encode "(json-encode V [PRETTY]) — Scheme value to a JSON string: a plist becomes an object; a truthy PRETTY indents")
(public! 'register-context-provider! "(register-context-provider! MODE FN) — FN buf -> description of what the user is looking at, or #f; chat/agent sends prepend it")
(public! 'editor-context "(editor-context EXCLUDE-BUF [SKIP]) — one line per visible buffer: name, mode, line at point and what its provider adds, the last focused first; \"\" if none")
(public! 'goto-char! "(goto-char! BYTE-POS)")
(public! 'set-mb-redirect! "(set-mb-redirect! BOOL) — #f makes current-buffer ignore an active minibuffer, so a preview hook can act on the invoking buffer; restore to #t after")
(public! 'mb-tab-recall "(mb-tab-recall KEY LABELS DEFAULT) — index in LABELS of the tab last remembered under KEY, else DEFAULT")
(catalog-meta! 'function "mb-tab-recall" 'domain 'interaction 'effects '(read))
(public! 'line-start-position "(line-start-position LINE) — 1-based line's start byte offset, O(log n)")
(public! 'insert! "(insert! TEXT) at point")
(public! 'delete-char! "(delete-char! N) — negative deletes backward")
(public! 'delete-range! "(delete-range! POS LEN) — delete LEN bytes at byte POS as the user; errors if read-only")
(public! 'kill-line! "(kill-line!) — delete from point to the line end, or the newline; return the text.")
(public! 'region-text "Text between mark and point (\"\" when no mark)")
(public! 'set-mark! "(set-mark! BYTE-POS or #f)")
(public! 'buffer-substring "(buffer-substring START END) of the current buffer")
(public! 'line-text "Text of the current line")
(public! 'symbol-at-point "(symbol-at-point) — the name around point, or #f")
(public! 'symbol-at-point-in "(symbol-at-point-in CHARS) — the name around point over the alphabet CHARS, or #f")
(public! 'end-of-buffer! "Move point to the end")
(public! 'beginning-of-buffer! "Move point to the start")
(public! 'buffer-search "(buffer-search Q FROM [FOLD]) — search forward from byte FROM; return (START END) or #f. FOLD true ignores case.")
(public! 'buffer-search-backward "(buffer-search-backward Q FROM [FOLD]) — search backward from byte FROM; return (START END) or #f. FOLD true ignores case.")
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'editing 'effects '(write display)))
  '("goto-char!" "set-mb-redirect!" "insert!" "delete-char!" "delete-range!" "kill-line!" "set-mark!"
    "end-of-buffer!" "beginning-of-buffer!"))
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'editing 'effects '(read)))
  '("point" "buffer-point" "editor-context" "line-start-position" "region-text"
    "buffer-substring" "line-text" "symbol-at-point" "symbol-at-point-in"
    "buffer-search" "buffer-search-backward"))
(catalog-meta! 'function "json-parse" 'domain 'data 'effects '(pure))
(catalog-meta! 'function "json-encode" 'domain 'data 'effects '(pure))
(effects! '(pure))
(public! 'html-escape "(html-escape S) — S with & < > \" and ' as HTML entities" 'data)
(catalog-meta! 'function "html-escape" 'domain 'data 'effects '(pure))
(public! 'highlight-html "(highlight-html LANG TEXT) — TEXT as escaped HTML with LANG's f-ts-* spans" 'syntax)
(catalog-meta! 'function "highlight-html" 'domain 'syntax 'effects '(pure))
(effects! '(unknown))
(public! 'llm-catalog-info "(llm-catalog-info) — the loaded model catalog: snapshot-id, captured-at, models, providers, stale-days, path" 'llm)
(catalog-meta! 'function "llm-catalog-info" 'domain 'llm 'effects '(read))
(public! 're-find "(re-find PAT S START [FLAGS]) — return [START END] byte offsets of the first match, or false. FLAGS, such as \"iu\", compile PAT for this call only.")
(catalog-meta! 'function "re-find" 'domain 'data 'effects '(pure))
(public! 're-find* "(re-find* PAT S [FLAGS]) — return [START END] byte offsets for every match of PAT in S. FLAGS as in re-find.")
(catalog-meta! 'function "re-find*" 'domain 'data 'effects '(pure))
(public! 're-match? "(re-match? PAT S) — return true if the regex PAT matches S.")
(catalog-meta! 'function "re-match?" 'domain 'data 'effects '(pure))
(public! 'string-replace "(string-replace S FROM TO) — S with every FROM replaced by TO; a non-string S is \"\".")
(catalog-meta! 'function "string-replace" 'domain 'data 'effects '(pure))
(public! 'regexp-quote "(regexp-quote TEXT) — TEXT with every regexp character escaped.")
(catalog-meta! 'function "regexp-quote" 'domain 'data 'effects '(pure))
(public! 'function-source "(function-source F) -- return the lambda source of F; builtins report as opaque.")
(catalog-meta! 'function "function-source" 'domain 'discovery 'effects '(pure))
(catalog-meta! 'function "register-context-provider!" 'domain 'chat 'effects '(write))

(category! 'windows)
(domain! 'windows)
(effects! '(read))
(public! 'window-list "((id buffer-name) ...) for every window")
(public! 'frame-cols "(frame-cols) — usable text columns across the selected frame")
(public! 'active-window "Id of the selected window")
(effects! '(write display))
(public! 'select-window! "(select-window! ID)")
(public! 'other-window! "Select the next window")
(catalog-meta! 'function 'window-preferred-mode 'domain 'windows 'effects '(read))
(catalog-meta! 'function 'window-prefers-buffer? 'domain 'windows 'effects '(read))
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'windows 'effects '(write display)))
  '("select-window!" "split-window!" "delete-window-id!"
    "delete-other-windows!" "other-window!" "display-buffer" "pop-to-buffer"
    "define-display-action!" "window-quit-restore!"
    "display-buffer-other-window!" "apply-layout!"
    "panes-tile!" "panes-tile!" "window-eat!"))
(effects! '(write))
(effects! '(read))
(effects! '(write))

(domain! 'unknown)
(effects! '(unknown))
(category! 'interaction)
(public! 'message "(message TEXT [LEVEL]) — log TEXT and show it in the echo area")
(public! 'debounce! "(debounce! KEY MS CALLBACK ARG) — after MS idle, call CALLBACK with ARG; rescheduling KEY cancels the older callback")
(catalog-meta! 'function "debounce!" 'domain 'interaction 'effects '(write execute))
(public! 'read-file-name "(read-file-name PROMPT K) — prompt with filename completion from default-directory; K gets the typed path")
(public! 'abbreviate-file-name "(abbreviate-file-name PATH) — PATH with the home directory written as ~")
(public! 'compos-temp-dir "(compos-temp-dir) — the folder for files one call writes and forgets: $TMPDIR/compos, which the OS clears")
(public! 'compos-temp-file "(compos-temp-file NAME) — the path of NAME in the temp folder, the folder made")
(public! 'compos-cache-dir "(compos-cache-dir) — the folder for files compos can make again: $XDG_CACHE_HOME/compos, or ~/.cache/compos; safe to delete")
(public! 'compos-cache-dir-set! "(compos-cache-dir-set! DIR) — keep every cache in DIR from now on, Scheme and Elixir alike; #f goes back to the default")
;; the buffer-name grammar: *strong* ~dim~ `mono` :icon:, and \x for a literal x
(public! 'window-preview-buffer! "(window-preview-buffer! NAME) — show NAME in the active window without touching the MRU ring")
(catalog-meta! 'function "window-preview-buffer!"
  'domain 'interaction 'effects '(write display))
(catalog-meta! 'function "message" 'domain 'interaction 'effects '(write))
(catalog-meta! 'function "abbreviate-file-name" 'domain 'files 'effects '(pure))
(public! 'path-split "(path-split PATH) — PATH as (DIR NAME): DIR keeps its trailing slash, \"\" when PATH has none")
(catalog-meta! 'function "path-split" 'domain 'files 'effects '(pure))
(catalog-meta! 'function "compos-cache-dir" 'domain 'files 'effects '(read))
(catalog-meta! 'function "compos-cache-dir-set!" 'domain 'files 'effects '(write))
(public! 'compos-state-dir "(compos-state-dir) — the folder for what compos keeps but never syncs: the desktop, buffer checkpoints, logs, the socket; ~/.local/state/compos, or state/ in a daemon's own home")
(catalog-meta! 'function "compos-state-dir" 'domain 'files 'effects '(read))
(catalog-meta! 'function "compos-temp-dir" 'domain 'files 'effects '(read))
(catalog-meta! 'function "compos-temp-file" 'domain 'files 'effects '(write))

(category! 'commands)
(public! 'define-command "(define-command NAME [DOC] [SPEC] FN ['modes '(MODE ...)]) — register an M-x command; DOC shows in M-x; 'modes offers it only in buffers of those modes, as Emacs's (interactive nil MODE ...)")
(public! 'domain! "(domain! 'NAME) — stamp following catalog declarations with their subject area")
(public! 'effects! "(effects! '(LEVEL MODIFIERS...)) — LEVEL is pure/read/write/destroy/unknown; modifiers include external/execute/spend/display")
(public! 'namespace! "(namespace! 'NAME) — set the public vocabulary for following declarations")
(public! 'catalog-meta! "(catalog-meta! KIND NAME 'domain D 'effects '(E ...)) — override catalog discovery metadata")
(public! 'run-command "(run-command NAME) — invoke any M-x command")
(public! 'command-names "All M-x command names")
(public! 'command-doc "(command-doc NAME) -> the command's docstring (\"\" if none)")
(public! 'key-for-command "(key-for-command NAME [BUF]) -> the tersest key bound to NAME, in BUF's keymap and the global one (\"\" if none)")
(public! 'global-set-key "(global-set-key KEYS COMMAND-NAME), e.g. \"C-c x\"")
(public! 'global-unset-key "(global-unset-key KEYS) — remove one global binding")
(public! 'editing-state? "(editing-state? BUF) — #t when BUF is in the editing state: the state's maps are in force, and the Cmd-arrows move point rather than the focus unless the mode refuses editing-caret-map")
(public! 'editing-state-on! "(editing-state-on! BUF) — enter the editing state in BUF; the first command after a landing does this")
(public! 'editing-state-off! "(editing-state-off! BUF) — return BUF to the movement state, where the Cmd-arrows move the focus; keyboard-quit, a window command, and a new landing do this")
(public! 'mode-focus-key! "(mode-focus-key! MODE KEY) — KEY returns MODE's buffers from the editing state to focus; the title shows it while editing. ESC is the default")
(public! 'focus-key "(focus-key BUF) — the key that returns BUF from the editing state to focus")
(public! 'editing-state-maps-off! "(editing-state-maps-off! MODE MAPS) — MODE's buffers refuse those maps in the editing state; chat-mode refuses editing-caret-map and cua-mode-map, so the Cmd- and Shift-arrows stay the window motion in a chat")
(public! 'editing-quit! "(editing-quit!) — mark the running command as a quit: after it the buffer is in the movement state; keyboard-quit calls this, and a command that aborts something calls it too")
(public! 'editing-neutral-command? "(editing-neutral-command? CMD) — #t when CMD is a Shift-chord selection command that leaves the editing state as it found it")
(catalog-meta! 'function "editing-neutral-command?" 'domain 'windows 'effects '(read))
(public! 'local-set-key "(local-set-key KEYS COMMAND-NAME) in the current buffer's own map")
(public! 'define-derived-mode "(define-derived-mode NAME PARENT SETUP) — NAME is PARENT with SETUP on top: PARENT's setup, keymap and hook come first")
(public! 'major-mode-set! "(major-mode-set! NAME) — enter the major mode NAME and say so; the M-x form of a mode")
(public! 'kill-all-local-variables! "(kill-all-local-variables! BUF) — forget every local that is not permanent, and the buffer's own keys")
(public! 'permanent-local! "(permanent-local! NAME) — kill-all-local-variables! keeps the local NAME")
(public! 'define-globalized-minor-mode! "(define-globalized-minor-mode! GLOBAL LOCAL ELIGIBLE? [DOC]) — the command GLOBAL turns LOCAL on in every buffer ELIGIBLE? accepts, now and as buffers appear")
(public! 'globalized-minor-mode-on? "(globalized-minor-mode-on? GLOBAL) — #t while the globalized mode is on")
(public! 'minor-mode-on? "(minor-mode-on? BUF NAME) — #t while the minor mode NAME is on in BUF")
(catalog-meta! 'function "minor-mode-on?" 'domain 'buffers 'effects '(read))
(public! 'auto-mode-for-buffer "(auto-mode-for-buffer BUF [NAME]) — the mode BUF would open in: magic-mode-alist, then the interpreter line, then the name")
(public! 'auto-mode-for "(auto-mode-for NAME) — the mode a file named NAME opens in by auto-mode-alist, or #f")
(catalog-meta! 'function "auto-mode-for"
  'namespace 'core 'qualified-name "core/auto-mode-for"
  'domain 'commands 'effects '(read))
(public! 'define-prefix-command "(define-prefix-command NAME) — a keymap a prefix key leads to")
(public! 'bind-prefix! "(bind-prefix! MAP KEYS NAME) — in MAP (\"global\" for the global map), KEYS leads to the keymap NAME")
(public! 'mode-keys! "(mode-keys! MODE ((KEYS COMMAND) ...)) — bind once on MODE's map; every buffer in the mode answers")
(public! 'minor-mode-keys! "(minor-mode-keys! NAME ((KEYS COMMAND) ...)) — the minor mode's map, in force while the mode is on")
(public! 'minor-mode-keymap! "(minor-mode-keymap! NAME KEYMAP) — give a registered minor mode its keymap")
(public! 'mode-keymap "(mode-keymap MODE) — the name of the keymap MODE owns, MODE-map; bind there with define-key and every buffer in the mode answers")
(public! 'minor-mode-keymap "(minor-mode-keymap NAME) — the keymap a minor mode registered, or #f")
(public! 'local-remap! "(local-remap! FROM-COMMAND TO-COMMAND) — Emacs [remap]: every key bound to FROM runs TO in this buffer (arrows, C-n/C-p, user bindings alike)")
(public! 'local-remap*! "(local-remap*! BUF FROM-COMMAND TO-COMMAND) — remap in an explicit buffer")
(public! 'define-mode "(define-mode NAME SETUP) — major mode; SETUP must rebuild from locals")
(public! 'mode-parent! "(mode-parent! NAME PARENT) — record that NAME is built from PARENT")
(public! 'derived-mode? "(derived-mode? MODE NAME) — #t when MODE is NAME or descends from it")
(public! 'buffer-derived-mode? "(buffer-derived-mode? BUF NAME) — #t when the buffer's major mode is NAME or descends from it")
(catalog-meta! 'function "derived-mode?" 'effects '(pure))
(catalog-meta! 'function "buffer-derived-mode?" 'effects '(read))
(public! 'mode-ancestors "(mode-ancestors NAME) -- NAME followed by each parent mode in order")
(public! 'mode-family "(mode-family NAME) -- NAME and every registered mode derived from it")
(catalog-meta! 'function "mode-ancestors" 'effects '(read))
(catalog-meta! 'function "mode-family" 'effects '(read))
(public! 'mode-setup! "(mode-setup! NAME) — run NAME's setup in the current buffer, the way a derived mode inherits it")
(public! 'marginalia! "(marginalia! CATEGORY FN) — FN turns one candidate of CATEGORY ('file 'buffer 'command) into the text beside it; replaces the annotator for that category")
(public! 'annotate "(annotate CATEGORY NAMES) — NAMES as (LABEL HINT) candidates, through CATEGORY's annotator; NAMES unchanged when nothing registered one")
(public! 'set-mode! "(set-mode! NAME) on the current buffer")
(public! 'mode-icon! "(mode-icon! MODE ICON) — the one wide glyph that names MODE in every list")
(public! 'mode-icon "(mode-icon MODE) — MODE's icon, or the plain document icon")
(public! 'mode-link-syntax! "(mode-link-syntax! MODE FN) — FN of (PATH LABEL) writes a file link in MODE's syntax; a child mode inherits it")
(public! 'mode-link-syntax "(mode-link-syntax MODE) — the link syntax fn of MODE or its nearest ancestor; #f when the path alone is the link")
(public! 'mode-label "(mode-label MODE) — MODE's icon and name, for a column that shows the mode")
(public! 'buffer-icon "(buffer-icon NAME) — the icon of the mode NAME is in")
(public! 'file-icon "(file-icon NAME) — the icon of the mode the file NAME would open in; a name ending in / is a directory")
(catalog-meta! 'function "mode-icon!" 'domain 'interaction 'effects '(write))
(catalog-meta! 'function "mode-icon" 'domain 'interaction 'effects '(pure))
(catalog-meta! 'function "mode-label" 'domain 'interaction 'effects '(pure))
(catalog-meta! 'function "buffer-icon" 'domain 'interaction 'effects '(read))
(catalog-meta! 'function "file-icon" 'domain 'interaction 'effects '(pure))
(public! 'font-lock-set-keywords! "(font-lock-set-keywords! MODE KEYWORDS) — replace MODE's keywords")
(public! 'font-lock-keywords "(font-lock-keywords MODE) — the keywords of MODE and its parents")
(public! 'font-lock-refontify! "(font-lock-refontify! BUF) — paint BUF's font-lock keywords now")
(public! 'font-lock-enable! "(font-lock-enable! BUF) — paint BUF's keywords and repaint on every change")
(public! 'font-lock-disable! "(font-lock-disable! BUF) — stop painting BUF's keywords")
(public! 'overriding-map! "(overriding-map! KEYMAP [LOCK?] [UNTIL-COMMAND?]) — the frame's overriding keymap; #f clears it")
(public! 'buffer-at-point-map! "(buffer-at-point-map! BUF KEYMAP) — the keymap of the thing at point in BUF, ahead of the minor maps; #f clears it")
(public! 'defvar "(defvar NAME DEFAULT [DOC]) — NAME takes DEFAULT unless it is bound already")
(public! 'defvar-local "(defvar-local NAME DEFAULT [DOC]) — defvar, and variable-set! writes the current buffer's own value")
(public! 'default-value "(default-value NAME) — the global value, or #f")
(public! 'set-default! "(set-default! NAME VALUE) — the global value")
(public! 'buffer-local-value "(buffer-local-value NAME BUF) -- BUF's own value of NAME, the default for a defvar-local, else #f")
(catalog-meta! 'function "buffer-local-value" 'effects '(read))
(public! 'setq-local! "(setq-local! NAME VALUE) — the current buffer's own value; answers (own VALUE default D global unchanged)")
(public! 'kill-local-variable! "(kill-local-variable! NAME [BUF]) — forget the buffer's own value")
(public! 'local-variable-p "(local-variable-p NAME [BUF]) — #t when the buffer holds its own value")
(catalog-meta! 'function "local-variable-p" 'effects '(read))
(public! 'variable-value "(variable-value NAME) — the current buffer's own value, else the default")
(catalog-meta! 'function "variable-value" 'domain 'customize 'effects '(read))
(public! 'variable-set! "(variable-set! NAME VALUE) — locally for a defvar-local, else globally")
(public! 'push-mark! "(push-mark! [POS] [NOMSG]) — the old mark goes on the ring, the mark is set at POS or point")
(public! 'pop-to-mark! "(pop-to-mark!) — point goes to the mark, the ring turns, no region stays")
(public! 'read-string "(read-string PROMPT K [OPTS ...]) — a line of text; K gets it")
(public! 'add-hook! "(add-hook! 'name-hook FN [APPEND] [LOCAL]) — put FN on the hook once; FN is a quoted function name, resolved when the hook runs, or a closure. APPEND puts it last. LOCAL puts it on the current buffer's own list, which runs first")
(public! 'remove-hook! "(remove-hook! 'name-hook FN [LOCAL]) — take FN off the hook")
(public! 'run-hook-with-args "(run-hook-with-args 'name-hook ARG ...) — run every function of the hook with ARGS")
(public! 'run-hook-with-args-until-success "(run-hook-with-args-until-success 'name-hook ARG ...) — run until one answers a true value; that value")
(public! 'run-hook-with-args-until-failure "(run-hook-with-args-until-failure 'name-hook ARG ...) — run until one answers #f; #t when none did")
(public! 'hook-functions "(hook-functions 'name-hook) — the functions the hook runs here, local then global")
(public! 'hook-keys "(hook-keys 'name-hook) — the keys of the keyed hook, oldest first")
(catalog-meta! 'function "hook-keys" 'effects '(read))
(public! 'registry-register! "(registry-register! TABLE NAME VALUE) — NAME holds VALUE in the table; the same NAME replaces in place, a new one goes last")
(public! 'registry-lookup "(registry-lookup TABLE NAME [DEFAULT]) — the value under NAME, or DEFAULT")
(public! 'registry-forget! "(registry-forget! TABLE NAME) — drop NAME from the table; #t when it was there")
(public! 'registry-list "(registry-list TABLE) — every (NAME VALUE) of the table, in the order of registration")
(public! 'registry-names "(registry-names TABLE) — every NAME of the table, in the order of registration")
(public! 'add-paste-hook! "(add-paste-hook! MODE NAME FN) — for a major or minor MODE, register named FN(kind data mime); #t consumes the paste")
(public! 'remove-paste-hook! "(remove-paste-hook! MODE NAME) — remove a named paste handler")
(public! 'frame-attached! "(frame-attached!) — a client attached this frame; runs frame-attach-hook so per-frame display state is pushed again")
(public! 'overlay-set! "(overlay-set! NAME TAG ((START END FACE) ...)) — replaces TAG's ranges")
(public! 'overlay-clear! "(overlay-clear! NAME TAG)")
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'commands 'effects '(write)))
  '("define-command" "domain!" "effects!" "namespace!" "catalog-meta!"
    "add-hook!" "remove-hook!"))
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'commands 'effects '(read)))
  '("command-names" "command-doc" "key-for-command" "hook-functions"))

;; the buffer cache — external data drawn from what the buffer already
;; holds; the fetch runs off the UI lane through a continuation
(category! 'buffers)
(public! 'cache-declare! "(cache-declare! BUF FETCH RENDER TTL) — FETCH is (buf k): do the work off the UI lane and call (k DATA), (k #f) on failure; RENDER is (buf data); TTL seconds, #f = manual refresh only")
(public! 'cache-refresh! "(cache-refresh! BUF) — fetch and re-render; one flight at a time; the buffer shows what it has until the data lands")
(public! 'cache-wake! "(cache-wake! BUF) — refresh only when the cache is stale; the wake rule for restored and previewed buffers")
(public! 'buffer-mark-dirty! "(buffer-mark-dirty! BUF KEY) — KEY's work on hidden BUF waits; buffer-refresh-hook runs (BUF KEYS) one time when a window shows it")
(public! 'buffer-shown? "(buffer-shown? BUF) — #t when a window in any frame shows BUF")
(public! 'visible-buffers-all "(visible-buffers-all) — unique live buffers currently shown in any window of any frame")
(public! 'buffer-epoch-current! "(buffer-epoch-current! BUF KEY) — mark BUF current for epoch KEY so showing BUF skips re-running it")
(public! 'buffer-invalidate-all! "(buffer-invalidate-all! KEY FN) — bump epoch KEY, run FN on visible buffers now, and defer hidden buffers until shown")
(catalog-meta! 'function "buffer-invalidate-all!" 'domain 'buffers 'effects '(write execute))
(public! 'buffer-request-refresh! "(buffer-request-refresh! BUF KEY THUNK) - coalesce reload requests by KEY; run the latest THUNK on the UI lane when BUF is visible")
(catalog-meta! 'function "buffer-request-refresh!" 'domain 'buffers 'effects '(write execute))
(public! 'buffer-when-shown! "(buffer-when-shown! BUF KEY THUNK [NOW?]) — run THUNK now when BUF is shown (or NOW?), else keep the newest THUNK for KEY and run it once when a window shows BUF")
(public! 'buffer-when-visible! "(buffer-when-visible! BUF KEY THUNK) - run THUNK now only when a window shows BUF, else keep the newest THUNK for KEY and run it once when shown")
(catalog-meta! 'function "buffer-when-visible!" 'domain 'buffers 'effects '(write execute))
(public! 'buffer-dirty? "(buffer-dirty? BUF [KEY]) — #t when BUF has pending refresh work, KEY's or any")
(public! 'buffer-clear-dirty! "(buffer-clear-dirty! BUF KEY) — drop KEY's pending work; the package did it another way")
(public! 'buffer-refresh-pending! "(buffer-refresh-pending! BUF) — run buffer-refresh-hook for BUF's pending keys now and clear them")
(public! 'cache-stale? "(cache-stale? BUF) — no stamp yet, or older than the declared TTL")
(public! 'cache-age "(cache-age BUF) — seconds since the last successful render, or #f")
(public! 'cache-age-label "(cache-age-label BUF) — \"just now\", \"40s ago\", \"5m ago\", for a header or modeline")
(public! 'cache-stamp! "(cache-stamp! BUF) — mark the buffer's content as fetched now")

(category! 'chat)
(public! 'llm "(llm PROMPT HANDLER) — async completion; HANDLER gets the text")
(catalog-meta! 'function "llm" 'domain 'llm 'effects '(read external execute spend))
(public! 'llm-with-model "(llm-with-model PROMPT MODEL HANDLER) — async completion with an explicit model")
(public! 'llm-model "Current model id")
(public! 'set-llm-model! "(set-llm-model! ID) — a \"provider:model\" prefix routes to that provider; a bare id is Anthropic")

;; git
;; Every one takes an optional trailing CALLBACK. With one the call returns
;; at once and the callback gets the value; without one the caller waits.
;; An error comes back as the plist (error "message").
(public! 'git-root "(git-root DIR [CB]) -> absolute work-tree root; resolves from a subdirectory")
(public! 'git-status "(git-status DIR [CB]) -> list of (path P orig-path P2|#f index X worktree Y); X/Y are the git status columns, ? is untracked")
(public! 'git-diff "(git-diff DIR [OPTS] [CB]) -> list of (file-a A file-b B binary? BOOL hunks (...)); each hunk is (header H old-start N old-count N new-start N new-count N lines ((ctx|add|del TEXT) ...)). OPTS: (base \"HEAD\" path P staged #t); a #f base diffs the work tree against the index")
(public! 'git-log "(git-log DIR N [CB]) -> last N commits as (sha S short-sha S author A date ISO subject S)")
(public! 'git-show "(git-show DIR REF [CB]) -> the raw text of one commit")
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'files 'effects '(read)))
  '("git-root" "git-status" "git-diff" "git-log" "git-show"))

;; the file watcher
;; The event is content-free: it names the root, and the handler re-queries.
;; Watch coalesces a burst of writes into one event per root.
(public! 'watch-path! "(watch-path! DIR ['deep]) -> the watched root; refcounted, so two watchers of one directory share one subscription. A plain watch sees the direct children of DIR; 'deep sees the whole tree, for a repository")
(public! 'unwatch-path! "(unwatch-path! DIR ['deep]) — drop one reference, 'deep for a deep one; the subscription stops at zero")
(public! 'watched-paths "The watched roots")
(catalog-meta! 'function "watched-paths" 'domain 'files 'effects '(read))

;; folds
;; Tagged, because a buffer has several fold owners. Each owner replaces
;; only its own tag; the display hides the union of every tag.
(public! 'fold-set! "(fold-set! BUF TAG RANGES) — replace TAG's hidden byte ranges, a list of (START END)")
(public! 'fold-get "(fold-get BUF [TAG]) -> TAG's hidden ranges; no TAG, or 'all, gives the union")
(public! 'fold-clear! "(fold-clear! BUF [TAG]) — drop TAG's folds; no TAG, or 'all, drops every owner's")
(public! 'fold-toggle! "(fold-toggle! BUF TAG RANGE) — add or remove one (START END) in TAG; for owners whose state is the range list itself")
(domain! 'buffers)
(effects! '(read))
(public! 'fold-keys "(fold-keys BUF LOCAL) -> the keys of the parts BUF's LOCAL holds folded (or open), '() when none")
(public! 'fold-key? "(fold-key? BUF LOCAL KEY) -> #t when LOCAL holds KEY")
(effects! '(write))
(public! 'fold-keys-set! "(fold-keys-set! BUF LOCAL KEYS) - replace every key LOCAL holds")
(public! 'fold-key-set! "(fold-key-set! BUF LOCAL KEY ON?) - add KEY to LOCAL, or take it out; answers ON?")
(public! 'fold-key-toggle! "(fold-key-toggle! BUF LOCAL KEY) - flip KEY in LOCAL; answers #t when it is in now")
(domain! 'unknown)
(effects! '(unknown))
(namespace! 'core)
(effects! '(write display))
(public! 'buffer-narrow! "(buffer-narrow! BUF START END) — narrow visible text to the exclusive byte range without changing buffer access" 'buffers)
(effects! '(read))
(public! 'buffer-narrow-range "(buffer-narrow-range BUF) -> active (START END) narrowing, or #f" 'buffers)
(effects! '(write display))
(public! 'buffer-widen! "(buffer-widen! BUF) — make the complete buffer visible" 'buffers)
(catalog-meta! 'function "buffer-narrow!"
  'namespace 'core 'qualified-name "core/buffer-narrow!"
  'domain 'buffers 'effects '(write display))
(catalog-meta! 'function "buffer-narrow-range"
  'namespace 'core 'qualified-name "core/buffer-narrow-range"
  'domain 'buffers 'effects '(read))
(catalog-meta! 'function "buffer-widen!"
  'namespace 'core 'qualified-name "core/buffer-widen!"
  'domain 'buffers 'effects '(write display))

(category! 'interaction)
(effects! '(write display))
(public! 'global-mode-string-set! "(global-mode-string-set! KEY VALUE) — own one segment at the right of the frame modeline; VALUE is a string, a (CLASS TEXT) pair, or a thunk; #f removes it")
(public! 'global-mode-string-remove! "(global-mode-string-remove! KEY) — drop a package's segment")
(public! 'global-mode-string-refresh! "(global-mode-string-refresh!) — recompose the segments; call after a thunk's answer changed")
(effects! '(read))
(public! 'global-mode-string-segments "(global-mode-string-segments) -> ((CLASS TEXT) ...) the frame modeline shows now")

(category! 'system)
(domain! 'system)
(effects! '(read))
(public! 'random "(random N) -> a whole number from 0 up to N, not N; clock-seeded, to pick at random, not for secrets")

;; the builtins every agent reaches for; their docs are the primitives' own
(category! 'system)
(domain! 'system)
(effects! '(pure))
(public! 'plist-get "(plist-get PLIST KEY) — the value after KEY in the flat PLIST; #f when KEY is absent")
(public! 'ignore-errors "(ignore-errors THUNK) — THUNK's value, or #f when it raises")
(public! 'try-call "(try-call THUNK) — (ok VALUE) when THUNK returns, or (error MESSAGE) when it raises")
(public! 'boundp "(boundp 'NAME) — return #t when the symbol has a global binding.")
(public! 'expt "(expt BASE POWER) — return BASE to POWER; an integer when both are integers and POWER is not negative.")
(public! 'round "(round N) — return the nearest integer to N; a half rounds away from zero.")
(public! 'string-byte-length "(string-byte-length S) -- return the length of S in bytes.")
(public! 'substring-bytes "(substring-bytes S FROM TO) — return the byte range FROM..TO, snapped to codepoint boundaries.")
(public! 'list? "(list? X) -- #t when X is a list")
(public! 'last-pair "(last-pair LST) -- return the last pair of the non-empty list LST.")
(catalog-meta! 'function "list?" 'domain 'system 'effects '(pure))
(public! 'format-time "(format-time SECS FMT) — format SECS as local time with the strftime pattern FMT.")
(public! 'apply "(apply F ARGS) — call F with the elements of the list ARGS as arguments.")
(effects! '(write execute))
(public! 'eval "(eval FORM) — evaluate the datum FORM at the top level; return its value. FORM can do anything.")
(effects! '(write))
(public! 'report-errors "(report-errors WHERE THUNK) — THUNK's value; when it raises, #f, and the error goes to *Messages* and the log under WHERE")
(effects! '(pure))
(domain! 'files)
(effects! '(read))
(public! 'featurep "(featurep F) — #t when the feature F is provided: its file loaded, or (provide 'F) ran")
(public! 'locate-library "(locate-library NAME) — the file (load NAME) reads, or #f")
(public! 'autoload-file "(autoload-file NAME) — the file the autoload stub under NAME would load, or #f when NAME is defined")
(public! 'priv-path "(priv-path REL) — the absolute path of REL in the compos_core priv directory, symlinks resolved")
(public! 'compos-priv-dir "(compos-priv-dir) — the bundled Scheme directory, the compos_core priv dir" 'files)
(catalog-meta! 'function "compos-priv-dir" 'domain 'files 'effects '(pure))
(public! 'file-exists? "(file-exists? PATH) — return #t if PATH exists." 'files)
(public! 'file-size "(file-size PATH) — return the file's size in bytes, or 0 if it is gone or remote." 'files)
(public! 'expand-path "(expand-path PATH) — expand PATH to an absolute path, against the home and working directories." 'files)
(public! 'file-realpath "(file-realpath PATH) — expand PATH and resolve any symlink in it, so two names for one directory compare equal." 'files)
(effects! '(write))
(public! 'after-init "(after-init 'FN) — call FN once the boot is complete: on after-init-hook during the boot, at once after it")
(public! 'provide "(provide 'F) — record the feature F and run the thunks waiting on it; (load) does this for the library name")
(public! 'require "(require 'F [FILENAME]) — load F once, from FILENAME or F.scm on load-path; a cycle or a missing file is an error")
(public! 'with-eval-after-load "(with-eval-after-load 'F THUNK) — run THUNK now when F is provided, or when it is")
(public! 'autoload "(autoload 'NAME FILE [DOC]) — NAME is a stub that loads FILE on its first call, then applies the real definition")
(public! 'autoload-mode "(autoload-mode NAME FILE) — the major mode NAME belongs to FILE; a buffer that enters NAME before FILE loads loads FILE first")
(public! 'mode-autoload! "(mode-autoload! NAME) — load the file an autoload-mode names for NAME; #t when NAME is defined after")
(public! 'autoload-command "(autoload-command NAME FILE [DOC]) — the command NAME exists for M-x and the keys; its first run loads FILE")
(public! 'autoload-harvest! "(autoload-harvest! [DIRS]) — install the ;;;###autoload cookies of every unprovided file in DIRS (load-path); returns the files read")
(public! 'load "(load NAME) — find NAME on load-path, evaluate it, and provide its library name")
(public! 'add-to-list! "(add-to-list! 'VAR VALUE [AT-END]) — VALUE goes to the front of the list VAR names, or the end with AT-END, once")
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'files 'effects '(read)))
  '("featurep" "locate-library" "autoload-file" "priv-path"))
(for-each
  (lambda (name) (catalog-meta! 'function name 'domain 'files 'effects '(write)))
  '("provide" "require" "with-eval-after-load" "autoload" "autoload-command"
    "autoload-mode" "mode-autoload!" "autoload-harvest!" "load" "add-to-list!"))
(public! 'with-current-buffer "(with-current-buffer BUF THUNK) — run THUNK with BUF current without displaying it or changing any window")
(effects! '(read))
(public! 'monotonic-ms "(monotonic-ms) — a monotonic millisecond count, for timing one span")
(public! 'current-time "(current-time) - the current time in Unix seconds")
(public! 'getenv "(getenv NAME) — return the environment variable NAME, or #f if it is unset or empty." 'system)
(public! 'task-await "(task-await TASK [MS]) — wait for a Scheme task and answer its value, or raise its error")
(public! 'task-alive? "(task-alive? TASK) — #t while TASK remains available")
(effects! '(write execute))
(public! 'task-spawn "(task-spawn THUNK) — run a zero-argument closure concurrently over the shared editor world")
(public! 'task-run! "(task-run! THUNK CALLBACK [MS]) — run THUNK concurrently; later call CALLBACK with OK? and its value or error")
(public! 'task-cancel! "(task-cancel! TASK) — stop a Scheme task")
(public! 'shell-command->string "(shell-command->string CMD [DIR] [CALLBACK]) — run CMD in a shell; stderr merges into the output. With CALLBACK, run in a task and call it with the output")
(domain! 'windows)
(effects! '(read))
(public! 'window-list-all "(window-list-all) — (WIN BUFFER FRAME) rows for every window in every frame")
(effects! '(write display))
(public! 'with-frame-windows "(with-frame-windows THUNK) — run THUNK on the frame's real windows: current-buffer and switch-to-buffer! act on them")
(public! 'window-set-buffer! "(window-set-buffer! WIN BUF) — show BUF in window WIN without selecting it")
(domain! 'commands)
(effects! '(write))
(public! 'public! "(public! 'NAME DOC [CATEGORY]) — put NAME in the catalog under the current domain! and effects! stamps")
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

(define (jit-lock-register! fn)
  "(jit-lock-register! FN) - call FN with (BUF START END) for each range a window draws"
  (add-hook! 'fontification-functions fn #t)
  (jit-lock-enable! #t)
  fn)

(define (jit-lock-unregister! fn)
  "(jit-lock-unregister! FN) - stop calling FN; Display stops asking when no function is left"
  (remove-hook! 'fontification-functions fn)
  (jit-lock-enable! (pair? (hook--global 'fontification-functions)))
  fn)

(define (jit-lock-refontify-all!)
  "(jit-lock-refontify-all!) - make visible buffers fontify their drawn lines now, and hidden ones when shown"
  (buffer-invalidate-all! 'jit-lock jit-lock-refontify!))

(public! 'jit-lock-register! "(jit-lock-register! FN) — call FN with (BUF START END) for each range a window draws, once per edit of that range")
(public! 'jit-lock-unregister! "(jit-lock-unregister! FN) — stop calling FN for drawn ranges")
(public! 'jit-lock-refontify! "(jit-lock-refontify! BUF) — forget what BUF fontified; the next draw fontifies its lines again")
(public! 'jit-lock-refontify-all! "(jit-lock-refontify-all!) — make every buffer fontify its drawn lines again")
(public! 'overlay-set-range! "(overlay-set-range! BUF TAG START END RANGES [VERSION]) — replace TAG's overlays that start in START..END with (START END FACE) RANGES; #f and no change when BUF is past VERSION")

;;; --- text properties -----------------------------------------------------------
;; Emacs text properties, BUF first as every buffer primitive here takes
;; it. A value sits on the text: every edit moves it, and text typed at
;; the end of a span takes the value unless the property is nonsticky.
(domain! 'buffers)
(effects! '(write))
(public! 'put-text-property! "(put-text-property! BUF START END PROP VALUE) — give the text START..END the property PROP with VALUE; #f removes it")
(public! 'remove-text-properties! "(remove-text-properties! BUF START END PROPS) — take the properties PROPS, a list of names, off START..END")
(public! 'text-property-default-nonsticky! "(text-property-default-nonsticky! PROP ON) — with ON, text typed at the end of a PROP span takes no PROP")
(effects! '(read))
(public! 'get-text-property "(get-text-property BUF POS PROP) — the value of PROP at POS, or #f")
(public! 'text-properties-at "(text-properties-at BUF POS) — every property at POS, as (PROP VALUE) pairs")
(public! 'next-single-property-change "(next-single-property-change BUF POS PROP [LIMIT]) — the first position after POS where PROP changes; #f when it does not, LIMIT when not before LIMIT")
(public! 'previous-single-property-change "(previous-single-property-change BUF POS PROP [LIMIT]) — the last position before POS where PROP changes; #f when it does not, LIMIT when not after LIMIT")
(public! 'text-property-any "(text-property-any BUF START END PROP VALUE) — the first position in START..END where PROP is VALUE, or #f")
(public! 'text-property-spans "(text-property-spans BUF PROP) — every span of PROP as (START END VALUE), in order")
(public! 'text-property-default-nonsticky "(text-property-default-nonsticky) — the property names that do not grow over text typed at their end")

;; effects stamps for the names declared above without one, so
;; eval-scheme-read takes or refuses them by what they do
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(pure)))
  '(chrome-after chrome-before mode-keymap))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(read)))
  '(annotate auto-mode-for-buffer cache-age cache-age-label cache-stale?
    target-at font-lock-keywords mode-link-syntax minor-mode-keymap
    focus-key registry-list registry-lookup registry-names
    globalized-minor-mode-on? editing-state? buffer-dirty? buffer-shown?
    visible-buffers-all
    default-value fold-get llm-model))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(read external spend)))
  '(llm-with-model))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write execute)))
  '(run-command))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write display)))
  '(read-string read-file-name))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write)))
  '(add-paste-hook! remove-paste-hook! bind-prefix! buffer-at-point-map!
    buffer-clear-dirty! buffer-epoch-current! buffer-mark-dirty! buffer-refresh-pending!
    buffer-when-shown! cache-declare! cache-refresh! cache-stamp!
    cache-wake! define-derived-mode define-globalized-minor-mode!
    define-mode define-prefix-command defvar defvar-local editing-quit!
    editing-state-maps-off! editing-state-off! editing-state-on!
    fold-clear! fold-set! fold-toggle! font-lock-disable! font-lock-enable!
    font-lock-refontify! font-lock-set-keywords! frame-attached!
    global-set-key global-unset-key kill-all-local-variables!
    kill-local-variable! local-remap! local-remap*! local-set-key
    major-mode-set! marginalia! minor-mode-keymap! minor-mode-keys!
    mode-focus-key! mode-keys! mode-link-syntax! mode-parent! mode-quit!
    mode-setup! overlay-clear! overlay-set! overriding-map!
    permanent-local! pop-to-mark! preview-goto! preview-select! push-mark!
    register-actions! register-target-provider! registry-forget!
    registry-register! run-hook-with-args run-hook-with-args-until-failure
    run-hook-with-args-until-success set-default! set-llm-model! set-mode!
    setq-local! unwatch-path! watch-path! variable-set!))

;; the prelude's last, which agents call from eval-scheme-read
(public! 'last "(last LIST) — the last element of LIST")
(catalog-meta! 'function "last" 'effects '(pure))

;;; --- Elixir primitives: effects stamps -----------------------------------------
;; Every primitive states what it does, so eval-scheme-read can take or
;; refuse it by its stamp. The doc is the primitive's own line.
(define (editor--public-primitives! names)
  (for-each (lambda (n)
              (let ((doc (and (boundp n) (primitive-doc (symbol->string n)))))
                (when doc (public! n doc))))
            names))
(domain! 'system)
(effects! '(pure))
(editor--public-primitives!
  '(acos asin atan ceiling cos exp floor log modulo quotient remainder sin
    sqrt tan truncate float float-pi float? integer? zero? eqv? error
    unwind-protect))
(domain! 'data)
(effects! '(pure))
(editor--public-primitives!
  '(alist-delete alist-get alist-put plist-put find-plist remove-plists
    base64-decode base64-encode bytes->integer bytes->string integer->bytes
    common-prefix completion-match? content-hash diff-parse diff-word-range
    format format-usd re-groups re-match re-replace
    re-replace-all string-byte string-bytes string-columns
    string-edit-distance string-pad-left string-pad-right string-repeat
    string-rindex string-valid-utf8? url-decode url-encode time+
    tool-specs-json file-name-nondirectory))
(domain! 'system)
(effects! '(read))
(editor--public-primitives!
  '(cron-next cron-previous parts->time time->parts cron-running?
    cron-scheduled cron-zone compos-config-dir compos-home
    compos-project-dir compos-socket-path daemon-name daemon-registry-path
    daemon-source-root daemon-workspace-root editor-url system-name system-type
    ssh-command socket-listeners vm-fds vm-ports telemetry-snapshot telemetry-slow-keys
    client-memory-samples primitive-doc primitive-docs symbol-value
    job-local wait-until profile-stop))
(domain! 'syntax)
(effects! '(read))
(editor--public-primitives!
  '(ts-highlight-string ts-highlight-lines ts-query-ranges ts-children
    ts-node ts-nav ts-query))
(domain! 'buffers)
(effects! '(read))
(editor--public-primitives!
  '(buffer-anchor buffer-anchor-pos buffer-cols buffer-context?
    buffer-hidden buffer-overlays buffer-persistent? buffer-read-only?
    buffer-updates-since buffer-version buffer-version-token buffer-words
    line-number-at-pos mark region-beginning region-end
    meta-db-annotations meta-db-candidates
    meta-query process-list process-mark
    process-running? terminal-foreground terminal-status terminal-tty
    undo-exempt?))
(domain! 'files)
(effects! '(read))
(editor--public-primitives!
  '(autoload-cookies desktop-file-globals directory-entries file-directory?
    file-mtime file-stat file-writable? list-dir read-file-source
    local-directory-entries local-file-stat local-list-dir git-prefix
    file-glob))
(domain! 'windows)
(effects! '(read))
(editor--public-primitives!
  '(frame-clients frame-list frame-of-window selected-frame window-cols
    window-point window-rects window-rows window-wrap-map key-context
    key-routing minibuffer-buffer minibuffer-state))
(domain! 'chat)
(effects! '(read))
(editor--public-primitives!
  '(agent-info agent-list agent-mark backend-capabilities
    llm-available-models llm-catalog-entries llm-context-limit
    llm-max-tokens llm-model-reasoning llm-price
    mcp-tool-specs event-log-position event-log-read event-log-seq
    workflow-in-batch? workflow-names workflow-once workflow-status
    event-listener-list event-listener-get event-listener-status
    browser-profiles))
(domain! 'files)
(effects! '(read external))
(editor--public-primitives!
  '(raw-find-file remote-read remote-list-dir mcp-await-ready))
(domain! 'llm)
(effects! '(read external spend))
(editor--public-primitives!
  '(llm-tools embedding-search))
(domain! 'system)
(effects! '(write))
(editor--public-primitives!
  '(display newline with-scheme-lock with-window-buffer with-selected-frame
    with-buffer-display-update cron-schedule! cron-unschedule!
    daemon-set-workspace-label! debounce-cancel! define-element!
    desktop-dirty! event-log-append! event-log-forget! event-log-import!
    event-log-position-set! finish-command! fs-on-change!
    function-interpose! jit-lock-enable! job-local-set! listener-restart!
    message-emit meta-db-groups! meta-db-labels! model-rules-install!
    mru-note-buffer! mru-note-group! on-change! remove-on-change! remove-buffer-on-change!
    preview-run-langs!
    profile-start! profile-cancel! refresh-primitives! set-symbol-value!
    telemetry-reattach! unbind-global! undefine-command workflow-define!
    workflow-emit! workflow-once-record! workflow-pause! workflow-resume!
    workflow-rewind! workflow-step! workflow-stop!
    event-listener-start! event-listener-stop! event-listener-emit! event-listener-boot!
    user-acted! run-on-lane!
    eval-defer! eval-resolve! block-on-click! buffer-meta-handler!
    browser-serve! undo-exempt! window-id-new! window-set-wrap-map!))
(domain! 'buffers)
(effects! '(write))
(editor--public-primitives!
  '(buffer-bury! buffer-detach! buffer-goto! buffer-insert-at-local!
    buffer-mark-saved! buffer-marker-local! buffer-merge! buffer-rename!
    buffer-replace-range! buffer-set-locals! buffer-set-read-only!
    buffer-set-text! delete-region! exchange-point-and-mark!
    undo! undo-boundary! undo-group! break-undo-chain!
    raw-buffer-create raw-buffer-save! backward-char! backward-word!
    beginning-of-line! end-of-line! forward-char! forward-word! next-line!
    previous-line! process-send!
    ;; they start the history store when a hot reload left none
    ;; (Recent.ready), so their first call writes
    mru-groups mru-list))
(public! 'kill-push! "(kill-push! TEXT) — put TEXT on the kill ring as its newest entry")
(public! 'kill-append! "(kill-append! TEXT BEFORE?) — grow the newest kill-ring entry with TEXT, in front when BEFORE? is true")
(effects! '(read))
(public! 'kill-top "(kill-top) — the newest kill-ring entry, or \"\" when the ring is empty")
(public! 'kill-nth "(kill-nth I) — kill-ring entry I, 0 the newest, or \"\" when there is none")
(public! 'kill-ring-size "(kill-ring-size) — the number of kill-ring entries")
(effects! '(write))

;; primitives with no catalog entry yet, some of them used by packages that
;; live outside this checkout (endpoint, web-server). They are
;; published and stamped here: the stamp belongs to the primitive, and a
;; read is taken or refused by it whether or not the package loaded
(let ((stamps '(((read) count-words file-glob)
                ((read) call-gate-armed?)
                ((read) random-bytes seal unseal)
                ((write) append-file! write-private-file! redo! vm-collect! buffer-store-export! buffer-store-adopt!)
                ((write execute) with-call-gate)
                ((write execute) release-install-binary!)
                ((write external) web-server-start! web-server-stop!)
                ((write external) smtp-server-start! smtp-server-stop! smtp-send-raw!)
                ((write external execute) endpoint-ask endpoint-send! endpoint-start! endpoint-stop!))))
  (for-each (lambda (pair)
              (editor--public-primitives! (cdr pair))
              (for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects (car pair)))
                        (cdr pair)))
            stamps))
(domain! 'files)
(effects! '(write))
(editor--public-primitives!
  '(copy-file! local-copy-file! make-directory! local-make-directory!
    make-symlink! local-make-symlink! rename-file! local-rename-file!
    set-file-mode! local-set-file-mode! touch-file! local-touch-file!
    raw-write-file! raw-append-file! raw-write-private-file!))
(domain! 'files)
(effects! '(destroy))
(editor--public-primitives!
  '(delete-file! local-delete-file! trash-file! local-trash-file!
    buffer-kill-raw! buffer-provenance-discard!
    buffer-store-sweep-graveyard! buffer-store-sweep-redundant-history!
    embedding-cache-clear! messages-clear! telemetry-clear! process-kill!
    agent-kill!))
(domain! 'windows)
(effects! '(write display))
(editor--public-primitives!
  '(make-frame! select-frame! split-root! window-arrange!
    raw-select-window! raw-window-set-buffer! raw-window-switch-buffer!
    window-switch-buffer! scroll-window! recenter! redraw!
    builtin-split-window! builtin-delete-window-id! window-set-point!
    client-select! client-slide! transient-show! completion-show!
    completion-dismiss! minibuffer-input! minibuffer-rail!
    minibuffer-style! minibuffer-anchor! minibuffer-tabs! set-modeline-extra!
    frame-chrome-set! set-frame-group-label! set-frame-group-style!
    buffer-windows-follow-point! agent-ask-permission!))
(domain! 'windows)
(effects! '(destroy display))
(editor--public-primitives!
  '(raw-delete-frame!))
(domain! 'web)
(effects! '(write external display))
(editor--public-primitives!
  '(navigate-url! browser-call browser-call-sync))
(domain! 'system)
(effects! '(write external))
(editor--public-primitives!
  '(clipboard-put! raw-http-request remote-write mcp-tool-call
    mcp-disconnect!
    llm-catalog-install! llm-session-cancel! llm-session-close!))
(domain! 'llm)
(effects! '(write external spend))
(editor--public-primitives!
  '(embedding-sync! embedding-warm! llm-session-send! agent-prompt!
    agent-steer! agent-start! llm-session-open!))
(domain! 'chat)
(effects! '(write))
(editor--public-primitives!
  '(agent-append! agent-context-fn! agent-dequeue! agent-on-event!
    agent-on-turn-end! agent-permission-deadline! agent-permission-fn!
    agent-permission-respond! agent-question-respond! agent-record-fn!
    agent-set-mode! agent-set-model! llm-session-context-fn!
    llm-session-dequeue! llm-session-on-event! llm-session-permission-fn!
    llm-session-promote! llm-session-record-fn! llm-session-set-effort!
    llm-session-set-mode! llm-session-set-model!))
(domain! 'system)
(effects! '(write execute))
(editor--public-primitives!
  '(eval-string eval-buffer eval-region builtin-load reload-files!
    key-run-command dispatch-keys %shell-command->string-builtin
    exec-path-from-shell! exec-path-add!
    start-process! local-start-process! start-terminal!
    local-start-terminal! process-restart! git-stage-file git-stage-patch
    daemon-restart! daemon-provision-workspace! event-listener-watch!))
(domain! 'system)
(effects! '(write external execute))
(editor--public-primitives!
  '(peer-eval remote-sh mcp-connect!))

;; the prompt lives in its own file; it loads last, so every name its
;; forms call at load is bound
(require 'minibuffer)

(message "editor.scm loaded")

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'system)
(effects! '(write))
(public! 'alias-once! "(alias-once! NAME TARGET) — bind NAME to TARGET unless NAME is bound")
(public! 'buffer-kill-repair "(buffer-kill-repair ...) — the window repair after BUF is killed; packages advise it")
(public! 'enable-minor-mode! "(enable-minor-mode! BUF NAME) — turn minor mode NAME on in BUF")
(public! 'disable-minor-mode! "(disable-minor-mode! BUF NAME) — turn minor mode NAME off in BUF")
(public! 'toggle-minor-mode! "(toggle-minor-mode! NAME) — toggle minor mode NAME in the current buffer")
(public! 'register-minor-mode! "(register-minor-mode! NAME SETUP TEARDOWN [KEYMAP]) — define a minor mode")
(public! 'editing-neutral-commands! "(editing-neutral-commands! NAMES) — mark commands that do not end an editing run")
(public! 'frame-client-lost! "(frame-client-lost! ...) — a frame's client left for good")
(public! 'on-input-intent! "(on-input-intent! TYPE FN) — add FN to the input-intent hook of TYPE")
(public! 'on-fs-change! "(on-fs-change! FN) — add FN to fs-change-hook")
(public! 'on-buffer-created! "(on-buffer-created! FN) — add FN to buffer-created-hook")
(public! 'on-buffer-woken! "(on-buffer-woken! FN) — add FN to buffer-woken-hook")
(public! 'on-buffer-shown! "(on-buffer-shown! FN) — add FN to buffer-shown-hook")
(public! 'on-buffer-renamed! "(on-buffer-renamed! FN) — add FN to buffer-renamed-hook")
(public! 'rename-buffer! "(rename-buffer! ...) — rename a buffer; runs buffer-renamed-hook")
(public! 'restore-buffer-runtime! "(restore-buffer-runtime! ...) — give a woken dormant buffer its runtime state again")
(public! 'window-configuration-changed! "(window-configuration-changed! ...) — run window-configuration-change-hook")
(effects! '(write display))
(public! 'buffer-context-switch! "(buffer-context-switch! ...) — show BUF in its own context: its group or its window")
(effects! '(write execute))
(public! 'run-hooks "(run-hooks HOOK ...) — run the functions on each HOOK")
(effects! '(read))
(public! 'public-api "(public-api) — every public name and its doc")
(public! 'public-entry "(public-entry NAME) — the public entry of NAME, or #f")
