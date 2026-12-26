;;; setup.scm --- the first-run setup bot, in Scheme.
;;;
;;; Setup is a conversation over existing editor policy. It does not own a
;;; second provider registry or a second secret store. It checks the parts
;;; already loaded, selects the local Gemini Nano connector, and teaches the
;;; user how to continue with M-x.

(domain! 'system)
(effects! '(read write external))

(defgroup 'setup "First-run setup for inference, secrets, connectors, and learning.")

(defcustom 'setup-bot-silent-mode #f
  "Keep setup prompts active, but never create, display, or replace an editor window."
  'group 'setup 'type 'boolean)

(defcustom 'setup-default-connector ""
  "The connector first-run setup chose. Empty leaves the built-in default."
  'group 'setup)

(define (setup--save-default! connector &optional model)
  ;; the connector alone is not what a new chat starts with: an older
  ;; llm-default-bundle would still win, so the choice becomes that too
  (when (boundp 'llm-default-save!)
    (llm-default-save! (if model
                           (list 'connector connector 'model model)
                           (list 'connector connector)))))

(define (setup-chosen-connector)
  "The connector the user chose for new chats, or #f before any choice: the
   setup choice, else the connector of a saved llm-default-bundle. The
   built-in *default-connector* is only a fallback that keeps chats working;
   it is never shown as a choice."
  (cond ((not (equal? setup-default-connector "")) setup-default-connector)
        ((and (boundp 'llm-bundle-resolve) (boundp 'llm-default-bundle))
         (let ((b (llm-bundle-resolve llm-default-bundle)))
           (and b (plist-get b 'connector))))
        (else #f)))

(define (setup-use-connector! name &optional model)
  "Make connector NAME, and MODEL when it is given, the one new chats use,
   and keep the choice. setup-connector-chosen-hook runs after, so a page
   that shows the choice draws it again."
  (customize-save! 'setup-default-connector name)
  (set! *default-connector* name)
  (when (and model (boundp 'set-llm-model!)) (set-llm-model! model))
  (setup--save-default! name model)
  (message (string-append "Setup: new chats use " (or model name)))
  (run-hooks 'setup-connector-chosen-hook))

(define *setup-buffer* "*setup*")

(define *setup-secret-backends*
  '(("Doppler" "doppler" "doppler login")
    ("1Password" "op" "op signin")
    ("GPG" "gpg" "gpg --list-secret-keys")
    ("macOS Keychain" "security" "security unlock-keychain")
    ("Linux Secret Service" "secret-tool" "secret-tool search service compos")))

(define *setup--npm-bin* 'unknown)

(define (setup--npm-bin)
  "The directory where `npm install -g` puts programs, or #f without npm.
   npm answers for every node version manager alike; asked once a session,
   and only when a program is not on PATH."
  (when (eq? *setup--npm-bin* 'unknown)
    (let ((prefix (string-trim (shell-command->string "npm prefix -g 2>/dev/null"))))
      (set! *setup--npm-bin*
            (if (equal? prefix "") #f (string-append prefix "/bin")))))
  *setup--npm-bin*)

(define (setup--npm-program program)
  "The full path of PROGRAM in npm's global bin, or #f when it is not there."
  (let ((bin (setup--npm-bin)))
    (and bin (file-exists? (string-append bin "/" program))
         (string-append bin "/" program))))

(define (setup--which program)
  "The full path of PROGRAM on PATH, or #f."
  (let ((path (string-trim
                (shell-command->string
                  (string-append "command -v " (sh-quote program) " 2>/dev/null")))))
    (and (string-prefix? "/" path) path)))

(define (executable-find program)
  "The full path of PROGRAM: on PATH, in npm's global bin, or in one of
   setup-extra-program-dirs. #f when this machine does not have it."
  (or (setup--which program)
      (setup--npm-program program)
      ;; an installer can make one of the usual directories after the boot.
      ;; It goes on PATH, so that a chat finds what setup finds
      (and (pair? (exec-path-add! setup-extra-program-dirs))
           (setup--which program))))

(define (setup--program-present? program)
  "#t when PROGRAM is on PATH, or installed where PATH does not look."
  (and (executable-find program) #t))

(define setup-extra-program-dirs
  ;; where installers put programs that a GUI-launched editor's PATH can
  ;; miss: user dirs, Homebrew (macOS and Linux), distro and snap dirs
  '("~/.local/bin" "~/.claude/local" "~/.bun/bin" "~/.cargo/bin"
    "/opt/homebrew/bin" "/usr/local/bin" "/home/linuxbrew/.linuxbrew/bin"
    "~/.linuxbrew/bin" "/usr/bin" "/bin" "/snap/bin"))

;; a chat starts its agent from PATH alone. The daemon reads the shell's PATH
;; as it starts; these come after it, for a shell that does not answer
(exec-path-add! setup-extra-program-dirs)

(define (setup-refresh-path! &optional k)
  "Read PATH from the login shell again, off the lane, then run
   exec-path-changed-hook and call K with the directories added, or #f when
   the shell did not answer."
  (exec-path-add! setup-extra-program-dirs)
  (exec-path-from-shell!
    (lambda (added)
      ;; another node can have another global bin
      (set! *setup--npm-bin* 'unknown)
      (run-hooks 'exec-path-changed-hook)
      (when k (k added)))))

;; an install terminal says it finished: the program can be in a directory
;; that only a new shell has on PATH
(define (setup--installed-heard buf name value)
  (when (equal? name "compos-setup") (setup-refresh-path!)))
(add-hook! 'terminal-var-hook 'setup--installed-heard)

(define (setup--bundled-hidden-by? name path)
  (let* ((e (assoc name *agent-connectors*))
         (config (if e (cadr e) '()))
         (program (setup--cmd-program (plist-get config 'cmd))))
    (and program (plist-get (connector-bundled-config config) 'env-programs)
         (equal? path (setup--npm-program program)))))

(define (setup--adopt-npm-command! name)
  "When the program of connector NAME is not on PATH but npm installed it,
   save its full path as the connector's command, so a chat can start it.
   A saved path whose program is gone, after a node upgrade, is dropped."
  (let ((others (filter (lambda (o) (not (equal? (car o) name)))
                        agent-connector-command-overrides))
        (saved (assoc name agent-connector-command-overrides)))
    (when (and saved (string? (cadr saved))
               (let ((p (setup--cmd-program (cadr saved))))
                 (and p (equal? (substring p 0 1) "/")
                      (or (not (file-exists? p))
                          ;; the npm path saved here before would hide the
                          ;; adapter that compos now carries
                          (setup--bundled-hidden-by? name p)))))
      (customize-save! 'agent-connector-command-overrides others))
    (let* ((cmd (plist-get (connector-config name) 'cmd))
           (program (and (string? cmd) (setup--cmd-program cmd)))
           (full (and program (not (equal? (substring program 0 1) "/"))
                      (not (setup--which program))
                      (setup--npm-program program))))
      (when full
        (customize-save! 'agent-connector-command-overrides
                         (cons (list name (string-append full (substring cmd (string-length program) (string-length cmd))))
                               others))))))

(define *setup-secret-probes*
  ;; Readiness, not just installation. Every probe is local, non-interactive,
  ;; and value-free: it must not unlock a vault, call the network, or print a
  ;; secret. An empty answer, or "0", means the tool is there but not set up.
  '(("Doppler" "test -f \"$HOME/.doppler/.doppler.yaml\" && echo configured")
    ("1Password" "op account list --format=json")
    ("GPG" "gpg --list-secret-keys --with-colons | grep -c '^sec'")
    ("macOS Keychain" "security list-keychains")
    ("Linux Secret Service" "printenv DBUS_SESSION_BUS_ADDRESS")))

(define *setup-probe-empties* '("" "0" "[]" "{}" "null" "none"))

(define (setup--probe-yes? cmd)
  "#t when a readiness probe answers anything real. The output is tested and
   discarded, never shown: a probe that printed a secret would put it in a
   buffer and a transcript. An answer can be present and still mean no --
   `grep -c` says 0, and `op account list --format=json` says [] when no
   account is configured -- so emptiness is a set, not just the empty string."
  (let ((out (string-trim (shell-command->string (string-append cmd " 2>/dev/null")))))
    (not (member out *setup-probe-empties*))))

(define (setup-secret-scan)
  "Each known secret provider as (NAME INSTALLED? READY? HINT). INSTALLED? is
   the program; READY? is whether it has been signed in to or configured. The
   two differ, and the difference is the whole reason to probe: an installed
   Doppler that was never logged in resolves every key to empty."
  (map (lambda (entry)
         (let* ((name (car entry))
                (program (cadr entry))
                (signin (caddr entry))
                (installed? (setup--program-present? program))
                (probe (assoc name *setup-secret-probes*))
                (ready? (and installed? probe
                             (setup--probe-yes? (cadr probe)))))
           (list name installed? ready?
                 (cond ((not installed?) (string-append "not installed: " program))
                       (ready? "ready")
                       (else (string-append "installed; run `" signin "`"))))))
       *setup-secret-backends*))

(define (setup-secret-backends)
  "Return secret backends as (NAME PROGRAM AVAILABLE COMMAND), without values."
  (map (lambda (entry)
         (list (car entry) (cadr entry)
               (setup--program-present? (cadr entry)) (caddr entry)))
       *setup-secret-backends*))

(define (setup--available-secret-backends backends)
  (filter (lambda (entry) (nth 2 entry)) backends))

(define (setup--join-names names)
  (cond ((null? names) "no supported secret tools")
        ((null? (cdr names)) (car names))
        ((null? (cddr names)) (string-append (car names) " and " (cadr names)))
        (else
          (string-append (string-join (reverse (cdr (reverse names))) ", ")
                         ", and " (car (reverse names))))))

(define (setup-secret-greeting-for backends)
  "Return the first setup question for BACKENDS."
  (string-append "Hello. I see "
                 (setup--join-names
                   (map car (setup--available-secret-backends backends)))
                 ". Would you like to configure your secrets?"))

(define (setup-secret-greeting)
  "Return the first setup question, using the installed secret tools."
  (setup-secret-greeting-for (setup-secret-backends)))

(define (setup--yes-no value)
  (if value "ready" "not found"))

(define (setup--connector-ready? name)
  (and (boundp 'connector-config)
       (plist-get (connector-config name) 'backend)))

(define (setup-connectors)
  "Return connector readiness for mail, Spotify, and Gemini Nano."
  (list (list "Gemini Nano" (setup--connector-ready? "gemini-nano")
              "Chrome Prompt API; no API key")
        (list "Spotify" (boundp 'spotify-now-playing)
              "Chrome tab; sign in in the tab")
        (list "Mail" (boundp 'notmuch-inbox)
              "notmuch CLI and a local mail index")))

(define (setup-provider-bootstrap!)
  "Select Gemini Nano as the safe local first provider."
  (if (setup--connector-ready? "gemini-nano")
      (begin
        (set! *default-connector* "gemini-nano")
        (message "Setup: Gemini Nano is the default local connector")
        "gemini-nano")
      (begin
        (message "Setup: Gemini Nano connector is not loaded")
        #f)))

(define (setup--cmd-program cmd)
  "The program a connector's cmd runs: the first word, before its arguments."
  (cond ((or (not cmd) (equal? cmd "")) #f)
        ;; the path of a file is one word: it can have a space in it
        ((and (string-prefix? "/" cmd) (file-exists? cmd)) cmd)
        (else (car (string-split cmd " ")))))

(define (setup--cmd-available? cmd)
  "#t when this machine can actually run the connector's command. The first
   word must exist, and so must every absolute path it is given: an interpreter
   like node is always present, so testing it alone calls a missing script
   available. A flag value is not a path, so only /... tokens are tested."
  (let ((program (setup--cmd-program cmd)))
    (and program
         (if (equal? (substring program 0 1) "/")
             (file-exists? program)
             (setup--program-present? program))
         (let loop ((words (cdr (string-split cmd " "))))
           (cond ((null? words) #t)
                 ((and (> (string-length (car words)) 0)
                       (equal? (substring (car words) 0 1) "/")
                       (not (file-exists? (car words))))
                  #f)
                 (else (loop (cdr words))))))))

;; the secret settings that serve a direct-API provider (keys.scm)
(define (setup--provider-secrets)
  (filter (lambda (s) (secret-prop s 'provider)) (secret-settings)))

(define (setup--any-llm-key?)
  "#t when the direct lane has a key: a registered one, or a provider's secret setting."
  (and (or (find (lambda (e) (let ((v (cadr e))) (and (string? v) (not (equal? v ""))))) *llm-keys*)
           (find secret-set? (setup--provider-secrets)))
       #t))

(define *setup-interpreters* '("node" "python" "python3" "ruby" "bun" "deno" "env"))

(define (setup--cmd-label cmd)
  "What to name when a command is missing. An interpreter is always installed,
   so for `node /path/agent.js` the missing thing is the script, not node. For
   anything else the program itself is the answer; a flag value is never it."
  (let ((program (setup--cmd-program cmd)))
    (cond
      ((not program) "no command declared")
      ((not (member (file-name-nondirectory program) *setup-interpreters*)) program)
      (else
       (let loop ((words (cdr (string-split cmd " "))))
         (cond ((null? words) program)
               ((and (> (string-length (car words)) 0)
                     (not (equal? (substring (car words) 0 1) "-"))
                     (string-contains? (car words) "/"))
                (car words))
               (else (loop (cdr words)))))))))

;;; --- requirements ----------------------------------------------------------------
;;; Setup keeps no list of what to ask. Each connector declares its needs in
;;; its own config, and each secret is a setting of type secret (keys.scm):
;;;
;;;   cmd           the program it runs; missing, it needs installing
;;;   install       ((PROGRAM COMMAND) ...), the steps that install it
;;;   signin        the command the user runs once to sign in
;;;   env           ((VAR SECRET) ...); an unset secret setting is a question
;;;   signin-files  files under HOME that a finished sign-in leaves; one
;;;                 present answers for the secrets
;;;
;;; A direct-API connector (backend req-llm) needs one key from any
;;; provider. An MCP server needs every secret setting its spec names.
;;;
;;; A requirement is a plist: 'kind (program, secret or one-secret), 'owner,
;;; 'met, and 'program 'install, or 'secret, or 'secrets.

(define (setup--connector-secrets config)
  (filter secret-setting? (map cadr (or (plist-get config 'env) '()))))

(define (setup--signed-in-by-file? config)
  (let loop ((fs (or (plist-get config 'signin-files) '())))
    (cond ((null? fs) #f)
          ((file-exists? (string-append (getenv "HOME") "/" (car fs))) #t)
          (else (loop (cdr fs))))))

(define (setup-connector-requirements name)
  (let* ((config (connector-config name))
         (backend (plist-get config 'backend))
         (cmd (plist-get config 'cmd)))
    (cond
      ((equal? backend "chrome-gemini-nano") '())
      ((equal? backend "req-llm")
       (list (list 'kind 'one-secret 'owner name 'met (setup--any-llm-key?)
                   'secrets (setup--provider-secrets))))
      (else
       (setup--adopt-npm-command! name)
       (let* ((config (connector-config name))
              (cmd (plist-get config 'cmd))
              ;; a bundled adapter is always here; what it runs can be missing
              (missing (if (plist-get config 'env-programs) (setup-agent-missing-steps name) '()))
              (signed-in (setup--signed-in-by-file? config)))
         (cons (list 'kind 'program 'owner name 'met (and (null? missing) (setup--cmd-available? cmd))
                     'program (if (pair? missing) (car (car missing)) (setup--cmd-label cmd))
                     'install (plist-get config 'install))
               (map (lambda (s)
                      (list 'kind 'secret 'owner name 'secret s
                            'met (or signed-in (secret-set? s))))
                    (setup--connector-secrets config))))))))

;; the secret settings anywhere in an MCP spec
(define (setup--spec-secrets v)
  (cond ((secret-setting? v) (list v))
        ((pair? v) (append (setup--spec-secrets (car v)) (setup--spec-secrets (cdr v))))
        (else '())))

(define (setup-mcp-requirements)
  (apply append
    (map (lambda (e)
           (map (lambda (s)
                  (list 'kind 'secret 'owner (symbol->string (car e)) 'secret s
                        'met (secret-set? s)))
                (setup--spec-secrets (cadr e))))
         (if (boundp '*mcp-registry*) *mcp-registry* '()))))

(define (setup-requirements)
  "Every declared need of every connector and MCP server."
  (append (apply append (map setup-connector-requirements (connector-names)))
          (setup-mcp-requirements)))

(define (setup--unmet reqs)
  (filter (lambda (r) (not (plist-get r 'met))) reqs))

(define (setup-secret-label s)
  (or (secret-prop s 'doc) (symbol->string s)))

;; what a card or report says about an unmet requirement
(define (setup--requirement-label r)
  (let ((kind (plist-get r 'kind)))
    (cond
      ((equal? kind 'program) (string-append "not installed: " (plist-get r 'program)))
      ((equal? kind 'secret)
       (string-append "needs " (or (secret-prop (plist-get r 'secret) 'env)
                                    (symbol->string (plist-get r 'secret)))
                      (if (pair? (plist-get (connector-config (plist-get r 'owner)) 'signin-files))
                          " or a sign-in" "")))
      (else "needs an API key"))))

;; The setup screen lists connectors most popular first; one it does not
;; name goes after these, in declaration order.
(define setup-connector-popularity
  '("claude-code" "codex-app-server" "gemini" "opencode" "api"
    "deepseek" "kimi" "opencode-go" "gemini-nano"))

(define (setup-connector-names)
  (let* ((names (connector-names))
         (known (filter (lambda (n) (member n names)) setup-connector-popularity)))
    (append known (filter (lambda (n) (not (member n known))) (reverse names)))))

(define (setup-inference-scan)
  "Every declared connector with what this machine can actually run it.
   (NAME KIND READY? DETAIL NEXT). NEXT is the first unmet requirement, or
   false. Declaration is not availability: a connector that is declared and
   cannot run is the thing a first run has to say out loud."
  (map (lambda (name)
         (let* ((backend (plist-get (connector-config name) 'backend))
                (kind (cond ((equal? backend "chrome-gemini-nano") "local")
                            ((equal? backend "req-llm") "hosted")
                            (else "acp")))
                (unmet (setup--unmet (setup-connector-requirements name))))
           (cond
             ((equal? kind "local")
              (let ((ready? (and (setup--connector-ready? name) #t)))
                (list name kind ready?
                      (if ready? "connector loaded; test browser Prompt API support"
                          "needs a Chrome with the Prompt API")
                      #f)))
             ((null? unmet)
              (list name kind #t (if (equal? kind "hosted") "a key is registered" "ready") #f))
             (else
              (list name kind #f (setup--requirement-label (car unmet)) (car unmet))))))
       (setup-connector-names)))

;; Answer the first unmet requirement of connector NAME, then K. With none
;; left, NAME becomes the default. A question that stays unanswered goes on
;; to K rather than asking again.
(define (setup-satisfy! name k)
  (let ((unmet (setup--unmet (setup-connector-requirements name))))
    (if (null? unmet)
        (begin
          (setup-use-connector! name)
          (k))
        (let* ((r (car unmet))
               (kind (plist-get r 'kind))
               (again (lambda ()
                        (if (equal? (setup--unmet (setup-connector-requirements name)) unmet)
                            (k)
                            (setup-satisfy! name k)))))
          (cond
            ((equal? kind 'program)
             (if (pair? (plist-get r 'install))
                 (begin
                   (setup-install-agent! name)
                   (message (string-append "Setup: installing " (plist-get r 'program)
                                           "; run M-x setup again when it is done")))
                 (message (string-append "Setup: install " (plist-get r 'program) " first")))
             (k))
            ((equal? kind 'secret)
             (setup-ask-secret! (plist-get r 'secret) name again))
            (else
             (let ((ss (plist-get r 'secrets)))
               (minibuffer-read "Which key? " (map setup-secret-label ss)
                 (lambda (label)
                   (let ((s (find (lambda (s) (equal? (setup-secret-label s) label)) ss)))
                     (if s (setup-ask-secret! s name again) (k))))))))))))

(define (setup-inference-available)
  "The connector names this machine can run now."
  (map car (filter (lambda (row) (car (cdr (cdr row)))) (setup-inference-scan))))

;; A setup document opens at its beginning. The point at the end would
;; hide the start of the document from the reader.
(define (setup--document-set! buf text)
  (buffer-set-text! buf text #f)
  (buffer-goto! buf 0))

;; A bot document never takes the user's selected window. Silent mode does
;; not create or display the document, so it cannot alter the window tree.
(define (bot-show-document-other-window! buf title markdown silent?)
  (if silent?
      (message (string-append "Setup: " title))
      (begin
        (setup--document-set! buf markdown)
        (buffer-set-local! buf 'help-title title)
        (with-current-buffer buf (lambda () (set-mode! "help-mode")))
        ;; a setup page is a page to read: it opens rendered, never as source
        (unless (minor-mode-on? buf "preview-mode")
          (enable-minor-mode! buf "preview-mode"))
        (display-buffer-other-window! buf))))

(define (setup--show-document! title markdown &optional name)
  (bot-show-document-other-window!
    (or name *setup-buffer*) title markdown setup-bot-silent-mode))

;;; --- guided setup -------------------------------------------------------------

(define (setup--secret-help! name)
  (setup--show-document! (string-append name " setup")
    (cond
      ((equal? name "1Password")
       (string-append
         "# 1Password\n\n"
         "Sign in with `op signin`. Keep references in config, not secret values.\n\n"
         "The current key chain reads environment variables, local key files, and Doppler.\n"
         "A later 1Password adapter can resolve `@NAME` references through `op`.\n"))
      ((equal? name "GPG")
       (string-append
         "# GPG\n\n"
         "Check your private keys with `gpg --list-secret-keys`.\n\n"
         "Use GPG for encrypted files. Do not put decrypted values in Scheme config.\n"))
      ((equal? name "macOS Keychain")
       (string-append
         "# macOS Keychain\n\n"
         "The `security` command can read Keychain items after macOS grants access.\n\n"
         "The setup bot does not copy a secret into a buffer or transcript.\n"))
      (else
       (string-append
         "# Linux Secret Service\n\n"
         "Use `secret-tool` with your desktop keyring.\n\n"
         "The setup bot does not copy a secret into a buffer or transcript.\n")))))

(define (setup--show-doppler!)
  (if setup-bot-silent-mode
      (message "Doppler is available. Silent setup kept the window layout unchanged.")
      (begin
        (buffer-create *doppler-buffer*)
        (buffer-set-local! *doppler-buffer* 'window-class #f)
        (buffer-set-local! *doppler-buffer* 'window-style #f)
        (buffer-set-local! *doppler-buffer* 'group *doppler-group*)
        (unless (buffer-local-value 'doppler-project *doppler-buffer*)
          (buffer-set-local! *doppler-buffer* 'doppler-project key-doppler-project))
        (unless (buffer-local-value 'doppler-config *doppler-buffer*)
          (buffer-set-local! *doppler-buffer* 'doppler-config key-doppler-config))
        (with-current-buffer *doppler-buffer* (lambda () (set-mode! "doppler-mode")))
        (display-buffer-other-window! *doppler-buffer*))))

(define (setup--configure-secret-backend! name)
  (if (equal? name "Doppler")
      (setup--show-doppler!)
      (setup--secret-help! name)))

(define (setup-report)
  "Return a secret-free setup report for the bot and the user."
  (string-append
    "# Setup status\n\n"
    "[Inference](#inference) · [Secrets](#secret-backends) · "
    "[Connectors](#connectors) · [Lessons](#next-lessons)\n\n"
    "---\n\n"
    "## Inference\n\n"
    "Each connector declares what it needs. `M-x setup` asks for what is missing.\n\n"
    (setup--table '("" "Connector" "State" "Next step")
      (map (lambda (row)
             (let ((next (list-ref row 4)))
               (list (setup--state (list-ref row 2))
                     (string-append "**" (car row) "**")
                     (list-ref row 3)
                     (cond ((not next) "")
                           ((pair? (plist-get next 'install)) "`M-x setup-install-connector`")
                           ((equal? (plist-get next 'kind) 'program)
                            (string-append "install `" (plist-get next 'program) "`"))
                           (else "add a key in `M-x setup`")))))
           (setup-inference-scan)))
    "\n## Secret backends\n\n"
    "The key chain reads environment variables, `~/.compos` key files, then Doppler. "
    "The setup bot never prints secret values.\n\n"
    (setup--table '("" "Tool" "Command")
      (map (lambda (b)
             (list (setup--state (nth 2 b))
                   (string-append "**" (car b) "**")
                   (string-append "`" (nth 1 b) "`")))
           (setup-secret-backends)))
    "\n## Connectors\n\n"
    (setup--table '("" "Connector" "Detail")
      (map (lambda (c)
             (list (setup--state (cadr c))
                   (string-append "**" (car c) "**")
                   (caddr c)))
           (setup-connectors)))
    "\n## Next lessons\n\n"
    (setup--table '("Command" "What you learn")
      '(("[`M-x setup-teach-code`](compos:setup/code)" "The code-agent workflow.")
        ("[`M-x setup-teach-keys`](compos:setup/keys)" "M-x and the editor philosophy.")
        ("`M-x apropos`" "Search the live command and function catalog.")))))

(define-command "setup-report" "Open the secret-free setup status report"
  setup-report
  'show (lambda (text) (setup--show-document! "compos setup" text)))

(define-command "setup-bootstrap-gemini" "Set Gemini Nano as the default local connector"
  (lambda ()
    (setup-provider-bootstrap!)
    (setup--show-document! "Gemini Nano" (string-append
      "# Gemini Nano\n\n"
      "[Back to setup](compos:setup/report)\n\n"
      "Gemini Nano runs locally through a Chrome tab. It needs no API key.\n\n"
      "Open or focus Chrome, then use `M-x start-chat` or your normal chat command.\n"
      "The setup bot selected `gemini-nano` as the default connector.\n"))))

(define-command "setup-teach-code" "Teach the code-agent workflow"
  (lambda ()
    (setup--show-document! "learning to write code" (string-append
      "# Writing code with an agent\n\n"
      "[← Back to setup](compos:setup/report)\n\n"
      "---\n\n"
      (setup--table '("Step" "Do this")
        '(("**1**" "Open a project file with `C-x C-f`.")
          ("**2**" "Start a chat with `M-x start-chat`.")
          ("**3**" "Turn on `M-x code-agent-mode` in that chat.")
          ("**4**" "Ask for a plan before you ask for an edit.")
          ("**5**" "Review the buffer diff.")
          ("**6**" "Run the focused tests, then the relevant full suite.")))
      "\n> **How it works.** The agent edits live buffers through named tools. "
      "Scheme owns the policy. The BEAM owns processes, sockets, PTYs, and model transport.\n\n"
      "Use `(skill \"code-editing\")` when the agent needs the full code skill.\n"))))

(define-command "setup-teach-keys" "Teach M-x and the compos philosophy"
  (lambda ()
    (setup--show-document! "M-x and the editor philosophy" (string-append
      "# M-x and the editor philosophy\n\n"
      "[← Back to setup](compos:setup/report)\n\n"
      "---\n\n"
      "**`M-x` runs a named command.** Type part of a command name, then select it. "
      "Commands are the stable interface for people and agents. Key bindings are preferences.\n\n"
      (setup--table '("Key" "What it does")
        '(("`M-x apropos`" "Search commands and functions by words.")
          ("`M-x contextual-help`" "Explain the current buffer.")
          ("`C-h k`" "Explain a key.")
          ("`C-h m`" "Explain the current mode.")
          ("`M-:`" "Evaluate Scheme.")))
      "\n> **The philosophy.** The editor keeps state in buffers. Windows compose views. "
      "Modes add local policy. Scheme decides editor behaviour, and Elixir supplies "
      "the mechanisms that Scheme cannot provide. This keeps the system open, "
      "inspectable, and teachable.\n"))))

(define (setup-logo-path)
  (string-append (compos-priv-dir) "/images/compos-logo-small.png"))

;; The first page a new user reads. It is a web page in the preview: the
;; logo, one promise, one job to do now, the setup door after it, and four
;; keys. Each door is a compos: link, so a click runs the setup command it
;; names. One real job comes first: a user without a model can still open,
;; edit and save.
(define (setup-welcome-document)
  (string-append
    "# Welcome to Compos\n\n"
    "![Compos](" (setup-logo-path) ")\n\n"
    "**A composable computer for knowledge work.** Buffers, windows and agents. "
    "Everything here is a buffer.\n\n"
    "---\n\n"
    "## Do one job now\n\n"
    (setup--table '("Step" "How")
      '(("**[Open a folder ->](compos:setup/open)**"
         "Press `C-x C-f` and choose a folder. Its files list beside this page.")
        ("**[Open the chat ->](compos:setup/chat)**"
         "Press `C-c c` in the file you opened.")
        ("**Ask one thing**"
         "Type a question in the chat and press `RET`.")))
    "\n## Connect the agent\n\n"
    "**[Set up Compos ->](compos:setup/wizard)** chooses the model new chats use. "
    "A key is not needed to open and edit files.\n\n"
    "## Four keys\n\n"
    (setup--table '("Key" "What it does")
      '(("`C-x C-f`" "Open a file or a folder.")
        ("`C-x C-s`" "Save the buffer.")
        ("`C-g`" "Stop anything. No key press is hard to undo.")
        ("`M-x`" "Run any command by name.")))
    "More keys: `C-h B` lists every binding.\n\n"
    "## What everything is\n\n"
    "- **Buffer** - holds text: a file, a chat, a mail thread, a web page, or command output.\n"
    "- **Window** - shows a buffer. Windows split. Each window keeps its own point.\n"
    "- **Group** - the buffers of one task, with their layout. Switch to a group, and the task comes back.\n\n"
    "> **The agent works in your buffers.** A chat is a buffer, so it sits beside the work it is about.\n\n"
    "---\n\n"
    "**Read next:** [Start the tutorial ->](compos:training/tutorial) - the tutorial opens beside the window. "
    "[Read the AI guide ->](compos:setup/ai) - [M-x and the editor philosophy](compos:setup/keys) - "
    "[Setup status](compos:setup/report)\n"))

(define-command "setup-welcome" "Open the welcome page"
  (lambda ()
    (setup--show-document! "Welcome to Compos" (setup-welcome-document) "welcome")
    ;; the Start room, when the wizard package that defines it is loaded
    (if (boundp 'setup-start-room!) (setup-start-room!) #f)))

;; The docs name this command (USER-GUIDE.md, INSTALL.md, the onboarding
;; skill); the package that carried it left the tree in c8ae7acc. The first
;; minute it promised is the welcome page now, so the name opens that.
(define-command "onboarding" "Open the welcome page: the first minute"
  (lambda () (run-command "setup-welcome")))

(define-command "setup-ai-guide" "Read the first-run AI setup guide"
  (lambda ()
    (let ((guide (read-file
                   (string-append (compos-priv-dir)
                                  "/tutorials/START-WITH-AI.md"))))
      (if guide
          (setup--show-document! "Start with AI" guide)
          (message "The bundled AI guide is missing")))))

(define (setup-welcome-marker-path)
  (string-append (compos-state-dir) "/welcome-seen"))

(define (setup-welcome-needed?)
  (not (file-exists? (setup-welcome-marker-path))))

(define (setup-mark-welcome-seen!)
  (write-file! (setup-welcome-marker-path) "1\n")
  #t)

(define (setup-show-welcome-once!)
  (when (setup-welcome-needed?)
    (run-command "setup-welcome")
    (report-errors "Could not record that the Welcome page was shown"
      (lambda () (setup-mark-welcome-seen!)))))

(define (setup--table header rows)
  "A Markdown pipe table. HEADER and each row are lists of cell strings."
  (let ((line (lambda (cells)
                (string-append "| " (string-join cells " | ") " |\n"))))
    (string-append
      (line header)
      (line (map (lambda (c) "---") header))
      (apply string-append (map line rows)))))

(define (setup--state found?) (if found? "● ready" "○ setup"))

;;; --- install a coding agent -----------------------------------------------------

;; A connector declares its install: 'install is ((PROGRAM COMMAND) ...), the
;; steps that install each program that is missing, in order, and 'signin is
;; the command the user runs once after the install. The npm packages resolve
;; through PATH, so the connectors find them.

;; the config of connector NAME when it declares install steps, else #f
(define (setup--agent-install name)
  (let ((config (connector-config name)))
    (and (pair? (plist-get config 'install)) config)))

(define (setup-agent-missing-steps name)
  "The (PROGRAM COMMAND) steps of connector NAME whose program is not on PATH,
   and the update of one that is older than the connector can use."
  (let ((config (connector-config name)))
    (append
      (filter (lambda (step) (not (setup--program-present? (car step))))
              (or (plist-get config 'install) '()))
      (map (lambda (m) (list (car m) (caddr m)))
           (filter (lambda (m) (setup--program-old? (car m) (cadr m)))
                   (or (plist-get config 'min-version) '()))))))

;; (PATH VERSION) of each program that was new enough: programs only move up,
;; so one good answer is enough
(define *setup--new-enough* '())

(define (setup--program-version path)
  "The version PATH says with --version, such as 2.1.339, or #f."
  (let ((word (car (string-split (string-trim (shell-command->string
                                                (string-append (sh-quote path) " --version 2>/dev/null </dev/null")))
                                 " "))))
    (and (pair? (cdr (string-split word ".")))
         (string->number (car (string-split word ".")))
         word)))

(define (setup--program-old? program least)
  "#t when PROGRAM is here and says a version before LEAST."
  (let ((path (executable-find program)))
    (and path
         (not (member (list path least) *setup--new-enough*))
         (let ((v (setup--program-version path)))
           (if (and v (release-version<? v least))
               #t
               (begin (set! *setup--new-enough* (cons (list path least) *setup--new-enough*)) #f))))))

(define (setup--steps-need-npm? steps)
  (and (find (lambda (step) (string-prefix? "npm " (cadr step))) steps) #t))

;; the line an install terminal prints when it finished: it sets the
;; terminal variable compos-setup (OSC 1337 SetUserVar), and the setup wizard,
;; which listens on terminal-var-hook, looks again. The time makes each
;; value new: the terminal sends a variable only when it changed
(define setup--done-signal
  "printf '\\033]1337;SetUserVar=compos-setup=%s\\007' \"$(printf \"installed %s\" \"$(date +%s)\" | base64)\"")

(define (setup-agent-install-script name steps)
  "The shell text that runs STEPS for agent NAME, then leaves a login shell.
   The shell stays so that the user can read the output and sign in."
  (let ((signin (plist-get (setup--agent-install name) 'signin)))
    (string-append
      ;; a quiet download looks like a hung black screen: say what runs
      ;; and that it takes a while, before each step
      "printf '\\nSetting up " name " for compos. Only what is missing is installed; programs you already have stay as they are.\\n' && "
      (string-join
        (map (lambda (step)
               (string-append "printf '\\n==> Installing " (car step) " ...\\n' && " (cadr step)))
             steps)
        " && ")
      ;; a version manager serves node through shims; a new global
      ;; program has none until a rehash, and the shell cannot find it
      ;; npm says where it put the program, whatever manages node; the
      ;; shell after the install finds it there even when PATH does not
      (if (setup--steps-need-npm? steps)
          " && export PATH=\"$(npm prefix -g)/bin:$PATH\""
          "")
      " && " setup--done-signal
      " && printf '\\n%s installed. Run `%s` once to sign in, then M-x setup.\\n' "
      "'" name "' '" signin "'"
      "; exec \"${SHELL:-/bin/sh}\" -l")))

(define (setup-agent-install-buffer name)
  (string-append "*setup-install:" name "*"))

(define (setup-install-agent! name &optional show)
  "Install the coding agent NAME in a terminal buffer. Return the buffer, or
   #f when nothing runs: every program is present, or npm is missing. SHOW
   puts the buffer on screen; the default opens it in the next column,
   so the screen that asked for the install stays."
  (let ((steps (setup-agent-missing-steps name)))
    (cond
      ((null? steps)
       (message (string-append "Setup: " name " is already installed"))
       #f)
      ((and (setup--steps-need-npm? steps) (not (setup--program-present? "npm")))
       (message "Setup: npm is missing; install Node.js first")
       #f)
      (else
       (let ((buf (setup-agent-install-buffer name)))
         (buffer-create buf)
         (buffer-set-local! buf 'mode-name "term-mode")
         (buffer-set-local! buf 'terminal-command
                            (setup-agent-install-script name steps))
         (with-current-buffer buf (lambda () (terminal-mode-init! buf)))
         ;; a restore must not run the install again: the restored
         ;; buffer starts a plain login shell over the old transcript
         (buffer-set-local! buf 'terminal-command #f)
         (unless setup-bot-silent-mode ((or show display-buffer-other-window!) buf))
         buf)))))

(effects! '(write execute external))

(define-command "exec-path-from-shell"
  "Read PATH again from your login shell, so that agents find new programs"
  (lambda ()
    (setup-refresh-path!
      (lambda (added)
        (message
          (cond ((not added) "PATH: the login shell did not answer; PATH is unchanged")
                ((null? added) "PATH: nothing new in the login shell")
                (else (string-append "PATH: added " (string-join added ", ")))))))))

(define-command "setup-install-connector"
  "Install the agent program of a connector in a terminal buffer"
  (lambda ()
    (let ((names (filter (lambda (n) (pair? (setup-agent-missing-steps n))) (setup-connector-names))))
      (if (null? names)
          (message "Setup: every agent with install steps is installed")
          (minibuffer-read "Install the agent for: " names setup-install-agent!)))))

(effects! '(read write external))

(define (setup-inference-acp-available)
  "The coding agents this machine can actually start."
  (map car (filter (lambda (row) (and (equal? (list-ref row 1) "acp")
                                      (list-ref row 2)))
                   (setup-inference-scan))))

(define (setup--secrets-rows)
  (setup--table '("" "Provider" "Detail")
    (map (lambda (row)
           (list (setup--state (list-ref row 2))
                 (string-append "**" (list-ref row 0) "**")
                 (list-ref row 3)))
         (setup-secret-scan))))

(define (setup--secrets-document)
  (string-append
    "# Your secrets\n\n"
    "[← Back to setup](compos:setup/report)\n\n"
    "**No coding agent is installed here,** so inference must come from a hosted model, "
    "and a hosted model needs an API key.\n\n"
    "---\n\n"
    "## What this machine has\n\n"
    (setup--secrets-rows)
    "\n`setup` means that the tool is installed but has no account or key yet. "
    "A Doppler that was never logged in resolves every reference to empty, "
    "and the failure looks like a broken key.\n\n"
    "> **A key does not belong in a config file.** Config holds an `@NAME` reference. "
    "The editor resolves the value from your secret provider when it uses the key. "
    "Nothing writes the value into a buffer or a transcript.\n"))

(define (setup--choose-secrets)
  (let ((names (map car (setup-secret-scan))))
    (minibuffer-read "Set up which provider? "
      (append names (list "Decide later"))
      (lambda (choice)
        (if (member choice names)
            (setup--configure-secret-backend! choice)
            (message "Setup: secrets can wait; M-x setup-secrets resumes"))))))

(define-command "setup-secrets" "Probe the secret providers and set one up"
  (lambda ()
    (setup--show-document! "Secrets" (setup--secrets-document))
    (setup--choose-secrets)))

(define (setup-apply-default-connector!)
  "Put the saved choice back. Custom values load after this package, and
   *default-connector* is a plain global that a reload resets, so the choice
   has to be applied once the user's custom.scm is in. A declared connector
   is not necessarily runnable on this machine, so never restore or retain an
   unavailable default."
  (let ((available (setup-inference-available)))
    (cond
      ((and (setup-chosen-connector) (member (setup-chosen-connector) available))
       (set! *default-connector* (setup-chosen-connector)))
      ((member *default-connector* available) *default-connector*)
      ((pair? available) (set! *default-connector* (car available)))
      (else #f))))

(add-hook! 'frame-attach-hook 'setup-apply-default-connector!)
(add-hook! 'frame-attach-hook 'setup-show-welcome-once! #t)

(define (setup--follow-link arg)
  (cond ((equal? arg "wizard") (run-command "setup"))
        ((equal? arg "open") (run-command "find-file"))
        ((equal? arg "chat") (run-command "llm-companion-open"))
        ((equal? arg "report") (run-command "setup-report"))
        ((equal? arg "welcome") (run-command "setup-welcome"))
        ((equal? arg "ai") (run-command "setup-ai-guide"))
        ((equal? arg "inference") (run-command "setup-inference"))
        ((equal? arg "secrets") (run-command "setup-secrets"))
        ((equal? arg "keys") (run-command "setup-teach-keys"))
        ((equal? arg "code") (run-command "setup-teach-code"))
        (else (message (string-append "Unknown setup link: " arg)))))

(add-hook! (list 'preview-link "setup") setup--follow-link)

;; The welcome page's tutorial door: compos:training/tutorial starts the
;; tutorial, which opens beside the window (it had no handler, so the
;; door said "No handler" when it was clicked)
(add-hook! (list 'preview-link "training")
  (lambda (arg)
    (and (equal? arg "tutorial")
         (begin (run-command "tutorial") #t))))

(category! 'setup)
(public! 'setup-secret-backends
  "(setup-secret-backends) — installed secret tools, without secret values")
(public! 'setup-secret-greeting
  "(setup-secret-greeting) — the first guided setup question for installed secret tools")
(public! 'setup-connectors
  "(setup-connectors) — readiness of the bootstrap connectors")
(public! 'setup-provider-bootstrap!
  "(setup-provider-bootstrap!) — select Gemini Nano as the default connector")
(public! 'setup-requirements
  "(setup-requirements) — every declared need of every connector and MCP server, as plists: kind, owner, met, and program/install or secret/secrets")
(public! 'setup-use-connector! "(setup-use-connector! NAME [MODEL]) -- make connector NAME the default for new chats; setup-connector-chosen-hook runs after")
(public! 'setup-satisfy!
  "(setup-satisfy! CONNECTOR K) — ask for the connector's first unmet need, then K; with none left the connector becomes the default")
(public! 'bot-show-document-other-window!
  "(bot-show-document-other-window! BUFFER TITLE MARKDOWN SILENT?) — show bot documentation only in another window")
(public! 'setup-report "(setup-report) — secret-free first-run setup report")
(effects! '(write execute))
(public! 'setup-refresh-path! "(setup-refresh-path! [K]) — read PATH from the login shell again, then run exec-path-changed-hook and call K with the directories added, or #f")
;; a usual install dir that is not on PATH yet goes on it
(public! 'executable-find "(executable-find PROGRAM) — the full path of PROGRAM on PATH, in npm's bin or a usual install dir (macOS and Linux), else #f")
;; it runs `command -v` and `npm prefix -g` to look at PATH
(effects! '(read execute))
(public! 'setup-agent-missing-steps "(setup-agent-missing-steps NAME) — the (PROGRAM COMMAND) install steps of connector NAME whose program is not on PATH")

;; it runs `command -v` and `npm prefix -g`, and saves an npm-installed
;; program's full path as the connector's command override
(effects! '(read write execute))
(public! 'setup-inference-scan "(setup-inference-scan) — every declared connector as (NAME KIND READY? DETAIL NEXT): what this machine can actually run")

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'setup)
(effects! '(read))
(public! 'setup-secret-scan "(setup-secret-scan) — the secrets setup finds and where")
