;;; workbench.scm --- files, write policy, buffer cache, marginalia, and embark.

(namespace! 'core)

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
(defun (unless-buffer-gone buf thunk)
  "THUNK's value; #f when it raises because BUF was killed meanwhile. For derived state written to a buffer another lane may kill"
  (declare (domain buffers) (effects write))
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
(defun (modeline-cache buf)
  "BUF's derived modeline state as one plist: name, name-segments, file, project, facts, group, group-color, expanded, dash-blocks, dash-fp"
  (declare (domain buffers) (effects read))
  (or (buffer-local-value 'modeline-cache buf) '()))

(defun (modeline-cache-get buf key)
  "one value of BUF's modeline cache; #f when absent"
  (declare (domain buffers) (effects read))
  (plist-get (modeline-cache buf) key))

;; KEY replaced where it stands, so an unchanged value gives an equal plist
(define (modeline-cache--put plist key val)
  (cond ((null? plist) (list key val))
        ((eq? (car plist) key) (cons key (cons val (cddr plist))))
        (else (cons (car plist) (cons (cadr plist) (modeline-cache--put (cddr plist) key val))))))

(defun (modeline-cache-with buf kvs)
  "BUF's modeline cache with the KEY VALUE pairs of KVS put in; writes nothing"
  (declare (domain buffers) (effects read))
  (let loop ((xs kvs) (acc (modeline-cache buf)))
    (if (or (null? xs) (null? (cdr xs)))
        acc
        (loop (cddr xs) (modeline-cache--put acc (car xs) (cadr xs))))))

;; one write, and none when nothing changed: a render reads this local
(defun (modeline-cache-set! buf &rest kvs)
  "put KEY VALUE pairs into BUF's modeline cache; no write when nothing changed"
  (declare (domain buffers) (effects write))
  (let* ((old (modeline-cache buf))
         (new (modeline-cache-with buf kvs)))
    (unless (equal? new old)
      (desktop-skip! buf 'modeline-cache)
      (unless-buffer-gone buf (lambda () (buffer-set-local! buf 'modeline-cache new))))
    new))

;; one table of change watches per buffer, (KEY ID) rows in 'change-watches:
;; KEY names the watch, so a mode that runs again keeps the one it has. The
;; ids die with the daemon, so the desktop does not save the table.
(defun (buffer-watch-change! buf key cb)
  "watch BUF's changes under KEY; a second call with KEY keeps the first watch; return its id"
  (declare (domain buffers) (effects write))
  (let* ((cur (or (buffer-local-value 'change-watches buf) '()))
         (hit (assoc key cur)))
    (if hit
        (cadr hit)
        (let ((id (on-change! buf cb)))
          (desktop-skip! buf 'change-watches)
          (buffer-set-local! buf 'change-watches (alist-put cur key id))
          id))))

(defun (buffer-unwatch-change! buf key)
  "stop the change watch KEY on BUF"
  (declare (domain buffers) (effects write))
  (let* ((cur (or (buffer-local-value 'change-watches buf) '()))
         (hit (assoc key cur)))
    (when hit
      (remove-on-change! (cadr hit))
      (buffer-set-local! buf 'change-watches
        (filter (lambda (row) (not (equal? (car row) key))) cur)))))

(defun (buffer-find &optional spec)
  "the buffers SPEC selects, awake and asleep, from meta.db; SPEC is buffer-rows' plist (names, chat-ids, modes, groups, match, sort, ...), and 'awake #t keeps only the awake ones"
  (declare (domain buffers) (effects read))
  ;; every buffer SPEC selects, awake and asleep, from meta.db: SPEC is
  ;; buffer-rows' plist, and 'awake #t keeps only the awake ones
  (let* ((spec (or spec '()))
         (rows (map car (cadr (buffer-rows (append (list 'hidden #t 'context-only #t) spec))))))
    (if (plist-get spec 'awake)
        (filter buffer-exists? rows)
        rows)))

(defun (chat-list &optional spec)
  "the chats SPEC selects, awake and asleep: buffer-find in chat-mode; (chat-list '(chat-ids (ID))) finds a chat by its id"
  (declare (domain buffers) (effects read))
  ;; every chat SPEC selects, awake and asleep; 'chat-ids finds chats by id
  (buffer-find (append (or spec '()) (list 'modes (mode-family "chat-mode")))))

(defun (cache-declare! buf fetch render ttl)
  "FETCH is (buf k): do the work off the UI lane and call (k DATA), (k #f) on failure; RENDER is (buf data); TTL seconds, #f = manual refresh only"
  (declare (domain buffers) (effects write))
  (desktop-skip! buf 'cache-spec)
  (desktop-skip! buf 'cache-inflight)
  (buffer-set-local! buf 'cache-inflight #f)
  (buffer-set-local! buf 'cache-spec
    (list 'fetch fetch 'render render 'ttl ttl)))

(defun (cache-stamp! buf)
  "mark the buffer's content as fetched now"
  (declare (domain buffers) (effects write))
  (buffer-set-local! buf 'cache-time (current-time)))

;; seconds since the last successful render, or #f before the first
(defun (cache-age buf)
  "seconds since the last successful render, or #f"
  (declare (domain buffers) (effects read))
  (let ((t (buffer-local-value 'cache-time buf)))
    (and t (- (current-time) t))))

;; #t when the buffer never rendered, or its TTL has passed. A declared
;; TTL of #f means the data never goes stale by age: only an explicit
;; cache-refresh! fetches again.
(defun (cache-stale? buf)
  "no stamp yet, or older than the declared TTL"
  (declare (domain buffers) (effects read))
  (let ((spec (buffer-local-value 'cache-spec buf)))
    (and spec
         (let ((age (cache-age buf))
               (ttl (plist-get spec 'ttl)))
           (cond ((not age) #t)
                 ((not ttl) #f)
                 (else (> age ttl)))))))

;; "just now", "40s ago", "5m ago", "2h ago" — for a header or modeline
(defun (cache-age-label buf)
  "\"just now\", \"40s ago\", \"5m ago\", for a header or modeline"
  (declare (domain buffers) (effects read))
  (let ((age (cache-age buf)))
    (cond ((not age) #f)
          ((< age 10) "just now")
          ((< age 60) (string-append (number->string age) "s ago"))
          ((< age 3600) (string-append (number->string (quotient age 60)) "m ago"))
          (else (string-append (number->string (quotient age 3600)) "h ago")))))

;; Fetch and re-render. The buffer shows what it has until the data
;; lands; a fetch already in flight is not doubled. A #f from the fetch
;; leaves the cache as it was — the stale rows beat an empty view.
(defun (cache-refresh! buf)
  "fetch and re-render; one flight at a time; the buffer shows what it has until the data lands"
  (declare (domain buffers) (effects write))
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
(defun (cache-wake! buf)
  "refresh only when the cache is stale; the wake rule for restored and previewed buffers"
  (declare (domain buffers) (effects write))
  (when (cache-stale? buf) (cache-refresh! buf)))

;;; --- refresh when shown -------------------------------------------------------
;;; A package that skips work on a hidden buffer marks it dirty under its own
;;; KEY. The 'dirty? local holds the pending keys. When a window shows the
;;; buffer, buffer-refresh-hook runs one time with (BUFFER KEYS), and each
;;; handler acts on its own key. A handler that must wait marks again.

(domain! 'buffers)
(effects! '(write))

;; note that KEY's work is pending on BUF until a window shows it
(defun (buffer-mark-dirty! buf key)
  "KEY's work on hidden BUF waits; buffer-refresh-hook runs (BUF KEYS) one time when a window shows it"
  (declare (domain buffers) (effects write))
  (let ((keys (or (buffer-local-value 'dirty? buf) '())))
    (unless (memq key keys)
      (desktop-skip! buf 'dirty?)
      (buffer-set-local! buf 'dirty? (cons key keys)))))

(effects! '(read))
;; #t when BUF has pending work: KEY's, or any key without KEY
(defun (buffer-dirty? buf &optional key)
  "#t when BUF has pending refresh work, KEY's or any"
  (declare (domain buffers) (effects read))
  (let ((keys (buffer-local-value 'dirty? buf)))
    (and (pair? keys) (or (not key) (and (memq key keys) #t)))))

(effects! '(write))
;; drop KEY's pending work: the package did it some other way
(defun (buffer-clear-dirty! buf key)
  "drop KEY's pending work; the package did it another way"
  (declare (domain buffers) (effects write))
  (let ((keys (buffer-local-value 'dirty? buf)))
    (when (and (pair? keys) (memq key keys))
      (buffer-set-local! buf 'dirty? (filter (lambda (k) (not (eq? k key))) keys)))))

;; run buffer-refresh-hook for BUF when it has pending work; the keys go
;; first, so a handler that marks again stays pending
(unless (boundp '*shown-epochs*) (set-symbol-value! '*shown-epochs* '()))

(effects! '(read))
;; unique live buffers currently shown in any window of any frame
(defun (visible-buffers-all)
  "unique live buffers currently shown in any window of any frame"
  (declare (domain buffers) (effects read))
  (let loop ((ws (window-list-all)) (acc '()))
    (if (null? ws)
        (reverse acc)
        (let ((b (cadr (car ws))))
          (if (or (member b acc) (not (buffer-exists? b)))
              (loop (cdr ws) acc)
              (loop (cdr ws) (cons b acc)))))))

(effects! '(write))
;; stamp BUF as current for epoch KEY so showing BUF later skips re-running it
(defun (buffer-epoch-current! buf key)
  "mark BUF current for epoch KEY so showing BUF skips re-running it"
  (declare (domain buffers) (effects write))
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
(defun (buffer-invalidate-all! key fn)
  "bump epoch KEY, run FN on visible buffers now, and defer hidden buffers until shown"
  (declare (domain buffers) (effects write execute))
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

(defun (buffer-refresh-pending! buf)
  "run buffer-refresh-hook for BUF's pending keys now and clear them"
  (declare (domain buffers) (effects write))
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
(defun (buffer-shown? buf)
  "#t when a window in any frame shows BUF"
  (declare (domain buffers) (effects read))
  (and (member buf (map cadr (window-list-all))) #t))

(defun (buffer-when-shown! buf key thunk &optional now?)
  "run THUNK now when BUF is shown (or NOW?), else keep the newest THUNK for KEY and run it once when a window shows BUF"
  (declare (domain buffers) (effects write))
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
(defun (buffer-when-visible! buf key thunk)
  "- run THUNK now only when a window shows BUF, else keep the newest THUNK for KEY and run it once when shown"
  (declare (domain buffers) (effects write execute))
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

(defun (buffer-request-refresh! buf key thunk)
  "- coalesce reload requests by KEY; run the latest THUNK on the UI lane when BUF is visible"
  (declare (domain buffers) (effects write execute))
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


(add-hook! 'buffer-shown-hook 'buffer-refresh-pending!)
(add-hook! 'buffer-refresh-hook 'buffer-when-shown--run!)
(add-hook! 'window-configuration-change-hook 'buffer-refresh-visible!)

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
(defun (marginalia! category fn)
  "FN turns one candidate of CATEGORY ('file 'buffer 'command) into the text beside it; replaces the annotator for that category"
  (declare (domain commands) (effects write))
  (registry-register! 'marginalia category fn))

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
(defun (annotate category names)
  "NAMES as (LABEL HINT) candidates, through CATEGORY's annotator; NAMES unchanged when nothing registered one"
  (declare (domain commands) (effects read))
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


;;; --- renaming a buffer ---------------------------------------------------------
;;; buffer-rename! is the mechanism: the buffer keeps its process, so text,
;;; point, locals, overlays and undo all survive. What does NOT survive is
;;; state OTHER things key by the old name — a change hook, a pointer from
;;; another buffer. Each owner fixes its own, here.

;; buffer-renamed-hook: (FN OLD NEW)
;; the rename the editor uses: mechanism, then every owner of name-keyed
;; state. Returns the new name, or #f when the name is taken.
(defun (rename-buffer! old new)
  "rename a buffer; runs buffer-renamed-hook"
  (declare (domain commands) (effects write))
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
(defun (window-configuration-changed!)
  "run window-configuration-change-hook"
  (declare (domain commands) (effects write))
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
(defun (switch-to-buffer! buf)
  "show in the active window; a buffer of another group switches the frame to that group first; an ungrouped buffer takes the window and the frame leaves its group"
  (declare (domain buffers) (effects write display))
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
(defun (switch-to-buffer-here! buf)
  "show in the active window whatever the group: the mechanism a layout, a swap, or a restore uses"
  (declare (domain buffers) (effects write display))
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


;;; --- context providers --------------------------------------------------------
;;; Every chat and agent send says what the user is looking at: one line for
;;; each visible buffer, the last focused first, with its mode and the line
;;; its window shows point on. Only the name rides, never the text, so
;;; "this" in a chat means the thing in the other window and the agent reads
;;; it itself. A mode adds what a line cannot say with
;;; (register-context-provider! "notmuch-mode" fn), where fn takes the
;;; buffer name and returns a short description or #f.

;; the provider of a mode is the keyed hook (context-provider MODE)
(defun (register-context-provider! mode fn)
  "FN buf -> description of what the user is looking at, or #f; chat/agent sends prepend it"
  (declare (domain chat) (effects write))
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
(defun (editor-context exclude &optional skip)
  "one line per visible buffer: name, mode, line at point and what its provider adds, the last focused first; \"\" if none"
  (declare (domain editing) (effects read))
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

(define *embark-actions* (if (boundp '*embark-actions*) *embark-actions* '()))  ; ((type ((name fn) ...)) ...)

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


(domain! 'unknown)
(effects! '(unknown))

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
(define *buffer-seen-stamps* (if (boundp '*buffer-seen-stamps*) *buffer-seen-stamps* '()))

(define (buffer-seen-memo b)
  (let ((e (assoc b *buffer-seen-stamps*))) (and e (cadr e))))

(define (buffer-seen-memo! b t)
  (set! *buffer-seen-stamps* (alist-put *buffer-seen-stamps* b t)))

;; when the local was last written; the memo itself stays exact
(define *buffer-seen-written* (if (boundp '*buffer-seen-written*) *buffer-seen-written* '()))

(defun (buffer-note-seen! b)
  "stamp NAME as seen now, at most one write a minute"
  (declare (domain buffers) (effects write))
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

(defun (buffer-last-seen b)
  "unix seconds when NAME was last shown in the active window, or #f; reads without waking a dormant buffer"
  (declare (domain buffers) (effects read))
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

(defun (buffer-create name)
  "create if missing"
  (declare (domain buffers) (effects write))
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
(defun (defwrite-rule! name reason confirmable? pred)
  "add or replace a write rule; PRED reads (PATH SOURCE) and answers #t to refuse"
  (declare (domain buffers) (effects write))
  (set! *write-rules*
        (append (alist-delete *write-rules* name)
                (list (list name reason confirmable? pred))))
  name)

(defun (write-rules)
  "the rules that decide which writes happen, as (NAME REASON CONFIRMABLE? PRED) records"
  (declare (domain buffers) (effects read))
  *write-rules*)

(define (write-rule-name r) (car r))
(define (write-rule-reason r) (cadr r))
(define (write-rule-confirmable? r) (caddr r))
(define (write-rule-pred r) (cadr (cddr r)))

;; #f when the write is allowed, else the reason it is not.
(defun (write-refusal path source permitted?)
  "#f when the write is allowed, else the reason it is not"
  (declare (domain buffers) (effects read))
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
(defun (allow-one-write! path)
  "let the next write to PATH set the confirmable rules aside; a person's answer buys this, and it is spent once"
  (declare (domain buffers) (effects write))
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

(defun (buffer-save! &optional path)
  "save the current buffer to its path; with PATH, save there and adopt PATH"
  (declare (domain buffers) (effects write))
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


(domain! 'files)
(effects! '(read))

;; Where a .scm file may live: every load-path directory, the home, and
;; whatever the user adds here to work on Scheme somewhere else.
(defvar '*scheme-write-roots* '())
(public! '*scheme-write-roots* "Extra directories where writing a new .scm file is allowed")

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
(defun (save-buffer-named! b)
  "save another buffer; the window goes back where it was"
  (declare (domain files) (effects write))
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
(defun (find-file path &optional session-only? unread?)
  "open PATH in a buffer and return its name; PERSISTENT? #f opens it for this session only, READ? #f binds the buffer to the path without reading it"
  (declare (domain buffers) (effects read external))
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

(defun (path-split input)
  "PATH as (DIR NAME): DIR keeps its trailing slash, \"\" when PATH has none"
  (declare (domain files) (effects pure))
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

(defun (read-file-name prompt k)
  "prompt with filename completion from default-directory; K gets the typed path"
  (declare (domain interaction) (effects write display))
  (read-file-name-initial prompt (default-directory) k))

;; Emacs' abbreviate-file-name: the home directory is "~". A modeline or a
;; prompt says the short form; the buffer keeps the absolute path.
(defun (abbreviate-file-name path)
  "PATH with the home directory written as ~"
  (declare (domain files) (effects pure))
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
(defun (compos-temp-dir)
  "the folder for files one call writes and forgets: $TMPDIR/compos, which the OS clears"
  (declare (domain files) (effects read))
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
(defun (compos-temp-file name)
  "the path of NAME in the temp folder, the folder made"
  (declare (domain files) (effects write))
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

(defun (visit path0 &optional group)
  "open a file; GROUP joins it to that context; /ssh:HOST:/PATH opens over ssh"
  (declare (domain buffers) (effects write display))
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

(defun (find-file-read &optional group)
  "prompt for a file and join it to GROUP; no GROUP keeps it ungrouped"
  (declare (domain buffers) (effects write display))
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
(defun (buffer-context-switch! b)
  "show BUF in its own context: its group or its window"
  (declare (domain commands) (effects write display))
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
(defun (buffer-kill-repair name)
  "the window repair after BUF is killed; packages advise it"
  (declare (domain commands) (effects write))
  (or (run-hook-with-args-until-success 'buffer-kill-repair name) (lambda () #f)))

;; An editor always has somewhere live to land. A kill of the last live
;; buffer makes *scratch* first, so the windows fall to it; *scratch* that
;; is itself the last stays. A minibuffer is no place to land: a name with
;; a leading space does not count.
(define (scratch--last-kill? name)
  (and (buffer-exists? name)
       (null? (filter (lambda (b) (not (or (equal? b name) (string-prefix? " " b))))
                      (buffer-list)))))

(defun (buffer-kill! buf)
  "kill a buffer; repoint its windows first"
  (declare (domain buffers) (effects destroy))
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

(defun (kill-buffer-confirm! target done)
  "confirm before discarding modified file text, then call DONE with #t when killed"
  (declare (domain buffers) (effects destroy))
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


(marginalia! 'command command-annotation)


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

(defun (buffer-link &optional buf line)
  "a URL that opens the buffer here; no NAME means this buffer at point"
  (declare (domain buffers) (effects read))
  (let ((name (or buf (current-buffer)))
        (n (or line (if buf #f (line-number-at-pos (point))))))
    (string-append (buffer-link-base) "/b/" (url-encode name)
                   (if n (string-append "?line=" (number->string n)) ""))))

(defun (compos-link &optional buf line)
  "an compos:// URL for the buffer and line; no NAME means this buffer at point"
  (declare (domain buffers) (effects read))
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
(defun (open-buffer-link! name line)
  "show the buffer a link names; LINE may be #f"
  (declare (domain buffers) (effects write display))
  (cond ((buffer-known? name) (switch-to-buffer! name))
        ((file-exists? name) (visit name))
        (else (message (string-append "Dead link: no buffer " name))))
  (when (and line (buffer-exists? name))
    (goto-char! (line-start-position line))
    (recenter!)))

(domain! 'unknown)
(effects! '(unknown))

