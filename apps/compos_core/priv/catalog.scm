;;; catalog.scm --- package context, shared catalog, and public API registry.
;;;
;;; Every public command, function, mode, setting, and component registers
;;; here so apropos, help, and effect checks read one table.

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


;;; --- package context and the shared catalog ---------------------------------
;;; Scheme's callable globals deliberately stay flat.  These two stamps are
;;; metadata: the loader changes them while evaluating a file so every public
;;; thing can say who owns it and which vocabulary it belongs to.

(define *loading-package* 'catalog)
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
(define *catalog* (if (boundp '*catalog*) *catalog* '()))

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
(define *catalog-gen* (if (boundp '*catalog-gen*) *catalog-gen* 0))

(define (catalog-generation) *catalog-gen*)

(define (catalog--touch!) (set! *catalog-gen* (+ *catalog-gen* 1)))

;; One key string per live entry, for the registration fast path. The
;; `member` builtin runs in Elixir, so a fresh load asks "seen before?"
;; without an interpreted scan; only a re-registration pays the rebuild.
;; Load-time registration was O(n^2) in interpreted frames without this —
;; the whole 15s boot.
(define *catalog-keys* (if (boundp '*catalog-keys*) *catalog-keys* '()))

;; What catalog-meta! declared, by catalog key. A redefinition registers the
;; name again from the scope in force; these declarations go back on top, so
;; a partial reload that skips the trailing catalog-meta! keeps the stamp.
(define *catalog-overrides* (if (boundp '*catalog-overrides*) *catalog-overrides* '()))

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
         (cat (or category (if (not (equal? *catalog-domain* 'unknown)) *catalog-domain* *public-category*))))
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


;;; --- defun: unified public function and interactive command form -------------
;;;
;;; (defun (NAME ARGS...) [DOC] [(declare ...)] BODY...) defines NAME and
;;; registers it in the catalog with its signature derived from ARGS.
;;; (defun (NAME ARGS...) [DOC] [(declare ...)] (interactive ...) BODY...)
;;; registers it as an M-x command through define-command. Emacs-style
;;; (defun NAME (ARGS...) ...) works the same way. Plain (define ...) stays private.

(define (defun--param-sig params)
  (let loop ((ps params) (opt? #f) (out '()))
    (cond ((null? ps) (reverse out))
          ((symbol? ps) (reverse (cons (string-append (string-upcase (symbol->string ps)) "...") out)))
          ((not (pair? ps)) (reverse out))
          ((equal? (car ps) '&optional) (loop (cdr ps) #t out))
          ((equal? (car ps) '&rest)
           (let ((r (and (pair? (cdr ps)) (cadr ps))))
             (reverse (if r (cons (string-append (string-upcase (symbol->string r)) "...") out) out))))
          (else
           (let* ((p (string-upcase (symbol->string (car ps))))
                  (tok (if opt? (string-append "[" p "]") p)))
             (loop (cdr ps) opt? (cons tok out)))))))

(define (defun--signature name params)
  (let ((args (defun--param-sig params)))
    (if (null? args)
        (string-append "(" name ")")
        (string-append "(" name " " (string-join args " ") ")"))))

(define (defun--decl-get decl key)
  (let ((row (assoc key decl)))
    (and row (cdr row))))

(define (defun--register! name params doc spec fn &optional decl)
  (let* ((n (symbol->string name))
         (decl (or decl '()))
         (dom-row (defun--decl-get decl 'domain))
         (eff-row (defun--decl-get decl 'effects))
         (alias-row (defun--decl-get decl 'aliases))
         (pub-row (defun--decl-get decl 'public))
         (modes-row (defun--decl-get decl 'modes))
         (dom (if (pair? dom-row) (car dom-row) #f))
         (eff (cond ((not (pair? eff-row)) #f)
                    ((pair? (car eff-row)) (car eff-row))
                    (else eff-row)))
         (old-dom *catalog-domain*)
         (old-eff *catalog-effects*))
    (when dom (set! *catalog-domain* dom))
    (when eff (set! *catalog-effects* eff))
    (if spec
        (let ((opts (append
                      (if (and (pair? pub-row) (car pub-row)) (list 'public #t) '())
                      (if (pair? modes-row)
                          (list 'modes (if (pair? (car modes-row)) (car modes-row) modes-row))
                          '()))))
          (apply define-command (append (list n doc spec fn) opts))
          (when (pair? alias-row)
            (catalog-meta! 'command n 'aliases (car alias-row))))
        (let* ((sig (defun--signature n params))
               (full (cond ((equal? doc "") sig)
                           ((or (string-prefix? (string-append "(" n " ") doc) (string-prefix? (string-append "(" n ")") doc)) doc)
                           (else (string-append sig " -- " doc)))))
          (public! name full *catalog-domain*)
          (when (pair? alias-row)
            (catalog-meta! 'function n 'aliases (car alias-row)))))
    (set! *catalog-domain* old-dom)
    (set! *catalog-effects* old-eff)
    name))

;;; --- plists ------------------------------------------------------------------
;;; Flat plists — (key value key value ...) with symbol keys — are the house
;;; record shape: events, configs, conversation turns. This dialect has no
;;; dotted pairs, so there are no alists to confuse them with.

;; plist-get is a builtin: the flat plist read is the hottest list read.

;; list-ref by its Emacs name; list-ref is a builtin
(defun (nth n l)
  "the element of L at 0-based index N; an error past the end"
  (declare (domain system) (effects pure))
  (list-ref l n))

;; Bootstrap catalog functions defined before defun--register! exists.
(domain! 'discovery)
(effects! '(read))
(public! 'catalog-generation "(catalog-generation) - return the catalog generation counter")
(domain! 'system)
(effects! '(write))
(public! 'alias-once! "(alias-once! NAME TARGET) -- bind NAME to TARGET unless NAME is bound")
(domain! 'commands)
(effects! '(write))
(public! 'domain! "(domain! 'NAME) -- set the default catalog domain for following declarations")
(public! 'effects! "(effects! '(LEVEL ...)) -- set the default catalog effects for following declarations")
(public! 'namespace! "(namespace! 'NAME) -- set the default catalog namespace for following declarations")
(public! 'catalog-meta! "(catalog-meta! KIND NAME KEY VAL ...) -- override catalog metadata for one entry")
(public! 'public! "(public! 'NAME DOC [CATEGORY]) -- expose NAME in apropos; call beside its definition")
(domain! 'system)
(effects! '(read))
(public! 'public-api "(public-api) -- every public name and its doc")
(public! 'public-entry "(public-entry NAME) -- the public entry of NAME, or #f")

