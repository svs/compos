;;; code-health.scm --- where the code is tangled, drawn as a map.
;;;
;;; M-x code-health draws every Elixir and Scheme file of the compos
;;; checkout as a patch on a treemap: size is lines, red is structural
;;; trouble. What counts is the shape of the dependencies, not lint:
;;;
;;;   - cycles: files that depend on each other round a loop. Their
;;;     edges are drawn across the map as red paths.
;;;   - reach-ins: a Scheme file using another file's private -- name.
;;;     Drawn as amber paths. The owner of the name leaks it.
;;;   - unpublished: names other files use that their file never
;;;     declares with public!: an interface nobody wrote down.
;;;   - compile-time dependencies between Elixir files, from mix xref.
;;;   - hubs: files many depend on that themselves depend on many.
;;;
;;; The Elixir graph comes from mix xref, run against a scratch build
;;; directory so the live build is never touched. The Scheme graph is
;;; built here: every top-level name a file defines, matched against
;;; the words of every other file.
;;;
;;; A click on a patch opens the file's page: its cycle, what it
;;; depends on, what depends on it, and every issue. A click on a file
;;; there opens that file's page; on an issue, the file at its line.

;;;; Settings

(domain! 'code)
(effects! '(write))

(defgroup 'code-health "The map of where the code is tangled.")

(defcustom 'code-health-root "/Users/svs/src/compos"
  "The checkout code-health measures."
  'group 'code-health 'type 'string)

(defcustom 'code-health-fan-out 25
  "A file depending on more files than this is an issue."
  'group 'code-health 'type 'integer)

(define *code-health-buffer* "*code-health*")
(define *code-health-id* "code-health")
(define *code-health* (if (boundp '*code-health*) *code-health* '(files () edges () state "empty")))

;;;; Small things

(effects! '(pure))

(define code-health--nl (list->string (list (integer->char 10))))
(define code-health--q (list->string (list (integer->char 34))))

(define (code-health--n v) (number->string (/ (round (* v 10)) 10.0)))

(define (code-health--base rel) (car (reverse (string-split rel "/"))))

(define (code-health--area rel)
  (let ((s (string-split rel "/")))
    (if (> (length s) 2) (string-append (car s) "/" (cadr s)) (car s))))

(define (code-health--lang rel) (if (string-suffix? ".ex" rel) 'elixir 'scheme))

(define (code-health--test? rel)
  (or (string-contains? rel "/test/") (string-contains? rel "/tests/") (string-contains? rel "-test")
      (string-contains? rel "_test") (string-suffix? "/test.scm" rel)))

(define (code-health--private? name) (string-contains? name "--"))

(define (code-health--uniq sorted)
  "SORTED without its repeats"
  (let loop ((l sorted) (prev #f) (acc '()))
    (if (null? l) (reverse acc)
        (loop (cdr l) (car l) (if (equal? (car l) prev) acc (cons (car l) acc))))))

(define (code-health--clip-list names n)
  (string-join (if (> (length names) n) (append (list-head names n) (list "…")) names) ", "))

;;;; Reading one Scheme file

(define (code-health--def-name e)
  "the name outline entry E defines, or #f"
  (let ((nm (caddr e)) (tx (cadddr e)))
    (and (or (string-prefix? "(define " tx)
             (and (not (string-prefix? "(" tx)) (not (string-prefix? ";" tx))))
         (not (member nm '("domain!" "effects!" "public!" "provide" "defgroup")))
         (> (string-length nm) 2)
         nm)))

(define (code-health--public-name e)
  (and (equal? (caddr e) "public!")
       (let ((m (re-match "public! '([^ )]+)" (cadddr e)))) (and m (cadr m)))))

(define (code-health--tokens text)
  "the distinct words of TEXT that could name a definition, sorted"
  (let* ((t (string-replace text "(" " "))
         (t (string-replace t ")" " "))
         (t (string-replace t "'" " "))
         (t (string-replace t "`" " "))
         (t (string-replace t code-health--q " "))
         (t (string-replace t code-health--nl " ")))
    (code-health--uniq (sort (filter (lambda (s) (> (string-length s) 2)) (string-split t " "))))))

(define (code-health--first-line text name)
  "the first line of TEXT that holds NAME, or 1"
  (let loop ((l (string-split text code-health--nl)) (n 1))
    (cond ((null? l) 1)
          ((string-contains? (car l) name) n)
          (else (loop (cdr l) (+ n 1))))))

;;;; The Scheme graph

(define (code-health--scheme-defs reads)
  "((NAME REL PUBLIC?) ...) sorted, keeping only names one file alone defines"
  (let* ((all (sort (apply append
                      (map (lambda (r) (map (lambda (n) (list n (plist-get r 'rel) (if (member n (plist-get r 'publics)) #t #f)))
                                            (plist-get r 'defs)))
                           reads)))))
    (let loop ((l all) (acc '()))
      (cond ((null? l) (reverse acc))
            ((and (pair? (cdr l)) (equal? (car (car l)) (car (cadr l))))
             (let skip ((r l)) (if (and (pair? r) (equal? (car (car r)) (car (car l)))) (skip (cdr r)) (loop r acc))))
            (else (loop (cdr l) (cons (car l) acc)))))))

(define (code-health--scheme-uses reads defs)
  "every use of another file's name: ((FROM TO NAME PUBLIC?) ...)"
  (let ((pairs (sort (apply append (map (lambda (r) (map (lambda (t) (list t (plist-get r 'rel))) (plist-get r 'tokens))) reads)))))
    (let loop ((ps pairs) (ds defs) (acc '()))
      (cond ((or (null? ps) (null? ds)) acc)
            ((string<? (car (car ps)) (car (car ds))) (loop (cdr ps) ds acc))
            ((string<? (car (car ds)) (car (car ps))) (loop ps (cdr ds) acc))
            (else (let ((p (car ps)) (d (car ds)))
                    (loop (cdr ps) ds (if (equal? (cadr p) (cadr d)) acc
                                          (cons (list (cadr p) (cadr d) (car d) (caddr d)) acc)))))))))

(define (code-health--group-uses uses)
  "USES as edges ((FROM TO dep NAMES) ...)"
  (let loop ((l (sort uses)) (acc '()))
    (if (null? l) acc
        (let ((from (car (car l))) (to (cadr (car l))))
          (let take ((r l) (names '()))
            (if (and (pair? r) (equal? (car (car r)) from) (equal? (cadr (car r)) to))
                (take (cdr r) (cons (caddr (car r)) names))
                (loop r (cons (list from to "dep" (reverse names)) acc))))))))

;;;; The Elixir graph, from mix xref

(define (code-health--parse-dot text app)
  "the edges of a mix xref dot graph of APP, as ((FROM TO KIND ()) ...)"
  (let ((prefix (string-append "apps/" app "/")))
    (apply append
      (map (lambda (line)
             (let ((parts (string-split line code-health--q)))
               (if (and (>= (length parts) 4) (string-contains? (list-ref parts 2) "->"))
                   (list (list (string-append prefix (list-ref parts 1)) (string-append prefix (list-ref parts 3))
                               (cond ((and (> (length parts) 5) (string-contains? (list-ref parts 5) "compile")) "compile")
                                     ((and (> (length parts) 5) (string-contains? (list-ref parts 5) "export")) "export")
                                     (else "runtime"))
                               '()))
                   '())))
           (string-split text code-health--nl)))))

;;;; Cycles: Kosaraju's two passes

(define (code-health--adjacency pairs)
  "PAIRS, ((A B) ...), as ((A B ...) ...): every A with the Bs it points to"
  (let loop ((l (sort pairs)) (acc '()))
    (if (null? l) acc
        (let ((a (car (car l))))
          (let take ((r l) (bs '()))
            (if (and (pair? r) (equal? (car (car r)) a))
                (take (cdr r) (cons (cadr (car r)) bs))
                (loop r (cons (cons a bs) acc))))))))

(define (code-health-sccs nodes edges)
  "(code-health-sccs NODES EDGES) -- the strongly connected parts of the graph, each a list of nodes"
  (let* ((inside (filter (lambda (e) (and (member (car e) nodes) (member (cadr e) nodes))) edges))
         (succ (code-health--adjacency (map (lambda (e) (list (car e) (cadr e))) inside)))
         (pred (code-health--adjacency (map (lambda (e) (list (cadr e) (car e))) inside)))
         (next (lambda (adj n) (let ((x (assoc n adj))) (if x (cdr x) '())))))
    (let ((seen '()) (order '()) (comps '()) (comp '()))
      (define (dfs1 n)
        (set! seen (cons n seen))
        (for-each (lambda (m) (unless (member m seen) (dfs1 m))) (next succ n))
        (set! order (cons n order)))
      (define (dfs2 n)
        (set! seen (cons n seen))
        (set! comp (cons n comp))
        (for-each (lambda (m) (unless (member m seen) (dfs2 m))) (next pred n)))
      (for-each (lambda (n) (unless (member n seen) (dfs1 n))) nodes)
      (set! seen '())
      (for-each (lambda (n) (unless (member n seen) (set! comp '()) (dfs2 n) (set! comps (cons comp comps)))) order)
      comps)))

;;;; Issues

(define (code-health--layer-order nodes pairs)
  "NODES in the order that breaks the fewest of PAIRS ((A B) ...): Eades' greedy feedback order, sources first, sinks last"
  (let loop ((left nodes) (es pairs) (s1 '()) (s2 '()))
    (if (null? left) (append (reverse s1) s2)
        (let* ((outs (code-health--adjacency es))
               (ins (code-health--adjacency (map (lambda (e) (list (cadr e) (car e))) es)))
               (deg (lambda (adj n) (let ((x (assoc n adj))) (if x (length (cdr x)) 0))))
               (sinks (filter (lambda (n) (= 0 (deg outs n))) left))
               (sources (filter (lambda (n) (= 0 (deg ins n))) left))
               (drop (lambda (gone) (list (filter (lambda (n) (not (member n gone))) left)
                                          (filter (lambda (e) (not (or (member (car e) gone) (member (cadr e) gone)))) es)))))
          (cond ((pair? sinks) (let ((r (drop sinks))) (loop (car r) (cadr r) s1 (append sinks s2))))
                ((pair? sources) (let ((r (drop sources))) (loop (car r) (cadr r) (append (reverse sources) s1) s2)))
                (else
                  (let* ((best (let pick ((l (cdr left)) (b (car left)) (bd (- (deg outs (car left)) (deg ins (car left)))))
                                 (if (null? l) b
                                     (let ((d (- (deg outs (car l)) (deg ins (car l)))))
                                       (if (> d bd) (pick (cdr l) (car l) d) (pick (cdr l) b bd))))))
                         (r (drop (list best))))
                    (loop (car r) (cadr r) (cons best s1) s2))))))))

(define (code-health-back-edges sccs edges)
  "(code-health-back-edges SCCS EDGES) -- the edges that close the loops: inside each cycle, the ones pointing against its layer order"
  (apply append
    (map (lambda (c)
           (let* ((inside (filter (lambda (e) (and (member (car e) c) (member (cadr e) c))) edges))
                  (order (code-health--layer-order c (code-health--uniq (sort (map (lambda (e) (list (car e) (cadr e))) inside)))))
                  (pos (let loop ((l order) (i 0) (acc '())) (if (null? l) acc (loop (cdr l) (+ i 1) (cons (cons (car l) i) acc))))))
             (filter (lambda (e) (> (cdr (assoc (car e) pos)) (cdr (assoc (cadr e) pos)))) inside)))
         sccs)))

(define (code-health--issue line kind weight text . more) (append (list line kind weight text) more))

(define (code-health--issues rel text edges scc-of reads back)
  "the structural issues of file REL"
  (let* ((out (filter (lambda (e) (equal? (car e) rel)) edges))
         (in (filter (lambda (e) (equal? (cadr e) rel)) edges))
         (scc (let ((s (assoc rel scc-of))) (if s (cdr s) (list rel))))
         (n-scc (length scc))
         (r (find (lambda (x) (equal? (plist-get x 'rel) rel)) reads))
         (publics (if r (plist-get r 'publics) '()))
         (issues '()))
    (define (add! i) (set! issues (cons i issues)))
    (when (> n-scc 1)
      (add! (code-health--issue 1 "cycle" 0.5
              (string-append "in a cycle of " (number->string n-scc) " files"))))
    (for-each (lambda (e)
                (when (equal? (caddr e) "compile")
                  (add! (code-health--issue 1 "compile" 1.5 (string-append "compile-time dependency on " (code-health--base (cadr e))) (cadr e))))
                (when (member e back)
                  (add! (code-health--issue (if (pair? (cadddr e)) (code-health--first-line text (car (cadddr e))) 1) "against" 2
                          (string-append "depends on " (code-health--base (cadr e)) " against the layering: this edge closes loops"
                                         (if (pair? (cadddr e)) (string-append " (" (code-health--clip-list (cadddr e) 3) ")") ""))
                          (cadr e))))
                (for-each (lambda (nm)
                            (when (code-health--private? nm)
                              (add! (code-health--issue (code-health--first-line text nm) "reach-in" 1.5
                                      (string-append "uses " nm ", private to " (code-health--base (cadr e))) (cadr e)))))
                          (cadddr e)))
              out)
    (let ((leaked (code-health--uniq (sort (apply append (map (lambda (e) (filter code-health--private? (cadddr e))) in)))))
          (unpublished (code-health--uniq (sort (apply append (map (lambda (e) (filter (lambda (nm) (and (not (code-health--private? nm)) (not (member nm publics)))) (cadddr e))) in))))))
      (for-each (lambda (nm)
                  (add! (code-health--issue (code-health--first-line text nm) "leaked" 1
                          (string-append nm " is private but "
                                         (code-health--clip-list (map (lambda (e) (code-health--base (car e)))
                                                                      (filter (lambda (e) (member nm (cadddr e))) in)) 3)
                                         " use it"))))
                leaked)
      (when (pair? unpublished)
        (add! (code-health--issue 1 "unpublished" (min 4 (* 0.15 (length unpublished)))
                (string-append (number->string (length unpublished)) " names other files use, never declared public!: "
                               (code-health--clip-list unpublished 6))))))
    (let ((fan-out (length out)) (fan-in (length in)))
      (when (> fan-out code-health-fan-out)
        (add! (code-health--issue 1 "fan-out" (* 0.2 (- fan-out code-health-fan-out))
                (string-append "depends on " (number->string fan-out) " files"))))
      (when (and (> fan-in 15) (> fan-out 15))
        (add! (code-health--issue 1 "hub" 3
                (string-append (number->string fan-in) " files depend on it, and it depends on " (number->string fan-out))))))
    (reverse issues)))

(define (code-health--score issues) (exact->inexact (apply + (map caddr issues))))

(define (code-health--heat score)
  "0 below a score of 3, 1 at a score of 20 and over"
  (max 0 (min 1 (/ (- score 3) 17.0))))

;;;; Scanning the checkout

(effects! '(read))

(define (code-health--files root)
  (filter (lambda (f) (and (or (string-suffix? ".ex" f) (string-suffix? ".scm" f))
                           (not (string-prefix? "docs/" f))
                           (not (code-health--test? f))))
          (project-files root)))

(define (code-health--apps rels)
  (code-health--uniq (sort (map (lambda (r) (cadr (string-split r "/"))) (filter (lambda (r) (string-prefix? "apps/" r)) rels)))))

(define (code-health--read root rel)
  (let* ((path (string-append root "/" rel))
         (text (or (read-file path) ""))
         (base (list 'rel rel 'path path 'lang (code-health--lang rel) 'area (code-health--area rel)
                     'lines (length (string-split text code-health--nl)) 'text text)))
    (if (eq? (code-health--lang rel) 'elixir) base
        (let ((o (or (file-outline path) '())))
          (append base (list 'defs (filter (lambda (x) x) (map code-health--def-name o))
                             'publics (filter (lambda (x) x) (map code-health--public-name o))
                             'tokens (code-health--tokens text)))))))

(define (code-health-scan root)
  "(code-health-scan ROOT) -- the files of ROOT and their dependency graph, as (files FILES edges EDGES sccs SCCS)"
  (let* ((rels (code-health--files root))
         (reads (map (lambda (rel) (code-health--read root rel)) rels))
         (sreads (filter (lambda (r) (eq? (plist-get r 'lang) 'scheme)) reads))
         (sedges (code-health--group-uses (code-health--scheme-uses sreads (code-health--scheme-defs sreads))))
         (xedges (apply append (map (lambda (a) (code-health--parse-dot (or (read-file (string-append "/tmp/code-health-" a ".dot")) "") a))
                                    (code-health--apps rels))))
         (xedges (filter (lambda (e) (and (member (car e) rels) (member (cadr e) rels) (not (equal? (car e) (cadr e))))) xedges))
         (edges (append sedges xedges))
         (sccs (code-health-sccs rels edges))
         (scc-of (apply append (map (lambda (c) (if (> (length c) 1) (map (lambda (n) (cons n c)) c) '())) sccs)))
         (back (code-health-back-edges (filter (lambda (c) (> (length c) 1)) sccs) edges)))
    (list 'edges edges 'back back
          'sccs (filter (lambda (c) (> (length c) 1)) sccs)
          'files (map (lambda (r)
                        (let ((rel (plist-get r 'rel)))
                          (list 'rel rel 'path (plist-get r 'path) 'lang (plist-get r 'lang) 'area (plist-get r 'area)
                                'lines (plist-get r 'lines)
                                'scc (let ((s (assoc rel scc-of))) (if s (length (cdr s)) 1))
                                'issues (code-health--issues rel (plist-get r 'text) edges scc-of sreads back))))
                      reads))))

(define (code-health-files) (plist-get *code-health* 'files))
(define (code-health-edges) (plist-get *code-health* 'edges))

(define (code-health-file rel)
  (find (lambda (f) (equal? (plist-get f 'rel) rel)) (code-health-files)))

(define (code-health--file-score f) (code-health--score (plist-get f 'issues)))

;;;; Grouping

(effects! '(pure))

(define (code-health--areas files)
  "FILES grouped by area, as ((AREA FILE ...) ...)"
  (let loop ((l files) (acc '()))
    (if (null? l) (reverse acc)
        (let* ((a (plist-get (car l) 'area)) (h (assoc a acc)))
          (loop (cdr l) (if h (cons (cons a (cons (car l) (cdr h))) (alist-delete acc a))
                            (cons (list a (car l)) acc)))))))

;;;; What the app reads

(effects! '(read))

(define (code-health--index rels)
  (let loop ((l rels) (i 0) (acc '()))
    (if (null? l) (reverse acc) (loop (cdr l) (+ i 1) (cons (cons (car l) i) acc)))))

(define (code-health--payload)
  "the scan as the page reads it: (state files edges cycles), edges and cycles naming files by index"
  (let* ((files (code-health-files))
         (idx (code-health--index (map (lambda (f) (plist-get f 'rel)) files)))
         (ix (lambda (r) (let ((x (assoc r idx))) (if x (cdr x) -1))))
         (sccs (or (plist-get *code-health* 'sccs) '()))
         (back (or (plist-get *code-health* 'back) '()))
         (cyc-of (apply append (let loop ((l sccs) (i 0) (acc '()))
                                 (if (null? l) (reverse acc) (loop (cdr l) (+ i 1) (cons (map (lambda (r) (cons r i)) (car l)) acc)))))))
    (list 'state (or (plist-get *code-health* 'state) "")
          'files (map (lambda (f)
                        (let ((c (assoc (plist-get f 'rel) cyc-of)))
                          (list 'rel (plist-get f 'rel) 'area (plist-get f 'area) 'lang (symbol->string (plist-get f 'lang))
                                'lines (plist-get f 'lines) 'score (code-health--file-score f) 'scc (plist-get f 'scc)
                                'cycle (if c (cdr c) -1)
                                'issues (map (lambda (i) (list (car i) (cadr i) (caddr i) (cadddr i) (if (> (length i) 4) (list-ref i 4) "")))
                                             (plist-get f 'issues)))))
                      files)
          'edges (filter (lambda (e) (and (>= (car e) 0) (>= (cadr e) 0)))
                         (map (lambda (e) (list (ix (car e)) (ix (cadr e)) (caddr e)
                                                (let ((n (cadddr e))) (if (> (length n) 6) (list-head n 6) n))
                                                (if (member e back) #t #f)))
                              (code-health-edges)))
          'cycles (map (lambda (c) (list 'size (length c) 'members (map ix c))) sccs))))

(define (code-health--json)
  (or (plist-get *code-health* 'json)
      (let ((j (json-encode (code-health--payload))))
        (set! *code-health* (plist-put *code-health* 'json j))
        j)))

(define (code-health--dir) (string-append code-health-root "/scheme/stdlib/code-health"))

(define code-health--html
  (string-append
    "<!doctype html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
    "<link rel='stylesheet' href='https://fonts.googleapis.com/css2?family=Spectral:wght@400;600&family=IBM+Plex+Sans:wght@400;500;600;700&family=IBM+Plex+Mono:wght@400;500&display=swap'>"
    "<link rel='stylesheet' href='_compos/editor.css'><link rel='stylesheet' href='code-health.css'></head>"
    "<body><script src='code-health.js'></script></body></html>"))

;;;; The index: directories, and in each the files, worst first

(define (code-health--by-score files)
  (map caddr (sort (let loop ((l files) (i 0) (acc '()))
                     (if (null? l) acc (loop (cdr l) (+ i 1) (cons (list (- (code-health--file-score (car l))) i (car l)) acc)))))))

(define (code-health-imenu buf)
  "(code-health-imenu BUF) -- imenu rows: every directory, worst first, folding its files, worst first; a pick shows it on the map"
  (let* ((areas (map (lambda (a) (list (car a) (code-health--by-score (cdr a))
                                       (/ (apply + (map code-health--file-score (cdr a))) (max 1 (length (cdr a))))))
                     (code-health--areas (code-health-files))))
         (areas (map caddr (sort (let loop ((l areas) (i 0) (acc '()))
                                   (if (null? l) acc (loop (cdr l) (+ i 1) (cons (list (- (caddr (car l))) i (car l)) acc))))))))
    (apply append
      (map (lambda (a)
             (cons (list 1 "directory" (car a)
                         (string-append (number->string (length (cadr a))) " files · mean score " (code-health--n (caddr a)))
                         (lambda () (code-health--post! (list 'type "area" 'area (car a)))))
                   (map (lambda (f)
                          (list 1 "directory" (string-append "   " (code-health--base (plist-get f 'rel)))
                                (string-append "score " (code-health--n (code-health--file-score f)) " · " (plist-get f 'rel))
                                (lambda () (code-health--post! (list 'type "select" 'rel (plist-get f 'rel))))))
                        (cadr a))))
           areas))))

;;;; Talking to the page

(effects! '(write))

(define (code-health--post! data)
  (when (buffer-known? *code-health-buffer*) (app-post! *code-health-buffer* data)))

(define (code-health--draw!)
  "the scan changed: the page reads it again"
  (set! *code-health* (plist-put *code-health* 'json #f))
  (code-health--post! (list 'type "data")))

(define (code-health--claim! buf role)
  (let ((g (and (boundp 'group-here) (group-here))))
    (when (and g (not (equal? (buffer-group buf) g))) (buffer-move-to-group! buf g))
    (app-claim! buf *code-health-id* role)))

(define (code-health--fill! buf)
  (unless (equal? (buffer-text buf) code-health--html)
    (buffer-set-read-only! buf #f)
    (buffer-delete-range! buf 0 (buffer-size buf))
    (buffer-append! buf code-health--html)
    (buffer-mark-saved! buf)
    (buffer-set-read-only! buf #t))
  (buffer-set-local! buf 'app-directory (list (code-health--dir)))
  (buffer-set-local! buf 'app-allow-render #t)
  (buffer-set-local! buf 'imenu-index-function 'code-health-imenu)
  (buffer-set-local! buf 'render-mode "app"))

(define (code-health-visit! rel line)
  "(code-health-visit! REL LINE) -- open file REL at LINE in the other window"
  (let ((f (code-health-file rel))
        (g (or (and (boundp 'group-here) (group-here)) (buffer-group *code-health-buffer*))))
    (when f
      (let ((buf (visit (plist-get f 'path) g)))
        (buffer-goto-line! buf line)
        (with-frame-windows (lambda () (window-set-buffer! (get-other-window) buf)))))))

(define (code-health--answer method body)
  (if (equal? method "GET")
      (list 200 (code-health--json))
      (let* ((b (or (json-parse body) '())) (op (plist-get b 'op)))
        (cond ((equal? op "visit")
               (code-health-visit! (plist-get b 'rel) (or (plist-get b 'line) 1))
               (list 200 (json-encode '(ok #t))))
              ((equal? op "select")
               (buffer-set-local! *code-health-buffer* 'code-health-selected (plist-get b 'rel))
               (buffer-set-local! *code-health-buffer* 'code-health-cycle (plist-get b 'cycle))
               (list 200 (json-encode '(ok #t))))
              ((equal? op "rescan")
               (code-health-refresh!)
               (list 200 (json-encode '(ok #t))))
              (else (list 400 (json-encode (list 'error "unknown op"))))))))

(add-hook! (list 'app-request 'code-health)
  (lambda (buf method body)
    (and (equal? buf *code-health-buffer*) (code-health--answer method body))))

;;;; M-o: hand a tangle to an agent

(effects! '(read))

(define (code-health--lines . parts) (string-join parts code-health--nl))

(define (code-health--edge-text e)
  (string-append (code-health--base (cadr e)) (if (pair? (cadddr e)) (string-append " (" (code-health--clip-list (cadddr e) 4) ")") "")))

(define (code-health--file-brief f)
  (let* ((rel (plist-get f 'rel))
         (back (filter (lambda (e) (equal? (car e) rel)) (or (plist-get *code-health* 'back) '())))
         (issues (list-head (code-health--worst-first (plist-get f 'issues)) (min 14 (length (plist-get f 'issues))))))
    (code-health--lines
      (string-append "Untangle " rel ".")
      ""
      (string-append "code-health scores it " (code-health--n (code-health--file-score f)) " (0 is clean). "
                     (if (> (plist-get f 'scc) 1) (string-append "It is in a dependency cycle of " (number->string (plist-get f 'scc)) " files. ") "")
                     "Its issues, worst first:")
      (string-join (map (lambda (i) (string-append "- line " (number->string (car i)) ", " (code-health--kind-label (cadr i)) ": " (cadddr i))) issues) code-health--nl)
      (if (pair? back)
          (string-append code-health--nl "These dependencies close loops (they point against the layering):" code-health--nl
                         (string-join (map (lambda (e) (string-append "- " (code-health--edge-text e))) back) code-health--nl))
          "")
      ""
      "Goal: remove the loop-closing dependencies and the reach-ins into other files' private names, without changing behaviour. Prefer moving a function down to the layer that owns it, or declaring a real interface with public! and calling that. Propose the plan first, then make the change."
      (string-append "The data: (code-health-file " code-health--q rel code-health--q ") is the file's record and (code-health-edges) every edge. When done, run (code-health-refresh!) and report the new score."))))

(define (code-health--cycle-brief i)
  (let* ((c (list-ref (plist-get *code-health* 'sccs) i))
         (back (filter (lambda (e) (member (car e) c)) (or (plist-get *code-health* 'back) '()))))
    (code-health--lines
      (string-append "Break a dependency cycle of " (number->string (length c)) " files.")
      ""
      (string-append "Its files: " (code-health--clip-list (sort c) 40))
      ""
      (string-append "code-health finds " (number->string (length back)) " edges that close its loops, against the layering:")
      (string-join (map (lambda (e) (string-append "- " (car e) " -> " (code-health--edge-text e))) (list-head back (min 40 (length back)))) code-health--nl)
      ""
      "Goal: cut the cycle by removing or inverting those edges, the cheapest first, without changing behaviour. Propose the plan first, then make the changes one edge at a time. When done, run (code-health-refresh!) and report the new cycle size.")))

(define (code-health--assign-key buf)
  (let ((rel (buffer-local-value 'code-health-selected buf))
        (cyc (buffer-local-value 'code-health-cycle buf)))
    (cond ((string? rel) (string-append "file:" rel))
          ((and (number? cyc) (>= cyc 0)) (string-append "cycle:" (number->string cyc)))
          (else #f))))

(define *code-health-chats* (if (boundp '*code-health-chats*) *code-health-chats* '()))

(define (code-health--held key)
  (let ((c (assoc key *code-health-chats*))) (and c (buffer-known? (cdr c)) (cdr c))))

(effects! '(write display))

(define (code-health-assign!)
  "(code-health-assign!) -- the chat for what the map has selected: the file's or the cycle's own, made with a brief when new; the map's own chat when nothing is selected"
  (let* ((buf *code-health-buffer*) (key (code-health--assign-key buf)))
    (if (not key)
        (run-command "llm-companion-open")
        (let* ((rel (buffer-local-value 'code-health-selected buf))
               (f (and (string? rel) (code-health-file rel)))
               (cyc (buffer-local-value 'code-health-cycle buf))
               (brief (if f (code-health--file-brief f) (code-health--cycle-brief cyc)))
               (got (assign-chat! #f (buffer-group buf) brief (code-health--held key)))
               (chat (car got)))
          (when (cadr got)
            (chat-title chat (if f (string-append "Untangle " (code-health--base rel))
                                 (string-append "Break the " (number->string (length (list-ref (plist-get *code-health* 'sccs) cyc))) "-file cycle")))
            (let ((named (or (find (lambda (b) (equal? (chat-stable-id! b) (chat-stable-id! chat))) (group-buffers (buffer-group buf))) chat)))
              (set! *code-health-chats* (cons (cons key named) (alist-delete *code-health-chats* key)))
              (set! chat named)))
          (pop-to-buffer chat)
          chat))))

(define-command "code-health-assign" "Hand the selected file or cycle to its own agent chat, with a brief to untangle it"
  (lambda () (code-health-assign!)))

;;;; Scanning in the background

(define (code-health--xref-command apps)
  (string-append "B=/tmp/code-health-build; [ -d $B ] || cp -R _build/dev $B; export MIX_BUILD_PATH=$B; "
                 (apply string-append
                   (map (lambda (a) (string-append "(cd apps/" a " && mix xref graph --format dot --output /tmp/code-health-" a ".dot >/dev/null 2>&1); "))
                        apps))
                 "echo done"))

(define (code-health--state! s)
  (set! *code-health* (plist-put (plist-put *code-health* 'state s) 'json #f))
  (code-health--post! (list 'type "state" 'state s)))

(define (code-health--scan! root t0)
  (code-health--state! "reading the code…")
  (task-run! (lambda () (code-health-scan root))
             (lambda (ok? r)
               (if (not ok?)
                   (begin (code-health--state! "failed")
                          (message (string-append "code-health: " (if (string? r) r "the scan failed"))))
                   (set! *code-health* (list 'files (plist-get r 'files) 'edges (plist-get r 'edges) 'sccs (plist-get r 'sccs)
                                             'back (plist-get r 'back) 'state "ready" 'scan-ms (- (monotonic-ms) t0))))
               (code-health--draw!)
               (event-publish! "code-health" 'scanned (if ok? (length (plist-get r 'files)) 0)))
             600000))

(define (code-health-refresh!)
  "(code-health-refresh!) -- run mix xref, read the Scheme graph, and send the page the new map when both land"
  (let ((root code-health-root) (t0 (monotonic-ms)))
    (code-health--state! "running mix xref…")
    (shell-command->string (code-health--xref-command (code-health--apps (code-health--files root))) root
      (lambda (out) (code-health--scan! root t0)))))

;;;; The mode and the command

(effects! '(write display))

(define-mode "code-health-mode" (lambda () (code-health--fill! (current-buffer))))
(mode-keys! "code-health-mode" '(("M-o" "code-health-assign") ("g" "code-health-refresh")))
(mode-put! "code-health-mode" 'agent-chat
  (lambda (buf) (let ((key (code-health--assign-key buf))) (and key (code-health--held key)))))
(mode-doc! "code-health-mode"
  "Code tangles: every file a patch, green when clean, red when tangled. Scroll zooms, drag pans, double-click dives into a directory, a click on a file lights its paths and lists them in the panel. imenu lists the directories, worst first, and in each the files. M-o hands the selected file or cycle to its own agent chat with a brief to untangle it. Rescan reads the graph again; C-g gives the keyboard back.")

(define-command "code-health-refresh" "Read the dependency graph again and redraw the map"
  (lambda () (code-health-refresh!)))

;;;###autoload
(define-command "code-health" "Show where the Elixir and Scheme code is tangled, as a map"
  (lambda ()
    (let ((buf *code-health-buffer*))
      (unless (buffer-known? buf) (buffer-create buf))
      (unless (equal? (buffer-local-value 'mode-name buf) "code-health-mode")
        (with-current-buffer buf (lambda () (set-mode! "code-health-mode"))))
      (code-health--claim! buf 'list)
      (code-health--fill! buf)
      (app-reload! buf)
      (app-open! buf)
      (when (null? (code-health-files)) (code-health-refresh!))
      buf)))

(effects! '(read))
(public! 'code-health-scan "(code-health-scan ROOT) -- the files of ROOT and their dependency graph: (files FILES edges EDGES sccs SCCS back BACK)")
(public! 'code-health-files "(code-health-files) -- the files of the last scan, each with its structural issues")
(public! 'code-health-edges "(code-health-edges) -- the last scan's dependency edges, ((FROM TO KIND NAMES) ...)")
(public! 'code-health-file "(code-health-file REL) -- the last scan of file REL, or #f")
(public! 'code-health-imenu "(code-health-imenu BUF) -- imenu rows: the directories worst first, each folding its files worst first")
(effects! '(pure))
(public! 'code-health-sccs "(code-health-sccs NODES EDGES) -- the strongly connected parts of a graph")
(public! 'code-health-back-edges "(code-health-back-edges SCCS EDGES) -- the edges that close the loops, against each cycle's layer order")
(effects! '(write))
(public! 'code-health-refresh! "(code-health-refresh!) -- run mix xref, read the Scheme graph, send the page the new map")
(effects! '(write display))
(public! 'code-health-assign! "(code-health-assign!) -- the agent chat for the selected file or cycle, briefed to untangle it")
(public! 'code-health-visit! "(code-health-visit! REL LINE) -- open file REL at LINE in the other window")

(provide 'code-health)
