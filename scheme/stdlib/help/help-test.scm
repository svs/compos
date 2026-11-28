;;; help-test.scm --- the help pages, as the markdown their builders answer.
;;;
;;; C-h k, C-h m, C-h a and M-? each render one of these. The tests read
;;; the markdown; the keys and the *Help* window are the editor's.

(domain! 'testing)
(effects! '(write))

(define (ht-has? text part) (and (string? text) (string-contains? text part) #t))
(define (ht-buffer! text) (test-buffer! "zz-help-test" text))

(deftest 'help-mode-page-names-the-mode-and-its-keys
  "a mode page has the mode's title, its doc and a key table"
  (lambda ()
    (let* ((b (ht-buffer! ""))
           (md (help--mode-markdown b "switch-mode")))
      (check-true! (ht-has? md "# switch-mode") "title")
      (check-true! (ht-has? md "The buffer switcher") "the mode's doc")
      (check-true! (ht-has? md "| keys | command | what it does |") "key table")
      (check-true! (ht-has? (help--mode-markdown b "fundamental-mode") "# fundamental-mode")
                   "a plain buffer's mode")
      (buffer-kill! b))))

(deftest 'help-key-page-describes-a-global-key
  "C-x C-f names find-file, links it, and says it is global"
  (lambda ()
    (let* ((b (ht-buffer! ""))
           (md (help--key-markdown b '("C-x" "C-f"))))
      (check-true! (ht-has? md "# `C-x C-f`") "title")
      (check-true! (ht-has? md "**[`find-file`](compos:cmd/find-file)** — Visit a file") "the command, linked")
      (check-true! (ht-has? md "global, in every buffer") "where it comes from")
      (buffer-kill! b))))

(deftest 'help-key-page-says-when-no-command-runs
  "an unbound key says so"
  (lambda ()
    (let ((b (ht-buffer! "")))
      (check-true! (ht-has? (help--key-markdown b '("C-x" "C-M-y")) "No command runs this key.") "unbound")
      (buffer-kill! b))))

(deftest 'help-apropos-groups-hits-by-kind
  "C-h a lists functions with their signatures under a heading"
  (lambda ()
    (let ((md (help--apropos-list (apropos "split window"))))
      (check-true! (ht-has? md "## Functions") "functions heading")
      (check-true! (ht-has? md "(split-window! 'h|'v [RATIO])") "a signature"))))

(deftest 'help-here-names-a-command-and-its-key
  "M-? on a command name describes it and the key that runs it"
  (lambda ()
    (let* ((b (ht-buffer! ""))
           (md (help--here-markdown b "split-window-right")))
      (check-true! (ht-has? md "## [`split-window-right`](compos:cmd/split-window-right) — a command") "heading")
      (check-true! (ht-has? md "bound to `") "its key")
      (check-true! (ht-has? md "`zz-help-test` in `fundamental-mode`") "where the reader is")
      (buffer-kill! b))))

(deftest 'help-here-gives-a-function-its-signature
  "M-? on a public function shows its signature"
  (lambda ()
    (let* ((b (ht-buffer! ""))
           (md (help--here-markdown b "help-doc!")))
      (check-true! (ht-has? md "## [`help-doc!`](compos:def/help-doc%21) — a function") "heading")
      (check-true! (ht-has? md "(help-doc! TITLE MARKDOWN)") "signature")
      (buffer-kill! b))))

(deftest 'help-here-falls-back-to-the-closest-matches
  "M-? on a name the editor does not know lists the apropos hits"
  (lambda ()
    (let* ((b (ht-buffer! ""))
           (md (help--here-markdown b "window")))
      (check-true! (ht-has? md "## `window` — the closest matches") "heading")
      (check-true! (ht-has? md "### Functions") "hits by kind")
      (buffer-kill! b))))

(deftest 'help-here-without-a-name-describes-the-buffer
  "M-? with nothing at point shows the buffer, its group and its keys"
  (lambda ()
    (let* ((b (ht-buffer! ""))
           (g (string-append "zz-help-grp-" (number->string (monotonic-ms)))))
      (buffer-set-local! b 'group g)
      (group-meta-set! g "where the help test lives")
      (let ((md (help--here-markdown b #f)))
        (check-true! (ht-has? md "# Here") "title")
        (check-true! (ht-has? md "## Keys in this buffer") "keys")
        (check-true! (ht-has? md "where the help test lives") "the group's note"))
      (buffer-kill! b))))

(deftest 'help-a-restored-help-buffer-is-a-read-only-page
  "the desktop's mode setup gives *Help* its markdown render and read-only back"
  (lambda ()
    (let ((b (test-buffer! "*Help*" "# page\n")))
      (buffer-set-local! b 'preview-renderer #f)
      (buffer-set-read-only! b #f)
      (desktop-apply-mode! b "help-mode")
      (check-equal! (buffer-local-value 'preview-renderer b) "markdown" "rendered as markdown")
      (check-true! (buffer-read-only? b) "read-only")
      (buffer-kill! b))))
