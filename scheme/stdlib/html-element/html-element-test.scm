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
