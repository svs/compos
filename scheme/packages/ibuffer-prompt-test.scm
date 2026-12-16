;;; ibuffer-prompt-test.scm --- the two forms of C-x b.
;;;
;;; ibuffer-prompt is the plain minibuffer list: the pool as candidates,
;;; no table. ibuffer-prompt-pretty is the ibuffer table in the minibuffer
;;; form: a dock at the bottom of the frame with its filter line in front.
;;;
;;; Every test opens a form by command, reads the dock and the prompt, and
;;; drives the prompt through the minibuffer commands. No test names a key.

(domain! 'testing)
(effects! '(write))

(define *ibp-bufs* '("*zz-ibp-a*" "*zz-ibp-b*" "*zz-ibp-c*"))

(define (ibp-drop-group! name)
  (when (group-record-by-name name) (group-record-delete! name)))

(define (ibp-reset!)
  (when (minibuffer-state) (minibuffer-cancel!))
  (when (float-open?) (float-close!))
  (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b)))
            (append *ibp-bufs* (list " *buffers*" "*zz-ibp-chat*")))
  ;; a group founded here brings a chat and a scratch along: take them away
  (for-each (lambda (b)
              (when (or (string-prefix? "*chat:zz-ibp" b) (string-prefix? "*scratch:zz-ibp" b))
                (buffer-kill! b)))
            (buffer-list))
  (ibp-drop-group! "zz-ibp-one")
  (ibp-drop-group! "zz-ibp-two")
  (delete-other-windows!))

;; a and b in group one, c in group two; the last switch was to b, and
;; the prompt opens from a
(define (ibp-setup!)
  (ibp-reset!)
  (let ((one (group-record-create! "zz-ibp-one"))
        (two (group-record-create! "zz-ibp-two")))
    (for-each (lambda (b) (test-buffer! b "")) *ibp-bufs*)
    (buffer-add-group! "*zz-ibp-a*" one)
    (buffer-add-group! "*zz-ibp-b*" one)
    (buffer-add-group! "*zz-ibp-c*" two)
    ;; shown through the mechanism a layout uses, which places without joining
    (switch-to-buffer-here! "*zz-ibp-c*")
    (switch-to-buffer-here! "*zz-ibp-b*")
    (switch-to-buffer-here! "*zz-ibp-a*")
    (set-frame-local! 'current-group one)
    (list one two)))

;; the table narrows after a delay; the flush applies the query now
(define (ibp-type! text)
  (minibuffer-change! text)
  (when *mb-list-flush* (*mb-list-flush*)))

(define (ibp-names view)
  (filter string? (list-entries view)))

;; the fixture's own rows: a group founded here brings its chat along
(define (ibp-mine view)
  (filter (lambda (b) (member b *ibp-bufs*)) (ibp-names view)))

(define (ibp-labels view)
  (map (lambda (e) (if (ibuffer-heading? e) (ibuffer-heading-label e) e))
       (list-entries view)))

;; the plain prompt's candidates, by label
(define (ibp-candidates)
  (map (lambda (r) (if (pair? r) (car r) r)) (minibuffer--filtered)))

(define (ibp-my-candidates)
  (filter (lambda (b) (member b *ibp-bufs*)) (ibp-candidates)))

;; the plain list opens on the group tab by default, which hides the stranger; these tests read the All tab
(define (ibp-open-plain!)
  (with-custom 'switch-buffer-initial-tab 'all (lambda () (run-command "ibuffer-prompt"))))

(deftest 'the-buffer-prompt-is-the-plain-minibuffer-list
  "ibuffer-prompt opens a candidate prompt over the pool: no table, no dock, no headings"
  (lambda ()
    (ibp-setup!)
    (ibp-open-plain!)
    (check-false! (float-open?) "no popup")
    (check-false! (buffer-known? " *buffers*") "no table")
    (check-contains! (plist-get (minibuffer-state) 'prompt) "default *zz-ibp-b*"
                     "the prompt names the buffer an empty RET takes")
    (check-equal! (ibp-my-candidates) '("*zz-ibp-b*" "*zz-ibp-c*" "*zz-ibp-a*")
                  "the window's history first, the buffer you are on last")
    (check-false! (member "zz-ibp-one" (ibp-candidates)) "a group name is not a candidate")
    (ibp-reset!)))

(deftest 'the-pretty-prompt-is-the-table-under-a-filter-line
  "ibuffer-prompt-pretty docks the ibuffer view at the bottom, its rows by group under the group's name, and the prompt in front"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (let ((w (window-showing " *buffers*")))
      (check-true! (and w #t) "the table has a window")
      (check-equal! (window-docked " *buffers*") w "the window is a dock, not a popup")
      (check-false! (float-open?) "nothing floats"))
    (check-equal! (buffer-local-value 'mode-name " *buffers*") "ibuffer-pretty-mode" "in ibuffer-pretty-mode")
    (check-equal! (plist-get (minibuffer-state) 'prompt) "Switch to: " "the prompt line is open")
    (list-set-filters! " *buffers*" (list (list "match" "zz-ibp-")))
    (let ((labels (ibp-labels " *buffers*")))
      (check-equal! (car labels) "zz-ibp-one" "this group leads, under its own name")
      (check-true! (and (member "zz-ibp-two" labels) #t) "the other group under its name")
      (check-equal! (ibp-mine " *buffers*") '("*zz-ibp-b*" "*zz-ibp-a*" "*zz-ibp-c*")
                    "the rows in the window's history order, the buffer you are on last in its group"))
    (ibp-reset!)))

(deftest 'typing-narrows-the-table-and-arrows-move-its-highlight
  "the prompt's change narrows the rows after the filter delay; next-candidate moves the table's highlight"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (ibp-type! "zz-ibp-")
    (check-equal! (ibp-mine " *buffers*") '("*zz-ibp-b*" "*zz-ibp-a*" "*zz-ibp-c*") "three rows match")
    ;; the table previewed in a floating card, which went with 43542652f;
    ;; listing-preview! skips a prompt's table, so nothing previews here
    (check-equal! (list-current " *buffers*") "*zz-ibp-b*" "the highlight starts on the first row")
    (run-command "minibuffer-next-candidate")
    (check-equal! (list-current " *buffers*") "*zz-ibp-a*" "and moves down a row")
    (run-command "minibuffer-previous-candidate")
    (check-equal! (list-current " *buffers*") "*zz-ibp-b*" "and back up")
    (ibp-type! "zz-ibp-c")
    (check-equal! (ibp-names " *buffers*") '("*zz-ibp-c*") "a longer query narrows further")
    (check-equal! (list-current " *buffers*") "*zz-ibp-c*" "over the heading, onto the row that matches")
    (ibp-reset!)))

(deftest 'typing-narrows-the-plain-prompt-and-previews-the-selection
  "the plain prompt narrows its candidates on change and shows the selected one in the invoking window"
  (lambda ()
    (ibp-setup!)
    (let ((home (active-window)))
      (ibp-open-plain!)
      (minibuffer-change! "zz-ibp-")
      (check-equal! (ibp-candidates) '("*zz-ibp-b*" "*zz-ibp-c*" "*zz-ibp-a*") "three candidates match")
      (check-equal! (plist-get (minibuffer-state) 'sel) 0 "the selection starts on the first")
      (check-equal! (window-buffer home) "*zz-ibp-b*" "and the invoking window previews it")
      (run-command "minibuffer-next-candidate")
      (check-equal! (window-buffer home) "*zz-ibp-c*" "the next candidate is previewed in turn")
      (minibuffer-cancel!)
      (check-equal! (window-buffer home) "*zz-ibp-a*" "cancel gives the window its buffer back"))
    (ibp-reset!)))

(deftest 'confirm-takes-the-row-and-brings-it-here
  "RET switches to the highlighted candidate; a buffer of another group takes the frame into its group, as the pretty form does (switch-to-buffer-in-chosen-pane!)"
  (lambda ()
    (let ((groups (ibp-setup!)))
      ;; c is in the other group: the All tab shows it
      (ibp-open-plain!)
      (minibuffer-change! "zz-ibp-c")
      (run-command "minibuffer-confirm")
      (check-false! (minibuffer-state) "the prompt is closed")
      (check-false! (float-open?) "nothing floats")
      (check-equal! (current-buffer) "*zz-ibp-c*" "the row is the current buffer")
      (check-equal! (frame-group) (cadr groups) "the frame entered the buffer's group")
      (check-false! (buffer-in-group? "*zz-ibp-c*" (car groups)) "and the buffer stays in its own group"))
    (ibp-reset!)))

(deftest 'confirm-in-the-table-takes-the-row-and-closes-the-dock
  "RET in the pretty form switches to the highlighted row, and the table and its dock go"
  (lambda ()
    (let ((groups (ibp-setup!)))
      (run-command "ibuffer-prompt-pretty")
      (ibp-type! "zz-ibp-c")
      (run-command "minibuffer-confirm")
      (check-false! (minibuffer-state) "the prompt is closed")
      (check-false! (window-showing " *buffers*") "the table is closed")
      (check-false! (buffer-known? " *buffers*") "and its buffer is gone")
      (check-equal! (current-buffer) "*zz-ibp-c*" "the row is the current buffer")
      (check-equal! (frame-group) (cadr groups) "the frame entered the buffer's group")
      (check-equal! (list-query " *buffers*") "" "the next open starts wide"))
    (ibp-reset!)))

(deftest 'cancel-closes-the-table-and-keeps-the-buffer
  "C-g closes the dock and the buffer you came from stays current"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (ibp-type! "zz-ibp-c")
    (minibuffer-cancel!)
    (check-false! (minibuffer-state) "the prompt is closed")
    ;; the table went with the prompt: a table left standing in a window is
    ;; no longer a dock to anything, so nothing would ever close it
    (check-false! (window-showing " *buffers*") "the table is not left standing")
    (check-false! (buffer-known? " *buffers*") "and its buffer is gone")
    (check-equal! (length (window-list)) 1 "the dock's pane went with it")
    (check-equal! (current-buffer) "*zz-ibp-a*" "the buffer you came from")
    (ibp-reset!)))

(deftest 'cancel-still-closes-the-table-after-c-x-1-under-the-prompt
  "C-x 1 under the prompt keeps the pane you work in (the dock is no pane of the model); C-g still closes the table and the work buffer stays"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (delete-other-windows!)
    (check-true! (and (window-showing "*zz-ibp-a*") #t) "the work pane stays")
    (check-true! (and (minibuffer-state) #t) "the prompt is still open")
    (minibuffer-cancel!)
    (check-false! (minibuffer-state) "the prompt is closed")
    (check-false! (window-showing " *buffers*") "the table is closed, not left standing")
    (check-false! (buffer-known? " *buffers*") "and its buffer is gone, the way q's own close leaves it")
    (check-equal! (current-buffer) "*zz-ibp-a*" "the window shows the buffer you came from")
    (ibp-reset!)))

(deftest 'the-prompt-dock-wears-no-chrome
  "a switcher you close in one keystroke shows no line numbers and no modeline"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (check-equal! (buffer-local-value 'line-numbers " *buffers*") "off" "no line numbers")
    (check-true! (string-contains? (buffer-local-value 'window-classes " *buffers*") "bare")
                 "the window wears the bare class")
    (check-true! (and (member '("TAB" "fold") (plist-get (minibuffer-state) 'legend)) #t)
                 "the prompt says the keys it answers")
    (ibp-reset!)))

(deftest 'the-prompt-folds-the-section-at-hand
  "TAB's command folds the section the highlight is in, and folds it back"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (ibp-type! "zz-ibp-")
    (check-equal! (ibp-mine " *buffers*") '("*zz-ibp-b*" "*zz-ibp-a*" "*zz-ibp-c*")
                  "both sections show their rows")
    (run-command "minibuffer-complete")
    (check-equal! (ibp-mine " *buffers*") '("*zz-ibp-c*")
                  "the first section stands for its rows")
    (run-command "minibuffer-complete")
    (check-equal! (ibp-mine " *buffers*") '("*zz-ibp-b*" "*zz-ibp-a*" "*zz-ibp-c*")
                  "and unfolds again")
    (ibp-reset!)))

(deftest 'the-prompt-cycles-what-a-section-is
  "the regroup command moves the table from group to mode and on to directory"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (check-equal! (ibuffer-grouping " *buffers*") 'group "the table starts by group")
    (run-command "minibuffer-regroup")
    (check-equal! (ibuffer-grouping " *buffers*") 'mode "then by mode")
    (run-command "minibuffer-regroup")
    (check-equal! (ibuffer-grouping " *buffers*") 'directory "then by directory")
    (ibp-reset!)))

(deftest 'the-prompt-jumps-section-to-section
  "the section commands land on the first row of the next section, never on a heading"
  (lambda ()
    (ibp-setup!)
    (run-command "ibuffer-prompt-pretty")
    (ibp-type! "zz-ibp-")
    (check-equal! (list-current " *buffers*") "*zz-ibp-b*" "the highlight starts in this group")
    (run-command "minibuffer-next-section")
    (check-equal! (list-current " *buffers*") "*zz-ibp-c*" "the next section's first row")
    (run-command "minibuffer-previous-section")
    (check-equal! (list-current " *buffers*") "*zz-ibp-b*" "and back to the first section's first row")
    (ibp-reset!)))

;;; --- from IbufferPickerTest (ExUnit) -----------------------------------------
;;; The picker is the ibuffer table in the minibuffer's dock. A key here is
;;; the command it is bound to, in the prompt while one is up.

(define (ip-setup!)
  (test-one-window!)
  (for-each (lambda (n) (unless (buffer-known? n) (buffer-create n))) '("*picker-home*" "*picker-target*"))
  (switch-to-buffer-here! "*picker-home*")
  (set! ibuffer-info #t) (set! ibuffer-pretty #t) (set! ibuffer-group-by 'group)
  (buffer-set-local! "*picker-target*" 'mode-name "text-mode"))

(define (ip-cleanup!)
  (when (minibuffer-state) (minibuffer-cancel!))
  (advice-remove! 'ibuffer-table-load! 'picker-test)
  (advice-remove! 'ibuffer-format 'picker-plain-test)
  (test-one-window!)
  (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) '("*picker-home*" "*picker-target*" " *buffers*")))

(define (ip-key! key)
  (with-current-buffer (if (minibuffer-state) (minibuffer-buffer) (window-buffer (active-window)))
    (lambda () (run-command (key-binding key)))))

(define (ip-has? s part) (and (string? s) (string-contains? s part) #t))

(deftest 'picker-opens-as-a-dock-and-format-switches-reuse-the-snapshot
  "the picker docks with named columns; toggling info and pretty loads no new snapshot"
  (lambda ()
    (ip-setup!)
    (run-command "ibuffer-prompt-pretty")
    (check-equal! (buffer-local-value 'window-shape " *buffers*") "minibuffer" "docked")
    (check-true! (integer? (buffer-local-value 'window-dock " *buffers*")) "a dock")
    (check-true! (ip-has? (buffer-text " *buffers*") "Buffer") "Buffer column")
    (check-true! (ip-has? (buffer-text " *buffers*") "Mode") "Mode column")
    (check-equal! (ibuffer-grouping " *buffers*") 'group "grouped")
    (let ((loads 0))
      (advice-add! 'ibuffer-table-load! 'before 'picker-test (lambda (buf names) (set! loads (+ loads 1))))
      (run-command "ibuffer-toggle-info")
      (check-false! (ip-has? (buffer-text " *buffers*") "Mode") "info off")
      (run-command "ibuffer-toggle-pretty")
      (check-equal! loads 0 "no new snapshot"))
    (minibuffer-cancel!)
    (check-equal! (window-buffer (active-window)) "*picker-home*" "back home")
    (check-false! (buffer-known? " *buffers*") "the dock is gone")
    (ip-cleanup!)))

(deftest 'picker-pretty-off-skips-rich-formatting
  "pretty off draws with theme faces and no rich metadata"
  (lambda ()
    (ip-setup!)
    (run-command "ibuffer-prompt-pretty")
    (let ((rich 0))
      (advice-add! 'ibuffer-format 'before 'picker-plain-test
        (lambda (row info? &optional group?) (set! rich (+ rich 1))))
      (ibuffer-set-render-option! " *buffers*" 'pretty #f)
      (list-redraw! " *buffers*")
      (check-equal! rich 0 "no rich format")
      (let ((records (format "~s" (buffer-local-value 'render-records " *buffers*"))))
        (check-true! (ip-has? records "f-dim") "theme faces")
        (check-false! (ip-has? records "ibuffer-size") "no size")
        (check-false! (ip-has? records "ibuffer-file") "no file")))
    (ip-cleanup!)))

(deftest 'picker-filters-on-metadata-and-RET-visits
  "typing narrows to the row, the row carries its CSS ranges, RET visits it"
  (lambda ()
    (ip-setup!)
    (run-command "ibuffer-prompt-pretty")
    (minibuffer-change! "picker-target")
    (*mb-list-flush*)
    (check-equal! (list-current " *buffers*") "*picker-target*" "the row")
    (let ((records (format "~s" (buffer-local-value 'render-records " *buffers*"))))
      (check-true! (ip-has? records "ibuffer-info ibuffer-mode") "mode range")
      (check-true! (ip-has? records "ibuffer-info ibuffer-file") "file range"))
    (ip-key! "RET")
    (check-equal! (window-buffer (active-window)) "*picker-target*" "visited")
    (check-false! (buffer-known? " *buffers*") "the dock is gone")
    (ip-cleanup!)))

(deftest 'picker-grouping-and-folding-keep-members
  "every grouping keeps the row, and a folded heading still holds its members"
  (lambda ()
    (ip-setup!)
    (run-command "ibuffer-prompt-pretty")
    (for-each (lambda (g)
                (ibuffer-set-grouping! g " *buffers*")
                (check-true! (and (member "*picker-target*" (filter string? (list-entries " *buffers*"))) #t)
                             (symbol->string g)))
              '(mode directory none group))
    (let* ((buf " *buffers*")
           (head (car (filter ibuffer-heading? (list-entries buf))))
           (key (ibuffer-heading-key head)))
      (ibuffer-toggle-fold! key buf)
      (let ((closed (car (filter (lambda (r) (and (ibuffer-heading? r) (equal? (ibuffer-heading-key r) key)))
                                 (list-entries buf)))))
        (check-true! (ibuffer-heading-folded? closed) "folded")
        (check-true! (pair? (ibuffer-heading-members closed)) "members kept")))
    (ip-cleanup!)))

(deftest 'ibuffer-management-shares-the-renderer-and-keeps-marks
  "the management view draws like the picker and keeps its marks"
  (lambda ()
    (ip-setup!)
    (run-command "ibuffer-pretty")
    (let ((view (window-buffer (active-window))))
      (check-equal! (buffer-local-value 'list-mode view) "ibuffer-pretty-mode" "mode")
      (check-true! (buffer-local-value 'ibuffer-heading-rows view) "headings")
      (check-true! (ip-has? (buffer-text view) "Buffer") "columns")
      (list-set-query! view "picker-target")
      (list-goto-index! view 1)
      (with-current-buffer view (lambda () (run-command "list-toggle-mark")))
      (check-equal! (list-mark-of view "*picker-target*") "*" "marked")
      (list-redraw! view)
      (check-true! (ip-has? (format "~s" (buffer-local-value 'render-records view)) "ibuffer-mode") "rich rows")
      (buffer-kill! view))
    (ip-cleanup!)))

(deftest 'ibuffer-stays-grouped-when-the-picker-is-not
  "C-x C-b groups its rows even with picker grouping and info off"
  (lambda ()
    (ip-setup!)
    (set! ibuffer-group-by 'none) (set! ibuffer-info #f)
    (run-command "ibuffer")
    (let ((view (window-buffer (active-window))))
      (check-equal! (buffer-local-value 'list-mode view) "ibuffer-mode" "mode")
      (check-false! (minibuffer-state) "no prompt")
      (check-equal! (ibuffer-grouping view) 'group "grouped")
      (check-true! (ip-has? (buffer-text view) "text-mode") "info shown")
      (check-true! (pair? (filter ibuffer-heading? (list-entries view))) "headings")
      (buffer-kill! view))
    (set! ibuffer-group-by 'group) (set! ibuffer-info #t)
    (ip-cleanup!)))

(deftest 'ibuffer-group-jumps-step-headings
  "ibuffer-next-group and ibuffer-previous-group step headings and leave scroll-other-window free"
  (lambda ()
    (ip-setup!)
    (run-command "ibuffer")
    (let ((view (window-buffer (active-window))))
      (buffer-set-local! view 'list-source-entries
        (list (ibuffer-table-heading "A" "a" "separator" '("*picker-home*")) "*picker-home*"
              (ibuffer-table-heading "B" "b" "separator" '("*picker-target*")) "*picker-target*"))
      (list-redraw! view)
      (list-goto-index! view 1)
      (with-current-buffer view
        (lambda ()
          (run-command "ibuffer-next-group")
          (check-equal! (ibuffer-heading-label (list-current view)) "B" "down")
          (run-command "ibuffer-previous-group")
          (check-equal! (ibuffer-heading-label (list-current view)) "A" "up")
          (run-command "ibuffer-previous-group")
          (check-equal! (ibuffer-heading-label (list-current view)) "A" "stops")))
      (let ((scroll-keys (filter (lambda (p)
                                   (member (cadr p) '("scroll-other-window" "scroll-other-window-down")))
                                 (global-keys))))
        (for-each (lambda (p)
                    (check-false! (keymap-lookup "ibuffer-mode-map" (car p))
                                  (string-append "ibuffer-mode-map leaves " (cadr p) " unshadowed")))
                  scroll-keys))
      (buffer-kill! view))
    (ip-cleanup!)))

(deftest 'C-x-b-is-plain-completion-that-previews-and-cancels
  "C-x b completes in the minibuffer with no list pane; typing previews, C-g restores, RET visits"
  (lambda ()
    (ip-setup!)
    (let ((before (map car (window-list))))
      (run-command (key-binding "C-x b"))
      (check-false! (mb-list-target) "no list pane")
      (check-false! (buffer-known? " *buffers*") "no dock")
      (check-equal! (map car (window-list)) before "the windows stay")
      (minibuffer-change! "picker-target")
      (check-equal! (window-buffer (active-window)) "*picker-target*" "preview")
      (ip-key! "C-g")
      (check-equal! (window-buffer (active-window)) "*picker-home*" "C-g restores")
      (run-command (key-binding "C-x b"))
      (minibuffer-change! "picker-target")
      (ip-key! "RET")
      (check-equal! (window-buffer (active-window)) "*picker-target*" "RET visits"))
    (ip-cleanup!)))

(deftest 'bare-candidates-use-filenames-and-disambiguate
  "a file row shows its name, and two of a name show their paths"
  (lambda ()
    (check-equal! (switch-bare-candidates '("/a/one.txt" "/b/two.txt" "/c/two.txt" "*scratch*"))
                  '(("one.txt" "/a/one.txt") ("/b/two.txt" "/b/two.txt") ("/c/two.txt" "/c/two.txt") ("*scratch*" "*scratch*"))
                  "labels")))

(deftest 'group-label-cache-reuses-and-invalidates
  "group labels are cached, and a new icon, name or format redraws them"
  (lambda ()
    (let* ((id (group-record-create! ":picker-cache-icon: Cache"))
           (saved-icons *name-icons*) (saved-format group-name-format) (renders 0))
      (name-icon! "picker-cache-icon" "A")
      (set! group-name-format "%n")
      (advice-add! 'group-name-segments 'before 'picker-cache-test (lambda (id) (set! renders (+ renders 1))))
      (ibuffer-table-group-labels)
      (set! renders 0)
      (ibuffer-table-group-labels)
      (check-equal! renders 0 "reused")
      (name-icon! "picker-cache-icon" "B")
      (check-equal! (cadr (assoc id (ibuffer-table-group-labels))) "B Cache" "new icon")
      (group-record-update! id 'name ":picker-cache-icon: Renamed")
      (check-equal! (cadr (assoc id (ibuffer-table-group-labels))) "B Renamed" "new name")
      (set! group-name-format "[%n]")
      (check-equal! (cadr (assoc id (ibuffer-table-group-labels))) "[B Renamed]" "new format")
      (advice-remove! 'group-name-segments 'picker-cache-test)
      (group-record-delete! id)
      (set! *name-icons* saved-icons)
      (set! group-name-format saved-format))))

(deftest 'group-icons-resolve-in-the-snapshot
  "a group's icon is resolved when the table loads"
  (lambda ()
    (ip-setup!)
    (let ((id (group-record-create! ":group: Picker icons")))
      (buffer-set-local! "*picker-target*" 'group-id id)
      (ibuffer-table-load! "*picker-home*" '("*picker-target*"))
      (check-equal! (nth 3 (ibuffer-table-data "*picker-home*" "*picker-target*"))
                    (string-append (mode-icon "groups-mode") " Picker icons") "label")
      (group-record-delete! id))
    (ip-cleanup!)))

(deftest 'ibuffer-format-clips-and-counts-bytes
  "a row formats purely, clips its columns and gives UTF-8 byte ranges"
  (lambda ()
    (let* ((r (list-format-template (ibuffer-format '("x" "café λ" "text-mode" "研究" #t "/x" #f 1024) #t) #t))
           (text (car r)) (fields (cadr r)))
      (check-true! (<= (string-length text) 128) "clipped")
      (check-true! (string-prefix? "* " text) "modified mark")
      (check-equal! (substring-bytes text (car (cadr fields)) (cadr (cadr fields)))
                    (string-pad-right "café λ" 38) "the name field by bytes"))))
