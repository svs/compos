;;; switch-test.scm --- Cmd-up and Cmd-down walk a window's stack.
;;;
;;; A walk shows each buffer at once, with no prompt. The order holds
;;; while the walk lasts, so each step goes one sheet deeper, and the
;;; window's history is the one a single switch would leave.

(domain! 'testing)
(effects! '(read write))

(define (t--walk-setup!)
  (for-each (lambda (b) (buffer-create b))
            '("*zz-walk-a*" "*zz-walk-b*" "*zz-walk-c*" "*zz-walk-d*"))
  (run-command "window-walk-end")
  (switch-to-buffer-here! "*zz-walk-d*")
  (set-window-prev-buffers! (active-window) '("*zz-walk-c*" "*zz-walk-b*" "*zz-walk-a*")))

(deftest 'a-window-walk-goes-deeper-each-step
  "two steps down reach the third sheet, not the first again"
  (lambda ()
    (t--walk-setup!)
    (window-walk! 1 #t)
    (check-equal! (window-buffer (active-window)) "*zz-walk-c*" "one step down")
    (window-walk! 1 #t)
    (check-equal! (window-buffer (active-window)) "*zz-walk-b*" "a second step goes deeper")
    (check-equal! (window-prev-buffers (active-window))
                  '("*zz-walk-d*" "*zz-walk-c*" "*zz-walk-a*")
                  "the history is one switch from d to b")
    (window-walk! -1 #t)
    (check-equal! (window-buffer (active-window)) "*zz-walk-c*" "a step up comes back")))

(deftest 'a-new-walk-starts-on-top
  "after the walk ends, the next step reaches the buffer the walk left"
  (lambda ()
    (t--walk-setup!)
    (window-walk! 1 #t)
    (window-walk! 1 #t)
    (run-command "window-walk-end")
    (window-walk! 1 #t)
    (check-equal! (window-buffer (active-window)) "*zz-walk-d*" "back to where the walk began")))

(deftest 'a-walk-up-from-the-top-wraps
  "up from the top of the stack reaches its bottom"
  (lambda ()
    (t--walk-setup!)
    (window-walk! -1 #t)
    (check-equal! (window-buffer (active-window)) "*zz-walk-a*" "the oldest sheet")))

;;; C-x b tabs: All, Group, Window. A row is (NAME PATH MODIFIED MODE
;;; GROUP-ID GROUP-IDS GROUP); a recent file has #f in each field.

(define t--tab-rows
  ;; (NAME PATH MODIFIED MODE GROUP-ID GROUP): every buffer holds one group id
  '(("a.scm" "/a.scm" #f "scheme-mode" "g1" #f)
    ("*chat:x:1*" #f #f "chat-mode" "g1" #f)
    ("b.md" "/b.md" #f "markdown-mode" "g2" #f)
    ("/old.txt" #f #f #f #f #f)))

(deftest 'the-tab-row-marks-the-tab
  "the tabs name every view and mark the one you are on"
  (lambda ()
    (check-equal! (switch-tab-row 'group) '(("All" #f) ("Group" #t) ("Window" #f) ("Pane" #f) ("Mode" #f)) "group")
    (check-equal! (switch-tab-row 'all) '(("All" #t) ("Group" #f) ("Window" #f) ("Pane" #f) ("Mode" #f)) "all")))

(deftest 'the-side-arrows-wrap-the-tabs
  "right from the last tab reaches the first, and left from the first the last"
  (lambda ()
    (check-equal! (switch-tab-step 'group 1) 'window "right")
    (check-equal! (switch-tab-step 'mode 1) 'all "right wraps")
    (check-equal! (switch-tab-step 'all -1) 'mode "left wraps")))

(deftest 'a-tab-keeps-its-own-rows
  "Group keeps the group's buffers and chats, All keeps every row"
  (lambda ()
    (check-equal! (map car (switch-tab-rows 'group t--tab-rows "g1" #f)) '("a.scm" "*chat:x:1*") "group")
    (check-equal! (length (switch-tab-rows 'all t--tab-rows "g1" #f)) 4 "all")
    (check-equal! (switch-tab-rows 'window t--tab-rows "g1" #f) '() "no window, no history")
    (check-equal! (switch-tab-rows 'group t--tab-rows #f #f) '() "no group")))

(deftest 'tab-locks-the-plain-prompt-to-its-tab
  "in C-x b's plain list, TAB keeps the rows on the chosen tab; TAB again unlocks"
  (lambda ()
    (for-each buffer-create '("*zz-lock-a*" "*zz-lock-b*"))
    (switch-to-buffer-here! "*zz-lock-a*")
    (switch-to-buffer-here! "*zz-lock-b*")
    (run-command "ibuffer-prompt")
    (let* ((tabs (lambda () (plist-get (minibuffer-state) 'tabs)))
           (current (lambda () (car (find cadr (tabs)))))
           (here (current))
           (rows (plist-get (minibuffer-state) 'candidates)))
      (run-command "minibuffer-complete")
      (check-equal! (map car (tabs)) (list here) "locked: the chosen tab alone")
      (run-command "minibuffer-rail-enter")
      (check-equal! (current) here "an arrow does not leave a locked tab")
      (check-equal! (plist-get (minibuffer-state) 'candidates) rows "the rows stay the tab's")
      (run-command "minibuffer-complete")
      (check-true! (> (length (tabs)) 1) "TAB again unlocks: every tab is back")
      (run-command "minibuffer-rail-enter")
      (check-false! (equal? (current) here) "unlocked, the arrow moves to the next tab"))
    (minibuffer-cancel!)))

(deftest 'the-buffer-prompt-orders-by-recent-use
  "C-x b leads with the buffer used last, not the window's own history"
  (lambda ()
    (for-each (lambda (n) (buffer-create n)) '("*zz-mru-a*" "*zz-mru-b*" "*zz-mru-c*"))
    (for-each switch-to-buffer-here! '("*zz-mru-a*" "*zz-mru-b*" "*zz-mru-c*"))
    (set-window-prev-buffers! (active-window) '("*zz-mru-a*"))
    (let* ((mine (lambda (names) (filter (lambda (n) (string-prefix? "*zz-mru-" n)) names)))
           (rows (mine (map car (switch-prompt-rows "*zz-mru-c*" (active-window)))))
           (bufs (mine (switch-prompt-buffers "*zz-mru-c*" #f (active-window)))))
      (check-equal! rows '("*zz-mru-b*" "*zz-mru-a*" "*zz-mru-c*") "rows: recent first, here last")
      (check-equal! bufs '("*zz-mru-b*" "*zz-mru-a*" "*zz-mru-c*") "buffers: recent first, here last"))))

;;; --- the modal switcher (M-x switch-to-buffer) -------------------------------
;;; A key is the command it is bound to, run in *switch*; typing is the
;;; query the typed keys would build.

(define *sm-buf* "*switch*")
(define *sm-names* '("*zz-ma*" "*zz-mb*" "*zz-md*" "*zz-mc*"))

(define (sm-key! key)
  (with-current-buffer *sm-buf* (lambda () (run-command (key-binding key)))))

(define (sm-rows) (map car (list-entries *sm-buf*)))
(define (sm-shown? b) (and (window-showing b) #t))

;; four buffers, the last one current, then the switcher; answers its window
(define (sm-open!)
  (for-each buffer-create *sm-names*)
  (test-one-window!)
  (switch-to-buffer-here! "*zz-mc*")
  (let ((home (active-window)))
    (run-command "switch-to-buffer")
    home))

(define (sm-cleanup!)
  (when (buffer-known? *sm-buf*) (buffer-kill! *sm-buf*))
  (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) *sm-names*)
  (set-frame-local! 'current-group #f)
  (test-one-window!))

(define (sm-has? rows part) (and (pair? (filter (lambda (r) (and (string? r) (string-contains? r part))) rows)) #t))

(deftest 'switch-modal-typing-narrows-and-a-reopen-starts-wide
  "the query narrows the rows, a shorter one widens them, and a reopen drops it"
  (lambda ()
    (sm-open!)
    (list-set-query! *sm-buf* "zz-m")
    (check-true! (sm-has? (sm-rows) "zz-ma") "zz-ma shown")
    (check-false! (sm-has? (sm-rows) "*scratch*") "scratch narrowed away")
    (list-set-query! *sm-buf* "zz-ma")
    (check-false! (sm-has? (sm-rows) "zz-mb") "zz-mb narrowed away")
    (list-set-query! *sm-buf* "zz-m")
    (check-true! (sm-has? (sm-rows) "zz-mb") "zz-mb back")
    (sm-key! "ESC")
    (sm-open!)
    (check-equal! (list-query *sm-buf*) "" "a reopen starts with no query")
    (sm-key! "ESC")
    (sm-cleanup!)))

(deftest 'switch-modal-keys-ride-the-footer
  "the key bar is the footer line, not a row"
  (lambda ()
    (sm-open!)
    (check-true! (string-contains? (buffer-local-value 'footer-line *sm-buf*) "C-o groups") "footer")
    (check-false! (string-contains? (buffer-text *sm-buf*) "RET switch") "not in the rows")
    (sm-key! "ESC")
    (sm-cleanup!)))

