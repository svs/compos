;;; anchor-test.scm --- the walk, the ring, and the keymap at point.

(domain! 'testing)
(effects! '(write))

(define *t-anchor-buf* "*zz-anchor*")

;; four parts, the last one with keys of its own
(define (t--anchor-with thunk)
  (buffer-create *t-anchor-buf*)
  (buffer-set-text! *t-anchor-buf*
    "HEADER line\nTABS line\nAssessment body\nCandidate body\n")
  (define-keymap! "zz-anchor-map")
  (define-key "zz-anchor-map" "o" "anchor-next")
  (anchor-set! *t-anchor-buf*
    (list (list "header" 1 13)
          (list "tabs" 13 23)
          (list "assessment" 23 39)
          (list "candidate" 39 54 "zz-anchor-map" '(id "cand-1"))))
  (enable-minor-mode! *t-anchor-buf* "anchor-mode")
  (let ((out (with-current-buffer *t-anchor-buf* thunk)))
    (buffer-kill! *t-anchor-buf*)
    out))

(deftest 'anchors-sort-and-fill-in
  "a declaration is ordered by start and short forms take #f"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (let ((as (anchor-list *t-anchor-buf*)))
          (check-equal! (map anchor-name as)
                        '("header" "tabs" "assessment" "candidate")
                        "in the order they appear")
          (check-false! (anchor-keymap (car as)) "an anchor may carry no map")
          (check-equal! (anchor-data (car (reverse as))) '(id "cand-1")
                        "and the page's own data comes back"))))))

(deftest 'anchor-at-is-the-innermost
  "a position answers with the anchor that starts last among those holding it"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (check-equal! (anchor-name (anchor-at *t-anchor-buf* 1)) "header" "the first byte")
        (check-equal! (anchor-name (anchor-at *t-anchor-buf* 12)) "header" "its last byte")
        (check-equal! (anchor-name (anchor-at *t-anchor-buf* 13)) "tabs" "end is exclusive")
        (anchor-add! *t-anchor-buf* "title" 1 7)
        (check-equal! (anchor-name (anchor-at *t-anchor-buf* 3)) "title"
                      "a nested anchor wins inside its range")
        (check-equal! (anchor-name (anchor-at *t-anchor-buf* 9)) "header"
                      "and the outer one answers outside it")))))

(deftest 'anchor-walk-is-a-ring
  "TAB goes down the anchors and comes back to the first"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (goto-char! 1)
        (check-equal! (run-command "anchor-next") 13 "header to tabs")
        (check-equal! (run-command "anchor-next") 23 "tabs to assessment")
        (check-equal! (run-command "anchor-next") 39 "assessment to candidate")
        (check-equal! (run-command "anchor-next") 1 "the last one wraps")
        (check-equal! (run-command "anchor-previous") 39 "and back the other way")))))

(deftest 'anchor-walk-stops-without-wrap
  "anchor-wrap #f leaves point where it is at the end"
  (lambda ()
    (with-stub 'anchor-wrap #f
      (lambda ()
        (t--anchor-with
          (lambda ()
            (goto-char! 39)
            (check-false! (run-command "anchor-next") "no next anchor")
            (check-equal! (buffer-point *t-anchor-buf*) 39 "and point did not move")))))))

(deftest 'the-anchor-at-point-owns-the-keys
  "the anchor's keymap is in force inside it and gone outside it"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (goto-char! 40)
        (anchor-sync! *t-anchor-buf*)
        (check-equal! (buffer-at-point-map *t-anchor-buf*) "zz-anchor-map"
                      "the candidate anchor's map")
        (check-equal! (car (buffer-keymaps *t-anchor-buf*)) "zz-anchor-map"
                      "ahead of the buffer's own maps")
        (goto-char! 2)
        (anchor-sync! *t-anchor-buf*)
        (check-false! (buffer-at-point-map *t-anchor-buf*)
                      "an anchor with no map of its own clears it")))))

(deftest 'the-current-anchor-is-highlighted
  "the overlay follows point and goes when the mode does"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (goto-char! 40)
        (anchor-sync! *t-anchor-buf*)
        (check-equal! (buffer-overlays *t-anchor-buf* 'anchor)
                      '((39 54 "anchor-current")) "the candidate range")
        (disable-minor-mode! *t-anchor-buf* "anchor-mode")
        (check-equal! (buffer-overlays *t-anchor-buf* 'anchor) '()
                      "turning the mode off takes it away")
        (check-false! (buffer-at-point-map *t-anchor-buf*) "and the keymap with it")))))

(deftest 'a-redraw-redeclares
  "anchor-set! replaces the old offsets outright, and a name comes back"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (anchor-set! *t-anchor-buf*
          (list (list "header" 1 20) (list "candidate" 20 54 "zz-anchor-map")))
        (check-equal! (map anchor-name (anchor-list *t-anchor-buf*))
                      '("header" "candidate") "only the new anchors")
        (check-equal! (anchor-goto! *t-anchor-buf* "candidate") 20
                      "and a name still finds its part")
        (check-false! (anchor-goto! *t-anchor-buf* "tabs")
                      "a name that is gone lands nowhere")))))

(deftest 'a-block-page-marks-the-block-of-the-anchor
  "on a page drawn as blocks, the outermost block spanning the anchor carries anchor-current"
  (lambda ()
    (let ((buf "*zz-anchor-blocks*"))
      (buffer-create buf)
      (buffer-set-text! buf "one\ntwo\nthree" #t)
      (buffer-set-locals! buf
        (list 'render-mode "blocks"
              'render-blocks (list (list 'tag "div" 'class "a" 'lines '(1 1))
                                   (list 'tag "div" 'class "b" 'lines '(2 3)
                                         'children (list (list 'tag "div" 'class "c" 'lines '(2 3)))))))
      (anchor-set! buf (list (list "b" 4 13)))
      (buffer-goto! buf 5)
      (anchor-sync! buf)
      (let ((blocks (buffer-local-value 'render-blocks buf)))
        (check-equal! (plist-get (car blocks) 'class) "a" "the other block")
        (check-equal! (plist-get (cadr blocks) 'class) "b anchor-current anchor-top" "the outermost, and the page's top part")
        (check-equal! (plist-get (car (plist-get (cadr blocks) 'children)) 'class) "c" "not the inner one"))
      (buffer-goto! buf 0)
      (anchor-sync! buf)
      (check-equal! (plist-get (cadr (buffer-local-value 'render-blocks buf)) 'class) "b" "off when point leaves")
      (buffer-kill! buf))))

(deftest 'anchor-mode-gives-imenu-its-parts
  "with anchor-mode on, imenu lists the anchors; off, the buffer's own index again"
  (lambda ()
    (let ((buf "*zz-anchor-imenu*"))
      (buffer-create buf)
      (buffer-set-text! buf "one\ntwo\nthree" #t)
      (enable-minor-mode! buf "anchor-mode")
      (anchor-set! buf (list (list "two" 4 7) (list "three" 8 13)))
      (check-equal! (imenu-rows buf) '((2 "" "two" "") (3 "" "three" "")) "the parts")
      (disable-minor-mode! buf "anchor-mode")
      (check-equal! (buffer-local-value 'imenu-index-function buf) #f "off again")
      (buffer-kill! buf))))

;; a page of blocks gets a line a part and a row, so the keys scroll it
(define (t--anchor-page-blocks)
  (list (component 'ui/section (list 'title "Hello"))
        (component 'ui/actions (list 'actions (list (list "x" "Refresh" "g"))))
        (component 'ui/card (list 'title "Numbers" 'open? #t
                                  'body (list (component 'ui/stats (list 'stats (list (list 'label "a" 'value "1") (list 'label "b" 'value "2")))))))
        (component 'ui/card (list 'title "Table" 'open? #t
                                  'body (list (component 'ui/table (list 'columns (list (list "n") (list "v" 'right))
                                                                         'rows (list (list "x" "1") (list "y" "2")))))))))

(deftest 'anchor-page-lines-every-part-and-row
  "each part is a line and a stop, each row a line, and the action bar neither"
  (lambda ()
    (let ((p (anchor-page (t--anchor-page-blocks))))
      (check-equal! (car p) "Hello\nNumbers\na 1\nb 2\nTable\nx 1\ny 2" "one line a part and a row, the header row left out")
      (check-equal! (map (lambda (a) (list (car a) (cadr a) (caddr a))) (anchor-blocks (cadr p)))
                    '(("Hello" 1 1) ("Numbers" 2 4) ("Table" 5 7))
                    "the parts are stops over their own rows"))))

(deftest 'anchor-page!-keeps-point-across-redraws
  "a redraw leaves point where the reader put it"
  (lambda ()
    (buffer-create *t-anchor-buf*)
    (anchor-page! *t-anchor-buf* (t--anchor-page-blocks))
    (check-true! (minor-mode-on? *t-anchor-buf* "anchor-mode") "anchor-mode is on")
    (check-equal! (length (anchor-list *t-anchor-buf*)) 3 "three stops")
    (buffer-goto! *t-anchor-buf* 20)
    (anchor-page! *t-anchor-buf* (t--anchor-page-blocks))
    (check-equal! (buffer-point *t-anchor-buf*) 20 "point stays")
    (buffer-kill! *t-anchor-buf*)))

(deftest 'anchor-sync-publishes-the-name-at-point
  "the anchor at point is named in 'anchor-current-name, the id an html page scrolls to"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (buffer-goto! *t-anchor-buf* 25)
        (anchor-sync! *t-anchor-buf*)
        (check-equal! (buffer-local-value 'anchor-current-name *t-anchor-buf*) "assessment"
                      "point in a part names it")
        (buffer-goto! *t-anchor-buf* 40)
        (anchor-sync! *t-anchor-buf*)
        (check-equal! (buffer-local-value 'anchor-current-name *t-anchor-buf*) "candidate"
                      "moving to another part names that one")
        (buffer-goto! *t-anchor-buf* 0)
        (anchor-sync! *t-anchor-buf*)
        (check-false! (buffer-local-value 'anchor-current-name *t-anchor-buf*)
                      "a position in no part names none")
        (buffer-goto! *t-anchor-buf* 25)
        (anchor-sync! *t-anchor-buf*)
        (disable-minor-mode! *t-anchor-buf* "anchor-mode")
        (check-false! (buffer-local-value 'anchor-current-name *t-anchor-buf*)
                      "turning anchor-mode off names none")))))

(deftest 'anchor-mode-leaves-scroll-other-window-free
  "anchor-mode does not shadow any global scroll-other-window key"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (let ((scroll-keys (filter (lambda (p)
                                     (member (cadr p) '("scroll-other-window" "scroll-other-window-down")))
                                   (global-keys)))
              (anchor-cmds (map cadr (keymap-bindings "anchor-mode-map"))))
          (check-true! (pair? scroll-keys) "global scroll-other-window keys exist")
          (for-each (lambda (p)
                      (check-false! (keymap-lookup "anchor-mode-map" (car p))
                                    (string-append "anchor-mode-map leaves " (cadr p) " unshadowed")))
                    scroll-keys)
          (check-false! (member "anchor-read-next" anchor-cmds)
                        "anchor-mode-map does not bind anchor-read-next")
          (check-false! (member "anchor-read-previous" anchor-cmds)
                        "anchor-mode-map does not bind anchor-read-previous"))))))

(deftest 'anchor-sideways-steps-header-tabs-on-single-column-page
  "anchor-right and anchor-left step header ui/tabs on a single-column page and fall back to char motion without them"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (let ((picked '()))
          (add-hook! (list 'block-click 'zz-anchor-ht)
            (lambda (b id)
              (and (equal? b *t-anchor-buf*) (string-prefix? "zz-ah:" id)
                   (begin (set! picked (cons id picked)) #t))))
          (unwind-protect
            (lambda ()
              (goto-char! 2)
              (run-command "anchor-right")
              (check-equal! (buffer-point *t-anchor-buf*) 3 "without header tabs, anchor-right moves a char")
              (buffer-set-local! *t-anchor-buf* 'header-line-blocks
                (list (component 'ui/tabs '(tabs (("zz-ah:one" "One" #t) ("zz-ah:two" "Two" #f))))))
              (run-command "anchor-right")
              (check-equal! (car picked) "zz-ah:two" "with header ui/tabs, anchor-right steps forward")
              (run-command "anchor-left")
              (check-equal! (car picked) "zz-ah:two" "with header ui/tabs, anchor-left wraps backward"))
            (lambda ()
              (remove-hook! (list 'block-click 'zz-anchor-ht) #f))))))))

(deftest 'anchor-step-window-steps-other-window-and-falls-back
  "anchor-step-window! advances an anchor-mode window and answers #f past the end"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (let ((win (active-window))
              (saved (window-buffer (active-window))))
          (window-set-buffer! win *t-anchor-buf*)
          (window-set-point! win 1)
          (check-true! (anchor-step-window! win 1) "steps from header to tabs")
          (check-equal! (window-point win) 13 "window point moves to tabs")
          (check-true! (anchor-step-window! win 1) "tabs to assessment")
          (check-equal! (window-point win) 23 "window point moves to assessment")
          (check-true! (anchor-step-window! win 1) "assessment to candidate")
          (check-equal! (window-point win) 39 "window point moves to candidate")
          (check-false! (anchor-step-window! win 1) "past the last anchor answers #f so scroll-other-window pages")
          (check-true! (anchor-step-window! win -1) "steps backward to assessment")
          (check-equal! (window-point win) 23 "window point moves back to assessment")
          (when (and saved (buffer-exists? saved))
            (window-set-buffer! win saved)))))))

(deftest 'anchor-page!-accepts-tabs-and-keys
  "anchor-page! wires header-tabs! and a ui/keys-bar footer when passed 'tabs and 'keys"
  (lambda ()
    (buffer-create *t-anchor-buf*)
    (anchor-page! *t-anchor-buf* (t--anchor-page-blocks)
      'tabs '(("t1" "One" #t "o") ("t2" "Two" #f "t"))
      'keys '(("TAB" "anchors") ("q" "quit")))
    (check-true! (minor-mode-on? *t-anchor-buf* "anchor-mode") "anchor-mode is on")
    (check-true! (pair? (buffer-local-value 'header-line-blocks *t-anchor-buf*)) "header-tabs set header-line-blocks")
    (check-true! (pair? (buffer-local-value 'footer-line-blocks *t-anchor-buf*)) "keys set footer-line-blocks")
    (buffer-kill! *t-anchor-buf*)))

(define (t--anchor-custom-imenu buf)
  (list (list 1 "custom" "only-first" "")))

(deftest 'all-anchors-are-reachable-through-imenu
  "imenu-rows includes every anchor even when a buffer defines a custom imenu-index-function"
  (lambda ()
    (t--anchor-with
      (lambda ()
        (buffer-set-local! *t-anchor-buf* 'imenu-index-function 't--anchor-custom-imenu)
        (let* ((rows (imenu-rows *t-anchor-buf*))
               (names (map caddr rows))
               (cand (find (lambda (r) (equal? (caddr r) "candidate")) rows)))
          (check-true! (and (member "only-first" names) #t) "custom row stays")
          (check-true! (and (member "tabs" names) #t) "tabs anchor is reachable")
          (check-true! (and (member "assessment" names) #t) "assessment anchor is reachable")
          (check-true! (and cand #t) "candidate anchor is reachable")
          (goto-char! 1)
          ((nth 4 cand))
          (check-equal! (buffer-point *t-anchor-buf*) 39 "jumping via the imenu anchor target lands on the anchor"))))))

(deftest 'anchor-page!-marks-root-and-pads-page
  "anchor-page! stamps anchor-page on render-root (preserving existing root attrs) and anchor CSS pads it without double-padding ui/page"
  (lambda ()
    (buffer-create *t-anchor-buf*)
    (buffer-set-local! *t-anchor-buf* 'render-root '(tag "c-buffer" class "custom-view"))
    (anchor-page! *t-anchor-buf* (t--anchor-page-blocks))
    (let ((root (buffer-local-value 'render-root *t-anchor-buf*)))
      (check-equal! (plist-get root 'class) "custom-view anchor-page"
                    "anchor-page! appends anchor-page without clobbering existing root classes"))
    ;; redraw is idempotent
    (anchor-page! *t-anchor-buf* (t--anchor-page-blocks))
    (let ((root (buffer-local-value 'render-root *t-anchor-buf*)))
      (check-equal! (plist-get root 'class) "custom-view anchor-page"
                    "redrawing does not duplicate anchor-page"))
    (let ((css (style-css 'anchor)))
      (check-contains! css ".blocks-view.anchor-page > .blocks-scroll" "anchor CSS pads anchor pages")
      (check-contains! css ".blocks-view.anchor-page > .blocks-scroll > .c-page { padding: 0; }"
                       "anchor CSS avoids double-padding ui/page"))
    (buffer-kill! *t-anchor-buf*)))
