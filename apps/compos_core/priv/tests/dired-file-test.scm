;;; dired-file-test.scm --- Dired answers a file name with its parent listing.
;;;
;;; A Dired buffer takes the directory path as its buffer name. A file path
;;; therefore takes the file's own buffer name. The file then cannot open at
;;; all: the poisoned buffer holds a listing error, carries no file
;;; association, and Dired repaints it after every mode change.

(domain! 'files)
(effects! '(write))

(define t--dfile-dir (string-append (compos-home) "/zz-dired-file"))
(define t--dfile-doc (string-append t--dfile-dir "/note.txt"))

;; every listing of the test directory, whatever its name: a listing made
;; for a second group is named apart, and one left over is reused by the
;; next test in place of the group's own
(define (t--dfile-kill-listings!)
  (for-each (lambda (b)
              (when (equal? (ignore-errors (lambda () (dired-dir b))) t--dfile-dir)
                (buffer-kill! b)))
            (buffer-list)))

(define (t--dfile-make!)
  (t--dfile-kill-listings!)
  (shell-command->string (string-append "rm -rf " (sh-quote t--dfile-dir)))
  (shell-command->string (string-append "mkdir -p " (sh-quote t--dfile-dir)))
  (write-file! t--dfile-doc "one\n"))

(define (t--dfile-remove!)
  (buffer-kill! t--dfile-doc)
  (buffer-kill! t--dfile-dir)
  (t--dfile-kill-listings!)
  (shell-command->string (string-append "rm -rf " (sh-quote t--dfile-dir))))

(deftest 'dired-on-a-file-opens-the-parent-directory
  "the listing shows the file's directory, and point sits on the file"
  (lambda ()
    (t--dfile-make!)
    (let ((buf (dired-open t--dfile-doc)))
      (check-equal! buf t--dfile-dir "the buffer is the parent directory")
      (check-equal! (list-current buf) "note.txt" "point sits on the file"))
    (check-true! (not (buffer-known? t--dfile-doc))
                 "the file's own buffer name stays free")
    (t--dfile-remove!)))

(deftest 'a-file-still-opens-after-dired-named-it
  "the file buffer holds the file, not a listing"
  (lambda ()
    (t--dfile-make!)
    (dired-open t--dfile-doc)
    (let ((buf (visit t--dfile-doc)))
      (check-equal! (buffer-path buf) t--dfile-doc "the buffer owns the file")
      (check-equal! (buffer-text buf) "one\n" "the buffer holds the file text"))
    (t--dfile-remove!)))

(deftest 'dired-stops-repainting-a-buffer-that-changed-mode
  "dired-dir alone does not make a buffer Dired"
  (lambda ()
    (t--dfile-make!)
    (let ((buf (dired-open t--dfile-dir)))
      (check-true! (dired-buffer? buf) "the listing is a Dired buffer")
      (buffer-set-local! buf 'mode-name "text-mode")
      (check-true! (not (dired-buffer? buf)) "another mode owns it now")
      ;; a rescan clears dired-scanned. The sentinel survives a refresh that
      ;; correctly does nothing.
      (buffer-set-local! buf 'dired-scanned 'sentinel)
      (dired-refresh-buffer! buf)
      (check-equal! (buffer-local-value 'dired-scanned buf) 'sentinel
                    "the refresh leaves the buffer alone"))
    (t--dfile-remove!)))

(deftest 'dired-keeps-a-listing-per-group
  "a directory opened from two groups gets a Dired in each, and each stays in its group"
  (lambda ()
    (t--dfile-make!)
    (with-fresh-group "zz-dired-a"
      (lambda (a)
        (with-fresh-group "zz-dired-b"
          (lambda (b)
            (buffer-create "zz-dired-from-a")
            (buffer-create "zz-dired-from-b")
            (buffer-move-to-group! "zz-dired-from-a" a)
            (buffer-move-to-group! "zz-dired-from-b" b)
            ;; a listing joins the group the frame stands in (dired-open-directory),
            ;; so the frame stands in each group in turn, as a person would
            (let* ((saved (list (frame-local 'current-group) (frame-local 'pinned-group)))
                   (open-in (lambda (g from)
                              (set-frame-local! 'current-group g)
                              (set-frame-local! 'pinned-group #f)
                              (with-current-buffer from (lambda () (dired-open t--dfile-dir)))))
                   (in-a (open-in a "zz-dired-from-a"))
                   (in-b (open-in b "zz-dired-from-b"))
                   (again (open-in a "zz-dired-from-a")))
              (set-frame-local! 'current-group (car saved))
              (set-frame-local! 'pinned-group (cadr saved))
              (check-true! (not (equal? in-a in-b)) "each group gets its own listing")
              (check-equal! again in-a "opening it again reuses the group's listing")
              (check-equal! (buffer-group in-a) a "the first listing stays in its group")
              (check-equal! (buffer-group in-b) b "the second listing stays in its group")
              (check-equal! (dired-dir in-b) t--dfile-dir "both list the same directory")
              (buffer-kill! in-b))
            (buffer-kill! "zz-dired-from-a")
            (buffer-kill! "zz-dired-from-b")))))
    (t--dfile-remove!)))

(deftest 'dired-shows-line-count-for-text-files-only
  "text files show their line count; binaries and directories show a dash"
  (lambda ()
    (t--dfile-make!)
    (let ((multi (string-append t--dfile-dir "/multi.txt"))
          (empty (string-append t--dfile-dir "/empty.txt"))
          (bin (string-append t--dfile-dir "/pic.bin"))
          (sub (string-append t--dfile-dir "/sub")))
      (write-file! multi "one\ntwo\nthree\n")
      (write-file! empty "")
      (make-directory! sub)
      (shell-command->string
        (string-append "printf '\\x89PNG\\r\\n\\x1a\\n\\000\\000' > " (sh-quote bin)))
      (check-equal! (file-line-count multi) 3 "three lines with trailing newline")
      (check-equal! (file-line-count empty) 0 "empty file has zero lines")
      (check-equal! (file-line-count t--dfile-doc) 1 "single line")
      (check-equal! (file-line-count bin) #f "binary file has no line count")
      (check-equal! (file-line-count sub) #f "directory has no line count")
      (check-equal! (file-line-count multi 4) #f "files above max bytes are skipped")
      (let ((buf (dired-open t--dfile-dir)))
        (check-equal! (plist-get (dired-info buf "multi.txt") 'lines) 3
                      "dired records line count for text files")
        (check-equal! (plist-get (dired-info buf "empty.txt") 'lines) 0
                      "dired records zero lines for empty text files")
        (check-false! (plist-get (dired-info buf "pic.bin") 'lines)
                      "dired omits line count for binary files")
        (check-false! (plist-get (dired-info buf "sub/") 'lines)
                      "dired omits line count for directories")
        (check-contains! (buffer-text buf) "LINES" "the header shows LINES")
        (check-equal! (car (nth 3 (dired-cells buf "multi.txt"))) "3"
                      "the lines cell renders the count")
        (check-equal! (car (nth 3 (dired-cells buf "pic.bin"))) "—"
                      "the lines cell renders a dash for binaries")
        (check-equal! (car (nth 3 (dired-cells buf "sub/"))) "—"
                      "the lines cell renders a dash for directories")))
    (t--dfile-remove!)))
