;;; agent-transcript.scm --- Agent transcript state and rendering.
;;;
;;; This module owns transcript blocks, overlays, folds, tool cards, waiting
;;; state, queued rows, and paragraph reveal. All offsets are buffer bytes.

(require 'window)
(require 'mermaid)

(domain! 'chat)
(effects! '(write))
(category! 'chat)

(defface! 'agent-tool 'fg "#7aa2f7")

(defface! 'agent-thought 'fg "#787c99")

(defface! 'agent-permission 'fg "#e0af68")

(defface! 'agent-question 'fg "#7aa2f7")

(defface! 'agent-meta 'fg "#787c99")

(defface! 'agent-queued 'fg "#565a6e")

(define (agent-buffer slug) (string-append "*agent: " slug "*"))

(define (agent-buf slug)
  ;; the runtime is the authority on its own buffer. Slugs restart at a1
  ;; on every boot, so a restored buffer can carry a stale local that
  ;; claims a live slug; the index alone then routes events to the wrong
  ;; chat. The index stays as the fallback for a slug with no live runtime.
  (or (and (member slug (agent-list))
           (let ((b (plist-get (agent-info slug) 'buffer)))
             (and b (buffer-exists? b) b)))
      (let ((hit (find (lambda (r) (equal? (cadr r) slug)) (agent-buf--index))))
        (if hit (car hit) (agent-buffer slug)))))

(define (agent-buf--index)
  ;; (NAME SLUG) for every awake buffer with an agent, from meta.db in one
  ;; query, not a buffer-local read per buffer: a chat's modeline asks for
  ;; every child it spawned, and the scan cost the orchestrator 8 s a key on
  ;; vidura. Kept for the job while the buffer count stands still.
  (let* ((n (length (buffer-list)))
         (old (job-local 'agent-buf-index)))
    (if (and (pair? old) (eqv? (car old) n))
        (cdr old)
        (let ((ix (filter (lambda (r) (and (cadr r) (buffer-exists? (car r))))
                          (cadr (buffer-rows '(agents #t hidden #t context-only #t fields (agent)))))))
          (job-local-set! 'agent-buf-index (cons n ix))
          ix))))

(define (agent-slug-of buf) (buffer-local-value 'agent-slug buf))

(define (agent-status slug)
  ;; a runtime whose buffer was killed is dead too: a revive rebuilt the
  ;; chat as a new buffer, and every reply the old runtime renders is
  ;; dropped, so the chat looks like it ignores what you type
  (let ((info (agent-info slug)))
    (if (and info (string? (plist-get info 'buffer)))
        (plist-get info 'status)
        'dead)))

;; A streamed block arrives as many deltas with one face. A range that
;; starts where the newest range ends, with the same face, extends that
;; range. Before this, each delta added its own range: one thinking
;; stream left 41,000 ranges in 'agent-overlays, and every later read of
;; any local copied them all.
(define (agent--overlay-join r ovs)
  (if (and (pair? ovs)
           (equal? (nth 2 (car ovs)) (nth 2 r))
           (= (nth 1 (car ovs)) (nth 0 r)))
      (cons (list (nth 0 (car ovs)) (nth 1 r) (nth 2 r)) (cdr ovs))
      (cons r ovs)))

;; OVS with every adjacent same-face pair joined. OVS is newest first, and
;; so is the result. A chat saved before the join above holds one range
;; per delta; restore runs this once over it.
(define (agent-overlays-coalesce ovs)
  (let loop ((rest (reverse ovs)) (acc '()))
    (if (null? rest)
        acc
        (loop (cdr rest) (agent--overlay-join (car rest) acc)))))

(define (agent-add-overlay! buf s e face)
  (let ((ranges (agent--overlay-join (list s e face)
                                     (or (buffer-local-value 'agent-overlays buf) '()))))
    (buffer-set-local! buf 'agent-overlays ranges)
    (overlay-set! buf 'agent ranges)))

(define (agent-apply-folds! buf)
  (fold-set! buf 'agent
    (let loop ((fs (or (buffer-local-value 'agent-folds buf) '())) (acc '()))
      (cond ((null? fs) acc)
            ((car (cdr (cdr (car fs)))) (loop (cdr fs) acc)) ; open — not hidden
            (else (loop (cdr fs)
                        (cons (list (car (car fs)) (car (cdr (car fs)))) acc)))))))

(define (agent-add-fold! buf s e)
  (buffer-set-local! buf 'agent-folds
    (cons (list s e #f) (or (buffer-local-value 'agent-folds buf) '())))
  (agent-apply-folds! buf))

(define (agent-open-cards buf) (fold-keys buf 'agent-open-cards))

(define (agent-card-open? buf id) (fold-key? buf 'agent-open-cards id))

(effects! '(read))
(public! 'agent-open-cards
  "(agent-open-cards BUF) — the ids of the tool cards open in chat BUF")
(public! 'agent-card-open?
  "(agent-card-open? BUF ID) — #t when the tool card ID is open in chat BUF")
(effects! '(write))

(define (agent-card-set-open! buf id open?)
  (fold-key-set! buf 'agent-open-cards id open?)
  ;; the plain view's fold over the tool body follows, when one exists
  (let ((entry (assoc id (or (buffer-local-value 'agent-tool-bodies buf) '()))))
    (when entry
      (let ((s (car (cdr entry))))
        (buffer-set-local! buf 'agent-folds
          (map (lambda (f)
                 (if (= (car f) s) (list (car f) (car (cdr f)) open?) f))
               (or (buffer-local-value 'agent-folds buf) '())))
        (agent-apply-folds! buf)))))

(define (agent-card-toggle! buf id)
  (agent-card-set-open! buf id (not (agent-card-open? buf id))))

(define (agent-set-verbosity! level)
  (let ((buf (current-buffer)))
    (buffer-set-local! buf 'agent-verbosity level)
    ;; the header line's switch says the level, and the transcript shows it
    (dashboard--sync! buf)
    (chat-view-sync! buf)))

(define-command "agent-verbosity-info" "Show summaries and only the latest tool title in each burst"
  (lambda () (agent-set-verbosity! "info")))

(define-command "agent-verbosity-log" "Show summaries and every compact tool call"
  (lambda () (agent-set-verbosity! "log")))

(define-command "agent-verbosity-summary" "Show only the prompts and the summaries"
  (lambda () (agent-set-verbosity! "summary")))

(define (agent-card-at-fold buf s)
  (let loop ((es (or (buffer-local-value 'agent-tool-bodies buf) '())))
    (cond ((null? es) #f)
          ((= (car (cdr (car es))) s) (car (car es)))
          (else (loop (cdr es))))))

(define-command "agent-toggle-fold" "Toggle the transcript fold at or around point"
  (lambda ()
    (let* ((buf (current-buffer))
           (p (point))
           ;; the fold point is on: header line just above, or inside
           (hit (let loop ((fs (or (buffer-local-value 'agent-folds buf) '())))
                  (cond ((null? fs) #f)
                        ((and (>= p (- (car (car fs)) 120))
                              (< p (car (cdr (car fs)))))
                         (car fs))
                        (else (loop (cdr fs))))))
           (id (and hit (agent-card-at-fold buf (car hit)))))
      (cond ((not hit) (message "no fold here"))
            ;; a tool body: the card open-state owns both views
            (id (agent-card-toggle! buf id))
            (else
             (buffer-set-local! buf 'agent-folds
               (map (lambda (f)
                      (if (= (car f) (car hit))
                          (list (car f) (car (cdr f)) (not (car (cdr (cdr f)))))
                          f))
                    (buffer-local-value 'agent-folds buf)))
             (agent-apply-folds! buf)))))
  'modes '(chat-mode))

(define (agent-blocks buf) (or (buffer-local-value 'agent-blocks buf) '()))
(public! 'agent-blocks "(agent-blocks BUF) — the transcript blocks of chat BUF, newest first, as (START END KIND META...)")
(catalog-meta! 'function "agent-blocks" 'effects '(read))

(define (agent-block-push! buf start end kind meta)
  (buffer-set-local! buf 'agent-blocks
    (cons (append (list start end kind) meta) (agent-blocks buf))))

(define (agent-block-extend-or-push! buf start end kind)
  (let ((bs (agent-blocks buf)))
    (if (and (not (null? bs))
             (equal? (car (cdr (cdr (car bs)))) kind)
             (= (car (cdr (car bs))) start))
        (buffer-set-local! buf 'agent-blocks
          (cons (append (list (car (car bs)) end kind)
                        (cdr (cdr (cdr (car bs)))))
                (cdr bs)))
        (agent-block-push! buf start end kind '()))))

;; DURATION is the call's duration-ms from the backend, or #f. A #f
;; keeps the value the block already holds, so an argument-only close
;; never erases the timing a completion wrote.
(define (agent-block-close-tool! buf id end status duration)
  (buffer-set-local! buf 'agent-blocks
    (let loop ((bs (agent-blocks buf)) (acc '()))
      (cond ((null? bs) (reverse acc))
            ((and (equal? (nth 2 (car bs)) "tool")
                  (equal? (nth 3 (car bs)) id))
             (let ((b (car bs)))
               (append (reverse acc)
                       (cons (list (nth 0 b) end "tool" id
                                   (nth 4 b) (nth 5 b) status (nth 7 b)
                                   (or duration
                                       (and (> (length b) 8) (nth 8 b))))
                             (cdr bs)))))
            (else (loop (cdr bs) (cons (car bs) acc)))))))

(define (agent--tool-block buf id)
  (let loop ((bs (agent-blocks buf)))
    (cond ((null? bs) #f)
          ((and (equal? (nth 2 (car bs)) "tool")
                (equal? (nth 3 (car bs)) id))
           (car bs))
          (else (loop (cdr bs))))))

(define (agent-block-retitle! buf id title)
  (buffer-set-local! buf 'agent-blocks
    (map (lambda (b)
           (if (and (equal? (nth 2 b) "tool") (equal? (nth 3 b) id))
               (list (nth 0 b) (nth 1 b) "tool" id title
                     (nth 5 b) (nth 6 b) (nth 7 b))
               b))
         (agent-blocks buf))))

(define (agent-block-drop-kind! buf kind)
  (buffer-set-local! buf 'agent-blocks
    (let loop ((bs (agent-blocks buf)) (acc '()))
      (cond ((null? bs) (reverse acc))
            ((equal? (car (cdr (cdr (car bs)))) kind) (loop (cdr bs) acc))
            (else (loop (cdr bs) (cons (car bs) acc)))))))

(define (agent-block-drop-one! buf kind title)
  "drop the oldest block of KIND in chat BUF whose title is TITLE; the other blocks stay"
  (when (buffer-exists? buf)
    (buffer-set-local! buf 'agent-blocks
      (reverse
       (let loop ((bs (reverse (agent-blocks buf))) (acc '()))
         (cond ((null? bs) (reverse acc))
               ((and (equal? (nth 2 (car bs)) kind)
                     (> (length (car bs)) 3)
                     (equal? (nth 3 (car bs)) title))
                (append (reverse acc) (cdr bs)))
               (else (loop (cdr bs) (cons (car bs) acc)))))))))

(define (agent-block-question-answered? b)
  (and (equal? (nth 2 b) "question") (> (length b) 7) (string? (nth 7 b))))

(define (agent-block-drop-open-questions! buf)
  "drop unanswered question blocks from BUF, keeping answered ones in the transcript"
  (when (buffer-exists? buf)
    (buffer-set-local! buf 'agent-blocks
      (filter (lambda (b) (or (not (equal? (nth 2 b) "question"))
                              (agent-block-question-answered? b)))
              (agent-blocks buf)))))

(define (agent-block-answer-question! buf qid answer)
  "record ANSWER on BUF's question block QID so the card stays in the transcript"
  (when (buffer-exists? buf)
    (buffer-set-local! buf 'agent-blocks
      (map (lambda (b)
             (if (and (equal? (nth 2 b) "question")
                      (equal? (value->string (nth 3 b)) (value->string qid))
                      (not (agent-block-question-answered? b)))
                 (append (take-n b 7) (list answer))
                 b))
           (agent-blocks buf)))))

(define (agent-excise-range! buf start end)
  (let ((len (- end start)))
    (when (> len 0)
      (buffer-delete-range! buf start len)
      (buffer-set-local! buf 'agent-blocks
        (agent--excise-blocks (agent-blocks buf) start end))
      (let ((ovs (agent--excise-ranges
                   (or (buffer-local-value 'agent-overlays buf) '()) start end)))
        (buffer-set-local! buf 'agent-overlays ovs)
        (overlay-set! buf 'agent ovs))
      (buffer-set-local! buf 'agent-folds
        (agent--excise-ranges (or (buffer-local-value 'agent-folds buf) '()) start end))
      (agent-apply-folds! buf)
      (let ((w (buffer-local-value 'agent-waiting buf)))
        (when w
          (cond ((>= (car w) end)
                 (buffer-set-local! buf 'agent-waiting
                   (list (- (car w) len) (- (nth 1 w) len))))
                ((and (>= (car w) start) (<= (nth 1 w) end))
                 (buffer-set-local! buf 'agent-waiting #f)))))
      (let ((p (buffer-local-value 'agent-prose-from buf)))
        (when p
          (cond ((>= p end) (buffer-set-local! buf 'agent-prose-from (- p len)))
                ((> p start) (buffer-set-local! buf 'agent-prose-from start)))))
      ;; 'agent-saved-mark is a marker local now — the buffer moved it
      ;; with the delete itself. A shift written here reads a value the
      ;; buffer already adjusted and moves it twice.
      )))

(define (agent--excise-pos p start end len)
  (cond ((<= p start) p)
        ((>= p end) (- p len))
        (else start)))

(define (agent--excise-ranges ranges start end)
  (let ((len (- end start)))
    (let loop ((rs ranges) (acc '()))
      (if (null? rs)
          (reverse acc)
          (let* ((r (car rs))
                 (s (agent--excise-pos (nth 0 r) start end len))
                 (e (agent--excise-pos (nth 1 r) start end len)))
            (loop (cdr rs)
                  (if (>= s e)
                      acc
                      (cons (cons s (cons e (cdr (cdr r)))) acc))))))))

(define (agent--excise-blocks blocks start end)
  (let ((len (- end start)))
    (map (lambda (b)
           (if (and (equal? (nth 2 b) "tool") (number? (nth 7 b)))
               (append
                 (list (nth 0 b) (nth 1 b) "tool" (nth 3 b) (nth 4 b)
                       (nth 5 b) (nth 6 b)
                       (agent--excise-pos (nth 7 b) start end len))
                 ;; keep the duration field an excise does not touch
                 (if (> (length b) 8) (list (nth 8 b)) '()))
               b))
         (agent--excise-ranges blocks start end))))

(define (agent-finalize-running-tools! buf status)
  (let ((ids
          (map (lambda (b) (nth 3 b))
               (filter (lambda (b)
                         (and (equal? (nth 2 b) "tool")
                              (equal? (nth 6 b) "running")))
                       (agent-blocks buf)))))
    (unless (null? ids)
      (buffer-set-local! buf 'agent-blocks
        (map (lambda (b)
               (if (and (equal? (nth 2 b) "tool")
                        (member (nth 3 b) ids))
                   (list (nth 0 b) (nth 1 b) "tool" (nth 3 b)
                         (nth 4 b) (nth 5 b) status (nth 7 b))
                   b))
             (agent-blocks buf)))
      (fold-keys-set! buf 'agent-open-cards
        (filter (lambda (id) (not (member id ids)))
                (agent-open-cards buf))))))

(defcustom 'agent-tool-body-limit 2000
  "How many bytes of a tool result a card body shows. The model still gets all of it."
  'group 'chat 'type 'integer)

(defcustom 'agent-tool-title-limit 72
  "How many bytes of a tool call's main argument the card's title shows."
  'group 'chat 'type 'integer)

(define (agent-first-line s)
  (let ((i (string-index s "\n")))
    (if i (substring-bytes s 0 i) s)))

(define (agent-clip s n)
  (if (> (string-byte-length s) n) (substring-bytes s 0 n) s))

(define (agent-tool-primary args)
  (cond ((string? args) args)
        ((pair? args)
         (or (plist-get args 'code) (plist-get args 'query)
             (plist-get args 'path) (plist-get args 'name)
             (plist-get args 'command) (plist-get args 'file_path)
             (plist-get args 'url) (plist-get args 'pattern)
             (plist-get args 'prompt)
             (agent-tool--first-string args)))
        (else #f)))

(define (agent-tool--first-string args)
  (let loop ((ps args))
    (cond ((null? ps) #f)
          ((null? (cdr ps)) #f)
          ((and (string? (nth 1 ps))
                (not (equal? (string-trim (nth 1 ps)) "")))
           (nth 1 ps))
          (else (loop (cdr (cdr ps)))))))

(define (agent-tool-name-display name)
  (if (string-prefix? "mcp__" name)
      (let* ((rest (substring-bytes name 5 (string-byte-length name)))
             (i (string-index rest "__")))
        (if i
            (string-append (substring-bytes rest 0 i) ":"
                           (substring-bytes rest (+ i 2) (string-byte-length rest)))
            name))
      name))

(define (agent-tool-args e)
  (let ((json (plist-get e 'input)))
    (and (string? json) (json-parse json))))

;; Every eval call in a session names the same tool. The code argument
;; names the call better: its head symbol is the verb, the rest is the
;; argument. So "compos/eval-scheme: (code-read X)" titles as
;; "code-read: X".
(define (agent-eval-tool? name)
  (and (string? name) (string-suffix? "eval-scheme" name)))

;; "(head rest...)" -> (head "rest...") when head is a plain symbol; #f
;; when the text is not a call form. The outer closer leaves the rest.
(define (agent-sexp-head-split v)
  (let ((t (string-trim v)))
    (and (string-prefix? "(" t)
         (let* ((n (string-byte-length t))
                (inner (substring-bytes t 1 n))
                (isp (string-index inner " "))
                (inl (string-index inner "\n"))
                (i (cond ((and isp inl) (min isp inl))
                         (isp isp)
                         (else inl))))
           (let* ((head (if i (substring-bytes inner 0 i) inner))
                  (head (if (string-suffix? ")" head)
                            (substring-bytes head 0 (- (string-byte-length head) 1))
                            head))
                  (rest (if i (string-trim (substring-bytes inner (+ i 1)
                                             (string-byte-length inner)))
                            ""))
                  (rest (if (string-suffix? ")" rest)
                            (substring-bytes rest 0 (- (string-byte-length rest) 1))
                            rest)))
             (and (> (string-byte-length head) 0)
                  (not (string-index head "("))
                  (not (string-index head "\""))
                  (list head rest)))))))

;; A full path in a card title is mostly noise: show it relative to its
;; repository root, or with ~ for home, and leave every non-path alone.
(define (agent--dir-of p)
  (let loop ((parts (string-split p "/")) (acc '()))
    (if (or (null? parts) (null? (cdr parts)))
        (string-join (reverse acc) "/")
        (loop (cdr parts) (cons (car parts) acc)))))

(define (agent-path-abbrev p)
  (if (and (string? p) (string-prefix? "/" p))
      (let ((root (git-root (agent--dir-of p))))
        (if (and (string? root)
                 (string-prefix? (string-append root "/") p))
            (substring p (+ (string-length root) 1) (string-length p))
            (abbreviate-file-name p)))
      p))

(define (agent-tool-title e)
  (let ((name (plist-get e 'name))
        (args (agent-tool-args e)))
    ;; a refining update carries no name, and the wire's nil is true
    (if (not (string? name))
        (or (plist-get e 'title) "tool")     ; an adapter's own title
        (let ((v (agent-path-abbrev (and args (agent-tool-primary args))))
              (shown (agent-tool-name-display name)))
          (if (and v (string? v) (not (equal? (string-trim v) "")))
              (let ((sx (and (agent-eval-tool? name) (agent-sexp-head-split v))))
                (if sx
                    (if (equal? (car (cdr sx)) "")
                        (car sx)
                        (string-append (car sx) ": "
                          (agent-clip (string-trim (agent-first-line (car (cdr sx))))
                                      agent-tool-title-limit)))
                    (string-append shown ": "
                      (agent-clip (string-trim (agent-first-line v)) agent-tool-title-limit))))
              shown)))))

(define (agent-tool-input-text e)
  (let* ((args (agent-tool-args e))
         (v (and args (agent-tool-primary args))))
    (cond ((not args) "")
          ((null? args) "")
          ((and v (string? v)) (string-append (string-trim v) "\n\n"))
          (else (string-append (string-trim (plist-get e 'input)) "\n\n")))))

(define (agent-tool-refine! slug buf e)
  (let ((input (plist-get e 'input)))
    (when (and (string? input) (not (equal? input "")))
      (let ((entry (agent--tool-block buf (plist-get e 'id))))
        (when (and entry
                   (number? (nth 7 entry))
                   (<= (nth 1 entry) (nth 7 entry)))
          ;; the update names no tool: the call that opened it did
          (let* ((known (assoc (plist-get e 'id)
                               (or (buffer-local-value 'chat-tool-pending buf) '())))
                 (e (if (and (not (string? (plist-get e 'name)))
                             known (string? (nth 1 known)))
                        (append (list 'name (nth 1 known)) e)
                        e))
                 (title (agent-tool-title e))
                 (kind (nth 5 entry))
                 (args (agent-tool-input-text e)))
            (unless (equal? title (nth 4 entry))
              (agent-block-retitle! buf (plist-get e 'id) title)
              (when (equal? (nth 6 entry) "running")
                (chat-activity! buf (string-append "tool · " title))))
            ;; the tool-call path saw no input, so code.scm could not see
            ;; a code edit either — report the call again, now complete
            (when (boundp (quote code-agent-note-tool!))
              (code-agent-note-tool! buf title kind args))
            (unless (equal? args "")
              (agent-render! slug args #f)
              (agent-block-close-tool! buf (plist-get e 'id)
                (agent-mark slug)
                (nth 6 entry)
                #f))))))))

(define (agent-tool-update-text e)
  (let ((out (plist-get e 'output)))
    (if (not (string? out))
        (or (plist-get e 'text) "")          ; an adapter's own rendering
        (let ((s (string-trim out)))
          (cond ((equal? s "") "")
                ((> (string-byte-length s) agent-tool-body-limit)
                 (string-append (substring-bytes s 0 agent-tool-body-limit) "\n[…]\n"))
                (else (string-append s "\n")))))))

(define (agent-render! slug text face)
  (let ((buf (agent-buf slug))
        (start (agent-mark slug)))
    (agent-append! slug text)
    (when face
      (agent-add-overlay! buf start (+ start (string-byte-length text)) face))
    ;; agent-append! moves 'agent-saved-mark itself, in the same buffer
    ;; message as the insert. Setting it here as well is a second frame in
    ;; which the mark is stale, and the input row shows the marker.
    start))

(define (chat-activity! buf label)
  (when (and buf (buffer-exists? buf))
    (unless (equal? (buffer-local-value 'chat-activity buf) label)
      ;; Tool activity lives in the chat UI alone. It never overwrites the
      ;; user's echo area and never adds a line to *Messages*.
      (buffer-set-local! buf 'chat-activity label))))

;; A thought run streams as many deltas; only the label on the activity
;; row shows the reasoning while it runs. The transcript gets the whole
;; run as ONE thought block, written when the first non-thought event
;; follows the run (agent-thought-reveal!). Before this, every delta
;; appended its own text: one long reasoning stream made one buffer
;; write, one re-decorate, and one transcript diff per token, and the
;; input row starved behind them.
(define *agent-thought-tails* '())

;; A new label only every N deltas. The tail still accumulates on every
;; token; the chat-activity buffer-local — and the repaint it broadcasts —
;; is spared most of them.
(define *agent-thought-label-every* 4)

;; An entry is (SLUG TAIL COUNT CHUNKS-REV). TAIL is the newest 240
;; bytes, for the label. CHUNKS-REV is the whole run as a reversed delta
;; list: one delta costs one cons, and the reveal joins the list once.
(define (agent-thought-note! slug delta)
  (let* ((entry (assoc slug *agent-thought-tails*))
         (prev (if entry (cadr entry) ""))
         (count (if entry (caddr entry) 0))
         (chunks (if entry (car (cdr (cdr (cdr entry)))) '()))
         (grown (string-append prev delta))
         (n (string-byte-length grown))
         (tail (if (> n 240)
                   (substring-bytes grown (- n 240) n)
                   grown)))
    (set! *agent-thought-tails*
      (cons (list slug tail (+ count 1) (cons delta chunks))
            (alist-delete *agent-thought-tails* slug)))
    (and (= 0 (modulo count *agent-thought-label-every*)) tail)))

;; The whole buffered run as one string, or #f when none is buffered.
(define (agent-thought-full slug)
  (let ((entry (assoc slug *agent-thought-tails*)))
    (and entry
         (let ((chunks (car (cdr (cdr (cdr entry))))))
           (and (pair? chunks) (string-join (reverse chunks) ""))))))

(define (agent-thought-forget! slug)
  (set! *agent-thought-tails*
    (alist-delete *agent-thought-tails* slug)))

;; Write the buffered run to the transcript as one thought block. The
;; caller runs this before the first non-thought event of the run and at
;; turn-end. A dead agent has no transcript left to write into; discard
;; its buffered text instead.
(define (agent-thought-reveal! slug)
  (let ((full (agent-thought-full slug)))
    (when (and full (member slug (agent-list)))
      (let ((buf (agent-buf slug)))
        (agent-clear-waiting! buf)
        (let ((start (agent-render! slug full "agent-thought")))
          (agent-block-extend-or-push! buf start (agent-mark slug) "thought"))))
    (agent-thought-forget! slug)))

;; the byte where the current (in-progress) sentence begins in S. A
;; sentence terminator that is the final character means that sentence
;; just completed, so it stays visible whole until the next word begins.
(define (agent--tail-sentence s)
  (let ((n (string-byte-length s)))
    (let loop ((marks '("." "!" "?" "\n")) (best 0))
      (if (null? marks)
          best
          (let ((i (string-rindex s (car marks))))
            (loop (cdr marks)
                  (if (and i (< i (- n 1)))
                      (max best (+ i 1))
                      best)))))))

(define (agent-activity-preview tail)
  (let* ((text (string-trim (or tail "")))
         (n (string-byte-length text)))
    (if (equal? text "")
        "thinking…"
        (let* ((start (agent--tail-sentence text))
               (line (string-trim (substring-bytes text start n)))
               (shown (if (equal? line "") "thinking…"
                          (string-append "thinking · " line))))
          (if (> (string-byte-length shown) 160)
              (string-append (substring-bytes shown 0 159) "…")
              shown)))))

(define (agent-show-waiting! slug)
  (let ((buf (agent-buf slug)))
    ;; idempotent: a queued echo re-shows it, and the turn start shows it
    ;; again — one line, not two
    (unless (buffer-local-value 'agent-waiting buf)
      (let* ((text "⋯ thinking\n")
             (start (agent-render! slug text "agent-thought"))
             (end (+ start (string-byte-length text))))
        (buffer-set-local! buf 'agent-waiting (list start end))
        ;; the rich transcript renders blocks only — without this block
        ;; the waiting line is invisible text in the buffer
        (agent-block-push! buf start end "waiting" '())))))

(define (agent-clear-waiting! buf)
  (let ((w (buffer-local-value 'agent-waiting buf)))
    (when w
      (let* ((start (car w))
             (end (car (cdr w)))
             (size (buffer-size buf)))
        ;; An obsolete range is harmless runtime metadata. It must never
        ;; take the chat buffer process down or delete text that replaced the
        ;; waiting line while events crossed.
        (when (and (>= start 0) (>= end start) (<= end size)
                   (equal? (chat-view--slice buf start end)
                           "⋯ thinking\n"))
          ;; excise, not a bare delete: the line's own overlay must leave
          ;; 'agent-overlays, or the next overlay-set! re-applies its face
          ;; over the text that replaces the line
          (agent-excise-range! buf start end)))
      (agent-block-drop-kind! buf "waiting")
      ;; the excise above already moved 'agent-saved-mark. Do not set it
      ;; again from the runtime: the runtime's copy of the mark is gone,
      ;; and a value written from anywhere but the excise put the mark
      ;; outside the marker, which fed transcript text into the input row.
      (buffer-set-local! buf 'agent-waiting #f))))

(defcustom 'chat-stream-paragraphs #t
  "Reveal the reply one paragraph at a time. Set #f to reveal every chunk as it arrives."
  'group 'chat 'type 'boolean)

;; A reply reads as prose, so it took the serif slot. A reply is also
;; mostly code, paths, and names, so the serif slot is wrong as often as
;; it is right. The type is a setting, not a constant: the 'chat face's
;; family attribute publishes --chat-family, and .ag-prose reads it with
;; the serif slot as its fallback. Empty writes no variable, so empty
;; means serif and nothing in the stylesheet has to change.
(defcustom 'chat-font-family ""
  "The font of a chat reply, as a CSS font stack. Empty means the serif slot."
  'group 'chat
  'set (lambda (stack) (defface! 'chat 'family stack)))

(defface! 'chat 'family chat-font-family)

(define (agent-prose-note! buf start)
  (unless (buffer-local-value 'agent-prose-from buf)
    (buffer-set-local! buf 'agent-prose-from start)))

(define (agent-flush-prose! slug partial?)
  (let* ((buf (agent-buf slug))
         (raw (buffer-local-value 'agent-prose-from buf))
         ;; a stale local — restored from an older, longer incarnation of
         ;; the buffer — can point past the text. It can only throw below,
         ;; and the throw kills the event that carried it: drop it instead.
         (from0 (and raw
                     (if (and (<= raw (agent-mark slug))
                              (<= (agent-mark slug) (buffer-size buf)))
                         raw
                         (begin (buffer-set-local! buf 'agent-prose-from #f)
                                #f)))))
    (when from0
      (let* ((tail (chat-view--slice buf from0 (agent-mark slug)))
             (keep (if partial?
                       (let ((brk (string-rindex tail "\n\n")))
                         (if brk (+ brk 2) #f))
                       (string-byte-length tail))))
        (when (and keep (> keep 0))
          (agent-clear-waiting! buf)
          (let* ((from (buffer-local-value 'agent-prose-from buf))
                 (cut (+ from keep)))
            (agent-block-extend-or-push! buf from cut "prose")
            (buffer-set-local! buf 'agent-prose-from
              (if (< cut (agent-mark slug)) cut #f))))))))

(define (agent-sweep-waiting! buf)
  (for-each
    (lambda (b)
      (let ((start (nth 0 b)) (end (nth 1 b)))
        (when (and (>= start 0) (>= end start) (<= end (buffer-size buf))
                   (equal? (chat-view--slice buf start end)
                           "⋯ thinking\n"))
          (agent-excise-range! buf start end))))
    (filter (lambda (b) (equal? (nth 2 b) "waiting")) (agent-blocks buf)))
  (agent-block-drop-kind! buf "waiting"))

(define (agent-adopt-prose-tail! buf)
  (let ((from (buffer-local-value 'agent-prose-from buf)))
    (when from
      (let ((m (min (or (buffer-local-value 'agent-saved-mark buf) 0)
                    (buffer-size buf))))
        (when (< from m)
          (agent-block-extend-or-push! buf from m "prose")))
      (buffer-set-local! buf 'agent-prose-from #f))))

;; the rows are drawn from this local, and nothing else redraws the chat
;; until the turn's next event: a long tool call would hide a new row
(define (chat-queued-set! buf texts)
  (buffer-set-local! buf 'chat-queued (if (pair? texts) texts #f))
  (chat-view-sync! buf))

(define (agent-echo-queued! slug text)
  (let ((buf (agent-buf slug)))
    (chat-queued-set! buf (append (or (buffer-local-value 'chat-queued buf) '()) (list text)))))

(define (agent-pop-queued! buf text)
  ;; the first row that matches, not only the oldest: one row that never
  ;; matches must not hold every younger one in the queue
  (let* ((texts (or (buffer-local-value 'chat-queued buf) '()))
         (kept (let loop ((ts texts) (acc '()))
                 (cond ((null? ts) texts)
                       ((equal? (car ts) text) (append (reverse acc) (cdr ts)))
                       (else (loop (cdr ts) (cons (car ts) acc)))))))
    (buffer-set-local! buf 'chat-queued (if (null? kept) #f kept))))

(define (agent-discard-queued! buf)
  (buffer-set-local! buf 'chat-queued #f)
  (for-each (lambda (b) (agent-excise-range! buf (nth 0 b) (nth 1 b)))
            (filter (lambda (b) (equal? (nth 2 b) "queued"))
                    (agent-blocks buf))))

(define (agent-unqueue-renders-to-input! buf)
  (let* ((qs (filter (lambda (b) (equal? (nth 2 b) "queued")) (agent-blocks buf)))
         (texts (append (map (lambda (b) (nth 3 b)) (reverse qs))
                        (or (buffer-local-value 'chat-queued buf) '()))))
    (buffer-set-local! buf 'chat-queued #f)
    (unless (null? texts)
      (let ((draft (chat-input-text buf)))
        (for-each (lambda (b) (agent-excise-range! buf (nth 0 b) (nth 1 b))) qs)
        (chat-replace-input! buf
          (fold (lambda (acc t)
                  (if (equal? acc "") t (string-append acc "\n" t)))
                ""
                (if (equal? (string-trim draft) "")
                    texts
                    (append texts (list draft)))))))))

;;; --- the rich view: the chat as a block tree ----------------------------------
;;; A rich chat renders through the generic "blocks" mode. This section maps
;;; the block model ('agent-blocks, the open cards, the verbosity, the queue
;;; and the activity word) to the tree in 'render-blocks. The tree holds byte
;;; ranges, not text: the view draws the buffer's own bytes. A memo keeps the
;;; view of each transcript block, so a streamed event costs the views of the
;;; blocks it changed. chat-view-sync! runs after each event batch, after
;;; each command in a chat, and in the mode hook.

(effects! '(pure))

;; a rich chat: a transcript with a mark, and a view that is not plain
(define (chat-rich-view? buf)
  (and (number? (buffer-local-value 'agent-saved-mark buf))
       (equal? (buffer-local-value 'render-mode buf) "blocks")))

(define (chat-view--label text) (list 'tag "c-label" 'class "ag-label" 'text text))

(define (chat-view--text tag class text) (list 'tag tag 'class class 'text text))

;; the bytes S..E of BUF, clamped to the buffer
(define (chat-view--slice buf s e)
  (let* ((size (buffer-size buf))
         (a (max 0 (min s size)))
         (b (max a (min e size))))
    (if (= a b) "" (with-current-buffer buf (lambda () (buffer-substring a b))))))

(define (chat-view--tenths n)
  (string-append (number->string (quotient n 10)) "." (number->string (remainder n 10))))

;; "340ms", "1.4s", "2m 05s"; #f when the block has no duration
(define (chat-view-duration-label ms)
  (cond ((not (and (number? ms) (>= ms 0))) #f)
        ((< ms 1000) (string-append (number->string ms) "ms"))
        ((< ms 60000) (string-append (chat-view--tenths (quotient (+ ms 50) 100)) "s"))
        (else (string-append (number->string (quotient ms 60000)) "m "
                             (let ((sec (remainder (quotient ms 1000) 60)))
                               (string-append (if (< sec 10) "0" "") (number->string sec)))
                             "s"))))

;; what a call added to the context, from its byte count; #f below 4 bytes
(define (chat-view-token-label bytes)
  (let ((tokens (quotient bytes 4)))
    (cond ((< bytes 4) #f)
          ((< tokens 1000) (string-append "~" (number->string tokens) " tok"))
          (else (string-append "~" (chat-view--tenths (quotient (+ tokens 50) 100)) "k tok")))))

(define (chat-view--user kind class text)
  (list 'tag "c-user" 'class class
        'attrs (list (list "author" "user") (list "kind" kind))
        'children (list (chat-view--label "YOU")
                        (list 'tag "c-message-body" 'class "ag-user-text" 'text text))))

;; a child's turn-end notice folds like a thought: its header line is the
;; summary, and the reply it carries opens on demand
(define (chat-view--subagent-notice? text)
  (and (string? text) (string-prefix? "[subagent " text)))

(define (chat-view--subagent-notice text)
  (let ((lines (string-split text "\n")))
    (list 'tag "details" 'class "ag-thought ag-subagent"
          'attrs '(("author" "user") ("kind" "subagent"))
          'children (list (list 'tag "summary" 'text (car lines))
                          (list 'tag "c-message-body" 'class "ag-user-text"
                                'text (string-join (cdr lines) "\n"))))))

;; Programmatic continuations carry their author before they enter the
;; common prompt lane. The envelope survives queues and transcript replay.
(define (chat-view--agent-notice? text)
  (and (agent-wake-source text) #t))

(define (chat-view--agent-notice text)
  (let* ((source (agent-wake-source text))
         (body (substring-bytes text (+ 3 (string-byte-length source)) (string-byte-length text)))
         (head (car (string-split body "\n"))))
    (list 'tag "details" 'class "ag-thought ag-event"
          'attrs (list (list "author" "agent") (list "kind" "event") (list "source" source))
          'children
          (list (list 'tag "summary" 'text
                      (string-append (string-upcase (substring source 0 1))
                                     (substring source 1 (string-length source))
                                     " · " (agent-clip head 120)))
                (list 'tag "c-message-body" 'class "ag-user-text" 'text body)))))

;; A listener wake has its own summary and remains an event on replay.
(define (chat-view--event-notice? text)
  (and (string? text) (string-prefix? "[event] " text)))

(define (chat-view--event-summary text)
  (let* ((lines (string-split text "\n"))
         (head (if (> (length lines) 1) (nth 1 lines) (car lines)))
         ;; the event's own lines, newest first: past the two head lines,
         ;; less the closing line that says what became of the listener
         (body (let loop ((ls (if (> (length lines) 3) (list-tail lines 3) '())) (acc '()))
                 (cond ((null? ls) (if (pair? acc) (cdr acc) acc))
                       ((equal? (string-trim (car ls)) "") (loop (cdr ls) acc))
                       (else (loop (cdr ls) (cons (string-trim (car ls)) acc))))))
         ;; a short message is itself; long output says its outcome in a
         ;; result line ("31 tests, 0 failures"), else in its last line
         (line (cond ((null? body) #f)
                     ((let loop ((ls body))
                        (cond ((null? ls) #f)
                              ((re-match? "[0-9]+ (tests?|failures?|passed|failed|errors?)\\b" (car ls)) (car ls))
                              (else (loop (cdr ls))))))
                     (else (car body)))))
    (string-append "⚡ " head
                   (if line
                       (string-append " — " (if (> (string-length line) 96)
                                                (string-append (substring line 0 96) "…")
                                                line))
                       ""))))

(define (chat-view--event-notice text)
  (list 'tag "details" 'class "ag-thought ag-event"
        'attrs '(("author" "agent") ("kind" "event"))
        'children (list (list 'tag "summary" 'text (chat-view--event-summary text))
                        (list 'tag "c-message-body" 'class "ag-user-text" 'text text))))

(define (chat-view--user-text buf b)
  (if (and (> (length b) 3) (string? (nth 3 b)))
      (nth 3 b)
      (let ((t (string-trim (chat-view--slice buf (nth 0 b) (nth 1 b)))))
        (if (string-prefix? ">>> you: " t) (substring-bytes t 9 (string-byte-length t)) t))))

(define (chat-view--button class click label)
  (list 'tag "button" 'class class 'click click 'text label))

;; --- tool results -------------------------------------------------------------
;; A card shows its result readable; the transcript keeps the bytes. An MCP
;; result envelope unwraps to its first text, and JSON indents the way a
;; parse and encode gives it: a small object sorts its keys.

(define (chat-view--envelope-text item)
  (let ((v (and (pair? item) (symbol? (car item)) (plist-get item 'text))))
    (and (string? v) (not (equal? v "")) v)))

(define (chat-view--envelope-first items)
  (cond ((not (list? items)) #f)
        ((null? items) #f)
        ((chat-view--envelope-text (car items)) (chat-view--envelope-text (car items)))
        (else (chat-view--envelope-first (cdr items)))))

;; TEXT readable: an envelope's first text, JSON indented, else TEXT
(define (chat-view-tool-result-text text)
  (let* ((s (string-trim text))
         (v (and (string-prefix? "{" s) (json-parse s)))
         (found (and (pair? v) (symbol? (car v)) (chat-view--envelope-first (plist-get v 'content)))))
    (if found
        (or (json-format (string-trim found) #t) found)
        (or (json-format s #t) text))))

;; BODY with its last part, the result, readable; the input before it stays
(define (chat-view-tool-display-body body)
  (let* ((parts (string-split body "\n\n"))
         (n (length parts))
         (result (list-ref parts (- n 1)))
         (readable (chat-view-tool-result-text result)))
    (if (equal? readable result)
        body
        (string-join (append (take parts (- n 1)) (list readable)) "\n\n"))))

;; the line a closed card shows: the first line of what the call returned.
;; A call with input has its output after the first blank line.
(define (chat-view-tool-preview body)
  (let* ((s (string-trim body))
         (m (re-find "\\n\\s*\\n" s 0))
         (part (if m (substring-bytes s (cadr m) (string-byte-length s)) s))
         (line (car (string-split (chat-view-tool-result-text part) "\n")))
         (flat (re-replace-all "\\s+" line " ")))
    (if (> (string-length flat) 140) (substring flat 0 140) flat)))

;; the open card's body: SHOWN, with a JSON tail in the json grammar's colours
(define (chat-view--tool-body shown)
  (let* ((parts (string-split shown "\n\n"))
         (json (list-ref parts (- (length parts) 1)))
         (v (json-parse json)))
    (if (or (pair? v) (null? v))
        (list 'content (string-append
                         (html-escape (substring-bytes shown 0 (- (string-byte-length shown)
                                                                  (string-byte-length json))))
                         (highlight-html "json" json))
              'format "html")
        (list 'content shown 'format "raw"))))

;; the tool card: a controlled disclosure. The summary names the call; the
;; body is the call's own bytes, drawn with the tool result readable.
;; an open card's result: all of it, or its first chat-tool-body-max-bytes
;; and a button that draws the rest. The "full:ID" key in the open set
;; says the user asked for all of it, and a change to the set redraws.
(define (chat-view--tool-result id bs e shown open-cards)
  (let* ((cap (or chat-tool-body-max-bytes 0))
         (size (string-byte-length shown)))
    (if (or (<= cap 0) (<= size cap) (member (string-append "full:" id) open-cards))
        (list (append (list 'tag "pre" 'class "ag-body" 'range (list bs e))
                      (chat-view--tool-body shown)))
        (list (list 'tag "pre" 'class "ag-body" 'range (list bs e)
                    'content (substring shown 0 (min (string-length shown) cap)) 'format "raw")
              (chat-view--button "ag-btn earlier" (string-append "chat-card-full:" id)
                                 (string-append "Show all (" (number->string (quotient size 1024)) " KB)"))))))

(define (chat-view--tool-card buf b open-cards)
  (let* ((e (nth 1 b)) (id (nth 3 b)) (title (or (nth 4 b) "")) (verb (nth 5 b))
         (status (or (nth 6 b) "")) (bs (nth 7 b))
         (duration (chat-view-duration-label (and (> (length b) 8) (nth 8 b))))
         (open (if (member id open-cards) #t #f))
         (split (string-index title ": "))
         (name (if split (substring-bytes title 0 split) title))
         (arg (if split (substring-bytes title (+ split 2) (string-byte-length title)) ""))
         (raw (chat-view--slice buf bs e))
         (body (string-trim raw))
         (shown (lambda () (chat-view-tool-display-body (re-replace-all "\\s+\\z" raw ""))))
         (tokens (chat-view-token-label (+ (string-byte-length title) (string-byte-length body))))
         (verb-shown (and (string? verb) (not (member verb '("" "tool" "mcp" "other"))))))
    (list 'tag "c-toolcall"
          'attrs (list (list "call" id) (list "name" name) (list "state" status))
          'children
          (list
            (list 'tag "details" 'class (string-append "ag-tool " status) 'open open
                  'children
                  (append
                    (list
                      (list 'tag "summary" 'click (string-append "chat-card:" id)
                            'attrs (list (list "aria-label"
                                               (string-append (if (string? verb) verb "") " " title
                                                              ", " status ". Toggle call details")))
                            'children
                            (append
                              (list (list 'tag "c-text" 'class "ag-chevron"
                                          'attrs '(("aria-hidden" "true")) 'text "›")
                                    (list 'tag "c-text" 'class (string-append "ag-dot " status)))
                              (if verb-shown (list (chat-view--text "c-text" "ag-verb ag-kind" verb)) '())
                              (list (list 'tag "c-text" 'class "ag-summary-copy"
                                          'children
                                          (append
                                            (list (list 'tag "c-text" 'class "ag-title"
                                                        'attrs (list (list "title" title))
                                                        'children
                                                        (append
                                                          (list (chat-view--text "c-text" "ag-tool-name" name))
                                                          (if (equal? arg "") '()
                                                              (list (chat-view--text "c-arguments" "ag-arg" arg))))))
                                            (if open '()
                                                (list (list 'tag "c-text" 'class "ag-preview"
                                                            'range (list bs e) 'format "raw"
                                                            'content (chat-view-tool-preview (shown))))))))
                              (if (equal? status "done") '()
                                  (list (list 'tag "c-status" 'class (string-append "ag-tstatus " status)
                                              'attrs (list (list "state" status)) 'text status)))
                              (if duration (list (chat-view--text "c-text" "ag-duration" duration)) '())
                              (if tokens (list (chat-view--text "c-text" "ag-duration ag-tokens" tokens)) '()))))
                    ;; a closed card draws no body: a closed details
                    ;; still holds its body in the page, and one 1.28 MB
                    ;; tool result was 116k nodes behind a one-line summary
                    (if (or (not open) (equal? body "")) '()
                        (list (list 'tag "c-result"
                                    'children (chat-view--tool-result id bs e (shown) open-cards))))))))))

;; a card waits for the window to shape it: a long chat holds more cards
;; than it draws, and shaping parses each result's JSON
(define (chat-view--tool buf b open-cards) (list 'tag "c-toolcall" 'lazy b))

(define (chat-view--drawn buf v open-cards)
  (let ((b (and (pair? v) (plist-get v 'lazy))))
    (if b (chat-view--tool-card buf b open-cards) v)))

;; the view of one transcript block, or #f for a block the rich view does
;; not draw (the waiting line: the activity row says it)
;; a person's ask that opened a new topic wears the topic as a heading
;; above it; 'chat-topics is ((BYTE TOPIC TIME) ...), set by chat-topic-land!
(define (chat-view--with-topic buf s view)
  (let ((t (and view (assoc s (or (buffer-local-value 'chat-topics buf) '())))))
    (if t
        (list 'tag "c-group" 'class "ag-topic-group"
              'children (list (list 'tag "h2" 'class "ag-topic" 'attrs '(("kind" "topic")) 'text (cadr t))
                              view))
        view)))

;; draw BUF's rich view again from nothing: for a change no block shows,
;; such as a topic heading landing above an old ask
(define (chat-view-redraw! buf)
  (set! *chat-view-memo* (filter (lambda (x) (not (equal? (car x) buf))) *chat-view-memo*))
  (chat-view-sync! buf))

(define (chat-view-block buf b open-cards)
  (let ((s (nth 0 b)) (e (nth 1 b)) (kind (nth 2 b)))
    (cond
      ((equal? kind "user")
       (let ((text (chat-view--user-text buf b)))
         (cond ((chat-view--subagent-notice? text) (chat-view--subagent-notice text))
               ((chat-view--event-notice? text) (chat-view--event-notice text))
               ((chat-view--agent-notice? text) (chat-view--agent-notice text))
               (else (chat-view--with-topic buf s (chat-view--user "user" "ag-user" text))))))
      ((equal? kind "queued")
       (let ((text (chat-view--user-text buf b)))
         (cond ((chat-view--subagent-notice? text) (chat-view--subagent-notice text))
               ((chat-view--event-notice? text) (chat-view--event-notice text))
               ((chat-view--agent-notice? text) (chat-view--agent-notice text))
               (else (chat-view--user "queued" "ag-user ag-queued" text)))))
      ;; a streamed part with no text yet, or none at all, draws nothing:
      ;; no empty bubble, no empty thought box
      ((and (member kind '("prose" "thought"))
            (equal? (string-trim (chat-view--slice buf s e)) ""))
       #f)
      ((equal? kind "prose") (chat-view--prose buf s e))
      ((equal? kind "thought")
       (list 'tag "details" 'class "ag-thought"
             'children (list (list 'tag "summary" 'text "thought")
                             (list 'tag "c-group" 'class "ag-thought-text" 'range (list s e)))))
      ;; a cancelled call ran nowhere: one quiet line, not a card
      ((and (equal? kind "tool") (> (length b) 6) (equal? (nth 6 b) "cancelled"))
       (list 'tag "c-info" 'class "ag-meta" 'attrs '(("kind" "meta")) 'text "cancelled"))
      ((equal? kind "tool") (chat-view--tool buf b open-cards))
      ((equal? kind "plan")
       (list 'tag "c-plan" 'children (list (list 'tag "pre" 'class "ag-plan" 'range (list s e)))))
      ;; a parked card is the same card: its call waits, and the agent goes on
      ((member kind '("permission" "parked"))
       (list 'tag "c-permission" 'class "ag-perm" 'attrs '(("kind" "permission"))
             'children
             (list (chat-view--text "c-text" "ag-perm-title"
                                    (string-append (if (equal? kind "parked")
                                                       "waits for you, the agent goes on — "
                                                       "needs permission — ")
                                                   (nth 3 b)))
                   (list 'tag "c-toolbar" 'class "ag-perm-actions"
                         'children
                         (append
                          ;; Allow is this call only; each other allow writes a rule
                          ;; (permission-rules.scm) at the scope it names, and
                          ;; answers with the backend's own Always option
                          (list (chat-view--button "ag-btn allow" "chat-cmd:agent-permission-allow" "Allow once")
                                (chat-view--button "ag-btn session" "chat-cmd:agent-permission-turn" "This turn")
                                (chat-view--button "ag-btn session" "chat-cmd:agent-permission-3-turns" "3 turns")
                                (chat-view--button "ag-btn session" "chat-cmd:agent-permission-chat" "This chat"))
                          ;; only a chat that works an open task can grant for it
                          (if (and (boundp (quote mcp-proxy--chat-task)) (mcp-proxy--chat-task buf))
                              (list (chat-view--button "ag-btn session" "chat-cmd:agent-permission-for-task" "This task"))
                              '())
                          (list (chat-view--button "ag-btn session" "chat-cmd:agent-permission-always" "This group")
                                (chat-view--button "ag-btn session" "chat-cmd:agent-permission-everywhere" "Everywhere")
                                (chat-view--button "ag-btn deny" "chat-cmd:agent-permission-deny" "Deny")))))))
      ((equal? kind "question")
       (let ((qid (value->string (nth 3 b)))
             (answers (or (nth 6 b) '()))
             (answer (and (> (length b) 7) (nth 7 b))))
         (chat-view--question-card "question" (nth 5 b) answers answer
           (lambda (i) (string-append "chat-answer:" qid ":" (number->string i)))
           (string-append "chat-answer:other:" qid))))
      ((equal? kind "filed-question") (chat-view--filed-question b))
      ((equal? kind "status")
       (list 'tag "c-summary" 'class "ag-status" 'attrs '(("kind" "status"))
             'children (list (chat-view--label "SUMMARY")
                             (list 'tag "c-group" 'class "ag-status-text" 'range (list s e))
                             ;; the chat stays at the bottom: the way back is this link
                             (chat-view--button "ag-status-prev"
                                                (string-append "chat-summary-prev:" (number->string s))
                                                "‹ previous"))))
      ((equal? kind "image")
       (let ((path (nth 3 b)))
         (list 'tag "c-user" 'class "ag-user ag-image"
               'attrs '(("author" "user") ("kind" "image"))
               'children (list (chat-view--label "YOU")
                               (list 'tag "img" 'class "ag-image-img" 'file path
                                     'attrs (list (list "alt" (file-name-nondirectory path))
                                                  (list "title" (file-name-nondirectory path))))))))
      ((equal? kind "eval")
       (list 'tag "c-eval" 'class "ag-eval" 'attrs '(("kind" "eval"))
             'children (list (list 'tag "pre" 'class "ag-eval-text" 'range (list s e)))))
      ((equal? kind "meta")
       (list 'tag "c-info" 'class "ag-meta" 'attrs '(("kind" "meta")) 'range (list s e)))
      (else #f))))

;; The memo per buffer: (RAW OPEN VIEWS SIG). RAW is 'agent-blocks as last
;; built (newest first), VIEWS their views in the same order.
;;; --- components in a reply --------------------------------------------------
;;; A reply draws a component with a fence: ```component NAME, the props as
;;; Scheme data, then ```. The transcript keeps the text, so a saved chat and
;;; the plain view keep it too. Only chat components draw (component-chat?),
;;; and their buttons are the actions the component declares.

;; how many backticks a line opens with, after its indent
(define (chat-component--ticks line)
  (let ((t (string-trim line)))
    (let loop ((i 0))
      (if (and (< i (string-length t)) (equal? (substring t i (+ i 1)) "`"))
          (loop (+ i 1))
          i))))

;; TEXT's parts in order: (prose S E) and (component S E NAME BODY), S and E
;; bytes counted from BASE. A fence inside another fence is an example and
;; stays prose; so does one the reply has not closed yet.
(define (chat-component--parts text base)
  (let ((end (+ base (string-byte-length text))))
    (let loop ((ls (string-split text "\n")) (pos base) (start base)
               (outer #f) (open #f) (body '()) (out '()))
      (if (null? ls)
          (reverse (if (< start end) (cons (list 'prose start end) out) out))
          (let* ((l (car ls))
                 (next (min end (+ pos (string-byte-length l) 1)))
                 (n (chat-component--ticks l))
                 (t (string-trim l))
                 (closing? (and (>= n 3) (= n (string-length t)))))
            (cond
              (open
               (if closing?
                   (loop (cdr ls) next next #f #f '()
                         (cons (if (equal? (cadr open) 'mermaid)
                                   (list 'diagram (car open) next "mermaid" (string-join (reverse body) "\n"))
                                   (list 'component (car open) next (cadr open)
                                         (string-join (reverse body) "\n")))
                               out))
                   (loop (cdr ls) next start #f open (cons l body) out)))
              (outer
               (loop (cdr ls) next start (if (and closing? (>= n outer)) #f outer) #f '() out))
              ((and (= n 3) (string-prefix? "```component " t))
               (loop (cdr ls) next pos #f
                     (list pos (string-trim (substring t 13 (string-length t)))) '()
                     (if (< start pos) (cons (list 'prose start pos) out) out)))
              ;; a mermaid fence draws as its diagram (mermaid.scm)
              ((and (= n 3) (equal? (string-downcase t) "```mermaid"))
               (loop (cdr ls) next pos #f (list pos 'mermaid) '()
                     (if (< start pos) (cons (list 'prose start pos) out) out)))
              ((>= n 3) (loop (cdr ls) next start n #f '() out))
              (else (loop (cdr ls) next start #f #f '() out))))))))

;; a fence's props: one list, or the bare pairs; 'unreadable when the body
;; is not Scheme data
(define (chat-component--props body)
  (let ((forms (ignore-errors (lambda () (scheme-read body)))))
    (cond ((not (or (null? forms) (pair? forms))) 'unreadable)
          ((and (= (length forms) 1) (pair? (car forms)) (equal? (car (car forms)) 'quote))
           (cadr (car forms)))
          ((and (= (length forms) 1) (or (null? (car forms)) (pair? (car forms)))) (car forms))
          (else forms))))

(define (chat-component--problems name props &optional buf)
  (cond ((not (component-chat? name buf))
         (list (string-append name " is not a chat component; (chat-components) lists them")))
        ((equal? props 'unreadable) (list "the props do not read as Scheme data"))
        (else (component-check name props))))

;; its actions as buttons: the default keyed M-RET, the rest by their key
;; in the C-c C-o menu
(define (chat-component--actions-row name at)
  (let ((acts (component-actions name)))
    (if (null? acts)
        '()
        (list (component 'ui/actions
                (list 'class "ag-component-actions"
                      'actions
                      (let loop ((as acts) (first #t) (out '()))
                        (if (null? as)
                            (reverse out)
                            (loop (cdr as) #f
                                  (cons (list (string-append "chat-comp:" (number->string at) ":"
                                                             (symbol->string (car (car as))))
                                              (cadr (car as))
                                              (if first "M-RET" (nth 2 (car as))))
                                        out))))))))))

(define (chat-component--view part &optional buf)
  (let* ((at (nth 1 part)) (name (nth 3 part)) (body (nth 4 part))
         (props (chat-component--props body))
         (problems (chat-component--problems name props buf))
         (drawn (and (null? problems) (ignore-errors (lambda () (component name props))))))
    (if (and (pair? drawn) (not (equal? (car drawn) 'error)))
        (list 'tag "c-group" 'class "ag-component"
              'attrs (list (list "kind" "component") (list "component" name))
              'children (cons drawn (chat-component--actions-row name at)))
        (list 'tag "c-group" 'class "ag-component ag-component-error"
              'children
              (list (component 'ui/callout
                      (list 'label (string-append name " did not draw") 'tone "note"
                            'body (append (map (lambda (p) (component 'ui/bullet (list 'text p)))
                                               (if (null? problems)
                                                   (list "its renderer failed on these props")
                                                   problems))
                                          (list (component 'ui/quote (list 'text body)))))))))))

;; a reply's prose: one markdown range, or, when it holds component
;; fences, its prose ranges with the components between them
(define (chat-view--prose buf s e)
  (let* ((text (chat-view--slice buf s e))
         (parts (and (or (string-contains? text "```component ") (string-contains? text "```mermaid"))
                     (chat-component--parts text s)))
         (head (list 'tag "c-agent" 'class "ag-prose"
                     'attrs '(("author" "assistant") ("kind" "prose")))))
    (if (not (and parts (find (lambda (p) (member (car p) '(component diagram))) parts)))
        (append head (list 'range (list s e) 'format "markdown"))
        (append head
                (list 'children
                      (map (lambda (p)
                             (cond
                               ((equal? (car p) 'prose)
                                (list 'tag "c-group" 'class "ag-prose-part"
                                      'range (list (nth 1 p) (nth 2 p)) 'format "markdown"))
                               ((equal? (car p) 'diagram)
                                (list 'tag "c-group" 'class "ag-component"
                                      'attrs '(("kind" "diagram"))
                                      'children (list (mermaid-node (nth 4 p)))))
                               (else (chat-component--view p buf))))
                           parts))))))

;; the component fences of one transcript block, oldest first
(define (chat-component--in-block buf b)
  (if (not (equal? (nth 2 b) "prose"))
      '()
      (let ((text (chat-view--slice buf (nth 0 b) (nth 1 b))))
        (if (string-contains? text "```component ")
            (filter (lambda (p) (equal? (car p) 'component)) (chat-component--parts text (nth 0 b)))
            '()))))

;; the drawn block at index I of the whole transcript, oldest first
(define (chat-view--block-at-index buf i)
  (let ((m (chat-view--memo buf)))
    (and m (integer? i)
         (let* ((raw (nth 0 m))
                (sk (nth 2 m)))
           (and (list? sk) (or (null? sk) (integer? (car sk)))
                (let ((drawn
                        (let loop ((rs raw) (idx 0) (s sk) (acc '()))
                          (cond
                            ((null? rs) acc)
                            ((and (pair? s) (= (car s) idx))
                             (loop (cdr rs) (+ idx 1) (cdr s) acc))
                            (else
                             (loop (cdr rs) (+ idx 1) s (cons (car rs) acc)))))))
                  (and (>= i 0) (< i (length drawn)) (nth i drawn))))))))


;; the fence M-RET and C-c C-o act on: the first in the block M-up/M-down
;; stepped to, else the newest in the chat
(define (chat-component--target buf)
  (let ((stepped (chat-view--block-at-index buf (buffer-local-value 'chat-view-nav buf))))
    (if stepped
        (let ((ps (chat-component--in-block buf stepped))) (and (pair? ps) (car ps)))
        (let loop ((bs (agent-blocks buf)))
          (if (null? bs)
              #f
              (let ((ps (chat-component--in-block buf (car bs))))
                (if (pair? ps) (car (reverse ps)) (loop (cdr bs)))))))))

(define (chat-component--fence-at buf at)
  (let loop ((bs (agent-blocks buf)))
    (cond ((null? bs) #f)
          ((and (<= (nth 0 (car bs)) at) (< at (nth 1 (car bs))) (equal? (nth 2 (car bs)) "prose"))
           (find (lambda (p) (= (nth 1 p) at)) (chat-component--in-block buf (car bs))))
          (else (loop (cdr bs))))))

;; what the last reply drew wrong, as one line for the model's next turn:
;; its fences that did not draw, each once; empty when they all drew
(define (chat-component-report buf)
  (let* ((bs (let skip ((bs (agent-blocks buf)))
               (if (and (pair? bs) (member (nth 2 (car bs)) '("user" "queued"))) (skip (cdr bs)) bs)))
         (reply (let grab ((bs bs) (out '()))
                  (if (or (null? bs) (equal? (nth 2 (car bs)) "user")) out (grab (cdr bs) (cons (car bs) out)))))
         (bad (apply append
                     (map (lambda (b)
                            (apply append
                                   (map (lambda (p)
                                          (let ((ps (chat-component--problems (nth 3 p) (chat-component--props (nth 4 p)) buf)))
                                            (if (null? ps) '() (list (list (nth 1 p) (string-join ps "; "))))))
                                        (chat-component--in-block buf b))))
                          reply)))
         (seen (or (buffer-local-value 'chat-component-reported buf) '()))
         (fresh (filter (lambda (x) (not (member (car x) seen))) bad)))
    (if (null? fresh)
        ""
        (begin
          (buffer-set-local! buf 'chat-component-reported (append (map car fresh) seen))
          (string-append "[Component fences in your last reply that did not draw: "
                         (string-join (map cadr fresh) " | ")
                         ". Check props with (component-check 'NAME PROPS) before you write a fence.]\n")))))

;; the block M-up/M-down stepped to wears ag-selected; I counts the drawn
;; views, #f when nothing is stepped to
(define (chat-view--mark-selected views i)
  (if (not (and (integer? i) (>= i 0) (< i (length views))))
      views
      (append (take views i)
              (let ((v (nth i views)))
                (list (plist-put v 'class (string-append (or (plist-get v 'class) "") " ag-selected"))))
              (list-tail views (+ i 1)))))

;; The views of the chats synced last, newest first. A chat past the bound
;; builds its views afresh at its next sync; every chat ever open held 9 MB.
(define chat-view--memo-chats 6)
(define *chat-view-memo* '())

(define (chat-view--memo buf)
  (let ((m (assoc buf *chat-view-memo*))) (and m (cadr m))))

(define (chat-view--memo-set! buf entry)
  (set! *chat-view-memo*
    (take-n (cons (list buf entry)
                  (filter (lambda (m) (and (not (equal? (car m) buf)) (buffer-exists? (car m))))
                          *chat-view-memo*))
            chat-view--memo-chats)))

(define (chat-view--zip a b)
  (if (or (null? a) (null? b))
      '()
      (cons (list (car a) (car b)) (chat-view--zip (cdr a) (cdr b)))))

;; --- the transcript window ---------------------------------------------------
;; The browser walks every node of the transcript on each patch to it, and a
;; streamed chunk patches it. A 3 MB chat was 128k nodes and 200 ms a key. So
;; the tree draws only the newest blocks, up to a byte budget of the text
;; they hold. A row above them reveals one more budget of earlier blocks.
;; The buffer keeps all of its text; only the drawing is windowed.

(defcustom 'chat-view-window-bytes 0
  "How many bytes of transcript text a rich chat draws. 0 draws all; a number keeps earlier blocks behind a row that reveals them."
  'group 'chat 'type 'integer)

(defcustom 'chat-tool-body-max-bytes 65536
  "How many bytes of a tool result an open card draws. A longer result shows its start and a button that draws all of it. 0 draws all."
  'group 'chat 'type 'integer)

;; how many blocks of RAW (newest first) PAGES budgets draw. Each page
;; takes blocks up to PER bytes and at least one block, so a block larger
;; than the budget cannot stop a reveal.
(define (chat-view--window-count raw per pages)
  ;; a block's size runs to the start of the block after it at most: a
  ;; tool that finishes after a later call began closes at the mark, so
  ;; its own range also spans that later card and the two would count twice
  (let loop ((r raw) (newer #f) (bytes 0) (in-page 0) (page 0) (n 0))
    (cond
      ((null? r) n)
      ((> page pages) n)
      (else
       (let* ((b (car r))
              (end (if newer (min (nth 1 b) newer) (nth 1 b)))
              (next (+ bytes (max 0 (- end (nth 0 b))))))
         (if (and (> in-page 0) (> next per))
             (loop r newer 0 0 (+ page 1) n)
             (loop (cdr r) (nth 0 b) next (+ in-page 1) page (+ n 1))))))))

;; the drawn views and the count of hidden views, both from newest-first lists
(define (chat-view--window buf raw views)
  (let* ((per (or chat-view-window-bytes 0))
         (reveal (or (buffer-local-value 'chat-view-reveal buf) 0)))
    (if (<= per 0)
        (list views 0)
        (let ((n (chat-view--window-count raw per reveal)))
          (list (take views n)
                (length (filter (lambda (v) v) (list-tail views (min n (length views))))))))))

(define (chat-view--earlier n)
  (list 'tag "c-group" 'class "ag-earlier"
        'children (list (chat-view--button "ag-btn earlier" "chat-earlier"
                                           (string-append "Show earlier blocks ("
                                                          (number->string n) " hidden)")))))

;; the views of RAW, newest first. The common events push a block or change
;; the newest one; both reuse every older view without a walk.
(define (chat-view--tool-open-changed? b old-open open)
  (and (equal? (nth 2 b) "tool")
       (> (length b) 3)
       (let* ((id (nth 3 b))
              (full (string-append "full:" id)))
         (or (not (equal? (and (member id old-open) #t) (and (member id open) #t)))
             (not (equal? (and (member full old-open) #t) (and (member full open) #t)))))))

;; newest-first indices of VIEWS that drew nothing (#f)
(define (chat-view--skipped views)
  (let loop ((vs views) (i 0) (acc '()))
    (if (null? vs)
        (reverse acc)
        (loop (cdr vs) (+ i 1) (if (car vs) acc (cons i acc))))))

;; rebuild newest-first VIEWS from BUF's single 'render-blocks copy using SKIPPED
;; so *chat-view-memo* holds no second copy of every rendered block tree
(define (chat-view--summary-node? v)
  (and (pair? v) (equal? (plist-get v 'tag) "c-summary")))

(define (chat-view--restore-views buf old-raw skipped old-sig)
  (and (pair? old-sig)
       (symbol? (car old-sig))
       (let* ((old-nav (plist-get old-sig 'nav))
              (old-per (or (plist-get old-sig 'window-bytes) 0))
              (tree (and (not old-nav) (integer? old-per) (<= old-per 0)
                         (buffer-local-value 'render-blocks buf)))
              (children (and (pair? tree) (plist-get (car tree) 'children))))
         (and (list? children)
              (list? skipped)
              (or (null? skipped) (integer? (car skipped)))
              (= (+ (length children) (length skipped)) (length old-raw))
              (let loop ((i 0) (n (length old-raw)) (cs (reverse children)) (sk skipped) (acc '()))
                (cond
                  ((>= i n) (reverse acc))
                  ((and (pair? sk) (= (car sk) i))
                   (loop (+ i 1) n cs (cdr sk) (cons #f acc)))
                  ((pair? cs)
                   (loop (+ i 1) n (cdr cs) sk
                         (cons (chat-view--strip-status-card (car cs)) acc)))
                  (else #f)))))))

(define (chat-view--views buf raw open m)
  (let* ((old-raw (and m (nth 0 m)))
         (old-open (and m (nth 1 m)))
         (old-views (and m (chat-view--restore-views buf old-raw (nth 2 m) (nth 3 m)))))
    (cond
      ((not old-views)
       (map (lambda (b) (chat-view-block buf b open)) raw))
      ((not (equal? old-open open))
       (if (equal? raw old-raw)
           (map (lambda (pair)
                  (let ((b (car pair)) (v (cadr pair)))
                    (if (chat-view--tool-open-changed? b old-open open)
                        (chat-view-block buf b open)
                        v)))
                (chat-view--zip raw old-views))
           (map (lambda (b) (chat-view-block buf b open)) raw)))
      ((equal? raw old-raw) old-views)
      ((and (pair? raw) (equal? (cdr raw) old-raw))
       (cons (chat-view-block buf (car raw) open) old-views))
      ((and (pair? raw) (pair? old-raw) (equal? (cdr raw) (cdr old-raw)))
       (cons (chat-view-block buf (car raw) open) (cdr old-views)))
      (else
       (let ((pairs (chat-view--zip old-raw old-views)))
         (map (lambda (b)
                (let ((hit (assoc b pairs)))
                  (if hit (cadr hit) (chat-view-block buf b open))))
              raw))))))

(define (chat-view--has-open-question? buf)
  (or (pair? (or (buffer-local-value 'chat-questions buf) '()))
      (and (find (lambda (blk)
                   (or (member (nth 2 blk) '("permission" "parked"))
                       (and (equal? (nth 2 blk) "question")
                            (not (agent-block-question-answered? blk)))
                       (and (equal? (nth 2 blk) "filed-question")
                            (not (string? (nth 6 blk))))))
                 (agent-blocks buf))
           #t)))

(define (chat-view--status-block buf)
  "the status block for chat BUF's current goal verdict and next step, or #f while a turn runs"
  (let* ((goal (buffer-local-value 'chat-goal-status buf))
         (why (let ((w (buffer-local-value 'chat-goal-why buf)))
                (if (and (string? w) (not (equal? (string-trim w) ""))) (string-trim w) #f)))
         ;; a chat whose work is done and that waits to see it hold
         ;; (agent-fleet's chat-observe!) shows that over its verdict
         (obs (and (boundp 'chat-observing) (chat-observing buf))))
    (cond
      ((buffer-local-value 'chat-turn-active buf) #f)
      ((and (not obs)
            (or (not (symbol? goal))
                (and (eq? goal 'needs-you) (chat-view--has-open-question? buf))))
       #f)
      (else
       (let* ((spec (cond
                      (obs
                       (list "observing" "OBSERVING"
                             (let ((w (plist-get obs 'what))) (if (and (string? w) (not (equal? w ""))) w "Waiting to see the change hold."))
                             (list (chat-view--button "ag-btn ag-status-btn" "chat-observe-worked" "Worked")
                                   (chat-view--button "ag-btn ag-status-btn" "chat-observe-failed" "Didn't work"))
                             "Next: Worked marks it success; Didn't work sends your draft and puts it back to work."))
                      ((eq? goal 'needs-you)
                       (list "needs-you" "NEEDS YOU" (or why "Waiting for your reply.")
                             '() "Next: type your answer below."))
                      ((eq? goal 'blocked)
                       (list "blocked" "BLOCKED" (or why "Blocked.")
                             (list (chat-view--button "ag-btn ag-status-btn" "chat-unblock" "Unblock"))
                             "Next: click Unblock to send your draft, or tell it to carry on."))
                      ((eq? goal 'working)
                       (list "working" "WORKING" (or why "Goal not reached yet.")
                             (list (chat-view--button "ag-btn ag-status-btn" "chat-continue" "Continue"))
                             "Next: click Continue or type your next instruction below."))
                      ((eq? goal 'success)
                       (list "success" "SUCCESS" (or why "Goal reached.")
                             (list (chat-view--button "ag-btn ag-status-btn" "chat-archive" "Archive"))
                             "Next: archive this chat or type a follow-up below."))
                      (else
                       (list "idle" "IDLE" (or why "No goal yet.")
                             '() "Next: tell this chat what to work on below."))))
              (tone (nth 0 spec)) (badge (nth 1 spec)) (headline (nth 2 spec))
              (buttons (nth 3 spec)) (hint (nth 4 spec)))
         (list 'tag "c-question"
               'class (string-append "ag-question ag-status-card ag-status-tone-" tone)
               'attrs (list (list "kind" "status") (list "status" tone))
               'children
               (append
                 (list (list 'tag "c-headline" 'class "ag-status-card-head"
                             'children (list (chat-view--text "c-badge" "ag-status-badge" badge)
                                             (chat-view--text "c-text" "ag-question-title" headline))))
                 (if (pair? buttons)
                     (list (list 'tag "c-answers" 'class "ag-question-answers" 'children buttons))
                     '())
                 (list (chat-view--text "c-hint" "ag-question-hint" hint)))))))))

(define (chat-view--status-card-node? v)
  (and (pair? v)
       (equal? (plist-get v 'tag) "c-question")
       (let ((attrs (plist-get v 'attrs)))
         (and (list? attrs)
              (equal? (assoc "kind" attrs) '("kind" "status"))))))

(define (chat-view--strip-status-card node)
  (if (not (chat-view--summary-node? node))
      node
      (let ((kids (plist-get node 'children)))
        (if (and (list? kids) (find chat-view--status-card-node? kids))
            (let ((clean (filter (lambda (c) (not (chat-view--status-card-node? c))) kids)))
              (let loop ((xs node) (acc '()))
                (cond ((null? xs) (reverse acc))
                      ((and (eq? (car xs) 'children) (pair? (cdr xs)))
                       (append (reverse acc) (list 'children clean) (cddr xs)))
                      (else (loop (cdr xs) (cons (car xs) acc))))))
            node))))

(define (chat-view--with-child node child)
  (let loop ((xs node) (acc '()))
    (cond ((null? xs) (reverse acc))
          ((and (eq? (car xs) 'children) (pair? (cdr xs)))
           (append (reverse acc) (list 'children (append (cadr xs) (list child))) (cddr xs)))
          (else (loop (cdr xs) (cons (car xs) acc))))))

(define (chat-view--attach-last-status children card)
  "attach CARD to the last c-summary block in oldest-first CHILDREN; answers (CHILDREN ATTACHED?)"
  (let loop ((rs (reverse children)) (acc '()) (done? #f))
    (cond ((null? rs) (list acc done?))
          ((chat-view--summary-node? (car rs))
           (let ((clean (chat-view--strip-status-card (car rs))))
             (if (and card (not done?))
                 (loop (cdr rs) (cons (chat-view--with-child clean card) acc) #t)
                 (loop (cdr rs) (cons clean acc) done?))))
          (else (loop (cdr rs) (cons (car rs) acc) done?)))))

(define (chat-view--waits-card buf)
  "() or the status card for chat BUF when no summary block in the transcript carries it"
  (let ((card (chat-view--status-block buf)))
    (if card (list card) '())))

(define (chat-view--question-card kind title labels answer option-click other-click)
  "one shared question card for both live ask questions and filed questions"
  (list 'tag "c-question" 'class "ag-question" 'attrs (list (list "kind" kind))
        'children
        (list (chat-view--text "c-headline" "ag-question-title" title)
              (if (string? answer)
                  (chat-view--text "c-hint" "ag-question-hint" (string-append "Answered: " answer))
                  (list 'tag "c-answers" 'class "ag-question-answers"
                        'children
                        (append
                          (map (lambda (i)
                                 (chat-view--button "ag-btn answer" (option-click i) (nth i labels)))
                               (iota (length labels)))
                          (list (chat-view--button "ag-btn answer" other-click "Other…"))))))))

(define (chat-view--filed-question b)
  "a question this chat filed with questions-ask!, B being (S E \"filed-question\" ID QUESTION LABELS ANSWER):
open, one button per option and Other…; answered, the answer under it"
  (let ((id (nth 3 b)) (labels (or (nth 5 b) '())) (answer (nth 6 b)))
    (chat-view--question-card "filed-question" (nth 4 b) labels answer
      (lambda (i) (string-append "chat-question:" (number->string i) ":" id))
      (string-append "chat-question:answer:" id))))

(define (chat-view-tree buf children verbosity queued activity hidden)
  (let* ((status-card (chat-view--status-block buf))
         (placed (chat-view--attach-last-status children status-card))
         (tx-children (car placed))
         (attached? (cadr placed)))
  (append
    (list (chat-surface-transcript tx-children
            (list 'class (string-append "ag-verbosity-" verbosity)
                  'attrs (list (list "verbosity" verbosity) (list "buffer" buf))
                  ;; the first drawn block keeps its index in the whole
                  ;; transcript; the earlier row takes the index before it
                  'index-base (max 0 (- hidden 1))
                  'before (if (> hidden 0) (list (chat-view--earlier hidden)) '()))))
    (map (lambda (q)
           (list 'tag "c-user" 'class "ag-user ag-queued ag-queued-row"
                 'attrs '(("state" "queued"))
                 'children (list (chat-view--label "YOU")
                                 (chat-view--button "ag-queued-now" (string-append "chat-queued-now:" q) "Send now")
                                 (list 'tag "c-group" 'class "ag-user-text" 'text q))))
         queued)
    ;; when the transcript has a last summary block, the status block sits
    ;; inside it; otherwise fall back to showing it above the input
    (if (and status-card (not attached?)) (list status-card) '())
    ;; the row is always there, blank when idle: it hides during a tool
    ;; call and comes back for thinking, and a row that comes and goes
    ;; moves the input up and down under the reader
    (let ((shown (and (string? activity) (not (equal? activity "disconnected")))))
      (list (list 'tag "c-activity" 'class (if shown "ag-wait ag-activity" "ag-wait ag-activity ag-idle")
                  'children (list (chat-view--text "c-text" "ag-activity-text"
                                                   (if shown (string-append "⋯ " activity) ""))))))
    ;; the images pasted since the last send, above the input they ride
    ;; with; each one's x drops it before the send
    (let ((pending (or (buffer-local-value 'chat-pending-images buf) '())))
      (if (null? pending)
          '()
          (list (list 'tag "c-group" 'class "ag-pending"
                      'children
                      (map (lambda (i)
                             (let* ((im (list-ref pending i))
                                    (name (file-name-nondirectory (cadr im))))
                               (list 'tag "c-group" 'class "ag-pending-item"
                                     'children
                                     (list (list 'tag "img" 'class "ag-pending-img" 'file (cadr im)
                                                 'attrs (list (list "alt" name) (list "title" name)))
                                           (chat-view--button "ag-pending-drop"
                                             (string-append "chat-image-drop:" (number->string i))
                                             "×")))))
                           (iota (length pending)))))))
    (list (chat-surface-prompt
            (list 'label (chat-view--label "YOU")
                  ;; the keys live on M-x chat-help, behind a small ?
                  ;; while a turn runs, the empty input says how to stop it
                  'hint (if (buffer-local-value 'chat-turn-active buf) "C-c C-c cancels" "")
                  'after (list (chat-view--button "ag-help" "chat-cmd:chat-help" "?"))))))))

(effects! '(write))

;; The activity label is the last event's word. agent-status is what is true
;; NOW. A label standing over an idle runtime is a turn-end that never
;; arrived, and the row must not go on advertising work nobody is doing. So
;; the row reads both, and the runtime wins: no lost event can leave the
;; chat saying "streaming" at a model that stopped.
;; Only a runtime that is working, or about to, may caption itself. Naming
;; those three is safer than excluding idle: a DEAD runtime is not working
;; either, and excluding one status let "streaming" stand over a backend that
;; had exited. #f is a chat whose runtime has not started yet -- it owns its
;; label, because nothing else knows about it.
(define *chat-activity-statuses* '(running needs_attention starting))

;; the decision alone: one label, one status, no buffer and no runtime
(define (chat-activity-shown label status)
  ;; a running tool already shows as its own block in the transcript, so
  ;; the row would only repeat it
  (and (string? label)
       (not (string-prefix? "tool · " label))
       (or (not status) (member status *chat-activity-statuses*))
       label))

(define (chat-activity-live buf)
  (chat-activity-shown
    (buffer-local-value 'chat-activity buf)
    (let ((slug (buffer-local-value 'agent-slug buf)))
      (and (string? slug) (agent-status slug)))))

;; Write BUF's block tree when its model changed. Cheap when it did not:
;; one comparison of the model with the one the last build read.
(define (chat-view-sync! buf)
  ;; the tree of a long chat (an orchestrator at 830 KB) costs its whole
  ;; transcript; a hidden chat builds it once, when a window shows it
  (when (and (buffer-exists? buf) (chat-rich-view? buf))
    (morg-when-visible! buf 'chat-view (lambda () (chat-view--sync-now! buf)))))

(define (chat-view--sync-now! buf)
  (when (and (buffer-exists? buf) (chat-rich-view? buf))
    (let* ((raw (agent-blocks buf))
           (open (agent-open-cards buf))
           (verbosity (or (buffer-local-value 'agent-verbosity buf) "info"))
           (queued (or (buffer-local-value 'chat-queued buf) '()))
           (activity (chat-activity-live buf))
           (sig (list 'verbosity verbosity
                      'queued queued
                      'activity activity
                      'pending (buffer-local-value 'chat-pending-images buf)
                      'reveal (buffer-local-value 'chat-view-reveal buf)
                      'nav (buffer-local-value 'chat-view-nav buf)
                      'turn-active (and (buffer-local-value 'chat-turn-active buf) #t)
                      'goal-status (buffer-local-value 'chat-goal-status buf)
                      'goal-why (buffer-local-value 'chat-goal-why buf)
                      'observing (and (boundp 'chat-observing) (chat-observing buf))
                      'has-questions (pair? (or (buffer-local-value 'chat-questions buf) '()))
                      'window-bytes chat-view-window-bytes))
           (m (chat-view--memo buf)))
      (unless (and m (equal? (nth 0 m) raw)
                   (equal? (nth 1 m) open)
                   (equal? (nth 3 m) sig)
                   (buffer-local-value 'render-blocks buf))
        (let* ((views (chat-view--views buf raw open m))
               (win (chat-view--window buf raw views))
               ;; the drawn cards shaped; the memo keeps only skipped indices
               ;; and reads unchanged views back from 'render-blocks
               (drawn (map (lambda (v) (chat-view--drawn buf v open)) (car win)))
               (views (append drawn (list-tail views (length drawn)))))
          (chat-view--memo-set! buf (list raw open (chat-view--skipped views) sig))
          (unless (member 'render-blocks (or (buffer-local-value 'desktop-skip-locals buf) '()))
            (desktop-skip! buf 'render-blocks))
          (buffer-set-locals! buf
            (list 'render-root '(tag "c-buffer" class "agent-view")
                  'render-input "agent-saved-mark"
                  'render-blocks (chat-view-tree buf (chat-view--mark-selected
                                                   (reverse (filter (lambda (v) v) drawn))
                                                   (let ((nav (buffer-local-value 'chat-view-nav buf)))
                                                     (and (integer? nav) (- nav (cadr win)))))
                                                 verbosity queued activity (cadr win)))))))))

;; a diagram that lands draws again the chats whose replies hold one: the
;; memo forgets them, so the next sync builds their views afresh
(define (chat--mermaid-refresh! b)
  (when (and (buffer-exists? b)
             (assoc b *chat-view-memo*)
             (string-contains? (buffer-text b) "```mermaid"))
    (set! *chat-view-memo* (alist-delete *chat-view-memo* b))
    (chat-view-sync! b)))

(mermaid-on-drawn! "chat"
  (lambda ()
    (buffer-invalidate-all! 'chat-mermaid chat--mermaid-refresh!)))

;; the clicks the tree carries: a tool card, a permission verb, an answer
;; The help behind the ? of the input row: how to talk to an agent chat.
(define chat-help--text
  (string-append
    "# Agent chats\n\n"
    "Type at the input at the foot of the chat.\n\n"
    "## Sending\n\n"
    "- `RET` sends the input. `S-RET` starts a new line.\n"
    "- `<up>` and `<down>` walk what you sent in this chat.\n"
    "- `s-RET` sends the input to a new chat in this group; this chat keeps its conversation.\n"
    "- An input that opens with `(` runs as Scheme in the editor. An input that opens with `!` is prose that becomes Scheme first.\n"
    "- `/NAME args` runs a skill.\n\n"
    "## While the agent works\n\n"
    "A message you send while the agent works waits in a queue. It shows muted above the input and runs when the turn ends, in order.\n\n"
    "- `C-c C-c` cancels the turn and drops the queued messages. The empty input says so while a turn runs.\n"
    "- `C-RET` sends the input as the next message, ahead of the queue. With an empty input, it interrupts the turn.\n"
    "- **Steering:** `RET` on an empty input pushes the oldest queued message into the turn that runs now, so the agent reads it without waiting for the end. Not every backend can steer.\n"
    "- `C-c C-d` takes the newest queued message back into the input.\n\n"
    "## Permissions\n\n"
    "When the agent asks for permission: `C-c C-y` allows, `C-c C-a` always allows, `C-c C-n` denies. `C-c p` cycles the chat's permission mode.\n\n"
    "## Reading\n\n"
    "- `M->` goes to the newest message and keeps to it, `M-<` to the first.\n"
    "- `M-<up>` and `M-<down>` step through the messages. `TAB` folds tool output.\n"
    "- `M-u` and `M-d` scroll the window that shows the buffer the chat opened last.\n"
    "- `M-RET` runs the default action of a component; `C-c C-o` chooses one.\n"
    "- `C-c C-v` switches between the rich and the plain transcript.\n\n"
    "## The chat\n\n"
    "- `C-c m` sets the model, `C-c b` the LLM and tools.\n"
    "- `C-c C-t` gives the chat a title, `C-c t` shows its task.\n"
    "- `C-c $` shows what the chat has cost.\n"
    "- `C-c C-k` resets the chat: the transcript clears and it starts fresh.\n"))

(define-command "chat-help" "How to talk to an agent chat: sending, the queue, steering and the keys"
  (lambda () (help-doc! "Agent chats" chat-help--text)))

(define (chat-unblock! buf)
  "chat BUF is blocked no more: it leaves the Blocked section and is sent the draft in its input, else a word to carry on"
  (let ((draft (string-trim (or (chat-input-text buf) ""))))
    (buffer-set-local! buf 'chat-goal-status 'idle)
    (buffer-set-local! buf 'chat-goal-why "")
    (run-hook-with-args 'chat-status-hook buf 'idle "")
    (with-current-buffer buf
      (lambda ()
        (chat-replace-input! buf (if (equal? draft "") "Unblocked: carry on." draft))
        (run-command "agent-send")))
    (chat-view-sync! buf)
    buf))
(public! 'chat-unblock! "(chat-unblock! BUF) -- chat BUF leaves Blocked and is sent the draft in its input, else a word to carry on")

(define (chat-continue! buf)
  "send the draft in chat BUF's input, else Continue., to keep working toward its goal"
  (let ((draft (string-trim (or (chat-input-text buf) ""))))
    (with-current-buffer buf
      (lambda ()
        (when (equal? draft "") (chat-replace-input! buf "Continue."))
        (run-command "agent-send")))
    (chat-view-sync! buf)
    buf))
(public! 'chat-continue! "(chat-continue! BUF) -- send the draft in chat BUF's input, else Continue.")

;; a turn's summary box puts its SUMMARY label on a line of its own above
;; the text: as a column of its own it took a fifth of a narrow window
(define-style! 'chat-status-card "
.ag-status { grid-template-columns: minmax(0, 1fr); gap: 4px; }
.ag-status .ag-label { line-height: 1.2; }
.ag-status .ag-status-prev { justify-self: start; text-align: left; }
.ag-status .ag-status-card { grid-column: 1 / -1; margin: 6px 0 0; }
.ag-status-card {
  border-color: var(--status-tone, var(--accent-fg, #26356b));
  background: color-mix(in srgb, var(--status-tone, var(--accent-fg, #26356b)) 7%, var(--window-bg, var(--paper, #ffffff)));
}
.ag-status-card-head { display: flex; flex-wrap: wrap; align-items: baseline; gap: 8px; }
.ag-status-card .ag-question-title {
  color: var(--default-fg, var(--ink, inherit));
  font-weight: 600;
}
.ag-status-badge {
  display: inline-block; padding: 1px 6px; font-size: calc(var(--ag-base, 14px) * 0.68);
  font-weight: 700; letter-spacing: .06em; text-transform: uppercase;
  background: var(--window-bg, var(--paper, #ffffff));
  color: var(--status-tone, var(--default-fg, #111111));
  border: 1px solid var(--status-tone, var(--default-fg, #111111));
}
.ag-status-card .ag-btn.ag-status-btn {
  background: var(--window-bg, var(--paper, #ffffff));
  color: var(--default-fg, var(--ink, #111111));
  border: 1.5px solid var(--status-tone, var(--default-fg, #111111));
  font-weight: 600;
}
.ag-status-card .ag-btn.ag-status-btn:hover {
  background: var(--status-tone, var(--default-fg, #111111));
  color: var(--window-bg, var(--paper, #ffffff));
}
.ag-status-tone-success { --status-tone: var(--ok-fg, #2e6b45); }
.ag-status-tone-working { --status-tone: var(--accent-fg, #26356b); }
.ag-status-tone-needs-you { --status-tone: color-mix(in srgb, var(--warn-fg, #8a5300) 75%, var(--default-fg, #000000)); }
.ag-status-tone-blocked { --status-tone: var(--alert-fg, var(--error-fg, #9b2c2c)); }
.ag-status-tone-idle { --status-tone: var(--agent-meta-fg, #555555); }
")

(add-hook! (list 'block-click 'chat)
  (lambda (buf id)
    (cond
      ((string-prefix? "chat-card-full:" id)
       (agent-card-set-open! buf (string-append "full:" (substring-bytes id 15 (string-byte-length id))) #t)
       (chat-view-sync! buf)
       #t)
      ((string-prefix? "chat-card:" id)
       (agent-card-toggle! buf (substring-bytes id 10 (string-byte-length id)))
       (chat-view-sync! buf)
       #t)
      ((equal? id "chat-earlier")
       (buffer-set-local! buf 'chat-view-reveal
         (+ 1 (or (buffer-local-value 'chat-view-reveal buf) 0)))
       (chat-view-sync! buf)
       #t)
      ((string-prefix? "chat-cmd:" id)
       (run-command (substring-bytes id 9 (string-byte-length id)))
       (chat-view-sync! buf)
       #t)
      ((string-prefix? "chat-summary-prev:" id)
       (chat-view-show-previous-summary! buf (string->number (substring-bytes id 18 (string-byte-length id))))
       #t)
      ((string-prefix? "chat-queued-now:" id)
       (chat-send-queued-now! buf (substring-bytes id 16 (string-byte-length id)))
       #t)
      ((equal? id "chat-unblock")
       (chat-unblock! buf)
       #t)
      ((equal? id "chat-observe-worked")
       (chat-observe-worked! buf)
       #t)
      ((equal? id "chat-observe-failed")
       (chat-observe-failed! buf)
       #t)
      ((equal? id "chat-continue")
       (chat-continue! buf)
       #t)
      ((equal? id "chat-archive")
       (when (boundp 'agents-archive!)
         (agents-archive! buf)
         (when (boundp 'agents-relist!) (agents-relist!))
         (message (string-append "archived " buf)))
       #t)
      ((string-prefix? "chat-image-drop:" id)
       (chat-image-drop! buf (string->number (substring-bytes id 16 (string-byte-length id))))
       #t)
      ((string-prefix? "chat-answer:" id)
       (let* ((rest (substring-bytes id 12 (string-byte-length id)))
              (other? (string-prefix? "other:" rest))
              (parts (string-split (if other? (substring-bytes rest 6 (string-byte-length rest)) rest) ":"))
              (qid (car parts))
              (q (let loop ((bs (agent-blocks buf)))
                   (cond ((null? bs) #f)
                         ((and (equal? (nth 2 (car bs)) "question")
                               (equal? (value->string (nth 3 (car bs))) qid)
                               (not (agent-block-question-answered? (car bs))))
                          (car bs))
                         (else (loop (cdr bs)))))))
         (when q
           (if other?
               (let ((slug (nth 4 q)) (raw-id (nth 3 q)) (prompt (string-append "Answer: " (nth 5 q) " ")))
                 (read-string prompt
                   (lambda (text)
                     (let ((t (string-trim text)))
                       (if (equal? t "")
                           (message "Nothing sent")
                           (begin (agent-answer-question! slug raw-id t)
                                  (chat-view-sync! buf)))))
                   'anchor buf))
               (begin
                 (agent-answer-question! (nth 4 q) (nth 3 q)
                                         (nth (string->number (cadr parts)) (or (nth 6 q) '())))
                 (chat-view-sync! buf))))
         #t))
      ((string-prefix? "chat-comp:" id)
       (let* ((rest (string-split (substring-bytes id 10 (string-byte-length id)) ":"))
              (part (chat-component--fence-at buf (string->number (car rest)))))
         (if part
             (chat-component-run! buf part (string->symbol (cadr rest)))
             (message "That component is no longer in the chat"))
         #t))
      (else #f))))

;; Block motion. The view keeps the reader's place apart from point
;; ('follow-place: a block index and an offset), so a step moves that
;; place, and a block behind the earlier row is revealed first.
;; 'chat-view-nav is the block the last step went to; a view that follows
;; the bottom again has no step to go on from.
(define (chat-view--counts buf)
  ;; (HIDDEN TOTAL): the views behind the earlier row, and all of them
  (let* ((rb (buffer-local-value 'render-blocks buf))
         (root (and (pair? rb) (car rb)))
         (kids (or (and root (plist-get root 'children)) '()))
         (row? (and (pair? kids) (equal? (plist-get (car kids) 'class) "ag-earlier")))
         (hidden (if row? (+ 1 (or (plist-get root 'index-base) 0)) 0)))
    (list hidden (+ hidden (length kids) (if row? -1 0)))))

(define (chat-view-show-previous-summary! buf start)
  "put the summary before the one that starts at START at the top of the chat BUF; the first one goes to the top of the chat"
  (let* ((raw (agent-blocks buf))
         (m (chat-view--memo buf))
         (skipped (or (and m (list? (nth 2 m)) (nth 2 m)) '()))
         ;; the raw index of the nearest summary above START
         (k (let loop ((bs raw) (i 0) (best #f) (at -1))
              (cond ((null? bs) best)
                    ((and (equal? (nth 2 (car bs)) "status") (integer? start)
                          (< (nth 0 (car bs)) start) (> (nth 0 (car bs)) at))
                     (loop (cdr bs) (+ i 1) i (nth 0 (car bs))))
                    (else (loop (cdr bs) (+ i 1) best at)))))
         ;; its place among the drawn blocks, oldest first, as chat-view-step! counts
         (shown (and k (not (member k skipped))
                     (- k (length (filter (lambda (j) (< j k)) skipped)))))
         (drawn (- (length raw) (length skipped)))
         (newest-first? (and (pair? raw) (pair? (cdr raw))
                             (> (nth 0 (car raw)) (nth 0 (car (last-pair raw))))))
         (idx (cond ((not shown) 0)
                    (newest-first? (- drawn 1 shown))
                    (else shown))))
    (chat--show-block! buf idx)))

(define (chat-view-step! buf delta)
  (when (chat-rich-view? buf)
    (chat-view-sync! buf)
    (let* ((total (cadr (chat-view--counts buf)))
           (fp (buffer-local-value 'follow-place buf))
           (cur (and (pair? fp) (car fp) (buffer-local-value 'chat-view-nav buf)))
           (target (+ (if (integer? cur) cur total) delta)))
      (if (>= target total)
          (begin
            (buffer-set-local! buf 'chat-view-nav #f)
            (chat-follow-again! buf))
          (let ((target (max 0 target)))
            (let loop ((n (length (agent-blocks buf))))
              (when (and (> n 0) (< target (car (chat-view--counts buf))))
                (buffer-set-local! buf 'chat-view-reveal
                  (+ 1 (or (buffer-local-value 'chat-view-reveal buf) 0)))
                (chat-view-sync! buf)
                (loop (- n 1))))
            (buffer-set-local! buf 'chat-view-nav target)
            (buffer-set-local! buf 'follow-place (list #t 0 target 0))
            (let ((seq (buffer-local-value 'follow-seq buf)))
              (buffer-set-local! buf 'follow-seq (+ 1 (if (number? seq) seq 0))))
            (chat-view-sync! buf))))))

(define-command "chat-previous-block" "Show the previous block of this chat at the top"
  (lambda () (chat-view-step! (current-buffer) -1))
  'modes '(chat-mode))

(define-command "chat-next-block" "Show the next block of this chat at the top; past the newest, follow the bottom"
  (lambda () (chat-view-step! (current-buffer) 1))
  'modes '(chat-mode))

;; The bottom is home, as at a shell prompt: there the view follows new
;; output. M-<up> leaves it for the history, a block at a time, and so
;; does the reader's own scroll; while away the view stays put and the
;; transcript shows a history pill. Typing, M->, M-<down> past the newest
;; block, or a scroll back to the end, comes home again.
(define-key "chat-mode-map" "M-<up>" "chat-previous-block")
(define-key "chat-mode-map" "M-<down>" "chat-next-block")
;; a chat that spawned chats, or was spawned by one, walks that family
;; (switch.scm)
(define-key "chat-mode-map" "M-S-<up>" "window-previous-child-chat")
(define-key "chat-mode-map" "M-S-<down>" "window-next-child-chat")

;;; The linked buffer: the last buffer this chat showed in another window.
;;; M-u and M-d scroll the window that shows it, and the focus stays in
;;; the chat. Without one, they scroll the other window.
(domain! 'chat)
(effects! '(write display))

(define (chat--author-chat)
  (let ((a (current-edit-author)))
    (and (agent-edit-author? a)
         (let ((b (agent-buf (substring a 6 (string-length a)))))
           (and b (buffer-known? b) b)))))

(define (chat-link-buffer! buf)
  (let ((chat (chat--author-chat)))
    (when (and chat (string? buf) (not (equal? buf chat)))
      (buffer-relate! chat 'linked buf))))

(define (chat-linked-window &optional chat)
  (let ((buf (buffer-relation (or chat (current-buffer)) 'linked))
        (me (active-window)))
    (and buf
         (let loop ((ws (window-list)))
           (cond ((null? ws) #f)
                 ((and (equal? (cadr (car ws)) buf) (not (equal? (car (car ws)) me)))
                  (car (car ws)))
                 (else (loop (cdr ws))))))))

;; M-u/M-d in a chat: a page with anchors (a mail thread's messages, an
;; app page's parts) steps to the previous or next one; past the last, or
;; on a page without anchors, the window scrolls a page.
(define (chat--step-linked-anchor! win sign)
  (let* ((buf (window-buffer win))
         (as (anchor-list buf))
         (pos (window-point win))
         (hit (if (> sign 0)
                  (let loop ((l as))
                    (cond ((null? l) #f)
                          ((> (anchor-start (car l)) pos) (car l))
                          (else (loop (cdr l)))))
                  (let loop ((l as) (best #f))
                    (cond ((null? l) best)
                          ((< (anchor-start (car l)) pos) (loop (cdr l) (car l)))
                          (else best))))))
    (and hit
         (begin
           (window-set-point! win (anchor-start hit))
           ;; the page scrolls to, and marks, the buffer's anchor at point
           (buffer-goto! buf (anchor-start hit))
           (anchor-sync! buf)
           (message (let ((d (anchor-data hit)))
                      (or (and (pair? d) (plist-get d 'title)) (anchor-name hit))))
           #t))))

(define (chat--scroll-target)
  ;; the buffer this chat opened, else the window used last, else the next one
  (or (chat-linked-window)
      (let* ((me (active-window))
             (here (window-buffer me))
             (wins (window-list))
             (win-of (lambda (buf)
                       (let loop ((ws wins))
                         (cond ((null? ws) #f)
                               ((and (equal? (cadr (car ws)) buf)
                                     (not (equal? (car (car ws)) me)))
                                (car (car ws)))
                               (else (loop (cdr ws))))))))
        (let loop ((bs (get-visible-buffers)))
          (cond ((null? bs) #f)
                ((equal? (car bs) here) (loop (cdr bs)))
                ((win-of (car bs)))
                (else (loop (cdr bs))))))
      (scroll-other-window-target)))

(define (chat-scroll-linked! sign)
  (let ((win (chat--scroll-target)))
    (cond ((not win) (message "No other window"))
          ((chat--step-linked-anchor! win sign))
          (else (scroll-window! win (* sign (window-page-rows win)))))))

(define-command "chat-scroll-linked-up" "Scroll up the window that shows the buffer this chat opened last"
  (lambda () (chat-scroll-linked! -1))
  'modes '(chat-mode))
(define-command "chat-scroll-linked-down" "Scroll down the window that shows the buffer this chat opened last"
  (lambda () (chat-scroll-linked! 1))
  'modes '(chat-mode))
(define-key "chat-mode-map" "M-u" "chat-scroll-linked-up")
(define-key "chat-mode-map" "M-d" "chat-scroll-linked-down")

(advice-add! 'display-buffer 'around 'chat-link
  (lambda (next name &rest more)
    (let ((r (apply next (cons name more))))
      (when r (chat-link-buffer! name))
      r)))
(advice-add! 'window-set-buffer! 'around 'chat-link
  (lambda (next win buf &rest more)
    (when (or (not (boundp 'panes--door?)) (panes--door?)) (chat-link-buffer! buf))
    (apply next (cons win (cons buf more)))))
(public! 'chat-linked-window "(chat-linked-window [CHAT]) — the window, not the active one, that shows the buffer CHAT showed last, or #f")

;; An action runs with the props the fence holds now. Effects past read,
;; display and external ask first.
(define (chat-component--asks? effects)
  (pair? (filter (lambda (e) (not (member e '(pure read display external)))) effects)))

(define (chat-component-run! buf part action)
  (let* ((name (nth 3 part))
         (props (chat-component--props (nth 4 part)))
         (a (find (lambda (a) (equal? (car a) action)) (component-actions name))))
    (cond ((pair? (chat-component--problems name props buf))
           (message (string-append name " did not draw, so its actions are off")))
          ((not a) (message (string-append name " has no action " (value->string action))))
          ((chat-component--asks? (nth 3 a))
           (y-or-n (string-append (cadr a) " — " (component--get props 'title name) "? ")
                   (lambda () ((nth 4 a) props))))
          (else ((nth 4 a) props)))))

(define (chat-component--here)
  (let* ((buf (current-buffer)) (part (chat-component--target buf)))
    (cond ((not part) (message "No component in this chat") #f)
          ((null? (component-actions (nth 3 part)))
           (message (string-append (nth 3 part) " has no actions")) #f)
          (else part))))

(define-command "chat-component-default" "Run the default action of the component M-up/M-down stepped to, else of the newest one"
  (lambda ()
    (let ((part (chat-component--here)))
      (when part
        (chat-component-run! (current-buffer) part (car (car (component-actions (nth 3 part))))))))
  'modes '(chat-mode))

(define-command "chat-component-actions" "Choose an action of the component M-up/M-down stepped to, else of the newest one"
  (lambda ()
    (let* ((buf (current-buffer)) (part (chat-component--here)))
      (when part
        (let* ((acts (component-actions (nth 3 part)))
               (label (lambda (a) (string-append (nth 2 a) "  " (cadr a)))))
          (completing-read (string-append (nth 3 part) ": ") (map label acts)
            (lambda (choice)
              (let ((a (find (lambda (a) (equal? (label a) choice)) acts)))
                (when a (chat-component-run! buf part (car a))))))))))
  'modes '(chat-mode))

(define-key "chat-mode-map" "M-RET" "chat-component-default")
(define-key "chat-mode-map" "C-c C-o" "chat-component-actions")

(when (boundp 'define-fence-kind!)
  (define-fence-kind! "component"
    "A UI component: the info names it, the body is its props as Scheme data. A chat draws it in place; (chat-components) lists the ones it draws."))

(define-style! 'chat-components "
.ag-component { margin: .5em 0 .8em; }
.ag-component > .ag-component-actions { padding: 6px 0 0; }
.ag-selected .ag-component > :first-child { outline: 1px solid var(--accent-fg); outline-offset: 2px; }
")

;; away from the bottom (ag-away, set by the page's scroller) the transcript
;; says so, pinned to the foot of the view
(define-style! 'chat-view-history "
.ag-scroll.ag-away::after {
  content: 'history · M-> back to the bottom';
  position: sticky; bottom: 10px; display: block; width: fit-content; margin: 0 auto;
  padding: 4px 14px; border: 1px solid var(--accent-fg); border-radius: 12px;
  background: var(--accent-fg); color: var(--window-bg); font: 600 13px var(--font-sans);
  box-shadow: 0 2px 10px rgba(0, 0, 0, .45);
  pointer-events: none;
}
")

;; typing answers at the bottom, so a key that types comes home

;; a key that types brings a chat read away from the bottom back to it:
;; the shared chat interface does it for every chat (chat-surface-type-follows!)
(remove-hook! 'post-command-hook 'chat-view-type-follows!)

(define (chat-view--mode-hook!) (chat-view-sync! (current-buffer)))

(add-hook! 'chat-mode-hook 'chat-view--mode-hook!)

;; read lookups agents call from eval-scheme-read
(public! 'agent-buf "(agent-buf SLUG) — the buffer of the agent SLUG")
(catalog-meta! 'function "agent-buf" 'effects '(read))
(public! 'agent-status "(agent-status SLUG) — the status of the agent SLUG, or 'dead when its buffer is gone")
(catalog-meta! 'function "agent-status" 'effects '(read))
(public! 'agent-slug-of "(agent-slug-of BUF) — the agent slug of chat BUF, or #f")
(catalog-meta! 'function "agent-slug-of" 'effects '(read))

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'chat)
(effects! '(read))
(public! 'chat-view-block "(chat-view-block BUF B OPEN-CARDS) — the view of one transcript block, or #f")
