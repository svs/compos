;;; telemetry-test.scm --- Scheme telemetry policy.

(domain! 'testing)
(effects! '(read write execute))

(deftest 'scheme-telemetry-reads-shared-task-events
  "the Scheme package reads normalized scheduler measurements"
  (lambda ()
    (telemetry-clear!)
    (let ((task (task-spawn (lambda () 42))))
      (task-await task)
      (task-cancel! task))
    (check-true!
      (wait-until (lambda () (pair? (telemetry-events 10))) 500 5)
      "the collector receives the task event")
    (let ((row (car (telemetry-events 10))))
      (check-equal! (plist-get row 'kind) "task" "the row names its event kind")
      (check-equal! (plist-get row 'status) "ok" "the row includes task status")
      (check-true! (number? (plist-get row 'duration-ms)) "the row includes duration"))
    (telemetry-clear!)))

(deftest 'scheme-telemetry-formats-list-cells
  "the Scheme package owns the visible table policy"
  (lambda ()
    (let ((cells
            (telemetry--cells "*unused*"
              (list 'kind "lane" 'time-ms 1000 'duration-ms 300
                    'queue-ms 12 'backlog 4 'owner ":ui"
                    'label "eval apropos" 'status "ok"))))
      (check-equal! (car (nth 1 cells)) "scheme" "a row with no layer is a scheme row")
      (check-equal! (cadr (nth 1 cells)) "telemetry-scheme" "the layer wears its face")
      (check-equal! (nth 2 cells) ":ui" "the table shows the logical owner")
      (check-equal! (nth 3 cells) "eval apropos" "the table shows the complete job")
      (check-equal! (nth 4 cells) (list "▇▇▇▇▇▇" "warn") "a slow bar is full and warns")
      (check-equal! (car (nth 5 cells)) "300" "slow duration receives a face")
      (check-equal! (car (nth 7 cells)) "" "a row with no trace shows none"))))

(deftest 'scheme-telemetry-shows-every-layer-with-its-trace
  "a browser or live row shows its layer, its detail, and its trace id"
  (lambda ()
    (let ((cells
            (telemetry--cells "*unused*"
              (list 'kind "push" 'layer "browser" 'time-ms 1000 'duration-ms 80
                    'queue-ms 30 'backlog 0 'owner "frame f-1"
                    'label "intent insertText" 'status "ok"
                    'tid "ab12:7" 'detail "patch 50ms 2048b"))))
      (check-equal! (nth 1 cells) (list "browser" "telemetry-browser") "the table shows the layer")
      (check-equal! (nth 4 cells) (list "▇▇" "telemetry-bar") "a quick bar is short and quiet")
      (check-equal! (nth 3 cells) "intent insertText  patch 50ms 2048b"
                    "the job cell carries the layer's detail")
      (check-equal! (car (nth 7 cells)) "ab12:7" "the table shows the trace id"))))

(deftest 'scheme-telemetry-snapshot-rows-name-their-layer
  "every row the collector returns carries a layer, a trace, and a detail"
  (lambda ()
    (telemetry-clear!)
    (let ((task (task-spawn (lambda () 1))))
      (task-await task)
      (task-cancel! task))
    (check-true!
      (wait-until (lambda () (pair? (telemetry-events 10))) 500 5)
      "the collector receives the task event")
    (let ((row (car (telemetry-events 10))))
      (check-equal! (plist-get row 'layer) "scheme" "a task is a scheme row")
      (check-equal! (plist-get row 'tid) #f "a task has no trace")
      (check-equal! (plist-get row 'detail) "" "a task has no detail"))
    (telemetry-clear!)))

(deftest 'scheme-telemetry-builds-complete-event-details
  "the detail projection retains fields omitted from the compact table"
  (lambda ()
    (let* ((row (list 'kind "lane" 'time-ms 1000 'duration-ms 300
                      'queue-ms 12 'backlog 4 'owner "{:buffer, \"other\"}"
                      'label "command other-window" 'status "ok"))
           (text (telemetry--detail-text row)))
      (check-true! (string-contains? text "command other-window")
                   "detail includes the full job label")
      (check-true! (string-contains? text "{:buffer, \"other\"}")
                   "detail includes the logical owner")
      (check-true! (string-contains? text "Layer: scheme")
                   "detail names the layer")
      (check-equal! (length (telemetry--detail-blocks row)) 2
                    "detail has a heading and structured card"))))

(deftest 'telemetry-command-opens-the-scheme-owned-list
  "the normal command loads the package and builds its list mode"
  (lambda ()
    (run-command "telemetry")
    (check-true! (buffer-exists? *telemetry-buffer*) "the command creates its buffer")
    (check-equal! (buffer-local-value 'mode-name *telemetry-buffer*)
                  "telemetry-mode" "the buffer records its mode")
    (check-true! (string-contains? (buffer-text *telemetry-buffer*) "Telemetry")
                 "the list renders its title")))

(deftest 'telemetry-draws-bars-sparklines-and-percentiles
  "the look is arithmetic the package owns: one scale for the bars, one block per keystroke"
  (lambda ()
    (check-equal! (telemetry--bar 0) "" "no work draws no bar")
    (check-equal! (telemetry--bar 4) "▇" "a little work draws one block")
    (check-equal! (telemetry--bar telemetry-slow-ms) "▇▇▇▇▇▇" "the threshold fills the bar")
    (check-equal! (telemetry--bar (* 10 telemetry-slow-ms)) "▇▇▇▇▇▇" "the bar has no more room")
    (check-equal! (telemetry--sparkline (list 10 20 40 80)) "▁▂▄█" "the tallest block is the largest value")
    (check-equal! (telemetry--sparkline (list 0 0)) "▁▁" "all zeros draw the floor")
    (check-equal! (telemetry--sparkline '()) "" "no keys draw nothing")
    (check-equal! (telemetry--percentile (list 1 2 3 4 5 6 7 8 9 10) 50) 6 "p50")
    (check-equal! (telemetry--percentile (list 1 2 3 4 5 6 7 8 9 10) 95) 10 "p95")
    (check-equal! (telemetry--percentile '() 95) 0 "no rows is zero")))

(deftest 'telemetry-meta-carries-the-newest-keystrokes
  "the sparkline reads the browser's key rows, oldest on the left, and names the last one"
  (lambda ()
    (let ((rows (list (list 'layer "browser" 'label "key b" 'duration-ms 80 'kind "push")
                      (list 'layer "scheme" 'label "command x" 'duration-ms 2 'kind "lane")
                      (list 'layer "browser" 'label "key a" 'duration-ms 10 'kind "push"))))
      (check-equal! (map (lambda (r) (plist-get r 'label)) (telemetry--newest-keys rows 5))
                    (list "key a" "key b") "oldest first")
      (check-equal! (length (telemetry--newest-keys rows 1)) 1 "the limit holds")
      (buffer-create "*zz-telemetry-meta*")
      (buffer-set-local! "*zz-telemetry-meta*" 'list-entries rows)
      (let ((meta (telemetry--meta "*zz-telemetry-meta*")))
        (check-true! (string-contains? meta "3 events") "the count")
        (check-true! (string-contains? meta "keys ▁█  key b 80ms") "the sparkline and the last key"))
      (buffer-kill! "*zz-telemetry-meta*"))))

(deftest 'telemetry-narrows-to-a-trace-the-keys-or-the-slow-rows
  "the mode's own filter kinds read the row; the same key again widens"
  (lambda ()
    (let ((traced (list 'layer "live" 'label "event key a" 'duration-ms 2 'tid "ab:1"))
          (quiet (list 'layer "scheme" 'label "task" 'duration-ms 1))
          (slow (list 'layer "scheme" 'label "eval" 'duration-ms (+ telemetry-slow-ms 1))))
      (check-true! (telemetry--filter #f traced (list "trace" "ab:1")) "the trace matches")
      (check-true! (not (telemetry--filter #f quiet (list "trace" "ab:1"))) "another row does not")
      (check-true! (telemetry--filter #f traced (list "keys" "traced")) "a traced row is a key row")
      (check-true! (not (telemetry--filter #f quiet (list "keys" "traced"))) "an untraced row is not")
      (check-true! (telemetry--filter #f slow (list "slow" "")) "a slow row is slow")
      (check-true! (not (telemetry--filter #f quiet (list "slow" ""))) "a quick row is not"))
    (run-command "telemetry")
    (list-filter-clear! *telemetry-buffer*)
    (with-current-buffer *telemetry-buffer*
      (lambda ()
        (run-command "telemetry-slow")
        (check-equal! (car (car (list-filters *telemetry-buffer*))) "slow" "s narrows to the slow rows")
        (run-command "telemetry-slow")
        (check-equal! (list-filters *telemetry-buffer*) '() "s again widens")))))

(deftest 'telemetry-toggle-opens-the-list-and-closes-it
  "one command shows the list in a window and takes it away again"
  (lambda ()
    (switch-to-buffer! "*scratch*")
    (run-command "delete-other-windows")
    (run-command "telemetry-toggle")
    (check-true! (telemetry-shown?) "a window shows the telemetry list")
    (run-command "telemetry-toggle")
    (check-false! (telemetry-shown?) "the same command takes it away")
    (check-equal! (window-buffer (active-window)) "*scratch*" "the work comes back")))

(deftest 'telemetry-follows-the-work-the-user-causes
  "a traced row or a Scheme job is a cause; the list's own refresh is not"
  (lambda ()
    (check-true! (telemetry--cause? (list 'layer "browser" 'label "key a" 'tid "ab:1"))
                 "a keystroke")
    (check-true! (telemetry--cause? (list 'layer "scheme" 'label "command other-window"))
                 "a command")
    (check-true! (not (telemetry--cause? (list 'layer "scheme" 'label "call telemetry-arrived!")))
                 "the notice itself")
    (check-true! (not (telemetry--cause? (list 'layer "live" 'label "render")))
                 "a render nobody traced")
    (check-true! (not (telemetry--cause? (list 'layer "browser" 'label "client updated")))
                 "the patch of the list")
    (check-equal! (telemetry--newest-cause
                    (list (list 'layer "live" 'label "render" 'time-ms 30)
                          (list 'layer "scheme" 'label "task" 'time-ms 20)
                          (list 'layer "scheme" 'label "task" 'time-ms 10)))
                  20 "the newest cause, past the noise")
    (check-equal! (telemetry--newest-cause '()) 0 "no rows")))

(deftest 'telemetry-list-redraws-on-its-own-while-it-shows
  "a Scheme task after the list opens reaches the rows without a refresh key"
  (lambda ()
    (run-command "telemetry")
    (let ((before (length (list-entries *telemetry-buffer*))))
      (let ((task (task-spawn (lambda () 7))))
        (task-await task)
        (task-cancel! task))
      (check-true!
        (wait-until (lambda () (> (length (list-entries *telemetry-buffer*)) before)) 3000 50)
        "the list grew on its own"))
    (let ((w (window-showing *telemetry-buffer*)))
      (when w (window-quit-restore! w)))))

(deftest 'telemetry-hides-the-editors-own-refresh-and-render-rows
  "an untraced live refresh or render is noise; a shows it"
  (lambda ()
    (check-true! (telemetry--noise? (list 'layer "live" 'label "refresh")) "a refresh nobody traced")
    (check-true! (telemetry--noise? (list 'layer "live" 'label "render Elixir.X")) "a component render")
    (check-true! (not (telemetry--noise? (list 'layer "live" 'label "render" 'tid "ab:1"))) "a traced render")
    (check-true! (not (telemetry--noise? (list 'layer "live" 'label "event sel"))) "an event")
    (check-true! (not (telemetry--noise? (list 'layer "scheme" 'label "refresh"))) "another layer")))

(deftest 'telemetry-has-a-narrow-view-for-a-side-window
  "under the width the narrow profile shows five columns; the wide one shows eight"
  (lambda ()
    (let ((layouts (plist-get (list-mode-opts "telemetry-mode") 'layouts))
          (row (list 'kind "push" 'layer "browser" 'time-ms 1000 'duration-ms 80
                     'queue-ms 30 'owner "frame f-1" 'label "key a" 'tid "ab12:7")))
      (check-equal! (plist-get (list-select-layout "*unused*" layouts 80) 'name) 'narrow "80 columns")
      (check-equal! (plist-get (list-select-layout "*unused*" layouts 200) 'name) 'wide "200 columns")
      (check-equal! (length (telemetry--narrow-columns "*unused*")) 5 "five columns")
      (check-equal! (length (telemetry--narrow-cells "*unused*" row)) 5 "five cells")
      (check-equal! (nth 2 (telemetry--narrow-cells "*unused*" row)) "key a" "the job is the third")
      (check-equal! (length (telemetry--wide-columns "*unused*")) 8 "eight columns"))))

(deftest 'client-memory-summary-reports-growth-per-frame
  "the summary gives each frame its first and last heap and the growth per hour"
  (lambda ()
    (let* ((s (lambda (owner t heap nodes)
                (list 'owner owner 'time-ms t 'heap-mb heap 'total-mb #f 'limit-mb #f
                      'nodes nodes 'iframes 2 'canvases 1)))
           (rows (client-memory-summary
                   (list (s "frame a" 0 100 1000)
                         (s "frame b" 0 50 500)
                         (s "frame a" 3600000 400 9000)
                         (s "frame a" 7200000 300 8000))))
           (a (car rows))
           (b (cadr rows)))
      (check-equal! (length rows) 2 "one row per frame")
      (check-equal! (plist-get a 'owner) "frame a" "the frames keep their first-seen order")
      (check-equal! (plist-get a 'heap-mb) 300 "the heap is the last sample")
      (check-equal! (plist-get a 'first-heap-mb) 100 "the first heap is the oldest sample")
      (check-equal! (plist-get a 'max-heap-mb) 400 "the max is the largest sample")
      (check-equal! (round (plist-get a 'mb-per-hour)) 100 "200 MB over two hours is 100 MB an hour")
      (check-equal! (plist-get a 'nodes) 8000 "the nodes are the last sample")
      (check-equal! (plist-get b 'mb-per-hour) 0 "one sample has no growth"))))

(deftest 'telemetry-slow-counts-lane-queue-time
  "a lane job whose wait plus run reaches the slow threshold is slow; browser rows use duration alone"
  (lambda ()
    (let* ((queued-key (list 'kind "lane" 'layer "scheme" 'time-ms 1000
                             'duration-ms 6 'queue-ms 260 'backlog 3
                             'owner ":ui" 'label "key RET" 'status "ok"))
           (fast-browser (list 'kind "push" 'layer "browser" 'time-ms 1001
                               'duration-ms 180 'queue-ms 100 'backlog 0
                               'owner "frame f-1" 'label "key a" 'status "ok"))
           (cells (telemetry--cells "*unused*" queued-key)))
      (check-true! (telemetry--slow? queued-key) "queued lane key is slow")
      (check-true! (not (telemetry--slow? fast-browser)) "browser wait is inside duration")
      (check-equal! (nth 4 cells) (list "▇▇▇▇▇▇" "warn") "bar reflects total lane latency")
      (check-equal! (nth 6 cells) (list "260" "warn") "lane queue wait wears warn face"))))

(deftest 'telemetry-merge-slow-keys-keeps-rolled-off-rows-without-duplicates
  "retained slow keys appear after recent events and are not duplicated"
  (lambda ()
    (let* ((recent (list 'kind "lane" 'layer "scheme" 'time-ms 2000
                         'duration-ms 10 'queue-ms 260 'owner ":ui" 'label "key C-x" 'tid #f))
           (older (list 'kind "lane" 'layer "scheme" 'time-ms 1000
                        'duration-ms 12 'queue-ms 280 'owner ":ui" 'label "key g" 'tid #f))
           (merged (telemetry--merge-slow-keys (list recent) (list recent older))))
      (check-equal! (length merged) 2 "one recent plus one rolled-off slow key")
      (check-equal! (plist-get (cadr merged) 'label) "key g" "rolled-off slow key is appended"))))

(deftest 'client-memory-summary-reads-a-missing-heap-as-zero
  "a browser with no JS heap measure gives a heap of zero, not an error"
  (lambda ()
    (let ((row (car (client-memory-summary
                      (list (list 'owner "frame c" 'time-ms 0 'heap-mb #f 'nodes 10
                                  'iframes 0 'canvases 0))))))
      (check-equal! (plist-get row 'heap-mb) 0 "a missing heap is zero"))))
