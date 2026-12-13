;;; components-test.scm --- header-tabs! and ui/tabs arrow stepping.

(domain! 'testing)
(effects! '(write))

(require 'components)

(define *t-ht-buf* "*zz-header-tabs*")

(define (t--ht-with thunk)
  (when (buffer-exists? *t-ht-buf*) (buffer-kill! *t-ht-buf*))
  (buffer-create *t-ht-buf*)
  (unwind-protect
    (lambda () (with-current-buffer *t-ht-buf* thunk))
    (lambda () (when (buffer-exists? *t-ht-buf*) (buffer-kill! *t-ht-buf*)))))

(deftest 'header-tabs-installs-blocks-syncs-and-wires-arrows
  "header-tabs! sets header-line-blocks, desktop-skips it, syncs on change, enables arrow-keys, and cleans up on empty"
  (lambda ()
    (t--ht-with
      (lambda ()
        (let ((syncs 0)
              (tabs '(("zz-a" "Alpha" #t "a") ("zz-b" "Beta" #f "b"))))
          (with-stub 'dashboard--sync! (lambda (b) (set! syncs (+ syncs 1)))
            (lambda ()
              (header-tabs! *t-ht-buf* tabs 'class "zz-tabs" 'leader "SPC")
              (let ((blocks (buffer-local-value 'header-line-blocks *t-ht-buf*)))
                (check-equal! (length blocks) 1 "one ui/tabs block in header-line-blocks")
                (check-equal! (plist-get (car blocks) 'tag) "c-tabs" "header holds ui/tabs")
                (check-true! (string-contains? (plist-get (car blocks) 'class) "zz-tabs") "class option flows through")
                (check-true! (string-contains? (plist-get (car blocks) 'class) "c-tabs-led") "leader option flows through"))
              (check-true! (and (member 'header-line-blocks (or (buffer-local-value 'desktop-skip-locals *t-ht-buf*) '())) #t)
                           "header-line-blocks is desktop-skipped")
              (check-true! (buffer-local-value 'arrow-keys *t-ht-buf*) "arrow-keys is enabled")
              (check-equal! syncs 1 "dashboard--sync! ran once")
              (check-equal! (keymap--remap *t-ht-buf* "anchor-right") "header-tabs-next" "anchor-right remaps to default stepper")
              (check-equal! (keymap--remap *t-ht-buf* "anchor-left") "header-tabs-prev" "anchor-left remaps to default stepper")
              (check-equal! (keymap-lookup *t-ht-buf* "<right>") "header-tabs-next" "right arrow binds to default stepper")
              (check-equal! (keymap-lookup *t-ht-buf* "<left>") "header-tabs-prev" "left arrow binds to default stepper")
              ;; second identical call is a no-op for both dashboard sync and keymaps
              (let ((gen *keymap-generation*))
                (header-tabs! *t-ht-buf* tabs 'class "zz-tabs" 'leader "SPC")
                (check-equal! syncs 1 "identical call skips dashboard--sync!")
                (check-equal! *keymap-generation* gen "identical call does not bust keymap cache"))
              ;; clearing removes blocks, syncs once, and drops installed remaps and bindings
              (header-tabs! *t-ht-buf* '())
              (check-equal! (buffer-local-value 'header-line-blocks *t-ht-buf*) '() "header-line-blocks cleared")
              (check-equal! syncs 2 "clearing syncs the dashboard")
              (check-equal! (keymap--remap *t-ht-buf* "anchor-right") "anchor-right" "anchor-right remap cleared")
              (check-equal! (keymap--remap *t-ht-buf* "anchor-left") "anchor-left" "anchor-left remap cleared")
              (check-false! (keymap-lookup *t-ht-buf* "<right>") "local right binding cleared")
              (check-false! (keymap-lookup *t-ht-buf* "<left>") "local left binding cleared"))))))))

(deftest 'header-tabs-steps-via-block-click-and-commands
  "header-tabs-next and header-tabs-prev wrap via block-click hooks and command-name click ids"
  (lambda ()
    (t--ht-with
      (lambda ()
        (let ((picked '())
              (cmd-ran '()))
          (add-hook! (list 'block-click 'zz-ht-test)
            (lambda (b id)
              (and (equal? b *t-ht-buf*) (string-prefix? "zz-ht:" id)
                   (begin (set! picked (cons id picked)) #t))))
          (define-command "zz-ht-cmd-1" "Test tab 1" (lambda () (set! cmd-ran (cons "1" cmd-ran))))
          (define-command "zz-ht-cmd-2" "Test tab 2" (lambda () (set! cmd-ran (cons "2" cmd-ran))))
          (unwind-protect
            (lambda ()
              (header-tabs! *t-ht-buf* '(("zz-ht:one" "One" #t) ("zz-ht:two" "Two" #f) ("zz-ht:three" "Three" #f)))
              (run-command "header-tabs-next")
              (check-equal! (car picked) "zz-ht:two" "next steps to second tab via block-click")
              (run-command "header-tabs-prev")
              (check-equal! (car picked) "zz-ht:three" "prev wraps from first to last tab")
              (header-tabs! *t-ht-buf* '(("zz-ht-cmd-1" "One" #t) ("zz-ht-cmd-2" "Two" #f)))
              (run-command "header-tabs-next")
              (check-equal! (car cmd-ran) "2" "next runs command-name click id")
              (run-command "header-tabs-prev")
              (check-equal! (car cmd-ran) "2" "prev wraps to second command-name click id"))
            (lambda ()
              (remove-hook! (list 'block-click 'zz-ht-test) #f)
              (undefine-command "zz-ht-cmd-1")
              (undefine-command "zz-ht-cmd-2"))))))))

(deftest 'header-tabs-custom-steppers-preserve-in-page-tabs
  "custom steppers remap anchor-right/anchor-left without shadowing tabs-map on an in-page ui/tabs anchor"
  (lambda ()
    (t--ht-with
      (lambda ()
        (buffer-set-text! *t-ht-buf* "Overview line\nStage tabs\n")
        (anchor-set! *t-ht-buf*
          (list (list "overview" 1 14)
                (list "stages" 14 25 "tabs-map" '(tabs (("s1" "S1" #t) ("s2" "S2" #f))))))
        (enable-minor-mode! *t-ht-buf* "anchor-mode")
        (header-tabs! *t-ht-buf* '(("h1" "H1" #t) ("h2" "H2" #f))
                      "zz-custom-next" "zz-custom-prev")
        (check-equal! (keymap--remap *t-ht-buf* "anchor-right") "zz-custom-next" "anchor-right remaps to custom next")
        (check-equal! (keymap--remap *t-ht-buf* "anchor-left") "zz-custom-prev" "anchor-left remaps to custom prev")
        (check-equal! (keymap--remap *t-ht-buf* "tabs-next") "tabs-next" "in-page tabs-next stays untouched")
        (check-equal! (keymap--remap *t-ht-buf* "tabs-prev") "tabs-prev" "in-page tabs-prev stays untouched")))))

(deftest 'header-tabs-always-provides-arrows-and-spc-leader
  "header-tabs! defaults to SPC leader, auto-assigns keys, draws ←/→ arrows, wires SPC <key> and which-key-labels, and cleans up"
  (lambda ()
    (t--ht-with
      (lambda ()
        (let ((picked '()))
          (add-hook! (list 'block-click 'zz-ht-leader)
            (lambda (b id)
              (and (equal? b *t-ht-buf*) (string-prefix? "zz-l:" id)
                   (begin (set! picked (cons id picked)) #t))))
          (unwind-protect
            (lambda ()
              (buffer-set-local! *t-ht-buf* 'which-key-labels '(("C-c x" "keep me")))
              (header-tabs! *t-ht-buf* '(("zz-l:all" "All" #t) ("zz-l:active" "Active" #f) ("zz-l:done" "Done" #f)))
              (let* ((blocks (buffer-local-value 'header-line-blocks *t-ht-buf*))
                     (kids (plist-get (car blocks) 'children)))
                (check-true! (string-contains? (plist-get (car blocks) 'class) "c-tabs-led")
                             "SPC leader is on by default")
                (check-equal! (plist-get (car kids) 'text) "←" "left arrow leads the tab bar")
                (check-equal! (plist-get (car (reverse kids)) 'text) "→" "right arrow trails the tab bar")
                (check-equal! (plist-get (cadr kids) 'text) "SPC" "SPC leader badge renders"))
              (check-equal! (keymap-lookup *t-ht-buf* "SPC a") "header-tabs-key" "SPC a binds to header-tabs-key")
              (check-equal! (keymap-lookup *t-ht-buf* "SPC c") "header-tabs-key" "colliding initial picks next free letter")
              (check-equal! (keymap-lookup *t-ht-buf* "SPC d") "header-tabs-key" "SPC d binds to header-tabs-key")
              (let ((wk (buffer-local-value 'which-key-labels *t-ht-buf*)))
                (check-equal! (cadr (assoc "SPC a" wk)) "All" "which-key labels All")
                (check-equal! (cadr (assoc "SPC d" wk)) "Done" "which-key labels Done")
                (check-equal! (cadr (assoc "C-c x" wk)) "keep me" "existing which-key labels stay"))
              (set-last-keys! '("SPC" "d"))
              (run-command "header-tabs-key")
              (check-equal! (car picked) "zz-l:done" "header-tabs-key activates tab matching pressed letter")
              ;; clearing drops SPC leader keys and tab which-key labels, keeping unrelated labels
              (header-tabs! *t-ht-buf* '())
              (check-false! (keymap-lookup *t-ht-buf* "SPC a") "SPC a unbound on clear")
              (check-false! (assoc "SPC a" (buffer-local-value 'which-key-labels *t-ht-buf*)) "tab which-key label cleared")
              (check-equal! (cadr (assoc "C-c x" (buffer-local-value 'which-key-labels *t-ht-buf*))) "keep me" "unrelated which-key label kept"))
            (lambda ()
              (remove-hook! (list 'block-click 'zz-ht-leader) #f))))))))

(deftest 'ui-table-supports-block-cells-plist-rows-and-empty
  "ui/table renders block cells, plist rows with lines/click/mark, and an empty notice"
  (lambda ()
    (let* ((meter (list 'tag "div" 'class "zz-meter"))
           (tbl (component 'ui/table
                  (list 'columns '(("name") ("bar"))
                        'rows (list (list 'cells (list "alpha" meter) 'click "zz:alpha" 'lines '(2 2) 'mark "current")))))
           (row (cadr (plist-get tbl 'children)))
           (bar-td (cadr (plist-get row 'children)))
           (empty-tbl (component 'ui/table
                        (list 'columns '(("name")) 'rows '() 'empty "nothing here"))))
      (check-equal! (plist-get row 'click) "zz:alpha" "plist row preserves click")
      (check-equal! (plist-get row 'lines) '(2 2) "plist row preserves lines")
      (check-equal! (plist-get row 'mark) "current" "plist row preserves mark")
      (check-equal! (plist-get (car (plist-get bar-td 'children)) 'class) "zz-meter" "block cell embeds directly")
      (check-equal! (plist-get (cadr (plist-get empty-tbl 'children)) 'tag) "c-empty" "empty prop draws ui/empty"))))

(deftest 'ui-list-view-navigates-and-opens-rows
  "ui/list-view attaches list-view-map and steps/opens rows with list-view-next/prev/open"
  (lambda ()
    (t--ht-with
      (lambda ()
        (let ((opened '())
              (blk (component 'ui/list-view
                     (list 'header '("status" "title")
                           'selected "r1"
                           'rows (list (list 'key "r1" 'cells '(("todo" "") ("First" "")) 'click "zz-lv:1" 'lines '(1 1) 'anchor-name "Row 1")
                                       (list 'key "r2" 'cells '(("done" "") ("Second" "")) 'click "zz-lv:2" 'lines '(2 2) 'anchor-name "Row 2"))))))
          (add-hook! (list 'block-click 'zz-lv-test)
            (lambda (b id)
              (and (equal? b *t-ht-buf*) (string-prefix? "zz-lv:" id)
                   (begin (set! opened (cons id opened)) #t))))
          (unwind-protect
            (lambda ()
              (check-equal! (plist-get blk 'anchor-keymap) "list-view-map" "ui/list-view brings list-view-map")
              (check-equal! (plist-get (car (plist-get blk 'children)) 'class) "lg-row lg-head c-list-view-head" "header row renders")
              (buffer-set-text! *t-ht-buf* "First\nSecond\n")
              (buffer-set-local! *t-ht-buf* 'render-blocks (list blk))
              (anchor-set-blocks! *t-ht-buf* (buffer-text *t-ht-buf*) (list blk))
              (enable-minor-mode! *t-ht-buf* "anchor-mode")
              (buffer-goto-line! *t-ht-buf* 1)
              (anchor-sync! *t-ht-buf*)
              (run-command "list-view-next")
              (check-equal! (car (buffer-line-at-point *t-ht-buf*)) 2 "list-view-next moves to row 2")
              (run-command "list-view-open")
              (check-equal! (car opened) "zz-lv:2" "list-view-open fires block-click on row 2")
              (run-command "list-view-prev")
              (check-equal! (car (buffer-line-at-point *t-ht-buf*)) 1 "list-view-prev returns to row 1"))
            (lambda ()
              (remove-hook! (list 'block-click 'zz-lv-test) #f))))))))

(deftest 'ui-list-item-draws-avatar-monogram-and-rich-fields
  "ui/list-item renders avatar photos, auto-derived monograms, unread dots, badges, tags, and meta"
  (lambda ()
    (let* ((photo (component 'ui/list-item
                    '(title "Ada Lovelace" subtitle "Mathematician" avatar "https://example.com/ada.png"
                      badge "active" tone "good" meta "3m" unread? #t)))
           (mono (component 'ui/list-item
                   '(title "Grace Hopper" letter #t tags ("COBOL" "Navy"))))
           (photo-str (value->string photo))
           (mono-str (value->string mono)))
      (check-contains! photo-str "c-item-avatar" "photo avatar renders img")
      (check-contains! photo-str "https://example.com/ada.png" "avatar src flows through")
      (check-contains! photo-str "c-item-dot" "unread dot renders")
      (check-contains! photo-str "c-item-badge good" "toned badge renders")
      (check-contains! photo-str "c-item-meta" "trailing meta renders")
      (check-contains! mono-str "c-item-letter" "monogram tile renders")
      (check-contains! mono-str "\"GH\"" "letter #t derives initials from title")
      (check-contains! mono-str "c-item-tag" "tags render"))))

(deftest 'components-emit-named-semantic-tags
  "defcomponent auto-registers hyphenated tags and promotes generic root tags to the component name"
  (lambda ()
    (defcomponent 'zz/widget
      "A test widget with a generic div root."
      '((label string required))
      '(label "hi")
      (lambda (p) (list 'tag "div" 'class "zz-widget" 'text (component--get p 'label))))
    (let* ((w (component 'zz/widget '(label "hello")))
           (title (component 'ui/title '(text "Heading")))
           (badge (component 'ui/badge '(text "ok")))
           (tbl (component 'ui/table '(columns (("a")) rows (("1"))))))
      (check-equal! (plist-get w 'tag) "zz-widget" "package component promotes generic div to ns-name tag")
      (check-equal! (cadr (assoc "component" (plist-get w 'attrs))) "zz/widget" "component attr holds qualified name")
      (check-equal! (plist-get title 'tag) "c-title" "ui/title emits c-title")
      (check-equal! (plist-get badge 'tag) "c-status" "explicit semantic tag c-status is preserved")
      (check-equal! (plist-get tbl 'tag) "c-table" "ui/table emits c-table"))))
