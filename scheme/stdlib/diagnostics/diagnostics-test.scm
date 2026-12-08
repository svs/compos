;;; diagnostics-test.scm --- paint, motion and rows for a checker's findings.

(domain! 'testing)
(effects! '(write))

(define t--diag-buf "zz-diagnostics")

(define (t--diag s e sev msg) (list 'startByte s 'endByte e 'severity sev 'message msg))

(define (t--with-diagnostics thunk)
  (test-buffer! t--diag-buf "one\ntwo\nthree\n")
  ;; out of order on purpose: motion sorts by place
  (diagnostics-set! t--diag-buf (list (t--diag 8 13 2 "late") (t--diag 4 7 1 "early")))
  (with-current-buffer t--diag-buf thunk)
  (buffer-kill! t--diag-buf))

(deftest 'diagnostics-motion-follows-the-text
  "next and previous step by place, not by the order the checker answered"
  (lambda ()
    (t--with-diagnostics
      (lambda ()
        (goto-char! 0)
        (run-command "next-diagnostic")
        (check-equal! (point) 4 "the first problem")
        (run-command "next-diagnostic")
        (check-equal! (point) 8 "then the second")
        (run-command "next-diagnostic")
        (check-equal! (point) 8 "and it stops at the last")
        (run-command "previous-diagnostic")
        (check-equal! (point) 4 "and back")))))

(deftest 'diagnostics-rows-name-the-line
  "the list gives one row per problem, with its line"
  (lambda ()
    (t--with-diagnostics
      (lambda ()
        (let ((rows (filter (lambda (r) (equal? (plist-get r 'buf) t--diag-buf))
                            (diagnostics--rows #f))))
          (check-equal! (sort (map (lambda (r) (plist-get r 'line)) rows)) '(2 3) "lines 2 and 3"))))))

(deftest 'diagnostics-set-replaces-the-last-findings
  "a clean check leaves no problem behind"
  (lambda ()
    (t--with-diagnostics
      (lambda ()
        (diagnostics-set! t--diag-buf '())
        (goto-char! 0)
        (run-command "next-diagnostic")
        (check-equal! (point) 0 "nothing to go to")))))
