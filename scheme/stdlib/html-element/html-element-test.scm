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
