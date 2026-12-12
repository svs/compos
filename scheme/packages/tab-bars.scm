;;; tab-bars.scm --- an index and its detail: every tab bar by hand and by name.
;;;
;;; An app shows two panes, an index and the detail beside it, and each draws
;;; its tab bars: the index its sections and status tabs, the detail its own
;;; tabs and stages. The two hands split them. The left hand's keys, 1 to 5,
;;; take the tabs of the index's first bar; the right hand's, 6 to 0, take the
;;; tabs of the detail's first bar. The keys work from either pane and never
;;; collide, so no modifier and no change of focus is needed.
;;;
;;; / reaches every tab by name: one minibuffer whose tabs are the bars on
;;; screen, the index's first. Typing filters the tabs of every bar at once; a
;;; minibuffer tab only brings its bar's tabs to the top. Text that names no
;;; tab narrows the index's rows, so / stays the search key of a list.
;;;
;;; A mode declares its bars with (tab-bars-declare! MODE FN). FN, given a
;;; buffer, answers ((LABEL TABS) ...), one entry per bar in the order drawn,
;;; and TABS are as ui/tabs takes them: (CLICK LABEL [CURRENT? [KEY]]). A
;;; tab is taken the way the mouse takes it, through the buffer's block-click
;;; hook, so an app hands over the tabs it already draws and nothing else.
;;;
;;; One convention holds for every in-buffer tab row, here, in ui/tabs'
;;; tabs-map and in tabulated-list's list tabs:
;;;   - <right> and <left> step to the next and previous tab;
;;;   - a step command is named MODE-tab-next and MODE-tab-prev;
;;;   - a digit takes a tab by its place, counted from 1: tab 1 is the first
;;;     tab drawn, never a tab before it. tabs-map takes 1 to 9 of the row at
;;;     point; an app's pair of panes takes 1 to 5 and 6 to 0, as above.
;;;   - a command that takes the tab at a place is named after what the tab
;;;     shows and its place from 1, as tab-bars-index-1 or site-app-section-1.

(domain! 'ui)
(effects! '(pure))

(define tab-bars-left-keys '("1" "2" "3" "4" "5"))
(define tab-bars-right-keys '("6" "7" "8" "9" "0"))

;; the key of the Nth tab (from 0) of a bar on SIDE, 'index or 'detail, or #f
(define (tab-bars-key side n)
  (let ((keys (if (eq? side 'detail) tab-bars-right-keys tab-bars-left-keys)))
    (and (>= n 0) (< n (length keys)) (list-ref keys n))))

;; TABS with each one's hand key in the KEY slot, past the fifth without one
(define (tab-bars-keyed side tabs)
  (let loop ((ts tabs) (i 0) (acc '()))
    (if (null? ts)
        (reverse acc)
        (let* ((t (car ts))
               (key (tab-bars-key side i))
               (current? (and (> (length t) 2) (list-ref t 2))))
          (loop (cdr ts) (+ i 1)
                (cons (append (list (car t) (cadr t) current?) (if key (list key) '())) acc))))))

(public! 'tab-bars-key "(tab-bars-key SIDE N) — the hand key of tab N (from 0) of a bar on SIDE, 'index (1-5) or 'detail (6-0), or #f")
(public! 'tab-bars-keyed "(tab-bars-keyed SIDE TABS) — ui/tabs TABS with each one's hand key for SIDE as its KEY")

(effects! '(read))

;; the bars function of BUF: its own, else its mode's or a parent mode's
(define (tab-bars-provider buf)
  (and buf (buffer-known? buf)
       (or (buffer-local-value 'tab-bars buf)
           (let ((mode (buffer-local-value 'mode-name buf)))
             (and mode (mode-inherited mode 'tab-bars))))))

(define (tab-bars buf)
  (let ((fn (tab-bars-provider buf)))
    (if fn
        (filter (lambda (bar) (pair? (cadr bar))) (or (fn buf) '()))
        '())))

;; (INDEX DETAIL) for BUF: a detail pairs with the index it came from, an
;; index with the detail on screen beside it. Either may be #f.
(define (tab-bars-pair buf)
  (let ((owner (and (boundp 'detail-owner) (detail-owner buf))))
    (if (and owner (tab-bars-provider owner) (tab-bars-provider buf))
        (list owner buf)
        (list (and (tab-bars-provider buf) buf)
              (find (lambda (b)
                      (and (not (equal? b buf))
                           (boundp 'detail-owner)
                           (equal? (detail-owner b) buf)
                           (tab-bars-provider b)))
                    (get-visible-buffers))))))

;; every ui/tabs block in BLOCKS, in the order they draw: each one's TABS
(define (tab-bars--block-tabs blocks)
  (reverse
    (let walk ((bs (if (list? blocks) blocks '())) (acc '()))
      (cond ((null? bs) acc)
            ((not (pair? (car bs))) (walk (cdr bs) acc))
            (else
              (let* ((b (car bs))
                     (d (plist-get b 'anchor-data))
                     (ts (and (pair? d) (symbol? (car d)) (plist-get d 'tabs)))
                     (acc (if (pair? ts) (cons ts acc) acc))
                     (kids (plist-get b 'children)))
                (walk (cdr bs) (walk (if (list? kids) kids '()) acc))))))))

;; every tab bar BUF shows, declared or drawn: its bars, then every ui/tabs
;; in its page and in a list's header line, each tab once
(define (tab-bars-all buf)
  (if (not (and buf (buffer-known? buf)))
      '()
      (let* ((declared (tab-bars buf))
             (head (let ((f (and (list-mode-of buf) (list-opt buf 'head-blocks))))
                     (if (procedure? f) (or (f buf) '()) '())))
             (hdr (let ((h (buffer-local-value 'header-line-blocks buf))) (if (list? h) h '())))
             (blocks (append (if (list? head) head (list head))
                             hdr
                             (let ((r (buffer-local-value 'render-blocks buf))) (if (list? r) r '())))))
        (let loop ((bars (tab-bars--block-tabs blocks))
                   (seen (apply append (map (lambda (bar) (map car (cadr bar))) declared)))
                   (out (reverse declared)))
          (if (null? bars)
              (reverse out)
              (let ((fresh (filter (lambda (t) (not (member (car t) seen))) (car bars))))
                (loop (cdr bars) (append (map car fresh) seen)
                      (if (pair? fresh) (cons (list "Tabs" fresh) out) out))))))))

;; BUF and the pane it pairs with: the list a page came from, or the page
;; beside a list; no bars need be declared
(define (tab-bars-near buf)
  (let ((owner (and (boundp 'detail-owner) (detail-owner buf))))
    (filter (lambda (b) b)
            (if owner
                (list owner buf)
                (list buf (find (lambda (b) (and (not (equal? b buf)) (boundp 'detail-owner)
                                                 (equal? (detail-owner b) buf)))
                                (get-visible-buffers)))))))

;; every tab of BUF and its pair as (BUF BAR TAB), the list's first
(define (tab-bars-every buf)
  (let ((near (tab-bars-near buf)))
    (apply append
           (map (lambda (b) (apply append (map (lambda (bar) (map (lambda (t) (list b (car bar) t)) (cadr bar)))
                                               (tab-bars-all b))))
                near))))

(public! 'tab-bars-all "(tab-bars-all BUF) — every tab bar BUF shows, declared or drawn as ui/tabs, as ((LABEL TABS) ...)")
(public! 'tab-bars-every "(tab-bars-every BUF) — every tab of BUF and the pane paired with it as (BUF BAR TAB), the list's first")
(public! 'tab-bars "(tab-bars BUF) — BUF's tab bars as ((LABEL TABS) ...), TABS as ui/tabs takes them")
(public! 'tab-bars-provider "(tab-bars-provider BUF) — the function that answers BUF's tab bars, its own or its mode's, or #f")
(public! 'tab-bars-pair "(tab-bars-pair BUF) — (INDEX DETAIL): BUF and the detail beside it, or the index BUF came from and BUF")
(public! 'tab-bars-near "(tab-bars-near BUF) — BUF and the pane paired with it: the list a page came from, or the page beside a list")

(effects! '(write))

(define (tab-bars-keys! mode)
  (for-each (lambda (i)
              (let ((n (number->string (+ i 1))))
                (define-key (mode-keymap mode) (list-ref tab-bars-left-keys i) (string-append "tab-bars-index-" n))
                (define-key (mode-keymap mode) (list-ref tab-bars-right-keys i) (string-append "tab-bars-detail-" n))))
            '(0 1 2 3 4))
  (define-key (mode-keymap mode) "/" "tab-bars-pick")
  ;; the tab commands are offered in the modes that take the bars
  (for-each (lambda (i)
              (command-modes-add! (string-append "tab-bars-index-" (number->string i)) mode)
              (command-modes-add! (string-append "tab-bars-detail-" (number->string i)) mode))
            '(1 2 3 4 5))
  (command-modes-add! "tab-bars-pick" mode)
  mode)

(define (tab-bars-declare! mode fn)
  (mode-put! mode 'tab-bars fn)
  (tab-bars-keys! mode)
  mode)

;; take TAB of BUF as a click on it would
(define (tab-bars-take! buf tab)
  (with-current-buffer buf
    (lambda ()
      (or (run-hook-with-args-until-success 'block-click buf (car tab))
          ;; a tab whose click is a command, as a task page's tabs are:
          ;; no click handler claims it, so the command runs here
          (and (string? (car tab)) (command-fn (car tab))
               (begin (run-command (car tab)) #t))))))

;; the Nth tab (from 1) of the first bar on SIDE of the pair at BUF
(define (tab-bars-nth! buf side n)
  (let* ((pair (tab-bars-pair buf))
         ;; a page with tabs and nothing beside it, such as a task page whose
         ;; list has no bars, answers both sides itself: its tabs show the keys
         (target (or (if (eq? side 'detail) (cadr pair) (car pair))
                     (and (tab-bars-provider buf) buf)))
         (bars (if target (tab-bars target) '()))
         (tabs (if (pair? bars) (cadr (car bars)) '())))
    (cond ((not target) (message (if (eq? side 'detail) "No page with tabs beside this list" "No list with tabs here")))
          ((> n (length tabs)) (message (string-append "No tab " (number->string n) " here")))
          (else (tab-bars-take! target (list-ref tabs (- n 1)))))))

(public! 'tab-bars-declare! "(tab-bars-declare! MODE FN) — MODE's buffers have tab bars: FN (buf) answers ((LABEL TABS) ...); binds 1-5, 6-0 and / on MODE")
(public! 'tab-bars-keys! "(tab-bars-keys! MODE) — bind the hand keys on MODE: 1-5 the index's tabs, 6-0 the detail's, / any tab by name")
(public! 'tab-bars-take! "(tab-bars-take! BUF TAB) — take TAB of BUF as a click on it does")
(public! 'tab-bars-nth! "(tab-bars-nth! BUF SIDE N) — take tab N (from 1) of the first bar on SIDE, 'index or 'detail, of the pair at BUF")

(for-each
  (lambda (i)
    (let ((n (number->string i)))
      (define-command (string-append "tab-bars-index-" n)
        (string-append "Show tab " n " of the list's tab bar")
        (lambda () (tab-bars-nth! (current-buffer) 'index i)))
      (define-command (string-append "tab-bars-detail-" n)
        (string-append "Show tab " n " of the page's tab bar")
        (lambda () (tab-bars-nth! (current-buffer) 'detail i)))))
  '(1 2 3 4 5))

;; every tab on screen as (BUF BAR TAB), the index's bars first
(define (tab-bars--entries buf)
  (apply append
         (map (lambda (b)
                (if b
                    (apply append (map (lambda (bar) (map (lambda (t) (list b (car bar) t)) (cadr bar)))
                                       (tab-bars b)))
                    '()))
              (tab-bars-pair buf))))

;; a tab's name in the prompt: its label, and its bar's when two bars share it
(define (tab-bars--name entry entries)
  (let ((label (cadr (caddr entry))))
    (if (> (length (filter (lambda (e) (equal? (cadr (caddr e)) label)) entries)) 1)
        (string-append label " · " (cadr entry))
        label)))

;; the tab the prompt is on wears c-tab-pick in its bar, in the index or the
;; detail beside it; ID #f clears it
(define (tab-bars--lit blocks id)
  (map (lambda (blk)
         (if (not (pair? blk)) blk
             (let ((blk (if (equal? (plist-get blk 'tag) "c-tab")
                            (let ((class (re-replace " c-tab-pick" (or (plist-get blk 'class) "") "")))
                              (plist-put blk 'class (if (and id (equal? (plist-get blk 'click) id))
                                                        (string-append class " c-tab-pick")
                                                        class)))
                            blk)))
               (if (pair? (plist-get blk 'children))
                   (plist-put blk 'children (tab-bars--lit (plist-get blk 'children) id))
                   blk))))
       blocks))

(define (tab-bars--light! buf entry)
  (for-each (lambda (b)
              (when b
                (let ((blocks (buffer-local-value 'render-blocks b)))
                  (when (pair? blocks)
                    (buffer-set-local! b 'render-blocks
                      (tab-bars--lit blocks (and entry (equal? (car entry) b) (car (caddr entry)))))))))
            (tab-bars-pair buf)))

(define (tab-bars-pick! buf)
  (let* ((entries (tab-bars--entries buf))
         (bars (let loop ((es entries) (acc '()))
                 (cond ((null? es) (reverse acc))
                       ((member (cadr (car es)) acc) (loop (cdr es) acc))
                       (else (loop (cdr es) (cons (cadr (car es)) acc))))))
         ;; the prompt opens on the bar of the pane it was asked from
         (own (tab-bars buf))
         (here (if (pair? own) (car (car own)) (and (pair? bars) (car bars))))
         (tab (mb-tab-recall (string-append "tab-bars:" buf) bars
                (let loop ((bs bars) (i 0)) (cond ((null? bs) 0) ((equal? (car bs) here) i) (else (loop (cdr bs) (+ i 1)))))))
         ;; each minibuffer tab holds one bar's tabs
         (ordered (lambda ()
                    (let ((bar (list-ref bars tab)))
                      (filter (lambda (e) (equal? (cadr e) bar)) entries))))
         (cands (lambda ()
                  (map (lambda (e)
                         (let ((t (caddr e)))
                           (list (tab-bars--name e entries)
                                 (string-append (cadr e) (if (and (> (length t) 2) (list-ref t 2)) "  ●" "")))))
                       (ordered))))
         ;; text that names no tab narrows the index's rows, as / does in a list
         (ix (car (tab-bars-pair buf)))
         ;; each minibuffer tab starts on its bar's selected tab
         (selected (lambda ()
                     (let ((on (find (lambda (e) (let ((t (caddr e))) (and (> (length t) 2) (list-ref t 2)))) (ordered))))
                       (and on (tab-bars--name on entries)))))
         (land! (lambda ()
                  (let ((want (selected)))
                    (let step ((n (length (cands))))
                      (when (and want (> n 0) (not (equal? (minibuffer-selected) want)))
                        (minibuffer-next!)
                        (step (- n 1)))))))
         (light! (lambda (name)
                   (tab-bars--light! buf (find (lambda (e) (equal? (tab-bars--name e entries) name)) entries))))
         (on-confirm (lambda (name)
                       (tab-bars--light! buf #f)
                       (let ((hit (find (lambda (e) (equal? (tab-bars--name e entries) name)) entries))
                             (text (string-trim name)))
                         (cond (hit (tab-bars-take! (car hit) (caddr hit)))
                               ((and ix (not (equal? text "")) (boundp 'list-opt) (list-opt ix 'rows))
                                (list-set-query! ix text)
                                (list-goto-first-entry ix))
                               (else (message (string-append "No tab " name))))))))
    (if (null? entries)
        (message "No tab bars here")
        (begin
          (minibuffer-read-preview "Tab: " (cands) light! on-confirm (lambda () (tab-bars--light! buf #f)) #f "minibuffer")
          ;; the shared tab row: the side arrows step, SPC KEY jumps, TAB locks
          (minibuffer-tabbed! (map (lambda (b) (list b b)) bars) (list-ref bars tab)
            (lambda (bar)
              (set! tab (let loop ((bs bars) (i 0)) (cond ((null? bs) tab) ((equal? (car bs) bar) i) (else (loop (cdr bs) (+ i 1))))))
              (mb-tab-remember! (string-append "tab-bars:" buf) bar)
              (minibuffer-preview-candidates! (cands) on-confirm)
              (land!)
              (light! (or (minibuffer-selected) (car (car (cands)))))))
          (land!)
          (light! (or (minibuffer-selected) (car (car (cands)))))))))

(public! 'tab-bars-pick! "(tab-bars-pick! BUF) — one minibuffer over every tab bar of BUF and the pane paired with it; typing filters them all")

(define-command "tab-bars-pick"
  "Show any tab of the list or the page beside it by name: the minibuffer's tabs are the tab bars, and typing filters across all of them"
  (lambda () (tab-bars-pick! (current-buffer)))
  'modes '(ats-mode travel-detail-mode site-app-detail-mode))

(provide 'tab-bars)
