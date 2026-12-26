;;; command-test.scm --- interactive specs, prefix counts, this/last-command,
;;; kill appending, undo boundaries. Dummy keys under <f9>.

(domain! 'testing)
(effects! '(write))

(define *command-test-got* #f)

(define-command "zz-command-test-count" "Test: record the numeric prefix" (interactive 'p)
  (lambda (n) (set! *command-test-got* n)))

(define-command "zz-command-test-region" "Test: record the region" (interactive 'r)
  (lambda (s e) (set! *command-test-got* (list s e))))

(define-command "zz-command-test-two-inserts" "Test: two edits with a boundary between"
  (lambda ()
    (insert! "a")
    (undo-boundary!)
    (insert! "b")))

(define (command-test-buffer! text)
  (let ((buf (test-buffer! "zz-command-test-buf" text)))
    (delete-other-windows!)
    (switch-to-buffer! buf)
    (goto-char! 0)
    buf))

(deftest 'a-command-with-a-p-spec-gets-the-numeric-prefix
  "run-command collects the argument from the spec; command-call passes it"
  (lambda ()
    (set-prefix-arg! 3)
    (run-command "zz-command-test-count")
    (check-equal! *command-test-got* 3 "C-u 3 reaches the command as 3")
    (set-prefix-arg! #f)
    (run-command "zz-command-test-count")
    (check-equal! *command-test-got* 1 "no prefix is 1")
    (command-call "zz-command-test-count" 7)
    (check-equal! *command-test-got* 7 "command-call passes the argument")
    (check-true! (procedure? (command-function "zz-command-test-count")) "the function is reachable")))

(deftest 'an-r-spec-gives-the-region-as-two-arguments
  "region start and end"
  (lambda ()
    (command-test-buffer! "hello world")
    (set-mark! 2)
    (goto-char! 5)
    (run-command "zz-command-test-region")
    (check-equal! *command-test-got* '(2 5) "start and end")
    (set-mark! #f)
    (buffer-kill! "zz-command-test-buf")))

(deftest 'a-count-from-the-keys-reaches-next-line
  "universal-argument, a digit, then the motion: three lines"
  (lambda ()
    (global-set-key "<f9> u" "universal-argument")
    (global-set-key "<f9> n" "next-line")
    (command-test-buffer! "1\n2\n3\n4\n5\n")
    (dispatch-keys (list "<f9>" "u" "3" "<f9>" "n"))
    (check-true! (wait-until (lambda () (= (point) 6)) 3000 20)
                 "point moved three lines, to the start of line 4")
    (global-unset-key "<f9> u")
    (global-unset-key "<f9> n")
    (buffer-kill! "zz-command-test-buf")))

(deftest 'a-kill-after-a-kill-appends-and-last-command-names-the-kill
  "two kill-words in a row make one kill-ring entry"
  (lambda ()
    (global-set-key "<f9> k" "kill-word")
    (command-test-buffer! "aa bb cc")
    (kill-push! "zz-marker")
    (dispatch-keys (list "<f9>" "k"))
    (check-true! (wait-until (lambda () (equal? (kill-top) "aa")) 3000 20) "the first kill is an entry")
    ;; the kill ring changes while the command runs; last-command only
    ;; when it has finished
    (check-true! (wait-until (lambda () (equal? (last-command) "kill-word")) 3000 20)
                 "last-command names the kill")
    (dispatch-keys (list "<f9>" "k"))
    (check-true! (wait-until (lambda () (equal? (kill-top) "aa bb")) 3000 20)
                 "the second kill grew the entry")
    (check-equal! (kill-nth 1) "zz-marker" "and did not add one")
    (global-unset-key "<f9> k")
    (buffer-kill! "zz-command-test-buf")))

(deftest 'the-kill-ring-keeps-sixty-and-answers-empty-past-its-end
  "the newest first; a kill in front of the newest, or behind it"
  (lambda ()
    (let ((saved *kill-ring*))
      (set! *kill-ring* '())
      (check-equal! (list (kill-top) (kill-nth 3) (kill-ring-size)) '("" "" 0) "an empty ring")
      (kill-append! "b" #f)
      (kill-append! "a" #t)
      (kill-append! "c" #f)
      (check-equal! (list (kill-top) (kill-ring-size)) '("abc" 1) "one entry grew on both sides")
      (let loop ((i 0)) (when (< i 70) (kill-push! (number->string i)) (loop (+ i 1))))
      (check-equal! (list (kill-ring-size) (kill-top) (kill-nth 59) (kill-nth 60)) '(60 "69" "10" "") "the oldest go")
      (set! *kill-ring* saved))))

(deftest 'kills-from-two-lanes-do-not-lose-each-other
  "every kill of four tasks is on the ring"
  (lambda ()
    (let ((saved *kill-ring*))
      (set! *kill-ring* '())
      (for-each (lambda (t) (task-await t 10000))
        (map (lambda (n) (task-spawn (lambda () (for-each (lambda (i) (kill-push! (string-append n i))) '("1" "2" "3" "4" "5")))))
             '("a" "b" "c" "d")))
      (check-equal! (kill-ring-size) 20 "twenty kills")
      (set! *kill-ring* saved))))

(deftest 'undo-boundary-splits-one-command-into-two-steps
  "insert, boundary, insert; one undo takes back the second insert only"
  (lambda ()
    (global-set-key "<f9> i" "zz-command-test-two-inserts")
    (command-test-buffer! "")
    (dispatch-keys (list "<f9>" "i"))
    (check-true! (wait-until (lambda () (equal? (buffer-text "zz-command-test-buf") "ab")) 3000 20)
                 "both inserts landed")
    (undo!)
    (check-equal! (buffer-text "zz-command-test-buf") "a" "one undo took back b only")
    (global-unset-key "<f9> i")
    (buffer-kill! "zz-command-test-buf")))

(deftest 'set-this-command-decides-the-next-last-command
  "a command may say what it was"
  (lambda ()
    (define-command "zz-command-test-renamer" "Test: says it was yank"
      (lambda () (set-this-command! "yank")))
    (global-set-key "<f9> y" "zz-command-test-renamer")
    (command-test-buffer! "x")
    (dispatch-keys (list "<f9>" "y"))
    (check-true! (wait-until (lambda () (equal? (last-command) "yank")) 3000 20)
                 "the next command sees yank as last-command")
    (global-unset-key "<f9> y")
    (buffer-kill! "zz-command-test-buf")))

(deftest 'a-command-names-its-modes-where-it-is-defined
  "'modes offers a command only in those modes; a command a mode map binds is still offered everywhere"
  (lambda ()
    (define-command "zz-command-test-scoped" "Test: only in morg" (interactive 'p)
      (lambda (n) (set! *command-test-got* n))
      'modes '(morg-mode))
    (define-command "zz-command-test-bound" "Test: bound in a mode map"
      (lambda () #t) 'public #t)
    (define-key (mode-keymap "morg-mode") "<f9> b" "zz-command-test-bound")
    (let ((buf (command-test-buffer! "x")))
      (check-false! (command-applicable? "zz-command-test-scoped" buf) "not offered in fundamental-mode")
      (check-true! (command-applicable? "zz-command-test-bound" buf) "a mode map binding does not scope")
      (with-current-buffer buf (lambda () (set-mode! "morg-mode")))
      (check-true! (command-applicable? "zz-command-test-scoped" buf) "offered in morg-mode")
      (command-call "zz-command-test-scoped" 4)
      (check-equal! *command-test-got* 4 "the spec still reaches the function"))
    (define-key (mode-keymap "morg-mode") "<f9> b" #f)
    (buffer-kill! "zz-command-test-buf")))

;; a global function the next command's name already holds
(define (zz-command-test-held) 'function)

(deftest 'a-command-is-a-function-of-its-name
  "define-command binds the name: a call from code takes its arguments, a left-out p is 1; a name that held a function keeps it; commandp tells them apart"
  (lambda ()
    (zz-command-test-count 5)
    (check-equal! *command-test-got* 5 "the name calls the command with its argument")
    (zz-command-test-count)
    (check-equal! *command-test-got* 1 "a left-out p is 1, no prompt")
    (check-true! (commandp 'zz-command-test-count) "the name is a command")
    (check-true! (commandp zz-command-test-count) "the function is a command")
    (check-false! (commandp car) "a plain function is not")
    (define-command "zz-command-test-held" "Test: a name that held a function" (lambda () 'command))
    (check-equal! (zz-command-test-held) 'function "the function the name held stays")
    (check-equal! (command-call "zz-command-test-held") 'command "command-call runs the command")
    (undefine-command "zz-command-test-held")
    (check-equal! (zz-command-test-held) 'function "undefine-command leaves it too")))

(deftest 'a-command-row-holds-no-copy-of-the-command
  "the row of a command with no spec names the closure in the command table; a reload on the same name still rebinds it, and undefine frees the name"
  (lambda ()
    (define-command "zz-command-test-row" "Test: a row with no copy" (lambda () 'one))
    (let ((row (assoc "zz-command-test-row" *command-functions*)))
      (check-true! (and row (procedure? (cadr row)) (eq? (cadr row) (caddr row)))
                   "the row shares the command's closure with no wrapper copy"))
    (check-equal! (zz-command-test-row) 'one "the name calls the command")
    (define-command "zz-command-test-row" "Test: a row with no copy" (lambda () 'two))
    (check-equal! (zz-command-test-row) 'two "a second define rebinds the name")
    (check-true! (commandp (symbol-value 'zz-command-test-row)) "the function is a command")
    (undefine-command "zz-command-test-row")
    (check-false! (boundp 'zz-command-test-row) "undefine frees the name")))

(deftest 'a-command-defined-on-its-function
  "define-command on the function its name holds makes that function the command: code passes the arguments, M-x collects them with a procedure spec, 'show gets the answer, a second define does not wrap it twice, undefine gives the function back"
  (lambda ()
    (define (zz-command-test-add a b) (+ a b))
    (set-symbol-value! 'zz-command-test-add zz-command-test-add)
    (set! *command-test-got* #f)
    (define-command "zz-command-test-add" "Test: a command on its function"
      (interactive (lambda (k) (k (list 2 3))))
      (symbol-value 'zz-command-test-add)
      'show (lambda (v) (set! *command-test-got* v)))
    (let ((f (symbol-value 'zz-command-test-add)))
      (check-true! (commandp f) "the function is the command")
      (check-equal! (f 1 1) 2 "code passes its arguments, nothing shows")
      (check-false! *command-test-got* "a code call does not show")
      (check-equal! (command-call "zz-command-test-add" 4 4) 8 "command-call passes them too")
      (run-command "zz-command-test-add")
      (check-equal! *command-test-got* 5 "M-x collects the arguments and shows the answer")
      (define-command "zz-command-test-add" "Test: a command on its function"
        (interactive (lambda (k) (k (list 2 3))))
        (symbol-value 'zz-command-test-add))
      (check-true! (eq? (symbol-value 'zz-command-test-add) f) "a second define keeps the same function")
      (undefine-command "zz-command-test-add")
      (check-true! (eq? (symbol-value 'zz-command-test-add) f) "undefine leaves the function")
      (check-false! (commandp "zz-command-test-add") "and it is no command"))))

(deftest 'command-rows-cache-survives-unrelated-buffer-keymaps
  "adding a keymap for another buffer does not invalidate command-rows--key"
  (lambda ()
    (let* ((buf (command-test-buffer! "x"))
           (before (command-rows--key buf)))
      (define-key "zz-command-test-unrelated-buf-map" "<f9> z" "forward-char")
      (check-equal! (command-rows--key buf) before
                    "an unrelated keymap leaves the cache key unchanged")
      (buffer-kill! "zz-command-test-buf"))))

(deftest 'commands-out-of-scope-checks-derived-modes-and-minor-maps
  "active modes include major mode parents and buffer minor maps"
  (lambda ()
    (define-mode "zz-parent-scope-mode" (lambda () #t))
    (define-mode "zz-child-scope-mode" (lambda () #t) 'parent "zz-parent-scope-mode")
    (define-command "zz-parent-only-cmd" "Test: parent scope" (lambda () #t)
      'modes '(zz-parent-scope-mode))
    (define-command "zz-minor-only-cmd" "Test: minor scope" (lambda () #t)
      'modes '(zz-minor-scope-mode))
    (let ((buf (command-test-buffer! "x")))
      (check-false! (command-applicable? "zz-parent-only-cmd" buf) "hidden in fundamental-mode")
      (check-false! (command-applicable? "zz-minor-only-cmd" buf) "hidden without minor map")
      (with-current-buffer buf (lambda () (set-mode! "zz-child-scope-mode")))
      (check-true! (command-applicable? "zz-parent-only-cmd" buf) "offered in derived child mode")
      (define-key "zz-minor-scope-mode-map" "<f9> m" "zz-minor-only-cmd")
      (let ((prev (buffer-minor-maps buf)))
        (buffer-minor-maps! buf (cons "zz-minor-scope-mode-map" prev))
        (check-true! (command-applicable? "zz-minor-only-cmd" buf) "offered when minor map is active")
        (buffer-minor-maps! buf prev))
      (buffer-kill! "zz-command-test-buf"))
    (undefine-command "zz-parent-only-cmd")
    (undefine-command "zz-minor-only-cmd")
    (test-forget-catalog! "mode" "zz-parent-scope-mode")
    (test-forget-catalog! "mode" "zz-child-scope-mode")))

(deftest 'defun-registers-public-functions-with-signature-and-scope
  "defun defines a function, derives its signature, and registers it in the catalog under the active scope"
  (lambda ()
    (let ((dom *catalog-domain*) (eff *catalog-effects*))
      (unwind-protect
        (lambda ()
          (domain! 'data)
          (effects! '(pure))
          (defun (zz-defun-pub a &optional b &rest more)
            "Combine A, optional B, and MORE."
            (list a b more))
          (check-equal! (zz-defun-pub 1 2 3 4) '(1 2 (3 4)) "Scheme-style defun runs")
          (let ((e (catalog-entry 'function "zz-defun-pub")))
            (check-true! e "registered in catalog")
            (check-equal! (plist-get e 'doc) "Combine A, optional B, and MORE." "docstring kept")
            (check-equal! (plist-get e 'signature) "(zz-defun-pub A [B] MORE...)" "signature derived")
            (check-equal! (plist-get e 'domain) "data" "active domain stamped")
            (check-equal! (plist-get e 'effects) '("pure") "active effects stamped"))
          (defun zz-defun-emacs (x)
            "Double X."
            (* x 2))
          (check-equal! (zz-defun-emacs 21) 42 "Emacs-style defun runs")
          (check-equal! (plist-get (catalog-entry 'function "zz-defun-emacs") 'signature)
                        "(zz-defun-emacs X)" "Emacs-style signature derived")
          (defun (zz-defun-decl x)
            "Override domain and effects inline."
            (declare (domain buffers) (effects read) (aliases "zz-alias"))
            x)
          (let ((e (catalog-entry 'function "zz-defun-decl")))
            (check-equal! (plist-get e 'domain) "buffers" "inline declare domain")
            (check-equal! (plist-get e 'effects) '("read") "inline declare effects")
            (check-equal! (plist-get e 'aliases) "zz-alias" "inline declare aliases"))
          (check-equal! *catalog-domain* 'data "declare did not leak domain")
          (check-equal! *catalog-effects* '(pure) "declare did not leak effects"))
        (lambda ()
          (domain! dom)
          (effects! eff)
          (unbind-global! 'zz-defun-pub)
          (unbind-global! 'zz-defun-emacs)
          (test-forget-catalog! "function" "zz-defun-pub")
          (unbind-global! 'zz-defun-decl)
          (test-forget-catalog! "function" "zz-defun-emacs")
          (test-forget-catalog! "function" "zz-defun-decl"))))))

(deftest 'defun-with-interactive-registers-a-command-and-callable
  "defun with (interactive ...) registers an M-x command and binds a callable with interactive defaults"
  (lambda ()
    (let ((dom *catalog-domain*) (eff *catalog-effects*) (acc 0))
      (unwind-protect
        (lambda ()
          (domain! 'editing)
          (effects! '(write))
          (defun (zz-defun-cmd n)
            "Add N to acc."
            (interactive 'p)
            (set! acc (+ acc n))
            acc)
          (check-true! (commandp "zz-defun-cmd") "registered as a command")
          (check-equal! (command-doc "zz-defun-cmd") "Add N to acc." "command doc kept")
          (check-equal! (zz-defun-cmd) 1 "calling from Scheme with 0 args uses 'p default 1")
          (check-equal! (zz-defun-cmd 4) 5 "calling from Scheme with explicit arg passes it")
          (run-command "zz-defun-cmd")
          (check-equal! acc 6 "run-command invokes the command")
          (check-equal! (plist-get (catalog-entry 'command "zz-defun-cmd") 'domain) "editing" "command domain")
          (check-equal! (plist-get (catalog-entry 'command "zz-defun-cmd") 'effects) '("write") "command effects"))
        (lambda ()
          (domain! dom)
          (effects! eff)
          (undefine-command "zz-defun-cmd")
          (test-forget-catalog! "command" "zz-defun-cmd"))))))

(deftest 'defun-autoload-cookies-handle-public-and-interactive-forms
  "autoload-install-form! creates a function autoload for plain defun and a command autoload for interactive defun"
  (lambda ()
    (let ((dir (string-append (compos-home) "/zz-defun-autoload")))
      (shell-command->string (string-append "rm -rf " (sh-quote dir)))
      (shell-command->string (string-append "mkdir -p " (sh-quote dir)))
      (let ((file (string-append dir "/zz-da-mod.scm")))
        (write-file! file
          (string-append
            ";;;###autoload\n"
            "(defun (zz-da-fn x) \"Add one.\" (+ x 1))\n"
            ";;;###autoload\n"
            "(defun (zz-da-cmd) \"Run cmd.\" (interactive) 'ok)\n"))
        (unwind-protect
          (lambda ()
            (autoload-harvest! (list dir))
            (check-equal! (autoload-file 'zz-da-fn) file "plain defun gets function autoload")
            (check-true! (command-fn "zz-da-cmd") "interactive defun gets command autoload")
            (check-equal! (command-doc "zz-da-cmd") "Run cmd." "command autoload keeps doc")
            (check-equal! (zz-da-fn 41) 42 "calling function autoload loads file and runs")
            (check-equal! (command-call "zz-da-cmd") 'ok "interactive defun runs after load"))
          (lambda ()
            (unbind-global! 'zz-da-fn)
            (undefine-command "zz-da-cmd")
            (test-forget-catalog! "function" "zz-da-fn")
            (test-forget-catalog! "command" "zz-da-cmd")
            (set! *features* (remove (lambda (f) (equal? f 'zz-da-mod)) *features*))
            (shell-command->string (string-append "rm -rf " (sh-quote dir)))))))))
