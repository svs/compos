;;; panes-mode-test.scm --- the spec of the window model on the screen.
;;;
;;; panes-test.scm says what the model does, on the value alone. These few
;;; say only that the screen shows the model: its panes as windows, its
;;; focus as the selection, and that nothing but a door writes it.

(domain! 'testing)
(effects! '(write display))

(define (pmt-buffer! name mode)
  (test-buffer! name "text\n")
  (buffer-set-local! name 'mode-name mode)
  name)

(define (pmt-done! bufs)
  (panes-layout-forget!)
  (delete-other-windows!)
  (switch-to-buffer-here! "*scratch*")
  (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) bufs))

;; a group of A and C, laid out as a new group is: one pane each
(define (pmt-two-panes! id a c)
  (for-each (lambda (x) (buffer-add-group! x id)) (list a c))
  (switch-to-group! id)
  (delete-other-windows!)
  (switch-to-buffer-here! a)
  (panes--enter-group!)
  (panes-apply! (panes--default-layout (list a c))))

(deftest 'the-screen-shows-one-window-per-pane-left-to-right
  "each pane of the model is one window on the screen, in the model's order; the width each window gets is the model's (panes-test.scm)"
  (lambda ()
    (with-fresh-group "zz-panes-draw"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-pw-a" "zz-a-mode"))
              (c (pmt-buffer! "zz-pw-c" "zz-c-mode")))
          (unwind-protect
            (lambda ()
              (let* ((l (pmt-two-panes! id a c))
                                          (ws (window-list)))
                (check-equal! (map cadr ws) (list a c) "one window per pane, left to right")))
            (lambda () (pmt-done! (list a c)))))))))

(deftest 'the-selected-window-is-the-models-focus
  "select-window! moves the model's focus to the pane of that window"
  (lambda ()
    (with-fresh-group "zz-panes-focus"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-pf-a" "zz-a-mode"))
              (c (pmt-buffer! "zz-pf-c" "zz-c-mode")))
          (unwind-protect
            (lambda ()
              (let* ((l (pmt-two-panes! id a c))
                     (wc (panes-handle l (car (panes-pane-keys l (cadr (panes-pane-ids l)))))))
                (check-equal! (length (window-list)) 2 "two panes on screen")
                (select-window! wc)
                (check-equal! (panes-focus (panes-layout)) (cadr (panes-pane-ids l)) "the model's focus is the second pane")
                (check-equal! (active-window) wc "and the frame selected its window")))
            (lambda () (pmt-done! (list a c)))))))))

(deftest 'only-a-door-writes-the-model
  "a window change runs no hook that writes the model"
  (lambda ()
    (with-fresh-group "zz-panes-hooks"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-ph-a" "zz-a-mode"))
              (c (pmt-buffer! "zz-ph-c" "zz-c-mode")))
          (unwind-protect
            (lambda ()
              (pmt-two-panes! id a c)
              (let ((before (panes-layout)))
                (window-configuration-changed!)
                (check-equal! (panes-layout) before "the hooks left the model as it was"))
              (check-false! (member 'panes--reconcile! (hook-functions 'window-configuration-change-hook)) "no reconcile hook")
              (check-false! (member 'panes--note-focus! (hook-functions 'window-state-change-hook)) "no focus hook"))
            (lambda () (pmt-done! (list a c)))))))))

(deftest 'an-empty-model-over-a-live-frame-adopts-the-frame
  "the frame has one window and the group's model has no pane: the model takes the frame's window"
  (lambda ()
    (with-fresh-group "zz-panes-adopt-frame"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-af-a" "zz-a-mode")))
          (unwind-protect
            (lambda ()
              ;; one window first, then A in it: the other order can keep a
              ;; window that never showed A
              (delete-other-windows!)
              (switch-to-buffer-here! a)
              (panes-layout-set! (panes-empty))
              (let ((l (panes--ensure-layout!)))
                (check-equal! (panes-pane-count l) 1 "the empty model took the frame's window")
                (check-equal! (panes-window-buffer l (car (panes-top-windows l))) a "showing that window's buffer")))
            (lambda () (pmt-done! (list a)))))))))

(deftest 'an-empty-group-enters-as-a-blank-pane
  "a group with no docs and no chat gets one blank pane, never *scratch*"
  (lambda ()
    (with-fresh-group "zz-panes-empty-default"
      (lambda (id)
        (unwind-protect
          (lambda ()
            (advice-add! 'group-default-panes 'around 'zz-empty-default
              (lambda (next g) (if (equal? (group-resolve-id g) id) '() (next g))))
            (set-frame-local! 'current-group id)
            (panes-layout-forget!)
            (group-layout-enter! id #f)
            (let ((l (panes-layout)))
              (check-equal! (panes-pane-count l) 1 "one pane")
              (check-equal! (length (panes-visible l)) 0 "blank, no buffer")))
          (lambda ()
            (advice-remove! 'group-default-panes 'zz-empty-default)
            (set-frame-local! 'current-group #f)
            (pmt-done! '())))))))

(deftest 'coming-back-to-a-group-never-shows-another-groups-buffer
  "a window of A that comes to show B's buffer leaves A's model without it, so coming back to A never shows B's buffer"
  (lambda ()
    (with-fresh-group "zz-panes-seal-a"
      (lambda (ga)
        (with-fresh-group "zz-panes-seal-b"
          (lambda (gb)
            (let ((a1 (pmt-buffer! "zz-se-a1" "zz-a-mode"))
                  (a2 (pmt-buffer! "zz-se-a2" "zz-c-mode"))
                  (b1 (pmt-buffer! "zz-se-b1" "zz-b-mode")))
              (for-each (lambda (x) (buffer-add-group! x ga)) (list a1 a2))
              (buffer-add-group! b1 gb)
              (switch-to-group! ga)
              (delete-other-windows!)
              (switch-to-buffer-here! a1)
              (unwind-protect
                (lambda ()
                  (panes--enter-group!)
                  (switch-to-buffer! a2)
                  (panes-layout-set! (panes-show (panes-layout) (car (panes-top-windows (panes-layout))) b1))
                  (check-false! (member b1 (panes-buffers (panes-layout-of ga))) "A's model kept B's buffer out")
                  (check-true! (and (member a2 (panes-buffers (panes-layout-of ga))) #t) "and its own buffers in")
                  (switch-to-group! gb)
                  (switch-to-group! ga)
                  (check-false! (window-showing b1) "back in A, B's buffer is not on screen"))
                (lambda () (pmt-done! (list a1 a2 b1)))))))))))

(deftest 'a-saved-layout-shows-a-renamed-buffer
  "a layout holds buffer ids, and a rename keeps the id: the saved layout reads back the new name, even for a buffer made a moment ago"
  (lambda ()
    (let ((a (pmt-buffer! "zz-pr-a" "zz-a-mode"))
          (c (pmt-buffer! "zz-pr-c" "zz-c-mode")))
      (unwind-protect
        (lambda ()
          (let* ((saved (panes--with-ids (panes--default-layout (list a c))))
                 (stored (apply append (map (lambda (k) (plist-get (panes-window saved k) 'buffers))
                                            (panes-window-keys saved)))))
            (check-equal! (member a stored) #f "the layout stores ids, not names")
            (buffer-rename! a "zz-pr-a2")
            (check-equal! (map (lambda (k) (car (panes-window-buffers saved k))) (panes-window-keys saved))
                          (list "zz-pr-a2" c)
                          "the renamed buffer reads back under its new name")))
        (lambda () (pmt-done! (list "zz-pr-a2" a c)))))))

(deftest 'a-group-switch-draws-every-window-and-the-ring-leads-with-them
  "a switch into a group of two panes shows both windows, keeps the buffer of the group it left out of the layout, and puts the buffers it shows first in the recent ring"
  (lambda ()
    (with-fresh-group "zz-panes-land-home"
      (lambda (gh)
        (with-fresh-group "zz-panes-land"
          (lambda (id)
            (let ((a (pmt-buffer! "zz-pl-a" "zz-a-mode"))
                  (c (pmt-buffer! "zz-pl-c" "zz-c-mode"))
                  (home (pmt-buffer! "zz-pl-home" "zz-h-mode")))
              (unwind-protect
                (lambda ()
                  (pmt-two-panes! id a c)
                  (buffer-add-group! home gh)
                  (switch-to-group! gh)
                  (switch-to-buffer! home)
                  (switch-to-group! id)
                  (check-equal! (map cadr (window-list)) (list a c) "both windows of the layout are on screen")
                  (check-false! (member home (panes-buffers (panes-layout))) "the home buffer is not in the layout")
                  (let ((ring (list-head (buffer-list-mru) 3)))
                    (check-equal! (car ring) (window-buffer (active-window)) "the focused buffer leads the ring")
                    (check-true! (and (member a ring) (member c ring) #t) "both landed buffers come first")))
                (lambda () (pmt-done! (list a c home)))))))))))

(deftest 'a-layout-preview-draws-without-a-catalog-change
  "the first draw of a preview loads no package: a late load starts a second apropos build"
  (lambda ()
    (with-stubs (list (list 'window-layout-columns 3))
      (lambda ()
        (let ((gen (catalog-generation)))
          (panes--tile-preview '(1 1 1) #f)
          (check-equal! (catalog-generation) gen "the catalog generation stays the same"))))))

(deftest 'an-empty-pane-takes-the-hidden-window-of-the-mode
  "a buffer displayed from an empty pane brings its mode's window from behind another pane, stack and all, instead of a second window of that mode"
  (lambda ()
    (with-fresh-group "zz-panes-empty-hidden"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-ph-a" "zz-a-mode"))
              (c (pmt-buffer! "zz-ph-c" "zz-c-mode"))
              (a2 (pmt-buffer! "zz-ph-a2" "zz-a-mode")))
          (unwind-protect
            (lambda ()
              (let* ((l (pmt-two-panes! id a c))
                     (ids (panes-pane-ids l))
                     (ka (panes-mode-window l "zz-a-mode"))
                     ;; the zz-a-mode window goes behind c, its pane left empty
                     (drawn (panes-apply! (panes-move-window l ka (cadr ids) 1)))
                     (blank (plist-get (panes-pane drawn (car ids)) 'blank)))
                (check-true! (and ka blank #t) "a hidden zz-a-mode window and a blank pane")
                (buffer-add-group! a2 id)
                (select-window! blank)
                (display-buffer a2)
                (let ((after (panes-layout)))
                  (check-equal! (window-buffer (active-window)) a2 "the empty pane shows the buffer")
                  (check-equal! (length (filter (lambda (k) (equal? (panes-window-mode after k) "zz-a-mode"))
                                                (panes-window-keys after)))
                                1 "the mode keeps one window")
                  (check-true! (and (member a (panes-window-buffers after (panes-mode-window after "zz-a-mode"))) #t)
                               "its stack came along"))))
            (lambda () (pmt-done! (list a c a2)))))))))

(deftest 'a-command-run-from-an-empty-pane-shows-its-buffer-in-that-pane
  "a buffer displayed while the selection stands in an empty pane fills that pane, even when its mode has a window in another pane"
  (lambda ()
    (with-fresh-group "zz-panes-empty-cmd"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-pe-a" "zz-a-mode"))
              (c (pmt-buffer! "zz-pe-c" "zz-c-mode"))
              (a2 (pmt-buffer! "zz-pe-a2" "zz-a-mode")))
          (unwind-protect
            (lambda ()
              (let* ((l (pmt-two-panes! id a c))
                     (added (panes-add-empty-pane l #f))
                     (drawn (panes-apply! (car added)))
                     (blank (plist-get (panes-pane drawn (cadr added)) 'blank)))
                (select-window! blank)
                (display-buffer a2)
                (check-equal! (map cadr (window-list)) (list a c a2)
                              "the empty pane shows the buffer; the zz-a-mode window keeps its own")
                (check-equal! (window-buffer (active-window)) a2
                              "the selection stays in that pane")))
            (lambda () (pmt-done! (list a c a2)))))))))

(deftest 'pane-home-redraw-skips-hidden-cards
  "pane-home--redraw! does not re-render a hidden pane card"
  (lambda ()
    (let ((card (string-append "*pane card zz-" (number->string (monotonic-ms)) "*"))
          (renders 0))
      (buffer-create card)
      (with-current-buffer card (lambda () (set-mode! "pane-card-mode")))
      (advice-add! 'pane-card--render! 'before 'zz-pmt-card
        (lambda (b) (when (equal? b card) (set! renders (+ renders 1)))))
      (unwind-protect
        (lambda ()
          (check-true! (and (member card (pane-card--buffers)) #t) "found via meta.db")
          (pane-home--redraw!)
          (check-equal! renders 0 "hidden card not rendered"))
        (lambda ()
          (advice-remove! 'pane-card--render! 'zz-pmt-card)
          (buffer-kill! card))))))


(deftest 'layout-shares-hold-when-every-pane-has-the-same-non-one-share
  "a named layout's shares still apply when every pane holds the same non-1 share, while unequal manual shares stay"
  (lambda ()
    (let* ((r window-layout-chat-ratio)
           (base (panes-set-layout (panes-default-layout '("a.scm" "b.scm") (lambda (_) "text-mode")) 'two-chat))
           ;; drop to 2 panes and stamp both with the same non-1 share (e.g. 0.8 beside a sidebar)
           (ids (panes-pane-ids base))
           (two (if (> (length ids) 2) (panes-remove-pane base (caddr ids)) base))
           (ids2 (panes-pane-ids two))
           (uniform (panes-set-share (panes-set-share two (car ids2) 0.8) (cadr ids2) 0.8))
           (resized (panes-set-share uniform (car ids2) 1.6)))
      (check-equal! (panes-layout-shares uniform #t) (list (- 1 r) r)
                    "uniform non-1 shares still follow two-chat")
      (check-equal! (panes-layout-shares resized #t) (list (/ 2 3) (/ 1 3))
                    "unequal hand-resized shares stay"))))

(deftest 'column-count-is-never-grown-automatically
  "under capacity (2 panes in two-chat), display-beside, display-apart, detail, get-other-window and show-in-other-work-window never add a 3rd column"
  (lambda ()
    (with-fresh-group "zz-panes-no-grow"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-ng-list" "zz-list-mode"))
              (b (pmt-buffer! "zz-ng-chat" "zz-chat-mode"))
              (d (pmt-buffer! "zz-ng-detail" "zz-detail-mode"))
              (e (pmt-buffer! "zz-ng-extra" "zz-extra-mode")))
          (unwind-protect
            (lambda ()
              (for-each (lambda (x) (buffer-add-group! x id)) (list a b d e))
              (let* ((l (pmt-two-panes! id a b))
                     (l2 (panes-set-capacity (panes--put l 'layout 'two-chat) 3)))
                (panes-apply! l2)
                (check-equal! (panes-pane-count (panes-layout)) 2 "starts with 2 panes under capacity 3")
                (select-window! (window-showing a))
                (check-true! (number? (get-other-window)) "get-other-window returns an existing pane")
                (check-equal! (panes-pane-count (panes-layout)) 2 "get-other-window adds no column")
                (panes-display-beside! d a)
                (check-equal! (panes-pane-count (panes-layout)) 2 "display-beside adds no column")
                (check-equal! (window-buffer (active-window)) a "focus stays on list")
                (check-equal! (map cadr (window-list)) (list a d) "detail opened beside list, never covering it")
                (panes-display-apart! e (list a))
                (check-equal! (panes-pane-count (panes-layout)) 2 "display-apart adds no column")
                (show-in-other-work-window! b)
                (check-equal! (panes-pane-count (panes-layout)) 2 "show-in-other-work-window adds no column")))
            (lambda () (pmt-done! (list a b d e)))))))))

(deftest 'detail-prefers-blank-pane-over-covering-busy-pane
  "list in p1, blank in p2, chat in p3 (even with a hidden detail window behind p3): detail opens in blank p2 and leaves chat and list untouched"
  (lambda ()
    (with-fresh-group "zz-panes-detail-blank"
      (lambda (id)
        (let ((lst (pmt-buffer! "zz-db-list" "zz-list-mode"))
              (chat (pmt-buffer! "zz-db-chat" "zz-chat-mode"))
              (d1 (pmt-buffer! "zz-db-d1" "zz-detail-mode"))
              (d2 (pmt-buffer! "zz-db-d2" "zz-detail-mode")))
          (unwind-protect
            (lambda ()
              (for-each (lambda (x) (buffer-add-group! x id)) (list lst chat d1 d2))
              (let* ((l (pmt-two-panes! id lst chat))
                     (p1 (car (panes-pane-ids l)))
                     (p2-added (panes-add-empty-pane l p1))
                     (l (car p2-added))
                     (p3 (caddr (panes-pane-ids l)))
                     ;; put a hidden detail window behind chat in p3
                     (l (car (panes-add-window l p3 d1 "zz-detail-mode" #t))))
                (panes-apply! l)
                (select-window! (window-showing lst))
                (display-buffer-detail! d2 lst)
                (check-equal! (panes-pane-count (panes-layout)) 3 "column count stays 3")
                (check-equal! (map cadr (window-list)) (list lst d2 chat)
                              "detail filled the blank middle pane without covering list or chat")
                (check-equal! (window-buffer (active-window)) lst "focus stayed on list")))
            (lambda () (pmt-done! (list lst chat d1 d2)))))))))

(deftest 'agent-unrequested-display-and-switch-stay-silent
  "under an agent edit author, unrequested display-buffer and switch-to-buffer! never hijack windows or change column count"
  (lambda ()
    (with-fresh-group "zz-panes-agent-silent"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-as-user" "zz-user-mode"))
              (b (pmt-buffer! "zz-as-other" "zz-other-mode")))
          (unwind-protect
            (lambda ()
              (for-each (lambda (x) (buffer-add-group! x id)) (list a b))
              (switch-to-group! id)
              (delete-other-windows!)
              (switch-to-buffer-here! a)
              (panes--enter-group!)
              (let ((before-wins (window-list))
                    (before-active (active-window)))
                (with-edit-author "agent:zz-silent"
                  (lambda ()
                    (check-false! (display-buffer b) "unrequested display-buffer refused")
                    (check-false! (switch-to-buffer! b) "unrequested switch-to-buffer! refused")))
                (check-equal! (window-list) before-wins "user windows untouched")
                (check-equal! (active-window) before-active "user focus untouched")))
            (lambda () (pmt-done! (list a b)))))))))

(deftest 'notification-visit-respects-mode-affinity
  "clicking a notification for a chat while focused in a markdown pane opens the chat in the chat-mode pane without disturbing markdown or adding columns"
  (lambda ()
    (with-fresh-group "zz-panes-notif-affine"
      (lambda (id)
        (let ((doc (pmt-buffer! "zz-na-doc" "markdown-mode"))
              (c1 (pmt-buffer! "zz-na-c1" "chat-mode"))
              (c2 (pmt-buffer! "zz-na-c2" "chat-mode")))
          (unwind-protect
            (lambda ()
              (for-each (lambda (x) (buffer-add-group! x id)) (list doc c1 c2))
              (pmt-two-panes! id doc c1)
              (select-window! (window-showing doc))
              (switch-to-buffer-in-group! c2)
              (check-equal! (panes-pane-count (panes-layout)) 2 "column count stays 2")
              (check-equal! (map cadr (window-list)) (list doc c2) "chat opened in the chat-mode pane, leaving doc intact")
              (check-equal! (window-buffer (active-window)) c2 "focus moved to the notified chat"))
            (lambda () (pmt-done! (list doc c1 c2)))))))))

(deftest 'consolidate-never-creates-windows-for-unopened-modes-or-sidebars
  "panes-consolidate! merges open modes and joins loose buffers of those modes, never creating windows for unopened modes or pulling sidebar buffers into panes"
  (lambda ()
    (with-fresh-group "zz-panes-cons-clean"
      (lambda (id)
        (let ((doc (pmt-buffer! "zz-cc-doc" "markdown-mode"))
              (c1 (pmt-buffer! "zz-cc-c1" "chat-mode"))
              (c2 (pmt-buffer! "zz-cc-c2" "chat-mode"))
              (dormant (pmt-buffer! "zz-cc-old" "zz-dormant-mode"))
              (side (pmt-buffer! "zz-cc-side" "zz-side-mode")))
          (unwind-protect
            (lambda ()
              (buffer-set-local! side 'sidebar-status 'sidebar)
              (for-each (lambda (x) (buffer-add-group! x id)) (list doc c1 c2 dormant side))
              (pmt-two-panes! id doc c1)
              (panes-consolidate!)
              (let ((after (panes-layout)))
                (check-equal! (length (panes-window-keys after)) 2
                              "only the 2 open modes have windows; unopened mode and sidebar did not spawn windows")
                (check-true! (and (member c2 (panes-window-buffers after (panes-mode-window after "chat-mode"))) #t)
                             "loose chat buffer joined existing chat-mode window")
                (check-false! (panes-mode-window after "zz-dormant-mode") "unopened mode got no window")
                (check-false! (member side (panes-buffers after)) "sidebar buffer stayed out of panes")))
            (lambda () (pmt-done! (list doc c1 c2 dormant side)))))))))

(deftest 'app-open-routes-sidebar-listing-to-sidebar
  "app-open! opens a sidebar listing in the sidebar and its detail in an existing pane beside it"
  (lambda ()
    (with-fresh-group "zz-panes-app-side"
      (lambda (id)
        (let ((chat (pmt-buffer! "zz-as-chat" "chat-mode"))
              (side (pmt-buffer! "zz-as-list" "zz-list-mode"))
              (det (pmt-buffer! "zz-as-det" "zz-detail-mode")))
          (unwind-protect
            (lambda ()
              (buffer-set-local! side 'sidebar-status 'sidebar)
              (for-each (lambda (x) (buffer-add-group! x id)) (list chat side det))
              (let* ((l (panes-default-layout (list chat) panes--buffer-mode))
                     (added (panes-add-empty-pane l #f)))
                (switch-to-group! id)
                (panes-apply! (car added)))
              (app-open! side det)
              (check-equal! (sidebar-buffer) side "listing opened in sidebar")
              (check-false! (member side (panes-buffers (panes-layout))) "listing never entered panes")
              (check-true! (and (window-showing det) #t) "detail opened beside sidebar")
              (check-equal! (panes-pane-count (panes-layout)) 2 "column count stayed 2"))
            (lambda ()
              (when (sidebar-window) (sidebar-close!))
              (pmt-done! (list chat side det)))))))))

(deftest 'detail-family-consolidates-across-page-kinds
  "detail buffers of different page modes that share a detail-family consolidate into one window"
  (lambda ()
    (with-fresh-group "zz-panes-det-fam"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-df-cand" "zz-cand-mode"))
              (b (pmt-buffer! "zz-df-app" "zz-app-mode"))
              (c (pmt-buffer! "zz-df-chat" "chat-mode")))
          (unwind-protect
            (lambda ()
              (buffer-set-local! a 'detail-family "zz-ats-detail-mode")
              (buffer-set-local! b 'detail-family "zz-ats-detail-mode")
              (for-each (lambda (x) (buffer-add-group! x id)) (list a b c))
              (let* ((l (panes-default-layout (list a b c) (lambda (x) (buffer-local-value 'mode-name x)))))
                (switch-to-group! id)
                (panes-apply! l)
                (panes-consolidate!)
                (let ((after (panes-layout)))
                  (check-equal! (length (panes-window-keys after)) 2
                                "both detail kinds consolidated into one detail-family window plus chat")
                  (check-true! (and (panes-mode-window after "zz-ats-detail-mode") #t)
                               "detail-family window exists")
                  (check-true! (and (member b (panes-window-buffers after (panes-mode-window after "zz-ats-detail-mode"))) #t)
                               "both detail buffers share that window"))))
            (lambda () (pmt-done! (list a b c)))))))))

(deftest 'panes-resize-columns-updates-shares-and-keeps-focus
  "panes-resize-columns! sets dragged column shares, keeps focus, and survives two-pane plain snap"
  (lambda ()
    (with-fresh-group "zz-panes-drag"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-dr-a" "text-mode"))
              (b (pmt-buffer! "zz-dr-b" "text-mode"))
              (c (pmt-buffer! "zz-dr-c" "text-mode")))
          (unwind-protect
            (lambda ()
              (for-each (lambda (x) (buffer-add-group! x id)) (list a b c))
              (switch-to-group! id)
              (panes-apply! (panes-default-layout (list a b c) panes--buffer-mode))
              (let ((wa (window-showing a))
                    (wb (window-showing b))
                    (wc (window-showing c)))
                (select-window! wc)
                (check-true! (panes-resize-columns! (list (list wa 0.25) (list wb 0.45) (list wc 0.30)) wa wb)
                             "drag resize returned true")
                (let ((sh (panes-layout-shares (panes-layout) #t)))
                  (check-true! (< (abs (- (car sh) 0.25)) 0.001) "first column share updated")
                  (check-true! (< (abs (- (cadr sh) 0.45)) 0.001) "second column share updated")
                  (check-true! (< (abs (- (caddr sh) 0.30)) 0.001) "third column stayed 0.30"))
                (check-equal! (active-window) wc "active window did not move during drag"))
              ;; equal shares dragged on an asymmetric named layout (two-pane) must not snap back
              (panes-apply! (panes-set-layout (panes-default-layout (list a b) panes--buffer-mode) 'two-pane))
              (let ((wa (window-showing a)) (wb (window-showing b)))
                (panes-resize-columns! (list (list wa 0.5) (list wb 0.5)) wa wb)
                (let ((sh (panes-layout-shares (panes-layout) #t)))
                  (check-true! (< (abs (- (car sh) 0.5)) 0.002) "two-pane kept dragged 50/50 split")))
              ;; invalid inputs change nothing
              (check-false! (panes-resize-columns! '()) "empty column list returns #f")
              (check-false! (panes-resize-columns! (list (list 999999 0.5))) "unknown window returns #f"))
            (lambda () (pmt-done! (list a b c)))))))))

(deftest 'panes-resize-columns-handles-sidebar-and-stacked-columns
  "dragging the sidebar border saves clamped sidebar-width; dragging panes keeps sidebar-width; stacked column resizes by head"
  (lambda ()
    (with-fresh-group "zz-panes-drag-side"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-drs-a" "text-mode"))
              (b (pmt-buffer! "zz-drs-b" "text-mode"))
              (c (pmt-buffer! "zz-drs-c" "text-mode"))
              (side (pmt-buffer! "zz-drs-side" "text-mode"))
              (orig-w sidebar-width))
          (unwind-protect
            (lambda ()
              (buffer-set-local! side 'sidebar-status 'sidebar)
              (for-each (lambda (x) (buffer-add-group! x id)) (list a b c side))
              (switch-to-group! id)
              ;; stack b under a in column 1, c in column 2
              (let* ((l0 (panes-default-layout (list a c) panes--buffer-mode))
                     (p1 (car (panes-pane-ids l0)))
                     (sp (panes-split-below l0 p1))
                     (l1 (car (panes-add-window (car sp) (cadr sp) b "text-mode"))))
                (panes-apply! l1))
              (sidebar-show! side)
              (let ((sw (sidebar-window))
                    (wa (window-showing a))
                    (wb (window-showing b))
                    (wc (window-showing c)))
                (select-window! wc)
                ;; drag sidebar divider past 0.5 -> clamps to 0.5 and keeps focus
                (panes-resize-columns! (list (list sw 0.65) (list wb 0.20) (list wc 0.15)) sw wb)
                (check-equal! sidebar-width 0.5 "sidebar width clamped to 0.5")
                (check-equal! (active-window) wc "focus stayed on right pane")
                ;; drag divider between stacked column (wb) and right column (wc): sidebar-width untouched
                (panes-resize-columns! (list (list sw 0.30) (list wb 0.35) (list wc 0.15)) wb wc)
                (check-equal! sidebar-width 0.5 "dragging pane divider left sidebar-width untouched")
                (let ((sh (panes-layout-shares (panes-layout) #t)))
                  (check-true! (< (abs (- (car sh) 0.7)) 0.002) "stacked column head took 0.35/(0.35+0.15)")
                  (check-true! (< (abs (- (cadr sh) 0.3)) 0.002) "right column took 0.15/(0.35+0.15)"))))
            (lambda ()
              (when (sidebar-window) (sidebar-close!))
              (customize-save! 'sidebar-width orig-w)
              (pmt-done! (list a b c side)))))))))

(deftest 'frame-reattach-restores-panes-after-idle-expiry
  "when a frame reattaches with a fresh single window while its model holds multiple panes, frame-attached! restores the panes"
  (lambda ()
    (with-fresh-group "zz-panes-reattach"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-ra-a" "markdown-mode"))
              (c (pmt-buffer! "zz-ra-c" "chat-mode")))
          (unwind-protect
            (lambda ()
              (pmt-two-panes! id a c)
              (check-equal! (map cadr (window-list)) (list a c) "starts with two panes")
              ;; simulate idle frame expiry + fresh 1-window attach without changing the model
              (let ((saved (panes-layout)))
                (window-arrange! (list 'h '(1) (list (list (window-id-new!) a))))
                (check-equal! (length (window-list)) 1 "frame collapsed to one fresh leaf")
                (check-equal! (panes-layout) saved "model still remembers both panes")
                (check-true! (and (member 'panes--frame-attached! (hook-functions 'frame-attach-hook)) #t)
                             "panes--frame-attached! is registered on frame-attach-hook")
                (panes--frame-attached!)
                (check-equal! (map cadr (window-list)) (list a c) "panes--frame-attached! restored both panes")))
            (lambda () (pmt-done! (list a c)))))))))

(deftest 'buffer-move-consolidates-into-same-mode-window
  "buffer-next-pane moves a buffer into the target pane's same-mode window without mixing modes"
  (lambda ()
    (with-fresh-group "zz-panes-buf-move"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-bm-a" "markdown-mode"))
              (b (pmt-buffer! "zz-bm-b" "markdown-mode"))
              (c (pmt-buffer! "zz-bm-c" "chat-mode")))
          (unwind-protect
            (lambda ()
              (pmt-two-panes! id a c)
              (buffer-add-group! b id)
              (let* ((l (panes-layout))
                     (p1 (car (panes-pane-ids l)))
                     (p2 (cadr (panes-pane-ids l)))
                     (k1 (car (panes-pane-keys l p1)))
                     (kc (car (panes-pane-keys l p2))))
                (panes-apply! (panes-focus-window (panes-show l k1 b) k1))
                (check-equal! (window-buffer (active-window)) b "starts on b in p1")
                ;; Move b into p2 (only has chat-mode): opens a markdown window in p2, leaves chat untouched
                (run-command "buffer-next-pane")
                (let* ((l1 (panes-layout))
                       (p2-ks (panes-pane-keys l1 p2))
                       (km (car p2-ks)))
                  (check-equal! (panes-focus l1) p2 "focus moved to p2")
                  (check-equal! (window-buffer (active-window)) b "p2 shows b")
                  (check-equal! (panes-window-mode l1 km) "markdown-mode" "new window has markdown-mode")
                  (check-equal! (panes-window-buffers l1 kc) (list c) "chat window kept only c")
                  (check-equal! (panes-window-buffer l1 k1) a "p1 revealed previous buffer a")
                  ;; Bring chat window to front of p2, focus p1 (showing a), move a to p2: merges into hidden markdown window km
                  (panes-apply! (panes-focus-window (panes-raise l1 kc) k1))
                  (run-command "buffer-next-pane")
                  (let* ((l2 (panes-layout))
                         (md-wins (filter (lambda (k) (equal? (panes-window-mode l2 k) "markdown-mode"))
                                          (panes-pane-keys l2 p2))))
                    (check-equal! (length md-wins) 1 "p2 keeps only one markdown-mode window")
                    (check-equal! (car md-wins) km "consolidated into existing markdown window")
                    (check-equal! (panes-window-buffers l2 km) (list a b) "both markdown buffers share km")
                    (check-equal! (panes-window-buffers l2 kc) (list c) "chat window still untouched")))))
            (lambda () (pmt-done! (list a b c)))))))))

(deftest 'window-shift-and-board-move-merge-same-mode-by-default
  "window-next-pane and panes-board-move-row merge a moved window into a same-mode window in the target pane"
  (lambda ()
    (with-fresh-group "zz-panes-win-merge"
      (lambda (id)
        (let ((a (pmt-buffer! "zz-wm-a" "markdown-mode"))
              (b (pmt-buffer! "zz-wm-b" "markdown-mode"))
              (c (pmt-buffer! "zz-wm-c" "chat-mode")))
          (unwind-protect
            (lambda ()
              (pmt-two-panes! id a c)
              (buffer-add-group! b id)
              (let* ((l (panes-layout))
                     (p1 (car (panes-pane-ids l)))
                     (p2 (cadr (panes-pane-ids l)))
                     (k1 (car (panes-pane-keys l p1)))
                     (added (panes-add-window l p2 b "markdown-mode" #t))
                     (k2 (cadr added)))
                (panes-apply! (panes-focus-window (car added) k1))
                (check-true! pane-shift-merge-same-mode "pane-shift-merge-same-mode defaults to #t")
                ;; Test panes-board-move-row pure merge on the same layout
                (let* ((bm (panes-board-move-row (panes-layout) (panes-board--id "w" (panes-board-here-group) k1) p2))
                       (bm-md (filter (lambda (k) (equal? (panes-window-mode bm k) "markdown-mode"))
                                      (panes-pane-keys bm p2))))
                  (check-equal! (length bm-md) 1 "panes-board-move-row merges into one markdown window")
                  (check-equal! (panes-window-buffers bm (car bm-md)) (list a b) "board move puts source stack on top"))
                ;; Test live window-next-pane merge
                (run-command "window-next-pane")
                (let* ((l2 (panes-layout))
                       (md-wins (filter (lambda (k) (equal? (panes-window-mode l2 k) "markdown-mode"))
                                        (panes-pane-keys l2 p2))))
                  (check-equal! (length md-wins) 1 "window-next-pane merges into one markdown window")
                  (check-equal! (car md-wins) k2 "merged into p2's existing markdown window")
                  (check-equal! (panes-window-buffers l2 k2) (list a b) "moved window stack sits on top")
                  (check-equal! (window-buffer (active-window)) a "p2 shows moved buffer a"))))
            (lambda () (pmt-done! (list a b c)))))))))
