;;; components.scm --- a discoverable vocabulary for block-mode views.
;;;
;;; Components are pure: props in, one renderer block out.  State and event
;;; handling remain in the owning mode.  The live catalog is authoritative;
;;; apropos-components is only a convenient filter over the main apropos.

(namespace! 'ui)

(define *components* (if (boundp '*components*) *components* '())) ; ((qualified props example fn) ...)

(define (component--get pl key &optional fallback)
  (let loop ((xs pl))
    (cond ((null? xs) fallback)
          ((null? (cdr xs)) fallback)
          ((equal? (car xs) key) (cadr xs))
          (else (loop (cdr (cdr xs)))))))

(define (component--has? pl key)
  (cond ((null? pl) #f)
        ((null? (cdr pl)) #f)
        ((equal? (car pl) key) #t)
        (else (component--has? (cdr (cdr pl)) key))))

(define (component--qualified name)
  (let ((n (catalog--string name)))
    (if (string-contains? n "/")
        n
        (string-append (catalog--string *loading-namespace*) "/" n))))

(define (component--short qualified)
  (car (reverse (string-split qualified "/"))))

(define (component--namespace qualified)
  (car (string-split qualified "/")))

(define (component--schema-name row) (car row))
(define (component--schema-required? row)
  (and (> (length row) 2) (equal? (nth 2 row) 'required)))

(define (component--validate qualified props schema)
  (let ((missing
          (filter (lambda (row)
                    (and (component--schema-required? row)
                         (not (component--has? props (component--schema-name row)))))
                  schema)))
    (if (null? missing)
        #t
        (list 'error
              (string-append qualified " requires prop "
                             (symbol->string (component--schema-name (car missing))))))))

(define (component--tag-name qualified)
  (let* ((ns (component--namespace qualified))
         (short (component--short qualified))
         (raw (if (equal? ns "ui")
                  (string-append "c-" short)
                  (string-append ns "-" short))))
    (string-downcase (string-replace raw "_" "-"))))

(define (component--generic-tag? tag)
  (or (not (string? tag))
      (and (member tag '("div" "span" "c-group" "c-text")) #t)))

(define (defcomponent name doc props example fn)
  (let* ((qualified (component--qualified name))
         (short (component--short qualified))
         (ns (component--namespace qualified)))
    (when (boundp 'define-element!)
      (define-element! (component--tag-name qualified)))
    (set! *components*
      (cons (list qualified props example fn)
            (alist-delete *components* qualified)))
    (catalog-register! 'component short doc
      'qualified-name qualified
      'namespace (string->symbol ns)
      'domain 'ui
      'effects '(pure)
      'props props
      'example example
      'use (string-append "(component '" qualified " PROPS)"))
    qualified))

(define (component-entry name)
  (let ((qualified (component--qualified name)))
    (let loop ((es *components*))
      (cond ((null? es) #f)
            ((equal? (car (car es)) qualified) (car es))
            (else (loop (cdr es)))))))

(define (component name props)
  (let ((e (component-entry name)))
    (if (not e)
        (list 'error (string-append "no component named " (catalog--string name)))
        (let ((valid (component--validate (car e) props (nth 1 e))))
          (if (equal? valid #t)
              (component--imenu-named (component--named (component--anchored ((nth 3 e) props) props) name) (car e) props)
              valid)))))

;; the page source names what drew it: every component gets its semantic
;; custom element tag (e.g. <c-card>, <spotify-track>) and component="ns/name"
(define (component--named block name)
  (if (not (and (pair? block) (plist-get block 'tag)))
      block
      (let* ((qualified (component--qualified name))
             (tag (plist-get block 'tag))
             (named (if (component--generic-tag? tag)
                        (plist-put block 'tag (component--tag-name qualified))
                        block)))
        (plist-put named 'attrs
                   (cons (list "component" qualified)
                         (filter (lambda (a) (not (equal? (car a) "component")))
                                 (or (plist-get named 'attrs) '())))))))

;; Any component can be a stop of anchor-mode: ANCHOR-NAME names it,
;; ANCHOR-KEYMAP is the keymap in force while point is inside it, and
;; ANCHOR-DATA is what those keys act on. They ride on the block it makes,
;; where anchor-blocks reads them; a component that sets one itself wins.
(define component--anchor-keys '(anchor-name anchor-keymap anchor-data imenu-name imenu-key))

(define (component--anchored block props)
  (if (not (pair? block))
      block
      (let loop ((ks component--anchor-keys) (blk block))
        (cond ((null? ks) blk)
              ((and (component--has? props (car ks)) (not (plist-get blk (car ks))))
               (loop (cdr ks) (append blk (list (car ks) (component--get props (car ks))))))
              (else (loop (cdr ks) blk))))))

(define (describe-component name)
  (let ((e (component-entry name)))
    (if (not e)
        #f
        (let ((c (catalog-entry 'component (car e))))
          (list 'name (car e) 'doc (catalog--get c 'doc)
                'package (catalog--get c 'package)
                'props (nth 1 e) 'example (nth 2 e)
                'effects '("pure"))))))

;; A schema row is (NAME TYPE required|optional [DOC]). DOC says what the
;; prop holds, for whoever writes props without reading the renderer.
(define (component--schema-type row) (if (> (length row) 1) (nth 1 row) 'any))
(define (component--schema-doc row) (if (> (length row) 3) (nth 3 row) #f))

(define (component--type-ok? type v)
  (cond ((equal? type 'string) (string? v))
        ((equal? type 'boolean) (or (eq? v #t) (eq? v #f)))
        ((equal? type 'number) (number? v))
        ((equal? type 'list) (or (null? v) (pair? v)))
        ((equal? type 'symbol) (symbol? v))
        (else #t)))

;; The strict check, for props somebody else wrote: every key declared,
;; every value of its declared type, every required one there. component
;; itself checks only the required ones, so a caller may pass extras.
(define (component-check name props)
  (let ((e (component-entry name)))
    (cond
      ((not e) (list (string-append "no component named " (catalog--string name))))
      ((not (or (null? props) (pair? props))) (list "props must be a list: (KEY VALUE ...)"))
      ((= 1 (modulo (length props) 2)) (list "props must pair every key with a value"))
      (else
       (let ((q (car e)) (schema (nth 1 e)))
         (let loop ((xs props) (out '()))
           (if (null? xs)
               (append (reverse out)
                       (map (lambda (r) (string-append q " requires " (symbol->string (car r))))
                            (filter (lambda (r) (and (component--schema-required? r)
                                                     (not (component--has? props (car r)))))
                                    schema)))
               (let* ((k (car xs))
                      (r (and (symbol? k) (find (lambda (r) (equal? (car r) k)) schema))))
                 (loop (cddr xs)
                       (cond ((not r) (cons (string-append q " has no prop " (value->string k)) out))
                             ((not (component--type-ok? (component--schema-type r) (cadr xs)))
                              (cons (string-append q " prop " (symbol->string k) " must be a "
                                                   (symbol->string (component--schema-type r)))
                                    out))
                             (else out)))))))))))

;; A chat draws only the components that say a reply may name them: their
;; props are data, so no prop may be raw blocks or a click. Their buttons
;; are the actions the component declares, never a command the reply names.
(define *chat-components* (if (boundp '*chat-components*) *chat-components* '()))

(define (component-chat! name &optional mode)
  (let* ((e (component-entry name))
         (bad (and e (filter (lambda (r) (member (component--schema-type r) '(blocks any))) (nth 1 e)))))
    (cond ((not e) (error (string-append "component-chat!: no component named " (catalog--string name))))
          ((pair? bad) (error (string-append "component-chat!: " (car e) " takes "
                                             (symbol->string (car (car bad))) ", which is not data")))
          ((string? mode)
           (let ((cur (or (mode-get mode 'chat-components) '())))
             (unless (member (car e) cur)
               (mode-put! mode 'chat-components (append cur (list (car e))))))
           (car e))
          (else (unless (member (car e) *chat-components*)
                  (set! *chat-components* (append *chat-components* (list (car e)))))
                (car e)))))

(define (mode-chat-components! mode names)
  (for-each (lambda (n) (component-chat! n mode)) names)
  (or (mode-get mode 'chat-components) '()))

(define (chat-components--mode target)
  (let ((t (or target (current-buffer))))
    (cond ((not (string? t)) #f)
          ((buffer-known? t) (buffer-local-value 'mode-name t))
          ((mode-get t 'kind) t)
          (else #f))))

(define (chat-components--allowed &optional target)
  (let* ((mode (chat-components--mode target))
         (chain (if (string? mode) (reverse (mode-ancestors mode)) '())))
    (let loop ((ms chain) (acc *chat-components*))
      (if (null? ms)
          acc
          (let ((extra (or (mode-get (car ms) 'chat-components) '())))
            (loop (cdr ms)
                  (append acc (filter (lambda (q) (not (member q acc))) extra))))))))

(define (component-chat? name &optional target)
  (and (member (component--qualified name) (chat-components--allowed target)) #t))

(define (chat-components &optional target)
  (map (lambda (q) (list q (catalog--get (catalog-entry 'component q) 'doc)))
       (chat-components--allowed target)))

;; An action is (NAME LABEL KEY EFFECTS FN); FN gets the props. The first
;; is the default. Effects past read, display and external ask first.
;; A component names its own entry in imenu: its rule takes the props and
;; gives the entry's title, or #f for none. The block carries it as
;; imenu-name, and an imenu-name prop says it outright. anchor-imenu-rows
;; lists every block with a title and lines, the entries in it nested under it.
;; An imenu-key prop is the key that takes the entry, with M-, while imenu is
;; up and nowhere else: typing filters, M- acts.
(define *component-imenu* (if (boundp '*component-imenu*) *component-imenu* '()))

(define (component-imenu! name fn)
  (let ((q (component--qualified name)))
    (set! *component-imenu* (alist-put *component-imenu* q fn))
    q))

(define (component--imenu-named block qualified props)
  (let ((rule (assoc qualified *component-imenu*)))
    (if (or (not rule) (not (pair? block)) (plist-get block 'imenu-name))
        block
        (let ((title ((cadr rule) props)))
          (if (and (string? title) (not (equal? (string-trim title) "")))
              (append block (list 'imenu-name title))
              block)))))

(define *component-actions* (if (boundp '*component-actions*) *component-actions* '()))

(define (component-actions! name actions)
  (let ((q (component--qualified name)))
    (set! *component-actions* (alist-put *component-actions* q actions))
    q))

(define (component-actions name)
  (let ((hit (assoc (component--qualified name) *component-actions*)))
    (if hit (cadr hit) '())))

(define (apropos-components query &rest filters)
  (apply apropos (cons query (append (list 'kind 'component) filters))))

;;; --- the starter vocabulary --------------------------------------------------

(defcomponent 'ui/badge
  "A short status chip."
  '((text string required) (class string optional))
  '(text "ready" class "success")
  (lambda (p)
    (list 'tag "c-status"
          'class (string-append "c-badge " (component--get p 'class ""))
          'text (component--get p 'text ""))))

(defcomponent 'ui/empty
  "A quiet notice for a view with no rows or content."
  '((text string optional) (class string optional))
  '(text "nothing to show")
  (lambda (p)
    (list 'tag "c-empty" 'class (string-append "c-empty " (component--get p 'class ""))
          'text (component--get p 'text "nothing to show"))))

(defcomponent 'ui/section
  "A section heading with an optional count."
  '((title string required) (count number optional) (level number optional) (class string optional))
  '(title "Changes" count 3)
  (lambda (p)
    (list 'tag "c-headline" 'class (string-append "c-section " (component--get p 'class ""))
          'attrs (list (list "role" "heading")
                       (list "aria-level" (component--get p 'level 2))
                       (list "level" (component--get p 'level 2)))
          'text (string-append
                  (component--get p 'title "")
                  (if (component--has? p 'count)
                      (string-append " (" (number->string (component--get p 'count 0)) ")")
                      "")))))

(define (list-item--initials s)
  (let* ((words (filter (lambda (w) (> (string-length w) 0))
                        (string-split (string-trim (or s "")) " ")))
         (first-ch (lambda (w) (string-upcase (substring w 0 1)))))
    (cond ((null? words) "?")
          ((null? (cdr words)) (first-ch (car words)))
          (else (string-append (first-ch (car words)) (first-ch (car (reverse words))))))))

(defcomponent 'ui/list-item
  "A rich list row: optional unread dot, round AVATAR photo (or square ICON or monogram LETTER — #t derives initials from TITLE), TITLE, optional BADGE in TONE, SUBTITLE, TAGS, and right-aligned META. Works inside define-list-mode! ('item) and ui/list-view."
  '((title string required) (subtitle string optional) (avatar string optional)
    (icon string optional) (letter any optional) (badge string optional)
    (tone string optional) (meta string optional) (tags list optional)
    (unread? boolean optional) (class string optional) (click any optional)
    (lines list optional) (anchor-name string optional))
  '(title "Priya Sharma" subtitle "Staff Engineer · Applied 2d ago" letter #t badge "interview" tone "info" meta "2m" tags ("Remote" "Go") unread? #t)
  (lambda (p)
    (let* ((title (component--get p 'title ""))
           (sub (component--get p 'subtitle #f))
           (avatar (component--get p 'avatar #f))
           (icon (component--get p 'icon #f))
           (letter (component--get p 'letter #f))
           (badge (component--get p 'badge #f))
           (tone (component--get p 'tone ""))
           (meta (component--get p 'meta #f))
           (tags (component--get p 'tags '()))
           (unread? (component--get p 'unread? #f))
           (cls (component--get p 'class ""))
           (media
             (cond ((and (string? avatar) (not (equal? avatar "")))
                    (list (list 'tag "img" 'class "c-item-avatar"
                                'attrs (list (list "src" avatar) (list "alt" "") (list "referrerpolicy" "no-referrer")))))
                   ((and (string? icon) (not (equal? icon "")))
                    (list (list 'tag "img" 'class "c-item-icon"
                                'attrs (list (list "src" icon) (list "alt" "") (list "referrerpolicy" "no-referrer")))))
                   ((eq? letter #t)
                    (list (list 'tag "span" 'class (if (equal? tone "") "c-item-letter" (string-append "c-item-letter " tone))
                                'text (list-item--initials title))))
                   ((and (string? letter) (not (equal? letter "")))
                    (list (list 'tag "span" 'class (if (equal? tone "") "c-item-letter" (string-append "c-item-letter " tone))
                                'text letter)))
                   (else '())))
           (top-line
             (list 'tag "div" 'class "c-item-top"
                   'children
                   (append
                     (list (list 'tag "span" 'class "c-item-title" 'text title))
                     (if (and (string? badge) (not (equal? badge "")))
                         (list (component 'ui/badge (list 'text badge 'class (if (equal? tone "") "c-item-badge" (string-append "c-item-badge " tone)))))
                         '()))))
           (sub-parts
             (append
               (if (and (string? sub) (not (equal? sub "")))
                   (list (list 'tag "span" 'class "c-item-sub" 'text sub))
                   '())
               (map (lambda (t) (list 'tag "span" 'class "c-item-tag" 'text t))
                    (if (list? tags) tags '()))))
           (body
             (list 'tag "div" 'class "c-item-body"
                   'children
                   (if (pair? sub-parts)
                       (list top-line (list 'tag "div" 'class "c-item-bottom" 'children sub-parts))
                       (list top-line)))))
      (append
        (list 'tag "div"
              'class (string-append "c-list-item" (if unread? " c-item-unread" "")
                                    (if (equal? cls "") "" (string-append " " cls)))
              'children
              (append
                (if unread? (list (list 'tag "span" 'class "c-item-dot" 'text "")) '())
                media
                (list body)
                (if (and (string? meta) (not (equal? meta "")))
                    (list (list 'tag "span" 'class "c-item-meta" 'text meta))
                    '())))
        (if (component--has? p 'click) (list 'click (component--get p 'click)) '())
        (if (component--has? p 'lines) (list 'lines (component--get p 'lines)) '())
        (if (component--has? p 'anchor-name) (list 'anchor-name (component--get p 'anchor-name)) '())))))

(defcomponent 'ui/row
  "A selectable list row made from text or styled segments."
  '((tag string optional) (text string optional) (segs list optional) (click any optional)
    (class string optional) (lines list optional) (mark string optional))
  '(segs (("" "name") ("c-dim" "  detail")))
  (lambda (p)
    (append (list 'tag (component--get p 'tag "c-row")
                  'class (string-append "c-row " (component--get p 'class "")))
            (if (component--has? p 'segs) (list 'segs (component--get p 'segs))
                (list 'text (component--get p 'text "")))
            (if (component--has? p 'click) (list 'click (component--get p 'click)) '())
            (if (component--has? p 'lines) (list 'lines (component--get p 'lines)) '())
            (if (component--has? p 'mark) (list 'mark (component--get p 'mark)) '()))))

(defcomponent 'ui/actions
  "A row of clickable actions with keyboard hints. An action is (CLICK LABEL [KEY [CLASS]]); CLASS marks that one action, a tone such as good or bad."
  '((tag string optional) (actions list required) (class string optional))
  '(actions (("refresh" "Refresh" "g") ("add" "Add" "+") ("delete" "Delete" "d" "bad")))
  (lambda (p)
    (list 'tag (component--get p 'tag "c-toolbar")
          'class (string-append "c-actions " (component--get p 'class ""))
          'children
          (map (lambda (action)
                 (list 'tag "c-action"
                       'class (if (and (> (length action) 3) (nth 3 action)) (string-append "c-action " (nth 3 action)) "c-action")
                       'click (car action)
                       'segs
                       (append
                         (if (> (length action) 2)
                             (list (list "c-action-key" (key-symbols (nth 2 action))))
                             '())
                         (list (list "c-action-label" (cadr action))))))
               (component--get p 'actions '())))))

(define (tabs--led-segs label key)
  ;; a led tab's name in lowercase with its key letter drawn as a key inside
  ;; it (keys are case sensitive); a key not in the name leads it
  (let* ((name (string-downcase label))
         (at (and key (string-search key name))))
    (cond ((not key) (list (list "c-tab-label c-action-label" name)))
          (at (filter (lambda (s) (not (equal? (cadr s) "")))
                      (list (list "c-tab-label c-action-label" (substring name 0 at))
                            (list "c-tab-key" key "c-action-key")
                            (list "c-tab-label c-action-label" (substring name (+ at (string-length key)) (string-length name))))))
          (else (list (list "c-tab-key" key "c-action-key")
                      (list "c-tab-label c-action-label" (string-append " " name)))))))

(define (tabs-assign-keys tabs)
  ;; Every tab is (CLICK LABEL [CURRENT? [KEY]]). Keep explicit keys and assign
  ;; a free lowercase letter (word initial, then any letter, then 1-9) to the
  ;; rest; q stays free.
  (let* ((explicit (filter string? (map (lambda (t) (and (> (length t) 3) (nth 3 t))) tabs)))
         (letters-of (lambda (s)
                       (filter (lambda (c) (and (string<=? "a" c) (string<=? c "z")))
                               (map (lambda (i) (substring s i (+ i 1))) (iota (string-length s)))))))
    (let loop ((ts tabs) (taken (cons "q" explicit)) (out '()))
      (if (null? ts)
          (reverse out)
          (let* ((t (car ts))
                 (id (car t))
                 (label (cadr t))
                 (cur? (and (> (length t) 2) (nth 2 t)))
                 (given (and (> (length t) 3) (nth 3 t))))
            (if (string? given)
                (loop (cdr ts) taken (cons (list id label cur? given) out))
                (let* ((down (string-downcase (or label "")))
                       (initials (apply append
                                   (map (lambda (w) (let ((ls (letters-of w))) (if (pair? ls) (list (car ls)) '())))
                                        (string-split down " "))))
                       (choices (append initials (letters-of down) '("1" "2" "3" "4" "5" "6" "7" "8" "9")))
                       (pick (find (lambda (c) (not (member c taken))) choices)))
                  (loop (cdr ts)
                        (if pick (cons pick taken) taken)
                        (cons (if pick (list id label cur? pick) (list id label cur?)) out)))))))))
(public! 'tabs-assign-keys
  "(tabs-assign-keys TABS) — assign a unique lowercase key to every tab in TABS ((CLICK LABEL [CURRENT? [KEY]]) ...) that does not already specify one.")

(defcomponent 'ui/tabs
  "One row of choices over the same view, with the current one marked. A tab is (CLICK LABEL [CURRENT? [KEY]]). As a part of the page the row brings its own keys: a tab's KEY takes it, and the arrows step. For a window header tab bar, call header-tabs!. With LEADER (\"SPC\"), the row starts with that key once, the names draw in lowercase and each KEY is the letter marked inside its name: LEADER KEY takes the tab. PREV and NEXT add clickable left/right step arrows when more than one tab is shown."
  '((tabs list required) (class string optional) (leader string optional) (prev string optional) (next string optional) (arrows boolean optional))
  '(tabs (("history" "history" #t "1") ("job" "job" #f "2")))
  (lambda (p)
    (let* ((leader (component--get p 'leader #f))
           (raw-tabs (component--get p 'tabs '()))
           (tabs (if (string? leader) (tabs-assign-keys raw-tabs) raw-tabs))
           (arrows (component--get p 'arrows #f))
           (prev (or (component--get p 'prev #f) (and arrows "tabs-prev")))
           (next (or (component--get p 'next #f) (and arrows "tabs-next")))
           (multi? (> (length tabs) 1)))
    (list 'tag "c-tabs"
          'class (string-append "c-tabs " (if leader "c-tabs-led " "") (component--get p 'class ""))
          'children
          (append
           (if (and multi? (string? prev))
               (list (list 'tag "c-action-key" 'class "c-tabs-arrow" 'text "←" 'click prev
                           'attrs '(("title" "previous tab"))))
               '())
           (if (and leader (find (lambda (t) (and (> (length t) 3) (nth 3 t))) tabs))
               (list (list 'tag "c-action-key" 'class "c-tabs-leader" 'text leader))
               '())
           (map (lambda (tab)
                  (let ((id (car tab))
                        (label (cadr tab))
                        (current? (and (> (length tab) 2) (nth 2 tab)))
                        (key (and (> (length tab) 3) (nth 3 tab))))
                    (list 'tag "c-tab"
                          'class (if current? "c-tab c-tab-on" "c-tab")
                          'click id
                          'attrs (list (list "current" (if current? "true" "false")))
                          'segs (if leader
                                    (tabs--led-segs label key)
                                    (append (if key (list (list "c-tab-key c-action-key" (key-symbols key))) '())
                                            (list (list "c-tab-label c-action-label" label)))))))
                tabs)
           (if (and multi? (string? next))
               (list (list 'tag "c-action-key" 'class "c-tabs-arrow" 'text "→" 'click next
                           'attrs '(("title" "next tab"))))
               '()))
          ;; in force once the row, or a part that holds it, is named
          'anchor-keymap "tabs-map"
          'anchor-data (list 'tabs tabs)))))

;; The keys of a tabs row: the anchor at point names its tabs, and a key
;; clicks one the way the mouse does
(define (tabs--here)
  (let* ((buf (current-buffer))
         (a (anchor-at buf (buffer-point buf)))
         (d (and a (anchor-data a))))
    (or (and (pair? d) (plist-get d 'tabs)) '())))

(define (tabs--take! tab)
  (let ((buf (current-buffer))
        (id (car tab)))
    (or (run-hook-with-args-until-success 'block-click buf id)
        ;; a tab whose click is a command name runs here when no hook claims it
        (and (string? id) (command-fn id)
             (begin (run-command id) #t)))))

(define (tabs--key! key)
  ;; a key no tab of the row wears is the page's own again: the digits of
  ;; an app's tab bars (tab-bars.scm) reach past a row keyed otherwise
  (let loop ((ts (tabs--here)))
    (cond ((null? ts)
           (let* ((mode (buffer-local-value 'mode-name (current-buffer)))
                  (cmd (and mode (keymap-lookup (mode-keymap mode) key))))
             (if (and (string? cmd) (not (string-prefix? "tabs-key-" cmd)))
                 (run-command cmd)
                 (message (string-append "No tab on " key)))))
          ((and (> (length (car ts)) 3) (equal? (nth 3 (car ts)) key)) (tabs--take! (car ts)))
          (else (loop (cdr ts))))))

(define (tabs--step-list! ts d)
  (let* ((n (length ts))
         (i (let loop ((xs ts) (i 0))
              (cond ((null? xs) 0) ((and (> (length (car xs)) 2) (nth 2 (car xs))) i) (else (loop (cdr xs) (+ i 1)))))))
    (if (= n 0)
        (message "No tabs here")
        (tabs--take! (nth (modulo (+ i d n) n) ts)))))

(define (tabs--step! d) (tabs--step-list! (tabs--here) d))

;; the tabs of the first ui/tabs block in BLOCKS, or '()
(define (tabs--in-blocks blocks)
  (let walk ((bs (if (list? blocks) blocks '())))
    (cond ((null? bs) '())
          ((not (pair? (car bs))) (walk (cdr bs)))
          (else
            (let* ((b (car bs))
                   (d (plist-get b 'anchor-data))
                   (ts (and (pair? d) (symbol? (car d)) (plist-get d 'tabs))))
              (if (pair? ts)
                  ts
                  (let* ((kids (plist-get b 'children))
                         (in-kids (if (list? kids) (walk kids) '())))
                    (if (pair? in-kids) in-kids (walk (cdr bs))))))))))

(define (header-tabs--of buf)
  (if (and (string? buf) (buffer-exists? buf))
      (tabs--in-blocks (buffer-local-value 'header-line-blocks buf))
      '()))

(define (header-tabs--step! d)
  (let ((ts (header-tabs--of (current-buffer))))
    (if (pair? ts)
        (tabs--step-list! ts d)
        (message "No header tabs here"))))

(define (header-tabs--opt opts key default)
  (let loop ((xs opts))
    (cond ((or (null? xs) (null? (cdr xs))) default)
          ((equal? (car xs) key) (cadr xs))
          (else (loop (cddr xs))))))

(define (header-tabs--parse args)
  (let* ((has-cmds? (and (pair? args) (or (string? (car args)) (not (car args)))
                         (pair? (cdr args)) (or (string? (cadr args)) (not (cadr args)))))
         (rest (if has-cmds? (cddr args) args))
         (opts (cond ((null? rest) '())
                     ((and (null? (cdr rest)) (pair? (car rest))) (car rest))
                     (else rest)))
         (next-cmd (or (and has-cmds? (car args))
                       (plist-get opts 'next)
                       "header-tabs-next"))
         (prev-cmd (or (and has-cmds? (cadr args))
                       (plist-get opts 'prev)
                       "header-tabs-prev"))
         (leader (header-tabs--opt opts 'leader "SPC"))
         (arrows (header-tabs--opt opts 'arrows #t)))
    (list next-cmd prev-cmd (plist-get opts 'class) leader arrows)))

(define (header-tabs--leader-allowed? buf leader)
  (and (string? leader)
       (not (editing-state? buf))
       ;; keep a mode's direct non-prefix binding on LEADER (e.g. dired's SPC mark)
       (let* ((pmap (buffer-local-map buf))
              (bound (and pmap (keymap-lookup pmap leader))))
         (not (string? bound)))))

(define (header-tabs--apply-leader-keys! buf)
  (let* ((state (buffer-local-value 'header-tabs-leader-state buf))
         (leader (and (pair? state) (car state)))
         (tabs (if (pair? state) (cadr state) '()))
         (want (if (and (pair? tabs) (header-tabs--leader-allowed? buf leader))
                   (map (lambda (t) (string-append leader " " (nth 3 t)))
                        (filter (lambda (t) (and (> (length t) 3) (string? (nth 3 t)))) tabs))
                   '()))
         (have (or (buffer-local-value 'header-tabs-leader-keys buf) '())))
    (unless (equal? want have)
      (for-each (lambda (seq)
                  (unless (member seq want)
                    (when (equal? (assoc seq (keymap-bindings buf)) (list seq "header-tabs-key"))
                      (local-unset-key* buf seq))))
                have)
      (for-each (lambda (seq)
                  (unless (member seq have)
                    (local-set-key* buf seq "header-tabs-key")))
                want)
      (buffer-set-local! buf 'header-tabs-leader-keys want))))

(define (header-tabs--sync-which-key! buf leader tabs)
  (let* ((want (if (and (string? leader) (pair? tabs))
                   (map (lambda (t) (list (string-append leader " " (nth 3 t)) (cadr t)))
                        (filter (lambda (t) (and (> (length t) 3) (string? (nth 3 t)))) tabs))
                   '()))
         (old-keys (or (buffer-local-value 'header-tabs-wk-keys buf) '()))
         (want-keys (map car want))
         (cur (or (buffer-local-value 'which-key-labels buf) '()))
         (kept (filter (lambda (p) (and (not (member (car p) old-keys))
                                        (not (member (car p) want-keys))))
                       cur))
         (next (append want kept)))
    (unless (equal? next cur)
      (buffer-set-local! buf 'which-key-labels next))
    (unless (equal? want-keys old-keys)
      (buffer-set-local! buf 'header-tabs-wk-keys want-keys))))

(define (header-tabs--take-key! key)
  (let* ((buf (current-buffer))
         (ts (header-tabs--of buf))
         (hit (find (lambda (t) (and (> (length t) 3) (equal? (nth 3 t) key))) ts)))
    (if hit
        (tabs--take! hit)
        (message (string-append "No header tab on " (or key "?"))))))

(define (header-tabs--editing-state-changed buf)
  (when (and (string? buf) (buffer-exists? buf)
             (pair? (buffer-local-value 'header-tabs-leader-state buf)))
    (header-tabs--apply-leader-keys! buf)))

(add-hook! 'editing-state-hook 'header-tabs--editing-state-changed)

;; Put a ui/tabs row in BUF's window header line and wire left/right arrows
;; plus the SPC leader key. Performs every step a tabbed page needs:
;; desktop-skip + header-line-blocks, dashboard--sync! on change, arrow-keys on,
;; anchor-right/anchor-left remaps, local <right>/<left> and SPC <key> bindings,
;; and which-key labels.
(define (header-tabs! buf tabs &rest args)
  (when (and (string? buf) (buffer-exists? buf))
    (let* ((parsed (header-tabs--parse args))
           (next-cmd (car parsed))
           (prev-cmd (cadr parsed))
           (cls (caddr parsed))
           (leader (list-ref parsed 3))
           (arrows (list-ref parsed 4))
           (keyed (if (and (pair? tabs) (string? leader))
                      (tabs-assign-keys tabs)
                      tabs))
           (blocks (if (pair? keyed)
                       (list (component 'ui/tabs
                               (append (if cls (list 'class cls) '())
                                       (if leader (list 'leader leader) '())
                                       (if arrows (list 'prev prev-cmd 'next next-cmd) '())
                                       (list 'tabs keyed))))
                       '())))
      (desktop-skip! buf 'header-line-blocks)
      (desktop-skip! buf 'header-tabs-cmds)
      (desktop-skip! buf 'header-tabs-leader-state)
      (desktop-skip! buf 'header-tabs-leader-keys)
      (desktop-skip! buf 'header-tabs-wk-keys)
      (unless (equal? blocks (or (buffer-local-value 'header-line-blocks buf) '()))
        (buffer-set-local! buf 'header-line-blocks blocks)
        (when (boundp 'dashboard--sync!) (dashboard--sync! buf)))
      (if (pair? keyed)
          (let ((cmds (list next-cmd prev-cmd))
                (lstate (list leader keyed)))
            (unless (buffer-local-value 'arrow-keys buf)
              (buffer-set-local! buf 'arrow-keys #t))
            (local-remap*! buf "anchor-right" next-cmd)
            (local-remap*! buf "anchor-left" prev-cmd)
            (unless (equal? (keymap-lookup buf "<right>") next-cmd)
              (local-set-key* buf "<right>" next-cmd))
            (unless (equal? (keymap-lookup buf "<left>") prev-cmd)
              (local-set-key* buf "<left>" prev-cmd))
            (unless (equal? (buffer-local-value 'header-tabs-cmds buf) cmds)
              (buffer-set-local! buf 'header-tabs-cmds cmds))
            (unless (equal? (buffer-local-value 'header-tabs-leader-state buf) lstate)
              (buffer-set-local! buf 'header-tabs-leader-state lstate))
            (header-tabs--apply-leader-keys! buf)
            (header-tabs--sync-which-key! buf leader keyed))
          (let ((prev (buffer-local-value 'header-tabs-cmds buf)))
            (when (pair? prev)
              (local-remap*! buf "anchor-right" #f)
              (local-remap*! buf "anchor-left" #f)
              (when (equal? (assoc "<right>" (keymap-bindings buf)) (list "<right>" (car prev)))
                (local-unset-key* buf "<right>"))
              (when (equal? (assoc "<left>" (keymap-bindings buf)) (list "<left>" (cadr prev)))
                (local-unset-key* buf "<left>"))
              (buffer-set-local! buf 'header-tabs-cmds #f))
            (when (buffer-local-value 'header-tabs-leader-state buf)
              (buffer-set-local! buf 'header-tabs-leader-state #f))
            (header-tabs--apply-leader-keys! buf)
            (header-tabs--sync-which-key! buf #f '())))
      blocks)))

(domain! 'ui)
(effects! '(write))
(public! 'header-tabs!
  "(header-tabs! BUF TABS [NEXT-CMD PREV-CMD] [OPTS...]) — show TABS as a ui/tabs row in BUF's window header line with clickable ←/→ arrows, sync the header, enable arrow-keys, wire <right>/<left> and anchor-right/anchor-left to NEXT-CMD/PREV-CMD (default header-tabs-next/header-tabs-prev), auto-assign SPC leader keys, bind SPC <key> to header-tabs-key, and publish which-key labels. OPTS accepts 'class, 'leader (default \"SPC\", #f to omit), and 'arrows (default #t); '() clears the header tabs.")
(define-command "header-tabs-next" "Take the next tab of this buffer's header tab bar" (lambda () (header-tabs--step! 1)))
(define-command "header-tabs-prev" "Take the previous tab of this buffer's header tab bar" (lambda () (header-tabs--step! -1)))
(define-command "header-tabs-key" "Take the header tab matching the pressed leader key"
  (lambda ()
    (let ((ks (last-keys)))
      (header-tabs--take-key! (and (pair? ks) (car (reverse ks)))))))

(define-keymap! "tabs-map")
(define-command "tabs-next" "Take the next tab of the row at point" (lambda () (tabs--step! 1)))
(define-command "tabs-prev" "Take the previous tab of the row at point" (lambda () (tabs--step! -1)))
(define-key "tabs-map" "<right>" "tabs-next")
(define-key "tabs-map" "<left>" "tabs-prev")
(for-each (lambda (n)
            (let ((key (number->string n))
                  (command (string-append "tabs-key-" (number->string n))))
              (define-command command (string-append "Take the tab of the row at point keyed " key)
                (lambda () (tabs--key! key)))
              (define-key "tabs-map" key command)))
          '(1 2 3 4 5 6 7 8 9))

(defcomponent 'ui/fold-head
  "A clickable heading with a disclosure caret. ICON (an image url) or LETTER (a tile) leads the title; BADGE follows it, coloured by BADGE-CLASS, then the TAGS."
  '((title string required) (open? boolean required) (click any optional)
    (badge string optional) (badge-class string optional) (icon string optional)
    (letter string optional) (tags list optional))
  '(title "SteelEye" open? #t click "details" badge "B" badge-class "info" letter "S" tags ("Fintech" "Big co"))
  (lambda (p)
    (let ((caret (if (component--get p 'open? #f) "▾" "▸"))
          (rich? (or (component--has? p 'icon) (component--has? p 'letter) (component--has? p 'tags)
                     (component--has? p 'badge-class))))
      (append
        (list 'tag "c-headline" 'class "c-fold-head"
              'attrs (list (list "folded" (if (component--get p 'open? #f) "false" "true"))))
        (if rich?
            ;; a face of its own: drawn as parts, since a seg is text and a logo is not
            (list 'children
                  (append
                    (list (list 'tag "c-caret" 'class "c-caret" 'text caret))
                    (cond ((component--has? p 'icon)
                           (list (list 'tag "img" 'class "c-fold-icon"
                                       'attrs (list (list "src" (component--get p 'icon)) (list "alt" "")
                                                    (list "referrerpolicy" "no-referrer")))))
                          ((component--has? p 'letter)
                           (list (list 'tag "c-fold-letter" 'class "c-fold-letter" 'text (component--get p 'letter))))
                          (else '()))
                    (list (list 'tag "c-fold-title" 'class "c-fold-title" 'text (component--get p 'title "")))
                    (if (component--has? p 'badge)
                        (list (list 'tag "c-badge" 'class (string-append "c-badge c-fold-grade " (component--get p 'badge-class ""))
                                    'text (component--get p 'badge)))
                        '())
                    (map (lambda (t) (list 'tag "c-tag" 'class "c-fold-tag" 'text t))
                         (component--get p 'tags '()))))
            (list 'segs (append
                          (list (list "c-caret" caret)
                                (list "c-fold-title" (component--get p 'title "")))
                          (if (component--has? p 'badge)
                              (list (list "c-fold-badge" (component--get p 'badge))) '()))))
        (if (component--has? p 'click) (list 'click (component--get p 'click)) '())))))

(defcomponent 'ui/card
  "A bordered container with an optional heading and body. A titled card is a fold: its anchor-data carries (fold (TITLE OPEN?)). BADGE, BADGE-CLASS, ICON, LETTER and TAGS dress the heading as ui/fold-head does."
  '((tag string optional) (title string optional) (open? boolean optional) (click any optional)
    (badge string optional) (badge-class string optional) (icon string optional)
    (letter string optional) (tags list optional)
    (body blocks optional) (class string optional)
    (lines list optional) (mark string optional)
    (anchor-name string optional) (anchor-keymap string optional) (anchor-data list optional))
  '(title "A card" open? #t body ((tag "div" text "hello")))
  (lambda (p)
    (append
      (list 'tag (component--get p 'tag "c-card")
            'class (string-append "c-card " (component--get p 'class ""))
            'children
            (append
              (if (component--has? p 'title)
                  (list (component 'ui/fold-head
                          (append (list 'title (component--get p 'title)
                                        'open? (component--get p 'open? #t))
                                  (if (component--has? p 'click)
                                      (list 'click (component--get p 'click)) '())
                                  ;; the head's face: badge, logo or letter, tags
                                  (apply append
                                         (map (lambda (k) (if (component--has? p k) (list k (component--get p k)) '()))
                                              '(badge badge-class icon letter tags))))))
                  '())
              (if (component--get p 'open? #t) (component--get p 'body '()) '())))
      (if (component--has? p 'lines) (list 'lines (component--get p 'lines)) '())
      (if (component--has? p 'mark) (list 'mark (component--get p 'mark)) '())
      ;; the fold is the card's own: f on it folds and unfolds by its title
      (if (component--has? p 'title)
          (list 'anchor-data (append (list 'fold (list (component--get p 'title) (component--get p 'open? #t)))
                                     (component--get p 'anchor-data '())))
          '()))))

(defcomponent 'ui/kv
  "Key/value pairs for compact detail and audit views."
  '((pairs list required))
  '(pairs (("package" "components") ("effect" "pure")))
  (lambda (p)
    (list 'tag "c-properties" 'class "c-kv"
          'children
          (map (lambda (pair)
                 (list 'tag "c-field" 'class "c-kv-row"
                       'attrs (list (list "name" (car pair)))
                       'children (list
                         (list 'tag "c-label" 'class "c-kv-key" 'text (car pair))
                         (list 'tag "c-value" 'class "c-kv-value" 'text (cadr pair)))))
               (component--get p 'pairs '())))))

;;; --- living gallery ----------------------------------------------------------

(defcomponent 'ui/table
  "A table: column titles over rows of cells. A column is (TITLE) or (TITLE right); a cell is text, (TEXT CLASS), or a block plist. A row is a list of cells or a plist ('cells ... ['class ...] ['click ...] ['lines ...] ['mark ...]). EMPTY shows a ui/empty row when ROWS is empty."
  '((columns list required) (rows list required) (class string optional) (empty string optional))
  '(columns (("workflow") ("runs" right) ("state")) rows (("triage" "12" ("ok" "good")) ("todos" "9" ("failing" "bad"))))
  (lambda (p)
    (let* ((cols (component--get p 'columns '()))
           (rows (component--get p 'rows '()))
           (empty (component--get p 'empty #f))
           (align (lambda (col) (if (member 'right col) " c-num" "")))
           (cell (lambda (col c)
                   (if (and (pair? c) (eq? (car c) 'tag))
                       (list 'tag "c-td" 'class (string-append "c-td" (align col)) 'children (list c))
                       (let ((text (if (pair? c) (car c) c))
                             (class (if (and (pair? c) (pair? (cdr c))) (string-append " " (cadr c)) "")))
                         (list 'tag "c-td" 'class (string-append "c-td" (align col) class) 'text (or text ""))))))
           (head (list 'tag "c-tr" 'class "c-tr c-thead"
                       'children (map (lambda (col) (list 'tag "c-th" 'class (string-append "c-th" (align col))
                                                          'text (car col)))
                                      cols)))
           (body (if (and (null? rows) (string? empty))
                     (list (component 'ui/empty (list 'text empty)))
                     (map (lambda (row)
                            (let* ((plist? (and (pair? row) (symbol? (car row))))
                                   (cells (if plist? (or (plist-get row 'cells) '()) row))
                                   (rcls (if plist? (plist-get row 'class) #f))
                                   (click (if plist? (plist-get row 'click) #f))
                                   (lines (if plist? (plist-get row 'lines) #f))
                                   (mark (if plist? (plist-get row 'mark) #f)))
                              (append
                                (list 'tag "c-tr" 'class (if rcls (string-append "c-tr " rcls) "c-tr")
                                      'children (let loop ((cs cols) (xs cells) (out '()))
                                                  (if (or (null? cs) (null? xs)) (reverse out)
                                                      (loop (cdr cs) (cdr xs) (cons (cell (car cs) (car xs)) out)))))
                                (if click (list 'click click) '())
                                (if lines (list 'lines lines) '())
                                (if mark (list 'mark mark) '()))))
                          rows))))
      (list 'tag "c-table" 'class (string-append "c-table " (component--get p 'class ""))
            'children (cons head body)))))

(defcomponent 'ui/stat
  "One number with its label and a line under it. CLASS good, warn or bad colours the number."
  '((label string required) (value string required) (sub string optional) (class string optional))
  '(label "model p50" value "154ms" sub "p95 256ms" class "good")
  (lambda (p)
    (list 'tag "c-stat" 'class (string-append "c-stat " (component--get p 'class ""))
          'children (append (list (list 'tag "c-label" 'class "c-stat-label" 'text (component--get p 'label ""))
                                  (list 'tag "c-value" 'class "c-stat-value" 'text (component--get p 'value "")))
                            (if (component--has? p 'sub)
                                (list (list 'tag "c-text" 'class "c-stat-sub" 'text (component--get p 'sub)))
                                '())))))

(defcomponent 'ui/stats
  "A row of ui/stat tiles that wraps on a narrow window. STATS is a list of ui/stat props."
  '((stats list required) (class string optional))
  '(stats ((label "calls" value "398") (label "p50" value "154ms" class "good")))
  (lambda (p)
    (list 'tag "c-stats" 'class (string-append "c-stats " (component--get p 'class ""))
          'children (map (lambda (s) (component 'ui/stat s)) (component--get p 'stats '())))))

(defcomponent 'ui/keys-bar
  "The keymap a list-mode buffer carries: folded, `? more` and the main keys on at most two lines; expanded, a card with the main keys, then the view keys on a line of their own, and `? all N`; with all, the whole map as a grid per keymap after them, and `? fewer`."
  '((main list required) (view list optional) (grids list optional) (expanded boolean optional) (all boolean optional))
  '(main (("RET" "visit") ("m" "mark") ("q" "quit"))
    grids (("dired" (("RET" "dired-find-file") ("m" "dired-mark")))))
  (lambda (p)
    (let* ((all (component--get p 'all #f))
           (expanded (or all (component--get p 'expanded #f)))
           (grids (if all (component--get p 'grids '()) '()))
           (main (component--get p 'main '()))
           (view (component--get p 'view '()))
           (keys (lambda (ks) (component 'ui/keymap (list 'keys ks 'tag "c-key-hints" 'class "keys-main"))))
           (word (cond (all "fewer") (expanded "all") (else "more")))
           (more (list 'tag "c-keys-more" 'class "keys-more"
                       'click "list-keys-toggle"
                       'attrs (list (list "title" (cond (all "fewer keys") (expanded "every key") (else "more keys"))))
                       'segs (list (list "c-keymap-key c-action-key" "?" "c-action-key")
                                   (list "keys-more-word" word))))
           (line (lambda (cls kids) (list 'tag "c-keys-line" 'class cls 'children kids)))
           (grid (lambda (g)
                   (list 'tag "c-keys" 'class "c-keys"
                         'children
                         (cons (list 'tag "c-keys-head" 'class "c-keys-head"
                                     'segs (list (list "name" (car g))
                                                 (list "count" (number->string (length (cadr g))))))
                               (map (lambda (r)
                                      (list 'tag "c-binding" 'class "c-binding"
                                            'segs (list (list "c-keymap-key c-action-key" (key-symbols (car r)) "c-action-key")
                                                        (list "do" (cadr r)))))
                                    (cadr g)))))))
      (list 'tag "c-keys-bar"
            'class (string-append "c-keys-bar" (cond (all " expanded all") (expanded " expanded") (else " compact")))
            'children
            (append
              (cond
                ;; folded: ? first, so the clamp to two lines never hides it
                ((not expanded) (list (line "keys-line" (list more (keys main)))))
                ((null? view) (list (line "keys-line" (list (keys main) more))))
                (else (list (line "keys-line" (list (keys main)))
                            (line "keys-line keys-view" (list (keys view) more)))))
              ;; the whole map: not what to do now, but all that can be done
              (map grid grids))))))

(defcomponent 'ui/keymap
  "The keys in force and what each one does."
  '((keys list required) (tag string optional) (class string optional))
  '(keys (("g" "revert-buffer") ("q" "quit-window" "Close the window")))
  (lambda (p)
    (list 'tag (component--get p 'tag "c-key-hints")
          'class (string-append "c-keymap " (component--get p 'class ""))
          'children
          (map (lambda (k)
                 (list 'tag "c-row" 'class "c-keymap-row"
                       'segs
                       (append
                         (list (list "c-keymap-key c-action-key" (key-symbols (car k)) "c-action-key")
                               (list "c-keymap-cmd" (cadr k)))
                         (if (> (length k) 2)
                             (list (list "c-keymap-doc" (nth 2 k)))
                             '()))))
               (component--get p 'keys '())))))

(defcomponent 'ui/group
  "A labelled grouping of related blocks."
  '((title string optional) (body blocks optional) (tag string optional) (class string optional))
  '(title "Motion" body ((tag "c-text" text "n and p move by one row.")))
  (lambda (p)
    (list 'tag (component--get p 'tag "c-group")
          'class (string-append "c-group " (component--get p 'class ""))
          'attrs (if (component--has? p 'title)
                     (list (list "label" (component--get p 'title "")))
                     '())
          'children
          (append
            (if (component--has? p 'title)
                (list (component 'ui/section
                        (list 'title (component--get p 'title "") 'level 3)))
                '())
            (component--get p 'body '())))))

;; Reading views: a page of prose, not rows. Each takes TEXT or SEGS, where a
;; seg's class may be c-strong, c-dim, c-sep or a tone: c-good, c-warn,
;; c-bad, c-info.
(define (component--content p)
  (if (component--has? p 'segs) (list 'segs (component--get p 'segs))
      (list 'text (component--get p 'text ""))))

(define (component--click p)
  (if (component--has? p 'click) (list 'click (component--get p 'click)) '()))

(defcomponent 'ui/page
  "A page of reading: its blocks in a padded column of comfortable width."
  '((body blocks optional))
  '(body ((tag "c-prose" class "c-prose" text "A paragraph.")))
  (lambda (p) (list 'tag "c-page" 'class "c-page" 'children (component--get p 'body '()))))

(defcomponent 'ui/title
  "A page title in large serif type, with an optional status badge beside it. LEVEL 2 is a smaller one."
  '((text string optional) (segs list optional) (badge string optional) (tone string optional)
    (level number optional) (click any optional))
  '(text "Backend Engineer at Thine" badge "new" tone "info")
  (lambda (p)
    (append
      (list 'tag "c-title"
            'class (string-append "c-title c-title-" (number->string (component--get p 'level 1)))
            'children (append (list (append (list 'tag "c-headline" 'class "c-title-text") (component--content p)))
                              (if (component--has? p 'badge)
                                  (list (component 'ui/badge (list 'text (component--get p 'badge)
                                                                   'class (component--get p 'tone ""))))
                                  '())))
      (component--click p))))

(defcomponent 'ui/person-head
  "The head of a person's page: their photo round to the left of the lines it heads. TITLE, when there is one, is a line above the name, with BADGE in TONE beside it and TITLE-CLICK on it; then the name in large serif type. AFTER is segs drawn small after the name; BELOW is segs on a quiet line under it, such as their stars; CLICK opens their page."
  '((name string required) (avatar string optional) (after list optional) (below list optional) (click any optional)
    (title string optional) (badge string optional) (tone string optional) (title-click any optional))
  '(name "Kunal Roy Choudhury" avatar "https://github.com/octocat.png" title "Backend Engineer at Thine" badge "accepted → applied" tone "info")
  (lambda (p)
    (let* ((src (component--get p 'avatar ""))
           (top (if (equal? (component--get p 'title "") "")
                    '()
                    (list (component 'ui/title (append (list 'text (component--get p 'title))
                                                       (if (component--has? p 'badge) (list 'badge (component--get p 'badge) 'tone (component--get p 'tone "")) '())
                                                       (if (component--has? p 'title-click) (list 'click (component--get p 'title-click)) '()))))))
           (name (component 'ui/title (append (list 'level 1
                                                    'segs (cons (list "" (component--get p 'name ""))
                                                                (component--get p 'after '())))
                                              (if (component--has? p 'click) (list 'click (component--get p 'click)) '()))))
           (below (if (null? (component--get p 'below '())) '() (list (component 'ui/meta (list 'segs (component--get p 'below))))))
           (lines (list 'tag "c-person-lines" 'class "c-person-lines" 'children (append top (list name) below))))
      (if (equal? src "")
          (list 'tag "c-person-head" 'class "c-person-head" 'children (list lines))
          (list 'tag "c-person-head" 'class "c-person-head"
                'children (list (list 'tag "img" 'class "c-person-avatar"
                                      'attrs (list (list "src" src) (list "alt" "") (list "referrerpolicy" "no-referrer")))
                                lines))))))

(defcomponent 'ui/meta
  "A quiet line of facts under a title: dim, small, its items apart by dots."
  '((segs list required))
  '(segs (("" "applied") ("c-sep" " · ") ("c-warn" "potential") ("c-sep" " · ") ("" "2 days ago")))
  (lambda (p) (list 'tag "c-meta" 'class "c-meta" 'segs (component--get p 'segs))))

(defcomponent 'ui/prose
  "A paragraph of reading text."
  '((text string optional) (segs list optional) (click any optional))
  '(segs (("c-strong" "Verdict ") ("" "clears the bar.")))
  (lambda (p) (append (list 'tag "c-prose" 'class "c-prose") (component--content p) (component--click p))))

(defcomponent 'ui/bullet
  "One bulleted line of reading text; the bullet hangs, the text wraps under itself."
  '((text string optional) (segs list optional) (click any optional))
  '(text "No Kubernetes evidence on the CV")
  (lambda (p) (append (list 'tag "c-bullet" 'class "c-bullet") (component--content p) (component--click p))))

(defcomponent 'ui/callout
  "A box set apart from the page, with a small label: TONE note for an aside, paper for a letter."
  '((label string optional) (tone string optional) (body blocks optional) (tag string optional))
  '(label "Internal note" tone "note" body ((tag "c-prose" class "c-prose" text "Not sent.")))
  (lambda (p)
    (list 'tag (component--get p 'tag "c-callout")
          'class (string-append "c-callout c-callout-" (component--get p 'tone "note"))
          'children (append (if (component--has? p 'label)
                                (list (list 'tag "c-label" 'class "c-callout-label" 'text (component--get p 'label)))
                                '())
                            (component--get p 'body '())))))

(defcomponent 'ui/quote
  "Quoted text that keeps its own line breaks."
  '((text string required))
  '(text "first line\nsecond line")
  (lambda (p) (list 'tag "c-quote" 'class "c-quote" 'text (component--get p 'text))))

(defcomponent 'ui/audio
  "A sound file to play: its title over a player. PATH is the file on disk."
  '((path string required "the sound file, a full path") (title string optional "one line above the player; the file name when it is missing") (sub string optional "a dim line under the title"))
  '(path "/tmp/take.wav" title "Take 2" sub "48 kHz · EQ")
  (lambda (p)
    (let ((path (component--get p 'path)))
      (list 'tag "c-audio" 'class "c-audio"
            'children (append
                        (list (list 'tag "c-prose" 'class "c-prose" 'text (component--get p 'title (file-name-nondirectory path))))
                        (if (component--has? p 'sub)
                            (list (list 'tag "c-meta" 'class "c-meta" 'segs (list (list "" (component--get p 'sub)))))
                            '())
                        (list (list 'tag "audio" 'class "c-audio-player" 'file path
                                    'attrs (list (list "controls" "") (list "preload" "metadata")))))))))

(defcomponent 'ui/video
  "A short video or looping animation: its title over a player. PATH is the file on disk."
  '((path string required "the video file, a full path")
    (title string optional "one line above the player; the file name when it is missing")
    (sub string optional "a dim line under the title")
    (loop boolean optional "loop continuously as a muted animation (autoplay, loop, muted, playsinline)")
    (controls boolean optional "show player controls; defaults to #t"))
  '(path "/tmp/demo.webm" title "Splitting panes" sub "C-x 3 · s-arrows · C-x 0" loop #t)
  (lambda (p)
    (let* ((path (component--get p 'path))
           (loop? (component--get p 'loop #f))
           (controls? (component--get p 'controls #t))
           (attrs (append
                    (if controls? (list (list "controls" "")) '())
                    (if loop?
                        (list (list "autoplay" "") (list "loop" "") (list "muted" ""))
                        '())
                    (list (list "playsinline" "") (list "preload" "metadata")))))
      (list 'tag "c-video" 'class "c-video"
            'children (append
                        (list (list 'tag "c-header" 'class "c-video-head"
                                    'children (append
                                                (list (list 'tag "c-headline" 'class "c-video-title"
                                                            'text (component--get p 'title (file-name-nondirectory path))))
                                                (if (component--has? p 'sub)
                                                    (list (list 'tag "c-hint" 'class "c-video-sub"
                                                                'text (component--get p 'sub)))
                                                    '()))))
                        (list (list 'tag "video" 'class "c-video-player" 'file path 'attrs attrs)))))))

(defcomponent 'ui/chips
  "A wrapping row of short tags."
  '((items list required))
  '(items ("backend" "fullstack" "startup"))
  (lambda (p)
    (list 'tag "c-chips" 'class "c-chips"
          'children (map (lambda (t) (component 'ui/badge (list 'text t))) (component--get p 'items)))))

(defcomponent 'ui/chart
  "A line, area, bar or scatter chart of up to eight series, drawn in the theme's colours."
  '((kind string optional "line (the default), area, bar or scatter")
    (series list required "((NAME (Y ...)) ...); a point may be (X Y) to set its x")
    (categories list optional "the x labels, as strings, one for each Y; bars need them")
    (title string optional "one line above the chart")
    (x-label string optional "what the x axis counts")
    (y-label string optional "what the y axis counts, with its unit")
    (y-zero boolean optional "start the y axis at 0; bars and areas always do"))
  '(kind "bar" title "Emergent SDE-2 pipeline" y-label "candidates"
    categories ("sourced" "applied" "shortlisted" "interviewing" "offer")
    series (("this month" (42 18 9 4 1)) ("last month" (35 12 6 3 0))))
  ;; chart-block comes from the chart package, which can load after this
  ;; file; it is looked up when a chart draws, not when this file loads.
  (lambda (p)
    (if (not (boundp 'chart-block))
        (component 'ui/empty '(text "charts need the chart package"))
        (chart-block (list 'type (component--get p 'kind "line")
                           'series (component--get p 'series)
                           'categories (component--get p 'categories #f)
                           'title (component--get p 'title #f)
                           'x-label (component--get p 'x-label #f)
                           'y-label (component--get p 'y-label #f)
                           'y-zero (component--get p 'y-zero #f))))))

;; each one's imenu entry: a heading, group or card by its title, a callout by
;; its label, a person's head by who they are and their role
(for-each (lambda (r) (component-imenu! (car r) (cadr r)))
  (list (list 'ui/section (lambda (p) (component--get p 'title #f)))
        (list 'ui/group (lambda (p) (component--get p 'title #f)))
        (list 'ui/card (lambda (p) (component--get p 'title #f)))
        (list 'ui/callout (lambda (p) (component--get p 'label #f)))
        (list 'ui/person-head
              (lambda (p) (let ((title (component--get p 'title "")))
                            (string-append (component--get p 'name "")
                                           (if (equal? title "") "" (string-append " · " title))))))))

;; the ones whose props are plain data, so a chat reply may draw them
(when (boundp 'define-element!)
  (for-each (lambda (e) (define-element! (component--tag-name (car e)))) *components*))

(for-each component-chat! '(ui/badge ui/kv ui/table ui/stat ui/stats ui/quote ui/audio ui/video ui/chips))
(component-chat! 'ui/chart)

(define *component-gallery-buffer* "*Components*")

(define (component-gallery-blocks)
  (fold (lambda (acc e)
          (let ((qualified (car e)) (example (nth 2 e)))
            (append acc
              (list (component 'ui/section (list 'title qualified))
                    (component 'ui/card
                      (list 'open? #t
                            'body (list
                                    (component qualified example)
                                    (component 'ui/kv
                                      (list 'pairs
                                        (list (list "props" (value->string (nth 1 e)))
                                              (list "example" (value->string example))))))))))))
        '() (reverse *components*)))

(mode-icon! "component-gallery-mode" "")

(define-mode "component-gallery-mode"
  (lambda ()
    (let ((buf (current-buffer)))
      (buffer-set-read-only! buf #t)
      (buffer-set-local! buf 'render-mode "blocks")
      (buffer-set-local! buf 'render-blocks (component-gallery-blocks)))))
(mode-keys! "component-gallery-mode" '(("q" "quit-window")))

(mode-doc! "component-gallery-mode"
  "Every registered block-mode UI component, rendered from its declared example.")

(define-command "component-gallery" "Show every registered UI component and its props"
  (lambda ()
    (buffer-create *component-gallery-buffer*)
    (switch-to-buffer! *component-gallery-buffer*)
    (buffer-set-read-only! *component-gallery-buffer* #f)
    (buffer-delete-range! *component-gallery-buffer* 0 (buffer-size *component-gallery-buffer*))
    (buffer-append! *component-gallery-buffer* "UI component gallery\n")
    (set-mode! "component-gallery-mode")))

(define-command "apropos-components" "Search UI components by words"
  (lambda ()
    (minibuffer-read "Components (words): " (history-items 'apropos-components)
      (lambda (query)
        (history-push! 'apropos-components query)
        (apropos-page query (list 'kind 'component))))))

;;; --- click routing -----------------------------------------------------------
;;; The primitive (block-on-click!) holds ONE handler for the whole editor.
;;; This registry fans it out: each blocks mode registers a named handler,
;;; and a handler returns #t when the click was its own.  Registration by
;;; name replaces the old handler, so a package reload does not stack
;;; duplicates.

(define (block-click-dispatch! buf id)
  (cond ((run-hook-with-args-until-success 'block-click buf id) #t)
        ((and (string? id) (command-fn id))
         (if (equal? (current-buffer) buf)
             (run-command id)
             (with-current-buffer buf (lambda () (run-command id))))
         #t)
        (else #f)))

(block-on-click! (lambda (buf id) (block-click-dispatch! buf id)))

(define-style! 'components "
.c-section { font-family: var(--font-mono); font-size: .85em; font-weight: 600; letter-spacing: .08em; text-transform: uppercase; color: var(--dim-fg); padding: 12px 2px 6px; border-bottom: 1px solid var(--border-bg); }
.c-card { margin: 0 0 10px; border: 1px solid var(--border-bg); border-radius: 0; overflow: hidden; }
.c-card > :not(.c-fold-head) { margin-left: 10px; margin-right: 10px; }
.c-fold-head { display: flex; gap: 8px; padding: 6px 10px; background: var(--hl-line-bg); cursor: pointer; font-family: var(--font-mono); }
.c-fold-head > .c-caret, .c-fold-head > .c-fold-title, .c-fold-head > .c-badge, .c-fold-head > .c-fold-tag, .c-fold-head > .c-fold-letter { align-self: center; }
.c-fold-head > .c-fold-title { font-weight: 600; }
.c-fold-icon { width: 18px; height: 18px; flex: none; align-self: center; object-fit: contain; border-radius: 2px; background: var(--default-bg); }
.c-fold-letter { width: 18px; height: 18px; flex: none; display: inline-grid; place-items: center; border-radius: 2px; background: var(--accent-fg); color: var(--default-bg); font-size: 10px; font-weight: 700; }
/* on the head's tinted ground a badge needs its own: paper, a rule, ink */
.c-fold-head > .c-fold-grade { font-family: var(--font-mono); font-size: .8em; font-weight: 700; line-height: 1.5; letter-spacing: .04em; padding: 0 6px; color: var(--default-fg); background: var(--default-bg); border: 1px solid var(--dim-fg); }
.c-fold-head > .c-fold-grade.good { color: var(--ok-fg); border-color: var(--ok-fg); }
.c-fold-head > .c-fold-grade.info { color: var(--accent-fg); border-color: var(--accent-fg); }
.c-fold-tag { font-size: .8em; line-height: 1.5; color: var(--default-fg); background: var(--default-bg); border: 1px solid var(--border-bg); padding: 0 6px; }
.c-caret, .c-dim, .c-kv-key { color: var(--dim-fg); }
.c-row { padding: 4px 10px; font-family: var(--font-mono); }
.c-list-item { display: flex; align-items: center; gap: 10px; padding: 7px 10px; font-family: var(--font-sans); font-size: calc(var(--list-size, 13px) * var(--text-scale-factor, 1)); cursor: pointer; min-width: 0; }
.c-list-item.selected { background: var(--hl-line-bg); }
.c-item-dot { width: 7px; height: 7px; border-radius: 50%; flex: none; background: var(--accent-fg); }
.c-item-avatar { width: 32px; height: 32px; border-radius: 50%; flex: none; object-fit: cover; background: var(--hl-line-bg); }
.c-item-icon { width: 28px; height: 28px; border-radius: 6px; flex: none; object-fit: contain; background: var(--hl-line-bg); }
.c-item-letter { width: 32px; height: 32px; border-radius: 50%; flex: none; display: inline-grid; place-items: center; font-size: 12px; font-weight: 600; letter-spacing: .02em; background: color-mix(in srgb, var(--accent-fg) 18%, var(--hl-line-bg)); color: var(--accent-fg); }
.c-item-letter.good { background: color-mix(in srgb, var(--ok-fg, #2e8b57) 18%, var(--hl-line-bg)); color: var(--ok-fg, #2e8b57); }
.c-item-letter.warn { background: color-mix(in srgb, var(--warn-fg, #b8860b) 18%, var(--hl-line-bg)); color: var(--warn-fg, #b8860b); }
.c-item-letter.bad { background: color-mix(in srgb, var(--alert-fg, #d13b32) 18%, var(--hl-line-bg)); color: var(--alert-fg, #d13b32); }
.c-item-body { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px; }
.c-item-top { display: flex; align-items: center; gap: 6px; min-width: 0; }
.c-item-title { font-weight: 500; color: var(--fg); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.c-item-unread .c-item-title { font-weight: 700; }
.c-item-badge { flex: none; border-radius: 999px; font-size: .75em; padding: 1px 7px; }
.c-item-badge.good { color: var(--ok-fg, #2e8b57); }
.c-item-badge.warn { color: var(--warn-fg, #b8860b); }
.c-item-badge.bad { color: var(--alert-fg, #d13b32); }
.c-item-badge.info { color: var(--accent-fg); }
.c-item-bottom { display: flex; align-items: center; gap: 6px; min-width: 0; }
.c-item-sub { font-size: .88em; color: var(--dim-fg); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
.c-item-tag { flex: none; font-size: .74em; color: var(--dim-fg); background: var(--hl-line-bg); padding: 0 5px; border-radius: 3px; }
.c-item-meta { flex: none; margin-left: auto; font-family: var(--font-mono); font-size: .8em; color: var(--dim-fg); font-variant-numeric: tabular-nums; white-space: nowrap; }
.c-row.current { background: var(--hl-line-bg); }
.c-actions { display: flex; flex-wrap: wrap; gap: 6px; padding: 4px 0 12px; }
.c-tabs { display: flex; flex-wrap: nowrap; gap: 2px; padding: 6px 0 0; margin: 0 0 10px; border-bottom: 1px solid var(--border-bg); overflow-x: auto; scrollbar-width: none; }
.c-tabs::-webkit-scrollbar { display: none; }
.c-tabs > .c-tab { flex: none; white-space: nowrap; }
/* a count on a tab is a small pill after its name */
.c-tab .c-badge { border-radius: 999px; padding: 0 6px; font-size: .78em; line-height: 1.5; font-variant-numeric: tabular-nums; }
.c-tab-on .c-badge { background: var(--accent-fg); color: var(--default-bg); }
.c-tab { display: inline-flex; gap: 6px; align-items: center; padding: 3px 10px; border: 1px solid transparent; border-bottom: none; border-radius: 0; cursor: pointer; font-family: var(--font-mono); font-size: .85em; color: var(--dim-fg); }
.c-tab:hover { background: var(--hl-line-bg); color: var(--fg); }
.c-tab-on { color: var(--fg); border-color: var(--border-bg); background: var(--hl-line-bg); }
.c-tab-key { color: var(--accent-fg); font-weight: 600; }
.c-tabs-led { align-items: center; }
.c-tabs-led .c-tab { gap: 0; }
.c-tabs-led .c-tabs-leader { margin-right: 4px; }
.c-tabs-arrow { padding: 3px 5px; cursor: pointer; align-self: center; color: var(--dim-fg); user-select: none; }
.c-tabs-arrow:hover { color: var(--fg); background: var(--hl-line-bg); }
.c-tab-pick { color: var(--fg); outline: 1px solid var(--accent-fg); outline-offset: -1px; }
.c-action { display: inline-flex; gap: 6px; align-items: center; padding: 4px 8px; border: 1px solid var(--border-bg); border-radius: 0; cursor: pointer; font-family: var(--font-mono); font-size: .85em; }
.c-action:hover { background: var(--hl-line-bg); border-color: var(--dim-fg); }
.c-action-key { color: var(--accent-fg); font-weight: 600; }
.c-action-label { color: var(--fg); }
.c-empty { padding: 12px; color: var(--dim-fg); font-family: var(--font-mono); }
.c-badge { display: inline-block; border-radius: 0; padding: 1px 7px; background: var(--hl-line-bg); font-size: .77em; }
.c-kv { padding: 7px 10px; font-family: var(--font-mono); font-size: .85em; }
.c-kv-row { display: grid; grid-template-columns: minmax(8ch, .35fr) 1fr; gap: 10px; }
.c-group { display: block; margin: 0 0 10px; }
c-header.c-group { padding: 10px 14px; }
.c-table { display: table; width: 100%; border-collapse: collapse; font-family: var(--font-mono); font-size: .85em; }
.c-table > .c-empty { display: table-caption; caption-side: bottom; }
.c-tr { display: table-row; }
.c-th, .c-td { display: table-cell; padding: 3px 10px; white-space: nowrap; border-bottom: 1px solid var(--border-bg); }
.c-th { color: var(--dim-fg); font-weight: 600; text-transform: uppercase; letter-spacing: .06em; font-size: .77em; }
.c-num { text-align: right; font-variant-numeric: tabular-nums; }
.c-td.good, .c-stat.good .c-stat-value { color: var(--success-fg, #2e8b57); }
.c-td.warn, .c-stat.warn .c-stat-value { color: var(--warning-fg, #b8860b); }
.c-td.bad, .c-stat.bad .c-stat-value { color: var(--alert-fg, #d13b32); font-weight: 600; }
.c-stats { display: flex; flex-wrap: wrap; gap: 8px; padding: 8px 0; }
.c-stat { display: flex; flex-direction: column; min-width: 11ch; padding: 6px 10px; border: 1px solid var(--border-bg); font-family: var(--font-mono); }
.c-stat-label { color: var(--dim-fg); font-size: .77em; text-transform: uppercase; letter-spacing: .06em; }
.c-stat-value { font-size: 1.4em; font-weight: 600; font-variant-numeric: tabular-nums; }
.c-stat-sub { color: var(--dim-fg); font-size: .77em; }
.c-keymap { display: flex; flex-wrap: wrap; gap: var(--s4) var(--s9); padding: 5px 12px; font-family: var(--font-mono); font-size: var(--fs-meta); line-height: 1.35; white-space: normal; color: var(--text-faint); }
.c-keymap-row { display: inline-flex; align-items: baseline; gap: var(--s4); min-width: 0; max-width: 100%; white-space: nowrap; }
/* the key is a c-action-key (layouts.ex): one element, one colour */
.c-keymap-key { display: inline-block; flex: none; font-size: var(--fs-meta); line-height: 1.2; }
.c-keymap-cmd { color: var(--text-faint); }
.c-keymap-doc { color: var(--text-dim); }
/* reading views: sizes in em, so a buffer's text scale carries them */
.c-page { padding: 10px 14px 32px; max-width: 88ch; font-family: var(--font-sans); line-height: 1.55; color: var(--default-fg); }
.c-page .c-table { font-family: var(--font-sans); font-size: .95em; margin: .3em 0 .9em; }
.c-page .c-th, .c-page .c-td { white-space: normal; padding: .45em .8em; vertical-align: top; }
.c-page .c-th { font-size: .75em; }
.c-title { display: flex; align-items: center; flex-wrap: wrap; gap: .35em .6em; margin: .3em 0 .15em; }
/* the status beside a title is a small pill, not a block */
.c-title > .c-badge { border-radius: 999px; padding: 1px 10px; font-size: .75em; font-weight: 600; letter-spacing: .02em; line-height: 1.5; white-space: nowrap; }
/* a page's top part is where it opens: it is never shaded as the part point is in */
.c-title.anchor-current.anchor-top { background-image: none; }
.c-title.current { background: none; }
.c-title-text { font-family: var(--font-serif, ui-serif, Georgia, serif); font-weight: 700; line-height: 1.2; color: var(--default-fg); }
.c-title-1 .c-title-text { font-size: 1.7em; }
.c-title-2 .c-title-text { font-size: 1.1em; }
.c-person-head { display: flex; gap: 14px; align-items: center; margin: .2em 0 .3em; }
.c-person-lines { display: flex; flex-direction: column; gap: .15em; min-width: 0; }
.c-person-lines > .c-title, .c-person-lines > .c-meta { margin: 0; }
.c-person-avatar { width: 64px; height: 64px; flex: none; border-radius: 50%; object-fit: cover; background: var(--hl-line-bg); }
.c-meta { font-family: var(--font-sans); font-size: .88em; line-height: 1.5; color: var(--dim-fg); margin: .15em 0 .5em; }
.c-prose { font-family: var(--font-sans); line-height: 1.6; margin: .15em 0 .7em; max-width: 75ch; }
.c-lines { white-space: pre-line; }
.c-bullet { font-family: var(--font-sans); line-height: 1.6; margin: 0 0 .25em; padding-left: 1.3em; text-indent: -1.3em; max-width: 80ch; }
.c-bullet::before { content: '•'; display: inline-block; width: 1.3em; text-indent: 0; color: var(--accent-fg); }
.c-prose.current, .c-bullet.current, .c-meta.current, .c-title.current { background: var(--hl-line-bg); }
.c-callout { margin: .6em 0 1em; padding: .9em 1.2em; border-left: 3px solid var(--border-bg); background: var(--hl-line-bg); }
.c-callout-label { font-family: var(--font-mono); font-size: .77em; font-weight: 600; letter-spacing: .08em; text-transform: uppercase; color: var(--dim-fg); margin-bottom: .5em; }
.c-callout-note { background: color-mix(in srgb, var(--warn-fg) 9%, transparent); border-left-color: var(--warn-fg); }
.c-callout-note .c-callout-label { color: var(--warn-fg); }
.c-callout-paper { border: 1px solid var(--border-bg); font-family: var(--font-serif, ui-serif, Georgia, serif); font-size: 1.08em; padding: 1.3em 1.6em; }
.c-callout-paper .c-prose, .c-callout-paper .c-bullet { font-family: inherit; max-width: none; }
.c-quote { border-left: 2px solid var(--accent-fg); padding: .15em .8em; margin: .3em 0 .7em; white-space: pre-wrap; line-height: 1.55; }
.c-chips { display: flex; flex-wrap: wrap; gap: 4px; margin: .3em 0 .5em; }
.c-strong { font-weight: 700; color: var(--default-fg); }
.c-sep { color: var(--border-bg); }
.c-good { color: var(--ok-fg); font-weight: 600; }
.c-warn { color: var(--warn-fg); font-weight: 600; }
.c-bad { color: var(--alert-fg); font-weight: 600; }
.c-info { color: var(--accent-fg); font-weight: 600; }
.c-badge.good { color: var(--ok-fg); background: color-mix(in srgb, var(--ok-fg) 16%, transparent); }
.c-badge.warn { color: var(--warn-fg); background: color-mix(in srgb, var(--warn-fg) 16%, transparent); }
.c-badge.bad { color: var(--alert-fg); background: color-mix(in srgb, var(--alert-fg) 16%, transparent); }
.c-badge.info { color: var(--accent-fg); background: color-mix(in srgb, var(--accent-fg) 16%, transparent); }
.c-action.good { color: var(--ok-fg); border-color: var(--ok-fg); background: color-mix(in srgb, var(--ok-fg) 12%, transparent); }
.c-action.bad { color: var(--alert-fg); border-color: var(--alert-fg); }
.c-action.dim { color: var(--dim-fg); border-style: dashed; }
.c-action.good .c-action-label, .c-action.bad .c-action-label, .c-action.dim .c-action-label { color: inherit; }
.c-video { margin: .5em 0 1em; border: 1px solid var(--border-bg); background: color-mix(in srgb, var(--hl-line-bg) 55%, transparent); overflow: hidden; max-width: 660px; }
.c-video-head { display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 6px 12px; padding: 6px 10px; border-bottom: 1px solid var(--border-bg); }
.c-video-title { font-family: var(--font-sans); font-size: .88em; font-weight: 600; color: var(--default-fg); }
.c-video-sub { font-family: var(--font-mono); font-size: .78em; color: var(--dim-fg); }
.c-video-player { display: block; width: 100%; max-height: 400px; background: #14161a; }

")

(category! 'ui)
(domain! 'ui)
(effects! '(write))
(public! 'defcomponent "(defcomponent NAME DOC PROPS EXAMPLE FN) — register a pure block-mode UI component")
(effects! '(pure))
(public! 'component "(component NAME PROPS) — instantiate a registered UI component")
(effects! '(read))
(public! 'describe-component "(describe-component NAME) — a component's props, example and owner, or #f")
(public! 'component-check "(component-check NAME PROPS) — what is wrong with PROPS for NAME, as sentences; () when they fit")
(public! 'component-chat? "(component-chat? NAME [BUF-OR-MODE]) -- #t when a chat reply in BUF-OR-MODE (default current buffer) may draw NAME")
(public! 'chat-components "(chat-components [BUF-OR-MODE]) -- the components a chat reply in BUF-OR-MODE (default current buffer) may draw, as (NAME DOC)")
(public! 'component-actions "(component-actions NAME) — NAME's actions as (NAME LABEL KEY EFFECTS FN), the default first")
(effects! '(write))
(public! 'component-chat! "(component-chat! NAME [MODE]) -- let a chat reply draw NAME globally, or only in MODE and modes derived from it; its props must all be data")
(public! 'mode-chat-components! "(mode-chat-components! MODE NAMES) -- register NAMES as chat components for MODE and modes derived from it")
(public! 'component-actions! "(component-actions! NAME ACTIONS) — declare NAME's actions, each (NAME LABEL KEY EFFECTS FN), the default first")
(public! 'component-imenu! "(component-imenu! NAME FN) — NAME's imenu entry: FN takes the props and gives the entry's title, or #f for none")
(effects! '(read))
(effects! '(read external spend))
(public! 'apropos-components "(apropos-components QUERY [FILTERS...]) — the main apropos filtered to UI components")

(domain! 'ui)
(effects! '(write display))

;; Semantic lists use stable row keys, never a stale DOM row number.
(add-hook! (list 'block-click 'semantic-list)
  (lambda (buf id)
    (if (and (or (list-opt buf 'composml) (list-grid? buf)) (string-prefix? "list:" id))
        (let ((i (list-index-of buf (list-entries buf) (substring id 5 (string-length id)))))
          (when i
            (list-goto-index! buf i)
            (let ((click (list-opt buf 'on-click)))
              (if click
                  (click buf (nth i (list-entries buf)))
                  ;; no click of its own: a click opens the row, as RET does
                  (with-current-buffer buf (lambda () (list-mouse-open buf))))))
          #t)
        #f)))

;; The dashboard's handler is registered here, by name in a lambda: a hot
;; reload redefines it, and a registration by value would keep calling the
;; old one. It lives in modeline.scm, which may load after this file, so the
;; name is looked up at the click, not at load: a boot that loaded this
;; first used to register nothing, and the mode chips stopped answering.
(add-hook! (list 'block-click 'dashboard)
  (lambda (buf id) (and (boundp 'dashboard-block-click) (dashboard-block-click buf id))))


;; --- blocks as HTML -------------------------------------------------------
;; A component's blocks as one HTML string, for a surface that takes markup
;; and not a block tree: the prompt's html handler. A block's click id
;; becomes data-pick, which the prompt takes as the label of a row.
(domain! 'ui)
(effects! '(pure))

(define (block->html b)
  (if (string? b)
      (html-escape b)
      (let* ((tag (or (plist-get b 'tag) "div"))
             (cls (plist-get b 'class))
             (click (plist-get b 'click))
             (text (plist-get b 'text))
             (kids (or (plist-get b 'children) '()))
             (attr (lambda (k v) (string-append " " k "=\"" (html-escape (format "~a" v)) "\""))))
        (string-append
         "<" tag
         (if (and (string? cls) (not (equal? cls ""))) (attr "class" cls) "")
         (apply string-append
                (map (lambda (a) (attr (format "~a" (car a)) (cadr a))) (or (plist-get b 'attrs) '())))
         (if click (attr "data-pick" click) "")
         ">" (if (string? text) (html-escape text) "")
         ;; segs draw as the page draws them: (CLASS TEXT [TAG]), a c-text by default
         (apply string-append
                (map (lambda (s)
                       (let ((stag (if (and (> (length s) 2) (string? (nth 2 s))) (nth 2 s) "c-text")))
                         (string-append "<" stag
                                        (if (equal? (car s) "") "" (attr "class" (car s)))
                                        ">" (html-escape (cadr s)) "</" stag ">")))
                     (filter (lambda (s) (and (pair? s) (pair? (cdr s)) (string? (cadr s))))
                             (or (plist-get b 'segs) '()))))
         (blocks->html kids) "</" tag ">"))))

(define (blocks->html blocks)
  (cond ((null? blocks) "")
        ((string? blocks) (html-escape blocks))
        ((symbol? (car blocks)) (block->html blocks))
        (else (apply string-append (map block->html blocks)))))

(public! 'blocks->html "(blocks->html BLOCKS) — a block, or a list of blocks, as one HTML string; a click id becomes data-pick")
