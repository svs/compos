;;; tools.scm --- LLM tool registry: gptel-style native tool use.
;;;
;;; (define-tool! 'name "description" params handler) registers a tool the
;;; internal LLM can call. params is a list of (pname "type" "description")
;;; entries — append 'optional to mark a param optional. The handler gets a
;;; flat plist of the call arguments and returns a value (strings pass
;;; through; anything else is printed).
;;;
;;; (llm-with-tools prompt handler) runs the tool loop with every registered
;;; tool; handler receives the final text. The wire loop is Elixir mechanism
;;; (LLM.complete_tools); which tools exist, what they say, and what they do
;;; is all here. External ACP agents will get this same registry over MCP.

(define *llm-tools* '())

;; The chat whose agent makes the call that runs now, or #f for a person.
;; It reads the edit author, which the caller's process holds. A global set
;; around the tool call was shared by every lane: two parallel calls left it
;; set, and then the user's own M-x restart-daemon read as an agent's call.
(define (llm-tool-buffer)
  (let ((a (current-edit-author)))
    (and (string? a) (string-prefix? "agent:" a)
         (let ((buf (agent-buf (substring a 6 (string-length a)))))
           (and buf (buffer-exists? buf) buf)))))

;; retired: a package outside the repo may still read it
(define *llm-tool-buffer* #f)

;; EFFECTS is the tool's side-effect declaration for the permission
;; policy: a list with one level (pure, read, write, destroy) plus
;; modifiers (external, execute, spend, display). The catalog entry carries it,
;; and permit? reads it from there.
(define (define-tool! name description params handler &optional effects)
  (set! *llm-tools* (alist-put *llm-tools* name (list 'description description 'params params 'handler handler
                           'effects (or effects '(unknown)))))
  (if effects
      (catalog-register! 'tool name description 'effects effects)
      (catalog-register! 'tool name description))
  name)

;; A tool can belong to an MCP server of its own instead of compos. The
;; editor still serves it, but the hub lists that server apart, and a chat
;; holds it only through a preset, as it holds any other server.
(define *tool-servers* '())

(define (tool-server! tool server)
  (set! *tool-servers* (alist-put *tool-servers* tool server))
  server)

(define (tool-server tool)
  (let ((e (assq tool *tool-servers*)))
    (if e (cadr e) 'compos)))

;; the servers the editor serves besides compos
(define (tool-servers)
  (reverse (fold (lambda (acc e) (if (member (cadr e) acc) acc (cons (cadr e) acc)))
                 '() *tool-servers*)))

;; the tools SERVER serves; compos when SERVER is #f
(define (llm-tool-specs &optional server)
  (let ((server (cond ((not server) 'compos)
                      ((string? server) (string->symbol server))
                      (else server))))
    (map (lambda (t)
           (list (symbol->string (car t))
                 (plist-get (cadr t) 'description)
                 (plist-get (cadr t) 'params)
                 (plist-get (cadr t) 'effects)))
         (filter (lambda (t) (eq? (tool-server (car t)) server))
                 (reverse *llm-tools*)))))

;; tool-call-hook is the one seam that can still say no. Each function on
;; it gets (NAME ARGS) and answers #f to stay out of the way; the first
;; that answers anything else aborts the call and its answer becomes the
;; result the model reads. A veto is a return value, never an exception,
;; so the refusal reaches the model as an ordinary tool result and the
;; turn carries on. The permission policy gates whether a call may run at
;; all; this gates what a call that is allowed to run may contain.
;; the argument names ARGS gives that the tool does not take. A model that
;; calls a tool before it reads the schema guesses a name (query for code),
;; and the handler then runs on nothing: the reader crashes, or apropos
;; answers the whole catalog.
(define (llm-tool--stray-keys params args)
  (let ((known (map car params)))
    (let loop ((a (if (list? args) args '())) (out '()))
      (if (or (null? a) (null? (cdr a)))
          (reverse out)
          (loop (cddr a)
                (if (and (symbol? (car a)) (not (memq (car a) known)))
                    (cons (car a) out)
                    out))))))

(define (llm-tool--missing-keys params args)
  ;; a param without 'optional is required; a key whose value is the
  ;; JSON null (json-parse gives #f) counts as missing
  (let loop ((ps params) (out '()))
    (if (null? ps)
        (reverse out)
        (loop (cdr ps)
              (if (or (memq 'optional (cdar ps))
                      (let ((v (plist-get (if (list? args) args '()) (caar ps))))
                        v))
                  out
                  (cons (caar ps) out))))))

(define (llm-tool--arg-error name params stray missing args)
  ;; one line: the real arguments, and what the call sent
  (let* ((names (lambda (ps) (string-join (map (lambda (p) (symbol->string (car p))) ps) ", ")))
         (req (filter (lambda (p) (not (memq 'optional (cdr p)))) params))
         (opt (filter (lambda (p) (memq 'optional (cdr p))) params))
         (sent (let loop ((a (if (list? args) args '())) (out '()))
                 (if (or (null? a) (null? (cdr a)))
                     (reverse out)
                     (loop (cddr a) (if (symbol? (car a)) (cons (symbol->string (car a)) out) out))))))
    (string-append "error: " name " takes {" (names req) "}"
                   (if (pair? opt) (string-append ", optionally {" (names opt) "}") "")
                   "; you sent {" (string-join sent ", ") "}"
                   (if (pair? missing)
                       (string-append ", missing " (string-join (map symbol->string missing) ", "))
                       "")
                   ". Send the call again with those argument names.")))

(define (llm-tool-call name args)
  (let ((veto (run-hook-with-args-until-success 'tool-call-hook name args)))
    (if veto
        (if (string? veto) veto (value->string veto))
        (let* ((t (assoc (string->symbol name) *llm-tools*))
               (params (and t (or (plist-get (cadr t) 'params) '())))
               (stray (if (and t (pair? params) (list? params)) (llm-tool--stray-keys params args) '()))
               (missing (if (and t (list? params)) (llm-tool--missing-keys params args) '())))
          (cond ((not t) (string-append "no such tool: " name))
                ((or (pair? stray) (pair? missing))
                 (llm-tool--arg-error name params stray missing args))
                (else ((plist-get (cadr t) 'handler) args)))))))

(define (llm-tool-read-only? name)
  (let* ((tool (assoc (string->symbol name) *llm-tools*))
         (effects (and tool (plist-get (cadr tool) 'effects))))
    (and (pair? effects) (member (car effects) '(pure read)) #t)))

(define (llm-with-tools prompt handler)
  (llm-tools prompt
    (if (boundp (quote compos-direct-prompt-parts))
        (prompt-parts-text (compos-direct-prompt-parts))
        *llm-system*)
    (llm-tool-specs) llm-tool-call handler))

;; embark for the model: the same target/action table C-. uses. The
;; editor context names the target ids; act runs the verb on one.
(define-tool! 'act
  (string-append
    "Run an editor action on a target. The editor context names targets "
    "(e.g. an email's notmuch thread id). type: the target type, e.g. "
    "\"email\". id: the target id (an email's thread id, without the "
    "thread: prefix). action: one of the type's verbs — email: archive, "
    "trash, unread, mark, read, reply.")
  (list (list 'type "string" "target type, e.g. email")
        (list 'id "string" "target id")
        (list 'action "string" "the verb to run"))
  (lambda (args)
    (let* ((type (string->symbol (plist-get args 'type)))
           (raw (plist-get args 'id))
           (id (if (string-prefix? "thread:" raw)
                   (substring raw 7 (string-length raw))
                   raw))
           (a (assoc (plist-get args 'action) (actions-for type))))
      ;; the action's own return is the report — a hardcoded "done" here
      ;; would mean this tool call, whatever the action actually did
      (if a
          ((cadr a) id)
          (string-append "no such action; " (symbol->string type) " has: "
                         (string-join (map car (actions-for type)) ", ")))))
  '(write external))

;;; --- the built-in toolbox ----------------------------------------------------
;;; One tool is viable only because failure is instructive: a model that
;;; guesses `buffer-insert` gets back the nearest real names with their
;;; signatures instead of six blind retries.

(domain! 'chat)
(effects! '(read))

;; Agent backends intercept this tool before Scheme dispatch. The fallback
;; explains a bad call path instead of pretending that a question was shown.
(define-tool! 'ask
  (string-append
    "Ask the user one branching question and wait for the answer. Use this "
    "when their choice changes what you will do. answers can contain any "
    "number of concise labels. The user can also type a different answer.")
  (json-encode
    (list 'type "object"
          'properties
          (list 'question (list 'type "string"
                                'description "The question shown in the chat")
                'answers (list 'type "array"
                               'description "Any number of answer labels"
                               'items (list 'type "string")))
          'required (list "question" "answers")))
  (lambda (args)
    "error: ask must run through an agent thread")
  '(pure))

;; the builtin: an interpreted distance held the caller's lane for
;; seconds while a suggestion ranked the whole public api
(define (tool--edit-distance a b)
  (string-edit-distance a b))

;; nearest public-api entries: edit distance <= 2 first, shared prefix after
(define (tool--suggest name)
  (let* ((scored (map (lambda (e) (list (tool--edit-distance name (car e)) e))
                      (public-api)))
         (pick (lambda (d)
                 (map cadr (filter (lambda (s) (equal? (car s) d)) scored))))
         (prefix (filter (lambda (e)
                           (and (> (string-length name) 3)
                                (or (string-prefix? name (car e))
                                    (string-prefix? (car e) name))
                                (> (tool--edit-distance name (car e)) 2)))
                         (public-api))))
    (take (append (pick 0) (pick 1) (pick 2) prefix) 3)))

;; a suggestion shows the SIGNATURE, not just the name: the point of
;; "did you mean" is that the next call works, and the arguments are half
;; of that
(define (tool--format-suggestions entries)
  (string-join (map (lambda (e)
                      (string-append "\n  " (nth 2 e) " — " (cadr e)))
                    entries)
               ""))

;; A near miss is the slip an agent makes most: the name without its !
;; or ?, or a plural. The fix is never applied for the caller: chat-stable-id
;; and chat-stable-id! differ in effects, and a call that writes must be the
;; caller's own choice. So the hint names the one real name and says how
;; it differs, and the caller sends the call again.
(define (tool--near-variants name)
  (let* ((n (string-length name))
         (end (and (> n 1) (substring name (- n 1) n)))
         (stem (if (member end '("!" "?")) (substring name 0 (- n 1)) name))
         (single (and (> (string-length stem) 2) (string-suffix? "s" stem)
                      (substring stem 0 (- (string-length stem) 1)))))
    (reverse
      (fold (lambda (acc c)
              (if (or (not c) (equal? c name) (member c acc)) acc (cons c acc)))
            '()
            (list (string-append stem "!") (string-append stem "?") stem
                  (string-append stem "s") single
                  (and single (string-append single "!"))
                  (and single (string-append single "?")))))))

(define (tool--near-miss name)
  "the one bound procedure NAME misses by a ! or ? or a plural, else #f"
  (let ((hits (filter (lambda (c)
                        (let ((s (string->symbol c)))
                          (and (boundp s) (procedure? (symbol-value s)))))
                      (tool--near-variants name))))
    (and (= (length hits) 1) (car hits))))

(define (tool--near-miss-text name hit)
  (string-append "\n" name " is not a name; " hit " is. It differs only by "
                 (cond ((string-suffix? "!" hit) "the ! at the end")
                       ((string-suffix? "?" hit) "the ? at the end")
                       ((or (string-suffix? "!" name) (string-suffix? "?" name)) "the mark at the end")
                       (else "the plural"))
                 ". Send the call again with " hit "."))

;; the feedback that makes one-tool work: name the real API on a miss
(define (tool--error-hint msg code)
  (cond
    ;; a daemon fault is not in the caller's code: say so, and name the way out
    ((re-match? "daemon fault" msg)
     "\nThe fault is in the daemon, not in your code. Do not call this primitive again in this turn. Get the result with another function, or tell the user what is blocked. The daemon log has the fault, and self-healing files it.")
    ((re-match? "unbound variable: " msg)
     (let* ((name (string-trim (car (reverse (string-split msg "unbound variable: ")))))
            (hits (tool--suggest name)))
       (string-append
         (let ((near (tool--near-miss name)))
           (if near (tool--near-miss-text name near) ""))
         (if (null? hits)
             "\nNo close public-api match — search with (apropos \"words\") before retrying."
             (string-append "\nunbound: " name " — did you mean:"
                            (tool--format-suggestions hits))))))
    ;; a builtin fed the wrong arguments names itself before the colon
    ((re-match? "no function clause matching" msg)
     (let* ((name (car (string-split msg ":")))
            (hits (tool--suggest name)))
       (if (null? hits)
           ""
           (string-append "\nbad arguments to " name " — check:"
                          (tool--format-suggestions hits)))))
    ((re-match? "arity mismatch" msg)
     ;; a userland lambda's arity error carries no name: surface
     ;; signatures for every public name the code mentions
     (let ((named (filter (lambda (e) (string-contains? code (car e)))
                          (public-api))))
       (if (null? named)
           ""
           (string-append "\ncheck the signatures:"
                          (tool--format-suggestions (take named 5))))))
    (else "")))

;; Scratch globals. A (define helper ...) in an agent's eval stayed bound for
;; the life of the daemon: 7 MB of audit--* rows outlived the chats that made
;; them. A name an eval binds that was free before is that chat's scratch. It
;; lives while the chat does, the newest tool--scratch-limit names of it, and
;; is unbound once the chat is gone. A name a package defines is never touched.
(define tool--scratch-limit 64)
(define *tool--scratch-globals* '())

;; the names CODE writes as (define NAME or (define (NAME, at any depth
(define (tool--defined-names code)
  (map (lambda (p)
         (cadr (re-match "^\\(define\\s+\\(?([^\\s()]+)" (substring-bytes code (car p) (cadr p)))))
       (re-find* "\\(define\\s+\\(?[^\\s()]+" code)))

;; the names CODE defines that have no global binding yet
(define (tool--free-names code)
  (let loop ((ns (tool--defined-names code)) (acc '()))
    (cond ((null? ns) (reverse acc))
          ((or (member (car ns) acc) (boundp (string->symbol (car ns)))) (loop (cdr ns) acc))
          (else (loop (cdr ns) (cons (car ns) acc))))))

(define (tool--unbind-scratch! names)
  (for-each (lambda (n)
              (let ((s (string->symbol n)))
                (when (and (boundp s) (not (symbol-file s))) (unbind-global! s))))
            names))

;; CHAT's eval bound FRESH: keep its newest names, drop the rest, and drop
;; every name of a chat that is gone
(define (tool--note-scratch! chat fresh)
  (let ((bound (filter (lambda (n) (boundp (string->symbol n))) fresh))
        (gone (filter (lambda (e) (not (buffer-exists? (car e)))) *tool--scratch-globals*)))
    (unless (and (null? bound) (null? gone))
      (let* ((live (remove (lambda (e) (member e gone)) *tool--scratch-globals*))
             (old (let ((e (assoc chat live))) (if e (cdr e) '())))
             (names (append bound (remove (lambda (n) (member n bound)) old)))
             (keep (take-n names tool--scratch-limit)))
        (for-each (lambda (e) (tool--unbind-scratch! (cdr e))) gone)
        (tool--unbind-scratch! (list-tail names (length keep)))
        (set! *tool--scratch-globals*
              (if (null? keep)
                  (alist-delete live chat)
                  (cons (cons chat keep) (alist-delete live chat))))))))

(define-tool! 'eval-scheme
  "Evaluate Scheme in the live editor session. Full editor API: buffers, windows, faces, modes, customize. NOT Emacs Lisp — verify unfamiliar names with apropos first. Returns the printed value; on an unbound name the error suggests the nearest real API. Evaluation runs with this chat as the logical current buffer, so switch-to-buffer! retargets that context and changes no window; to change or observe the frame's real windows, wrap the code in (with-frame-windows (lambda () ...))."
  (list (list 'code "string" "Scheme source to evaluate"))
  (lambda (args)
    (let* ((code (plist-get args 'code))
           (chat (current-buffer))
           (fresh (tool--free-names code))
           ;; A tool has a logical current buffer, never a claim on the
           ;; user's selected window. Inside this binding switch-to-buffer!
           ;; retargets subsequent point-relative operations without display.
           (r (with-current-buffer chat
                (lambda ()
                  (if (boundp 'decide-with-payload)
                      (decide-with-payload code (lambda () (eval-string-safe code)))
                      (eval-string-safe code))))))
      (tool--note-scratch! chat fresh)
      (if (equal? (car r) 'ok)
          (value->string (cadr r))
          (string-append "error: " (cadr r) (tool--error-hint (cadr r) code)))))
  ;; arbitrary code: the payload decides what it does, the policy scans it
  '(write execute))

;; eval-scheme is a write, so a round that holds one runs alone, and Claude
;; Code serializes it before the proxy sees it. eval-scheme-read declares
;; (read) and runs only code whose every name is declared pure or read, so
;; a round of them runs together. It reads the payload before it runs any of
;; it: a name it cannot vouch for refuses the whole call.
(define *eval-read-forms*
  '(quote if begin let let* and or cond when unless lambda else))

;; Uncatalogued builtins that only compute. with-current-buffer is declared
;; a write for what its thunk does, and the thunk is checked here.
(define *eval-read-builtins*
  '(car cdr cons list append reverse length list-ref cadr cddr caddr cadddr cdddr caar cdar
    map filter remove for-each fold any every assoc assq member memq sort iota take
    not null? pair? string? symbol? number? procedure? equal? eq?
    + - * / = < > <= >= min max abs
    string-append substring string-length string-index string-contains?
    string-prefix? string-suffix? string-split string-join string-trim
    string-downcase string-upcase string=? symbol->string string->symbol
    number->string string->number value->string plist-get json-parse
    split-lines first-line with-current-buffer list-tail list-head apply
    string<? string>? string<=? string>=? string-ci=? string-ci<? string-ci>?
    string-ci<=? string-ci>=? char=? char<? char>? char<=? char>=? char-ci=?
    char-ci<? char-ci>? char? char->integer integer->char char-upcase
    char-downcase char-foldcase char-alphabetic? char-numeric? char-whitespace?
    char-upper-case? char-lower-case? digit-value string->list list->string
    string-copy string-ref make-string string-foldcase string->vector
    vector->string string-map string-for-each vector vector? make-vector
    list->vector vector->list vector-copy list-copy vector-ref vector-length
    vector-append vector-map vector-for-each boolean? boolean=? symbol=?
    exact inexact exact->inexact inexact->exact))

(define (eval-read--items x)
  "the elements of the form X, a dotted tail last: (a b . c) gives (a b c)"
  (cond ((pair? x) (cons (car x) (eval-read--items (cdr x))))
        ((null? x) '())
        (else (list x))))

(define (eval-read--names x)
  "every symbol in the read payload X, quoted data left out"
  (cond ((symbol? x) (list x))
        ((not (pair? x)) '())
        ((equal? (car x) 'quote) '())
        (else (apply append (map eval-read--names (eval-read--items x))))))

(define (eval-read--params p)
  (cond ((symbol? p) (list p))
        ((pair? p) (filter symbol? (eval-read--items p)))
        (else '())))

(define (eval-read--binders x)
  "every name a lambda or a let in the read payload X binds"
  (cond ((not (pair? x)) '())
        ((equal? (car x) 'quote) '())
        ((and (equal? (car x) 'lambda) (pair? (cdr x)))
         (append (eval-read--params (cadr x))
                 (apply append (map eval-read--binders (eval-read--items (cddr x))))))
        ((and (member (car x) '(let let*)) (pair? (cdr x)))
         (let* ((named (symbol? (cadr x)))
                (bindings (if named (and (pair? (cddr x)) (caddr x)) (cadr x))))
           (append (if named (list (cadr x)) '())
                   (if (pair? bindings)
                       (map (lambda (b) (if (pair? b) (car b) b)) bindings)
                       '())
                   (apply append (map eval-read--binders (eval-read--items (cdr x)))))))
        (else (apply append (map eval-read--binders (eval-read--items x))))))

(define (eval-read--effects names)
  "(NAME EFFECTS) for each of NAMES the catalog declares, in one pass;
a command's stamp is the stamp of the procedure it binds"
  (let loop ((es (catalog--entries)) (out '()))
    (if (null? es)
        out
        (let ((e (car es)))
          (loop (cdr es)
                (if (and (member (plist-get e 'kind) '("function" "command"))
                         (member (plist-get e 'name) names)
                         (not (assoc (plist-get e 'name) out)))
                    (cons (list (plist-get e 'name) (plist-get e 'effects)) out)
                    out))))))

(define (eval-read--reads? effects)
  (and (pair? effects)
       (null? (remove (lambda (f) (member f '("pure" "read" "external"))) effects))))

(define (eval-read--route name)
  "how NAME runs: here when it reads, else the eval-scheme route"
  (let ((e (assoc name (eval-read--effects (list name)))))
    (if (eval-read--reads? (and e (cadr e)))
        "it reads, so send it here"
        (string-append "it is not declared read ("
                       (let ((s (and e (cadr e)))) (if (pair? s) (string-join s " ") "no stamp"))
                       "), so run it with eval-scheme"))))

;; The unbound refusal answers the way eval-scheme's error does: the one
;; near miss first, then the closest public names, each with its route.
(define (eval-read--unbound-text name)
  (let ((near (tool--near-miss name))
        (hits (tool--suggest name)))
    (string-append
      name " is unbound."
      (if near
          (string-append (tool--near-miss-text name near) " Note: " (eval-read--route near) ".")
          "")
      (if (null? hits)
          " Find the real name with (apropos \"words\"). If it is syntax, eval-scheme-read does not allow it: run the code with eval-scheme."
          (string-append "\nclosest names:"
                         (string-join (map (lambda (e)
                                   (string-append "\n  " (nth 2 e) " — " (cadr e)
                                                  " [" (eval-read--route (car e)) "]"))
                                 hits)
                            ""))))))

;; The name scan sees every name the code writes, but not a procedure the
;; code computes. A call whose procedure is an expression, a local, or the
;; procedure argument of apply, map and the like could run a write the
;; scan never saw, so the callee must be a global name or a lambda written
;; here. A named let's name is a lambda written here too.
(define *eval-read-proc-args*
  '((apply 1) (map 1) (for-each 1) (filter 1) (remove 1) (fold 1)
    (vector-map 1) (vector-for-each 1) (string-map 1) (string-for-each 1)
    (with-current-buffer 2)))

(define (eval-read--callee-ok? x locals)
  (or (and (symbol? x) (not (member x locals)))
      (and (pair? x) (equal? (car x) 'lambda))))

(define (eval-read--computed-call x locals)
  "the first call in the read payload X whose procedure the scan cannot see, or #f"
  (let ((walk (lambda (xs) (any (lambda (e) (eval-read--computed-call e locals)) xs))))
    (cond ((not (pair? x)) #f)
          ((equal? (car x) 'quote) #f)
          ((equal? (car x) 'lambda)
           (and (pair? (cdr x)) (walk (eval-read--items (cddr x)))))
          ((and (member (car x) '(let let*)) (pair? (cdr x)))
           (let* ((named (symbol? (cadr x)))
                  (bindings (if named (and (pair? (cddr x)) (caddr x)) (cadr x)))
                  (body (if named (cdddr x) (cddr x))))
             (or (walk (map (lambda (b) (if (pair? b) (cadr b) b))
                            (filter pair? (if (pair? bindings) bindings '()))))
                 (walk (eval-read--items body)))))
          ((equal? (car x) 'cond)
           (any (lambda (c) (and (pair? c) (walk (eval-read--items c))))
                (eval-read--items (cdr x))))
          ((not (eval-read--callee-ok? (car x) locals)) x)
          (else
           (let ((at (assoc (car x) *eval-read-proc-args*))
                 (args (eval-read--items (cdr x))))
             (if (and at (> (length args) (- (cadr at) 1))
                      (not (eval-read--callee-ok? (list-ref args (- (cadr at) 1)) locals)))
                 x
                 (walk (eval-read--items x))))))))

(define (eval-read--let-bindings x)
  "(NAME VALUE) for every let and let* binding in the read payload X"
  (cond ((not (pair? x)) '())
        ((equal? (car x) 'quote) '())
        (else
         (append
           (if (and (member (car x) '(let let*)) (pair? (cdr x)))
               (let* ((named (symbol? (cadr x)))
                      (bindings (if named (and (pair? (cddr x)) (caddr x)) (cadr x))))
                 (map (lambda (b) (list (car b) (if (pair? (cdr b)) (cadr b) #f)))
                      (filter (lambda (b) (and (pair? b) (symbol? (car b))))
                              (if (pair? bindings) bindings '()))))
               '())
           (apply append (map eval-read--let-bindings (eval-read--items x)))))))

(define (eval-read--lambda-params x)
  "every lambda parameter in the read payload X"
  (cond ((not (pair? x)) '())
        ((equal? (car x) 'quote) '())
        (else
         (append
           (if (and (equal? (car x) 'lambda) (pair? (cdr x))) (eval-read--params (cadr x)) '())
           (apply append (map eval-read--lambda-params (eval-read--items x)))))))

;; A local may be called when the gate sees what it holds: a lambda written
;; here (its body is walked like any code) or a name the gate allows. A
;; parameter, or a local bound to a call result or data, may hold anything.
;; A named let's name is a lambda written here. The scan is flat: a name
;; bound both ways anywhere counts as unsafe.
(define (eval-read--unsafe-locals forms)
  (let ((binds (eval-read--let-bindings forms))
        (params (eval-read--lambda-params forms)))
    (let loop ((unsafe params))
      (let ((next (append params
                          (map car (filter (lambda (b) (not (eval-read--callee-ok? (cadr b) unsafe)))
                                           binds)))))
        (if (= (length next) (length unsafe)) unsafe (loop next))))))

(define (eval-read--first-computed forms locals)
  (let ((unsafe (eval-read--unsafe-locals forms)))
    (any (lambda (f) (eval-read--computed-call f unsafe)) forms)))

(define (eval-read-refusal code &optional on-unstamped)
  "#f when CODE only reads, else why not; ON-UNSTAMPED gets a name the catalog has no effects for and answers a task id"
  (let ((forms (ignore-errors (lambda () (scheme-read code)))))
    (if (not (pair? forms))
        "the code does not read"
        (let* ((locals (remove (lambda (s) (member s '(define set!)))
                               (eval-read--binders forms)))
               (globals (filter (lambda (s)
                                  (not (or (member s *eval-read-forms*)
                                           (member s *eval-read-builtins*)
                                           (member s locals))))
                                (eval-read--names forms)))
               (unbound (filter (lambda (s) (not (boundp s))) globals))
               (fns (filter (lambda (s) (and (boundp s) (procedure? (symbol-value s)))) globals))
               (effects (eval-read--effects (map symbol->string fns)))
               (writes (filter (lambda (s)
                                 (not (eval-read--reads?
                                        (let ((e (assoc (symbol->string s) effects)))
                                          (and e (cadr e))))))
                               fns)))
          (cond ((pair? unbound)
                 (eval-read--unbound-text (symbol->string (car unbound))))
                ((eval-read--first-computed forms locals)
                 (string-append "eval-scheme-read cannot see which procedure "
                                (value->string (eval-read--first-computed forms locals))
                                " calls: call a function by its global name or a lambda written here, or run it with eval-scheme"))
                ((pair? writes)
                 (let* ((n (symbol->string (car writes)))
                        (e (assoc n effects))
                        (stamp (and e (cadr e))))
                   (cond
                     ((string-contains? n "--")
                      (string-append n " is private to its package and declares no effects"))
                     ((or (not (pair? stamp)) (member "unknown" stamp))
                       (let ((id (and on-unstamped (on-unstamped n))))
                         (string-append n " has no effects stamp"
                                        (if id (string-append " (filed " id " to stamp it)") ""))))
                     (else (string-append n " is not declared pure or read")))))
                (else #f))))))

;; A function with no stamp is a gap, not a verdict: file it once for
;; self-healing to stamp, and answer the task's id. A closed task keeps its
;; source for ever, so a second gap after one was closed gets a fresh source.
(define (eval-read--file-unstamped! name)
  (let* ((src (string-append "compos:unstamped " name))
         (open (todo-list (list 'source src))))
    (if (pair? open)
        (plist-get (car open) 'id)
        (let* ((all (todo-list (list 'all #t 'source src)))
               (src (if (pair? all) (string-append src " #" (number->string (length all))) src))
               (healing? (boundp 'self-healing-project))
               (chat? (and healing? (< (self-healing--running) self-healing-max-chats)))
               (id (todo-create (string-append "Stamp the effects of " name)
                     (append
                       (list 'project (if healing? self-healing-project "compos")
                             'state (if chat? "todo" "inbox")
                             'tags "self-healing"
                             'source src
                             'notes (string-append "eval-scheme-read refused " name
                                      " because the catalog declares no effects for it. Find its definition and read what it does. Declare its effects where it is made public: an effects! line before its public!, or catalog-meta! after it when the stamp in force there is wrong for it alone, or a public! with effects! for a builtin that has none. Save, check (eval-read-refusal \"(" name " ...)\") no longer names it, then close the task."))
                       (list 'group (group-ensure-record! (if healing? self-healing-group "compos")))))))
          (when chat? (todo-assign-chat! id self-healing-group))
          id))))

(define-tool! 'eval-scheme-read
  "Evaluate read-only Scheme in the live editor: buffer-text, code-read, markdown-read, outlines, lookups. Several in one turn run at the same time; eval-scheme always runs alone. Every name the code uses must be declared pure or read, and nothing may define or set!. Anything else is refused with the name that failed; run that code with eval-scheme."
  (list (list 'code "string" "Scheme source that only reads"))
  (lambda (args)
    (let* ((code (or (plist-get args 'code) ""))
           (why (eval-read-refusal code eval-read--file-unstamped!)))
      (if why
          (string-append "refused: " why
                         (if (string-contains? why " is unbound.") "" ". Use eval-scheme for this code."))
          (let ((r (with-current-buffer (current-buffer)
                     (lambda ()
                       (if (boundp 'decide-with-payload)
                           (decide-with-payload code (lambda () (eval-string-safe code)))
                           (eval-string-safe code))))))
            (if (equal? (car r) 'ok)
                (value->string (cadr r))
                (string-append "error: " (cadr r) (tool--error-hint (cadr r) code)))))))
  '(read))

;; Emacs-grade introspection: most of the editor is userland Scheme, and
;; closures carry their AST — so a function's real source is one call away.
(define (describe-function name)
  (cond ((boundp name)
         ;; a builtin has no Scheme source, but it has a one-line doc
         (let ((src (function-source (symbol-value name)))
               (doc (primitive-doc name)))
           (if doc (string-append doc "\n" src) src)))
        ((command-fn name)
         (string-append "M-x command:\n" (function-source (command-fn name))))
        (else (string-append "no function or command named "
                             (symbol->string name)))))
(public! 'llm-tool-buffer "(llm-tool-buffer) — the chat whose agent makes the current call, by the edit author; #f for a person")
(catalog-meta! 'function "llm-tool-buffer" 'domain 'chat 'effects '(read))
(public! 'describe-function "(describe-function 'NAME) — the Scheme source of a function or M-x command; a builtin gives its one-line doc")
(public! 'global-names "(global-names) — every globally bound name, sorted; a builtin")
(catalog-meta! 'function "describe-function" 'domain 'discovery 'effects '(read))
(catalog-meta! 'function "global-names" 'domain 'discovery 'effects '(read))
;; reads the catalog's stamps; ON-UNSTAMPED is the caller's own effect
(public! 'eval-read-refusal "(eval-read-refusal CODE [ON-UNSTAMPED]) — #f when CODE only reads, else why eval-scheme-read refuses it")
(catalog-meta! 'function "eval-read-refusal" 'domain 'discovery 'effects '(read))

(define-tool! 'describe-function
  "Read a function's actual implementation. Userland functions and M-x commands return their full Scheme source (most of the editor — dired, org, chat, modes — is userland); builtins are Elixir and return only a marker. Use it to understand how something works before changing it."
  (list (list 'name "string" "Function or command name, e.g. chat-send or face-remap!"))
  (lambda (args)
    (describe-function (string->symbol (plist-get args 'name))))
  '(read))

;;; --- apropos: one search over everything ---------------------------------------
;;; The first question an agent asks is "what can I call". Four registries
;;; held the answer and nothing searched across them: the public API, the
;;; M-x commands and their docstrings, the keybindings, and the
;;; defcustoms. The old apropos-api matched names only — never doc text —
;;; so "how do I split a window" found nothing while split-window! sat
;;; there with a doc saying exactly that.
;;;
;;; Matching is hybrid. Literal word-AND hits rank first. OpenAI embeddings
;;; add semantic recall when a key is configured. A query that finds nothing
;;; falls back to edit distance, so a near-miss on a name still lands.

;; catalog-entry walks the whole catalog, and apropos enriches every hit
;; through it. The empty query hits everything: about 1300 hits across a
;; 1275 entry catalog is 1.6 million walks, and the search held the :ui
;; lane for nine seconds. Build one index per search instead.
;;
;; This Scheme has no hash table, so the index buckets the catalog by the
;; first character of the name. A bucket holds tens of entries where the
;; catalog holds thousands, and a lookup reads one bucket.

;; A component answers to its qualified name, and the bucket must still
;; find it: "ui/card" and "card" both bucket under "c".
;; Building the index costs more than a narrow search does: 245ms against
;; a 1275 entry catalog, paid on every call. The catalog only changes when
;; a package registers something, so keep the index and rebuild it when
;; the generation moves.
;;
;; The index, rows and sources are frozen, not globals: a global is copied
;; out of the environment table on every read, 9 MB a search, and the three
;; held 25 MB of it. A frozen value is read in place. Its record carries this
;; environment's token, so another Session, or this file reloaded, never reads
;; a value it did not build.
(define *apropos--frozen-token* (list 'apropos (monotonic-ms) (random 1000000000)))
;; frozen, frozen-keys and frozen-put! are builtins with no catalog entry of
;; their own, so catalog-meta! alone stamps nothing: public! makes the entry.
(public! 'frozen "(frozen KEY [DEFAULT]) — the value frozen-put! last kept under KEY, read in place without a copy; DEFAULT (#f) when there is none.")
(catalog-meta! 'function "frozen" 'domain 'system 'effects '(read))
(public! 'frozen-keys "(frozen-keys) — every KEY frozen-put! holds, with its size in words: a list of (KEY WORDS).")
(catalog-meta! 'function "frozen-keys" 'domain 'diagnostics 'effects '(read))
(public! 'frozen-put! "(frozen-put! KEY VALUE) — keep VALUE under KEY outside the environment table for zero-copy reads; #f erases it. Return VALUE. For read-mostly data only: each replacement scans every process.")
(catalog-meta! 'function "frozen-put!" 'domain 'system 'effects '(write))
(define *apropos--index-gen* -1)
(define *apropos--rows-gen* -1)

;; the value frozen under KEY for generation GEN, any generation when GEN is
;; #f; #f when this environment built none
(define (apropos--frozen key gen)
  (let ((r (frozen key)))
    (and (pair? r) (equal? (car r) *apropos--frozen-token*)
         (or (not gen) (equal? (cadr r) gen))
         (caddr r))))

(define (apropos--freeze! key gen value)
  (frozen-put! key (list *apropos--frozen-token* gen value))
  value)

(define (apropos--ensure-index! gen)
  (or (apropos--frozen 'apropos-index gen)
      (let ((index (apropos--index)))
        (apropos--freeze! 'apropos-index gen index)
        (set! *apropos--index-gen* gen)
        index)))

(define (apropos--index-cached)
  (or (apropos--frozen 'apropos-index (catalog-generation))
      (with-scheme-lock 'apropos-cache
        (lambda () (apropos--ensure-index! (catalog-generation))))))

;; Search used to rebuild names, docs, metadata plists, and lowercase strings
;; on every query. Publish those rows once for the catalog generation instead:
;; each query then performs only word checks and ranking over immutable data.
;;; The rows live in a SQLite file. A row is (TEXT HIT): the hit printed
;;; again in lower case for the word scan, and frozen in persistent_term the
;;; rows held 8 MB for the life of the daemon. In the file they hold none: a
;;; search reads only the rows that hold its words, in a few milliseconds,
;;; less than the scan of every row it replaces. Without the db package the
;;; rows stay a frozen list, as before, and every reader below takes either:
;;; ROWS is (apropos-sql DB GEN N) or the list.
(define *apropos--store* #f)

(define (apropos--sql? rows) (and (pair? rows) (eq? (car rows) 'apropos-sql)))
(define (apropos--sql-db rows) (nth 1 rows))
(define (apropos--sql-hit text) (car (scheme-read text)))

(define (apropos--store-db)
  (and (boundp 'sqlite-open!)
       (ignore-errors
         (lambda ()
           (sqlite-open! (string-append (compos-cache-dir) "/apropos-rows.db") "apropos-rows")))))

;; a column the filters read, as apropos--filter-match? reads it: a string,
;; or NULL, which no filter value equals
(define (apropos--col hit key)
  (let ((v (plist-get hit key))) (and (string? v) v)))

(define (apropos--effects-col hit)
  (let ((e (plist-get hit 'effects)))
    (string-append " " (string-join (filter string? (if (list? e) e '())) " ") " ")))

;; write ROWS into the file as the rows of GEN, and answer their handle. The
;; new rows go in beside the old and replace them in one transaction, so a
;; reader of the old ones never sees half a table.
(define (apropos--rows-store! gen rows)
  (let ((db (apropos--store-db)))
    (if (not db)
        (apropos--freeze! 'apropos-rows gen rows)
        (begin
          (db-query db "drop table if exists rows_new")
          (db-query db (string-append "create table rows_new (i integer primary key, text text not null, "
                                      "hit text not null, name text, kind text, package text, "
                                      "namespace text, domain text, effects text)"))
          (db-with-transaction db
            (lambda (tx)
              (let loop ((rs rows) (i 0))
                (when (pair? rs)
                  (let ((hit (cadr (car rs))))
                    (db-query tx "insert into rows_new values (?, ?, ?, ?, ?, ?, ?, ?, ?)"
                              (list i (car (car rs)) (format "~s" hit) (apropos--col hit 'name)
                                    (apropos--col hit 'kind) (apropos--col hit 'package)
                                    (apropos--col hit 'namespace) (apropos--col hit 'domain)
                                    (apropos--effects-col hit))))
                  (loop (cdr rs) (+ i 1))))))
          (db-with-transaction db
            (lambda (tx)
              (db-query tx "drop table if exists rows")
              (db-query tx "alter table rows_new rename to rows")))
          ;; the texts the vectors embed, while the hits are at hand
          (apropos--freeze! 'apropos-texts gen (map (lambda (r) (apropos--embedding-text (cadr r))) rows))
          (frozen-put! 'apropos-rows #f)
          (set! *apropos--store* (list 'apropos-sql db gen (length rows)))
          *apropos--store*))))

;; the rows of GEN when they are built, else #f
(define (apropos--rows-current gen)
  (let ((s *apropos--store*))
    (if (and s (equal? (nth 2 s) gen)) s (apropos--frozen 'apropos-rows gen))))

;; the rows that hold every word of WORDS, or with ALL? #f any of them, as (TEXT HIT)
(define (apropos--rows-matching rows words all?)
  (if (apropos--sql? rows)
      (let* ((where (cond ((pair? words)
                           (string-append " where "
                                          (string-join (map (lambda (w) "instr(text, ?) > 0") words)
                                                       (if all? " and " " or "))))
                          (all? "")
                          (else " where 0")))
             (r (db-query (apropos--sql-db rows) (string-append "select text, hit from rows" where " order by i") words)))
        (map (lambda (row) (list (car row) (apropos--sql-hit (cadr row)))) (db-rows r)))
      (filter (lambda (row)
                (if all?
                    (apropos--row-hit? row words)
                    (pair? (filter (lambda (w) (string-contains? (car row) w)) words))))
              rows)))

;; the rows that hold any word of WORDS, as (TEXT NAME I), without the hits:
;; a common word holds thousands, and reading a hit back costs more than
;; the scoring that drops most of them
(define (apropos--rows-named rows words)
  (if (apropos--sql? rows)
      (if (null? words)
          '()
          (db-rows (db-query (apropos--sql-db rows)
                             (string-append "select text, coalesce(name, ''), i from rows where "
                                            (string-join (map (lambda (w) "instr(text, ?) > 0") words) " or "))
                             words)))
      (let loop ((rs rows) (i 0) (acc '()))
        (if (null? rs)
            (reverse acc)
            (let* ((row (car rs)) (h (car row)))
              (loop (cdr rs) (+ i 1)
                    (if (pair? (filter (lambda (w) (string-contains? h w)) words))
                        (cons (list h (or (apropos--col (cadr row) 'name) "") i) acc)
                        acc)))))))

;; the hits at the row numbers IDXS, in that order
(define (apropos--rows-hits-at rows idxs)
  (cond ((null? idxs) '())
        ((apropos--sql? rows)
         (let ((by (db-rows (db-query (apropos--sql-db rows)
                                      (string-append "select i, hit from rows where i in ("
                                                     (string-join (map number->string idxs) ",") ")")))))
           (map (lambda (i) (let ((p (assoc i by))) (and p (apropos--sql-hit (cadr p))))) idxs)))
        (else (map (lambda (i) (cadr (list-ref rows i))) idxs))))

(define (apropos--rows-all-hits rows)
  (if (apropos--sql? rows)
      (map (lambda (row) (apropos--sql-hit (car row)))
           (db-rows (db-query (apropos--sql-db rows) "select hit from rows order by i")))
      (map cadr rows)))

;; one #t or #f for each row, in order: does its hit pass FILTERS; #t alone
;; when there are none, so every row is eligible
(define (apropos--rows-eligible rows filters)
  (cond
    ((null? filters) #t)
    ((apropos--sql? rows)
     (let* ((eq-cols (filter (lambda (c) (apropos--filter filters (car c)))
                             '((kind "kind") (package "package") (namespace "namespace") (domain "domain"))))
            (effect (apropos--filter filters 'effect))
            (exclude (apropos--filter filters 'exclude-effect))
            (clauses (append (map (lambda (c) (string-append (cadr c) " = ?")) eq-cols)
                             (if effect '("instr(effects, ?) > 0") '())
                             (if exclude '("instr(effects, ?) = 0") '())))
            (params (append (map (lambda (c) (catalog--string (apropos--filter filters (car c)))) eq-cols)
                            (if effect (list (string-append " " (catalog--string effect) " ")) '())
                            (if exclude (list (string-append " " (catalog--string exclude) " ")) '())))
            (ok (map car (db-rows (db-query (apropos--sql-db rows)
                                            (string-append "select i from rows where "
                                                           (if (null? clauses) "1" (string-join clauses " and "))
                                                           " order by i")
                                            params)))))
       (let loop ((i 0) (ok ok) (acc '()))
         (if (>= i (nth 3 rows))
             (reverse acc)
             (if (and (pair? ok) (= (car ok) i))
                 (loop (+ i 1) (cdr ok) (cons #t acc))
                 (loop (+ i 1) ok (cons #f acc)))))))
    (else (map (lambda (row) (apropos--filter-match? (cadr row) filters)) rows))))

;; the rows ROWS answer for GEN from now on: for a caller that knows a
;; catalog change left them as they were
(define (apropos--rows-rekey! rows gen)
  (if (apropos--sql? rows)
      (set! *apropos--store* (list 'apropos-sql (nth 1 rows) gen (nth 3 rows)))
      (apropos--freeze! 'apropos-rows gen rows)))

(define (apropos--rows-cached)
  (or (apropos--rows-current (catalog-generation))
      (with-scheme-lock 'apropos-cache
        (lambda ()
          (let ((gen (catalog-generation)))
            (or (apropos--rows-current gen)
                (let ((rows (apropos--rows (apropos--ensure-index! gen))))
                  (set! *apropos--rows-gen* gen)
                  (apropos--rows-store! gen rows))))))))

(define (apropos--bucket-key name)
  (let* ((n (catalog--string (or name "")))
         (cut (string-rindex n "/"))
         (base (if cut (substring n (+ cut 1) (string-length n)) n)))
    (if (equal? base "") "" (string-downcase (substring base 0 1)))))

(define (apropos--index)
  ;; Each row is (LOOKUP-KEY ENTRY) with the key already built, so a scan
  ;; compares one string where it used to walk two plists per entry. A
  ;; component answers to its qualified name as well, so it gets a row for
  ;; each name it answers to.
  ;; cons and reverse: appending to the accumulator once per entry copies
  ;; the list every time, and the build cost more than the walk it saves.
  (let* ((rows
           (reverse
             (fold
               (lambda (out e)
                 (let* ((kind (catalog--string (or (catalog--get e 'kind) "")))
                        (name (catalog--string (or (catalog--get e 'name) "")))
                        (qual (catalog--string (or (catalog--get e 'qualified-name) "")))
                        (enrichment (apropos--enrichment-of e))
                      (row (list (apropos--bucket-key name)
                                 (string-append kind " " name) enrichment)))
                   (if (or (equal? qual "") (equal? qual name))
                       (cons row out)
                       (cons (list (apropos--bucket-key qual)
                                   (string-append kind " " qual) enrichment)
                             (cons row out)))))
               '() (catalog))))
         (buckets (dedupe-names (map car rows))))
    (map (lambda (b)
           (list b (map cdr (filter (lambda (r) (equal? (car r) b)) rows))))
         buckets)))

;; the catalog entry for KIND and NAME, read from the index apropos built.
;; With no index it falls back to the linear walk, so a caller outside a
;; search keeps working.
(define (apropos--enrichment-of e)
  (let ((aliases (catalog--get e 'aliases)))
    (append
      (list 'qualified-name (catalog--get e 'qualified-name)
            'package (catalog--get e 'package)
            'namespace (catalog--get e 'namespace)
            'domain (catalog--get e 'domain)
            'effects (catalog--get e 'effects)
            'use (catalog--get e 'use))
      ;; the words people say for it: a command row is searched by its
      ;; enrichment, so without them "split editor" never found
      ;; split-window-right. Only a row that has some carries them.
      (if (and (string? aliases) (not (equal? aliases ""))) (list 'aliases aliases) '()))))

;; the six enrichment fields for KIND and NAME, already built when the
;; index holds them. With no index it reads the catalog and builds them,
;; so a caller outside a search keeps working.
(define (apropos--lookup index kind name)
  (if (not index)
      (let ((e (catalog-entry kind name)))
        (and e (apropos--enrichment-of e)))
      (let* ((want (string-append (catalog--string kind) " "
                                  (catalog--string name)))
             (cell (assoc (apropos--bucket-key (catalog--string name)) index)))
        (and cell
             (let loop ((rows (car (cdr cell))))
               (cond ((null? rows) #f)
                     ((equal? (car (car rows)) want) (car (cdr (car rows))))
                     (else (loop (cdr rows)))))))))

(define *apropos--stop-words*
  ;; Every word must appear for a literal hit, so a filler word is not
  ;; harmless here — it is the word that makes the right entry miss. A
  ;; directive carries pronouns the catalog will never contain.
  '("a" "an" "and" "current" "do" "for" "how" "i" "in" "it" "its"
    "me" "my" "of" "please" "that" "the" "this" "to" "us" "we"
    "with" "you" "your"))

(domain! 'discovery)
(effects! '(read))

(defcustom 'apropos-semantic-search #t
  "Use embeddings to add semantic apropos results when a backend in apropos-embedding-backends has a key."
  'group 'discovery)

(defcustom 'apropos-embedding-backends '(openrouter openai)
  "Backends semantic apropos tries in priority order: the first one with a key embeds. Setup sets it."
  'group 'discovery)

;; (BACKEND TITLE PROVIDER ENDPOINT MODEL). PROVIDER names the key for llm-key.
(define *apropos-embedding-backend-specs*
  '((openrouter "OpenRouter" "openrouter"
                "https://openrouter.ai/api/v1/embeddings" "openai/text-embedding-3-small")
    (openai "OpenAI" "openai"
            "https://api.openai.com/v1/embeddings" "text-embedding-3-small")
    ;; an Ollama server, on this machine or another (apropos-ollama-host,
    ;; which overrides the endpoint here): no provider, so it needs no key.
    ;; Qwen3 embeds a query best with an instruction before it, and a
    ;; document with none; the sixth field is that query instruction.
    (ollama "Ollama" #f
            "http://localhost:11434/v1/embeddings" "qwen3-embedding:0.6b"
            "Given a request to a text editor, find the editor command or function that does it")))

;; QUERY as the backend in use embeds it: with its instruction, when the
;; backend has one.
(defcustom 'apropos-ollama-host "http://localhost:11434"
  "The Ollama server the ollama embedding backend uses: this machine, or any machine on the network, as HOST, HOST:PORT or a URL."
  'group 'discovery)

(define (apropos-ollama-url)
  (let* ((h (string-trim (or apropos-ollama-host "")))
         (h (if (member h '("" "local")) "localhost" h))
         (h (if (string-contains? h "://") h (string-append "http://" h)))
         (h (re-replace "/+$" h ""))
         (rest (re-replace "^[A-Za-z]+://" h "")))
    (if (or (string-contains? rest ":") (string-contains? rest "/"))
        h
        (string-append h ":11434"))))

(define (apropos-ollama-host-name)
  (re-replace "[:/].*$" (re-replace "^[A-Za-z]+://" (apropos-ollama-url) "") ""))

(define (apropos-ollama-local?)
  (if (member (apropos-ollama-host-name) '("localhost" "127.0.0.1")) #t #f))

(define (apropos--embedding-query query)
  (let* ((b (apropos-embedding-backend))
         (spec (and b (assq (car b) *apropos-embedding-backend-specs*)))
         (instruct (and spec (> (length spec) 5) (list-ref spec 5))))
    (if instruct
        (string-append "Instruct: " instruct "\nQuery: " query)
        query)))

;; The key of backend SPEC: a local backend has no provider and answers
;; "local"; any other answers its provider's key, or #f.
(define (apropos-embedding-spec-key spec)
  (cond ((not spec) #f)
        ((not (list-ref spec 2)) "local")
        ((boundp (quote llm-key)) (llm-key (list-ref spec 2)))
        (else #f)))

(defcustom 'apropos-semantic-limit 24
  "The maximum semantic results that apropos reads from the embedding index."
  'group 'discovery)

;; The minimum cosine similarity for an apropos semantic result.
(define apropos-semantic-threshold 0.30)

(define (apropos--raw-words q)
  (filter
    (lambda (w) (not (equal? w "")))
    (string-split
      (string-join
        (string-split
          (string-join (string-split (string-downcase (string-trim q)) "_") " ")
          "/")
        " ")
      " ")))

(define (apropos--words q)
  (let* ((raw (apropos--raw-words q))
         (meaningful (filter (lambda (w) (not (member w *apropos--stop-words*))) raw)))
    ;; A stop-word-only query must not become the empty-query catalog listing.
    (if (pair? meaningful) meaningful raw)))

(define (apropos--hit? hay words)
  (let ((h (string-downcase hay)))
    (let loop ((ws words))
      (cond ((null? ws) #t)
            ((string-contains? h (car ws)) (loop (cdr ws)))
            (else #f)))))

(define (apropos--fn e words index)
  (and (apropos--hit? (string-append (car e) " " (nth 1 e) " " (nth 2 e) " "
                                     (symbol->string (nth 3 e)))
                      words)
       (apropos--enrich
         (list 'kind "function" 'name (car e) 'sig (nth 2 e)
               'doc (nth 1 e) 'domain (symbol->string (nth 3 e))
               'category (symbol->string (nth 3 e))) #f index)))

(define (apropos--command n words index)
  (let ((doc (command-doc n)))
    (and (apropos--hit? (string-append n " " doc) words)
         (apropos--enrich
           (list 'kind "command" 'name n 'doc doc
                 'key (let ((k (key-for-command n))) (if (equal? k "") #f k)))
           #f index))))

(define (apropos--key row words index)
  (and (apropos--hit? (string-append (car row) " " (nth 1 row)) words)
       (let ((cmd (apropos--lookup index 'command (nth 1 row))))
         (append (list 'kind "key" 'name (car row) 'runs (nth 1 row)
                       'domain "keys" 'effects
                       (if cmd (plist-get cmd 'effects) '("read")))
                 (if cmd
                     (list 'package (plist-get cmd 'package)
                           'namespace (plist-get cmd 'namespace))
                     '())))))

(define (apropos--var v words index)
  (let* ((rec (cadr v))
         (name (symbol->string (car v)))
         (doc (or (plist-get rec 'doc) "")))
    (and (apropos--hit? (string-append name " " doc) words)
         (apropos--enrich (list 'kind "variable" 'name name 'doc doc)
                          "setting" index))))

;; The sixth registry. car, string-append, regex-match, db-query and 450
;; more are Elixir, and the interpreter's own doc map was the only place
;; that knew them: apropos answered nothing for a name every caller can
;; already use. A primitive a Scheme declaration covers keeps that entry,
;; because a declaration states domain and effects and this cannot. The
;; rest say builtin, and say they do not know.
(define (apropos--primitive p words index)
  (let ((name (car p))
        (doc (nth 1 p)))
    (and (not (apropos--lookup index 'function name))
         (apropos--hit? (string-append name " " doc) words)
         (let ((parts (public--split doc)))
           (list 'kind "function" 'name name
                 'sig (or (car parts) (string-append "(" name ")"))
                 'doc (nth 1 parts)
                 'package "builtins"
                 'namespace "core"
                 'origin "builtin"
                 'domain "unknown"
                 'effects '("unknown")
                 'metadata-source "unknown")))))

(define (apropos--primitives words index)
  (apropos--compact
    (map (lambda (p) (apropos--primitive p words index)) (primitive-docs))))

(define (apropos--compact xs) (filter (lambda (x) x) xs))

(define (apropos--enrich hit &optional catalog-kind index)
  (let* ((kind (or catalog-kind (plist-get hit 'kind)))
         (name (or (and (equal? kind "component") (plist-get hit 'qualified-name))
                   (plist-get hit 'name) (plist-get hit 'task)))
         (e (and name (apropos--lookup index
                                       (string->symbol kind) name))))
    (if (not e) hit (append hit e))))

;; catalog-meta! accepts a symbol for domain and friends, so read every
;; field through catalog--string before appending it into the haystack
(define (apropos--catalog-field e key)
  (let ((v (catalog--get e key)))
    (if v (catalog--string v) "")))

;; a "note" is a design decision left in the catalog for the next
;; agent: no code behind it, just the words that answer the search
;; before someone rebuilds what was already decided
(define (apropos--catalog-entry e words)
  ;; A component, mode, note, fence kind or howto is searched by every word
  ;; it carries, its `use` expression too: the operation it calls is the
  ;; best name a task phrase can carry.
  (let ((kind (catalog--get e 'kind)))
    (and (member kind '("component" "mode" "note" "fence-kind" "howto"))
         (apropos--hit?
           (string-append (apropos--catalog-field e 'name) " "
                          (apropos--catalog-field e 'qualified-name) " "
                          (apropos--catalog-field e 'doc) " "
                          (apropos--catalog-field e 'package) " "
                          (apropos--catalog-field e 'namespace) " "
                          (apropos--catalog-field e 'domain) " "
                          (apropos--catalog-field e 'use) " "
                          (apropos--catalog-field e 'aliases) " "
                          (value->string (or (catalog--get e 'props) '())) " "
                          (value->string (or (catalog--get e 'example) '())))
           words)
         e)))

;; One row is (LOWERCASED-SEARCH-TEXT HIT). The original registry order is
;; retained because it is the stable fallback order after ranking buckets.
(define (apropos--rows index)
  ;; One row is (LOWERCASED-SEARCH-TEXT HIT). The original registry order is
  ;; kept, so ranking decides the answer and not the build order.
  (let ((hits
          (append
            (apropos--compact
              (map (lambda (e) (apropos--fn e '() index)) (public-api)))
            (apropos--compact
              (map (lambda (n) (apropos--command n '() index)) (command-names)))
            (apropos--compact
              (map (lambda (r) (apropos--key r '() index)) (global-keys)))
            (apropos--compact
              (map (lambda (v) (apropos--var v '() index)) *custom-vars*))
            (apropos--compact
              (map (lambda (e) (apropos--catalog-entry e '())) (catalog)))
            (apropos--primitives '() index))))
    (map (lambda (hit) (list (string-downcase (value->string hit)) hit)) hits)))

;; A row's text is lowercased once, when the rows are built, and so are the
;; query words. apropos--hit? lowercased every row again on every query,
;; which was two thirds of a search.
(define (apropos--row-hit? row words)
  (let ((h (car row)))
    (let loop ((ws words))
      (cond ((null? ws) #t)
            ((string-contains? h (car ws)) (loop (cdr ws)))
            (else #f)))))

;; The longest word is the rarest, so it goes first and most rows fail on
;; their first test.
(define (apropos--longest-first words)
  (map (lambda (p) (nth 2 p))
       (sort (let loop ((ws words) (i 0) (acc '()))
               (if (null? ws)
                   acc
                   (loop (cdr ws) (+ i 1)
                         (cons (list (- 0 (string-length (car ws))) i (car ws)) acc)))))))

(define (apropos--same-hit? a b)
  (and (equal? (plist-get a 'kind) (plist-get b 'kind))
       (equal? (or (plist-get a 'qualified-name) (plist-get a 'name) (plist-get a 'task))
               (or (plist-get b 'qualified-name) (plist-get b 'name) (plist-get b 'task)))))

(define (apropos--has-hit? hits hit)
  (pair? (filter (lambda (h) (apropos--same-hit? h hit)) hits)))

(define (apropos--name-query? query words)
  (and (= (length words) 1)
       (or (string-contains? query "-")
           (string-contains? query "!")
           (string-contains? query "?"))))

(define (apropos--name-suggestions query words index)
  (if (not (apropos--name-query? query words))
      '()
      (map (lambda (e)
             (apropos--enrich
               (list 'kind "function" 'name (car e) 'sig (nth 2 e) 'doc (nth 1 e)
                     'domain (symbol->string (nth 3 e))
                     'category (symbol->string (nth 3 e)) 'note "closest name")
               #f index))
           (tool--suggest (string-trim query)))))

(define (apropos--semantic-sources rows)
  (map (lambda (row) (car (cdr row))) rows))

(define (apropos--embedding-field hit key)
  (let ((value (plist-get hit key)))
    (if value (value->string value) "")))

(define (apropos--embedding-text hit)
  ;; What it does, in words, and nothing every row shares: a template around
  ;; each row made every vector alike, and "close this window" scored the
  ;; template, not "Delete the selected window". The name reads as words
  ;; (delete-window -> delete window); the aliases are the words people say
  ;; for it, which are rarely the words the identifier uses.
  (let* ((name (or (plist-get hit 'name) (plist-get hit 'task) ""))
         (words (string-trim
                  (fold (lambda (s sep) (string-join (string-split s sep) " "))
                        name '("-" "/" "_" "!" "?" "*"))))
         (text (lambda (key) (let ((v (plist-get hit key)))
                               (cond ((string? v) v) (v (value->string v)) (else "")))))
         (doc (text 'doc))
         (aliases (text 'aliases))
         ;; a key runs a command: "/" alone is no text to embed
         (runs (text 'runs)))
    (string-join (filter (lambda (s) (not (equal? (string-trim s) "")))
                         (list (if (equal? words "") name words) doc aliases runs))
                 ". ")))

;; The sources and their embedding texts change only when the catalog does.
;; Rebuilding 1800 strings on every query cost more than a second, and the
;; vectors they name are already on disk. Publish them once per generation,
;; the way the rows are published.
(define *apropos--sources-gen* -1)

;; Keep query embedding behind one seam. Tests replace it without a network
;; call, and the production path remains the cached embedding primitive.
(define *apropos--embedding-search* embedding-search)
(define *apropos--embedding-sync*
  ;; Hand the texts over 128 at a time. The index posts up to 256 in one
  ;; request, and a local Ollama answers that request but the sync of it
  ;; fails; 200 and fewer sync. The answer is the count embedded, or #f
  ;; when a part failed.
  (lambda (texts key)
    (let loop ((rest texts) (total 0))
      (if (null? rest)
          total
          (let* ((n (min 128 (length rest)))
                 (got (embedding-sync! (list-head rest n) key)))
            (if (number? got)
                (loop (list-tail rest n) (+ total got))
                #f))))))

;; Catalog declarations arrive one form at a time. Keep that registration
;; path local and cheap, then reconcile the durable vector index once after
;; the burst. A foreground query reads the last complete index and embeds only
;; its own text; it never repairs catalog vectors while an agent waits.
;; the catalog generation whose vectors the index has already gathered, so a
;; query can leave its texts at home
(define *apropos--prepared-gen* -1)

(define *apropos--embedding-sync-running* #f)
(define *apropos--embedding-sync-pending* #f)
(define *apropos--embedding-synced-gen* -1)

;; The first backend of apropos-embedding-backends that has a key, as
;; (BACKEND KEY ENDPOINT MODEL); #f when none has one.
(define (apropos-embedding-backend)
  (let loop ((bs apropos-embedding-backends))
    (if (null? bs)
        #f
        (let* ((spec (assq (car bs) *apropos-embedding-backend-specs*))
               (key (apropos-embedding-spec-key spec)))
          (if (and key (not (equal? key "")))
              (list (car spec) key
                    (if (eq? (car spec) 'ollama)
                        (string-append (apropos-ollama-url) "/v1/embeddings")
                        (list-ref spec 3))
                    (list-ref spec 4))
              (loop (cdr bs)))))))

;; What the embedding primitives take as KEY: (KEY ENDPOINT MODEL).
(define (apropos--embedding-key)
  (let ((backend (and apropos-semantic-search (apropos-embedding-backend))))
    (and backend (cdr backend))))

(define (apropos--sources-cached rows)
  ;; (ROWS TEXTS): the rows answer for the hits, by row number, and only the
  ;; texts the vectors embed are frozen. Freezing the hits as well kept a
  ;; second copy of every one, because each frozen-put! copies its value.
  ;; The store freezes the texts when it writes the rows; this builds them
  ;; for rows that came some other way.
  (let* ((gen (catalog-generation))
         (texts (or (apropos--frozen 'apropos-texts gen)
                    (let ((texts (map apropos--embedding-text (apropos--rows-all-hits rows))))
                      (set! *apropos--sources-gen* gen)
                      (apropos--freeze! 'apropos-texts gen texts)))))
    (list rows texts)))

;; apropos-sources held the hits and the texts; a daemon that ran the old
;; code keeps it until this erases it.
(when (boundp 'frozen-put!) (frozen-put! 'apropos-sources #f))

;; A failed sync tells the user once, not once per retry: every catalog
;; change retries, and a bad key or a dead network fails each time. A sync
;; that works again resets it, so the next failure is news again.
(define *apropos--embedding-sync-told* #f)

(define (apropos--sync-failed! why)
  (unless *apropos--embedding-sync-told*
    (set! *apropos--embedding-sync-told* #t)
    (message (string-append "apropos: the embedding sync failed ("
                            (if (string? why) why (value->string why))
                            "). Search uses words only until it works; the daemon log has the reason."))))

(define (apropos--start-embedding-sync!)
  (let ((key (apropos--embedding-key)))
    (cond
      ((or (not key) (equal? key "")) #f)
      (*apropos--embedding-sync-running*
       (set! *apropos--embedding-sync-pending* #t)
       #f)
      (else
        (let ((gen (catalog-generation)))
          (set! *apropos--embedding-sync-running* #t)
          (set! *apropos--embedding-sync-pending* #f)
          ;; the rows, the sources, and their texts are built INSIDE the
          ;; task: rebuilding them for the whole catalog costs seconds,
          ;; and on the UI lane that was a stall after every reload. The
          ;; vectors themselves are incremental already: the index keeps
          ;; them by content hash and embeds only the texts it lacks.
          (task-run!
            (lambda ()
              (let ((both (apropos--sources-cached (apropos--rows-cached))))
                (*apropos--embedding-sync* (nth 1 both) key)))
            (lambda (ok value)
              (set! *apropos--embedding-sync-running* #f)
              (if (and ok value)
                  (begin (set! *apropos--embedding-synced-gen* gen)
                         (set! *apropos--embedding-sync-told* #f))
                  (apropos--sync-failed! (if ok "the embedding call failed" value)))
              ;; A declaration can land while this batch is in flight. The
              ;; completed snapshot remains valid; schedule the next delta.
              (when (or *apropos--embedding-sync-pending*
                        (not (equal? gen (catalog-generation))))
                (apropos--schedule-embedding-sync!)))
            60000)
          #t)))))

(define (apropos--schedule-embedding-sync!)
  (set! *apropos--embedding-sync-pending* #t)
  (debounce! "apropos-embedding-sync" 250
    ;; the rows too, key or not: else the first apropos after a
    ;; define-command rebuilds them on the caller's lane, seconds long
    (lambda (ignored) (apropos-warm!) (apropos--start-embedding-sync!)) #f)
  #t)

;; catalog-register! calls this after the entry is complete. A reload batches
;; all declarations until reload-finish!; an interactive declaration uses the
;; same short debounce directly. The boot batches its declarations until
;; after-init-hook: a build that starts before the user config loads is
;; thrown away when the config registers its names.
(define (apropos-catalog-changed! entry)
  (set! *apropos--embedding-sync-pending* #t)
  (unless (or (and (boundp (quote *reloading?*)) *reloading?*)
              (not *after-init-done*))
    (apropos--schedule-embedding-sync!))
  entry)

;; The boot's one build of the rows and its one embedding sync.
(define (apropos--warm-after-boot!)
  (apropos--schedule-embedding-sync!))

(after-init 'apropos--warm-after-boot!)

(define (apropos-reload-finished!)
  (when *apropos--embedding-sync-pending*
    (apropos--schedule-embedding-sync!)))

(define (apropos-sync-embeddings!)
  (apropos--schedule-embedding-sync!))

(define (apropos--semantic-hits query0 rows filters &optional wait?)
  (let ((key (apropos--embedding-key))
        (query (apropos--embedding-query query0)))
    (if (or (not key) (equal? key "") (equal? (string-trim query0) ""))
        '()
        (let* ((both (apropos--sources-cached rows))
               (sources (car both))
               (texts (nth 1 both))
               ;; #t is "every entry is eligible": with no filter to apply,
               ;; the mask is eighteen hundred yeses, and building and
               ;; handing it over cost more than the scoring it guards
               (eligible (if (null? filters)
                             #t
                             (apropos--rows-eligible sources filters)))
               ;; The catalog texts already identify themselves as editor API
               ;; candidates. A repeated instruction prefix overwhelms a short
               ;; task query and changes its meaning in embedding space.
               ;;
               ;; The generation names the vectors: the index gathers them
               ;; once for it and answers every later query from that. And the
               ;; search never goes to the network here — this runs on the
               ;; Session, which takes one form at a time, so a question
               ;; nobody has asked before would park every other caller for
               ;; seconds. A miss warms the query off-lane and says so by
               ;; answering #f; the next ask scores it.
               ;; Handing eighteen hundred strings over on every query cost
               ;; more than the scoring did. The index gathered them once for
               ;; this generation; withhold them until it says it needs them.
               (gen (catalog-generation))
               (ready? (equal? gen *apropos--prepared-gen*))
               (scores0 (*apropos--embedding-search* query (if ready? '() texts) key
                                                     apropos-semantic-limit eligible
                                                     gen #t))
               (scores (if (equal? scores0 'not-prepared)
                           (*apropos--embedding-search* query texts key
                                                        apropos-semantic-limit eligible
                                                        gen #t)
                           scores0)))
          (unless (equal? scores 'not-prepared) (set! *apropos--prepared-gen* gen))
          (cond
            ;; #f is "nobody embedded this query yet". A caller that waits
            ;; buys the vector now, on this lane: a tool asks its question
            ;; once, and an answer that lands after the call is no answer.
            ;; A caller that does not wait warms it off-lane and answers
            ;; from the catalog, so a keystroke never waits for OpenAI.
            ((and (equal? scores #f) wait?)
             (let ((warmed (*apropos--embedding-search*
                             query (if ready? '() texts) key
                             apropos-semantic-limit eligible gen #f)))
               (if (or (equal? warmed #f) (equal? warmed 'not-prepared))
                   '()
                   (apropos--semantic-rows warmed sources))))
            ((equal? scores #f)
             (when (boundp (quote embedding-warm!))
               (embedding-warm! query texts key (catalog-generation)))
             '())
            (else (apropos--semantic-rows scores sources)))))))

;; the scores above the threshold, as catalog hits that name their lane
(define (apropos--semantic-rows scores rows)
  (let* ((kept (filter (lambda (score) (>= (nth 1 score) apropos-semantic-threshold)) scores))
         (hits (apropos--rows-hits-at rows (map car kept))))
    (let loop ((hs hits) (ss kept) (acc '()))
      (cond ((or (null? hs) (null? ss)) (reverse acc))
            ((car hs)
             (loop (cdr hs) (cdr ss)
                   (cons (append (car hs) (list 'note "semantic match" 'semantic-score (nth 1 (car ss)))) acc)))
            (else (loop (cdr hs) (cdr ss) acc))))))

(define (apropos-rebuild-embeddings!)
  (let ((path (embedding-cache-clear!))
        (key (apropos--embedding-key)))
    (if (or (not key) (equal? key ""))
        (string-append "Cleared " path "; no backend in apropos-embedding-backends has a key.")
        (let* ((both (apropos--sources-cached (apropos--rows-cached)))
               (texts (nth 1 both))
               (count (*apropos--embedding-sync* texts key)))
          (when count
            (set! *apropos--embedding-synced-gen* (catalog-generation)))
          (if (file-exists? path)
              (string-append "Rebuilt " path ".")
              (string-append "Could not rebuild " path "; lexical apropos remains available."))))))

(define (apropos--filter filters key)
  (or (plist-get filters key)
      (and (equal? key 'domain) (plist-get filters 'category))))

(define (apropos--filter-match? hit filters)
  (let ((kind (apropos--filter filters 'kind))
        (package (apropos--filter filters 'package))
        (namespace (apropos--filter filters 'namespace))
        (domain (apropos--filter filters 'domain))
        (effect (apropos--filter filters 'effect))
        (exclude-effect (apropos--filter filters 'exclude-effect)))
    (and (or (not kind) (equal? (plist-get hit 'kind) (catalog--string kind)))
         (or (not package) (equal? (plist-get hit 'package) (catalog--string package)))
         (or (not namespace) (equal? (plist-get hit 'namespace) (catalog--string namespace)))
         (or (not domain) (equal? (plist-get hit 'domain) (catalog--string domain)))
         (or (not effect) (member (catalog--string effect) (or (plist-get hit 'effects) '())))
         (or (not exclude-effect)
             (not (member (catalog--string exclude-effect)
                          (or (plist-get hit 'effects) '())))))))

;; Exact names and literal matches remain ahead of vector results.
(define (apropos--rank hits query)
  ;; An empty query has no name to rank against, and the order it came in
  ;; is the answer. Leave before building the four buckets: the let* below
  ;; runs its predicates over every hit, and apropos-category asks with an
  ;; empty query every time.
  (if (equal? (string-trim query) "")
      hits
      (let ((literal (filter (lambda (h) (not (equal? (plist-get h 'note)
                                                       "semantic match")))
                             hits))
            (semantic (filter (lambda (h) (equal? (plist-get h 'note)
                                                   "semantic match"))
                              hits)))
        (append (apropos--rank-by-name literal query)
                (apropos--rank-semantic semantic query)))))

;; Semantic similarity finds related candidates. Field coverage resolves close
;; candidates. A word in the API name carries more intent than the same word
;; in a long description or a metadata field.
(define (apropos--field-coverage text words)
  (if (null? words)
      0.0
      (let ((hay (string-downcase text)))
        (/ (* 1.0
              (length (filter (lambda (word) (string-contains? hay word)) words)))
           (length words)))))

(define (apropos--semantic-rank-score hit words)
  (let ((name (string-append
                (or (plist-get hit 'qualified-name) "") " "
                (or (plist-get hit 'name) "") " "
                (or (plist-get hit 'task) "")))
        (signature (or (plist-get hit 'sig) ""))
        (doc (or (plist-get hit 'doc) ""))
        (metadata
          (string-append
            (apropos--embedding-field hit 'kind) " "
            (apropos--embedding-field hit 'package) " "
            (apropos--embedding-field hit 'namespace) " "
            (apropos--embedding-field hit 'domain) " "
            (apropos--embedding-field hit 'effects) " "
            (or (plist-get hit 'use) (plist-get hit 'run) ""))))
    (let ((name-coverage (apropos--field-coverage name words))
          (signature-coverage (apropos--field-coverage signature words)))
    ;; meaning ranks; words only break near ties, and the words a user
    ;; taught (aliases) still count in full
    (+ (or (plist-get hit 'semantic-score) 0.0)
       (* 0.05 name-coverage name-coverage)
       (* 0.02 signature-coverage signature-coverage)
       (* 0.01 (apropos--field-coverage doc words))
       (* 0.20 (apropos--field-coverage (or (plist-get hit 'aliases) "") words))
       (* 0.02 (apropos--field-coverage metadata words))))))

(define (apropos--rank-semantic hits query)
  (let ((words (apropos--words query)))
    (map (lambda (row) (nth 1 row))
         (reverse
           (sort
             (map (lambda (hit)
                    (list (apropos--semantic-rank-score hit words) hit))
                  hits))))))

(define (apropos--rank-by-name hits query)
  (let* ((q (string-downcase (string-trim query)))
         (name-of (lambda (h)
                    (string-downcase
                      (or (plist-get h 'qualified-name)
                          (plist-get h 'name) (plist-get h 'task) ""))))
         (short-of (lambda (h)
                     (string-downcase (or (plist-get h 'name) (plist-get h 'task) ""))))
         (exact? (lambda (h) (or (equal? q (name-of h)) (equal? q (short-of h)))))
         (prefix? (lambda (h)
                    (or (string-prefix? q (name-of h))
                        (string-prefix? q (short-of h)))))
         (exact (filter exact? hits))
         (prefixes (filter (lambda (h) (and (not (exact? h)) (prefix? h))) hits))
         (rest (filter (lambda (h)
                         (and (not (exact? h)) (not (prefix? h)))) hits)))
    (append exact prefixes (apropos--rank-semantic rest query))))

;; Scope "all" is the escape hatch for private globals. Keep every result
;; structured, so discovery can distinguish a private implementation from a
;; missing public declaration. Explicit declarations still own effects: the
;; search must never infer permission metadata from a function name or doc.
(define (apropos--internal n doc words catalogued-names)
  (and (apropos--hit? (if doc (string-append n " " doc) n) words)
       (let ((entry (append (list 'kind "internal" 'name n)
                            (if doc (list 'doc doc) '()))))
         (if (member n catalogued-names)
             entry
             (append entry
               (list 'catalog-status "uncatalogued"
                     'note
                     (string-append
                       "This global has no catalog declaration. "
                       "Inspect its defining source. If you use it, add a durable "
                       "declaration with explicit domain and effects.")))))))

;; QUERY is words, not a regex: "split window", "open a file", "chat cost".
;; What a reader cannot work out from the rest of the row. The enrichment
;; appends the catalog entry to the hit, so a key the hit already carried
;; arrives twice and only the first is ever read; the qualified name is
;; the package and the name with a slash between them; the namespace and
;; the category repeat the package and the domain in the common case; and
;; a command's use line is its name in the one shape a command takes.
;; Half the answer said nothing, and every agent reads this.
(define (apropos--derivable? hit key value)
  (let ((name (plist-get hit 'name))
        (package (plist-get hit 'package))
        (domain (plist-get hit 'domain)))
    (cond ((member key '(note semantic-score match)) #t)
          ;; a command's use line stays: agents are told to read it, and a
          ;; row that drops it asks every reader to know the shape by heart
          ((equal? key 'use) (equal? value (plist-get hit 'sig)))
          ((equal? key 'category) (equal? value domain))
          ((equal? key 'namespace) (equal? value package))
          ;; the qualified name is the NAMESPACE and the name: core/... for
          ;; the editor's own, whose package is "editor". catalog-meta!
          ;; takes a symbol for these as readily as a string, so join only
          ;; what is already a string and keep the row whole otherwise.
          ((equal? key 'qualified-name)
           (let ((owner (or (plist-get hit 'namespace) package)))
             (and (string? value) (string? name) (string? owner)
                  (equal? value (string-append owner "/" name)))))
          (else #f))))

(define (apropos--public-hit hit)
  (if (not hit)
      #f
      (let loop ((xs hit) (seen '()) (out '()))
        (cond ((or (null? xs) (null? (cdr xs))) (reverse out))
              ((or (member (car xs) seen)
                   (apropos--derivable? hit (car xs) (cadr xs)))
               (loop (cdr (cdr xs)) (cons (car xs) seen) out))
              (else
                (loop (cdr (cdr xs))
                      (cons (car xs) seen)
                      (cons (cadr xs) (cons (car xs) out))))))))

(define (apropos query &rest filters)
  ;; Build rows first. Their single-flight refresh also publishes the index.
  ;; The next lookup is then a cheap read of the same catalog generation.
  ;; The skills and the focus belong to the caller, so they join after the cache
  (let* ((rows (apropos--rows-cached))
         (hits (apropos--search query filters (apropos--index-cached) rows))
         (skills (filter (lambda (h) (apropos--filter-match? h filters))
                         (apropos--skill-hits query))))
    (map apropos--public-hit (apropos--focus (append hits skills) query))))

;; The skills the calling chat can load, as hits: its group's own and the
;; global ones. They are found by their name and description
(define (apropos--skill-hits query)
  (let ((words (apropos--words query))
        (own (apropos--group-skills-dir)))
    (if (or (null? words) (not (boundp 'skills--here)))
        '()
        (apropos--compact
          (map (lambda (s)
                 (and (apropos--hit? (string-append (car s) " " (cadr s)) words)
                      (list 'kind "skill" 'name (car s) 'doc (cadr s)
                            'domain "skills"
                            'scope (if (and own (string? (caddr s)) (string-prefix? own (caddr s)))
                                       "group" "global")
                            'use (string-append "(skill \"" (car s) "\")"))))
               (skills--here))))))

(define (apropos--group-skills-dir)
  (let ((g (buffer-group (current-buffer))))
    (and g (boundp 'skills-group-dir) (skills-group-dir g))))

;; What the caller works with comes first: the exact name, then the group's
;; own skills and whatever the chat's presets focus on, then the rest, each
;; part in the order ranking gave it
(define (apropos--focus hits query)
  (let* ((q (string-downcase (string-trim query)))
         (focus (apropos--chat-focus))
         (exact? (lambda (h) (equal? q (string-downcase (apropos--name-of h)))))
         (focused? (lambda (h)
                     (or (equal? (plist-get h 'scope) "group")
                         (let ((name (apropos--name-of h)))
                           (any (lambda (f)
                                  (or (string-prefix? (string-append f "-") name)
                                      (equal? (plist-get h 'package) f)
                                      (equal? (plist-get h 'domain) f)))
                                focus)))))
         (exact (filter exact? hits))
         (lifted (filter (lambda (h) (and (not (exact? h)) (focused? h))) hits))
         (rest (filter (lambda (h) (not (or (exact? h) (focused? h)))) hits)))
    (append exact lifted rest)))

(define (apropos--name-of h)
  (let ((n (plist-get h 'name)))
    (cond ((string? n) n) ((symbol? n) (symbol->string n)) (else ""))))

(define (apropos--chat-focus)
  (let ((buf (current-buffer)))
    (if (and (boundp 'preset-focus) (boundp 'chat-presets-of)
             (boundp 'chat-buffer?) (chat-buffer? buf))
        (preset-focus (chat-presets-of buf))
        '())))

;; 'lexical #t asks for the catalog alone. The semantic pass embeds the
;; query through an external service: it spends money and waits for the
;; network on every call. A surface that searches while the user types
;; must ask for the literal catalog.
;;
;; 'wait #f asks for the vectors already bought. A query nobody embedded
;; before is embedded at ask time and the caller waits, because a caller
;; asks its question once and an answer that arrives after the call is no
;; answer. One short query embeds in well under a second. A surface that
;; searches on every keystroke wants 'lexical #t instead.
;;
;; Both are instructions to the search, not catalog fields. Remove them
;; before the filters reach the match test, which reads the catalog
;; fields only.
(define *apropos--search-flags* '(lexical wait semantic))

;; KEY's value, or DEFAULT when the filters do not name it. plist-get
;; cannot tell an absent key from one whose value is #f, and the whole
;; point of 'wait #f is to say #f out loud.
(define (apropos--flag filters key default)
  (let loop ((in filters))
    (cond ((or (null? in) (null? (cdr in))) default)
          ((equal? (car in) key) (nth 1 in))
          (else (loop (cdr (cdr in)))))))

(define (apropos--without-lexical filters)
  (let loop ((in filters) (out '()))
    (cond ((or (null? in) (null? (cdr in))) (reverse out))
          ((member (car in) *apropos--search-flags*) (loop (cdr (cdr in)) out))
          (else (loop (cdr (cdr in))
                      (cons (nth 1 in) (cons (car in) out)))))))

(define (apropos--partial-hits query)
  "apropos-recall's best rows for QUERY, each noted as a partial match"
  (map (lambda (h) (append (list 'note "partial match: some of the words") h))
       (apropos-recall query 10)))

(define (apropos--search query filters0 index rows)
  (let* ((lexical? (plist-get filters0 'lexical))
         (wait? (apropos--flag filters0 'wait #t))
         ;; The semantic pass always runs and ranks: a sentence such as
         ;; "change the layout" matches docs that hold the words, not the
         ;; commands that do it. The local embedding backend answers a query
         ;; in milliseconds. 'semantic #f turns it off for one call.
         (semantic? (apropos--flag filters0 'semantic #t))
         (filters (apropos--without-lexical filters0))
         (words (apropos--words query))
         (scan (apropos--longest-first words))
         (literal-rows (apropos--rows-matching rows scan #t))
         (literal-hits (map (lambda (row) (car (cdr row))) literal-rows))
         (suggestions (if (pair? literal-hits) '()
                          (apropos--name-suggestions query words index)))
         ;; The semantic pass runs on the Session, which takes one form at a
         ;; time, so it must stay fast: a local backend embeds a query in
         ;; milliseconds. 'lexical #t or 'semantic #f skips it.
         (semantic-all
           (if (or lexical? (and (pair? literal-hits) (not semantic?)))
               '()
               (apropos--semantic-hits query rows filters wait?)))
         (semantic-hits
           (filter (lambda (hit)
                     (and (not (apropos--has-hit? literal-hits hit))
                          (not (apropos--has-hit? suggestions hit))))
                   semantic-all))
         ;; asked for meaning: a word hit keeps the semantic score it got, so
         ;; "start a group" ranks group-new (create a group) over a command
         ;; whose doc only holds both words
         (scored (if (and semantic? (not lexical?))
                     (map (lambda (h)
                            (let ((s (find (lambda (x) (apropos--same-hit? x h)) semantic-all)))
                              (if s (append (list 'semantic-score (plist-get s 'semantic-score)) h) h)))
                          literal-hits)
                     literal-hits))
         (hits (append scored suggestions semantic-hits))
         (filtered (filter (lambda (h) (apropos--filter-match? h filters)) hits)))
    (cond
      ((pair? filtered)
       (if (and semantic? (not lexical?) (pair? semantic-all))
           (apropos--rank-semantic filtered query)
           (apropos--rank filtered query)))
      ((null? words) '())
      (else
       ;; Nothing held every word, and the vectors gave nothing: no key, or
       ;; a catalog change left them unprepared. A search must not answer
       ;; empty for that. The rows that hold the rare words come next, so
       ;; "chat buffer from stable id" still finds chat-stable-id!.
       (let ((partial (filter (lambda (h) (apropos--filter-match? h filters))
                              (apropos--partial-hits query))))
         (cond
           ((pair? partial) partial)
           ((pair? filters) '())
           (else
            (map (lambda (e)
                   (apropos--enrich
                     (list 'kind "function" 'name (car e) 'sig (nth 2 e) 'doc (nth 1 e)
                           'domain (symbol->string (nth 3 e))
                           'category (symbol->string (nth 3 e)) 'note "closest name")
                     #f index))
                 (tool--suggest (string-trim query))))))))))

;; everything in one category — the shape of the API, not a search of it
(define (apropos-category name)
  (apropos "" 'domain name))

(category! 'discovery)
(public! 'apropos
  "(apropos QUERY &rest FILTERS) — hybrid literal/semantic catalog search; accepts kind/package/namespace/domain/effect filters, and 'lexical #t for the catalog alone (no embedding call). The public call shape is unchanged.")
(catalog-meta! 'function "apropos" 'domain 'discovery 'effects '(read external))

;; The word test on its own. A surface that searches one narrow source -
;; the command palette searches commands - matches the words
;; the same way apropos does, without building the whole catalog index.
(effects! '(pure))
(public! 'apropos-query-words
  "(apropos-query-words QUERY) -> the words a hit must all contain")
(public! 'apropos-text-hit?
  "(apropos-text-hit? TEXT WORDS) -> #t when TEXT contains every word")

(define (apropos-query-words query) (apropos--words query))
(define (apropos-text-hit? text words) (apropos--hit? text words))

;; A catalog change throws the rows away, and building them again costs
;; seconds: every command, primitive and function is enriched anew. A caller
;; that can live with the rows from just before the change takes them, and
;; one task builds the new ones off the lane.
;; The task, not a flag: a task that dies leaves a flag set, and nothing
;; ever rebuilt again.
(define *apropos--warming* #f)
(define *apropos--warm-again* #f)

(define (apropos-warm!)
  (if (and *apropos--warming* (task-alive? *apropos--warming*))
      ;; the catalog moved under the build: go again when it ends
      (set! *apropos--warm-again* #t)
      (begin
        (set! *apropos--warm-again* #f)
        (set! *apropos--warming*
              (task-run! (lambda () (report-errors "apropos-warm" (lambda () (apropos--rows-cached))))
                         (lambda (ok value)
                           (set! *apropos--warming* #f)
                           (when *apropos--warm-again* (apropos-warm!))))))))

(define (apropos--rows-stale-ok)
  (or (apropos--rows-current (catalog-generation))
      (let ((old (or *apropos--store* (apropos--frozen 'apropos-rows #f))))
        (if old (begin (apropos-warm!) old) (apropos--rows-cached)))))

;; A lexical apropos that never waits for a rebuild: rows from just before
;; a catalog change will do, for a caller that asks many times a second.
(define (apropos-quick query n)
  (map apropos--public-hit
       (take-n (apropos--search query (list 'lexical #t 'wait #f)
                                (apropos--index-stale-ok) (apropos--rows-stale-ok))
               n)))

;; the index from before a catalog change, while a rebuild is due: asking for
;; the current one waited on the rebuild's lock, seconds, and a search task
;; gave up at five
(define (apropos--index-stale-ok)
  (or (apropos--frozen 'apropos-index (catalog-generation))
      (let ((old (apropos--frozen 'apropos-index #f)))
        (if old (begin (apropos-warm!) old) (apropos--index-cached)))))

;; apropos wants every word, which is precision: a sentence finds five
;; entries or none. A model choosing among entries wants recall, so this
;; ranks every entry by the words it holds, the rare ones and the ones in
;; its name counting most. Rows from just before a catalog change will do.
(define (apropos-recall query n)
  (let* ((words (apropos--words query))
         (rows (apropos--rows-stale-ok))
         ;; which of the words each entry holds; most hold none, and only
         ;; the ones that hold some come back, as (TEXT NAME I), to score
         (held (map (lambda (r)
                      (list (filter (lambda (w) (string-contains? (car r) w)) words) (nth 2 r) r))
                    (apropos--rows-named rows words)))
         ;; a word most entries hold says little, a rare one says what the
         ;; query is about: "open the groups list" is about groups. Counting
         ;; words alone ranked first the longest docs, which hold every word.
         (weight (map (lambda (w)
                        (list w (/ 1000.0 (+ 20 (length (filter (lambda (x) (member w (car x))) held))))))
                      words))
         ;; a word that is the whole name, or one of its parts, says more
         ;; than one in the doc; ties go to the shorter entry
         (scored (map (lambda (x)
                        (let* ((row (nth 2 x))
                               (nm (string-downcase (nth 1 row)))
                               ;; a part keeps no ! or ?: id is a part of chat-stable-id!
                               (toks (map (lambda (p) (if (or (string-suffix? "!" p) (string-suffix? "?" p))
                                                          (substring p 0 (- (string-length p) 1))
                                                          p))
                                          (string-split nm "-")))
                               (k (fold (lambda (s w)
                                          (let ((wt (nth 1 (assoc w weight))))
                                            (+ s (cond ((equal? nm w) (* 4 wt))
                                                       ((member w toks) (* 2 wt))
                                                       (else wt)))))
                                        0.0 (car x))))
                          (list (- 0 k) (string-length (car row)) (nth 1 x))))
                      held)))
    ;; only the hits that rank are read back
    (map apropos--public-hit
         (filter (lambda (h) h)
                 (apropos--rows-hits-at rows (map (lambda (s) (nth 2 s)) (take-n (sort scored) n)))))))
(public! 'apropos-quick
  "(apropos-quick QUERY N) — the first N lexical apropos hits, from rows a catalog change ago if a rebuild is due")
(public! 'apropos-warm!
  "(apropos-warm!) — rebuild apropos's rows off the lane after a catalog change")
(public! 'apropos-recall
  "(apropos-recall QUERY N) — the N entries holding the most of QUERY's words, for a chooser that wants recall")
(effects! '(read external spend))
(public! 'apropos-embedding-backend
  "(apropos-embedding-backend) — the backend semantic apropos embeds with, as (BACKEND KEY ENDPOINT MODEL): the first of apropos-embedding-backends with a key, else #f")
(catalog-meta! 'function "apropos-embedding-backend"
  'domain 'discovery 'effects '(read))
(public! 'apropos-ollama-url
  "(apropos-ollama-url) — the Ollama server the ollama embedding backend uses, from apropos-ollama-host, as a URL with its port")
(catalog-meta! 'function "apropos-ollama-url" 'domain 'discovery 'effects '(read))
(public! 'apropos-ollama-host-name
  "(apropos-ollama-host-name) — the machine name of apropos-ollama-url, such as localhost or gpu.local")
(catalog-meta! 'function "apropos-ollama-host-name" 'domain 'discovery 'effects '(read))
(public! 'apropos-ollama-local?
  "(apropos-ollama-local?) — #t when apropos-ollama-host is this machine")
(catalog-meta! 'function "apropos-ollama-local?" 'domain 'discovery 'effects '(read))

(public! 'apropos-rebuild-embeddings!
  "(apropos-rebuild-embeddings!) — clear and rebuild the embedding cache for the current catalog")
(catalog-meta! 'function "apropos-rebuild-embeddings!"
  'domain 'discovery 'effects '(write external spend))
(public! 'apropos-category
  "(apropos-category 'windows) — every public function in one category")
(public! 'public-categories "(public-categories) — the category names")

;; An exact name always answers, display effects or not: a model that asks
;; for app-dismiss by name must not get () and spend rounds looking for it.
(define (apropos--with-exact q rows include-display)
  (let* ((name (string-trim q))
         (exact? (lambda (r) (let ((n (plist-get r 'name)))
                               (or (equal? n name) (equal? n (string-append name "!"))))))
         (have (map (lambda (r) (plist-get r 'name)) rows))
         (more (if (or include-display (equal? name "") (not (list? rows)))
                   '()
                   (filter (lambda (r) (and (exact? r) (not (member (plist-get r 'name) have))))
                           (apropos name)))))
    (if (null? more) rows (append more rows))))

(define-tool! 'apropos
  (string-append
    "Search the editor by intent, not by regex: public functions with their "
    "signatures, the Elixir primitives the interpreter binds, M-x commands "
    "with their docstrings, keybindings, and settings. A primitive with no "
    "Scheme declaration says package \"builtins\" and unknown effects. "
    "Literal matches rank first. OpenAI embeddings add semantic matches, so "
    "\"split window\" finds the window splitters and \"chat cost\" finds "
    "the cost commands. This is the supported surface and the place to "
    "start. Nothing matched? You get the closest names instead. Pass "
    "kind/package/namespace/domain/effect narrow the catalog. Pass "
    "Display-effect operations stay hidden unless include-display is true. "
    "When the user explicitly asks to open, show, switch, narrow, widen, or otherwise "
    "change visible editor state, set include-display true on the first search. "
    "Pass category as a compatibility alias for domain, or scope \"all\" to include "
    "internal globals, which may change without notice. An uncatalogued result asks "
    "you to inspect its source and add a durable declaration if you use it. Loading "
    "that declaration updates the live catalog immediately.")
  (list (list 'query "string" "intent words, e.g. \"open a file\" or \"remove document\"")
        (list 'kind "string" "function, command, key, variable, mode, or component" 'optional)
        (list 'package "string" "owning load unit" 'optional)
        (list 'namespace "string" "stable public vocabulary" 'optional)
        (list 'domain "string" "subject area, e.g. windows or buffers" 'optional)
        (list 'effect "string" "pure, read, write, destroy, spend, execute, external, or display" 'optional)
        (list 'include-display "boolean" "include operations that move visible editor state" 'optional)
        (list 'category "string" "deprecated alias for domain" 'optional)
        (list 'scope "string" "\"public\" (default) or \"all\"" 'optional))
  (lambda (args)
    (let ((q (or (plist-get args 'query) ""))
          (cat (plist-get args 'category))
          (kind (plist-get args 'kind))
          (package (plist-get args 'package))
          (namespace (plist-get args 'namespace))
          (domain (plist-get args 'domain))
          (effect (plist-get args 'effect))
          (include-display (plist-get args 'include-display))
          (scope (or (plist-get args 'scope) "public")))
      (let ((filters
              (append (if kind (list 'kind kind) '())
                      (if package (list 'package package) '())
                      (if namespace (list 'namespace namespace) '())
                      (if (or domain cat) (list 'domain (or domain cat)) '())
                      (if effect (list 'effect effect) '())
                      (if include-display '() (list 'exclude-effect 'display)))))
        (if (not (and (string? q) (not (equal? (string-trim q) ""))))
            ;; an empty query matched every entry: the whole catalog
            "error: apropos needs a query of intent words, e.g. {\"query\": \"split window\"}."
        (value->string
          (if (equal? scope "all")
              (let ((words (apropos--words q))
                    (catalogued-names
                      (map (lambda (entry) (plist-get entry 'name)) (catalog))))
                (list 'public (apply apropos (cons q filters))
                      'globals (apropos--compact
                                 (map (lambda (n)
                                        (apropos--internal
                                          n (primitive-doc n) words catalogued-names))
                                      (global-names)))))
              (apropos--with-exact q (apply apropos (cons q filters)) include-display)))))))
  '(read external))

(define-tool! 'apropos-categories
  "List the catalog facets: kinds, packages, namespaces, domains, and effects. Cheapest way to see the shape of the surface before searching it."
  '()
  (lambda (args)
    (value->string
      (list 'kinds (catalog-facet 'kind)
            'packages (catalog-facet 'package)
            'namespaces (catalog-facet 'namespace)
            'domains (catalog-facet 'domain)
            'effects (catalog-facet 'effects))))
  '(read))

(define (catalog--add-unique value acc)
  (if (member value acc) acc (cons value acc)))

(define (catalog-facet key)
  (reverse
    (fold (lambda (acc e)
            (let ((v (plist-get e key)))
              (if (not v)
                  acc
                  (if (equal? key 'effects)
                      (fold (lambda (a x) (catalog--add-unique x a)) acc v)
                      (catalog--add-unique v acc)))))
          '() (catalog))))

(category! 'discovery)
;; lookups in memory: they read, they do not reach out or spend
(effects! '(read))
(public! 'catalog "(catalog) — every public catalog entry with package, namespace, domain and effects")
(public! 'catalog-entry "(catalog-entry KIND NAME) — one catalog entry, or #f")
(public! 'catalog-facet "(catalog-facet KEY) — distinct catalog values for kind, package, namespace, domain or effects")

;; Source citations are a common agent read, and byte offsets or guessed line
;; counts are the wrong policy. Keep numbering in Scheme over the ordinary
;; read-file mechanism so every caller gets stable, inspectable text.
(define (line-numbered-text source)
  (let loop ((lines (string-split source "\n")) (n 1) (out '()))
    (if (null? lines)
        (string-join (reverse out) "\n")
        (loop (cdr lines) (+ n 1)
              (cons (string-append (number->string n) "\t" (car lines)) out)))))

;; read-file-source is the core file reader; Compos.Core.SchemeRawNames
;; registers it.

(define (read-file path &optional line-numbers)
  (let ((source (read-file-source path)))
    (if (and source line-numbers) (line-numbered-text source) source)))

(define (read-file-numbered path)
  (read-file path #t))

(public! 'read-file
  "(read-file PATH [LINE-NUMBERS]) — read a text file; add stable line numbers when LINE-NUMBERS is true")
(catalog-meta! 'function "read-file" 'domain 'discovery 'effects '(read))
(public! 'read-file-numbered
  "(read-file-numbered PATH) — read source text files with stable line numbers for exact citations")
(catalog-meta! 'function "read-file-numbered" 'domain 'discovery 'effects '(read))

;; write-file! is a builtin: the Elixir side writes the file. Declared here
;; so a search for writing a file finds it in the files domain.
(public! 'write-file!
  "(write-file! PATH TEXT) — write TEXT to PATH, replacing the file, and create its parent directories; answer #t. It writes the disk only: a buffer open on PATH keeps its old text, so to change a file someone has open, edit its buffer.")
(catalog-meta! 'function "write-file!" 'domain 'files 'category 'files 'effects '(write))

;; scheme-read is a builtin: it parses a string into data and touches nothing.
(effects! '(pure))
(public! 'scheme-read
  "(scheme-read STR) — read STR as Scheme data; return the list of top-level forms, or #f when STR does not parse.")
(effects! '(read external spend))

;; A tool can answer with MCP content blocks instead of text:
;; (tool-content ((type "image" mimeType "image/png" data B64) ...)).
;; The MCP proxy sends the blocks as they are. A lane that takes text
;; only reads (tool-result-text R).
(define (tool-content blocks) (list 'tool-content blocks))

(define (tool-content? r)
  (and (pair? r) (equal? (car r) 'tool-content)))

(define (tool-result-text r)
  (cond ((string? r) r)
        ((tool-content? r)
         (string-join
           (map (lambda (b)
                  (if (equal? (plist-get b 'type) "text")
                      (plist-get b 'text)
                      (string-append "[" (plist-get b 'type)
                                     " content: this backend reads text only]")))
                (cadr r))
           "\n"))
        (else (value->string r))))

(define *tool-image-mimes*
  '(("png" "image/png") ("jpg" "image/jpeg") ("jpeg" "image/jpeg")
    ("gif" "image/gif") ("webp" "image/webp")))

;; (image-file-mime PATH) -> the image media type, or #f
(define (image-file-mime path)
  (let* ((parts (string-split path "."))
         (ext (and (pair? (cdr parts)) (string-downcase (car (reverse parts)))))
         (hit (and ext (assoc ext *tool-image-mimes*))))
    (and hit (cadr hit))))

(define (read-file-tool path line-numbers)
  (let ((mime (image-file-mime path))
        (source (read-file-source path)))
    (cond ((not source) "error: file does not exist or cannot be read")
          (mime
           (tool-content
             (list (list 'type "text" 'text (string-append "image " path))
                   (list 'type "image" 'mimeType mime
                         'data (base64-encode source)))))
          ((not (string-valid-utf8? source))
           (string-append "error: " path " is a binary file, not text"))
          (else (read-file path line-numbers)))))

(define-tool! 'read-file
  "Read one source file, or view an image file (png, jpg, gif, webp). Set line_numbers to true for stable line numbers. Independent read-file, apropos, describe-function, code-outline, and code-read calls can run concurrently."
  (list (list 'path "string" "absolute or workspace-relative source file path")
        (list 'line_numbers "boolean" "add stable line numbers" 'optional))
  (lambda (args)
    (read-file-tool (plist-get args 'path) (plist-get args 'line_numbers)))
  '(read))


(domain! 'buffers)
(effects! '(write))

;; the edit primitive the old edit-doc tool wrapped — now a public function
;; reached through eval-scheme. Edits the live buffer, never the file.
;; The whole lines an edit left, as the agent's after-state: "line N:\nTEXT"
;; or "lines N-M:\nTEXT", at most buffer-edit-echo-lines of them. An edit
;; answers with it so the caller sees what the buffer holds now without
;; another read.
(define buffer-edit-echo-lines 6)
(define (buffer--newlines s) (- (length (string-split s "\n")) 1))
(define (buffer--after b start len)
  (let* ((text (buffer-text b))
         (n (string-byte-length text))
         (s (max 0 (min start n)))
         (e0 (max s (min (+ start len) n)))
         ;; text that ends in a newline ends on its own last line
         (e (if (and (> e0 s) (equal? (substring-bytes text (- e0 1) e0) "\n")) (- e0 1) e0))
         (ls (let ((i (string-rindex (substring-bytes text 0 s) "\n"))) (if i (+ i 1) 0)))
         (le (let ((i (string-index (substring-bytes text e n) "\n"))) (if i (+ e i) n)))
         (first (+ 1 (buffer--newlines (substring-bytes text 0 s))))
         (lines (split-lines (substring-bytes text ls le)))
         (count (max 1 (length lines)))
         (more (- count buffer-edit-echo-lines)))
    (string-append
      (if (= count 1)
          (string-append "line " (number->string first))
          (string-append "lines " (number->string first) "-" (number->string (+ first count -1))))
      ":\n" (string-join (if (> more 0) (list-head lines buffer-edit-echo-lines) lines) "\n")
      (cond ((= more 1) "\n... 1 more line")
            ((> more 1) (string-append "\n... " (number->string more) " more lines"))
            (else "")))))

;; "lines 2, 5, 9": where each replacement landed, from the split old text
(define (buffer--hit-lines pieces new)
  (let loop ((ps (cdr pieces)) (line (+ 1 (buffer--newlines (car pieces)))) (acc '()) (n 0))
    (cond ((null? ps)
           (string-append (if (= n 1) "line " "lines ")
                          (string-join (map number->string (reverse acc)) ", ")))
          ((>= n 10) (string-append "lines " (string-join (map number->string (reverse acc)) ", ") ", ..."))
          (else (loop (cdr ps) (+ line (buffer--newlines new) (buffer--newlines (car ps)))
                      (cons line acc) (+ n 1))))))

;; the byte offset of the one occurrence of NEEDLE in TEXT, or an error string.
;; The three sentences below are the whole reason these helpers exist: a
;; model that gets "occurs 3 times" fixes its own call on the next round.
(define (buffer--one-hit-in text needle what)
  (let ((hits (- (length (string-split text needle)) 1)))
    (cond ((equal? hits 0)
           (string-append "error: " what
                          " not found — read the buffer and copy it exactly"))
          ((> hits 1)
           (string-append "error: " what " occurs "
                          (number->string hits)
                          " times — include surrounding text to make it unique"))
          (else (string-index text needle)))))

(define (buffer--one-hit b needle what)
  (cond ((not (buffer-exists? b)) (string-append "no such buffer: " b))
        ((equal? needle "") (string-append "error: " what " must be non-empty"))
        (else (buffer--one-hit-in (buffer-text b) needle what))))

;; Compute an edit against one (version, text) snapshot and commit it with
;; version compare-and-swap inside the buffer process. A concurrent edit
;; retries on a fresh snapshot so the write never lands at a stale offset.
(define (buffer--cas-edit! b fn)
  (if (not (buffer-exists? b))
      (string-append "no such buffer: " b)
      (let loop ((tries 4))
        (let* ((ver (buffer-version b))
               (text (buffer-text b))
               (plan (fn text)))
          (if (string? plan)
              plan
              (let ((pos (car plan))
                    (len (cadr plan))
                    (repl (caddr plan))
                    (report (nth 3 plan)))
                (if (buffer-replace-range! b pos len repl ver)
                    (report pos)
                    (if (> tries 1)
                        (loop (- tries 1))
                        "error: buffer changed concurrently -- retry the edit"))))))))

(define (buffer-replace! b old new)
  (cond ((not (buffer-exists? b)) (string-append "no such buffer: " b))
        ((equal? old "") "error: old text must be non-empty")
        (else
          (buffer--cas-edit! b
            (lambda (text)
              (let ((pos (buffer--one-hit-in text old "old text")))
                (if (string? pos)
                    pos
                    (list pos (string-byte-length old) new
                          (lambda (at)
                            (string-append "edited "
                                           (buffer--after b at (string-byte-length new))))))))))))

;;; --- the rest of edit-file semantics ------------------------------------------
;;; buffer-replace! is the one-hit edit. These four are the operations an
;;; agent otherwise fakes with byte arithmetic: replace every occurrence,
;;; insert relative to an anchor, and delete text. Every one of them
;;; addresses the buffer by TEXT the agent has read, never by offset, and
;;; every one reports what it did in a sentence the model can act on.

(define (buffer-replace-all! b old new)
  (cond ((not (buffer-exists? b)) (string-append "no such buffer: " b))
        ((equal? old "") "error: old must be non-empty")
        (else
          (buffer--cas-edit! b
            (lambda (text)
              (let* ((pieces (string-split text old))
                     (hits (- (length pieces) 1)))
                (if (= hits 0)
                    "error: old text not found — read the buffer and copy it exactly"
                    ;; One buffer message with version CAS: another Scheme evaluator
                    ;; cannot observe the delete half or interleave an edit.
                    (list 0 (string-byte-length text)
                          (string-join pieces new)
                          (lambda (_at)
                            (string-append "replaced " (number->string hits)
                                           (if (= hits 1) " occurrence" " occurrences")
                                           " on " (buffer--hit-lines pieces new)))))))))))

(define (buffer-insert-before! b anchor text)
  (cond ((not (buffer-exists? b)) (string-append "no such buffer: " b))
        ((equal? anchor "") "error: anchor must be non-empty")
        (else
          (buffer--cas-edit! b
            (lambda (cur)
              (let ((pos (buffer--one-hit-in cur anchor "anchor")))
                (if (string? pos)
                    pos
                    (list pos 0 text
                          (lambda (at)
                            (string-append "inserted "
                                           (buffer--after b at (string-byte-length text))))))))))))

(define (buffer-insert-after! b anchor text)
  (cond ((not (buffer-exists? b)) (string-append "no such buffer: " b))
        ((equal? anchor "") "error: anchor must be non-empty")
        (else
          (buffer--cas-edit! b
            (lambda (cur)
              (let ((pos (buffer--one-hit-in cur anchor "anchor")))
                (if (string? pos)
                    pos
                    (let ((at (+ pos (string-byte-length anchor))))
                      (list at 0 text
                            (lambda (p)
                              (string-append "inserted "
                                             (buffer--after b p (string-byte-length text)))))))))))))

(define (buffer-delete-text! b old)
  (cond ((not (buffer-exists? b)) (string-append "no such buffer: " b))
        ((equal? old "") "error: text must be non-empty")
        (else
          (buffer--cas-edit! b
            (lambda (cur)
              (let ((pos (buffer--one-hit-in cur old "text")))
                (if (string? pos)
                    pos
                    (list pos (string-byte-length old) ""
                          (lambda (at)
                            (string-append "deleted, now "
                                           (buffer--after b at 0)))))))))))

(category! 'editing)
(public! 'buffer-replace!
  "(buffer-replace! NAME OLD NEW) — replace exact, unique OLD with NEW in a live buffer")
(public! 'buffer-replace-all!
  "(buffer-replace-all! NAME OLD NEW) — replace every occurrence of OLD; reports the count")
(public! 'buffer-insert-before!
  "(buffer-insert-before! NAME ANCHOR TEXT) — insert TEXT in front of exact, unique ANCHOR")
(public! 'buffer-insert-after!
  "(buffer-insert-after! NAME ANCHOR TEXT) — insert TEXT after exact, unique ANCHOR")
(public! 'buffer-delete-text!
  "(buffer-delete-text! NAME TEXT) — delete exact, unique TEXT from a live buffer")

;; the sections below this one predate the stamps and take their metadata
;; from the frozen classification: leave them the way they were found
(domain! 'unknown)
(effects! '(unknown))

;;; --- the MCP proxy surface ----------------------------------------------------
;;; External ACP agents get this same registry over MCP: the bundled
;;; compos-mcp-proxy.exs bridges stdio MCP to the daemon socket and calls
;;; these two. Payloads are base64 both ways — RPC eval returns printed
;;; values, and printed-string escaping is not JSON-safe for every byte.

;; SERVER names the surface the connection serves: compos, or a server a
;; tool belongs to, such as fetch. Each is its own entry in the hub.
(define (mcp-proxy-tools-json &optional server)
  (base64-encode (tool-specs-json (llm-tool-specs server))))

;; The third chokepoint. In auto mode the agent stops asking us ANYTHING,
;; and every deny-listed verb reaches the world through one of our three
;; gates — so this one asks the SAME policy the other two ask, not a
;; hand-rolled subset of it. It used to apply the deny-list alone, which
;; meant a chat in `ask` mode was in ask mode everywhere except here.
;;
;; Nobody can answer a banner for a proxy call: it arrives on the socket
;; from an agent we are not rendering, with no chat to raise it in. So
;; `ask` is a refusal here, with a sentence saying how to get it done.
;; That is the fail-closed rule, applied where it bites.
;; author: the proxy sends its thread's slug (COMPOS_AGENT), so edits an
;; external agent makes through this bridge land in buffer-authors
;; What "always" remembers is a rule of the engine (permission-rules.scm),
;; written at the scope the card's answer picked: group by default, or the
;; chat, the chat's task, or everywhere. mcp-proxy--grant! writes it.

;; The open task a chat works: a task rule holds only while it is open.
;; A todo read error logs and returns #f so it does not break permissions or chat rendering.
(define (mcp-proxy--chat-task chat)
  "the id of the open task CHAT works, or #f"
  (let ((id (buffer-local-value 'chat-id chat)))
    (and id (boundp (quote todo-list))
         (let ((ts (report-errors "chat-task: read assigned todos"
                     (lambda () (todo-list (list 'assignee id))))))
           (and (pair? ts) (plist-get (car ts) 'id))))))

(define (mcp-proxy--grant! slug name args-json raw)
  (let* ((chat (and slug (agent-info slug) (agent-buf slug)))
         (scope (or (and chat (buffer-local-value 'permission-grant-scope chat)) 'group)))
    (when chat
      (buffer-set-local! chat 'permission-grant-scope #f)
      (permission-grant-for! chat (mcp-proxy--actions slug name args-json raw) scope))))

(define (mcp-proxy--actions slug name args-json raw)
  "the actions the rule engine judges for one proxied call: each Scheme call and shell command of an eval-scheme payload, else the tool itself; none for a read-only eval"
  (let* ((code (and (equal? name "eval-scheme") (mcp-proxy--code args-json)))
         (forms (and code (ignore-errors (lambda () (scheme-read code))))))
    (cond ((equal? name "eval-scheme-read") '())
          ((pair? forms)
           (let* ((cmds (mcp-proxy--shell-commands forms))
                  (kind (and (pair? cmds) (decide--shell-kind-seen code)))
                  (names (let dedupe ((ns (mcp-proxy--refs forms)) (out '()))
                           (cond ((null? ns) (reverse out))
                                 ((member (car ns) out) (dedupe (cdr ns) out))
                                 (else (dedupe (cdr ns) (cons (car ns) out)))))))
             ;; only a shell command carries text: a pattern rule reads shell commands
             (append (map (lambda (n) (permission-call-action n #f)) names)
                     (map (lambda (c) (permission-shell-action c kind)) cmds))))
          (else (list (permission-tool-action name #f))))))

(define (mcp-proxy--refs x)
  "every global name the read payload X mentions outside quoted data: the heads of calls, and the names passed as values, so (map buffer-kill! xs) names buffer-kill!"
  (cond ((symbol? x) (if (boundp x) (list (symbol->string x)) '()))
        ((not (pair? x)) '())
        ((equal? (car x) 'quote) '())
        (else (append (if (symbol? (car x)) (list (symbol->string (car x))) '())
                      (apply append (map mcp-proxy--refs (eval-read--items x)))))))

(defcustom 'permission-call-gate-enabled #f
  "Arm the call-time permission gate around an agent's eval-scheme. Off: it wrapped the whole tool dispatch, so compos's own machinery (llm-tool-call) tripped the default effect rules and every agent eval was refused (2026-11-26). It stays off until it covers only the agent's own code."
  'group 'agent)

(define (mcp-proxy--gated thunk slug name args-json)
  "run THUNK, an eval-scheme call of the agent SLUG, under the call gate: the names a rule makes ask or deny raise when the eval reaches one the read pass did not judge; the ones it judged (the user answered the card) and the ones a rule allows outright run their insides unchecked"
  (let* ((buf (and slug (agent-info slug) (agent-buf slug)))
         (ctx (permission-context buf))
         (gate (if (and permission-call-gate-enabled (equal? name "eval-scheme") (boundp (quote with-call-gate)))
                   (permission-call-gate ctx) '())))
    (if (null? gate)
        (thunk)
        (let* ((code (mcp-proxy--code args-json))
               (forms (and code (ignore-errors (lambda () (scheme-read code)))))
               (named (if (pair? forms) (mcp-proxy--refs forms) '()))
               (judged (filter (lambda (g) (member (car g) named)) gate)))
          (with-call-gate (filter (lambda (g) (not (member (car g) named))) gate)
                          (append (map car judged) (permission-call-trust ctx))
                          thunk)))))

(define (mcp-proxy--engine-verdict slug name args-json raw)
  "deny, ask or allow-always from the rule engine, or #f when no rule speaks; a notify rule allows and tells the chat"
  (let* ((buf (and slug (agent-info slug) (agent-buf slug)))
         (hit (permission-decide-all (mcp-proxy--actions slug name args-json raw) (permission-context buf))))
    (and hit
         (cond ((equal? (car hit) 'deny) 'deny)
               ((equal? (car hit) 'ask) 'ask)
               (else (when (equal? (car hit) 'notify) (permission-notify! buf (cadr hit) (caddr hit)))
                     'allow-always)))))

(define (mcp-proxy--refused raw verdict)
  (base64-encode
    (decide-refusal 'policy
      (or (permission-denied-verb? raw) (symbol->string verdict)))))

;; A lone shell command, run off the lane with RESOLVE taking its output.
;; It runs in the sandbox of the chat it came from: the edit author is not
;; set on this path, so the chat comes from AUTHOR or the current buffer.
(define (mcp-proxy--shell-run! parts author resolve)
  (let* ((chat (or (and author (string-prefix? "agent:" author)
                        (agent-buf (substring author 6 (string-length author))))
                   (and (agent-slug-of (current-buffer)) (current-buffer))))
         (cmd (if (boundp (quote agent-sandbox-wrap))
                  (agent-sandbox-wrap (car parts) chat)
                  (car parts)))
         (run %shell-command->string-builtin))
    (let ((dir (or (cadr parts)
                   (and chat (with-current-buffer chat default-directory)))))
      (if dir
          (run cmd dir resolve)
          (run cmd resolve)))))

(define (mcp-proxy--run name args-json author)
  ;; The async lane. An eval-scheme payload whose whole program is
  ;; one shell command must not hold the Session for its runtime —
  ;; this is the exact payload behind every logged Session timeout.
  ;; eval-defer! keeps the caller's reply slot, the command runs in
  ;; a Task, and eval-resolve! answers with the output when the
  ;; command ends. Keys, saves and other evals run meanwhile.
  (let* ((parts (and (equal? name "eval-scheme")
                     (mcp-proxy--shell-code args-json)))
         (read-only? (llm-tool-read-only? name))
         (token (and (or parts read-only?) (eval-defer!))))
    (cond
      ((and token parts)
        (let ((resolve (lambda (out)
                         (eval-resolve! token
                           (base64-encode (value->string out))))))
          (mcp-proxy--shell-run! parts author resolve)
          'pending))
      ((and token read-only?)
       ;; the task answers the caller itself. The callback runs on a lane
       ;; with a time limit, and a callback that never ran left the proxy
       ;; waiting ten minutes. It now only reports an error; eval-resolve!
       ;; answers once, so a second resolve does nothing.
       (task-run!
         (lambda ()
           (eval-resolve! token
             (base64-encode (mcp-proxy--sync name args-json author))))
         (lambda (ok value)
           (unless ok
             (eval-resolve! token
               (base64-encode (string-append "error: " (value->string value)))))))
       'pending)
      (else
        (base64-encode (mcp-proxy--sync name args-json author))))))

;; Ask, on a lane that has no backend to ask through. This arm did not
;; exist: the cond ran allow and refused everything else, so a verdict of
;; ask fell into the refusal — the policy said "stop and ask" and the lane
;; answered no, with no card and nothing for the user to answer. The proxy
;; raises the card itself now, through the same door the ACP lane uses.
;; The wait happens in a Task behind eval-defer!, so the Session stays
;; free while the card sits there, and the chat's own C-c C-y / C-c C-n
;; answer it like any other.
;; What the card says: why this call stopped and what it will do, so the
;; answer is a decision and not a guess. The tool's name alone is not.
(define (mcp-proxy--shell-commands x)
  "the command strings of every shell call in the read payload X, in order"
  (cond ((not (pair? x)) '())
        ((and (member (car x) decide--shell-symbols) (pair? (cdr x)) (string? (cadr x)))
         (cons (if (and (pair? (cddr x)) (string? (caddr x)))
                   (string-append (cadr x) "   [in " (abbreviate-file-name (caddr x)) "]")
                   (cadr x))
               (mcp-proxy--shell-commands (cddr x))))
        (else (append (mcp-proxy--shell-commands (car x))
                      (mcp-proxy--shell-commands (cdr x))))))

(define (mcp-proxy--clip s n)
  (if (> (string-length s) n) (string-append (substring s 0 n) " ...") s))

;; What the always-ask patterns read in an eval: the name of every call
;; and the command of every shell call, not the payload's text. A string,
;; a comment or quoted data names no action, and must not raise a card.
;; Code that does not read is matched as it came: that fails closed.
(define (mcp-proxy--calls x)
  "the head names of every call in the read payload X, quoted data left out"
  (cond ((not (pair? x)) '())
        ((equal? (car x) 'quote) '())
        (else (append (if (symbol? (car x)) (list (symbol->string (car x))) '())
                      (apply append (map mcp-proxy--calls (eval-read--items x)))))))

(define (mcp-proxy--call-text name args-json)
  (let* ((raw (string-append name " " args-json))
         (code (and (equal? name "eval-scheme") (mcp-proxy--code args-json)))
         (forms (and code (ignore-errors (lambda () (scheme-read code))))))
    (if (pair? forms)
        (string-join (cons name (append (mcp-proxy--calls forms)
                                        (mcp-proxy--shell-commands forms)))
                     " ")
        raw)))

(define (mcp-proxy--smallest x pat)
  "the smallest list in the read payload X whose text PAT matches, or #f"
  (and (pair? x)
       (re-match? pat (string-downcase (value->string x)))
       (or (let loop ((ys x))
             (and (pair? ys)
                  (or (mcp-proxy--smallest (car ys) pat) (loop (cdr ys)))))
           x)))

;; (mcp-proxy--action SLUG NAME ARGS-JSON RAW) -> (VERB TARGET)
;; What made this call ask, and what it acts on: the card names both, and
;; Always is kept for exactly that pair. A shell command without a
;; directory runs in the chat's, so the target says which.
(define (mcp-proxy--action slug name args-json raw)
  (let* ((code (and (equal? name "eval-scheme") (mcp-proxy--code args-json)))
         (forms (and code (ignore-errors (lambda () (scheme-read code)))))
         (cmds (if (pair? forms) (mcp-proxy--shell-commands forms) '()))
         (pat (permission-denied-verb? raw))
         (hit (and pat (re-match pat (string-downcase raw))))
         (kind (and code (pair? cmds) (not pat) (decide--shell-kind-seen code)))
         (verb (cond (hit (string-trim (car hit)))
                     (kind (string-append "shell " (symbol->string kind)))
                     (else name)))
         (shell (if pat
                    (filter (lambda (c) (re-match? pat (string-downcase c))) cmds)
                    cmds))
         (chat (and slug (agent-info slug) (agent-buf slug)))
         (dir (and chat (with-current-buffer chat default-directory)))
         (in (lambda (c)
               (if (or (re-match? "   \\[in " c) (not dir))
                   c
                   (string-append c "   [in " (abbreviate-file-name dir) "]"))))
         (form (and pat (null? shell) (pair? forms) (mcp-proxy--smallest forms pat)))
         (target (cond ((pair? shell) (string-join (map in shell) "  ;  "))
                       (form (value->string form))
                       (code (first-line code))
                       (else args-json))))
    (list verb (mcp-proxy--clip target 300))))

(define (mcp-proxy--ask-title slug name args-json raw)
  ;; the card names what the rule engine asked for, and the rule: the old
  ;; title took the first risky word anywhere in the text, so a payload that
  ;; ran a shell edit and called event-publish! asked as "publish"
  (let* ((buf (and slug (agent-info slug) (agent-buf slug)))
         (hit (permission-decide-all (mcp-proxy--actions slug name args-json raw) (permission-context buf)))
         (action (mcp-proxy--action slug name args-json raw)))
    (if (and hit (member (car hit) '(ask deny)))
        (let ((a (caddr hit)))
          (string-append (if (equal? (plist-get a 'kind) 'shell)
                             (string-append "shell: " (mcp-proxy--clip (or (plist-get a 'text) "") 200))
                             (permission--str (plist-get a 'function)))
                         "  (" (permission-describe-rule (cadr hit)) ")"))
        (let ((code (and (equal? name "eval-scheme") (mcp-proxy--code args-json))))
          (string-append name ": " (mcp-proxy--clip (first-line (or code raw)) 200))))))

(define (mcp-proxy--ask slug name args-json author raw)
  (mcp-proxy--ask-with-token (eval-defer!) slug name args-json author raw))

(define (mcp-proxy--ask-with-token token slug name args-json author raw)
  (let* ((buf (agent-buf slug))
         (call (list raw name args-json))
         (ms (permission-ask-ms slug name args-json))
         (title (mcp-proxy--ask-title slug name args-json raw)))
    ;; the card holds no arguments; the parent that may answer it needs them
    (desktop-skip! buf 'permission-proxy-calls)
    (buffer-set-local! buf 'permission-proxy-calls
      (cons call (or (buffer-local-value 'permission-proxy-calls buf) '())))
    (task-run!
      (lambda () (agent-ask-permission! slug title raw ms))
      (lambda (ok answer)
        (when (buffer-exists? buf)
          (buffer-set-local! buf 'permission-proxy-calls
            (let drop ((cs (or (buffer-local-value 'permission-proxy-calls buf) '())))
              (cond ((null? cs) '())
                    ((equal? (car cs) call) (cdr cs))
                    (else (cons (car cs) (drop (cdr cs))))))))
        (cond
          ((not ok)
           (eval-resolve! token
             (base64-encode (string-append "error: " (value->string answer)))))
          ((member answer '(allow always))
           ;; the grant is recorded HERE, on the Session, where the
           ;; global lives — the Task that waited has its own heap
           (when (equal? answer 'always)
             (mcp-proxy--grant! slug name args-json raw))
           (mcp-proxy--run-approved token name args-json author))
          ;; nobody answered in time: the agent hears pending and goes on,
          ;; and the card waits in the chat for the person
          ((and (equal? answer 'pending) (buffer-exists? buf))
           (mcp-proxy--park! buf (list 'title title 'name name 'args args-json
                                       'author author 'raw raw))
           (eval-resolve! token (base64-encode (decide-refusal 'pending title))))
          (else
           (eval-resolve! token
             (base64-encode (decide-refusal 'denied (mcp-proxy--shell-kind name args-json))))))))
    'pending))

;; The approved call. A lone shell command runs in its own Task, as any
;; shell command does, so an install that takes minutes is not killed at the
;; shell time limit. Anything else runs here, and the shell gate lets this
;; one payload through while it does. K gets the output as a string.
(define (mcp-proxy--run-then name args-json author k)
  (let ((parts (and (equal? name "eval-scheme") (mcp-proxy--shell-code args-json))))
    (if parts
        (mcp-proxy--shell-run! parts author (lambda (out) (k (value->string out))))
        (let ((code (mcp-proxy--code args-json))
              (gate? (boundp (quote decide-shell-approve!))))
          (when (and code gate?) (decide-shell-approve! code))
          (let ((out (mcp-proxy--sync name args-json author)))
            (when gate? (decide-shell-approve! #f))
            (k out))))))

(define (mcp-proxy--run-approved token name args-json author)
  (mcp-proxy--run-then name args-json author
    (lambda (out) (eval-resolve! token (base64-encode out)))))

;; A parked card. The call waited for a card that nobody answered before
;; its deadline. The agent heard "pending" and went on; the card stays in
;; the chat. The person's answer runs the call and wakes the agent with the
;; result, or wakes it with the refusal. Parked calls live in the chat local
;; permission-parked, oldest first. They belong to this runtime, so the
;; desktop skips them and a restart or a reset clears them.
(defcustom 'permission-parked-result-chars 8000
  "The most characters of a parked call's result that the wake carries to the agent."
  'group 'chat 'type 'integer)

(define (mcp-proxy--park! buf call)
  (desktop-skip! buf 'permission-parked)
  (buffer-set-local! buf 'permission-parked
    (append (or (buffer-local-value 'permission-parked buf) '()) (list call)))
  (when (boundp 'questions-permission-changed!) (questions-permission-changed! buf)))

(define (mcp-proxy-parked buf)
  "(mcp-proxy-parked BUF) — the calls of chat BUF that wait for a parked card, oldest first, each a plist with title, name, args, author and raw"
  (or (and buf (buffer-exists? buf) (buffer-local-value 'permission-parked buf)) '()))

(define (mcp-proxy--parked-note! slug text)
  (let ((start (agent-render! slug (string-append text "\n") "agent-meta")))
    (agent-block-push! (agent-buf slug) start (agent-mark slug) "meta" '())))

(define (mcp-proxy--parked-wake! buf text)
  (report-errors "wake the agent after a parked card"
    (lambda () (agent-wake! buf "permission" text))))

(define (mcp-proxy-answer-parked! slug answer)
  "(mcp-proxy-answer-parked! SLUG ANSWER) — answer the oldest parked card of the chat SLUG. ANSWER allow or always runs the call and wakes the agent with its result; always also writes the rule. ANSWER deny wakes the agent with the refusal. Returns ANSWER, or #f when no card waits"
  (let* ((buf (agent-buf slug))
         (parked (mcp-proxy-parked buf)))
    (if (null? parked)
        #f
        (let* ((p (car parked))
               (title (plist-get p 'title))
               (name (plist-get p 'name))
               (args-json (plist-get p 'args))
               (author (plist-get p 'author)))
          (buffer-set-local! buf 'permission-parked (cdr parked))
          (agent-block-drop-one! buf "parked" title)
          (when (boundp 'questions-permission-changed!) (questions-permission-changed! buf))
          (cond
            ((equal? answer 'deny)
             (mcp-proxy--parked-note! slug (string-append "permission denied: " title))
             (mcp-proxy--parked-wake! buf
               (string-append "The person denied a call that waited for permission: " title
                              "\nDo not try another way to do the same act. Ask what to do instead.")))
            (else
             (when (equal? answer 'always)
               (mcp-proxy--grant! slug name args-json (plist-get p 'raw)))
             (mcp-proxy--parked-note! slug (string-append "permission given: " title))
             ;; the call runs after the key that answered returns, on the
             ;; Session, as the answer to a card that did not park runs
             (task-run! (lambda () #t)
               (lambda (_ok _v)
                 (mcp-proxy--run-then name args-json author
                   (lambda (out)
                     (let* ((out (if (string? out) out (value->string out)))
                            (n (string-length out))
                            (cap permission-parked-result-chars))
                       (mcp-proxy--parked-wake! buf
                         (string-append "The person allowed a call that waited for permission: " title
                                        "\nIt ran. Its result:\n"
                                        (if (> n cap) (substring out 0 cap) out)
                                        (if (> n cap)
                                            (string-append "\n[" (number->string (- n cap)) " more characters not shown]")
                                            ""))))))))))
          answer))))

(public! 'mcp-proxy-parked
  "(mcp-proxy-parked BUF) — the calls of chat BUF that wait for a parked card, oldest first, each a plist with title, name, args, author and raw")
(catalog-meta! 'function "mcp-proxy-parked" 'domain 'chat 'effects '(read))
(public! 'mcp-proxy-answer-parked!
  "(mcp-proxy-answer-parked! SLUG ANSWER) — answer the oldest parked card of the chat SLUG with allow, always or deny; an allow runs the call and wakes the agent with its result")
(catalog-meta! 'function "mcp-proxy-answer-parked!" 'domain 'chat 'effects '(write execute))

(define (mcp-proxy--code args-json)
  (let ((args (json-parse args-json)))
    (and args
         (let ((code (plist-get args 'code)))
           (and (string? code) code)))))

;; The shell gate's ask. A payload permit? lets through still stops here
;; when decide-shell-policy asks for its kind of shell command; a refusal
;; from permit? stays a refusal.
(define (mcp-proxy--shell-ask name args-json verdict)
  (if (and (member verdict '(allow allow-always))
           (equal? name "eval-scheme")
           (boundp (quote decide-shell-asks?))
           (decide-shell-asks? (mcp-proxy--code args-json)))
      'ask
      verdict))

;; The shell gate's refusal. A kind the policy refuses stays refused
;; whatever the permission mode or an Always granted: the ask above only
;; turns an allow into an ask, so without this a refuse let the call run.
(define (mcp-proxy--shell-kind name args-json)
  "(mcp-proxy--shell-kind NAME ARGS-JSON) — the kind of shell command (read, edit, ...) an eval-scheme call runs, or #f"
  (and (equal? name "eval-scheme")
       (boundp (quote decide-shell-verdict))
       (let ((code (mcp-proxy--code args-json)))
         (and code (decide-shell-calls? code) (decide--shell-kind-seen code)))))

(define (mcp-proxy--shell-refusal name args-json &optional slug)
  (and (equal? name "eval-scheme")
       (boundp (quote decide-shell-verdict))
       decide-shell-gate
       (let ((code (mcp-proxy--code args-json)))
         (and code
              (decide-shell-calls? code)
              (let* ((kind (decide--shell-kind-seen code))
                     (chat (and slug (agent-info slug) (agent-buf slug)))
                     (rule (and kind (decide--shell-rule kind (permission-context chat)))))
                (and rule (equal? (cadr rule) 'refuse)
                     (decide-refusal kind)))))))

(define (mcp-proxy--security-judge slug name args-json author raw)
  (let* ((token (eval-defer!))
         (buf (agent-buf slug))
         (payload (or (and (equal? name "eval-scheme") (mcp-proxy--code args-json)) raw)))
    (security-gate-judge-async! buf slug name "tool" payload
      (lambda (res)
        (let ((verdict (plist-get res 'verdict))
              (reason (or (plist-get res 'reason) "")))
          (cond
            ((eq? verdict 'allow)
             (mcp-proxy--run-approved token name args-json author))
            (else
             ;; a model never refuses: its doubt becomes a card with its reason
             (when (boundp (quote permission-warn!))
               (permission-warn! buf (string-append "security gate: " reason)))
             (mcp-proxy--ask-with-token token slug name args-json author raw))))))
    'pending))

(define (mcp-proxy--verdict slug name args-json raw)
  "allow, allow-always, ask or a refusal for one proxied call of the chat SLUG"
  (cond
    ;; the rule engine: every rule, at every scope
    ((mcp-proxy--engine-verdict slug name args-json raw))
    (else (mcp-proxy--shell-ask name args-json
            (permit? #f name "tool"
                     (or (and (equal? name "eval-scheme")
                              (mcp-proxy--code args-json))
                         raw))))))

(define (mcp-proxy-would-run? slug name args-json)
  "#t when the chat SLUG could make this call unasked. A notify rule answers #f: it tells the user, and this only looks"
  (let* ((raw (mcp-proxy--call-text name args-json))
         (buf (agent-buf slug))
         (held (mcp-proxy--held-call buf name))
         (hit (permission-decide-all (mcp-proxy--actions slug name args-json raw)
                                     (permission-context buf))))
    (if held
        (and (equal? (permission-mcp-verdict buf held) 'allow-always) #t)
        (and (not (and hit (equal? (car hit) 'notify)))
             (not (mcp-proxy--shell-refusal name args-json slug))
             (member (mcp-proxy--verdict slug name args-json raw) '(allow allow-always))
             #t))))

(define (mcp-proxy--held-call buf name)
  "(SERVER TOOL) when NAME is a tool of a server the editor serves besides compos and the chat BUF holds that server, else #f"
  (let ((server (tool-server (string->symbol name))))
    (and buf (not (equal? server 'compos))
         (boundp (quote permission-mcp-held?))
         (permission-mcp-held? buf server)
         (list (symbol->string server) name))))

(define (mcp-proxy-call name args-b64 &optional author)
  (let* ((args-json (base64-decode args-b64))
         (raw (mcp-proxy--call-text name args-json))
         ;; the author names the thread when one is attributed; otherwise
         ;; the chat this eval runs in is the one that has to answer
         (slug (or (and author (string-prefix? "agent:" author)
                        (substring author 6 (string-length author)))
                   (agent-slug-of (current-buffer))))
         (buf (and slug (agent-info slug) (agent-buf slug)))
         (payload (or (and (equal? name "eval-scheme") (mcp-proxy--code args-json)) raw))
         ;; a tool of a server the chat holds: only a rule that names it reads it
         (held (mcp-proxy--held-call buf name))
         ;; track untrusted read surfaces on the chat
         (_ (when (and buf (boundp (quote security-gate-note-read!)))
              (security-gate-note-read! buf name args-json)))
         ;; a read the gate refuses and can say in Scheme runs as Scheme
         (answer (and (equal? name "eval-scheme")
                      (boundp (quote decide-shell-read-answer))
                      (decide-shell-read-answer (mcp-proxy--code args-json))))
         (refusal (and (not answer) (mcp-proxy--shell-refusal name args-json slug)))
         (secret-hit (and (not answer) (not refusal) (not held)
                          (boundp (quote security-gate-secret-hit))
                          (security-gate-secret-hit name "tool" payload buf)))
         (verdict (cond (held (permission-mcp-verdict buf held))
                        ((or answer refusal secret-hit) 'deny)
                        (else (mcp-proxy--verdict slug name args-json raw)))))
    (cond
      (answer (base64-encode answer))
      (refusal (base64-encode refusal))
      ;; a secret in the call asks the person, with the reason above the card;
      ;; with no chat to ask, it is refused
      ((and secret-hit slug (agent-info slug))
       (when (boundp (quote security-gate--log!))
         (security-gate--log! buf 'ask 'secret 0 (string-append name ": " (mcp-proxy--clip payload 120)) secret-hit))
       (permission-warn! buf (string-append "security gate: " secret-hit))
       (mcp-proxy--ask slug name args-json author raw))
      (secret-hit
       (when (boundp (quote security-gate--log!))
         (security-gate--log! buf 'deny 'secret 0 (string-append name ": " (mcp-proxy--clip payload 120)) secret-hit))
       (base64-encode (security-gate-refusal secret-hit)))
      ((and buf (not held) (boundp (quote security-gate-should-judge?))
            (security-gate-should-judge? buf name "tool" payload verdict))
       (mcp-proxy--security-judge slug name args-json author raw))
      ((member verdict '(allow allow-always))
       (when buf (permission-allowed! buf))
       (mcp-proxy--run name args-json author))
      ((and (equal? verdict 'ask) slug (agent-info slug))
       (mcp-proxy--ask slug name args-json author raw))
      ;; a rule refused it: one row in the chat says why, and repeated
      ;; refusals stop the turn (permission-refused!)
      ((and buf (member verdict '(deny reject)))
       (permission-refused! buf (string-append name ": " (mcp-proxy--clip (first-line payload) 120))
         (or (report-errors "mcp-proxy--refusal-why"
               (lambda () (mcp-proxy--refusal-why buf slug name args-json raw held)))
             "the permission policy"))
       (mcp-proxy--refused raw verdict))
      ;; no chat to ask in means nobody can answer, and the honest
      ;; answer to an unanswerable ask is still no
      (else
        (mcp-proxy--refused raw verdict)))))

(define (mcp-proxy--refusal-why buf slug name args-json raw held)
  "why the rules refuse one proxied call of the chat BUF, in words for the person"
  (let ((hit (permission-decide-all (mcp-proxy--actions slug name args-json raw) (permission-context buf))))
    (cond (held (permission-refusal-why buf (string-append "mcp__" (car held) "__" (cadr held)) "tool" raw))
          ((and hit (equal? (car hit) 'deny)) (string-append "rule: " (permission-describe-rule (cadr hit))))
          ((permission-denied-verb? raw) (string-append "the deny-list names " (permission-denied-verb? raw)))
          (else "the permission policy"))))

;; the inline path, with the agent's edits attributed to its thread

;; The frame that shows BUF, the agent's chat. The person who reads the
;; chat sits in that frame, so the agent opens its buffers there.
(define (mcp-proxy--chat-frame buf)
  (let ((row (find (lambda (r) (equal? (cadr r) buf)) (window-list-all))))
    (and row (caddr row))))

;; with-selected-frame changes the frame of this lane only: the frame
;; order and the window points of the person's frame stay as they are.
(define (mcp-proxy--in-chat-frame buf thunk)
  (let ((frame (mcp-proxy--chat-frame buf)))
    (if frame (with-selected-frame frame thunk) (thunk))))

(define (mcp-proxy--sync name args-json author)
  (if author
      (let* ((slug (and (string-prefix? "agent:" author)
                        (substring author 6 (string-length author))))
             (buf (and slug (agent-buf slug)))
             ;; same burst boundary as a chat tool call: the proxy call ends,
             ;; what it wrote is on disk
             (call (lambda ()
                     (mcp-proxy--gated
                       (lambda ()
                         (if (boundp (quote jj-with-burst))
                             (jj-with-burst author
                               (lambda () (mcp-proxy-dispatch name args-json)))
                             (mcp-proxy-dispatch name args-json)))
                       slug name args-json))))
        (if (and buf (buffer-exists? buf))
            (mcp-proxy--in-chat-frame buf
              (lambda ()
                (with-current-buffer buf
                  (lambda () (with-edit-author author call)))))
            (with-edit-author author call)))
      (mcp-proxy-dispatch name args-json)))

;; (mcp-proxy--shell-code ARGS-JSON) -> (CMD DIR|#f) | #f
;; #f unless the payload's code is one (shell-command->string ...) form
;; with a literal CMD. DIR can be a literal string, the exact form
;; (default-directory), or absent.
(define (mcp-proxy--shell-code args-json)
  (let ((args (json-parse args-json)))
    (and args
         (let ((code (plist-get args 'code)))
           (and (string? code) (mcp-proxy--shell-parts code))))))

(define (mcp-proxy--shell-parts code)
  (let* ((forms (scheme-read code))
         (form (and (pair? forms) (null? (cdr forms)) (car forms))))
    (and (pair? form)
         (equal? (car form) 'shell-command->string)
         (pair? (cdr form))
         (string? (cadr form))
         (let ((rest (cddr form)))
           (cond
             ((null? rest) (list (cadr form) #f))
             ((and (pair? rest) (null? (cdr rest)) (string? (car rest)))
              (list (cadr form) (car rest)))
             ((and (pair? rest) (null? (cdr rest))
                   (equal? (car rest) '(default-directory)))
              ;; the chat's directory, found where the command runs:
              ;; here the Session's current buffer is not the chat
              (list (cadr form) #f))
             (else #f))))))

;; This surface serves mcp-proxy-tools-json — the Scheme registry — so
;; every name it dispatches is a Scheme handler, and a Scheme handler runs
;; in the session by definition. (The "never dispatch in the session" rule
;; in mcp.ex is about MCP tools, which this surface does not expose;
;; mcp-call! already obeys it for those.)
;; The proxy reads this prefix as "the rest is a JSON array of MCP content
;; blocks". A NUL never starts a text result, so plain text passes as is.
(define mcp-proxy-content-prefix "\x00;compos-content\n")

(defcustom 'mcp-proxy-max-chars 100000
  "An MCP tool result longer than this many characters goes to a file, and the model gets the path, the shape and a call that reads a part. 0 sends every result whole."
  'group 'chat 'type 'integer)

(define (mcp-proxy--cap name text)
  ;; one result never floods the model: a long one becomes a reference
  (if (and (> mcp-proxy-max-chars 0)
           (> (string-length text) mcp-proxy-max-chars)
           (boundp 'tool-result-store))
      (let ((buf (and (agent-slug-of (current-buffer)) (current-buffer))))
        (tool-result-store buf name text))
      text))

(define (mcp-proxy-dispatch name args-json)
  (let ((r (llm-tool-call name (json-parse args-json))))
    (cond ((string? r) (mcp-proxy--cap name r))
          ((tool-content? r)
           (string-append mcp-proxy-content-prefix (json-encode (cadr r))))
          (else (mcp-proxy--cap name (value->string r))))))

(category! 'chat)
(public! 'define-tool! "(define-tool! 'name DESC PARAMS HANDLER) — register an LLM tool")
(public! 'tool-server! "(tool-server! 'TOOL 'SERVER) — serve TOOL as an MCP server of its own, not as part of compos")
(public! 'tool-server "(tool-server 'TOOL) — the server that serves TOOL; compos unless tool-server! named one")
(public! 'tool-servers "(tool-servers) — the servers the editor serves besides compos")
(public! 'llm-tool-specs "(llm-tool-specs [SERVER]) — the tool specs SERVER serves; compos by default")
(public! 'llm-with-tools "(llm-with-tools PROMPT HANDLER) — completion with the full tool loop")
(public! 'llm-tool-call "(llm-tool-call NAME ARGS) — run the registered tool NAME with the plist ARGS, after tool-call-hook; the tool's answer")
;; it runs any tool's handler, so it can do what the strongest tool does
(catalog-meta! 'function "llm-tool-call" 'effects '(destroy external execute spend display))

;; chat integration: chat-send routes through llm-with-tools when this is on
(defcustom 'chat-use-tools #t
  "When true, the *chat* buffer's LLM can act on the editor via tools."
  'group 'chat 'type 'boolean)

;; How long the provider holds a cached prefix. The default five minutes
;; expires while the user reads the reply, so the next turn pays the write
;; surcharge on the whole transcript again. An hour covers a sitting.
;; Anthropic bills a longer TTL at a higher write rate, so "5m" is the
;; cheaper choice for a chat answered in bursts.
(defcustom 'llm-cache-ttl "1h"
  "How long the provider holds this chat's cached prompt prefix: \"5m\" or \"1h\"."
  'group 'chat 'type 'string)

;; Compaction: the head of a long record becomes one summary and the
;; recent turns stay verbatim. You ask for it — M-x chat-compact — and the
;; two knobs below only decide when the editor SUGGESTS it.
;;
;; It fired by itself, at a flat 60000 tokens, until the prompt cache
;; started working. A cached prefix costs a tenth of a fresh one, so
;; resending a long chat is cheap while a compaction pays for the summary
;; AND rewrites the cache. What remains is the model's input limit: past
;; it every request fails, and no cache rate helps.
;;
;; So the suggestion follows the model. A flat count cannot be right
;; across models whose limits differ by more than ten times: 200000
;; tokens is a fifth of one model's window and twice another's.
;; The mechanism is in editor.scm (chat-compact-limit, chat-compact!).
(defcustom 'chat-compact-percent 70
  "Suggest compacting a chat once its record passes this percent of the model's input limit. 0 stays quiet."
  'group 'chat 'type 'integer)

(defcustom 'chat-compact-threshold 0
  "Suggest compacting at this flat token count, whatever the model allows. 0 uses chat-compact-percent."
  'group 'chat 'type 'integer)

(defcustom 'chat-context-limit-default 200000
  "The input limit chat-compact-percent assumes for a model the catalog does not know."
  'group 'chat 'type 'integer)

(defcustom 'chat-compact-keep 8
  "How many recent turns a compaction keeps verbatim."
  'group 'chat 'type 'integer)

;; effects stamps for the names declared above without one, so
;; eval-scheme-read takes or refuses them by what they do
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(read)))
  '(tool-server tool-servers llm-tool-specs))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write external spend)))
  '(llm-with-tools))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write)))
  '(define-tool! tool-server!))
