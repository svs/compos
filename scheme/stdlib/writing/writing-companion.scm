;;; writing-companion.scm --- gptel-style composable writing companion.
;;;
;;; One composable function: (write-run! SPEC)
;;;   Inputs + Context + Directive -> Document Companion Chat -> Redirected Sink.
;;;
;;; Driven by the document's persistent companion chat (llm-companion-ensure!).
;;; We never dump the full document into the prompt (that busts prompt cache):
;;; the companion agent reads only the sections it needs via buffer-outline,
;;; buffer-section, and markdown-read while keeping its prefix cache warm.
;;;
;;; Sinks:
;;;   rewrite   -- inline candidate on durable markers (RET accept, d diff,
;;;                o original, r retry in same chat, n/p drafts, c chat, k reject)
;;;   replace   -- stream directly over the target range
;;;   below     -- insert a blank line and stream below the target range
;;;   side      -- stream into *writing* in the other window
;;;   kill-ring -- copy the cleaned output onto the kill ring

(require 'transient)

(define writing-companion-parent-package *loading-package*)
(define writing-companion-parent-namespace *loading-namespace*)
(define writing-companion-parent-domain *catalog-domain*)
(define writing-companion-parent-effects *catalog-effects*)

(package! 'writing-companion 'writing)
(domain! 'writing)
(effects! '(write))

;;; --- faces ------------------------------------------------------------------

(defface! 'write-pending-source 'fg "var(--dim-fg)")
(defface! 'write-candidate 'bg "color-mix(in srgb, var(--accent-fg) 10%, transparent)")
(defface! 'write-diff-del 'fg "var(--diff-del-fg)" 'bg "var(--diff-del-bg)")
(defface! 'write-diff-add 'fg "var(--diff-add-fg)" 'bg "var(--diff-add-bg)")
(defface! 'write-action-hint 'fg "var(--dim-fg)" 'size "0.78em")

;;; --- customization ----------------------------------------------------------

(defcustom 'writing-companion-presets
  '((clearer  "Clearer"
              "Rewrite this passage to be clearer, tighter, and more direct while preserving the author's voice and meaning.")
    (shorter  "Shorter"
              "Tighten this passage into fewer words without losing any concrete information or the author's voice.")
    (grammar  "Grammar & spelling"
              "Fix only grammar, punctuation, and spelling. Keep the wording, tone, and structure unchanged.")
    (plain    "Plain language"
              "Rewrite in plain, simple technical English: active voice, short sentences, one idea per sentence, no jargon or metaphor.")
    (vivid    "Vivid & concrete"
              "Make the prose more concrete and specific. Replace vague abstractions with clear details while preserving meaning.")
    (notes    "Fill [notes]"
              "Fill every inline [note] or <note> instruction in place.")
    (continue "Continue below"
              "Continue writing naturally from where the passage ends. Match the tone, style, and formatting. Output only the continuation."
              below)
    (critique "Critique"
              "Give a concise, honest editorial critique of this passage: clarity, flow, weak spots, and concrete suggestions. Use short bullet points."
              side))
  "Named writing presets: (NAME LABEL DIRECTIVE [DEFAULT-SINK])."
  'group 'writing 'type 'sexp)

(defcustom 'writing-companion-default-preset 'clearer
  "Preset used when writing-rewrite runs with an empty instruction and no inline [notes]."
  'group 'writing 'type 'symbol)

(defcustom 'writing-companion-default-sink 'rewrite
  "Default output destination for writing-menu: rewrite, replace, below, side, or kill-ring."
  'group 'writing 'type 'symbol)

(defcustom 'writing-companion-include-surrounding #f
  "When #t, include a short window of surrounding prose in the prompt. Default #f preserves prompt cache so the companion agent reads sections on demand."
  'group 'writing 'type 'boolean)

(defcustom 'writing-companion-side-buffer "*writing*"
  "Buffer name used by the 'side output sink."
  'group 'writing 'type 'string)

;;; --- pure helpers: reply cleanup, inline [notes], word diff -----------------

(effects! '(pure))

(define (writing--drop lst n)
  (if (or (<= n 0) (null? lst)) lst (writing--drop (cdr lst) (- n 1))))

(define (writing--trim-blank-front lines)
  (if (and (pair? lines) (equal? (string-trim (car lines)) ""))
      (writing--trim-blank-front (cdr lines))
      lines))

(define (writing--trim-blank-edges lines)
  (reverse (writing--trim-blank-front (reverse (writing--trim-blank-front lines)))))

(define (writing--extract-tagged text)
  "Extract the last <insert>...</insert> or <result>...</result> payload, or #f."
  (let ((g (re-groups "(?is).*(?:<insert>|<result>)(.*?)(?:</insert>|</result>)" text 0)))
    (and g
         (let ((span (nth 1 g)))
           (and span (substring-bytes text (car span) (cadr span)))))))

(define (writing--unwrap-fence text)
  (let* ((lines (writing--trim-blank-edges (string-split (or text "") "\n")))
         (n (length lines)))
    (if (and (>= n 2)
             (string-prefix? "```" (string-trim (car lines)))
             (equal? (string-trim (nth (- n 1) lines)) "```"))
        (string-join (writing--trim-blank-edges (take (cdr lines) (- n 2))) "\n")
        (string-join lines "\n"))))

(define (writing--preamble-line? line)
  (let ((t (string-trim line)))
    (and (not (equal? t ""))
         (re-match "(?i)^(here('| i)s|here are|sure[,!.:]?|certainly[,!.:]?|of course[,!.:]?|below is|below are|okay[,!.:]?|alright[,!.:]?|i('ve| have)? (found|fetched|inserted|written|drafted|rewritten|updated|created|put|added))\\b" t)
         (or (string-suffix? ":" t)
             (string-suffix? "!" t)
             (re-match "(?i)^(sure|certainly|of course|okay|alright|here('| i)s|here are|below is|below are|i('ve| have)? (found|fetched|inserted|written|drafted|rewritten|updated|created|put|added))\\b.*\\.$" t)))))

(define (writing--signoff-line? line)
  (let ((t (string-trim line)))
    (and (not (equal? t ""))
         (re-match "(?i)^(let me know|hope (this|that) helps|feel free|would you like|if you('d| would)? (like|want)|i can (also|adjust|change|find|replace)|want me to)\\b" t))))

(define (writing--split-paragraphs text)
  "Split TEXT into non-empty paragraph strings separated by blank lines."
  (let loop ((ls (string-split (or text "") "\n")) (cur '()) (out '()))
    (cond
      ((null? ls)
       (let ((out2 (if (pair? cur) (cons (string-join (reverse cur) "\n") out) out)))
         (reverse out2)))
      ((equal? (string-trim (car ls)) "")
       (let ((out2 (if (pair? cur) (cons (string-join (reverse cur) "\n") out) out)))
         (loop (cdr ls) '() out2)))
      (else
       (loop (cdr ls) (cons (car ls) cur) out)))))

(define (writing--strip-chatter text)
  "Fallback cleanup when a model omits <insert> tags: strip chatty preamble and sign-off."
  (let* ((paras (writing--split-paragraphs text))
         ;; Drop leading conversational paragraph if content follows
         (paras (if (and (>= (length paras) 2)
                         (writing--preamble-line? (car paras)))
                    (cdr paras)
                    paras))
         ;; Drop trailing conversational sign-off paragraph if content precedes it
         (paras (if (and (>= (length paras) 2)
                         (writing--signoff-line? (car (reverse paras))))
                    (reverse (cdr (reverse paras)))
                    paras))
         (joined (string-join paras "\n\n"))
         ;; Also handle a single-newline preamble like "Here is ...:\nactual text"
         (lines (string-split joined "\n"))
         (lines (if (and (>= (length lines) 2)
                         (string-suffix? ":" (string-trim (car lines)))
                         (writing--preamble-line? (car lines)))
                    (writing--trim-blank-front (cdr lines))
                    lines)))
    (string-join lines "\n")))

(define (writing-clean-reply reply)
  "Extract the <insert>...</insert> payload (discarding outside chatter), unwrap fences, and strip fallback conversational preamble/sign-off."
  (let* ((raw (or reply ""))
         (tagged (writing--extract-tagged raw)))
    (if tagged
        (writing--unwrap-fence tagged)
        (writing--unwrap-fence (writing--strip-chatter (writing--unwrap-fence raw))))))

(define writing--html-tags
  '("a" "abbr" "b" "br" "code" "del" "em" "hr" "i" "img" "ins" "li" "ol" "p"
    "pre" "s" "span" "strong" "sub" "sup" "table" "td" "th" "tr" "u" "ul"
    "div" "kbd" "mark" "details" "summary" "blockquote" "h1" "h2" "h3" "h4"))

(define (writing--angle-note? inner)
  (let ((t (string-trim inner)))
    (and (not (equal? t ""))
         (not (string-contains? t "://"))
         (not (string-prefix? "mailto:" t))
         (not (and (string-contains? t "@") (not (string-contains? t " "))))
         (let* ((bare (if (string-prefix? "/" t) (substring t 1 (string-length t)) t))
                (tok (car (string-split bare " ")))
                (tag (string-downcase (if (string-suffix? "/" tok)
                                          (substring tok 0 (- (string-length tok) 1))
                                          tok))))
           (not (member tag writing--html-tags))))))

(define (writing-find-notes text)
  "Find inline [note] or <note> instructions in TEXT -> ((START END BODY) ...).
BYTE offsets. Skips [[wikilinks]], [markdown](links), <https://...>, and HTML tags."
  (let ((len (string-byte-length text))
        (hits (re-find* "\[[^\[\]\n]+\]|<[^<>\n]+>" text)))
    (filter
      (lambda (x) x)
      (map
        (lambda (span)
          (let* ((s (car span))
                 (e (cadr span))
                 (open (substring-bytes text s (+ s 1)))
                 (inner (substring-bytes text (+ s 1) (- e 1))))
            (cond
              ((equal? open "[")
               (let ((prev (and (> s 0) (substring-bytes text (- s 1) s)))
                     (next (and (< e len) (substring-bytes text e (+ e 1)))))
                 (and (not (equal? prev "["))
                      (not (equal? next "]"))
                      (not (equal? next "("))
                      (not (equal? (string-trim inner) ""))
                      (list s e (string-trim inner)))))
              ((equal? open "<")
               (and (writing--angle-note? inner)
                    (list s e (string-trim inner))))
              (else #f))))
        hits))))

(define (writing-fill-notes passage notes reply)
  "Apply numbered N: TEXT lines from REPLY onto NOTES in PASSAGE, or #f if incomplete."
  (let* ((n (length notes))
         (pairs
           (filter (lambda (x) x)
             (map (lambda (line)
                    (let ((g (re-groups "^[ \t]*([0-9]+)[.):][ \t]*(.*)$" line 0)))
                      (and g
                           (let* ((g1 (nth 1 g))
                                  (g2 (nth 2 g))
                                  (k (and g1 (string->number (substring-bytes line (car g1) (cadr g1)))))
                                  (v (and g2 (substring-bytes line (car g2) (cadr g2)))))
                             (and k (cons k (string-trim (or v ""))))))))
                  (string-split (writing-clean-reply reply) "\n")))))
    (let loop ((i 1) (ns notes) (pos 0) (parts '()))
      (if (null? ns)
          (apply string-append (reverse (cons (substring-bytes passage pos (string-byte-length passage)) parts)))
          (let ((hit (assoc i pairs)))
            (if (not hit)
                #f
                (let* ((note (car ns))
                       (s (car note))
                       (e (cadr note)))
                  (loop (+ i 1) (cdr ns) e
                        (cons (cdr hit) (cons (substring-bytes passage pos s) parts))))))))))

(define (writing--tokenize text)
  "Byte-safe word and whitespace tokenizer for inline diffs."
  (map (lambda (span) (substring-bytes text (car span) (cadr span)))
       (re-find* "[^ \t\n]+|[ \t\n]+" text)))

(define (writing--common-prefix a b)
  (let loop ((a a) (b b) (acc '()))
    (if (and (pair? a) (pair? b) (equal? (car a) (car b)))
        (loop (cdr a) (cdr b) (cons (car a) acc))
        (list (reverse acc) a b))))

(define (writing--lcs-table va vb na nb)
  "Build pure bottom-up LCS DP table as a vector of row vectors."
  (let ((zero-row (make-vector (+ nb 1) 0)))
    (let row-loop ((i (- na 1)) (next-row zero-row) (rows (list zero-row)))
      (if (< i 0)
          (list->vector rows)
          (let ((ai (vector-ref va i)))
            (let col-loop ((j (- nb 1)) (acc (list 0)))
              (if (< j 0)
                  (let ((cur-row (list->vector acc)))
                    (row-loop (- i 1) cur-row (cons cur-row rows)))
                  (let ((val (if (equal? ai (vector-ref vb j))
                                 (+ 1 (vector-ref next-row (+ j 1)))
                                 (max (vector-ref next-row j) (car acc)))))
                    (col-loop (- j 1) (cons val acc))))))))))

(define (writing--coalesce-ops ops)
  (let loop ((ops ops) (acc '()))
    (cond
      ((null? ops) (reverse acc))
      ((and (pair? acc) (equal? (car (car acc)) (car (car ops))))
       (loop (cdr ops)
             (cons (list (car (car acc)) (string-append (cadr (car acc)) (cadr (car ops))))
                   (cdr acc))))
      (else (loop (cdr ops) (cons (car ops) acc))))))

(define (writing-word-diff old-text new-text)
  "Word-level diff returning ((eq|del|add TEXT) ...)."
  (cond
    ((equal? old-text new-text)
     (if (equal? old-text "") '() (list (list 'eq old-text))))
    (else
     (let* ((ta (writing--tokenize old-text))
            (tb (writing--tokenize new-text))
            (p (writing--common-prefix ta tb))
            (pref (car p))
            (ra (cadr p))
            (rb (caddr p))
            (s (writing--common-prefix (reverse ra) (reverse rb)))
            (suff (reverse (car s)))
            (ma (reverse (cadr s)))
            (mb (reverse (caddr s)))
            (na (length ma))
            (nb (length mb))
            (mid
              (cond
                ((and (= na 0) (= nb 0)) '())
                ((= na 0) (list (list 'add (apply string-append mb))))
                ((= nb 0) (list (list 'del (apply string-append ma))))
                ((> (* na nb) 40000)
                 (list (list 'del (apply string-append ma))
                       (list 'add (apply string-append mb))))
                (else
                 (let* ((va (list->vector ma))
                        (vb (list->vector mb))
                        (dp (writing--lcs-table va vb na nb)))
                   (let trace ((i 0) (j 0) (out '()))
                     (cond
                       ((and (= i na) (= j nb)) (reverse out))
                       ((= i na)
                        (trace i (+ j 1) (cons (list 'add (vector-ref vb j)) out)))
                       ((= j nb)
                        (trace (+ i 1) j (cons (list 'del (vector-ref va i)) out)))
                       ((equal? (vector-ref va i) (vector-ref vb j))
                        (trace (+ i 1) (+ j 1) (cons (list 'eq (vector-ref va i)) out)))
                       ((>= (vector-ref (vector-ref dp (+ i 1)) j)
                            (vector-ref (vector-ref dp i) (+ j 1)))
                        (trace (+ i 1) j (cons (list 'del (vector-ref va i)) out)))
                       (else
                        (trace i (+ j 1) (cons (list 'add (vector-ref vb j)) out))))))))))
       (writing--coalesce-ops
         (append
           (if (pair? pref) (list (list 'eq (apply string-append pref))) '())
           mid
           (if (pair? suff) (list (list 'eq (apply string-append suff))) '())))))))

(define (writing-render-word-diff old-text new-text)
  "Render a word diff as (TEXT ((REL-START REL-END FACE) ...)) using byte offsets."
  (let loop ((ops (writing-word-diff old-text new-text)) (off 0) (parts '()) (ov '()))
    (if (null? ops)
        (list (apply string-append (reverse parts)) (reverse ov))
        (let* ((op (car ops))
               (kind (car op))
               (txt (cadr op))
               (len (string-byte-length txt))
               (end (+ off len))
               (ov2 (cond
                      ((equal? kind 'del) (cons (list off end 'write-diff-del) ov))
                      ((equal? kind 'add) (cons (list off end 'write-diff-add) ov))
                      (else ov))))
          (loop (cdr ops) end (cons txt parts) ov2)))))

;;; --- input extractors -------------------------------------------------------

(effects! '(read))

(define (writing--paragraph-bounds text pos)
  "Byte range (START END) of the paragraph containing POS in TEXT."
  (let* ((len (string-byte-length text))
         (p (max 0 (min pos len)))
         (seps (re-find* "\n[ \t]*\n+" text)))
    (let* ((before (filter (lambda (sp) (<= (cadr sp) p)) seps))
           (after (filter (lambda (sp) (>= (car sp) p)) seps))
           (s (if (pair? before) (cadr (nth (- (length before) 1) before)) 0))
           (e (if (pair? after) (car (car after)) len)))
      (let loop-s ((s s))
        (if (and (< s e) (member (substring-bytes text s (+ s 1)) '("\n" "\r")))
            (loop-s (+ s 1))
            (let loop-e ((e e))
              (if (and (> e s) (member (substring-bytes text (- e 1) e) '("\n" "\r")))
                  (loop-e (- e 1))
                  (list s e))))))))

(define (writing--sentence-bounds text pos)
  "Byte range (START END) of the sentence containing POS within its paragraph."
  (let* ((pb (writing--paragraph-bounds text pos))
         (ps (car pb))
         (pe (cadr pb))
         (para (substring-bytes text ps pe))
         (rel (max 0 (min (- pos ps) (string-byte-length para))))
         (ends (re-find* "[.!?][\"')\]]*(?:[ \t\n]+|$)" para))
         (before (filter (lambda (sp) (<= (cadr sp) rel)) ends))
         (after (filter (lambda (sp) (>= (cadr sp) rel)) ends))
         (s (if (pair? before) (cadr (nth (- (length before) 1) before)) 0))
         (e (if (pair? after) (cadr (car after)) (string-byte-length para)))
         (seg (substring-bytes para s e)))
    (list (+ ps s) (+ ps s (string-byte-length (string-trim-right seg))))))

(define (writing--heading-level line)
  (let ((g (re-groups "^(#{1,6})[ \t]+" line 0)))
    (and g (let ((g1 (nth 1 g))) (- (cadr g1) (car g1))))))

(define (writing--section-bounds text pos)
  "Byte range (START END) of the Markdown heading section containing POS."
  (let* ((lines (string-split text "\n"))
         (p (max 0 (min pos (string-byte-length text)))))
    (let loop ((ls lines) (off 0) (cur-start #f) (cur-lvl #f))
      (if (null? ls)
          (if cur-start (list cur-start (string-byte-length text))
              (writing--paragraph-bounds text pos))
          (let* ((line (car ls))
                 (next-off (+ off (string-byte-length line) 1))
                 (lvl (writing--heading-level line)))
            (cond
              ((and cur-start (> off p) lvl (<= lvl cur-lvl))
               (list cur-start (max cur-start (- off 1))))
              ((and (<= off p) lvl)
               (loop (cdr ls) next-off off lvl))
              (else
               (loop (cdr ls) next-off cur-start cur-lvl))))))))

(define (writing--line-range buf start end)
  (with-current-buffer buf
    (lambda ()
      (list (line-number-at-pos start) (line-number-at-pos end)))))

(define (writing-extract-input buf kind &optional prompt-text)
  "Extract input plist ('text 'start 'end 'kind) from BUF."
  (let* ((text (buffer-text buf))
         (pt (with-current-buffer buf (lambda () (point))))
         (mk (with-current-buffer buf (lambda () (mark))))
         (has-reg (and mk (number? mk) (not (= mk pt))))
         (rs (and has-reg (min mk pt)))
         (re (and has-reg (max mk pt))))
    (cond
      ((and (list? kind) (plist-get kind 'text))
       kind)
      ((equal? kind 'prompt)
       (list 'text (or prompt-text "") 'start pt 'end pt 'kind 'prompt))
      ((equal? kind 'region)
       (if has-reg
           (list 'text (substring-bytes text rs re) 'start rs 'end re 'kind 'region)
           #f))
      ((equal? kind 'sentence)
       (let ((b (writing--sentence-bounds text pt)))
         (list 'text (substring-bytes text (car b) (cadr b)) 'start (car b) 'end (cadr b) 'kind 'sentence)))
      ((equal? kind 'paragraph)
       (let ((b (writing--paragraph-bounds text pt)))
         (list 'text (substring-bytes text (car b) (cadr b)) 'start (car b) 'end (cadr b) 'kind 'paragraph)))
      ((equal? kind 'section)
       (let ((b (writing--section-bounds text pt)))
         (list 'text (substring-bytes text (car b) (cadr b)) 'start (car b) 'end (cadr b) 'kind 'section)))
      ((equal? kind 'before-point)
       ;; Keep before-point bounded to the current section (or paragraph) so we
       ;; never dump a whole large document and bust prompt cache.
       (let* ((b (writing--section-bounds text pt))
              (s (car b))
              (e (max s (min pt (cadr b)))))
         (list 'text (substring-bytes text s e) 'start s 'end e 'kind 'before-point)))
      (else ;; 'auto: active region, else paragraph at point
       (if has-reg
           (list 'text (substring-bytes text rs re) 'start rs 'end re 'kind 'region)
           (let ((b (writing--paragraph-bounds text pt)))
             (list 'text (substring-bytes text (car b) (cadr b)) 'start (car b) 'end (cadr b) 'kind 'paragraph)))))))

;;; --- context bag (reference-first to preserve prompt cache) -----------------

(effects! '(write))

(defvar '*writing-context-bag* '())
(define *writing-ctx-seq* 0)

(define (writing--next-ctx-id!)
  (set! *writing-ctx-seq* (+ 1 *writing-ctx-seq*))
  (string-append "ctx" (number->string *writing-ctx-seq*)))

(define (writing-context-bag)
  "Return the current writing context bag items."
  *writing-context-bag*)

(define (writing-context-add-item! item)
  "Add a context item plist to the writing context bag and return it."
  (let ((entry (plist-put item 'id (writing--next-ctx-id!))))
    (set! *writing-context-bag* (append *writing-context-bag* (list entry)))
    entry))

(define (writing-context-clear!)
  "Clear all items from the writing context bag."
  (set! *writing-context-bag* '())
  '())

(define (writing-context-remove! id)
  "Remove item ID from the writing context bag."
  (set! *writing-context-bag*
    (filter (lambda (x) (not (equal? (plist-get x 'id) id))) *writing-context-bag*))
  *writing-context-bag*)

(define (writing--format-context-item item)
  "Format a context item without dumping volatile full buffers (preserves cache)."
  (let ((k (plist-get item 'kind)))
    (cond
      ((equal? k 'region)
       (string-append "Pinned excerpt from " (or (plist-get item 'buffer) "buffer")
                      ":\n" (or (plist-get item 'text) "")))
      ((equal? k 'buffer)
       (string-append "Reference buffer: " (or (plist-get item 'buffer) "")
                      " (read only the sections you need with buffer-outline / buffer-section)"))
      ((equal? k 'file)
       (string-append "Reference file: " (or (plist-get item 'path) "")
                      " (read only the sections you need with file-outline / file-section)"))
      (else #f))))

(define (writing--surrounding-context buf start end)
  (let* ((text (buffer-text buf))
         (len (string-byte-length text))
         (b-start (max 0 (- start 600)))
         (a-end (min len (+ end 600)))
         (before (string-trim (substring-bytes text b-start start)))
         (after (string-trim (substring-bytes text end a-end))))
    (string-append
      (if (equal? before "") "" (string-append "Context before:\n" before "\n\n"))
      (if (equal? after "") "" (string-append "Context after:\n" after "\n\n")))))

(define (writing-build-prompt buf start end passage directive sink include-surrounding? extra-context)
  "Build a cache-friendly prompt for the document's companion chat."
  (let* ((mode (buffer-local-value 'mode-name buf))
         (lrange (writing--line-range buf start end))
         (notes (and (or (equal? directive "")
                         (equal? directive 'notes))
                     (writing-find-notes passage)))
         (notes (and (pair? notes) notes))
         (ctx-blocks
           (filter (lambda (x) (and x (not (equal? x ""))))
                   (map writing--format-context-item (or extra-context '()))))
         (ctx-str (if (null? ctx-blocks) ""
                      (string-append "Additional references:\n"
                                     (string-join ctx-blocks "\n\n") "\n\n")))
         (surr (if include-surrounding?
                   (writing--surrounding-context buf start end)
                   ""))
         (loc (string-append "Target buffer: " buf
                             (if mode (string-append " (" mode ")") "")
                             ", lines " (number->string (car lrange))
                             "-" (number->string (cadr lrange)) ".\n"
                             "Do not edit the buffer yourself. If you need surrounding context from this document, read only the sections you need with buffer-outline, buffer-section, or markdown-read.\n\n")))
    (if notes
        (list 'notes notes
              'prompt
              (string-append
                loc ctx-str surr
                "Fill each bracketed author note in the passage below.\n\n"
                "Passage:\n" passage "\n\n"
                "Notes to fill (in order):\n"
                (let loop ((ns notes) (i 1) (acc '()))
                  (if (null? ns) (string-join (reverse acc) "\n")
                      (loop (cdr ns) (+ i 1)
                            (cons (string-append (number->string i) ": " (caddr (car ns))) acc))))
                "\n\nReply with ONLY one line per note in the exact format `N: replacement text`. "
                "No commentary, no quotes, no code fences."))
        (let* ((eff-dir (if (or (not directive) (equal? directive ""))
                            (caddr (or (assoc writing-companion-default-preset writing-companion-presets)
                                       (car writing-companion-presets)))
                            directive))
               (reply-rule
                 (cond
                   ((equal? sink 'side)
                    "Reply concisely in Markdown. Do not wrap the whole reply in a code fence.")
                   ((equal? sink 'below)
                    "Put ONLY the text to insert below the passage inside <insert>...</insert> tags. Anything outside <insert>...</insert> is discarded.")
                   ((and (= start end) (equal? passage ""))
                    "Put ONLY the exact Markdown or text to insert at the cursor inside <insert>...</insert> tags. Anything outside <insert>...</insert> is discarded. You may use your tools to search or fetch if needed; for images use standard Markdown image syntax ![alt](url) with a real verified URL or local path.")
                   (else
                    "Put ONLY the rewritten passage inside <insert>...</insert> tags, preserving indentation and adding no extra heading or trailing blank line. Anything outside <insert>...</insert> is discarded."))))
          (list 'notes #f
                'prompt
                (string-append
                  loc ctx-str surr
                  "Instruction: " eff-dir "\n\n"
                  (if (equal? passage "")
                      ""
                      (string-append "Passage:\n" passage "\n\n"))
                  reply-rule))))))

;;; --- companion-chat transport (prompt-cache preserving) ---------------------

;; Injectable test hook: (FN REQ ON-CHUNK ON-DONE ON-ERROR [ON-ACTIVITY ON-RESET]) -> CANCEL-THUNK
(defvar '*write-llm-runner* #f)

;; Active and queued writing turns keyed by companion chat agent slug.
(define *writing-active-turns* '())
(define *writing-queued-turns* '())

(define (writing--active-turn slug)
  (let ((e (assoc slug *writing-active-turns*))) (and e (cadr e))))

(define (writing--set-active-turn! slug turn)
  (set! *writing-active-turns*
    (if turn
        (alist-put *writing-active-turns* slug turn)
        (alist-delete *writing-active-turns* slug))))

(define (writing--remove-queued! slug token)
  (let ((q (or (let ((e (assoc slug *writing-queued-turns*))) (and e (cadr e))) '())))
    (let ((rest (filter (lambda (pair) (not (equal? (car pair) token))) q)))
      (set! *writing-queued-turns*
        (if (null? rest)
            (alist-delete *writing-queued-turns* slug)
            (alist-put *writing-queued-turns* slug rest))))))

(define (writing--on-agent-events! slug events)
  "Route companion chat events to an active writing turn, or drain queued turns."
  (let ((turn (writing--active-turn slug)))
    (if (not turn)
        ;; When the companion finishes booting (ready) or ends a turn, drain queued turns.
        (when (find (lambda (e) (memq (plist-get e 'type) '(ready turn-end turn-failed))) events)
          (writing--drain-queue! slug))
        (for-each
          (lambda (e)
            (let ((cur (writing--active-turn slug)))
              (when cur
                (let ((t (plist-get e 'type))
                      (on-chunk (plist-get cur 'on-chunk))
                      (on-activity (plist-get cur 'on-activity))
                      (on-reset (plist-get cur 'on-reset))
                      (on-done (plist-get cur 'on-done))
                      (on-error (plist-get cur 'on-error)))
                  (cond
                    ((eq? t 'thought)
                     (when on-activity (on-activity "thinking...")))
                    ((eq? t 'tool-call)
                     ;; Multi-round safety: discard any pre-tool chatter so only
                     ;; the final assistant round becomes the replacement prose.
                     (writing--set-active-turn! slug (plist-put cur 'acc ""))
                     (when on-reset (on-reset))
                     (when on-activity
                       (let ((nm (or (plist-get e 'name) (plist-get e 'title) "context")))
                         (on-activity (string-append "reading " nm "...")))))
                    ((eq? t 'tool-update)
                     (when (and on-activity (member (plist-get e 'status) '("completed" "failed")))
                       (on-activity "writing...")))
                    ((eq? t 'chunk)
                     (let ((txt (or (plist-get e 'text) "")))
                       (when (not (equal? txt ""))
                         (let ((acc (string-append (or (plist-get cur 'acc) "") txt)))
                           (writing--set-active-turn! slug (plist-put cur 'acc acc))
                           (when on-chunk (on-chunk txt acc))))))
                    ((eq? t 'error)
                     (let ((msg (or (plist-get e 'text) "LLM request failed")))
                       (writing--set-active-turn! slug (plist-put cur 'error msg))))
                    ((memq t '(turn-end turn-failed))
                     (let ((err (or (plist-get cur 'error)
                                    (and (eq? t 'turn-failed)
                                         (or (plist-get e 'text) "LLM turn failed"))))
                           (acc (or (plist-get cur 'acc) "")))
                       (writing--set-active-turn! slug #f)
                       (if err
                           (when on-error (on-error err))
                           (when on-done (on-done acc)))
                       (writing--drain-queue! slug))))))))
          events))))

(define (writing--on-agent-status! slug)
  (when (and (eq? (agent-status slug) 'idle)
             (not (writing--active-turn slug)))
    (writing--drain-queue! slug)))

(add-hook! '(agent-events-hook writing-companion) writing--on-agent-events!)
(add-hook! '(agent-status-hook writing-companion) writing--on-agent-status!)

(define (writing--ensure-companion buf &optional chat-override model)
  "Return (CHAT SLUG) for BUF's persistent companion chat, switching model if asked."
  (let* ((chat (if (and (string? chat-override) (buffer-exists? chat-override))
                   chat-override
                   (car (llm-companion-ensure! buf))))
         (existing (agent-slug-of chat))
         (slug (if (and existing (not (eq? (agent-status existing) 'dead)))
                   existing
                   (chat-ensure-runtime! chat))))
    (when (and (string? model) (not (equal? model "")) (boundp 'llm-session-set-model!))
      (ignore-errors (lambda () (llm-session-set-model! slug model))))
    (list chat slug)))

(define (writing--display-summary label passage)
  (let* ((first-line (car (string-split (string-trim (or passage "")) "\n")))
         (snip (if (> (string-length first-line) 72)
                   (string-append (substring first-line 0 72) "...")
                   first-line)))
    (string-append "[writing"
                   (if (and label (not (equal? label ""))) (string-append " · " label) "")
                   "] " snip)))

(define (writing--invoke-runner! runner req on-chunk on-done on-error on-activity on-reset)
  (or (ignore-errors (lambda () (runner req on-chunk on-done on-error on-activity on-reset)))
      (runner req on-chunk on-done on-error)))

(define *writing-turn-seq* 0)

(define (writing--next-turn-token!)
  (set! *writing-turn-seq* (+ 1 *writing-turn-seq*))
  (string-append "wt" (number->string *writing-turn-seq*)))

(define (writing--stream! buf prompt display model chat-override on-chunk on-done on-error &optional on-activity on-reset)
  "Send PROMPT through BUF's companion chat (or *write-llm-runner* in tests). Returns (CHAT CANCEL-THUNK)."
  (if *write-llm-runner*
      (let* ((req (list 'buffer buf 'prompt prompt 'display display 'model model))
             (cancel (writing--invoke-runner! *write-llm-runner* req on-chunk on-done on-error on-activity on-reset)))
        (list #f (if (procedure? cancel) cancel (lambda () #f))))
      (let* ((pair (writing--ensure-companion buf chat-override model))
             (chat (car pair))
             (slug (cadr pair))
             (token (writing--next-turn-token!))
             (cancelled #f)
             (dispatch!
               (lambda ()
                 (unless cancelled
                   (let* ((ctx-once (if (boundp 'agent-chat-context-once)
                                        (agent-chat-context-once chat)
                                        ""))
                          (wire (string-append ctx-once prompt)))
                     (writing--set-active-turn! slug
                       (list 'token token 'slug slug 'chat chat 'buf buf
                             'acc "" 'error #f
                             'on-chunk on-chunk 'on-activity on-activity
                             'on-reset on-reset 'on-done on-done 'on-error on-error))
                     (when on-activity (on-activity "writing..."))
                     (agent-prompt! slug wire display)))))
             (st (agent-status slug))
             (busy? (or (writing--active-turn slug)
                        (not (equal? st 'idle)))))
        (if busy?
            (begin
              (when on-activity
                (on-activity (if (eq? st 'starting) "starting..." "queued...")))
              (let ((q (or (let ((e (assoc slug *writing-queued-turns*))) (and e (cadr e))) '())))
                (set! *writing-queued-turns*
                  (alist-put *writing-queued-turns* slug (append q (list (cons token dispatch!))))))
              ;; Re-check in case the session reached idle before we finished enqueueing.
              (when (and (not (writing--active-turn slug)) (eq? (agent-status slug) 'idle))
                (writing--drain-queue! slug)))
            (dispatch!))
        (list chat
              (lambda ()
                (set! cancelled #t)
                (writing--remove-queued! slug token)
                (let ((cur (writing--active-turn slug)))
                  (when (and cur (equal? (plist-get cur 'token) token))
                    (writing--set-active-turn! slug #f)
                    (ignore-errors (lambda () (llm-session-cancel! slug)))
                    (writing--drain-queue! slug))))))))

;; Helper for queued-turn drainage when items are (TOKEN . THUNK) pairs:
(define (writing--drain-queue! slug)
  (when (not (writing--active-turn slug))
    (let ((q (or (let ((e (assoc slug *writing-queued-turns*))) (and e (cadr e))) '())))
      (when (pair? q)
        (let ((next (car q))
              (rest (cdr q)))
          (set! *writing-queued-turns*
            (if (null? rest)
                (alist-delete *writing-queued-turns* slug)
                (alist-put *writing-queued-turns* slug rest)))
          ((cdr next)))))))

;;; --- durable marker-tracked inline rewrites ---------------------------------

(define *writing-rw-seq* 0)

(define (writing--next-rw-id!)
  (set! *writing-rw-seq* (+ 1 *writing-rw-seq*))
  (string-append "rw" (number->string *writing-rw-seq*)))

(define (writing--rewrites buf)
  (if (buffer-exists? buf)
      (or (buffer-local-value 'writing-rewrites buf) '())
      '()))

(define (writing--set-rewrites! buf rws)
  (when (buffer-exists? buf)
    (desktop-skip! buf 'writing-rewrites)
    (buffer-set-local! buf 'writing-rewrites rws)))

(define (writing--rw-find buf id)
  (find (lambda (r) (equal? (plist-get r 'id) id)) (writing--rewrites buf)))

(define (writing--rw-put! buf rw)
  (let ((id (plist-get rw 'id)))
    (writing--set-rewrites! buf
      (cons rw (filter (lambda (r) (not (equal? (plist-get r 'id) id)))
                       (writing--rewrites buf))))
    rw))

(define (writing--rw-drop! buf id)
  (writing--set-rewrites! buf
    (filter (lambda (r) (not (equal? (plist-get r 'id) id)))
            (writing--rewrites buf))))

(define (writing--rw-bounds buf rw)
  (let ((s (buffer-local-value (plist-get rw 'start-local) buf))
        (e (buffer-local-value (plist-get rw 'end-local) buf)))
    (and (number? s) (number? e) (<= 0 s) (<= s e) (<= e (buffer-size buf))
         (list s e))))

(define (writing-rewrite-at buf pos)
  "Return the pending rewrite record containing POS in BUF, or #f."
  (find (lambda (rw)
          (let ((b (writing--rw-bounds buf rw)))
            (and b (<= (car b) pos) (<= pos (cadr b)))))
        (writing--rewrites buf)))

(define (writing--rw-current-draft rw)
  (let ((ds (plist-get rw 'drafts))
        (i (or (plist-get rw 'draft-idx) 0)))
    (and (pair? ds) (< i (length ds)) (nth i ds))))

(define (writing--rw-hint rw)
  (let* ((view (plist-get rw 'view))
         (ds (or (plist-get rw 'drafts) '()))
         (n (length ds))
         (idx (+ 1 (or (plist-get rw 'draft-idx) 0)))
         (count (if (> n 1) (string-append (number->string idx) "/" (number->string n) " · ") "")))
    (cond
      ((equal? view 'streaming) "")
      ((equal? view 'diff)
       (string-append " [" count "DIFF · RET accept · d candidate · o orig · c chat · k reject]"))
      ((equal? view 'original)
       (string-append " [" count "ORIGINAL · o candidate · d diff · c chat · k reject]"))
      ((equal? (plist-get rw 'original) "")
       (string-append " [" count "RET accept · r retry"
                      (if (> n 1) " · n/p" "")
                      " · c chat · k discard]"))
      (else
       (string-append " [" count "RET accept · d diff · r retry"
                      (if (> n 1) " · n/p" "")
                      " · c chat · k reject]")))))

(define (writing--paint-rewrites! buf)
  (when (buffer-exists? buf)
    (let ((ovs
            (apply append
              (map (lambda (rw)
                     (let ((b (writing--rw-bounds buf rw)))
                       (if (not b)
                           '()
                           (let ((s (car b)) (e (cadr b)) (view (plist-get rw 'view)))
                             (cond
                               ((equal? view 'streaming)
                                (let ((status (or (plist-get rw 'status) "writing...")))
                                  (list (chrome-before s (string-append status " ") "llm-thinking-spinner")
                                        (list s e 'write-pending-source))))
                               ((equal? view 'diff)
                                (append
                                  (map (lambda (r) (list (+ s (car r)) (+ s (cadr r)) (caddr r)))
                                       (or (plist-get rw 'diff-overlays) '()))
                                  (list (chrome-after e (writing--rw-hint rw) "write-action-hint"))))
                               ((equal? view 'original)
                                (list (list s e 'write-pending-source)
                                      (chrome-after e (writing--rw-hint rw) "write-action-hint")))
                               (else
                                (list (list s e 'write-candidate)
                                      (chrome-after e (writing--rw-hint rw) "write-action-hint"))))))))
                   (writing--rewrites buf)))))
      (overlay-set! buf 'writing-rewrites ovs))))

(define (writing--rw-swap-text! buf rw new-text)
  (let ((b (writing--rw-bounds buf rw)))
    (when b
      (let ((s (car b)) (e (cadr b))
            (sl (plist-get rw 'start-local))
            (el (plist-get rw 'end-local)))
        (undo-group! buf #t)
        (unwind-protect
          (lambda ()
            (when (> e s) (buffer-delete-range! buf s (- e s)))
            (buffer-insert! buf s new-text))
          (lambda () (undo-group! buf #f)))
        (buffer-set-local! buf sl s)
        (buffer-set-local! buf el (+ s (string-byte-length new-text)))))))

(define (writing--rw-show-view! buf id view)
  (let ((rw (writing--rw-find buf id)))
    (when rw
      (let ((orig (plist-get rw 'original))
            (cand (or (writing--rw-current-draft rw) (plist-get rw 'original))))
        (cond
          ((equal? view 'diff)
           (let* ((res (writing-render-word-diff orig cand))
                  (txt (car res))
                  (ovs (cadr res)))
             (writing--rw-swap-text! buf rw txt)
             (writing--rw-put! buf (plist-put (plist-put rw 'view 'diff) 'diff-overlays ovs))))
          ((equal? view 'original)
           (writing--rw-swap-text! buf rw orig)
           (writing--rw-put! buf (plist-put (plist-put rw 'view 'original) 'diff-overlays '())))
          (else
           (writing--rw-swap-text! buf rw cand)
           (writing--rw-put! buf (plist-put (plist-put rw 'view 'candidate) 'diff-overlays '()))))
        (writing--paint-rewrites! buf)))))

(define (writing--rw-cleanup-markers! buf rw)
  (let ((sl (plist-get rw 'start-local))
        (el (plist-get rw 'end-local)))
    (buffer-set-local! buf sl #f)
    (buffer-set-local! buf el #f)))

(define (writing--rw-start! buf start end original directive notes model chat-override prompt display &optional existing-id)
  (let* ((id (or existing-id (writing--next-rw-id!)))
         (sl (string->symbol (string-append "writing-rw-" id "-start")))
         (el (string->symbol (string-append "writing-rw-" id "-end")))
         (prev (and existing-id (writing--rw-find buf existing-id))))
    (unless prev
      (desktop-skip! buf sl)
      (desktop-skip! buf el)
      (buffer-set-local! buf sl start)
      (buffer-set-local! buf el end)
      (buffer-marker-local! buf sl 'stay)
      (buffer-marker-local! buf el 'advance))
    (let ((rw (list 'id id 'start-local sl 'end-local el
                    'original (if prev (plist-get prev 'original) original)
                    'directive directive 'model model 'chat chat-override
                    'notes notes
                    'drafts (if prev (plist-get prev 'drafts) '())
                    'draft-idx (if prev (plist-get prev 'draft-idx) 0)
                    'view 'streaming 'status "writing..."
                    'diff-overlays '() 'cancel #f)))
      (writing--rw-put! buf rw)
      (writing--paint-rewrites! buf)
      (let ((res
              (writing--stream! buf prompt display model chat-override
                ;; on-chunk
                (lambda (_chunk _acc) #t)
                ;; on-done
                (lambda (full)
                  (when (buffer-exists? buf)
                    (let ((live (writing--rw-find buf id)))
                      (when live
                        (let* ((cleaned (writing-clean-reply full))
                               (final (if notes
                                          (writing-fill-notes (plist-get live 'original) notes cleaned)
                                          cleaned)))
                          (cond
                            ((or (not final) (equal? final ""))
                             (if (pair? (plist-get live 'drafts))
                                 (writing--rw-show-view! buf id 'candidate)
                                 (begin
                                   (writing--rw-drop! buf id)
                                   (writing--rw-cleanup-markers! buf live)
                                   (writing--paint-rewrites! buf)))
                             (message (if notes
                                          "Could not fill every [note]; original kept"
                                          "Writing companion returned empty reply")))
                            (else
                             (let* ((old-drafts (or (plist-get live 'drafts) '()))
                                    (new-drafts (append old-drafts (list final)))
                                    (new-idx (- (length new-drafts) 1))
                                    (upd (plist-put (plist-put (plist-put live 'drafts new-drafts)
                                                               'draft-idx new-idx)
                                                    'cancel #f)))
                               (writing--rw-put! buf upd)
                               (writing--rw-show-view! buf id 'candidate)
                               (writing--sync-point-map! buf)
                               (message "Rewrite ready (RET accept · d diff · r retry · c chat · k reject)")))))))))
                ;; on-error
                (lambda (err)
                  (when (buffer-exists? buf)
                    (let ((live (writing--rw-find buf id)))
                      (when live
                        (if (pair? (plist-get live 'drafts))
                            (writing--rw-show-view! buf id 'candidate)
                            (begin
                              (writing--rw-drop! buf id)
                              (writing--rw-cleanup-markers! buf live)
                              (writing--paint-rewrites! buf)))
                        (message (string-append "Writing companion error: " err))))))
                ;; on-activity
                (lambda (status)
                  (when (buffer-exists? buf)
                    (let ((live (writing--rw-find buf id)))
                      (when (and live (equal? (plist-get live 'view) 'streaming))
                        (writing--rw-put! buf (plist-put live 'status status))
                        (writing--paint-rewrites! buf)))))
                ;; on-reset
                (lambda () #t))))
        (let ((live (writing--rw-find buf id)))
          (when live
            (writing--rw-put! buf
              (plist-put (plist-put live 'chat (or (car res) (plist-get live 'chat)))
                         'cancel (cadr res))))))
      id)))

;;; --- context-local review keymap & commands ---------------------------------

(define-keymap! "writing-rewrite-map")
(define-key "writing-rewrite-map" "RET" "writing-rewrite-accept")
(define-key "writing-rewrite-map" "a"   "writing-rewrite-accept")
(define-key "writing-rewrite-map" "d"   "writing-rewrite-toggle-diff")
(define-key "writing-rewrite-map" "o"   "writing-rewrite-toggle-original")
(define-key "writing-rewrite-map" "n"   "writing-rewrite-next-draft")
(define-key "writing-rewrite-map" "p"   "writing-rewrite-prev-draft")
(define-key "writing-rewrite-map" "r"   "writing-rewrite-iterate")
(define-key "writing-rewrite-map" "e"   "writing-rewrite-edit")
(define-key "writing-rewrite-map" "c"   "writing-rewrite-show-chat")
(define-key "writing-rewrite-map" "k"   "writing-rewrite-reject")
(define-key "writing-rewrite-map" "x"   "writing-rewrite-reject")
(define-key "writing-rewrite-map" "C-g" "writing-rewrite-reject")

(when (boundp 'morg-point-map-provider!)
  (morg-point-map-provider! 'writing-rewrite
    (lambda (buf pos)
      (and (writing-rewrite-at buf pos) "writing-rewrite-map"))))

(define (writing--sync-point-map! &optional named)
  (let ((buf (or named (current-buffer))))
    (when (and (string? buf) (buffer-exists? buf))
      (let ((rws (writing--rewrites buf)))
        (cond
          ((null? rws)
           (when (equal? (buffer-at-point-map buf) "writing-rewrite-map")
             (buffer-at-point-map! buf #f)))
          (else
           (let* ((pt (with-current-buffer buf (lambda () (point))))
                  (hit (writing-rewrite-at buf pt)))
             (cond
               (hit (buffer-at-point-map! buf "writing-rewrite-map"))
               ((equal? (buffer-at-point-map buf) "writing-rewrite-map")
                (buffer-at-point-map! buf #f))))))))))

(add-hook! 'post-command-hook 'writing--sync-point-map!)
(add-hook! 'point-motion-hook 'writing--sync-point-map!)

;; Never save word-diff deletions onto disk: snap any 'diff view to 'candidate.
(define (writing--before-save!)
  (let ((buf (current-buffer)))
    (for-each
      (lambda (rw)
        (when (equal? (plist-get rw 'view) 'diff)
          (writing--rw-show-view! buf (plist-get rw 'id) 'candidate)))
      (writing--rewrites buf))))

(add-hook! 'before-save-hook 'writing--before-save!)

(define (writing--active-rw-at-point)
  (let* ((buf (current-buffer))
         (pt (point))
         (rw (writing-rewrite-at buf pt)))
    (if rw
        (list buf rw)
        (let ((rws (writing--rewrites buf)))
          (if (and (pair? rws) (null? (cdr rws)))
              (list buf (car rws))
              #f)))))

(define-command "writing-rewrite-accept" "Accept the pending inline rewrite at point"
  (lambda ()
    (let ((hit (writing--active-rw-at-point)))
      (if (not hit)
          (message "No pending rewrite here")
          (let* ((buf (car hit))
                 (rw (cadr hit))
                 (id (plist-get rw 'id)))
            (when (equal? (plist-get rw 'view) 'streaming)
              (let ((c (plist-get rw 'cancel))) (when (procedure? c) (c))))
            (when (not (equal? (plist-get rw 'view) 'candidate))
              (writing--rw-show-view! buf id 'candidate))
            (writing--rw-drop! buf id)
            (writing--rw-cleanup-markers! buf rw)
            (writing--paint-rewrites! buf)
            (writing--sync-point-map! buf)
            (message "Rewrite accepted"))))))

(define-command "writing-rewrite-reject" "Reject or cancel the pending inline rewrite at point"
  (lambda ()
    (let ((hit (writing--active-rw-at-point)))
      (if (not hit)
          (message "No pending rewrite here")
          (let* ((buf (car hit))
                 (rw (cadr hit))
                 (id (plist-get rw 'id))
                 (was-streaming (equal? (plist-get rw 'view) 'streaming)))
            (let ((c (plist-get rw 'cancel))) (when (procedure? c) (c)))
            (when (not was-streaming)
              (writing--rw-swap-text! buf rw (plist-get rw 'original)))
            (writing--rw-drop! buf id)
            (writing--rw-cleanup-markers! buf rw)
            (writing--paint-rewrites! buf)
            (writing--sync-point-map! buf)
            (message (if was-streaming "Rewrite cancelled" "Rewrite rejected; original restored")))))))

(define-command "writing-rewrite-toggle-diff" "Toggle word-level diff on the pending rewrite at point"
  (lambda ()
    (let ((hit (writing--active-rw-at-point)))
      (if (not hit)
          (message "No pending rewrite here")
          (let* ((buf (car hit)) (rw (cadr hit)) (id (plist-get rw 'id)))
            (if (equal? (plist-get rw 'view) 'streaming)
                (message "Still writing...")
                (writing--rw-show-view! buf id
                  (if (equal? (plist-get rw 'view) 'diff) 'candidate 'diff))))))))

(define-command "writing-rewrite-toggle-original" "Toggle between candidate and original text for the pending rewrite"
  (lambda ()
    (let ((hit (writing--active-rw-at-point)))
      (if (not hit)
          (message "No pending rewrite here")
          (let* ((buf (car hit)) (rw (cadr hit)) (id (plist-get rw 'id)))
            (if (equal? (plist-get rw 'view) 'streaming)
                (message "Still writing...")
                (writing--rw-show-view! buf id
                  (if (equal? (plist-get rw 'view) 'original) 'candidate 'original))))))))

(define (writing--cycle-draft! delta)
  (let ((hit (writing--active-rw-at-point)))
    (if (not hit)
        (message "No pending rewrite here")
        (let* ((buf (car hit))
               (rw (cadr hit))
               (ds (or (plist-get rw 'drafts) '()))
               (n (length ds)))
          (if (<= n 1)
              (message "Only one draft so far (press r to generate another)")
              (let* ((idx (modulo (+ (or (plist-get rw 'draft-idx) 0) delta) n))
                     (upd (plist-put rw 'draft-idx idx)))
                (writing--rw-put! buf upd)
                (writing--rw-show-view! buf (plist-get rw 'id)
                  (if (equal? (plist-get rw 'view) 'diff) 'diff 'candidate))
                (message (string-append "Draft " (number->string (+ idx 1)) "/" (number->string n)))))))))

(define-command "writing-rewrite-next-draft" "Show the next saved draft for the pending rewrite"
  (lambda () (writing--cycle-draft! 1)))

(define-command "writing-rewrite-prev-draft" "Show the previous saved draft for the pending rewrite"
  (lambda () (writing--cycle-draft! -1)))

(define-command "writing-rewrite-edit" "Release the candidate into the buffer as your own prose to edit"
  (lambda ()
    (let ((hit (writing--active-rw-at-point)))
      (if (not hit)
          (message "No pending rewrite here")
          (let* ((buf (car hit)) (rw (cadr hit)) (id (plist-get rw 'id)))
            (when (not (equal? (plist-get rw 'view) 'candidate))
              (writing--rw-show-view! buf id 'candidate))
            (writing--rw-drop! buf id)
            (writing--rw-cleanup-markers! buf rw)
            (writing--paint-rewrites! buf)
            (writing--sync-point-map! buf)
            (message "Released candidate for editing"))))))

(define-command "writing-rewrite-show-chat" "Open this document's companion chat in the other window"
  (lambda ()
    (let* ((buf (current-buffer))
           (hit (writing--active-rw-at-point))
           (chat (or (and hit (plist-get (cadr hit) 'chat))
                     (and (boundp 'llm-mode--companion-existing)
                          (llm-mode--companion-existing buf)))))
      (if (and chat (buffer-exists? chat))
          (display-buffer-other-window! chat)
          (run-command "llm-companion-show")))))

(define-command "writing-rewrite-iterate" "Ask the companion chat for another draft with optional feedback"
  (lambda ()
    (let ((hit (writing--active-rw-at-point)))
      (if (not hit)
          (message "No pending rewrite here")
          (let* ((buf (car hit))
                 (rw (cadr hit))
                 (id (plist-get rw 'id))
                 (orig (plist-get rw 'original))
                 (chat (plist-get rw 'chat))
                 (model (plist-get rw 'model))
                 (notes (plist-get rw 'notes))
                 (b (writing--rw-bounds buf rw)))
            (read-string "Refine rewrite (empty for another try): "
              (lambda (feedback)
                (let* ((fb (string-trim (or feedback "")))
                       (prompt
                         (if (equal? orig "")
                             (if (equal? fb "")
                                 "Give a fresh, meaningfully different result for that same insertion request.\n\nPut ONLY the exact text to insert inside <insert>...</insert> tags. Anything outside is discarded."
                                 (string-append
                                   "Revise that insertion according to this feedback: " fb "\n\n"
                                   "Put ONLY the exact text to insert inside <insert>...</insert> tags. Anything outside is discarded."))
                             (if (equal? fb "")
                                 (string-append
                                   "Give a fresh, meaningfully different rewrite of that same passage.\n\n"
                                   "Original passage:\n" orig "\n\n"
                                   "Put ONLY the rewritten passage inside <insert>...</insert> tags. Anything outside is discarded.")
                                 (string-append
                                   "Revise that rewrite according to this feedback: " fb "\n\n"
                                   "Original passage:\n" orig "\n\n"
                                   "Put ONLY the rewritten passage inside <insert>...</insert> tags. Anything outside is discarded."))))
                       (display (string-append "[writing · retry] " (if (equal? fb "") "another try" fb))))
                  (writing--rw-start! buf (car b) (cadr b) orig
                    (if (equal? fb "") (plist-get rw 'directive) fb)
                    (and (equal? fb "") notes)
                    model chat prompt display id)))))))))

;;; --- direct streaming sinks (replace, below, side, kill-ring) ---------------

(define (writing-preset-info name)
  (let ((sym (if (string? name) (string->symbol name) name)))
    (assoc sym writing-companion-presets)))

(define (writing--stream-into-marker! buf start end initial-prefix model chat-override prompt display notes passage on-complete)
  (let* ((id (writing--next-rw-id!))
         (mk-start (string->symbol (string-append "writing-ins-" id "-start")))
         (mk-end (string->symbol (string-append "writing-ins-" id "-end")))
         (at end)
         (inserted-prefix? #f))
    (desktop-skip! buf mk-start)
    (desktop-skip! buf mk-end)
    (when (not (equal? initial-prefix ""))
      (buffer-insert! buf at initial-prefix)
      (set! at (+ at (string-byte-length initial-prefix)))
      (set! inserted-prefix? #t))
    (buffer-set-local! buf mk-start at)
    (buffer-set-local! buf mk-end at)
    (buffer-marker-local! buf mk-start 'stay)
    (buffer-marker-local! buf mk-end 'advance)
    (writing--stream! buf prompt display model chat-override
      ;; on-chunk
      (lambda (chunk _acc)
        (when (and (not notes) (buffer-exists? buf))
          (let ((p (buffer-local-value mk-end buf)))
            (when (number? p)
              (buffer-insert! buf p chunk)))))
      ;; on-done
      (lambda (full)
        (when (buffer-exists? buf)
          (let ((s (buffer-local-value mk-start buf))
                (e (buffer-local-value mk-end buf)))
            (cond
              ((and notes (number? s))
               (let ((filled (writing-fill-notes passage notes full)))
                 (when filled
                   (buffer-insert! buf s filled))))
              ((and (number? s) (number? e))
               (let ((cleaned (writing-clean-reply full)))
                 (when (> e s) (buffer-delete-range! buf s (- e s)))
                 (when (not (equal? cleaned ""))
                   (buffer-insert! buf s cleaned)))))
            (buffer-set-local! buf mk-start #f)
            (buffer-set-local! buf mk-end #f)
            (when on-complete (on-complete full)))))
      ;; on-error
      (lambda (err)
        (when (buffer-exists? buf)
          (buffer-set-local! buf mk-start #f)
          (buffer-set-local! buf mk-end #f))
        (message (string-append "Writing companion error: " err)))
      ;; on-activity
      (lambda (status) (message (string-append "Writing companion: " status)))
      ;; on-reset (wipe any pre-tool chatter streamed before a tool call)
      (lambda ()
        (when (and (not notes) (buffer-exists? buf))
          (let ((s (buffer-local-value mk-start buf))
                (e (buffer-local-value mk-end buf)))
            (when (and (number? s) (number? e) (> e s))
              (buffer-delete-range! buf s (- e s)))))))))

(define (writing--stream-to-side! buf heading prompt display model chat-override)
  (let ((side writing-companion-side-buffer))
    (unless (buffer-exists? side)
      (buffer-create side)
      (with-current-buffer side (lambda () (set-mode! "markdown-mode"))))
    (let ((header (string-append (if (> (buffer-size side) 0) "\n\n---\n\n" "")
                                 "## " heading "\n\n")))
      (buffer-append! side header))
    (let ((round-start (buffer-size side)))
      (display-buffer-other-window! side)
      (writing--stream! buf prompt display model chat-override
        (lambda (chunk _acc)
          (when (buffer-exists? side)
            (buffer-append! side chunk)))
        (lambda (_full)
          (when (buffer-exists? side) (buffer-append! side "\n"))
          (message (string-append "Writing companion finished in " side)))
        (lambda (err)
          (when (buffer-exists? side)
            (buffer-append! side (string-append "\n> Error: " err "\n")))
          (message (string-append "Writing companion error: " err)))
        (lambda (status) (message (string-append "Writing companion: " status)))
        (lambda ()
          (when (and (buffer-exists? side) (> (buffer-size side) round-start))
            (buffer-delete-range! side round-start (- (buffer-size side) round-start))))))))

;;; --- the single composable entry point: (write-run! SPEC) -------------------

(effects! '(write external spend))

(define (write-run! spec)
  "Run a composable writing request through BUF's companion chat.
SPEC is a plist:
  'buffer              target buffer (default current-buffer)
  'input               'auto | 'region | 'sentence | 'paragraph | 'section | 'before-point | 'prompt | plist
  'prompt-text         text when 'input is 'prompt
  'preset              symbol in writing-companion-presets
  'directive           instruction string (overrides preset)
  'sink                'rewrite | 'replace | 'below | 'side | 'kill-ring
  'context             extra context bag items (default writing-context-bag)
  'include-surrounding boolean (default writing-companion-include-surrounding, #f)
  'chat                optional companion chat buffer override
  'model               optional model override string"
  (let* ((buf (or (plist-get spec 'buffer) (current-buffer)))
         (preset-sym (plist-get spec 'preset))
         (pinfo (and preset-sym (writing-preset-info preset-sym)))
         (directive (cond
                      ((plist-get spec 'directive))
                      ((equal? preset-sym 'notes) 'notes)
                      (pinfo (caddr pinfo))
                      (else "")))
         (label (cond
                  (pinfo (cadr pinfo))
                  ((and (string? directive) (not (equal? directive ""))) directive)
                  (else "rewrite")))
         (default-sink (if (and pinfo (>= (length pinfo) 4)) (nth 3 pinfo) writing-companion-default-sink))
         (sink (or (plist-get spec 'sink) default-sink))
         (input-kind (or (plist-get spec 'input)
                         (if (equal? preset-sym 'continue) 'before-point 'auto)))
         (extracted (writing-extract-input buf input-kind (plist-get spec 'prompt-text)))
         (model (or (plist-get spec 'model) ""))
         (chat-override (plist-get spec 'chat))
         (extra-ctx (or (plist-get spec 'context) (writing-context-bag)))
         (surr-val (plist-get spec 'include-surrounding))
         (inc-surr (if (boolean? surr-val) surr-val writing-companion-include-surrounding)))
    (cond
      ((not extracted)
       (message "No active region")
       #f)
      ((and (equal? (plist-get extracted 'text) "")
            (not (equal? input-kind 'prompt)))
       (message "Nothing to rewrite at point")
       #f)
      (else
       (let* ((passage (plist-get extracted 'text))
              (start (plist-get extracted 'start))
              (end (plist-get extracted 'end))
              (built (writing-build-prompt buf start end passage directive sink inc-surr extra-ctx))
              (notes (plist-get built 'notes))
              (prompt (plist-get built 'prompt))
              (display (writing--display-summary label passage)))
         (when (with-current-buffer buf (lambda () (mark)))
           (with-current-buffer buf (lambda () (set-mark! #f))))
         (cond
           ((equal? sink 'rewrite)
            (writing--rw-start! buf start end passage
              (if (string? directive) directive "notes")
              notes model chat-override prompt display))
           ((equal? sink 'replace)
            (when (> end start)
              (buffer-delete-range! buf start (- end start)))
            (writing--stream-into-marker! buf start start "" model chat-override prompt display notes passage
              (lambda (_f) (message "Replaced in place"))))
           ((equal? sink 'below)
            (writing--stream-into-marker! buf start end "\n\n" model chat-override prompt display notes passage
              (lambda (_f) (message "Inserted below"))))
           ((equal? sink 'side)
            (writing--stream-to-side! buf
              (string-append label " — " buf)
              prompt display model chat-override))
           ((equal? sink 'kill-ring)
            (writing--stream! buf prompt display model chat-override
              (lambda (_c _a) #t)
              (lambda (full)
                (let* ((cleaned (writing-clean-reply full))
                       (final (if notes (or (writing-fill-notes passage notes cleaned) cleaned) cleaned)))
                  (kill-new final)
                  (message (string-append "Copied to kill ring ("
                                          (number->string (string-length final)) " chars)"))))
              (lambda (err) (message (string-append "Writing companion error: " err))))
            'kill-ring)
           (else
            (message (string-append "Unknown writing sink: " (symbol->string sink)))
            #f)))))))

;;; --- context bag commands ---------------------------------------------------

(effects! '(write))

(define-command "writing-context-add" "Pin active region excerpt or add current buffer reference to the writing context bag"
  (lambda ()
    (let* ((buf (current-buffer))
           (pt (point))
           (mk (mark)))
      (if (and mk (number? mk) (not (= mk pt)))
          (let* ((s (min mk pt))
                 (e (max mk pt))
                 (txt (substring-bytes (buffer-text buf) s e)))
            (writing-context-add-item! (list 'kind 'region 'buffer buf 'text txt))
            (set-mark! #f)
            (message (string-append "Pinned region from " buf " ("
                                    (number->string (length *writing-context-bag*)) " items)")))
          (begin
            (writing-context-add-item! (list 'kind 'buffer 'buffer buf))
            (message (string-append "Added buffer reference " buf " ("
                                    (number->string (length *writing-context-bag*)) " items)")))))))

(define-command "writing-context-add-buffer" "Pick a buffer reference to add to the writing context bag"
  (lambda ()
    (completing-read "Add reference buffer: " (buffer-list)
      (lambda (name)
        (when (and name (not (equal? name "")))
          (writing-context-add-item! (list 'kind 'buffer 'buffer name))
          (transient-refresh!)
          (message (string-append "Added buffer reference " name)))))))

(define-command "writing-context-add-file" "Pick a file reference to add to the writing context bag"
  (lambda ()
    (read-string "Add reference file path: "
      (lambda (path)
        (let ((p (string-trim (or path ""))))
          (when (not (equal? p ""))
            (writing-context-add-item! (list 'kind 'file 'path p))
            (transient-refresh!)
            (message (string-append "Added file reference " p))))))))

(define-command "writing-context-clear" "Clear all items from the writing context bag"
  (lambda ()
    (writing-context-clear!)
    (message "Writing context bag cleared")))

;;; --- Transient writing menu (gptel-style: Input / Context / Action / Sink) --

(define *writing-menu-input* 'auto)
(define *writing-menu-sink* 'rewrite)
(define *writing-menu-model* "")
(define *writing-menu-surrounding* #f)

(define (writing-menu--cycle! sym vals)
  (let* ((cur (cond ((equal? sym 'input) *writing-menu-input*)
                    ((equal? sym 'sink) *writing-menu-sink*)
                    (else (car vals))))
         (tail (member cur vals))
         (next (if (and tail (pair? (cdr tail))) (cadr tail) (car vals))))
    (cond ((equal? sym 'input) (set! *writing-menu-input* next))
          ((equal? sym 'sink) (set! *writing-menu-sink* next)))
    next))

(define writing-menu--input-choices
  '(("auto"         "Active region if set, else paragraph at point")
    ("region"       "Active region only")
    ("sentence"     "Sentence at point")
    ("paragraph"    "Paragraph at point")
    ("section"      "Current Markdown heading section")
    ("before-point" "Text above point in current section")
    ("prompt"       "No buffer excerpt; freeform prompt only")))

(define writing-menu--sink-choices
  '(("rewrite"   "Inline candidate review (RET accept, d diff, k reject)")
    ("replace"   "Stream directly into place")
    ("below"     "Insert below the target passage")
    ("side"      "Stream into *writing* side buffer")
    ("kill-ring" "Copy result to kill ring without editing buffer")))

(define-command "writing-menu-pick-input" "Choose writing input scope in the minibuffer"
  (lambda ()
    (completing-read "Writing input scope: " writing-menu--input-choices
      (lambda (choice)
        (let ((s (string-trim (or choice ""))))
          (when (not (equal? s ""))
            (set! *writing-menu-input* (string->symbol s))
            (transient-refresh!))))
      'require-match #t
      'default (symbol->string *writing-menu-input*))))

(define-command "writing-menu-pick-sink" "Choose writing output destination in the minibuffer"
  (lambda ()
    (completing-read "Writing output destination: " writing-menu--sink-choices
      (lambda (choice)
        (let ((s (string-trim (or choice ""))))
          (when (not (equal? s ""))
            (set! *writing-menu-sink* (string->symbol s))
            (transient-refresh!))))
      'require-match #t
      'default (symbol->string *writing-menu-sink*))))

;; Compatibility aliases for external callers.
(define-command "writing-menu-cycle-input" "Choose writing input scope in the minibuffer"
  (lambda () (run-command "writing-menu-pick-input")))
(define-command "writing-menu-cycle-sink" "Choose writing output destination in the minibuffer"
  (lambda () (run-command "writing-menu-pick-sink")))

(define-command "writing-menu-toggle-surrounding" "Toggle surrounding prose in prompt (off preserves cache)"
  (lambda () (set! *writing-menu-surrounding* (not *writing-menu-surrounding*))))

(define-command "writing-menu-pick-model" "Choose model override for writing menu in the minibuffer"
  (lambda ()
    (let* ((models (if (boundp 'llm-catalogued-models)
                       (or (ignore-errors (lambda () (llm-catalogued-models))) '())
                       '()))
           (rows (cons '("companion" "Use companion chat default model")
                       (map (lambda (m) (if (pair? m) m (list (value->string m) ""))) models))))
      (completing-read "Writing model: " rows
        (lambda (m)
          (let ((trimmed (string-trim (or m ""))))
            (set! *writing-menu-model*
              (if (or (equal? trimmed "") (equal? trimmed "companion")) "" trimmed))
            (transient-refresh!)))
        'preselect 'prompt
        'default (if (equal? *writing-menu-model* "") "companion" *writing-menu-model*)))))

(define (writing-menu--run-preset! preset &optional sink-override)
  (let ((buf (or (transient-scope) (current-buffer))))
    (write-run!
      (list 'buffer buf
            'input *writing-menu-input*
            'preset preset
            'sink (or sink-override *writing-menu-sink*)
            'model *writing-menu-model*
            'include-surrounding *writing-menu-surrounding*))))

(effects! '(write external spend))

(define-command "writing-do-clearer" "Rewrite clearer and more direct"
  (lambda () (writing-menu--run-preset! 'clearer)))
(define-command "writing-do-shorter" "Tighten into fewer words"
  (lambda () (writing-menu--run-preset! 'shorter)))
(define-command "writing-do-grammar" "Fix grammar and spelling only"
  (lambda () (writing-menu--run-preset! 'grammar)))
(define-command "writing-do-plain" "Rewrite in plain language"
  (lambda () (writing-menu--run-preset! 'plain)))
(define-command "writing-do-vivid" "Make prose concrete and vivid"
  (lambda () (writing-menu--run-preset! 'vivid)))
(define-command "writing-do-notes" "Fill bracketed [notes] in place"
  (lambda () (writing-menu--run-preset! 'notes)))
(define-command "writing-do-continue" "Continue drafting below"
  (lambda ()
    (let ((buf (or (transient-scope) (current-buffer))))
      (write-run!
        (list 'buffer buf
              'input 'before-point
              'preset 'continue
              'sink 'below
              'model *writing-menu-model*
              'include-surrounding *writing-menu-surrounding*)))))
(define-command "writing-do-critique" "Critique passage in *writing* side buffer"
  (lambda () (writing-menu--run-preset! 'critique 'side)))
(define-command "writing-insert" "Send an instruction to the companion chat and insert the result at point"
  (lambda ()
    (let ((buf (or (transient-scope) (current-buffer)))
          (md *writing-menu-model*)
          (sr *writing-menu-surrounding*))
      (read-string "Insert at point: "
        (lambda (dir)
          (let ((d (string-trim (or dir ""))))
            (when (not (equal? d ""))
              (write-run!
                (list 'buffer buf
                      'input 'prompt
                      'directive d
                      'sink 'rewrite
                      'model md
                      'include-surrounding sr)))))
        'history 'writing-insert))))

(define-command "writing-do-custom" "Run a custom instruction on the selected input"
  (lambda ()
    (let ((buf (or (transient-scope) (current-buffer)))
          (in *writing-menu-input*)
          (sk *writing-menu-sink*)
          (md *writing-menu-model*)
          (sr *writing-menu-surrounding*))
      (read-string "Writing instruction: "
        (lambda (dir)
          (let ((d (string-trim (or dir ""))))
            (when (not (equal? d ""))
              (write-run!
                (list 'buffer buf
                      'input in
                      'directive d
                      'sink sk
                      'model md
                      'include-surrounding sr)))))
        'history 'writing-rewrite))))

(define-command "writing-rewrite" "Instant rewrite on region or paragraph, or insert at point on a blank line"
  (lambda ()
    (let* ((buf (current-buffer))
           (pt (point))
           (mk (mark))
           (has-reg (and mk (number? mk) (not (= mk pt))))
           (blank-line? (and (not has-reg) (equal? (string-trim (line-text)) "")))
           (existing (writing-rewrite-at buf pt)))
      (cond
        (existing
         (run-command "writing-rewrite-iterate"))
        (blank-line?
         (run-command "writing-insert"))
        (else
          (let ((extracted (writing-extract-input buf 'auto)))
            (cond
              ((or (not extracted) (equal? (plist-get extracted 'text) ""))
               (run-command "writing-insert"))
              ((pair? (writing-find-notes (plist-get extracted 'text)))
               (write-run! (list 'buffer buf 'input extracted 'preset 'notes 'sink 'rewrite)))
              (else
               (let ((choices (map (lambda (p) (cadr p)) writing-companion-presets)))
                 (completing-read "Rewrite instruction (empty = clearer, Down for presets): " choices
                   (lambda (ans)
                     (let* ((trimmed (string-trim (or ans "")))
                            (hit (find (lambda (p) (equal? (cadr p) trimmed)) writing-companion-presets)))
                       (cond
                         ((equal? trimmed "")
                          (write-run! (list 'buffer buf 'input extracted
                                            'preset writing-companion-default-preset 'sink 'rewrite)))
                         (hit
                          (write-run! (list 'buffer buf 'input extracted
                                            'preset (car hit) 'sink 'rewrite)))
                         (else
                          (write-run! (list 'buffer buf 'input extracted
                                            'directive trimmed 'sink 'rewrite)))))))
                   'preselect 'prompt
                   'history 'writing-rewrite)))))))))

(define (writing-menu--subtitle _buf)
  (let ((n (length *writing-context-bag*)))
    (string-append
      "input: " (symbol->string *writing-menu-input*)
      " · out: " (symbol->string *writing-menu-sink*)
      " · ctx: " (if (= n 0) "on-demand"
                       (string-append (number->string n) " ref" (if (= n 1) "" "s")))
      (if (equal? *writing-menu-model* "") "" (string-append " · " *writing-menu-model*)))))

(define (writing-menu--groups _buf)
  (list
    (list "Scope & Redirect"
      (transient-infix "- i" "Input" "writing-menu-pick-input"
        (lambda (_buf) (symbol->string *writing-menu-input*)))
      (transient-infix "- o" "Output" "writing-menu-pick-sink"
        (lambda (_buf) (symbol->string *writing-menu-sink*)))
      (transient-infix "- s" "Surrounding prose" "writing-menu-toggle-surrounding"
        (lambda (_buf) (if *writing-menu-surrounding* "on" "off (cache)")))
      (transient-infix "- m" "Model" "writing-menu-pick-model"
        (lambda (_buf) (if (equal? *writing-menu-model* "") "companion" *writing-menu-model*))))
    (list "Context & Chat"
      (transient-suffix "+ a" "Pin region / add buffer ref" "writing-context-add" 'transient 'stay)
      (transient-suffix "+ b" "Add buffer ref" "writing-context-add-buffer" 'transient 'stay)
      (transient-suffix "+ f" "Add file ref" "writing-context-add-file" 'transient 'stay)
      (transient-suffix "+ x" "Clear context" "writing-context-clear" 'transient 'stay)
      (transient-suffix "C"  "Open companion chat" "writing-rewrite-show-chat"))
    (list "Actions"
      (transient-suffix "e" "Clearer" "writing-do-clearer")
      (transient-suffix "s" "Shorter" "writing-do-shorter")
      (transient-suffix "g" "Grammar & spelling" "writing-do-grammar")
      (transient-suffix "p" "Plain language" "writing-do-plain")
      (transient-suffix "v" "Vivid & concrete" "writing-do-vivid")
      (transient-suffix "n" "Fill [notes]" "writing-do-notes")
      (transient-suffix "i" "Insert at point..." "writing-insert")
      (transient-suffix "c" "Continue below" "writing-do-continue")
      (transient-suffix "k" "Critique -> *writing*" "writing-do-critique")
      (transient-suffix "w" "Custom instruction..." "writing-do-custom"))))

(transient-define-prefix "writing-menu" "Open the composable writing companion menu"
  (lambda (buf) (writing-menu--groups buf))
  'subtitle-fn (lambda (buf) (writing-menu--subtitle buf)))

;; Replace C-c e (llm-rewrite) and add C-c w (writing-menu); C-c c opens the buffer's own chat.
(global-unset-key "C-c w")
(define-key "mode-specific-map" "e" "writing-rewrite")
(define-key "mode-specific-map" "i" "writing-insert")
(define-key "mode-specific-map" "w" "writing-menu")

(public! 'write-run!
  "(write-run! SPEC) — composable writing companion driven by the document's companion chat")
(public! 'writing-extract-input
  "(writing-extract-input BUF KIND [PROMPT-TEXT]) — extract input text and byte bounds from BUF")
(public! 'writing-word-diff
  "(writing-word-diff OLD NEW) — pure word-level diff returning ((eq|del|add TEXT) ...)")
(public! 'writing-render-word-diff
  "(writing-render-word-diff OLD NEW) — render word diff as (TEXT ((REL-START REL-END FACE) ...))")
(public! 'writing-find-notes
  "(writing-find-notes TEXT) — find inline [note] and <note> instructions as ((START END BODY) ...)")
(public! 'writing-fill-notes
  "(writing-fill-notes PASSAGE NOTES REPLY) — apply numbered N: TEXT replacements onto NOTES")
(public! 'writing-clean-reply
  "(writing-clean-reply REPLY) — strip wrapping code fences and edge blank lines")
(public! 'writing-rewrite-at
  "(writing-rewrite-at BUF POS) — return the pending rewrite record containing POS in BUF, or #f")
(public! 'writing-context-bag
  "(writing-context-bag) — current list of pinned writing context references")
(public! 'writing-context-add-item!
  "(writing-context-add-item! ITEM) — add a context item plist to the writing context bag")
(public! 'writing-context-clear!
  "(writing-context-clear!) — remove all items from the writing context bag")

(package! writing-companion-parent-package writing-companion-parent-namespace)
(domain! writing-companion-parent-domain)
(effects! writing-companion-parent-effects)
(provide 'writing-companion)
