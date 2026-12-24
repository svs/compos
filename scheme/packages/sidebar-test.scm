;;; sidebar-test.scm --- sidebar window classes and 3D visual stylesheet.

(require 'sidebar)
(require 'panes-mode)

(domain! 'testing)
(effects! '(write))

(define (sb-test--buf tag)
  (let ((name (string-append "*zz-sb-" tag "-" (number->string (monotonic-ms)) "*")))
    (buffer-create name)
    name))

(deftest 'sidebar-stamps-and-clears-window-class-without-clobbering
  "Showing a buffer in the sidebar adds sidebar classes, switching moves them, and closing clears them while preserving other classes"
  (lambda ()
    (let* ((saved-side sidebar-side)
           (saved-refs sidebar-buffers)
           (saved-group (and (boundp 'frame-group) (frame-group)))
           (work (sb-test--buf "work"))
           (s1 (sb-test--buf "one"))
           (s2 (sb-test--buf "two"))
           (g (group-record-create! "sidebar-visual-test")))
      (buffer-add-group! work g)
      (buffer-add-group! s1 g)
      (buffer-add-group! s2 g)
      (buffer-set-local! s1 'window-class "writing")
      (buffer-set-local! s1 'sidebar-status 'sidebar)
      (buffer-set-local! s2 'sidebar-status 'sidebar)
      (unwind-protect
        (lambda ()
          (customize-set! 'sidebar-side "left")
          (switch-to-group! g)
          (panes-apply! (panes-default-layout (list work) panes--buffer-mode))
          ;; Showing s1 in the left sidebar stamps sidebar + sidebar-left and keeps "writing"
          (sidebar-show! s1)
          (check-equal! (buffer-local-value 'window-class s1) "writing sidebar sidebar-left"
                        "left sidebar stamps sidebar classes and preserves existing class")
          ;; Switching the sidebar to s2 clears s1 and stamps s2
          (sidebar-show! s2)
          (check-equal! (buffer-local-value 'window-class s1) "writing"
                        "replaced sidebar buffer loses sidebar classes and keeps its own")
          (check-equal! (buffer-local-value 'window-class s2) "sidebar sidebar-left"
                        "new sidebar buffer gets sidebar classes")
          ;; Changing sidebar-side to right flips the side class on the live sidebar buffer
          (customize-set! 'sidebar-side "right")
          (check-equal! (buffer-local-value 'window-class s2) "sidebar sidebar-right"
                        "changing sidebar-side updates the live sidebar class")
          ;; Closing the sidebar removes the sidebar classes
          (sidebar-close!)
          (check-equal! (buffer-local-value 'window-class s2) #f
                        "closing the sidebar clears its window-class"))
        (lambda ()
          (when (sidebar-window) (sidebar-close!))
          (customize-set! 'sidebar-side saved-side)
          (set! sidebar-buffers saved-refs)
          (when (and saved-group (boundp 'switch-to-group!))
            (switch-to-group! saved-group))
          (when (buffer-known? work) (buffer-kill! work))
          (when (buffer-known? s1) (buffer-kill! s1))
          (when (buffer-known? s2) (buffer-kill! s2))
          (when (boundp 'group-record-delete!) (group-record-delete! g)))))))

(deftest 'sidebar-style-renders-3d-recess-and-follows-theme
  "The sidebar stylesheet installs 3D recessed styling without restricting width and adapts shadow strength across dark and light themes"
  (lambda ()
    (let ((saved-theme (theme-current)))
      (unwind-protect
        (lambda ()
          (theme-apply! "emacs-dark")
          (let ((dark-css (style-css 'sidebar)))
            (check-true! (string-search "c-window.window.sidebar.sidebar-left" dark-css)
                         "dark stylesheet targets left sidebar")
            (check-true! (string-search "linear-gradient" dark-css)
                         "dark stylesheet draws directional recessed lighting")
            (check-true! (string-search "inset -28px" dark-css)
                         "dark stylesheet casts a layered 3D overhang shadow")
            (check-true! (string-search "rgba(0, 0, 0, 0.78)" dark-css)
                         "dark theme uses deep dark-mode shadow edge")
            (check-false! (string-search "max-width" dark-css)
                          "stylesheet does not restrict sidebar width"))
          (theme-apply! "compos-dark")
          (let ((sculpted-css (style-css 'sidebar)))
            (check-equal! (sidebar--surface-mode) 'sculpted-dark
                          "near-black themes use sculpted-dark 3D mode")
            (check-true! (string-search "l + 0.052" sculpted-css)
                         "sculpted-dark lifts sidebar ground off near-black canvas")
            (check-true! (string-search "10px 0 26px" sculpted-css)
                         "sculpted-dark casts an outward 3D drop shadow across the seam")
            (check-true! (string-search "rgba(255, 255, 255, 0.16)" sculpted-css)
                         "sculpted-dark adds a bright machined edge bevel"))
          (theme-apply! "paper")
          (let ((light-css (style-css 'sidebar)))
            (check-equal! (sidebar--surface-mode) 'light
                          "light themes use recessed light mode")
            (check-true! (string-search "rgba(0, 0, 0, 0.22)" light-css)
                         "light theme adapts shadow edge for light surfaces")
            (check-true! (string-search "rgba(255, 255, 255, 0.72)" light-css)
                         "light theme uses bright specular bevel highlight")))
        (lambda ()
          (when saved-theme (theme-apply! saved-theme)))))))

(deftest 'sidebar-state-persists-across-desktop-globals-restore
  "desktop-globals saves sidebar-window, sidebar-group, and sidebars so focus-left still reaches the sidebar after restore"
  (lambda ()
    (let* ((saved-side sidebar-side)
           (saved-group (and (boundp 'frame-group) (frame-group)))
           (work (sb-test--buf "persist-work"))
           (side (sb-test--buf "persist-side"))
           (g (group-record-create! "sidebar-persist-test")))
      (buffer-add-group! work g)
      (buffer-add-group! side g)
      (buffer-set-local! side 'sidebar-status 'sidebar)
      (unwind-protect
        (lambda ()
          (customize-set! 'sidebar-side "left")
          (switch-to-group! g)
          (panes-apply! (panes-default-layout (list work) panes--buffer-mode))
          (sidebar-show! side)
          (let* ((sw (sidebar-window))
                 (ww (window-showing work))
                 (entry (assoc 'sidebar-state (desktop-globals))))
            (check-true! (and entry #t) "desktop-globals carries sidebar-state")
            ;; Simulate restart clearing frame locals while window tree stays
            (set-frame-local! 'sidebar-window #f)
            (set-frame-local! 'sidebar-group #f)
            (set-frame-local! 'sidebars '())
            (check-false! (sidebar-window) "cleared locals hide sidebar-window")
            (desktop-global! 'sidebar-state (cadr entry))
            (check-equal! (sidebar-window) sw "restored sidebar-window matches live window")
            (select-window! ww)
            (run-command "focus-left")
            (check-equal! (active-window) sw "focus-left reaches restored sidebar")))
        (lambda ()
          (when (sidebar-window) (sidebar-close!))
          (customize-set! 'sidebar-side saved-side)
          (when (and saved-group (boundp 'switch-to-group!)) (switch-to-group! saved-group))
          (when (buffer-known? work) (buffer-kill! work))
          (when (buffer-known? side) (buffer-kill! side))
          (when (boundp 'group-record-delete!) (group-record-delete! g)))))))
