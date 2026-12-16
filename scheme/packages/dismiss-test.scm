;;; dismiss-test.scm --- q dismisses what a buffer opened, then the buffer.
;;;
;;; A key here is the command it is bound to, run in the active window.

(domain! 'testing)
(effects! '(write))

(define *dz-names* '("zz-dismiss-parent" "zz-dismiss-child" "zz-dismiss-grandchild"
                     "zz-dismiss-hidden" "zz-dismiss-under"))

(define (dz-setup!)
  (customize-set! 'autolayout-mode #f)
  (panes-choose-layout! #f)
  (test-one-window!)
  (set-frame-local! 'current-group #f)
  (for-each (lambda (b)
              (when (buffer-known? b) (buffer-kill! b))
              (buffer-create b) (buffer-append! b "read me\n")
              (buffer-set-read-only! b #t))
            *dz-names*)
  (switch-to-buffer-here! "zz-dismiss-parent")
  (set-window-prev-buffers! (active-window) '())
  (define-command "zz-dismiss-parent-back"
    (lambda () (buffer-set-local! "zz-dismiss-parent" 'back-called #t)))
  (local-set-key "q" "zz-dismiss-parent-back"))

(define (dz-cleanup!)
  (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b)))
            (cons "zz-dismiss-renamed" *dz-names*))
  (test-one-window!))

;; what pressing KEY runs: the binding in the active window's buffer, run there
(define (dz-key! key)
  ;; the dispatcher syncs dismiss-mode to what is on screen before a key
  (dismiss-sync-visible!)
  (with-current-buffer (window-buffer (active-window))
    (lambda () (run-command (key-binding key)))))

(define (dz-home-with-foreign-under!)
  (let ((home (group-ensure-record! "zz-dismiss-home"))
        (away (group-ensure-record! "zz-dismiss-away")))
    (buffer-add-group! "zz-dismiss-parent" home)
    (buffer-add-group! "zz-dismiss-child" home)
    (buffer-add-group! "zz-dismiss-under" away)
    (switch-to-buffer-here! "zz-dismiss-child")
    (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
    (set-frame-local! 'current-group home)
    home))

(for-each
  (lambda (command)
    (deftest (string->symbol (string-append command "-skips-foreign-predecessors"))
      "leaving a child goes back to its parent, past a buffer from another group"
      (lambda ()
        (dz-setup!)
        (dz-home-with-foreign-under!)
        (set-window-prev-buffers! (active-window) '("zz-dismiss-under" "zz-dismiss-parent"))
        (run-command command)
        (check-equal! (current-buffer) "zz-dismiss-parent" "back at the parent")
        (check-equal! (window-prev-buffers (active-window)) '() "no history left")
        (check-true! (buffer-known? "zz-dismiss-under") "the foreign buffer lives")
        (dz-cleanup!))))
  '("dismiss-buffer" "quit-window" "dired-quit"))

(deftest 'dismiss-ungrouped-history-cannot-enter-a-group
  "a special buffer with no group in the history is skipped"
  (lambda ()
    (dz-setup!)
    (let ((home (group-ensure-record! "zz-dismiss-home")))
      (buffer-add-group! "zz-dismiss-parent" home)
      (buffer-add-group! "zz-dismiss-child" home)
      (let ((g (buffer-group "zz-dismiss-under")))
        (when g (buffer-remove-group! "zz-dismiss-under" g)))
      (buffer-set-local! "zz-dismiss-under" 'special #t)
      (switch-to-buffer-here! "zz-dismiss-child")
      (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
      (set-frame-local! 'current-group home)
      (set-window-prev-buffers! (active-window) '("zz-dismiss-under" "zz-dismiss-parent"))
      (run-command "dismiss-buffer")
      (check-equal! (current-buffer) "zz-dismiss-parent" "the parent, not the special buffer"))
    (dz-cleanup!)))

(deftest 'dismiss-first-entry-into-a-group-starts-without-history
  "switching into a group does not bring the departing window's history"
  (lambda ()
    (dz-setup!)
    (let ((home (group-ensure-record! "zz-dismiss-first-entry"))
          (away (group-ensure-record! "zz-dismiss-first-away")))
      (buffer-add-group! "zz-dismiss-parent" home)
      (buffer-add-group! "zz-dismiss-under" away)
      (switch-to-buffer-here! "zz-dismiss-under")
      (set-frame-local! 'current-group away)
      (switch-to-group! home)
      (check-equal! (window-prev-buffers (active-window)) '() "no inherited history")
      (check-equal! (current-buffer) "zz-dismiss-parent" "the group's buffer"))
    (dz-cleanup!)))

(deftest 'dismiss-a-mode-declares-itself-dismissible
  "mode-dismissible! turns dismiss-mode on, and q still runs the mode's own command"
  (lambda ()
    (dz-setup!)
    (define-mode "zz-dismiss-view-mode" (lambda () #t))
    (mode-dismissible! "zz-dismiss-view-mode")
    (mode-keys! "zz-dismiss-view-mode" '(("q" "zz-dismiss-parent-back")))
    (set-mode! "zz-dismiss-view-mode")
    (dismiss-sync-visible!)
    (check-true! (buffer-dismissible? "zz-dismiss-parent") "dismissible")
    (check-true! (minor-mode-on? "zz-dismiss-parent" "dismiss-mode") "dismiss-mode on")
    (dz-key! "q")
    (check-true! (buffer-local-value 'back-called "zz-dismiss-parent") "the mode's q ran")
    (set-mode! "fundamental-mode")
    (local-set-key "q" "zz-dismiss-parent-back")
    (dismiss-sync-visible!)
    (check-false! (buffer-dismissible? "zz-dismiss-parent") "no longer dismissible")
    (dz-cleanup!)))

(deftest 'dismiss-unwinds-children-before-the-parent
  "q closes the grandchild, then the child, then runs the parent's q"
  (lambda ()
    (dz-setup!)
    (switch-to-buffer-here! "zz-dismiss-child")
    (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
    (switch-to-buffer-here! "zz-dismiss-grandchild")
    (buffer-child! "zz-dismiss-child" "zz-dismiss-grandchild")
    (dz-key! "q")
    (check-equal! (current-buffer) "zz-dismiss-child" "back at the child")
    (check-false! (buffer-known? "zz-dismiss-grandchild") "grandchild gone")
    (dz-key! "q")
    (check-equal! (current-buffer) "zz-dismiss-parent" "back at the parent")
    (check-false! (buffer-known? "zz-dismiss-child") "child gone")
    (check-false! (buffer-local-value 'back-called "zz-dismiss-parent") "the parent's q waits")
    (dz-key! "q")
    (check-true! (buffer-local-value 'back-called "zz-dismiss-parent") "then it runs")
    (dz-cleanup!)))

(deftest 'dismiss-the-prompt-table-is-not-a-reading-surface
  "the buffer table behind C-x b's prompt does not take dismiss-mode"
  (lambda ()
    (dz-setup!)
    (run-command "ibuffer-prompt")
    (check-true! (and (minibuffer-state) #t) "the prompt is up")
    (check-false! (buffer-dismissible? " *buffers*") "not dismissible")
    (check-false! (minor-mode-on? " *buffers*" "dismiss-mode") "no dismiss-mode")
    (minibuffer-cancel!)
    (dz-cleanup!)))

(deftest 'dismiss-a-writable-buffer-keeps-typing-q
  "q types in a writable buffer even when it owns a child"
  (lambda ()
    (dz-setup!)
    (local-set-key "q" "self-insert-command")
    (buffer-set-read-only! "zz-dismiss-parent" #f)
    (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
    (dismiss-sync-visible!)
    (check-equal! (key-binding "q") "self-insert-command" "q is still self-insert")
    (check-true! (buffer-known? "zz-dismiss-child") "the child lives")
    (dz-cleanup!)))

(deftest 'dismiss-browse-mode-keeps-its-cursor
  "browse-mode is one of the modes that navigate by point"
  (lambda ()
    (check-true! (and (member "browse-mode" *dismiss-caret-modes*) #t) "listed")))

(deftest 'dismiss-a-reused-name-is-not-adopted
  "killing a child and creating a buffer of the same name does not make it a child"
  (lambda ()
    (dz-setup!)
    (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
    (buffer-kill! "zz-dismiss-child")
    (buffer-create "zz-dismiss-child")
    (check-equal! (buffer-children "zz-dismiss-parent") '() "no children")
    (check-false! (buffer-parent "zz-dismiss-child") "no parent")
    (dz-cleanup!)))

(deftest 'dismiss-ownership-rejects-cycles
  "a parent cannot become its child's child"
  (lambda ()
    (dz-setup!)
    (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
    (check-equal! (car (eval-string-safe "(buffer-child! \"zz-dismiss-child\" \"zz-dismiss-parent\")")) 'error "refused")
    (check-equal! (buffer-parent "zz-dismiss-child") "zz-dismiss-parent" "unchanged")
    (dz-cleanup!)))

(deftest 'dismiss-rename-keeps-ownership
  "renaming parent or child keeps both sides via buffer ids without a rename hook"
  (lambda ()
    (dz-setup!)
    (check-false! (member 'relations--renamed! (hook-functions 'buffer-renamed-hook))
                  "buffer-relations needs no rename hook")
    (buffer-child! "zz-dismiss-parent" "zz-dismiss-child")
    (rename-buffer! "zz-dismiss-parent" "zz-dismiss-renamed")
    (restore-buffer-runtime! "zz-dismiss-child")
    (check-equal! (buffer-parent "zz-dismiss-child") "zz-dismiss-renamed" "child knows renamed parent")
    (check-equal! (buffer-children "zz-dismiss-renamed") '("zz-dismiss-child") "parent knows child")
    (rename-buffer! "zz-dismiss-child" "zz-dismiss-child-renamed")
    (check-equal! (buffer-parent "zz-dismiss-child-renamed") "zz-dismiss-renamed" "renamed child knows parent")
    (check-equal! (buffer-children "zz-dismiss-renamed") '("zz-dismiss-child-renamed") "parent knows renamed child")
    (buffer-kill! "zz-dismiss-child-renamed")
    (dz-cleanup!)))
