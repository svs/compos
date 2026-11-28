;;; project-search-test.scm --- Search rows stay small.

(domain! 'testing)
(effects! '(write execute))

(deftest 'a-search-row-clips-a-generated-line
  "one generated multi-megabyte line must not ride a match list whole"
  (lambda ()
    (let* ((long (string-repeat "x" 5000))
           (m (rg--parse (string-append "./gen/app.js:7:" long))))
      (check-equal! (nth 1 m) "gen/app.js" "the path parses")
      (check-equal! (nth 2 m) 7 "the line number parses")
      (check-equal! (string-length (nth 3 m))
                    (+ project-ripgrep-max-text 2)
                    "the text stops at the cap plus an ellipsis")
      (check-contains! (nth 3 m) "xxxx" "the clipped text keeps its head"))
    (let ((short (rg--parse "./a.scm:3:(define x 1)")))
      (check-equal! (nth 3 short) "(define x 1)"
                    "a short row stays whole"))))

;; /tmp, not compos-home: the home can itself be a checkout, and this
;; test needs one directory that no repository contains
(define t--search-root "/tmp/zz-compos-project-search")

(deftest 'a-project-search-reads-only-what-git-names
  "matches come from git's file list; an ignored file does not match"
  (lambda ()
    (shell-command->string (string-append "rm -rf " t--search-root))
    (make-directory! t--search-root)
    (write-file! (string-append t--search-root "/kept.txt") "zz-needle here\n")
    (write-file! (string-append t--search-root "/dropped.log") "zz-needle here\n")
    (write-file! (string-append t--search-root "/.gitignore") "*.log\n")
    (shell-command->string "git init -q ." t--search-root)
    (let ((ms (project-search-matches t--search-root "zz-needle")))
      (check-equal! (map (lambda (m) (nth 1 m)) ms) '("kept.txt")
                    "only the file git names matches; the ignored file does not"))
    (shell-command->string (string-append "rm -rf " t--search-root))))

;;; --- from ProjectSearchTest (ExUnit): the logic, not the prompt flows -------

(define ps--root "/tmp/zz-compos-ps-proj")

(define (ps-setup!)
  (shell-command->string (string-append "rm -rf " ps--root))
  (make-directory! (string-append ps--root "/lib"))
  (write-file! (string-append ps--root "/lib/a.txt") "one\nneedle here\nthree\n")
  (write-file! (string-append ps--root "/lib/b.txt") "alpha\nbeta\nneedle again\n")
  (write-file! (string-append ps--root "/top.txt") "nothing to find\n")
  (shell-command->string "git init -q ." ps--root))

(define (ps-cleanup!)
  (when (minibuffer-state) (minibuffer-cancel!))
  (for-each (lambda (b) (when (and (buffer-known? b) (string-prefix? ps--root b)) (buffer-kill! b))) (buffer-list))
  (shell-command->string (string-append "rm -rf " ps--root)))

(define (ps-has? s part) (and (string-contains? (format "~s" s) part) #t))

(deftest 'rg-parse-reads-path-line-and-text
  "a match line parses to its label, path, line and text; colons in the text stay"
  (lambda ()
    (check-equal! (rg--parse "lib/a.txt:2:needle here") '("lib/a.txt:2" "lib/a.txt" 2 "needle here") "parsed")
    (check-equal! (nth 3 (rg--parse "a.ex:7:  key: value: more")) "key: value: more" "colons kept")
    (check-equal! (list-head (rg--parse "./lib/a.txt:2:needle") 2) '("lib/a.txt:2" "lib/a.txt") "./ dropped")
    (check-false! (rg--parse "rg: no such file") "no line number")
    (check-false! (rg--parse "") "empty")))

(deftest 'project-search-answers-structured-matches
  "an agent reads project search as (LABEL PATH LINE TEXT) rows"
  (lambda ()
    (ps-setup!)
    (let ((ms (with-edit-author "agent:orientation" (lambda () (project-search-matches ps--root "needle")))))
      (check-true! (and (member '("lib/a.txt:2" "lib/a.txt" 2 "needle here") ms) #t) "a.txt")
      (check-true! (and (member '("lib/b.txt:3" "lib/b.txt" 3 "needle again") ms) #t) "b.txt"))
    (ps-cleanup!)))

(deftest 'project-ripgrep-with-no-match-opens-no-prompt
  "a pattern with no match says so and opens no prompt"
  (lambda ()
    (ps-setup!)
    (project-ripgrep-in ps--root "zzz-no-such-text")
    (check-false! (minibuffer-state) "no prompt")
    (ps-cleanup!)))

(deftest 'project-candidates-lead-with-the-root-then-dirs-open-files-rest
  "the root leads, then directories, the open files, and the rest; an open file once"
  (lambda ()
    (ps-setup!)
    (visit (string-append ps--root "/lib/b.txt"))
    (let* ((cands (project-file-candidates ps--root))
           (pos (lambda (c) (let loop ((l cands) (i 0)) (cond ((null? l) #f) ((equal? (car l) c) i) (else (loop (cdr l) (+ i 1))))))))
      (check-equal! (car cands) '("./" "dired") "the root first")
      (check-true! (< (pos '("lib/" "dired")) (pos '("lib/b.txt" "open"))) "dirs before open files")
      (check-true! (< (pos '("lib/b.txt" "open")) (pos '("lib/a.txt" ""))) "open files before the rest")
      (check-equal! (project-open-files ps--root) '("lib/b.txt") "open files")
      (check-false! (pos '("lib/b.txt" "")) "an open file is listed once"))
    (ps-cleanup!)))

(deftest 'project-root-spellings-open-dired
  ". and ./ both open the root in dired"
  (lambda ()
    (check-true! (project-dired-input? ".") ".")
    (check-true! (project-dired-input? "./") "./")
    (check-false! (project-dired-input? "lib/a.txt") "a file")))

(deftest 'project-typed-directory-lists-itself-and-its-files
  "a typed directory leads, the disk adds what git ignores, and a file comes once"
  (lambda ()
    (ps-setup!)
    (write-file! (string-append ps--root "/lib/ignored.log") "x")
    (write-file! (string-append ps--root "/.gitignore") "*.log\n")
    (let* ((base (project-file-candidates ps--root))
           (pool (project--pool ps--root base "lib/")))
      (check-equal! (car pool) '("lib/" "dired") "the directory leads")
      (check-true! (and (member '("lib/ignored.log" "") pool) #t) "the disk offers the ignored file")
      (check-equal! (length (filter (lambda (c) (equal? c '("lib/a.txt" ""))) pool)) 1 "once")
      (check-equal! (project--pool ps--root base "") base "an empty directory keeps git's list"))
    (ps-cleanup!)))

(deftest 'project-files-outside-stay-out
  "a file outside the project is neither an open file nor a project buffer"
  (lambda ()
    (ps-setup!)
    (let ((other (string-append "/tmp/zz-ps-other-" (number->string (monotonic-ms)) ".txt")))
      (write-file! other "x")
      (visit other)
      (visit (string-append ps--root "/lib/a.txt"))
      (check-equal! (project-open-files ps--root) '("lib/a.txt") "only the project's file")
      (check-true! (and (member (string-append ps--root "/lib/a.txt") (project-buffers ps--root)) #t) "in project-buffers")
      (check-false! (member other (project-buffers ps--root)) "the outside file is not")
      (buffer-kill! other)
      (delete-file other))
    (ps-cleanup!)))

(deftest 'project-buffers-count-the-root-dired
  "the dired listing of the root is a project buffer"
  (lambda ()
    (ps-setup!)
    (dired-open ps--root)
    (check-true! (and (member ps--root (project-buffers ps--root)) #t) "the root listing counts")
    (ps-cleanup!)))

(deftest 'project-kill-all-is-C-x-p-k
  "project-kill-all is a documented command on C-x p k"
  (lambda ()
    (check-true! (string-contains? (command-doc "project-kill-all") "Kill every buffer") "doc")
    (check-equal! (key-for-command "project-kill-all") "C-x p k" "key")))

(deftest 'project-calls-outside-a-checkout-fail
  "a root outside any checkout is an error that says no project"
  (lambda ()
    (for-each
      (lambda (call)
        (let ((r (eval-string-safe call)))
          (check-equal! (car r) 'error call)
          (check-true! (string-contains? (format "~a" (cadr r)) "no project") call)))
      '("(project-search-matches \"/tmp/zz-compos-nowhere\" \"x\")"
        "(project-files \"/tmp/zz-compos-nowhere\")"
        "(project-open-files \"/tmp/zz-compos-nowhere\")"
        "(project-search-matches #f \"x\")"))))
