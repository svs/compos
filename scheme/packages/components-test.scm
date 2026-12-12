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
