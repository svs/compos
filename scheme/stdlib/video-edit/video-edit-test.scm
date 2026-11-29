;;; video-edit-test.scm --- tests for video-edit missing-source reporting.

(require 'video-edit)

(domain! 'testing)
(effects! '(write))

(define (t--vedit-with-buf text fn)
  (let ((name "*test-video-edit.vedit*"))
    (when (buffer-known? name) (buffer-kill! name))
    (buffer-create name)
    (buffer-insert! name 0 text)
    (let ((res (fn name)))
      (when (buffer-known? name) (buffer-kill! name))
      res)))

(deftest 'video-edit-missing-sources-reports-each-missing-path
  "missing source files appear in timeline state and HTML status"
  (lambda ()
    (t--vedit-with-buf
      "(edit\n  (source \"/tmp/compos-no-such-a.mp4\")\n  (source \"/tmp/compos-no-such-b.mp4\"))\n"
      (lambda (buf)
        (buffer-set-local! buf 'video-edit-status "Take transcribed")
        (let* ((missing (video-edit--missing-sources buf))
               (st (video-edit--timeline-state buf))
               (html (video-edit--html buf)))
          (check-equal! missing '("/tmp/compos-no-such-a.mp4" "/tmp/compos-no-such-b.mp4")
                        "lists both missing paths in order")
          (check-equal! (plist-get st 'status)
                        "Missing 2 source files: /tmp/compos-no-such-a.mp4 (+1 more)"
                        "timeline status reports missing files instead of stale status")
          (check-equal! (map (lambda (s) (plist-get s 'missing)) (plist-get st 'sources))
                        '(#t #t)
                        "each missing source carries missing #t")
          (check-equal! (and (string-contains? html "Missing 2 source files: /tmp/compos-no-such-a.mp4 (+1 more)") #t) #t
                  "page html includes the missing source message"))))))

(deftest 'video-edit-present-source-keeps-status
  "existing source files do not trigger a missing-source warning"
  (lambda ()
    (let ((existing "/Users/svs/src/compos/scheme/stdlib/video-edit/video-edit.scm"))
      (t--vedit-with-buf
        (string-append "(edit\n  (source \"" existing "\"))\n")
        (lambda (buf)
          (buffer-set-local! buf 'video-edit-status "Ready")
          (let ((st (video-edit--timeline-state buf)))
            (check-equal! (video-edit--missing-sources buf) '() "no missing paths")
            (check-equal! (plist-get st 'status) "Ready" "preserves normal status")
            (check-equal! (plist-get (car (plist-get st 'sources)) 'missing) #f
                          "present source has missing #f")))))))
