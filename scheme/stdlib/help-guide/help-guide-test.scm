;;; help-guide-test.scm --- tests for the M-? Help Guide app, ui/video, and M-? everywhere.

(domain! 'testing)
(effects! '(write))

(deftest 'ui-video-component-is-chat-allowed-and-valid
  "ui/video passes component-check and is allowed in chat replies"
  (lambda ()
    (check-true! (component-chat? 'ui/video) "ui/video allowed in chat")
    (check-equal! (component-check 'ui/video '(path "/tmp/demo.webm" title "Panes" sub "C-x 3" loop #t))
                  '() "valid props pass strict check")))

(deftest 'help-guide-ships-all-eight-video-animations
  "every visual concept topic resolves its shipped .webm animation on disk"
  (lambda ()
    (let ((vids (help-guide-videos)))
      (check-equal! (length vids) 8 "eight shipped animations")
      (for-each (lambda (v)
                  (check-true! (file-exists? (nth 3 v)) (string-append "exists: " (car v))))
                vids))))

(deftest 'help-guide-resolves-live-global-keys
  "cheat sheet entries resolve live bindings instead of stale strings"
  (lambda ()
    (let* ((global (global-keys))
           (rows (help-guide--resolve-sheet
                   '(("split-window-right" "Split")
                     ("execute-extended-command" "Run")
                     ("describe-key" "Key"))
                   global)))
      (check-equal! (car (nth 0 rows)) "C-x 3" "split-window-right key")
      (check-equal! (car (nth 1 rows)) "M-x" "M-x key")
      (check-equal! (car (nth 2 rows)) "C-h k" "describe-key key"))))

(deftest 'help-guide-verbs-bound-on-both-modes-and-documented
  "listing and detail modes bind every verb and both declare mode-doc!"
  (lambda ()
    (check-true! (string? (mode-doc "help-guide-mode")) "listing mode documented")
    (check-true! (string? (mode-doc "help-guide-detail-mode")) "detail mode documented")
    (check-equal! (key-binding '("M-?")) "help-guide" "M-? runs help-guide")
    (let ((l-map (keymap-bindings (mode-keymap "help-guide-mode")))
          (d-map (keymap-bindings (mode-keymap "help-guide-detail-mode"))))
      (for-each (lambda (v)
                  (let ((k (car v)) (cmd (cadr v)))
                    (check-equal! (keymap-lookup (mode-keymap "help-guide-mode") (list k)) cmd
                                  (string-append "list binds " k))
                    (check-equal! (keymap-lookup (mode-keymap "help-guide-detail-mode") (list k)) cmd
                                  (string-append "detail binds " k))))
                help-guide-verbs))))

(deftest 'help-guide-suggests-topic-for-mode-and-renders-pages
  "origin mode recommends the matching concept topic and renders without errors"
  (lambda ()
    (check-equal! (help-guide--suggest-topic "chat-mode" #f) "agents" "chat -> agents")
    (check-equal! (help-guide--suggest-topic "morg-mode" #f) "writing" "morg -> writing")
    (check-equal! (help-guide--suggest-topic "scheme-mode" #f) "code" "scheme -> code")
    (check-equal! (help-guide--suggest-topic "fundamental-mode" '(surface prefix pending ("C-x")))
                  "commands" "prefix -> commands")
    (let* ((panes (help-guide-topic "panes"))
           (blocks (help-guide--page-blocks panes))
           (s (value->string blocks)))
      (check-contains! s "ui/video" "panes page embeds ui/video")
      (check-contains! s "navigation-panes.webm" "panes page points to its shipped animation")
      (check-contains! s "split-window-right" "panes page renders live split key"))
    (let* ((routed-blocks (help-guide--routed-block '(surface prefix pending ("C-x")) (global-keys)))
           (s (value->string routed-blocks)))
      (check-contains! s "Pending prefix: C-x" "prefix callout rendered")
      (check-contains! s "split-window-right" "lists bindings under C-x"))))

(deftest 'help-guide-works-mid-prefix-and-opens-detail-beside-listing
  "C-x M-? clears the pending prefix, captures it in origin, and opens the Help Guide app"
  (lambda ()
    (let ((saved-origin *help-guide-origin*))
      (unwind-protect
        (lambda ()
          (set-pending! '("C-x"))
          (key-dispatch! "M-?")
          (check-equal! (plist-get (key-routing) 'pending) '() "pending prefix cleared")
          (let* ((o (help-guide-origin))
                 (r (and o (plist-get o 'routed))))
            (check-equal! (and r (plist-get r 'surface)) 'prefix "captured prefix surface")
            (check-equal! (and r (plist-get r 'pending)) '("C-x") "captured pending keys"))
          (let ((l (help-guide--listing)))
            (check-true! (buffer-known? l) "listing buffer created")
            (check-true! (buffer-known? "*help-guide:here*") "here detail created")
            (check-true! (pair? (imenu-rows l)) "listing has imenu rows"))
          (help-guide-show-detail! (help-guide-topic "panes"))
          (check-true! (buffer-known? "*help-guide:panes*") "panes detail created")
          (when (buffer-known? "*help-guide:panes*") (buffer-kill! "*help-guide:panes*"))
          (when (buffer-known? "*help-guide:here*") (buffer-kill! "*help-guide:here*"))
          (let ((l (help-guide--listing)))
            (when (buffer-known? l) (buffer-kill! l))))
        (lambda ()
          (set! *help-guide-origin* saved-origin)
          (set-pending! '()))))))
