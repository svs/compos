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

(define (code-health--issue line kind weight text . more) (append (list line kind weight text) more))

(define (code-health--issues rel text edges scc-of reads)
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
      (add! (code-health--issue 1 "cycle" (+ 4 (* 0.08 n-scc))
              (string-append "in a cycle of " (number->string n-scc) " files"))))
    (for-each (lambda (e)
                (when (equal? (caddr e) "compile")
                  (add! (code-health--issue 1 "compile" 1.5 (string-append "compile-time dependency on " (code-health--base (cadr e))) (cadr e))))
                (when (member (cadr e) scc)
                  (add! (code-health--issue 1 "loop" 0.3 (string-append "depends on " (code-health--base (cadr e)) ", which depends back on it") (cadr e))))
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
  "0 for a file with no trouble, 1 at a score of 12 and over"
  (max 0 (min 1 (/ score 12.0))))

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
         (scc-of (apply append (map (lambda (c) (if (> (length c) 1) (map (lambda (n) (cons n c)) c) '())) sccs))))
    (list 'edges edges
          'sccs (filter (lambda (c) (> (length c) 1)) sccs)
          'files (map (lambda (r)
                        (let ((rel (plist-get r 'rel)))
                          (list 'rel rel 'path (plist-get r 'path) 'lang (plist-get r 'lang) 'area (plist-get r 'area)
                                'lines (plist-get r 'lines)
                                'scc (let ((s (assoc rel scc-of))) (if s (length (cdr s)) 1))
                                'issues (code-health--issues rel (plist-get r 'text) edges scc-of sreads))))
                      reads))))

(define (code-health-files) (plist-get *code-health* 'files))
(define (code-health-edges) (plist-get *code-health* 'edges))

(define (code-health-file rel)
  (find (lambda (f) (equal? (plist-get f 'rel) rel)) (code-health-files)))

(define (code-health--file-score f) (code-health--score (plist-get f 'issues)))

;;;; The treemap

(effects! '(pure))

(define (code-health--worst areas w)
  (let ((s (apply + areas)) (mx (apply max areas)) (mn (apply min areas)))
    (max (/ (* w w mx) (* s s)) (/ (* s s) (* w w mn)))))

(define (code-health--stack row x y w h dir)
  (let loop ((r row) (off 0) (acc '()))
    (if (null? r) (reverse acc)
        (let ((a (car (car r))) (n (cadr (car r))))
          (if (eq? dir 'v)
              (let ((hh (if (> w 0) (/ a w) 0)))
                (loop (cdr r) (+ off hh) (cons (list n x (+ y off) w hh) acc)))
              (let ((ww (if (> h 0) (/ a h) 0)))
                (loop (cdr r) (+ off ww) (cons (list n (+ x off) y ww h) acc))))))))

(define (code-health-squarify items x y w h)
  "(code-health-squarify ((AREA NODE) ...) X Y W H) -- each NODE with its rectangle (NODE X Y W H); AREAs largest first, summing to W*H"
  (if (or (null? items) (<= w 0) (<= h 0)) '()
      (let ((short (min w h)))
        (let loop ((row (list (car items))) (rest (cdr items)))
          (if (and (pair? rest)
                   (<= (code-health--worst (map car (append row (list (car rest)))) short)
                       (code-health--worst (map car row) short)))
              (loop (append row (list (car rest))) (cdr rest))
              (let ((s (apply + (map car row))))
                (if (>= w h)
                    (let ((cw (/ s h)))
                      (append (code-health--stack row x y cw h 'v)
                              (code-health-squarify rest (+ x cw) y (- w cw) h)))
                    (let ((rh (/ s w)))
                      (append (code-health--stack row x y w rh 'h)
                              (code-health-squarify rest x (+ y rh) w (- h rh)))))))))))

(define (code-health--fit items w h)
  "ITEMS, ((WEIGHT NODE) ...), as areas that fill W*H, largest first"
  (let* ((indexed (let loop ((l items) (i 0) (acc '()))
                    (if (null? l) acc (loop (cdr l) (+ i 1) (cons (list (- (car (car l))) i (car l)) acc)))))
         (sorted (map caddr (sort indexed)))
         (total (apply + (map car sorted))))
    (map (lambda (i) (list (/ (* w h (car i)) total) (cadr i))) sorted)))

(define (code-health--attrs . kv)
  (let loop ((l kv) (acc '()))
    (if (null? l) (reverse acc)
        (loop (cddr l) (cons (list (car l) (if (number? (cadr l)) (code-health--n (cadr l)) (cadr l))) acc)))))

(define (code-health--label x y size text)
  (list 'tag "text" 'attrs (code-health--attrs "x" x "y" y "font-size" size "fill" "var(--default-fg)"
                                               "pointer-events" "none")
        'text text))

(define (code-health--areas files)
  "FILES grouped by area, as ((AREA FILE ...) ...)"
  (let loop ((l files) (acc '()))
    (if (null? l) (reverse acc)
        (let* ((a (plist-get (car l) 'area)) (h (assoc a acc)))
          (loop (cdr l) (if h (cons (cons a (cons (car l) (cdr h))) (alist-delete acc a))
                            (cons (list a (car l)) acc)))))))

(define (code-health--layout files width height)
  "the regions and the patches: (REGIONS PATCHES), each region (AREA X Y W H), each patch (FILE X Y W H)"
  (let* ((regions (code-health-squarify
                    (code-health--fit (map (lambda (a) (list (apply + (map (lambda (f) (plist-get f 'lines)) (cdr a))) a))
                                           (code-health--areas files))
                                      width height)
                    0 0 width height))
         (patches (apply append
                    (map (lambda (p)
                           (let* ((x (cadr p)) (y (caddr p)) (w (cadddr p)) (h (car (cddddr p)))
                                  (head (if (> h 40) 16 0))
                                  (iw (max 1 (- w 4))) (ih (max 1 (- h head 3))))
                             (code-health-squarify
                               (code-health--fit (map (lambda (f) (list (max 1 (plist-get f 'lines)) f)) (cdr (car p))) iw ih)
                               (+ x 2) (+ y head 1) iw ih)))
                         regions))))
    (list regions patches)))

(define (code-health--region-blocks p)
  (let ((x (cadr p)) (y (caddr p)) (w (cadddr p)) (h (car (cddddr p))))
    (append
      (list (list 'tag "rect" 'attrs (code-health--attrs "x" (+ x 0.5) "y" (+ y 0.5) "width" (- w 1) "height" (- h 1)
                                                         "fill" "none" "stroke" "var(--dim-fg)" "stroke-width" 1)))
      (if (> h 40) (list (code-health--label (+ x 4) (+ y 12) 11 (car (car p)))) '()))))

(define (code-health--patch-blocks q)
  (let* ((f (car q)) (x (cadr q)) (y (caddr q)) (w (cadddr q)) (h (car (cddddr q)))
         (score (code-health--file-score f))
         (heat (code-health--heat score)))
    (append
      (list (list 'tag "rect"
                  'attrs (code-health--attrs "x" (+ x 1) "y" (+ y 1) "width" (max 0 (- w 2)) "height" (max 0 (- h 2))
                                             "rx" 2 "fill" (if (> heat 0) "#e5484d" "var(--dim-fg)")
                                             "fill-opacity" (if (> heat 0) (+ 0.2 (* 0.75 heat)) 0.08)
                                             "stroke" "var(--border-bg)" "stroke-width" 0.5 "style" "cursor:pointer")
                  'click (string-append "code-health:" (plist-get f 'rel))
                  'children (list (list 'tag "title"
                                        'text (string-append (plist-get f 'rel) code-health--nl
                                                             (number->string (plist-get f 'lines)) " lines · "
                                                             (if (> (plist-get f 'scc) 1)
                                                                 (string-append "in a cycle of " (number->string (plist-get f 'scc)) " · ")
                                                                 "")
                                                             "score " (code-health--n score))))))
      (if (and (> w 54) (> h 15))
          (list (code-health--label (+ x 4) (+ y 12) 10
                  (let ((b (code-health--base (plist-get f 'rel))) (room (floor (/ (- w 8) 5.8))))
                    (if (> (string-length b) room) (string-append (substring b 0 (max 1 (- room 1))) "…") b))))
          '()))))

(define (code-health--centre q) (list (+ (cadr q) (/ (cadddr q) 2)) (+ (caddr q) (/ (car (cddddr q)) 2))))

(define (code-health--curve x1 y1 x2 y2 bend)
  (let ((mx (+ (/ (+ x1 x2) 2) (* bend (- y2 y1)))) (my (- (/ (+ y1 y2) 2) (* bend (- x2 x1)))))
    (list (string-append "M" (code-health--n x1) " " (code-health--n y1) " Q" (code-health--n mx) " " (code-health--n my)
                         " " (code-health--n x2) " " (code-health--n y2))
          mx my)))

(define (code-health--path d colour opacity width)
  (list 'tag "path" 'attrs (code-health--attrs "d" d "fill" "none" "stroke" colour "stroke-opacity" opacity
                                               "stroke-width" width "stroke-linecap" "round" "pointer-events" "none")))

(define (code-health--cycle-edge? scc e)
  (let ((a (assoc (car e) scc)) (b (assoc (cadr e) scc)))
    (and a b (> (cdr a) 1) (= (cdr a) (cdr b)))))

(define (code-health--area-flows edges scc)
  "the cycle edges between top directories, as ((FROM-AREA TO-AREA COUNT) ...)"
  (let loop ((l (sort (apply append (map (lambda (e) (let ((fa (code-health--area (car e))) (ta (code-health--area (cadr e))))
                                                       (if (and (not (equal? fa ta)) (code-health--cycle-edge? scc e)) (list (list fa ta)) '())))
                                         edges))))
             (acc '()))
    (if (null? l) acc
        (let ((h (assoc (car l) acc)))
          (loop (cdr l) (if h (cons (list (car l) (+ 1 (cadr h))) (alist-delete acc (car l))) (cons (list (car l) 1) acc)))))))

(define (code-health--flow-blocks regions edges scc)
  "an arc per direction between two directories caught in one cycle: wider for more edges, labelled with the count"
  (let* ((at (map (lambda (r) (cons (car (car r)) (code-health--centre r))) regions))
         (flows (code-health--area-flows edges scc)))
    (apply append
      (map (lambda (f)
             (let ((a (assoc (car (car f)) at)) (b (assoc (cadr (car f)) at)) (n (cadr f)))
               (if (not (and a b)) '()
                   (let* ((c (code-health--curve (cadr a) (caddr a) (cadr b) (caddr b) 0.18))
                          (back (assoc (list (cadr (car f)) (car (car f))) flows))
                          (w (min 16 (+ 1.5 (* 0.6 (sqrt n))))))
                     (list (code-health--path (car c) (if back "#e5484d" "#f5a623") 0.55 w)
                           (list 'tag "text" 'attrs (code-health--attrs "x" (cadr c) "y" (caddr c) "font-size" 12 "font-weight" "600"
                                                                      "fill" "var(--default-fg)" "text-anchor" "middle"
                                                                      "paint-order" "stroke" "stroke" "var(--default-bg)" "stroke-width" 3
                                                                      "pointer-events" "none")
                                 'text (number->string n)))))))
           flows))))

(define (code-health--path-blocks patches edges selected)
  "the reach-ins in amber, and the edges of the SELECTED file: red inside its cycle, grey outside it"
  (let* ((at (map (lambda (q) (cons (plist-get (car q) 'rel) (code-health--centre q))) patches))
         (scc (map (lambda (q) (cons (plist-get (car q) 'rel) (plist-get (car q) 'scc))) patches)))
    (apply append
      (map (lambda (e)
             (let ((a (assoc (car e) at)) (b (assoc (cadr e) at))
                   (mine? (and selected (or (equal? (car e) selected) (equal? (cadr e) selected))))
                   (reach? (find code-health--private? (cadddr e))))
               (if (and a b (or mine? reach?))
                   (let ((c (code-health--curve (cadr a) (caddr a) (cadr b) (caddr b) 0.15)))
                     (list (cond (mine? (code-health--path (car c) (if (code-health--cycle-edge? scc e) "#e5484d" "var(--default-fg)") 0.8 1.4))
                                 (else (code-health--path (car c) "#f5a623" 0.6 0.8)))))
                   '())))
           edges))))

(define (code-health--selected-blocks patches selected)
  (let ((q (and selected (find (lambda (q) (equal? (plist-get (car q) 'rel) selected)) patches))))
    (if (not q) '()
        (list (list 'tag "rect" 'attrs (code-health--attrs "x" (cadr q) "y" (caddr q) "width" (cadddr q) "height" (car (cddddr q))
                                                           "fill" "none" "stroke" "var(--default-fg)" "stroke-width" 2.5
                                                           "pointer-events" "none"))))))

(define (code-health-map-svg files edges width height . selected)
  "(code-health-map-svg FILES EDGES W H [SELECTED]) -- the map as an SVG block: a region per top directory, a patch per file, the arcs between tangled directories, the reach-ins, and the paths of the SELECTED file"
  (let* ((lay (code-health--layout files width height)) (regions (car lay)) (patches (cadr lay))
         (sel (and (pair? selected) (car selected)))
         (scc (map (lambda (f) (cons (plist-get f 'rel) (plist-get f 'scc))) files)))
    (list 'tag "svg" 'class "code-health-map"
          'attrs (code-health--attrs "viewBox" (string-append "0 0 " (number->string width) " " (number->string height))
                                     "width" "100%" "style" "display:block;font-family:inherit")
          'children (append (apply append (map code-health--region-blocks regions))
                            (apply append (map code-health--patch-blocks patches))
                            (code-health--path-blocks patches edges sel)
                            (code-health--flow-blocks regions edges scc)
                            (code-health--selected-blocks patches sel)))))

;;;; The pages

(define *code-health-kinds*
  '(("cycle" "cycle") ("loop" "edge in the loop") ("compile" "compile-time dep") ("reach-in" "reaches into a private")
    ("leaked" "leaks a private") ("unpublished" "unwritten interface") ("fan-out" "fan-out") ("hub" "hub")))

(define (code-health--kind-label k) (let ((x (assoc k *code-health-kinds*))) (if x (cadr x) k)))

(define (code-health--worst-first issues)
  (let loop ((l issues) (i 0) (acc '()))
    (if (null? l) (map caddr (sort acc))
        (loop (cdr l) (+ i 1) (cons (list (- (caddr (car l))) i (car l)) acc)))))

(define (code-health--count kind files)
  (apply + (map (lambda (f) (length (filter (lambda (i) (equal? (cadr i) kind)) (plist-get f 'issues)))) files)))

(define (code-health--stats files)
  (let* ((sccs (or (plist-get *code-health* 'sccs) '()))
         (biggest (if (null? sccs) 0 (apply max (map length sccs))))
         (in-cycles (length (filter (lambda (f) (> (plist-get f 'scc) 1)) files))))
    (component 'ui/stats
      (list 'stats
            (list (list 'label "files" 'value (number->string (length files)))
                  (list 'label "edges" 'value (number->string (length (code-health-edges))))
                  (list 'label "cycles" 'value (number->string (length sccs)) 'class (if (null? sccs) "good" "bad")
                        'sub (string-append "largest " (number->string biggest) " files · " (number->string in-cycles) " files in one"))
                  (list 'label "reach-ins" 'value (number->string (code-health--count "reach-in" files))
                        'class "warn" 'sub "uses of another file's -- name")
                  (list 'label "compile-time deps" 'value (number->string (code-health--count "compile" files)))
                  (list 'label "hubs" 'value (number->string (code-health--count "hub" files))))))))

(define (code-health--map-blocks)
  (let ((files (code-health-files)) (state (plist-get *code-health* 'state)))
    (list
      (component 'ui/title (list 'text "Code tangles" 'badge state 'tone (if (equal? state "ready") "good" "info")))
      (component 'ui/meta (list 'segs '(("" "size is lines") ("c-sep" "  ·  ") ("" "red is structural trouble")
                                        ("c-sep" "  ·  ") ("c-bad" "red arcs: directories in one cycle, both ways")
                                        ("c-sep" "  ·  ") ("c-warn" "amber: one way, and reach-ins")
                                        ("c-sep" "  ·  ") ("c-dim" "click a patch to light its paths"))))
      (code-health--stats files)
      (if (null? files)
          (component 'ui/empty '(text "Reading the dependency graph…"))
          (code-health-map-svg files (code-health-edges) 1200 760 (plist-get *code-health* 'selected))))))

(define (code-health--file-row rel extra)
  (component 'ui/row (list 'segs (list (list "" (code-health--base rel)) (list "c-dim" (string-append "  " rel extra)))
                           'click (string-append "code-health:" rel))))

(define (code-health--page-blocks f)
  (let* ((rel (plist-get f 'rel))
         (issues (code-health--worst-first (plist-get f 'issues)))
         (score (code-health--file-score f))
         (out (filter (lambda (e) (equal? (car e) rel)) (code-health-edges)))
         (in (filter (lambda (e) (equal? (cadr e) rel)) (code-health-edges)))
         (cycle (find (lambda (c) (member rel c)) (or (plist-get *code-health* 'sccs) '())))
         (names (lambda (e) (if (null? (cadddr e)) (string-append "  (" (caddr e) ")")
                                (string-append "  · " (code-health--clip-list (cadddr e) 4))))))
    (append
      (list
        (component 'ui/title (list 'text (code-health--base rel) 'badge (string-append "score " (code-health--n score))
                                   'tone (cond ((> score 8) "bad") ((> score 2) "warn") (else "good"))))
        (component 'ui/meta (list 'segs (list (list "c-dim" rel))))
        (component 'ui/stats
          (list 'stats (list (list 'label "lines" 'value (number->string (plist-get f 'lines)))
                             (list 'label "depends on" 'value (number->string (length out)))
                             (list 'label "used by" 'value (number->string (length in)))
                             (list 'label "cycle" 'value (if cycle (number->string (length cycle)) "none")
                                   'class (if cycle "bad" "good")))))
        (component 'ui/group
          (list 'title "Issues, worst first"
                'body (if (null? issues)
                          (list (component 'ui/empty '(text "No structural trouble.")))
                          (map (lambda (i)
                                 (component 'ui/row
                                   (list 'segs (list (list "c-dim" (string-pad-left (number->string (car i)) 5))
                                                     (list "c-warn" (string-append "  " (code-health--kind-label (cadr i))))
                                                     (list "" (string-append "  " (cadddr i))))
                                         'click (string-append "code-health-line:" (number->string (car i))))))
                               issues)))))
      (if cycle
          (list (component 'ui/group
                  (list 'title (string-append "The cycle  ·  " (number->string (length cycle)) " files")
                        'body (map (lambda (r) (code-health--file-row r "")) (sort (filter (lambda (r) (not (equal? r rel))) cycle))))))
          '())
      (list
        (component 'ui/group
          (list 'title (string-append "Depends on  ·  " (number->string (length out)))
                'body (map (lambda (e) (code-health--file-row (cadr e) (names e))) out)))
        (component 'ui/group
          (list 'title (string-append "Used by  ·  " (number->string (length in)))
                'body (map (lambda (e) (code-health--file-row (car e) (names e))) in)))))))

;;;; Drawing

(effects! '(write))

(define (code-health--claim! buf role)
  (let ((g (and (boundp 'group-here) (group-here))))
    (when (and g (not (equal? (buffer-group buf) g))) (buffer-move-to-group! buf g))
    (app-claim! buf *code-health-id* role)))

(define (code-health--keys extra)
  (component 'ui/keys-bar (list 'main (append '(("g" "scan again") ("click" "open")) extra))))

(define (code-health--draw!)
  (when (buffer-known? *code-health-buffer*)
    (buffer-set-read-only! *code-health-buffer* #f)
    (anchor-page! *code-health-buffer* (code-health--map-blocks))
    (buffer-set-local! *code-health-buffer* 'footer-line-blocks (list (code-health--keys '())))
    (buffer-set-read-only! *code-health-buffer* #t)))

(define (code-health-detail-buffer f) (string-append "*code-health:" (plist-get f 'rel) "*"))

(define (code-health--draw-page! buf f)
  (buffer-set-read-only! buf #f)
  (anchor-page! buf (code-health--page-blocks f))
  (buffer-set-local! buf 'footer-line-blocks (list (code-health--keys '(("C-`" "next page")))))
  (buffer-set-read-only! buf #t))

(define (code-health--redraw-pages!)
  (for-each (lambda (f) (let ((buf (code-health-detail-buffer f)))
                          (when (buffer-known? buf) (code-health--draw-page! buf f))))
            (code-health-files)))

(define (code-health-show-file! rel)
  "(code-health-show-file! REL) -- the page of file REL beside the map"
  (let ((f (code-health-file rel)))
    (when f
      (let ((buf (code-health-detail-buffer f)))
        (unless (buffer-known? buf)
          (buffer-create buf)
          (with-current-buffer buf (lambda () (set-mode! "code-health-detail-mode")))
          (desktop-skip! buf 'render-blocks)
          (desktop-skip! buf 'footer-line-blocks))
        (code-health--claim! buf 'detail)
        (buffer-set-local! buf 'code-health-rel rel)
        (set! *code-health* (plist-put *code-health* 'selected rel))
        (code-health--draw!)
        (code-health--draw-page! buf f)
        (display-buffer-detail! buf *code-health-buffer*)))))

(define (code-health-visit! rel line)
  "(code-health-visit! REL LINE) -- open file REL at LINE in the other window"
  (let ((f (code-health-file rel))
        (g (or (and (boundp 'group-here) (group-here)) (buffer-group *code-health-buffer*))))
    (when f
      (let ((buf (visit (plist-get f 'path) g)))
        (buffer-goto-line! buf line)
        (with-frame-windows (lambda () (window-set-buffer! (get-other-window) buf)))))))

;;;; Scanning in the background

(define (code-health--xref-command apps)
  (string-append "B=/tmp/code-health-build; [ -d $B ] || cp -R _build/dev $B; export MIX_BUILD_PATH=$B; "
                 (apply string-append
                   (map (lambda (a) (string-append "(cd apps/" a " && mix xref graph --format dot --output /tmp/code-health-" a ".dot >/dev/null 2>&1); "))
                        apps))
                 "echo done"))

(define (code-health--scan! root t0)
  (set! *code-health* (plist-put *code-health* 'state "reading the code…"))
  (code-health--draw!)
  (task-run! (lambda () (code-health-scan root))
             (lambda (ok? r)
               (if (not ok?)
                   (begin (set! *code-health* (plist-put *code-health* 'state "failed"))
                          (message (string-append "code-health: " (if (string? r) r "the scan failed"))))
                   (set! *code-health* (list 'files (plist-get r 'files) 'edges (plist-get r 'edges) 'sccs (plist-get r 'sccs)
                                             'state "ready" 'scan-ms (- (monotonic-ms) t0))))
               (code-health--draw!)
               (code-health--redraw-pages!)
               (event-publish! "code-health" 'scanned (if ok? (length (plist-get r 'files)) 0)))
             600000))

(define (code-health-refresh!)
  "(code-health-refresh!) -- run mix xref, read the Scheme graph, and redraw the map when both land"
  (let ((root code-health-root) (t0 (monotonic-ms)))
    (set! *code-health* (plist-put *code-health* 'state "running mix xref…"))
    (code-health--draw!)
    (shell-command->string (code-health--xref-command (code-health--apps (code-health--files root))) root
      (lambda (out) (code-health--scan! root t0)))))

;;;; Modes, clicks, the command

(effects! '(write display))

(define-mode "code-health-mode" (lambda () (buffer-set-read-only! (current-buffer) #t)))
(define-mode "code-health-detail-mode" (lambda () (buffer-set-read-only! (current-buffer) #t)))
(mode-keys! "code-health-mode" '(("g" "code-health-refresh")))
(mode-keys! "code-health-detail-mode" '(("g" "code-health-refresh")))
(mode-doc! "code-health-mode"
  "The map of where the code is tangled. A patch is a file: its size is its lines, its red its structural trouble. Red paths join files in a cycle; amber paths are reach-ins into another file's private names. Click a patch for its page. g scans again.")
(mode-doc! "code-health-detail-mode"
  "One file's place in the graph: its issues, its cycle, what it depends on and what uses it. Click a file to open its page, an issue to go to its line. g scans again; C-` walks the pages you opened.")

(add-hook! (list 'block-click 'code-health)
  (lambda (buf id)
    (cond ((string-prefix? "code-health-line:" id)
           (let ((rel (buffer-local-value 'code-health-rel buf)))
             (and rel (begin (code-health-visit! rel (string->number (substring id 17 (string-length id)))) #t))))
          ((string-prefix? "code-health:" id)
           (code-health-show-file! (substring id 12 (string-length id)))
           #t)
          (else #f))))

(define-command "code-health-refresh" "Read the dependency graph again and redraw the map"
  (lambda () (code-health-refresh!)))

;;;###autoload
(define-command "code-health" "Show where the Elixir and Scheme code is tangled, as a map"
  (lambda ()
    (let ((buf *code-health-buffer*))
      (unless (buffer-known? buf)
        (buffer-create buf)
        (with-current-buffer buf (lambda () (set-mode! "code-health-mode")))
        (desktop-skip! buf 'render-blocks)
        (desktop-skip! buf 'footer-line-blocks))
      (code-health--claim! buf 'list)
      (code-health--draw!)
      (app-open! buf)
      (code-health-refresh!)
      buf)))

(effects! '(read))
(public! 'code-health-scan "(code-health-scan ROOT) -- the files of ROOT and their dependency graph: (files FILES edges EDGES sccs SCCS)")
(public! 'code-health-files "(code-health-files) -- the files of the last scan, each with its structural issues")
(public! 'code-health-edges "(code-health-edges) -- the last scan's dependency edges, ((FROM TO KIND NAMES) ...)")
(public! 'code-health-file "(code-health-file REL) -- the last scan of file REL, or #f")
(effects! '(pure))
(public! 'code-health-sccs "(code-health-sccs NODES EDGES) -- the strongly connected parts of a graph")
(public! 'code-health-squarify "(code-health-squarify ((AREA NODE) ...) X Y W H) -- a squarified treemap: each NODE with its rectangle")
(public! 'code-health-map-svg "(code-health-map-svg FILES EDGES W H) -- the map as an SVG block, with the tangled paths")
(effects! '(write))
(public! 'code-health-refresh! "(code-health-refresh!) -- run mix xref, read the Scheme graph, redraw the map")
(effects! '(write display))
(public! 'code-health-show-file! "(code-health-show-file! REL) -- the page of file REL beside the map")
(public! 'code-health-visit! "(code-health-visit! REL LINE) -- open file REL at LINE in the other window")

(provide 'code-health)
