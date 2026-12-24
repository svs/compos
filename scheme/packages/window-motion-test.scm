;;; window-motion-test.scm --- geometric focus motion, and the swap that carries a buffer.
;;;
;;; focus-move! selects the neighbor in a direction; window-swap! trades
;;; buffers with that neighbor and follows the buffer. Both read
;;; window-rects, so the tests read the same rects to name the two panes.
;;; No test here names a key: the commands are the behaviour.

(domain! 'testing)
(effects! '(write))

(define t--wm-left "*zz-wm-left*")
(define t--wm-right "*zz-wm-right*")

;; Two panes side by side: t--wm-left in the left pane, t--wm-right in the
;; right pane, the left pane active. Returns (LEFT-ID RIGHT-ID).
(define (t--wm-setup!)
  (delete-other-windows!)
  (test-buffer! t--wm-left "left")
  (test-buffer! t--wm-right "right")
  (switch-to-buffer! t--wm-left)
  (split-window! 'h 0.5)
  (let* ((rs (window-rects))
         (a (car rs)) (b (cadr rs))
         (left (if (< (list-ref a 2) (list-ref b 2)) a b))
         (right (if (equal? left a) b a)))
    (select-window! (car right))
    (switch-to-buffer! t--wm-right)
    (select-window! (car left))
    (switch-to-buffer! t--wm-left)
    (list (car left) (car right))))

(define (t--wm-done!)
  (delete-other-windows!)
  (buffer-kill! t--wm-left)
  (buffer-kill! t--wm-right))

(deftest 'focus-selects-the-neighbor-and-comes-back
  "focus-move! right selects the right pane; focus-move! left returns to the left pane"
  (lambda ()
    (let ((panes (t--wm-setup!)))
      (focus-move! 'right)
      (check-equal! (active-window) (cadr panes) "the right pane is active")
      (check-equal! (current-buffer) t--wm-right "the right pane's buffer is current")
      (focus-move! 'left)
      (check-equal! (active-window) (car panes) "the left pane is active again")
      (check-equal! (current-buffer) t--wm-left "the left pane's buffer is current")
      (t--wm-done!))))

(deftest 'focus-commands-are-the-motion-by-name
  "run-command next-pane and previous-pane move between the panes, with no key"
  (lambda ()
    (let ((panes (t--wm-setup!)))
      (run-command "next-pane")
      (check-equal! (active-window) (cadr panes) "next-pane selects the right pane")
      (run-command "previous-pane")
      (check-equal! (active-window) (car panes) "previous-pane selects the left pane")
      (t--wm-done!))))

(deftest 'arrow-chord-spells-emacs-modifiers-as-key-specs
  "arrow-chord turns Emacs modifier symbols into this keymap's spelling"
  (lambda ()
    (check-equal! (arrow-chord #f "<left>") "S-<left>" "no modifier means shift")
    (check-equal! (arrow-chord 'super "<up>") "s-<up>" "one symbol")
    (check-equal! (arrow-chord '(shift super) "<right>") "s-S-<right>" "a list, in the keymap's order")
    (check-equal! (arrow-chord '(control meta) "<down>") "C-M-<down>" "control before meta")))

;; The installer is tested on a chord no production keymap uses, and the
;; test removes what it installs.
(define t--wm-test-mods '(control meta super shift))

(deftest 'focus-default-keybindings-installs-the-four-arrows
  "focus-default-keybindings binds each arrow under MODIFIERS to its focus command"
  (lambda ()
    (focus-default-keybindings t--wm-test-mods)
    (check-equal! (key-binding (arrow-chord t--wm-test-mods "<left>")) "previous-pane" "left")
    (check-equal! (key-binding (arrow-chord t--wm-test-mods "<down>")) "focus-down" "down")
    (window-default-keybindings t--wm-test-mods)
    (check-equal! (key-binding (arrow-chord t--wm-test-mods "<right>"))
                  "window-next-pane" "the swap installer replaces the same chord")
    (for-each (lambda (dir) (global-unset-key (arrow-chord t--wm-test-mods (string-append "<" dir ">"))))
              '("left" "right" "up" "down"))
    (check-false! (key-binding (arrow-chord t--wm-test-mods "<left>")) "the test chord is free again")))

(deftest 'focus-stays-put-at-the-edge
  "focus-move! toward no neighbor leaves the active window as it is"
  (lambda ()
    (let ((panes (t--wm-setup!)))
      (check-false! (panes--pane-toward (panes-layout) 'left) "nothing is left of the left pane")
      (focus-move! 'left)
      (check-equal! (active-window) (car panes) "the left pane stays active")
      (check-equal! (current-buffer) t--wm-left "its buffer stays current")
      (t--wm-done!))))

(deftest 'window-swap-moves-the-logical-window-and-follows-it
  "window-swap! moves both logical window identities between panes, including their complete stacks"
  (lambda ()
    (let* ((panes (t--wm-setup!))
           (left (car panes))
           (right (cadr panes))
           (left-stack (window-prev-buffers left))
           (right-stack (window-prev-buffers right)))
      (window-swap! 'right)
      (let* ((rs (window-rects))
             (left-rect (car (filter (lambda (r) (equal? (car r) left)) rs)))
             (right-rect (car (filter (lambda (r) (equal? (car r) right)) rs))))
        (check-equal! (active-window) left "the same logical window stays active")
        (check-equal! (current-buffer) t--wm-left "its buffer stays at rest in that window")
        (check-true! (> (list-ref left-rect 2) (list-ref right-rect 2))
                     "that window now occupies the right pane")
        (check-equal! (window-prev-buffers left) left-stack "its stack came along")
        (check-equal! (window-prev-buffers right) right-stack "the displaced stack stayed whole")
        (t--wm-done!)))))

(deftest 'focus-left-right-reaches-sidebar-across-editable-buffer
  "focus-left and focus-right step into a left or right sidebar across an editable buffer without arming editing state, and previous-pane/next-pane reach it too"
  (lambda ()
    (let* ((saved-side sidebar-side)
           (saved-group (and (boundp 'frame-group) (frame-group)))
           (g (group-record-create! "zz-wm-sidebar"))
           (side "*zz-wm-side*")
           (mid "*zz-wm-mid*")
           (right "*zz-wm-right-pane*"))
      (test-buffer! side "sidebar")
      (test-buffer! mid "editable middle")
      (test-buffer! right "right pane")
      (buffer-set-read-only! mid #f)
      (buffer-set-local! side 'sidebar-status 'sidebar)
      (for-each (lambda (b) (buffer-add-group! b g)) (list side mid right))
      (unwind-protect
        (lambda ()
          (customize-set! 'sidebar-side "left")
          (switch-to-group! g)
          (panes-apply! (panes-default-layout (list mid right) panes--buffer-mode))
          (sidebar-show! side)
          (let ((sw (sidebar-window))
                (wm (window-showing mid))
                (wr (window-showing right)))
            ;; Start in right pane, cross editable middle pane into left sidebar
            (select-window! wr)
            (editing-state-off! mid)
            (run-command "focus-left")
            (editing--after-command! "focus-left")
            (check-equal! (active-window) wm "first focus-left lands on editable middle pane")
            (check-equal! (editing-state? mid) #f "focus-left keeps middle pane in movement state")
            (run-command "focus-left")
            (editing--after-command! "focus-left")
            (check-equal! (active-window) sw "second focus-left enters left sidebar")
            ;; Step back out of left sidebar into middle pane, then right pane
            (run-command "focus-right")
            (editing--after-command! "focus-right")
            (check-equal! (active-window) wm "focus-right leaves left sidebar to middle pane")
            (check-equal! (editing-state? mid) #f "focus-right keeps middle pane in movement state")
            (run-command "focus-right")
            (editing--after-command! "focus-right")
            (check-equal! (active-window) wr "second focus-right reaches right pane")
            ;; previous-pane and next-pane also reach and leave the sidebar
            (select-window! wm)
            (run-command "previous-pane")
            (check-equal! (active-window) sw "previous-pane enters left sidebar")
            (run-command "next-pane")
            (check-equal! (active-window) wm "next-pane leaves left sidebar")
            ;; Right sidebar: focus-right enters from rightmost pane, focus-left leaves
            (customize-set! 'sidebar-side "right")
            (select-window! wr)
            (run-command "focus-right")
            (check-equal! (active-window) (sidebar-window) "focus-right enters right sidebar")
            (run-command "focus-left")
            (check-equal! (active-window) wr "focus-left leaves right sidebar to rightmost pane")))
        (lambda ()
          (when (sidebar-window) (sidebar-close!))
          (customize-set! 'sidebar-side saved-side)
          (when (and saved-group (boundp 'switch-to-group!)) (switch-to-group! saved-group))
          (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) (list side mid right))
          (when (boundp 'group-record-delete!) (group-record-delete! g)))))))

(deftest 'focus-from-sidebar-returns-to-stacked-pane
  "stepping into the sidebar from a lower pane in a stacked column and stepping back returns to that lower pane"
  (lambda ()
    (let* ((saved-side sidebar-side)
           (saved-group (and (boundp 'frame-group) (frame-group)))
           (g (group-record-create! "zz-wm-sidebar-stack"))
           (side "*zz-wm-st-side*")
           (top "*zz-wm-st-top*")
           (bot "*zz-wm-st-bot*"))
      (test-buffer! side "sidebar")
      (test-buffer! top "top")
      (test-buffer! bot "bottom")
      (buffer-set-local! side 'sidebar-status 'sidebar)
      (for-each (lambda (b) (buffer-add-group! b g)) (list side top bot))
      (unwind-protect
        (lambda ()
          (customize-set! 'sidebar-side "left")
          (switch-to-group! g)
          (let* ((l0 (panes-default-layout (list top) panes--buffer-mode))
                 (p1 (car (panes-pane-ids l0)))
                 (sp (panes-split-below l0 p1))
                 (l1 (car (panes-add-window (car sp) (cadr sp) bot "text-mode"))))
            (panes-apply! l1))
          (sidebar-show! side)
          (let ((sw (sidebar-window))
                (wb (window-showing bot)))
            (select-window! wb)
            (run-command "focus-left")
            (check-equal! (active-window) sw "focus-left from lower stacked pane enters sidebar")
            (run-command "focus-right")
            (check-equal! (active-window) wb "focus-right returns to lower stacked pane")))
        (lambda ()
          (when (sidebar-window) (sidebar-close!))
          (customize-set! 'sidebar-side saved-side)
          (when (and saved-group (boundp 'switch-to-group!)) (switch-to-group! saved-group))
          (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) (list side top bot))
          (when (boundp 'group-record-delete!) (group-record-delete! g)))))))
