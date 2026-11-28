;;; code-health.scm --- how dirty the code is, drawn as a map.
;;;
;;; M-x code-health draws every Elixir and Scheme file of the compos
;;; checkout as a patch on a treemap. A patch's size is the file's
;;; lines; its red is the file's issues per hundred lines. A click on a
;;; patch opens the file's page: every issue, worst first, and a click
;;; on one takes you to its line. g scans again. Elixir compiler
;;; warnings come from a compile in a build directory of their own, so
;;; the live build is never touched; they arrive after the map does.

;;;; Settings

(domain! 'code)
(effects! '(write))

(require 'todo)

(defgroup 'code-health "The map of how dirty the code is.")

(defcustom 'code-health-root "/Users/svs/src/compos"
  "The checkout code-health measures."
  'group 'code-health 'type 'string)

(defcustom 'code-health-long-def 60
  "A definition longer than this many lines is an issue."
  'group 'code-health 'type 'integer)

(defcustom 'code-health-warnings? #t
  "Compile the Elixir apps in a scratch build directory to count their warnings."
  'group 'code-health 'type 'boolean)

(defcustom 'code-health-ignore '()
  "Rules code-health skips, as a list of plists: ('kind ID) ignores that rule everywhere, ('rel REL 'kind ID) only in file REL, ('rel REL 'line LINE 'kind ID) only that one issue. i on an issue files one of these."
  'group 'code-health 'type 'list)

(define *code-health-buffer* "*code-health*")
(define *code-health-id* "code-health")
(define *code-health* (if (boundp '*code-health*) *code-health* '(files () state "empty")))

;;;; Measuring one file

(effects! '(pure))

(define code-health--nl (list->string (list (integer->char 10))))

(define (code-health--indent s)
  (let loop ((i 0))
    (if (and (< i (string-length s)) (equal? (substring s i (+ i 1)) " ")) (loop (+ i 1)) i)))

(define *code-health-elixir-skip*
  '("alias" "use" "require" "import" "defdelegate" "defstruct" "defexception" "defmodule"
    "defimpl" "defprotocol" "defoverridable" "plug" "field" "schema"))

(define *code-health-callbacks*
  '("init" "handle_call" "handle_cast" "handle_info" "handle_continue" "terminate" "code_change"
    "child_spec" "start_link" "mount" "render" "handle_event" "handle_params" "update"))

(define (code-health--def? lang e)
  "#t when outline entry E of a LANG file is a definition"
  (let ((kind (cadr e)) (nm (caddr e)) (tx (cadddr e)))
    (if (eq? lang 'elixir)
        (and (equal? kind "call") (not (member nm *code-health-elixir-skip*)))
        (or (string-prefix? "(define " tx)
            (and (not (string-prefix? "(" tx)) (not (string-prefix? ";" tx))
                 (not (member nm '("domain!" "effects!" "public!" "provide"))))))))

(define (code-health--undocumented? lang e)
  (let ((nm (caddr e)) (tx (cadddr e)))
    (if (eq? lang 'elixir)
        (and (or (string-prefix? "def " tx) (string-prefix? "defmacro " tx))
             (not (member nm *code-health-callbacks*)))
        (and (string-prefix? "(define " tx)
             (not (string-contains? nm "--")) (not (string-prefix? "*" nm))))))

(define (code-health--issue line kind weight text) (list line kind weight text))

(define (code-health--deep-limit lang) (if (eq? lang 'elixir) 18 34))

(define (code-health--max-indent indents from to)
  "the deepest indent of the lines FROM..TO, 1-based, both ends included"
  (let loop ((i (max 0 (- from 1))) (best 0))
    (if (or (>= i to) (>= i (vector-length indents))) best
        (loop (+ i 1) (max best (vector-ref indents i))))))

(define (code-health--clip s n)
  (let ((tr (string-trim s))) (if (> (string-length tr) n) (string-append (substring tr 0 n) "…") tr)))

(define (code-health--todos lines)
  (let loop ((l lines) (n 1) (acc '()))
    (if (null? l) (reverse acc)
        (let ((m (re-match "(^|[^A-Za-z])(TODO|FIXME|XXX|HACK)([^A-Za-z]|$)" (car l))))
          (loop (cdr l) (+ n 1)
                (if m (cons (code-health--issue n "todo" 1 (code-health--clip (car l) 100)) acc) acc))))))

(define (code-health--measure lang text outline)
  "the issues of one file, as ((LINE KIND WEIGHT TEXT) ...)"
  (let* ((lines (string-split text code-health--nl))
         (total (length lines))
         (indents (list->vector (map (lambda (s) (if (equal? (string-trim s) "") 0 (code-health--indent s))) lines)))
         (defs (filter (lambda (e) (code-health--def? lang e)) outline))
         (marks (map car outline))
         (stamp (let ((s (find (lambda (e) (equal? (caddr e) "effects!")) outline))) (and s (car s))))
         (limit code-health-long-def)
         (issues '()))
    (define (add! i) (set! issues (cons i issues)))
    (for-each
      (lambda (e)
        (let* ((from (car e))
               (later (filter (lambda (m) (> m from)) marks))
               (to (if (null? later) total (- (apply min later) 1)))
               (len (+ 1 (- to from)))
               (nm (caddr e))
               (deep (code-health--max-indent indents from to)))
          (when (> len limit)
            (add! (code-health--issue from "long" (min 15 (exact->inexact (/ (- len limit) 30)))
                    (string-append nm " runs " (number->string len) " lines"))))
          (when (>= deep (code-health--deep-limit lang))
            (add! (code-health--issue from "deep" 2
                    (string-append nm " nests " (number->string deep) " columns deep"))))
          (when (code-health--undocumented? lang e)
            (add! (code-health--issue from "undocumented" 0.5 (string-append nm " has no doc"))))
          (when (and (eq? lang 'scheme) (string-prefix? "(define " (cadddr e))
                     (not (string-contains? nm "--")) (or (not stamp) (< from stamp)))
            (add! (code-health--issue from "unstamped" 0.5 (string-append nm " comes before any effects! stamp"))))))
      defs)
    (when (and (eq? lang 'elixir) (not (find (lambda (e) (equal? (caddr e) "moduledoc")) outline)))
      (add! (code-health--issue 1 "undocumented" 2 "no @moduledoc")))
    (append (reverse issues) (code-health--todos lines))))

(define (code-health--score issues lines)
  (exact->inexact (/ (* 100 (apply + (map caddr issues))) (max lines 20))))

(define (code-health--heat score)
  "0 for a clean file, below a score of 1; 1 at a score of 8 and over"
  (max 0 (min 1 (/ (- score 1) 7.0))))

(define (code-health--area rel)
  (let ((s (string-split rel "/")))
    (if (> (length s) 2) (string-append (car s) "/" (cadr s)) (car s))))

(define (code-health--lang rel) (if (string-suffix? ".ex" rel) 'elixir 'scheme))

(define (code-health--base rel) (car (reverse (string-split rel "/"))))

(define (code-health--n v) (number->string (/ (round (* v 10)) 10.0)))

;;;; Scanning the checkout

(effects! '(read))

(define (code-health--files root)
  (filter (lambda (f) (and (or (string-suffix? ".ex" f) (string-suffix? ".scm" f))
                           (not (string-prefix? "docs/" f))))
          (project-files root)))

(define (code-health--scan-file root rel)
  (let* ((path (string-append root "/" rel))
         (lang (code-health--lang rel))
         (text (or (read-file path) ""))
         (lines (length (string-split text code-health--nl)))
         (issues (code-health--measure lang text (or (file-outline path) '()))))
    (list 'rel rel 'path path 'lang lang 'area (code-health--area rel) 'lines lines 'issues issues)))

(define (code-health-scan root)
  "(code-health-scan ROOT) -- every Elixir and Scheme file of ROOT, measured"
  (map (lambda (rel) (code-health--scan-file root rel)) (code-health--files root)))

(define (code-health-files) (plist-get *code-health* 'files))

(define (code-health-file rel)
  (find (lambda (f) (equal? (plist-get f 'rel) rel)) (code-health-files)))

(define (code-health--ignored? rel i)
  (find (lambda (e)
          (and (equal? (plist-get e 'kind) (cadr i))
               (or (not (plist-get e 'rel)) (equal? (plist-get e 'rel) rel))
               (or (not (plist-get e 'line)) (equal? (plist-get e 'line) (car i)))))
        code-health-ignore))

(define (code-health--all-issues f)
  (let ((rel (plist-get f 'rel)))
    (filter (lambda (i) (not (code-health--ignored? rel i)))
            (append (plist-get f 'issues)
                    (let ((w (assoc rel (or (plist-get *code-health* 'warnings) '()))))
                      (if w (cdr w) '()))))))

(define (code-health--file-score f) (code-health--score (code-health--all-issues f) (plist-get f 'lines)))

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

(define (code-health--patch f x y w h)
  (let* ((score (code-health--file-score f))
         (heat (code-health--heat score))
         (n (length (code-health--all-issues f))))
    (append
      (list (list 'tag "rect"
                  'attrs (code-health--attrs "x" (+ x 1) "y" (+ y 1) "width" (max 0 (- w 2)) "height" (max 0 (- h 2))
                                             "rx" 2 "fill" (if (> heat 0) "#e5484d" "var(--dim-fg)")
                                             "fill-opacity" (if (> heat 0) (+ 0.2 (* 0.8 heat)) 0.08)
                                             "stroke" "var(--border-bg)" "stroke-width" 0.5
                                             "style" "cursor:pointer")
                  'click (string-append "code-health:" (plist-get f 'rel))
                  'children (list (list 'tag "title"
                                        'text (string-append (plist-get f 'rel) code-health--nl
                                                             (number->string (plist-get f 'lines)) " lines · "
                                                             (number->string n) " issues · score "
                                                             (code-health--n score))))))
      (if (and (> w 54) (> h 15))
          (list (code-health--label (+ x 4) (+ y 12) 10
                  (let ((b (code-health--base (plist-get f 'rel))) (room (floor (/ (- w 8) 5.8))))
                    (if (> (string-length b) room) (string-append (substring b 0 (max 1 (- room 1))) "…") b))))
          '()))))

(define (code-health--areas files)
  "FILES grouped by area, as ((AREA FILE ...) ...)"
  (let loop ((l files) (acc '()))
    (if (null? l) (reverse acc)
        (let* ((a (plist-get (car l) 'area)) (h (assoc a acc)))
          (loop (cdr l) (if h (cons (cons a (cons (car l) (cdr h))) (alist-delete acc a))
                            (cons (list a (car l)) acc)))))))

(define (code-health--region p)
  (let* ((a (car p)) (x (cadr p)) (y (caddr p)) (w (cadddr p)) (h (car (cddddr p)))
         (head (if (> h 40) 16 0))
         (iw (max 1 (- w 4))) (ih (max 1 (- h head 3)))
         (inner (code-health-squarify
                  (code-health--fit (map (lambda (f) (list (max 1 (plist-get f 'lines)) f)) (cdr a)) iw ih)
                  (+ x 2) (+ y head 1) iw ih)))
    (append
      (list (list 'tag "rect" 'attrs (code-health--attrs "x" (+ x 0.5) "y" (+ y 0.5) "width" (- w 1) "height" (- h 1)
                                                         "fill" "none" "stroke" "var(--dim-fg)" "stroke-width" 1)))
      (if (> head 0) (list (code-health--label (+ x 4) (+ y 12) 11 (car a))) '())
      (apply append (map (lambda (q) (code-health--patch (car q) (cadr q) (caddr q) (cadddr q) (car (cddddr q)))) inner)))))

(define (code-health-map-svg files width height)
  "(code-health-map-svg FILES W H) -- the map of FILES as an SVG block: a region per top directory, a patch per file"
  (let ((placed (code-health-squarify
                  (code-health--fit (map (lambda (a) (list (apply + (map (lambda (f) (plist-get f 'lines)) (cdr a))) a))
                                         (code-health--areas files))
                                    width height)
                  0 0 width height)))
    (list 'tag "svg" 'class "code-health-map"
          'attrs (code-health--attrs "viewBox" (string-append "0 0 " (number->string width) " " (number->string height))
                                     "width" "100%" "style" "display:block;font-family:inherit")
          'children (apply append (map code-health--region placed)))))

;;;; The pages

(define *code-health-kinds*
  '(("long" "long definition") ("deep" "deep nesting") ("undocumented" "no doc")
    ("unstamped" "no effects! stamp") ("todo" "TODO") ("warning" "compiler warning")))

(define (code-health--worst-first issues)
  (let loop ((l issues) (i 0) (acc '()))
    (if (null? l) (map caddr (sort acc))
        (loop (cdr l) (+ i 1) (cons (list (- (caddr (car l))) i (car l)) acc)))))

(define (code-health--dirtiest files)
  (if (null? files) #f
      (let loop ((l (cdr files)) (best (car files)) (bs (code-health--file-score (car files))))
        (if (null? l) best
            (let ((s (code-health--file-score (car l))))
              (if (> s bs) (loop (cdr l) (car l) s) (loop (cdr l) best bs)))))))

(define (code-health--stats files)
  (let* ((issues (apply + (map (lambda (f) (length (code-health--all-issues f))) files)))
         (lines (apply + (map (lambda (f) (plist-get f 'lines)) files)))
         (worst (code-health--dirtiest files)))
    (component 'ui/stats
      (list 'stats
            (list (list 'label "files" 'value (number->string (length files)))
                  (list 'label "lines" 'value (number->string lines))
                  (list 'label "issues" 'value (number->string issues)
                        'sub (string-append (code-health--n (/ (* 100.0 issues) (max lines 1))) " per 100 lines"))
                  (list 'label "Elixir warnings" 'value (or (plist-get *code-health* 'warnings-state) "off"))
                  (list 'label "dirtiest" 'value (if worst (code-health--base (plist-get worst 'rel)) "none") 'class "bad"
                        'sub (if worst (string-append "score " (code-health--n (code-health--file-score worst))) "")))))))

(define (code-health--map-blocks)
  (let ((files (code-health-files)) (state (plist-get *code-health* 'state)))
    (list
      (component 'ui/title (list 'text "Code health" 'badge state 'tone (if (equal? state "ready") "good" "info")))
      (component 'ui/meta (list 'segs '(("" "size is lines") ("c-sep" "  ·  ") ("" "red is issues per 100 lines")
                                        ("c-sep" "  ·  ") ("c-dim" "click a patch for its issues"))))
      (code-health--stats files)
      (if (null? files)
          (component 'ui/empty '(text "Scanning the checkout…"))
          (code-health-map-svg files 1200 760)))))

(define (code-health--page-blocks f)
  (let* ((issues (code-health--worst-first (code-health--all-issues f)))
         (score (code-health--file-score f)))
    (list
      (component 'ui/title (list 'text (code-health--base (plist-get f 'rel))
                                 'badge (string-append "score " (code-health--n score))
                                 'tone (cond ((> score 6) "bad") ((> score 2) "warn") (else "good"))))
      (component 'ui/meta (list 'segs (list (list "c-dim" (plist-get f 'rel)))))
      (component 'ui/stats
        (list 'stats (append (list (list 'label "lines" 'value (number->string (plist-get f 'lines)))
                                   (list 'label "issues" 'value (number->string (length issues))))
                             (map (lambda (k)
                                    (list 'label (cadr k)
                                          'value (number->string (length (filter (lambda (i) (equal? (cadr i) (car k))) issues)))))
                                  (filter (lambda (k) (find (lambda (i) (equal? (cadr i) (car k))) issues)) *code-health-kinds*)))))
      (component 'ui/group
        (list 'title "Issues, worst first"
              'body (if (null? issues)
                        (list (component 'ui/empty '(text "Clean.")))
                        (map (lambda (i)
                               (component 'ui/row
                                 (list 'segs (list (list "c-dim" (string-pad-left (number->string (car i)) 5))
                                                   (list "c-warn" (string-append "  " (let ((k (assoc (cadr i) *code-health-kinds*))) (if k (cadr k) (cadr i)))))
                                                   (list "" (string-append "  " (cadddr i))))
                                       'click (string-append "code-health-line:" (number->string (car i))))))
                             issues)))))))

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

(define (code-health--parse-warnings out rels)
  "OUT, the compiler's output, as ((REL (LINE kind WEIGHT TEXT) ...) ...)"
  (let loop ((ls (string-split out code-health--nl)) (msg #f) (acc '()))
    (if (null? ls) acc
        (let* ((l (car ls))
               (w (re-match "warning: (.*)" l))
               (at (re-match "└─ ([^: ]+[.]exs?):([0-9]+)" l)))
          (cond (w (loop (cdr ls) (cadr w) acc))
                ((and at msg)
                 (let ((rel (find (lambda (r) (string-suffix? (cadr at) r)) rels)))
                   (if rel
                       (let ((issue (code-health--issue (string->number (caddr at)) "warning" 2 msg))
                             (h (assoc rel acc)))
                         (loop (cdr ls) #f (cons (cons rel (cons issue (if h (cdr h) '()))) (alist-delete acc rel))))
                       (loop (cdr ls) #f acc))))
                (else (loop (cdr ls) msg acc)))))))

(define (code-health--warnings! root)
  (set! *code-health* (plist-put *code-health* 'warnings-state "compiling…"))
  (code-health--draw!)
  (shell-command->string
    (string-append "B=/tmp/code-health-build; rm -rf $B && cp -R _build/dev $B && "
                   "MIX_BUILD_PATH=$B mix compile --force 2>&1 | grep -E 'warning:|└─'; true")
    root
    (lambda (out)
      (let* ((rels (map (lambda (f) (plist-get f 'rel)) (code-health-files)))
             (ws (code-health--parse-warnings (or out "") rels)))
        (set! *code-health* (plist-put (plist-put *code-health* 'warnings ws)
                                       'warnings-state (number->string (apply + (map (lambda (w) (length (cdr w))) ws)))))
        (code-health--draw!)
        (code-health--redraw-pages!)
        (event-publish! "code-health" 'warnings (length ws))))))

(define (code-health-refresh!)
  "(code-health-refresh!) -- scan the checkout again in the background and redraw the map when it lands"
  (let ((root code-health-root) (t0 (monotonic-ms)))
    (set! *code-health* (plist-put *code-health* 'state "scanning…"))
    (code-health--draw!)
    (task-run! (lambda () (code-health-scan root))
               (lambda (ok? files)
                 (unless ok? (message (string-append "code-health: the scan failed: " (if (string? files) files "error"))))
                 (set! *code-health* (plist-put (plist-put (plist-put *code-health* 'files (if ok? files '())) 'state (if ok? "ready" "failed"))
                                                'scan-ms (- (monotonic-ms) t0)))
                 (code-health--draw!)
                 (code-health--redraw-pages!)
                 (event-publish! "code-health" 'scanned (length files))
                 (when code-health-warnings? (code-health--warnings! root)))
               300000)))

(define (code-health--item-here buf)
  "the issue at point in a code-health-detail-mode buffer, or #f"
  (let* ((rel (buffer-local-value 'code-health-rel buf))
         (f (and rel (code-health-file rel))))
    (and f
         (let* ((issues (code-health--worst-first (code-health--all-issues f)))
                (n (length issues)))
           (and (> n 0)
                (let* ((at (buffer-line-at-point buf))
                       (line (and at (car at)))
                       (total (length (string-split (buffer-text buf) code-health--nl)))
                       (first-body (+ (- total n) 1))
                       (idx (and line (>= line first-body) (<= line total) (- line first-body))))
                  (and idx (list 'rel rel 'f f 'issue (list-ref issues idx)))))))))

;;;; Modes, clicks, the command

(effects! '(write display))

(define-mode "code-health-mode" (lambda () (buffer-set-read-only! (current-buffer) #t)))
(define-mode "code-health-detail-mode" (lambda () (buffer-set-read-only! (current-buffer) #t)))
(mode-keys! "code-health-mode" '(("g" "code-health-refresh")))
(mode-keys! "code-health-detail-mode" '(("g" "code-health-refresh") ("i" "code-health-ignore-at-point")))
(mode-doc! "code-health-mode"
  "The map of how dirty the code is. A patch is a file: its size is its lines, its red its issues per 100 lines. Click a patch for its page. g scans again.")
(mode-doc! "code-health-detail-mode"
  "One file's issues, worst first. Click an issue to go to its line. g scans again; C-` walks the pages you opened. i ignores the rule at point, once, for this file, or everywhere. todo-from-item files the issue at point as a task.")

(add-hook! (list 'block-click 'code-health)
  (lambda (buf id)
    (cond ((string-prefix? "code-health-line:" id)
           (let ((rel (buffer-local-value 'code-health-rel buf)))
             (and rel (begin (code-health-visit! rel (string->number (substring id 17 (string-length id)))) #t))))
          ((string-prefix? "code-health:" id)
           (code-health-show-file! (substring id 12 (string-length id)))
           #t)
          (else #f))))

(todo-item-register! "code-health-detail-mode"
  (lambda (buf)
    (let ((hit (code-health--item-here buf)))
      (and hit
           (let* ((f (plist-get hit 'f)) (i (plist-get hit 'issue)) (rel (plist-get hit 'rel))
                  (kind (assoc (cadr i) *code-health-kinds*))
                  (label (if kind (cadr kind) (cadr i))))
             (list 'title (code-health--clip (string-append label ": " (cadddr i)) 120)
                   'source (string-append "file:" (plist-get f 'path) ":" (number->string (car i)))
                   'notes (string-append rel ", line " (number->string (car i)))))))))

(define-command "code-health-ignore-at-point" "Ignore this issue's rule: once, in this file, or everywhere"
  (lambda ()
    (let ((hit (code-health--item-here (current-buffer))))
      (if (not hit)
          (message "No issue at point")
          (let* ((rel (plist-get hit 'rel)) (i (plist-get hit 'issue)) (kind (cadr i)) (line (car i))
                 (klabel (let ((k (assoc kind *code-health-kinds*))) (if k (cadr k) kind))))
            (completing-read (string-append "Ignore \"" klabel "\": ")
              '("this one" "this file" "everywhere")
              (lambda (choice)
                (customize-save! 'code-health-ignore
                  (cons (cond ((equal? choice "this one") (list 'rel rel 'line line 'kind kind))
                              ((equal? choice "this file") (list 'rel rel 'kind kind))
                              (else (list 'kind kind)))
                        code-health-ignore))
                (code-health-refresh!))
              'require-match #t))))))

(define-command "code-health-refresh" "Scan the code again and redraw the map"
  (lambda () (code-health-refresh!)))

;;;###autoload
(define-command "code-health" "Show how dirty the Elixir and Scheme code is, as a map"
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
(public! 'code-health-scan "(code-health-scan ROOT) -- every Elixir and Scheme file of ROOT, measured: plists of rel path lang area lines issues")
(public! 'code-health-files "(code-health-files) -- the files of the last scan")
(public! 'code-health-file "(code-health-file REL) -- the last scan of file REL, or #f")
(effects! '(pure))
(public! 'code-health-squarify "(code-health-squarify ((AREA NODE) ...) X Y W H) -- a squarified treemap: each NODE with its rectangle")
(public! 'code-health-map-svg "(code-health-map-svg FILES W H) -- the map of FILES as an SVG block")
(effects! '(write))
(public! 'code-health-refresh! "(code-health-refresh!) -- scan again in the background and redraw the map")
(effects! '(write display))
(public! 'code-health-show-file! "(code-health-show-file! REL) -- the page of file REL beside the map")
(public! 'code-health-visit! "(code-health-visit! REL LINE) -- open file REL at LINE in the other window")

(provide 'code-health)
