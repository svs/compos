;;; apps-test.scm --- an app instance is a set, not a screen region.
;;;
;;; Two instances of the same app are open at once, and one of the first
;;; instance's buffers is not on screen. That is the case every
;;; position-based or name-prefix-based answer gets wrong, so it is the
;;; case these tests set up.

(domain! 'testing)
(effects! '(write display))

(define (t--apps-clean!)
  (for-each (lambda (b) (when (string-prefix? "*zz-app" b) (buffer-kill! b)))
            (buffer-list))
  (let ((stale (group-resolve-id "zz-app-destination")))
    (when stale (group-record-delete! stale))))

;; one window on *scratch*, our buffers gone, the group gone: before and after
(define (t--apps-with thunk)
  (t--apps-clean!)
  (switch-to-buffer-here! "*scratch*")
  (run-command "delete-other-windows")
  (let ((out (thunk)))
    (t--apps-clean!)
    (switch-to-buffer! "*scratch*")
    (run-command "delete-other-windows")
    out))

;; instance one: a home on screen and a detail that is not.
;; instance two: a home of the same app, on screen beside it.
(define (t--apps-two-instances!)
  (test-buffer! "*zz-app-one-home*" "one")
  (test-buffer! "*zz-app-one-detail*" "one detail")
  (test-buffer! "*zz-app-two-home*" "two")
  (app-claim! "*zz-app-one-home*" "zz-app:one" 'home)
  (app-claim! "*zz-app-one-detail*" "zz-app:one" 'detail)
  (app-claim! "*zz-app-two-home*" "zz-app:two" 'home)
  (switch-to-buffer-here! "*zz-app-one-home*")
  (split-window! 'h)
  (other-window!)
  (switch-to-buffer-here! "*zz-app-two-home*"))

(deftest 'app-windows-answers-one-instance
  "the sibling instance's window beside it is not this app's window"
  (lambda ()
    (t--apps-with
      (lambda ()
        (t--apps-two-instances!)
        (let ((wins (app-windows "zz-app:one")))
          (check-equal! (length wins) 1 "instance one has one window")
          (check-equal! (cadr (car wins)) "*zz-app-one-home*"
                        "and it is instance one's home"))))))

(deftest 'app-buffers-counts-the-hidden-one
  "the detail nobody is looking at still belongs to the instance"
  (lambda ()
    (t--apps-with
      (lambda ()
        (t--apps-two-instances!)
        (let ((bufs (app-buffers "zz-app:one")))
          (check-equal! (length bufs) 2 "the home and the hidden detail")
          (check-equal! (and (member "*zz-app-one-detail*" bufs) #t) #t
                        "the hidden detail is in the set"))))))

(deftest 'app-id-of-nothing-matches-nothing
  "an unclaimed buffer has no instance, and #f is not an instance"
  (lambda ()
    (t--apps-with
      (lambda ()
        (test-buffer! "*zz-app-plain*" "plain")
        (check-equal! (app-id "*zz-app-plain*") #f "an unclaimed buffer")
        (check-equal! (app-buffers #f) #f "#f enumerates nothing")
        (check-equal! (app-windows #f) #f "and matches no window")))))

(deftest 'app-move-buffers-takes-the-whole-instance
  "every buffer of the instance moves; the sibling instance stays put"
  (lambda ()
    (t--apps-with
      (lambda ()
        (t--apps-two-instances!)
        (let ((before (buffer-group "*zz-app-two-home*"))
              (moved (app-move-buffers! "zz-app:one" "zz-app-destination")))
          (check-equal! (length moved) 2 "both of instance one's buffers moved")
          (let ((gid (group-resolve-id "zz-app-destination")))
            (check-equal! (buffer-group "*zz-app-one-home*") gid
                          "the home is in the destination")
            (check-equal! (buffer-group "*zz-app-one-detail*") gid
                          "so is the hidden detail")
            (check-equal! (buffer-group "*zz-app-two-home*") before
                          "the sibling instance did not move")))))))

(deftest 'app-move-buffers-leaves-the-frame-alone
  "membership moved, not the user's view of it"
  (lambda ()
    (t--apps-with
      (lambda ()
        (t--apps-two-instances!)
        (let ((before (window-list))
              (here (active-window)))
          (app-move-buffers! "zz-app:one" "zz-app-destination")
          (check-equal! (window-list) before "the same windows show the same buffers")
          (check-equal! (active-window) here "and focus never left"))))))

(deftest 'app-layout-starts-at-the-app-start-pane
  "the index goes to the starting pane and the page to the next; what was there waits behind, no pane re-tiles"
  (lambda ()
    (t--apps-with
      (lambda ()
        (let ((group (frame-local 'current-group)) (target (panes-current-layout)))
          (set-frame-local! 'current-group #f)
          (test-buffer! "*zz-app-work-a*" "a")
          (test-buffer! "*zz-app-work-b*" "b")
          (test-buffer! "*zz-app-three-home*" "home")
          (test-buffer! "*zz-app-three-detail*" "detail")
          (app-claim! "*zz-app-three-home*" "zz-app:three" 'home)
          (app-claim! "*zz-app-three-detail*" "zz-app:three" 'detail)
          ;; the tile is the columns layout with two panes; choosing the
          ;; layout again would fill its third from the group (panes-choose-layout!)
          (panes-tile! 'columns '("*zz-app-work-a*" "*zz-app-work-b*"))
          (select-window! (window-showing "*zz-app-work-b*"))
          (app-layout! "zz-app:three")
          (check-equal! (map cadr (window-list))
                        '("*zz-app-three-home*" "*zz-app-three-detail*")
                        "the first pane holds the index and the next the page")
          (app-start-pane! "zz-app:three" 1)
          (app-layout! "zz-app:three")
          (check-equal! (map cadr (window-list))
                        '("*zz-app-work-a*" "*zz-app-three-home*" "*zz-app-three-detail*")
                        "from pane 1 the index goes there, the page to a pane added after it, and the first pane shows what waited")
          (set! *app-start-panes* '())
          (panes-choose-layout! target)
          (set-frame-local! 'current-group group))))))

(deftest 'app-open-shows-the-listing-in-the-window-you-are-in
  "from the middle pane, the listing takes your pane and the detail the pane beside it; swap and hide touch only the app's windows"
  (lambda ()
    (t--apps-with
      (lambda ()
        (let ((group (frame-local 'current-group)) (target (panes-current-layout)))
          (set-frame-local! 'current-group #f)
          (test-buffer! "*zz-app-work-a*" "a")
          (test-buffer! "*zz-app-work-b*" "b")
          (test-buffer! "*zz-app-work-c*" "c")
          (test-buffer! "*zz-app-open-home*" "home")
          (test-buffer! "*zz-app-open-detail*" "detail")
          (app-claim! "*zz-app-open-home*" "zz-app:open" 'home)
          (app-claim! "*zz-app-open-detail*" "zz-app:open" 'detail)
          (panes-tile! 'columns '("*zz-app-work-a*" "*zz-app-work-b*" "*zz-app-work-c*"))
          (panes-choose-layout! 'columns)
          (select-window! (window-showing "*zz-app-work-b*"))
          (app-open! "*zz-app-open-home*" "*zz-app-open-detail*")
          (check-equal! (map cadr (window-list))
                        '("*zz-app-work-a*" "*zz-app-open-home*" "*zz-app-open-detail*")
                        "the listing takes the window you were in and the detail the pane beside it")
          (check-equal! (window-buffer (active-window)) "*zz-app-open-home*" "the listing has the focus")
          (check-equal! (panes-current-layout) 'columns "the layout is the one you chose")
          (check-equal! (app-swap-windows! "zz-app:open") #t "app-swap-windows swaps")
          (check-equal! (map cadr (window-list))
                        '("*zz-app-work-a*" "*zz-app-open-detail*" "*zz-app-open-home*")
                        "the listing and the page trade panes; the other pane stays")
          (check-equal! (window-buffer (active-window)) "*zz-app-open-home*" "the focus stays on the listing")
          (check-equal! (app-hide-detail-buffers! "zz-app:open") '("*zz-app-open-detail*") "the page is hidden")
          (check-equal! (window-showing "*zz-app-open-detail*") #f "no window shows the page")
          (check-true! (buffer-exists? "*zz-app-open-detail*") "the page stays alive")
          (check-equal! (window-buffer (active-window)) "*zz-app-open-home*" "the listing keeps the focus")
          (panes-choose-layout! target)
          (set-frame-local! 'current-group group))))))

(deftest 'detail-ensure-ux-adds-anchor-mode-and-keys-bar
  "detail--ensure-ux! turns on anchor-mode for block detail buffers and supplies a default keys footer"
  (lambda ()
    (let ((buf "*zz-det-ux*"))
      (buffer-create buf)
      (buffer-set-text! buf "Title\nBody" #t)
      (buffer-set-local! buf 'render-mode "blocks")
      (buffer-set-local! buf 'render-blocks (list (list 'tag "div" 'lines '(1 2) 'anchor-name "Title")))
      (detail--ensure-ux! buf)
      (check-true! (minor-mode-on? buf "anchor-mode") "anchor-mode enabled automatically")
      (check-true! (pair? (anchor-list buf)) "anchors derived from render-blocks")
      (check-true! (pair? (buffer-local-value 'footer-line-blocks buf)) "default keys bar drawn in footer")
      (buffer-kill! buf))))

(deftest 'index-forwards-unbound-keys-to-detail-buffer
  "unbound single keys and multi-key chords in a read-only index run in its open detail buffer while focus stays on the index"
  (lambda ()
    (let ((saved (window-buffer (active-window)))
          (ix "*zz-fwd-index*")
          (dt "*zz-fwd-detail*")
          (ran '()))
      (define-mode "zz-fwd-index-mode" (lambda () (buffer-set-read-only! (current-buffer) #t)))
      (define-mode "zz-fwd-detail-mode" (lambda () (buffer-set-read-only! (current-buffer) #t)))
      (define-command "zz-fwd-index-own" "index cmd" (lambda () (set! ran (cons (list 'ix (current-buffer)) ran))))
      (define-command "zz-fwd-detail-act" "detail cmd" (lambda () (set! ran (cons (list 'dt (current-buffer)) ran))))
      (define-command "zz-fwd-detail-chord" "detail chord" (lambda () (set! ran (cons (list 'chord (current-buffer)) ran))))
      (mode-keys! "zz-fwd-index-mode" '(("<f9> a" "zz-fwd-index-own")))
      (mode-keys! "zz-fwd-detail-mode" '(("z" "zz-fwd-detail-act") ("<f9> b" "zz-fwd-detail-act") ("<f9> c x" "zz-fwd-detail-chord")))
      (test-buffer! ix "row 1\n")
      (test-buffer! dt "detail body\n")
      (with-current-buffer ix (lambda () (set-mode! "zz-fwd-index-mode")))
      (with-current-buffer dt (lambda () (set-mode! "zz-fwd-detail-mode")))
      (panes-tile! 'columns (list ix dt))
      (select-window! (window-showing ix))
      (display-buffer-detail! dt ix)
      (select-window! (window-showing ix))
      ;; index's own key stays on the index
      (key-dispatch! "<f9>")
      (key-dispatch! "a")
      (check-equal! ran (list (list 'ix ix)) "index binding runs on index")
      ;; bare unbound letter forwards to detail while focus stays on index
      (key-dispatch! "z")
      (check-equal! (and (pair? ran) (car ran)) (list 'dt dt) "bare unbound letter runs in detail buffer")
      (check-equal! (window-buffer (active-window)) ix "focus stays in index after bare letter")
      ;; unbound chord forwards to detail while focus stays on index
      (key-dispatch! "<f9>")
      (key-dispatch! "b")
      (check-equal! (and (pair? ran) (car ran)) (list 'dt dt) "unbound key runs in detail buffer")
      (check-equal! (window-buffer (active-window)) ix "focus stays in index")
      ;; unbound multi-key chord forwards prefix and runs in detail
      (key-dispatch! "<f9>")
      (key-dispatch! "c")
      (key-dispatch! "x")
      (check-equal! (and (pair? ran) (car ran)) (list 'chord dt) "multi-key chord runs in detail buffer")
      (check-equal! (window-buffer (active-window)) ix "focus still stays in index")
      ;; writable buffer never forwards
      (buffer-set-read-only! ix #f)
      (check-false! (detail-forward-lookup ix '("<f9>" "b")) "writable buffer does not forward")
      (buffer-kill! dt)
      (buffer-kill! ix)
      (when (and saved (buffer-exists? saved)) (switch-to-buffer! saved)))))

(deftest 'detail-mode-adds-detail-view-class-and-padding-style
  "detail-mode stamps detail-view on window-class without clobbering other classes, and detail CSS pads detail pages"
  (lambda ()
    (let ((buf "*zz-app-detail-pad*"))
      (buffer-create buf)
      (buffer-set-local! buf 'window-class "custom-pane")
      (enable-minor-mode! buf "detail-mode")
      (check-equal! (buffer-local-value 'window-class buf) "custom-pane detail-view"
                    "enabling detail-mode appends detail-view")
      (detail--set-live! buf #t)
      (check-equal! (buffer-local-value 'window-class buf) "custom-pane detail-view detail-live"
                    "detail-live preserves detail-view")
      (disable-minor-mode! buf "detail-mode")
      (check-equal! (buffer-local-value 'window-class buf) "custom-pane detail-live"
                    "disabling detail-mode removes only detail-view")
      (let ((css (style-css 'detail)))
        (check-contains! css ".window.detail-view .blocks-view" "detail CSS pads block detail views")
        (check-contains! css ".window.detail-view .blocks-scroll > .c-page" "detail CSS avoids double-padding ui/page")
        (check-contains! css ".window.detail-view.no-nums .buf .line" "detail CSS pads plain-text detail buffers"))
      (buffer-kill! buf))))
