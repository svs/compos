;;; html-element-test.scm --- the HTML checker's findings reach the buffer.

(require 'html-element)

(domain! 'testing)
(effects! '(write))

(deftest 'html-check-shows-its-problems-as-diagnostics
  "a repeated id is a diagnostic that next-diagnostic walks to; a clean check clears it"
  (lambda ()
    (let ((buf "zz-html-check.html"))
      (test-buffer! buf "<p id=\"a\">one</p>\n<p id=\"a\">two</p>\n")
      (with-current-buffer buf
        (lambda ()
          (set-mode! "html-mode")
          (check-equal! (html-element-check! buf) 1 "one problem")
          (goto-char! 0)
          (run-command "next-diagnostic")
          (check-equal! (line-number-at-pos (point)) 2 "point is on the second id")
          (buffer-set-text! buf "<p id=\"a\">one</p>\n")
          (check-equal! (html-element-check! buf) 0 "no problem is left")
          (check-equal! (buffer-local-value 'diagnostics buf) '() "and none is shown")))
      (buffer-kill! buf))))

(deftest 'html-m-dot-works-without-the-html-edit-package
  "the key names a command of this package, and it runs the right one"
  (lambda ()
    (check-equal! (cadr (assoc "M-." *html-element-keys*)) "html-element-goto" "the key")
    (let* ((go (command-fn "html-element-goto"))
           (ran #f)
           (with-edit (lambda (there?)
                        (with-stubs (list (list 'command-fn (lambda (n) there?)) (list 'run-command (lambda (n) (set! ran n))))
                          go)
                        ran)))
      (check-equal! (with-edit #f) "goto-thing-at-point" "without html-edit")
      (check-equal! (with-edit #t) "html-edit-sync" "with it"))))

(deftest 'html-element-preorder-walk-visits-every-element
  "html-element-walk-next and html-element-walk-previous walk nested elements in document order"
  (lambda ()
    (let ((buf "zz-html-walk.html")
          (src "<main><header><h1>Title</h1></header><section><p>Body</p></section></main>"))
      (test-buffer! buf src)
      (with-current-buffer buf
        (lambda ()
          (set-mode! "html-mode")
          (goto-char! 0)
          (run-command "html-element-walk-next")
          (check-equal! (point) (string-index src "<header>") "main -> header")
          (run-command "html-element-walk-next")
          (check-equal! (point) (string-index src "<h1>") "header -> h1")
          (run-command "html-element-walk-next")
          (check-equal! (point) (string-index src "<section>") "h1 -> section")
          (run-command "html-element-walk-next")
          (check-equal! (point) (string-index src "<p>") "section -> p")
          (run-command "html-element-walk-previous")
          (check-equal! (point) (string-index src "<section>") "p -> section")
          (run-command "html-element-walk-previous")
          (check-equal! (point) (string-index src "<h1>") "section -> h1")
          (run-command "html-element-walk-previous")
          (check-equal! (point) (string-index src "<header>") "h1 -> header")
          (run-command "html-element-walk-previous")
          (check-equal! (point) 0 "header -> main")))
      (buffer-kill! buf))))

(deftest 'html-element-tab-walks-in-movement-and-indents-in-editing
  "html-element-tab walks elements in movement state and indents in editing state"
  (lambda ()
    (let ((buf "zz-html-tab.html")
          (src "<div>\n<p>hi</p>\n</div>\n"))
      (test-buffer! buf src)
      (with-current-buffer buf
        (lambda ()
          (set-mode! "html-mode")
          (editing-state-off! buf)
          (goto-char! 0)
          (run-command "html-element-tab")
          (check-equal! (point) (string-index src "<p>") "movement state TAB walks to child element")
          (check-false! (editing-state? buf) "walking with TAB stays in movement state")
          (editing-state-on! buf)
          (run-command "html-element-tab")
          (check-true! (string-contains? (buffer-text buf) "  <p>hi</p>") "editing state TAB indents the line")))
      (buffer-kill! buf))))

(deftest 'html-mode-leaves-scroll-other-window-free
  "html-mode-map does not shadow global scroll-other-window keys"
  (lambda ()
    (let ((scroll-keys (filter (lambda (p)
                                 (member (cadr p) '("scroll-other-window" "scroll-other-window-down")))
                               (global-keys))))
      (check-true! (pair? scroll-keys) "global scroll-other-window keys exist")
      (for-each (lambda (p)
                  (check-false! (keymap-lookup "html-mode-map" (car p))
                                (string-append "html-mode-map leaves " (cadr p) " unshadowed")))
                scroll-keys))))
