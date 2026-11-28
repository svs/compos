;;; worktrees-test.scm --- worktree create, list, manage, land and teardown.
;;;
;;; Each test makes a scratch repository with one commit. A key is the
;;; command it is bound to; a question is answered in its prompt.

(domain! 'testing)
(effects! '(write execute))

(define (wt-sh cmd dir) (shell-command->string cmd dir))
(define (wt-git-commit dir msg)
  (wt-sh (string-append "git add . && git -c user.email=t@t -c user.name=t commit -q -m " msg) dir))

;; answers the canonical root; git canonicalizes, and the worktree paths follow
(define (wt-repo!)
  (let ((root (string-append "/tmp/zz-compos-wt-" (number->string (monotonic-ms)))))
    (wt-sh (string-append "rm -rf " root " " root "-worktrees && mkdir -p " root) "/tmp")
    (wt-sh "git init -q -b main . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init" root)
    (write-file! (string-append root "/a.txt") "hello\n")
    (wt-git-commit root "a")
    (string-trim (wt-sh "pwd -P" root))))

(define (wt-cleanup! root)
  (when (minibuffer-state) (minibuffer-cancel!))
  (for-each (lambda (b)
              (when (and (buffer-known? b)
                         (or (string-prefix? root b) (string-prefix? "*worktree" b)))
                (buffer-kill! b)))
            (buffer-list))
  (wt-sh (string-append "rm -rf " root " " root "-worktrees") "/tmp")
  (set-frame-local! 'current-group #f)
  (test-one-window!))

;; key-binding reads the active window's buffer, so the buffer is shown first
(define (wt-key! buf key)
  (unless (equal? (window-buffer (active-window)) buf) (switch-to-buffer-here! buf))
  (with-current-buffer buf (lambda () (run-command (key-binding key)))))
(define (wt-answer! text)
  (with-current-buffer (minibuffer-buffer)
    (lambda () (minibuffer-change! text) (run-command (key-binding "RET")))))
(define (wt-answer-key! key)
  (with-current-buffer (minibuffer-buffer) (lambda () (run-command (key-binding key)))))
(define (wt-dir? p) (file-directory? p))

(deftest 'worktree-create-is-a-sibling-on-agent-NAME-and-idempotent
  "worktree-create adds ROOT-worktrees/NAME on branch agent/NAME, and again reuses it"
  (lambda ()
    (let* ((root (wt-repo!)) (dir (worktree-create root "t1")))
      (check-equal! dir (string-append root "-worktrees/t1") "the path")
      (check-true! (wt-dir? dir) "made")
      (check-equal! (string-trim (wt-sh "git branch --show-current" dir)) "agent/t1" "the branch")
      (check-equal! (worktree-create root "t1") dir "reused")
      (wt-cleanup! root))))

(deftest 'worktree-list-reads-the-porcelain
  "the primary comes first, then the branches"
  (lambda ()
    (let ((root (wt-repo!)))
      (worktree-create root "t2")
      (check-equal! (map (lambda (w) (plist-get w 'branch)) (worktree-list root)) '("main" "agent/t2") "order")
      (wt-cleanup! root))))

(deftest 'worktree-chat-name-becomes-the-workspace-name
  "the name a chat earns is the workspace's human name"
  (lambda ()
    (let ((workspace "/tmp/compos-worktrees/a1") (buf "*chat:workspace-name-test*"))
      (daemon-assign-workspace! "worktree-a1" "http://localhost:4204" "/tmp/a1" workspace)
      (buffer-create buf)
      (buffer-set-local! buf 'workspace-id "a1")
      (buffer-set-local! buf 'workspace-root workspace)
      (buffer-set-local! buf 'workspace-project-root "/tmp/compos")
      (workspace-name-from-chat! buf "workspace prompts")
      (check-equal! (buffer-local-value 'workspace-name buf) "workspace prompts" "named")
      (let ((owner (format "~s" (daemon-workspace-owner workspace))))
        (check-true! (string-contains? owner "workspace-project \"compos\"") "project")
        (check-true! (string-contains? owner "workspace-name \"workspace prompts\"") "name"))
      (buffer-kill! buf))))

(deftest 'worktrees-buffer-lists-diffs-refuses-dirty-and-removes-clean
  "*worktrees* lists the trees; = diffs one; d x refuses a dirty tree and removes a clean one"
  (lambda ()
    (let* ((root (wt-repo!)) (wt (string-append root "-worktrees/t3")))
      (worktree-create root "t3")
      (test-one-window!)
      (switch-to-buffer-here! (visit (string-append root "/a.txt")))
      (run-command "worktree-manage")
      (let ((text (buffer-text "*worktrees*")))
        (check-true! (string-contains? text "agent/t3") "the branch row")
        (check-true! (string-contains? text "primary") "the primary")
        (check-true! (string-contains? text "no thread") "no chat"))
      (list-goto-first-entry "*worktrees*")
      (wt-key! "*worktrees*" "n")
      (check-equal! (plist-get (list-current "*worktrees*") 'branch) "agent/t3" "on t3")
      (write-file! (string-append wt "/a.txt") "changed\n")
      (daemon-claim-workspace! wt)
      (wt-key! "*worktrees*" "=")
      (check-true! (string-contains? (buffer-text "*worktree diff: t3*") "a.txt") "the diff")
      (wt-key! "*worktrees*" "d")
      (wt-key! "*worktrees*" "x")
      (wt-answer! "yes")
      (check-true! (wt-dir? wt) "dirty is refused")
      (check-true! (and (daemon-workspace-owner wt) #t) "still claimed")
      (write-file! (string-append wt "/a.txt") "hello\n")
      (list-goto-first-entry "*worktrees*")
      (wt-key! "*worktrees*" "n")
      (wt-key! "*worktrees*" "d")
      (wt-key! "*worktrees*" "x")
      (wt-answer! "yes")
      (check-false! (wt-dir? wt) "clean is removed")
      (check-false! (daemon-workspace-owner wt) "released")
      (check-true! (string-contains? (wt-sh "git branch --list agent/t3" root) "agent/t3") "the branch stays")
      (wt-cleanup! root))))

(deftest 'worktree-land-merges-a-committed-branch
  "L on a row merges its committed branch into the primary"
  (lambda ()
    (let* ((root (wt-repo!)) (wt (string-append root "-worktrees/t4")))
      (worktree-create root "t4")
      (write-file! (string-append wt "/b.txt") "from t4\n")
      (wt-git-commit wt "b")
      (test-one-window!)
      (switch-to-buffer-here! (visit (string-append root "/a.txt")))
      (run-command "worktree-manage")
      (list-goto-first-entry "*worktrees*")
      (wt-key! "*worktrees*" "n")
      (wt-key! "*worktrees*" "L")
      (check-true! (file-exists? (string-append root "/b.txt")) "merged")
      (wt-cleanup! root))))

(deftest 'worktree-file-turns-on-worktree-mode
  "a file in a linked worktree gets worktree-mode, its header and its marginalia"
  (lambda ()
    (let* ((root (wt-repo!)) (ws (string-append root "-worktrees/visible")) (path (string-append ws "/a.txt")))
      (worktree-create root "visible")
      (daemon-release-workspace! ws)
      (visit path)
      (let ((port (worktree--daemon-port path)) (hl (buffer-local-value 'header-line path)))
        (check-true! (minor-mode-on? path "worktree-mode") "worktree-mode")
        (check-true! (string-contains? hl "WORKTREE visible") "header names it")
        (check-true! (string-contains? hl (string-append "PORT " (format "~a" port))) "header port")
        (check-true! (string-contains? (buffer-local-value 'window-class path) "workspace-pending") "window class")
        (check-true! (string-contains? (format "~a" (marginalia-row (marginalia-for 'buffer) path))
                                       (string-append "worktree visible :" (format "~a" port))) "marginalia"))
      (wt-cleanup! root))))

(deftest 'worktree-finish-rebases-lands-and-tears-down
  "a clean committed workspace asks, rebases onto the primary, lands, and tears down"
  (lambda ()
    (let* ((root (wt-repo!)) (ws (string-append root "-worktrees/finish")) (path (string-append ws "/a.txt")))
      (worktree-create root "finish")
      (write-file! (string-append root "/main.txt") "main\n")
      (wt-git-commit root "main")
      (write-file! (string-append ws "/feature.txt") "feature\n")
      (wt-git-commit ws "feature")
      (visit path)
      (workspace-finish-reminder! path "finish")
      (check-true! (string-contains? (plist-get (minibuffer-state) 'prompt) "Land and teardown worktree finish") "asks")
      (wt-answer! "y")
      (check-false! (wt-dir? ws) "torn down")
      (check-equal! (read-file (string-append root "/feature.txt")) "feature\n" "landed")
      (check-false! (daemon-workspace-owner ws) "released")
      (wt-cleanup! root))))
