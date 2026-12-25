;;; setup-test.scm --- setup.scm: the first-run setup policy.

(domain! 'testing)
(effects! '(read))

(tests-need-a-disposable-editor!
  "opens a guide window and changes first-run setup state")

(deftest 'setup-report-is-secret-free
  "the report names setup surfaces but never asks for values"
  (lambda ()
    (let ((report (setup-report)))
      (check-contains! report "Gemini Nano" "the bootstrap provider")
      (check-contains! report "Doppler" "the secret policy")
      (check-contains! report "M-x" "the teaching path")
      (check-contains! report "](#inference)" "the inference anchor")
      (check-contains! report "**api**" "every declared connector has a row")
      (check-false! (string-contains? report "sk-") "no API key prefix"))))

(deftest 'setup-knows-the-gemini-nano-connector
  "the existing connector is the provider bootstrap seam"
  (lambda ()
    (let ((gemini (assoc "Gemini Nano" (setup-connectors))))
      (check-true! gemini "the connector row")
      (check-true! (cadr gemini) "the connector is loaded")
      (check-contains! (caddr gemini) "no API key" "the local credential rule"))))

(deftest 'setup-secret-backends-hide-values
  "backend inspection returns names and commands only"
  (lambda ()
    (for-each
      (lambda (entry)
        (check-true! (string? (car entry)) "backend name")
        (check-true! (string? (cadr entry)) "backend program")
        (check-false! (and (not (equal? (caddr entry) #t))
                           (not (equal? (caddr entry) #f)))
                      "backend status is boolean"))
      (setup-secret-backends))))

(deftest 'setup-greets-with-the-detected-secret-backends
  "the wizard starts as a conversation and names only available tools"
  (lambda ()
    (let ((greeting
            (setup-secret-greeting-for
              '(("Doppler" "doppler" #t "doppler login")
                ("1Password" "op" #t "op signin")
                ("GPG" "gpg" #f "gpg --list-secret-keys")))))
      (check-equal! greeting
        "Hello. I see Doppler and 1Password. Would you like to configure your secrets?"
        "the opening question"))))

(deftest 'setup-greeting-handles-a-machine-with-no-secret-tool
  "the first question remains useful before a backend is installed"
  (lambda ()
    (check-equal!
      (setup-secret-greeting-for
        '(("Doppler" "doppler" #f "doppler login")))
      "Hello. I see no supported secret tools. Would you like to configure your secrets?"
      "the empty detection result")))

(deftest 'silent-setup-does-not-change-the-window-setup
  "a silent bot can explain a step without displaying its document"
  (lambda ()
    (let ((before (window-list)))
      (with-stub 'setup-bot-silent-mode #t
        (lambda ()
          (setup--show-document! "silent test" "# Silent\n")
          (check-equal! (window-list) before "the window list"))))))

(deftest 'the-setup-surface-registers-links-and-other-window-file-opening
  "bots can discover the window-safe command and setup documents own their links"
  (lambda ()
    (check-true! (member "find-file-other-window" (command-names))
                 "the M-x command")
    (check-true! (pair? (hook-functions '(preview-link "setup"))) "the setup link handler")))

(deftest 'setup-documents-open-at-the-beginning
  "opening M-x must not reveal a hidden end-of-document point"
  (lambda ()
    (setup--document-set! *setup-buffer* "# First\n\nLast\n")
    (check-equal! (buffer-point *setup-buffer*) 0 "the document point")))

(deftest 'setup-ai-link-route-opens-a-guide-at-its-start
  "the setup link route opens the AI guide in a readable help buffer"
  (lambda ()
    (with-stub 'setup-bot-silent-mode #f
      (lambda ()
        (buffer-set-local! *setup-buffer* 'help-title "not the AI guide")
        (setup--follow-link "ai")
        (check-equal! (buffer-local-value 'help-title *setup-buffer*) "Start with AI"
                      "the guide is open")
        (check-equal! (buffer-point *setup-buffer*) 0 "the guide starts at its title")
        (check-true! (window-showing *setup-buffer*) "the guide is visible")))
    (delete-other-windows!)))

(deftest 'welcome-marker-makes-first-frame-policy-idempotent
  "every profile sees Welcome once without legacy-state detection"
  (lambda ()
    (when (file-exists? (setup-welcome-marker-path))
      (delete-file-path! (setup-welcome-marker-path) #t))
    (check-true! (setup-welcome-needed?) "an unmarked profile needs Welcome")
    (setup-mark-welcome-seen!)
    (check-false! (setup-welcome-needed?) "the marker suppresses later frames")
    (delete-file-path! (setup-welcome-marker-path) #t)))

(deftest 'welcome-is-marked-only-after-it-opens
  "a display failure must not suppress Welcome on the next launch"
  (lambda ()
    (let ((original (command-function "setup-welcome")))
      (when (file-exists? (setup-welcome-marker-path))
        (delete-file-path! (setup-welcome-marker-path) #t))
      (define-command "setup-welcome" "test display failure"
        (lambda () (error "welcome display failed")))
      (check-equal! (car (eval-string-safe "(setup-show-welcome-once!)")) 'error
                    "the display failure is reported")
      (check-false! (file-exists? (setup-welcome-marker-path))
                    "the next launch may try again")
      (define-command "setup-welcome" "Open the welcome page" original))))

(deftest 'a-provider-secret-answers-the-direct-lane
  "llm-key answers from the secret setting that names the provider, and picks no connector"
  (lambda ()
    (with-stubs
      (list (list '*llm-keys* '())
            (list '*key-cache* (cons '("OPENROUTER_API_KEY" "zz-test-key") *key-cache*))
            (list '*default-connector* "claude-code"))
      (lambda ()
        (check-equal! (secret-for-provider "openrouter") 'openrouter-api-key "the declared secret")
        (check-equal! (llm-key "openrouter") "zz-test-key" "the key, through the setting")
        (check-true! (setup--any-llm-key?) "the direct lane has a key")
        (check-equal! *default-connector* "claude-code" "the connector is untouched")))))

;; The bug this guards: setup.scm registered the stored key by calling
;; setup-openrouter-enable! at load time. Every boot and every reload of
;; the file then set *default-connector* to "api". A chat spawned after
;; that rode the metered lane, and no ACP thread could start.
(deftest 'a-connector-asks-for-its-unset-secret
  "a secret setting in a connector's env is a requirement until it has a value"
  (lambda ()
    (with-stubs
      (list (list '*custom-vars* *custom-vars*)
            (list '*agent-connectors*
                  '(("zz-keyed" (cmd "sh" env (("ZZ_SETUP_TEST_KEY" zz-setup-test-key)))))))
      (lambda ()
        (defcustom 'zz-setup-test-key #f "A test key." 'type 'secret 'env "ZZ_SETUP_TEST_KEY")
        (let ((need (find (lambda (r) (equal? (plist-get r 'kind) 'secret))
                          (setup-connector-requirements "zz-keyed"))))
          (check-equal! (plist-get need 'secret) 'zz-setup-test-key "the declared secret")
          (check-false! (plist-get need 'met) "unset, it is a question")
          (check-contains! (list-ref (assoc "zz-keyed" (setup-inference-scan)) 3)
                           "ZZ_SETUP_TEST_KEY" "the card names it"))
        (set-symbol-value! 'zz-setup-test-key "zz-value")
        (check-true! (null? (setup--unmet (setup-connector-requirements "zz-keyed")))
                     "set, nothing is missing")
        (check-equal! (agent-env-resolve '(("ZZ_SETUP_TEST_KEY" zz-setup-test-key)))
                      '(("ZZ_SETUP_TEST_KEY" "zz-value")) "the agent gets the value")
        (unbind-global! 'zz-setup-test-key)))))

;; Boot must leave the ACP default in place. setup.scm loads before this
;; test runs, so this reads the value its load-time form produced.
(deftest 'boot-does-not-choose-the-inference-connector
  "no bundled package selects a connector while it loads"
  (lambda ()
    (check-equal! *default-connector* "claude-code"
                  "the boot default the user did not change")))

(deftest 'agent-connectors-resolve-portable-default-commands
  "built-in ACP commands resolve through PATH instead of an author's checkout"
  (lambda ()
    (check-equal!
      ;; a checkout can have built the adapter a release carries
      (with-stub 'connector-bundled-config (lambda (config) config)
        (lambda () (plist-get (agent-resolve-config '(connector "claude-code")) 'cmd)))
      "claude-agent-acp"
      "the maintained Claude ACP executable")
    (check-equal!
      (plist-get (agent-resolve-config '(connector "deepseek")) 'cmd)
      "dsh --profile acp"
      "the DeepSeek Harness ACP profile")))

(deftest 'agent-connector-command-has-a-per-user-override
  "a nonstandard adapter install can replace one connector command"
  (lambda ()
    (with-stub 'agent-connector-command-overrides
      '(("deepseek" "zz-dsh --profile acp"))
      (lambda ()
        (check-equal!
          (plist-get (agent-resolve-config '(connector "deepseek")) 'cmd)
          "zz-dsh --profile acp"
          "the configured command")))))

(deftest 'setup-never-restores-an-unavailable-default
  "missing connectors stay visible in the scan but cannot become the default"
  (lambda ()
    (with-stubs
      (list (list '*agent-connectors*
                  '(("zz-missing" (cmd "zz-compos-missing-adapter"))
                    ("gemini-nano" (backend "chrome-gemini-nano"))))
            (list 'setup-default-connector "zz-missing")
            (list '*default-connector* "zz-missing"))
      (lambda ()
        (let ((missing (assoc "zz-missing" (setup-inference-scan))))
          (check-true! missing "the missing connector is reported")
          (check-false! (list-ref missing 2) "the missing connector is unavailable"))
        (setup-apply-default-connector!)
        (check-equal! *default-connector* "gemini-nano"
                      "the first runnable connector is the fallback")))))

;;; --- PATH ---------------------------------------------------------------------

(deftest 'what-setup-finds-in-a-usual-directory-is-on-path
  "a directory an installer made after the boot goes on PATH, where a chat looks"
  (lambda ()
    (let ((found #f) (dirs #f))
      (with-stubs
        (list (list 'setup--npm-program (lambda (program) #f))
              (list 'setup--which (lambda (program) (and found "/zz/bin/zz-agent")))
              (list 'exec-path-add! (lambda (ds) (set! dirs ds) (set! found #t) '("/zz/bin"))))
        (lambda ()
          (check-equal! (executable-find "zz-agent") "/zz/bin/zz-agent" "found")
          (check-equal! dirs setup-extra-program-dirs "the usual directories"))))))

(deftest 'a-finished-install-reads-the-shell-path-again
  "only the install's own terminal variable reads PATH; the hook runs after"
  (lambda ()
    (let ((reads 0) (heard 0))
      (with-stubs
        (list (list 'exec-path-add! (lambda (ds) '()))
              (list 'exec-path-from-shell! (lambda (k) (set! reads (+ reads 1)) (k '("/zz/bin"))))
              (list 'run-hooks (lambda (h) (when (equal? h 'exec-path-changed-hook) (set! heard (+ heard 1))))))
        (lambda ()
          (setup--installed-heard "*zz*" "other" "x")
          (check-equal! reads 0 "another variable")
          (setup--installed-heard "*zz*" "compos-setup" "installed 1")
          (check-equal! reads 1 "the install's variable")
          (check-equal! heard 1 "the hook ran"))))))

;;; --- install a coding agent ----------------------------------------------------

;; BUNDLED is #t for a compos that carries the Claude adapter
(define (setup-test--with-present present fn &optional bundled)
  (with-stubs
    (list (list 'setup--program-present? (lambda (program) (and (member program present) #t)))
          (list 'connector-bundled-config
                (lambda (config)
                  (if (and bundled (plist-get config 'bundled))
                      (append (list 'cmd "/bin/sh") (plist-get config 'bundled-config) config)
                      config))))
    fn))

(deftest 'a-machine-that-cannot-run-the-bundled-adapter-uses-path
  "the bundled program is the command only where it can run"
  (lambda ()
    (let ((config '(cmd "zz-agent" bundled "init.scm" bundled-config (min-version ())))) 
      (with-stub 'connector-bundled-runs? (lambda () #t)
        (lambda () (check-equal! (plist-get (connector-bundled-config config) 'cmd)
                                 (string-append (compos-priv-dir) "/init.scm") "it runs here")))
      (with-stub 'connector-bundled-runs? (lambda () #f)
        (lambda () (check-equal! (connector-bundled-config config) config "it cannot run here"))))))

(deftest 'a-bundled-adapter-needs-only-the-users-claude
  "with the adapter in the release, setup asks for claude alone, and for an update when it is old"
  (lambda ()
    (let ((needs (lambda (present version)
                   (with-stubs
                     (list (list 'executable-find (lambda (p) (and (member p present) (string-append "/zz/" p))))
                           (list 'setup--program-version (lambda (p) version))
                           (list 'agent-connector-command-overrides '())
                           (list '*setup--new-enough* '()))
                     (lambda ()
                       (setup-test--with-present present
                         (lambda ()
                           (list (setup-agent-missing-steps "claude-code")
                                 (plist-get (car (setup-connector-requirements "claude-code")) 'met)))
                         #t))))))
      (check-equal! (map car (car (needs '() #f))) '("claude") "a bare machine needs claude, not the adapter")
      (check-false! (cadr (needs '() #f)) "and is not ready")
      (check-equal! (needs '("claude") "2.1.339") '(() #t) "claude is here: ready")
      (check-equal! (needs '("claude") "2.1.99") '((("claude" "claude update")) #f) "an old claude is updated")
      (check-equal! (needs '("claude") #f) '(() #t) "a version it cannot read does not stop the user"))))

(deftest 'an-agent-install-runs-only-the-missing-steps
  "a program already on PATH is not installed again"
  (lambda ()
    (check-equal! (map car (setup-test--with-present '()
                             (lambda () (setup-agent-missing-steps "claude-code"))))
                  '("claude" "claude-agent-acp") "a bare machine needs both")
    (check-equal! (map car (setup-test--with-present '("claude")
                             (lambda () (setup-agent-missing-steps "claude-code"))))
                  '("claude-agent-acp") "the CLI is present; the adapter is not")
    (check-equal! (map car (setup-test--with-present '()
                             (lambda () (setup-agent-missing-steps "codex-app-server"))))
                  '("codex") "codex")))

(deftest 'an-agent-install-script-installs-then-names-the-sign-in
  "the script runs each step, names the sign-in command, and leaves a shell"
  (lambda ()
    (let ((script (setup-agent-install-script "codex-app-server"
                    '(("codex" "npm install -g @openai/codex")))))
      (check-contains! script "npm install -g @openai/codex" "the step")
      (check-contains! script "codex login" "the sign-in command")
      (check-contains! script "-l" "a login shell stays"))))

(deftest 'an-installed-agent-starts-no-terminal
  "nothing runs when every program is present"
  (lambda ()
    (check-false! (setup-test--with-present '("claude" "claude-agent-acp" "npm")
                    (lambda () (setup-install-agent! "claude-code")))
                  "no install")
    (check-false! (buffer-exists? (setup-agent-install-buffer "claude-code"))
                  "no terminal buffer")))

(deftest 'an-npm-install-without-npm-starts-no-terminal
  "a missing npm stops the install before a terminal opens"
  (lambda ()
    (check-false! (setup-test--with-present '()
                    (lambda () (setup-install-agent! "codex-app-server")))
                  "no install")
    (check-false! (buffer-exists? (setup-agent-install-buffer "codex-app-server"))
                  "no terminal buffer")))

;;; --- the pages read as web pages -----------------------------------------------

(deftest 'a-setup-page-opens-rendered
  "a setup document opens in preview-mode, not as Markdown source"
  (lambda ()
    (let ((here (current-buffer)))
      (with-stub 'setup-bot-silent-mode #f
        (lambda ()
          (when (buffer-exists? "welcome") (buffer-kill! "welcome"))
          (run-command "setup-welcome")
          (check-true! (minor-mode-on? "welcome" "preview-mode") "preview-mode is on")
          (check-equal! (buffer-local-value 'preview-renderer "welcome") "markdown" "the renderer")
          (check-equal! (buffer-name "welcome") "welcome" "the page is the welcome buffer")))
      (buffer-kill! "welcome")
      (switch-to-buffer! here))))

(deftest 'the-welcome-page-has-its-doors-and-its-keys
  "the welcome page puts one real job first, the setup door second, and names the four keys"
  (lambda ()
    (let ((doc (setup-welcome-document)))
      (check-contains! doc "](compos:setup/open)" "open a folder")
      (check-contains! doc "](compos:setup/chat)" "open the chat")
      (check-contains! doc "](compos:setup/wizard)" "the wizard, second")
      (check-contains! doc "](compos:training/tutorial)" "the tutorial")
      (check-contains! doc "](compos:setup/ai)" "the AI guide")
      (check-contains! doc "| `C-x C-f` |" "the open key")
      (check-contains! doc "| `C-x C-s` |" "the save key")
      (check-contains! doc "| `C-g` |" "the stop key")
      (check-contains! doc "| `M-x` |" "the command key")
      (check-contains! doc "C-h B" "the door to every binding")
      (check-false! (string-contains? doc "guide teaches you in a chat")
                    "the page no longer promises the guide chat that was removed")
      (check-contains! doc (setup-logo-path) "the logo")
      (check-true! (file-exists? (setup-logo-path)) "the logo file ships"))))
