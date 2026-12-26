;;; setup-wizard.scm --- first-run setup as a wizard: M-x setup.
;;;
;;; The wizard is a block view with five steps. A machine with no ready
;;; connector opens on the start step: open a folder and edit, with no
;;; model and no key. A machine that runs one opens on the model step:
;;; one card per connector, with a button that uses it, installs it, or
;;; asks for a key. The later steps choose the embedding service, the
;;; decision model, and the browser extension.
;;;
;;; The step lives in a buffer local, so a restored wizard comes back on
;;; the step the user left. The mode setup draws the blocks from it.

(require 'setup)
(require 'components)
(require 'llm-connectors)

;;; --- wizard components ---------------------------------------------------------

(domain! 'ui)
(effects! '(pure))

(defcomponent 'wizard/steps
  "The wizard steps as a ui/tabs row; the current step is marked. A tab's click is wizard:step: and the step's id."
  '((steps list required) (current string required))
  '(steps (("model" "Choose a model") ("learn" "Start learning")) current "model")
  (lambda (p)
    (let* ((current (component--get p 'current ""))
           (tabs (map (lambda (s)
                        (list (string-append "wizard:step:" (car s))
                              (cadr s)
                              (equal? (car s) current)))
                      (component--get p 'steps '()))))
      (component 'ui/tabs
        (list 'class "wizard-steps"
              'leader "SPC"
              'prev "setup-wizard-tab-prev"
              'next "setup-wizard-tab-next"
              'tabs tabs)))))

(defcomponent 'wizard/choice
  "One row of a wizard table: a title, one line of detail, a status badge and the action buttons, with a status line under them that wraps. Rows in a wizard-grid line up as columns."
  '((title string required) (detail string optional) (badge string optional)
    (tone string optional) (status string optional) (selected? boolean optional) (actions list optional))
  '(title "claude-code" detail "Claude Code on this machine" badge "ready" tone "good"
    status "replied: hello" actions (("use" "Use this")))
  (lambda (p)
    (list 'tag "div"
          'class (string-append "wizard-choice"
                                (if (component--get p 'selected? #f) " wizard-selected" ""))
          'children
          (append
            (list (list 'tag "div" 'class "wizard-choice-title" 'text (component--get p 'title ""))
                  (list 'tag "div" 'class "wizard-choice-detail" 'text (component--get p 'detail ""))
                  (if (component--has? p 'badge)
                      (component 'ui/badge
                        (list 'text (component--get p 'badge "")
                              'class (string-append "wizard-tone-" (component--get p 'tone "plain"))))
                      (list 'tag "div" 'text ""))
                  (component 'ui/actions
                    (list 'actions (component--get p 'actions '()) 'class "wizard-buttons")))
            (if (component--has? p 'status)
                (list (list 'tag "div"
                            'class (string-append "wizard-choice-status wizard-tone-" (component--get p 'tone "plain"))
                            'text (component--get p 'status "")))
                '())))))

(defcomponent 'wizard/nav
  "The foot of a wizard step: a back button and a next button, each optional."
  '((back list optional) (next list optional))
  '(back ("back" "← Back") next ("next" "Next →"))
  (lambda (p)
    (list 'tag "div" 'class "wizard-nav"
          'children
          (append
            (if (component--has? p 'back)
                (list (component 'ui/actions
                        (list 'actions (list (component--get p 'back '()))
                              'class "wizard-back")))
                (list (list 'tag "div" 'class "wizard-spacer" 'text "")))
            (if (component--has? p 'next)
                (list (component 'ui/actions
                        (list 'actions (list (component--get p 'next '()))
                              'class "wizard-next")))
                '())))))

;;; --- the steps -----------------------------------------------------------------

(domain! 'system)
(effects! '(read))

(define *setup-wizard-buffer* "*Setup*")

(define *setup-wizard-steps*
  '(("start" "Start") ("model" "Model") ("search" "Embeddings")
    ("decide" "Decision") ("browser" "Browser")))

;; The step a first run opens on: the model, when this machine already
;; runs a connector; otherwise the start step, which teaches the work a
;; user can do before any model is chosen.
(define (setup-wizard--first-step)
  (if (pair? (setup-inference-available)) "model" "start"))

(define (setup-wizard-step buf)
  (or (buffer-local-value 'setup-wizard-step buf) "start"))
(public! 'setup-wizard-step "(setup-wizard-step BUF) -- the setup step BUF shows: start, model, search, decide or browser" 'system)

;; The model cards: one card for each connector, with one button that
;; uses it, installs it, or asks for its key. ROW is (NAME KIND READY?
;; DETAIL NEXT), NEXT the first unmet requirement (setup.scm). The hosted
;; card always offers its key: a set key can be replaced.
(define (setup-wizard--card-actions row)
  ;; one button at a time: a ready model is tested first, and Use this comes
  ;; once it replied; a running test shows none; the chosen card needs a
  ;; button only when its test did not pass
  (let* ((name (list-ref row 0))
         (kind (list-ref row 1))
         (ready? (list-ref row 2))
         (next (and (> (length row) 4) (list-ref row 4)))
         (default? (equal? name (setup-chosen-connector)))
         (r (and ready? (llm-connectors-test-result name)))
         (status (and r (plist-get r 'status)))
         (key (string-append "wizard:key:" name))
         (test (list (string-append "wizard:test:" name) (if r "Test again" "Test")))
         (step (cond ((eq? status 'testing) '())
                     ((and (eq? status 'ok) default?) '())
                     ((eq? status 'ok) (list (list (string-append "wizard:use:" name) "Use this")))
                     (else (list test)))))
    (cond
      ((equal? kind "hosted")
       (append (if ready? step '()) (list (list key (if ready? "Change the key" "Add a key")))))
      (ready? step)
      ((not next) '())
      ((memq (plist-get next 'kind) '(secret one-secret)) (list (list key "Add a key")))
      ((pair? (plist-get next 'install))
       (list (list (string-append "wizard:install:" name) "Install")))
      (else '()))))

(define (setup-wizard--card row)
  (let* ((name (list-ref row 0))
         (ready? (list-ref row 2))
         (default? (equal? name (setup-chosen-connector)))
         ;; the reply test shows on the card: the check is on this page
         (tested (and ready? (llm-connectors-test-result name)))
         (failed? (and tested (eq? (plist-get tested 'status) 'failed)))
         (said (and tested (llm-connectors--test-text name)))
         (said (and said (if (> (string-length said) 90)
                             (string-append (substring said 0 90) "…")
                             said))))
    (component 'wizard/choice
      (list 'title (or (plist-get (connector-config name) 'title) name)
            'detail (connector-description name)
            ;; a tested card says what the test said, not that it is ready
            'status (or said (list-ref row 3))
            'badge (cond (default? "default") (failed? "no reply") (ready? "ready") (else "needs setup"))
            'tone (cond (default? "accent") (failed? "bad") (ready? "good") (else "plain"))
            'selected? default?
            'actions (setup-wizard--card-actions row)))))

(define (setup-model-cards)
  "The model cards of the setup wizard's first step, as blocks: one card for
   each connector this machine knows, with the button that uses, installs or
   adds a key for it. The tutorial's Set up slide shows the same cards."
  (list (list 'tag "div" 'class "wizard-grid"
              'children (map setup-wizard--card (setup-inference-scan)))))

(define (setup-wizard--model-blocks)
  (append
    (list (list 'tag "div" 'class "wizard-lede"
                'text "The model new chats use. You can change it in any chat.")
          (component 'ui/actions
            (list 'actions '(("wizard:rescan" "Scan again" "g") ("wizard:connectors" "All connectors" "c"))
                  'class "wizard-tools")))
    (setup-model-cards)
    (list (component 'wizard/nav
            (list 'next (list "wizard:next" "Next →" "n"))))))

;; The Ollama embedding backend: on this machine or on any machine the
;; network reaches (apropos-ollama-host). A remote one needs no ollama
;; command here and is only asked over HTTP. Its state is
;; absent, stopped, no-model or ready. A card draw asks the server off the
;; lane and redraws only when the answer changes.
(define *setup-wizard--ollama-state* 'unknown)

(define (setup-wizard--ollama-binary)
  (executable-find "ollama"))

(define (setup-wizard--ollama-model)
  (list-ref (assq 'ollama *apropos-embedding-backend-specs*) 4))

(define (setup-wizard--ollama-check!)
  (let ((local? (apropos-ollama-local?)))
    (if (and local? (not (setup-wizard--ollama-binary)))
        (setup-wizard--ollama-note! 'absent)
        (http-get (string-append (apropos-ollama-url) "/api/tags") '(timeout 2000)
          (lambda (r)
            (setup-wizard--ollama-note!
              (cond ((not (plist-get r 'ok)) (if local? 'stopped 'unreachable))
                    ((string-contains? (or (plist-get r 'body) "") (setup-wizard--ollama-model)) 'ready)
                    (else 'no-model))))))))

(define (setup-wizard-ollama-host!)
  "Ask which machine serves Ollama, save it as apropos-ollama-host and check it."
  (minibuffer-read "Ollama on (host, host:port or URL; empty for this machine): "
                   (append (list "localhost")
                           (if (boundp 'models-hosts)
                               (filter (lambda (h) (not (string-prefix? "ssh:" h))) models-hosts)
                               '()))
    (lambda (v)
      (customize-save! 'apropos-ollama-host (string-trim v))
      (set! *setup-wizard--ollama-state* 'unknown)
      (setup-wizard--ollama-check!)
      (setup-wizard-redraw-open!)
      (message (string-append "Setup: Ollama embeds on " (apropos-ollama-url))))))

(define (setup-wizard-pull-ollama-remote!)
  "Pull the embedding model on the remote Ollama server, in a terminal in the other column."
  (let ((buf "*install:ollama*"))
    (buffer-create buf)
    (buffer-set-local! buf 'mode-name "term-mode")
    (buffer-set-local! buf 'terminal-command
      (string-append "curl -fsS " (sh-quote (string-append (apropos-ollama-url) "/api/pull"))
                     " -d " (sh-quote (string-append "{\"model\": \"" (setup-wizard--ollama-model) "\"}"))
                     " && " setup--done-signal
                     " && printf '\\nThe model is ready on " (apropos-ollama-host-name) ".\\n'"
                     "; exec \"${SHELL:-/bin/sh}\" -l"))
    (with-current-buffer buf (lambda () (terminal-mode-init! buf)))
    (buffer-set-local! buf 'terminal-command #f)
    (display-buffer-other-window! buf)
    buf))

(define (setup-wizard--ollama-note! state)
  (unless (eq? state *setup-wizard--ollama-state*)
    (set! *setup-wizard--ollama-state* state)
    (setup-wizard-redraw-open!)))

(define (setup-wizard-install-ollama!)
  "Install or upgrade Ollama (brew on macOS, the official script on
   Linux), start it and pull the embedding
   model, in a terminal in the other column."
  (let ((buf "*install:ollama*"))
    (buffer-create buf)
    (buffer-set-local! buf 'mode-name "term-mode")
    (buffer-set-local! buf 'terminal-command
      (if (equal? (system-type) "darwin")
          (string-append "(brew upgrade ollama 2>/dev/null || brew install ollama)"
                         " && (brew services restart ollama || (nohup ollama serve >/dev/null 2>&1 &))"
                         " && until curl -s localhost:11434/api/version >/dev/null; do sleep 1; done"
                         " && ollama pull " (setup-wizard--ollama-model)
                         " && " setup--done-signal
                         " && printf '\\nOllama is ready.\\n'"
                         "; exec \"${SHELL:-/bin/sh}\" -l")
          ;; Linux: the official script installs it and its systemd service
          (string-append "curl -fsSL https://ollama.com/install.sh | sh"
                         " && (curl -s localhost:11434/api/version >/dev/null || (nohup ollama serve >/dev/null 2>&1 &))"
                         " && until curl -s localhost:11434/api/version >/dev/null; do sleep 1; done"
                         " && ollama pull " (setup-wizard--ollama-model)
                         " && " setup--done-signal
                         " && printf '\\nOllama is ready.\\n'"
                         "; exec \"${SHELL:-/bin/sh}\" -l")))
    (with-current-buffer buf (lambda () (terminal-mode-init! buf)))
    (buffer-set-local! buf 'terminal-command #f)
    (display-buffer-other-window! buf)
    buf))

;; The search step: one card for each backend, in a fixed order.
;; The backend in use is the first one that has a key.
(define (setup-wizard--embed-card b)
  (let* ((spec (assq b *apropos-embedding-backend-specs*))
         (name (symbol->string b))
         (local? (not (list-ref spec 2)))
         (key (apropos-embedding-spec-key spec))
         (ollama (and local? (begin (setup-wizard--ollama-check!) *setup-wizard--ollama-state*)))
         (ready? (if local? (eq? ollama 'ready) (and key (not (equal? key "")))))
         (active (apropos-embedding-backend))
         (chosen? (and active (eq? (car active) b))))
    (component 'wizard/choice
      (list 'title (list-ref spec 1)
            'detail (list-ref spec 4)
            'status (cond ((not local?) (if ready? "key found" "no key"))
                          ((eq? ollama 'absent) "not installed here")
                          ((eq? ollama 'stopped) "installed, not running")
                          ((eq? ollama 'unreachable) (string-append "no answer from " (apropos-ollama-host-name)))
                          ((eq? ollama 'no-model) (string-append "running on " (apropos-ollama-host-name) ", model not pulled"))
                          ((eq? ollama 'ready) (if (apropos-ollama-local?) "on this machine" (string-append "on " (apropos-ollama-host-name))))
                          (else "checking…"))
            'badge (cond (chosen? "in use") (ready? "ready") (local? "needs setup") (else "needs a key"))
            'tone (cond (chosen? "accent") (ready? "good") (else "plain"))
            'selected? chosen?
            'actions (append
                       (if (and ready? (not chosen?))
                           (list (list (string-append "wizard:embed-use:" name) "Use this"))
                           '())
                       (if local?
                           (append
                             (cond ((not (apropos-ollama-local?))
                                    (if (eq? ollama 'no-model) '(("wizard:ollama-pull" "Pull the model")) '()))
                                   ((eq? ollama 'absent) '(("wizard:ollama-install" "Install")))
                                   ((eq? ollama 'stopped) '(("wizard:ollama-install" "Start")))
                                   ((eq? ollama 'no-model) '(("wizard:ollama-install" "Pull the model")))
                                   (else '()))
                             (list (list "wizard:ollama-host"
                                         (if (apropos-ollama-local?) "Use another machine" "Change the machine"))))
                           (list (list (string-append "wizard:embed-key:" name)
                                       (if ready? "Change the key" "Add a key")))))))))

(define (setup-wizard--search-blocks)
  (list         (list 'tag "div" 'class "wizard-lede"
              'text (string-append
                      "Lets apropos find commands by meaning. The first index costs less than one cent."))
        (list 'tag "div" 'class "wizard-grid"
              'children (map setup-wizard--embed-card (map car *apropos-embedding-backend-specs*)))
        (component 'wizard/nav
          (list 'back (list "wizard:back" "← Back" "p")
                'next (list "wizard:next" "Next →" "n")))))

;; the decision model: decide asks the first backend that is ready
(define (setup-wizard--decide-ready? b)
  (cond ((eq? b 'jev) (decide-jev-ready?))
        ((eq? b 'laya) (and (featurep 'laya) (laya-available?)))
        (else #f)))

(define (setup-wizard--decide-card b)
  ;; like a connector card: Test asks this backend alone, and the card shows
  ;; what it answered
  (let* ((ready? (setup-wizard--decide-ready? b))
         (live? (and ready? (eq? (decide--first-live) b)))
         (tested (setup-wizard--decide-result b))
         (failed? (and tested (eq? (cadr tested) 'failed)))
         (test (append
                 (if ready? (list (list (string-append "wizard:decide-test:" (symbol->string b)) "Test")) '())
                 ;; Use this puts it first: decide asks it before the others
                 (if (and ready? (not live?))
                     (list (list (string-append "wizard:decide-use:" (symbol->string b)) "Use this")) '())))
         (spec (cond ((eq? b 'jev)
                      (list "JEV" "Classifies text fast and at a low cost, through the TypeSafe API"
                            (cond (ready? "key found")
                                  ((not (boundp 'jev-api-key)) "the JEV package is not installed")
                                  (else "no key"))
                            (list (list "wizard:decide-key:typesafe-api-key"
                                        (if ready? "Change the key" "Add a key")))))
                     (else
                      (list "laya" "Answers on this machine, in a local daemon"
                            (cond ((not (featurep 'laya)) "the laya package is not installed")
                                  ((laya-running?) "running")
                                  (ready? "installed, starts on the first question")
                                  ((not (laya--python)) "needs Python 3.10 or newer")
                                  (else "not installed: pip install laya"))
                            (if (and (featurep 'laya) (not ready?) (laya--python))
                                '(("wizard:laya-install" "Install")) '()))))))
    (component 'wizard/choice
      (list 'title (list-ref spec 0)
            'detail (list-ref spec 1)
            'status (if tested (caddr tested) (list-ref spec 2))
            'badge (cond (failed? "no reply") (live? "in use") (ready? "ready") (else "needs setup"))
            'tone (cond (failed? "bad") (live? "accent") (ready? "good") (else "plain"))
            'selected? live?
            'actions (append test (list-ref spec 3))))))

(define (setup-wizard--decide-blocks buf)
  (list         (list 'tag "div" 'class "wizard-lede"
              'text (string-append
                      "Answers small questions, such as: is a mail urgent, which command fits."))
        (component 'ui/actions
          (list 'actions '(("wizard:rescan" "Scan again" "g"))
                'class "wizard-tools"))
        (list 'tag "div" 'class "wizard-grid"
              ;; a fixed order: Use this changes which one is in use, never
              ;; where a card stands
              'children (map setup-wizard--decide-card '(jev laya)))
        (component 'wizard/nav
          (list 'back (list "wizard:back" "← Back" "p")
                'next (list "wizard:next" "Next →" "n")))))

(define (setup-wizard-install-laya!)
  "Install laya with pip in a terminal in the other column; Scan again then
   finds it."
  (let ((buf "*install:laya*"))
    (buffer-create buf)
    (buffer-set-local! buf 'mode-name "term-mode")
    (buffer-set-local! buf 'terminal-command
      (string-append (laya-install-command)
                     " && " setup--done-signal
                     " && printf '\\nlaya installed.\\n'"
                     "; exec \"${SHELL:-/bin/sh}\" -l"))
    (with-current-buffer buf (lambda () (terminal-mode-init! buf)))
    ;; a restore must not run the install again
    (buffer-set-local! buf 'terminal-command #f)
    (display-buffer-other-window! buf)
    buf))

(define *setup-wizard-decide-results* '())

(define (setup-wizard--decide-result b)
  "The last test of backend B as (B STATUS TEXT), STATUS pending, ok or failed; or #f."
  (assq b *setup-wizard-decide-results*))

(define (setup-wizard--decide-note! b status text)
  (set! *setup-wizard-decide-results*
        (cons (list b status text)
              (filter (lambda (r) (not (eq? (car r) b))) *setup-wizard-decide-results*)))
  (setup-wizard-redraw-open!))

(define (setup-wizard-decide-test! buf &optional backend)
  "Ask BACKEND, or the one decide uses, a test question; its card shows the answer."
  (let ((b (or backend (decide--first-live))))
    (setup-wizard--decide-note! b 'pending "asking a test question…")
    (decide-async "The payment server is down and customers cannot pay."
      (list 'urgent (decide-noul "Is this message urgent?"))
      (lambda (r)
        (let ((usage (plist-get r 'usage)))
          (if (pair? (plist-get r 'answers))
              (setup-wizard--decide-note! b 'ok
                (string-append "answered in " (number->string (cadddr usage)) " ms"))
              (setup-wizard--decide-note! b 'failed "no answer; check the key, then test again"))))
      'backend b 'timeout 10)))

;; the browser extension: Compos in the user's own Chrome
(define (setup-wizard--browser-blocks)
  (let ((on? (browser-connected?)))
    (list (list 'tag "div" 'class "wizard-lede"
                'text "Connects Compos to your Chrome tabs, with your logins.")
          (list 'tag "div" 'class "wizard-grid"
                'children (list (component 'wizard/choice
                                  (list 'title "Chrome extension"
                                        'detail "Compos in your own Chrome"
                                        'status (if on? "connected to this editor" "install it with the steps below")
                                        'badge (if on? "connected" "not connected")
                                        'tone (if on? "good" "plain")
                                        'selected? on?
                                        'actions (if on? '() '(("wizard:rescan" "Check again")))))))
          ;; the install steps wrap: a choice row holds one line
          (if on? (list 'tag "div" 'text "")
              (list 'tag "ol" 'class "wizard-howto"
                    'children (map (lambda (s) (list 'tag "li" 'text s))
                                   (list "Open chrome://extensions in Chrome."
                                         "Turn on Developer mode, at the top right."
                                         (string-append "Click Load unpacked, and choose "
                                                        (abbreviate-file-name (string-append (compos-home) "/chrome-extension"))
                                                        ". Cmd-Shift-G takes a path; Cmd-Shift-. shows hidden folders.")))))
          (component 'wizard/nav
            (list 'back (list "wizard:back" "← Back" "p")
                  'next (list "wizard:learn" "Start the tutorial →" "l"))))))

;; The step DELTA places from BUF's step, held to the first and the last.
(define (setup-wizard--step-after buf delta)
  (let* ((names (map car *setup-wizard-steps*))
         (here (let loop ((ns names) (i 0))
                 (cond ((null? ns) 0)
                       ((equal? (car ns) (setup-wizard-step buf)) i)
                       (else (loop (cdr ns) (+ i 1))))))
         (there (max 0 (min (- (length names) 1) (+ here delta)))))
    (list-ref names there)))

(define (setup-wizard--start-blocks)
  ;; the step a machine with no ready connector opens on: the work comes
  ;; before the model, and no key is needed to do it
  (append
    (list (list 'tag "div" 'class "wizard-lede"
                'text "You can work before any model is chosen. Open a folder, edit, save. The next step connects a model."))
    (list (component 'wizard/choice
            (list 'title "Open a folder and edit"
                  'detail "C-x C-f opens a file or a folder. The files list beside this page. C-x C-s saves. C-g stops anything."
                  'badge "no key needed" 'tone "plain"
                  'actions (list (list "wizard:start-open" "Open a folder"))))
          (component 'wizard/choice
            (list 'title "Choose a model when you want one"
                  'detail "A chat beside the work asks the model. The next step chooses it, and a hosted key is one paste."
                  'badge "next step" 'tone "plain"
                  'actions '())))
    (list (component 'wizard/nav
            (list 'next (list "wizard:next" "Choose a model ->" "n"))))))

(define (setup-wizard-blocks buf)
  (let ((step (setup-wizard-step buf)))
    (list (list 'tag "div" 'class "wizard"
                'children
                (cond ((equal? step "browser") (setup-wizard--browser-blocks))
                      ((equal? step "decide") (setup-wizard--decide-blocks buf))
                      ((equal? step "search") (setup-wizard--search-blocks))
                      ((equal? step "start") (setup-wizard--start-blocks))
                      (else (setup-wizard--model-blocks)))))))

(define (setup-wizard--put node key val)
  ;; NODE with KEY set to VAL
  (let loop ((p node) (out '()))
    (cond ((or (null? p) (null? (cdr p))) (append (reverse out) (list key val)))
          ((eq? (car p) key) (append (reverse out) (list key val) (cddr p)))
          (else (loop (cddr p) (cons (cadr p) (cons (car p) out)))))))

(define (setup-wizard--node? n) (and (pair? n) (symbol? (car n))))

(define (setup-wizard--choice? n)
  (let ((c (and (setup-wizard--node? n) (plist-get n 'class))))
    (and (string? c) (or (equal? c "wizard-choice") (string-prefix? "wizard-choice " c)))))

(define (setup-wizard--walk f n)
  ;; N with F applied to it and to every node under it, children first and
  ;; left to right, so a counter in F numbers them in reading order
  (if (not (setup-wizard--node? n))
      n
      (let* ((kids (plist-get n 'children))
             (n (if (pair? kids)
                    (setup-wizard--put n 'children
                      (let loop ((ks kids) (out '()))
                        (if (null? ks) (reverse out)
                            (loop (cdr ks) (cons (setup-wizard--walk f (car ks)) out)))))
                    n)))
        (f n))))

(define (setup-wizard--clicks n)
  ;; the action ids of a row, in order
  (let ((out '()))
    (setup-wizard--walk (lambda (x)
                          (when (equal? (plist-get x 'tag) "c-action")
                            (set! out (cons (plist-get x 'click) out)))
                          x)
                        n)
    (reverse out)))

(define (setup-wizard--keyed row)
  ;; the cursor row: its actions show their keys, RET for the first and
  ;; 2 to 9 for the rest
  (let ((i 0))
    (setup-wizard--walk
      (lambda (x)
        (if (equal? (plist-get x 'tag) "c-action")
            (begin
              (set! i (+ i 1))
              (if (> i 9) x
                  (setup-wizard--put x 'segs
                    (cons (list "c-action-key" (if (= i 1) "⏎" (number->string i)))
                          (plist-get x 'segs)))))
            x))
      (setup-wizard--put row 'class (string-append (plist-get row 'class) " wizard-cursor")))))

(define (setup-wizard--with-cursor buf blocks)
  ;; the rows of the step's tables, the cursor's row marked; the rows'
  ;; action ids go in the buffer for the keys
  (let* ((rows '())
         (marked (map (lambda (blk)
                        (setup-wizard--walk
                          (lambda (x)
                            (if (setup-wizard--choice? x)
                                (begin (set! rows (cons x rows)) x)
                                x))
                          blk))
                      blocks))
         (rows (reverse rows))
         (n (length rows))
         (cur (max 0 (min (- n 1) (or (buffer-local-value 'setup-wizard-row buf) 0))))
         (k -1))
    (buffer-set-local! buf 'setup-wizard-row cur)
    (buffer-set-local! buf 'setup-wizard-rows (map setup-wizard--clicks rows))
    (map (lambda (blk)
           (setup-wizard--walk
             (lambda (x)
               (if (setup-wizard--choice? x)
                   (begin (set! k (+ k 1)) (if (= k cur) (setup-wizard--keyed x) x))
                   x))
             blk))
         marked)))

(define (setup-wizard--header-tabs buf)
  (let ((step (setup-wizard-step buf)))
    (map (lambda (s)
           (list (string-append "wizard:step:" (car s))
                 (cadr s)
                 (equal? (car s) step)))
         *setup-wizard-steps*)))

(define (setup-wizard-redraw! buf)
  (header-tabs! buf (setup-wizard--header-tabs buf)
                "setup-wizard-tab-next" "setup-wizard-tab-prev"
                'class "wizard-header-tabs")
  (desktop-skip! buf 'render-blocks)
  (buffer-set-local! buf 'render-mode "blocks")
  (buffer-set-local! buf 'render-blocks (setup-wizard--with-cursor buf (setup-wizard-blocks buf))))

(mode-icon! "setup-wizard-mode" "")

(define-mode "setup-wizard-mode"
  (lambda ()
    (let ((buf (current-buffer)))
      (buffer-set-read-only! buf #t)
      (setup-wizard-redraw! buf))))

(mode-doc! "setup-wizard-mode"
  "First-run setup in five steps. Step one is the start page a machine with no ready connector opens on: open a folder and edit, with no model and no key; a machine that already runs a connector starts on step two instead. Step two chooses the model that new chats use: click a card's button to use, install, or add a key. Step three chooses the embedding service, OpenRouter or OpenAI, that lets apropos search by meaning. Step four sets up the decision model that decide asks: start laya or add a key, and t tests it. Step five connects the Chrome extension, and its button starts the tutorial. The steps are tabs: click one, or press left and right, to look over the steps; a tab chooses nothing. Up and down (or C-n, C-p, j, k) move the cursor over the rows of a step's table; RET runs the row's first action and 2 to 9 its others, as the row shows. n and p go to the next and the previous step, l starts the tutorial. Next asks for a model when none is chosen.")

;;; --- actions -------------------------------------------------------------------

(domain! 'system)
(effects! '(write display))

;; Put backend B first, so apropos embeds with it, and index the catalog now.
(define (setup-wizard-embed-use! buf b)
  (customize-save! 'apropos-embedding-backends
                   (cons b (filter (lambda (x) (not (eq? x b))) apropos-embedding-backends)))
  (apropos-sync-embeddings!)
  (message (string-append "Setup: embeddings use "
                          (list-ref (assq b *apropos-embedding-backend-specs*) 1)))
  (when (buffer-exists? buf) (setup-wizard-redraw! buf)))

;; A key added here chooses its backend.
(define (setup-wizard-embed-key! buf b)
  (setup-ask-secret!
    (secret-for-provider (list-ref (assq b *apropos-embedding-backend-specs*) 2)) #f
    (lambda ()
      (when (apropos-embedding-backend) (setup-wizard-embed-use! buf b)))))

(define (setup-wizard-view! buf step)
  ;; a tab shows its step and asks nothing: the user looks over the steps
  (when (assoc step *setup-wizard-steps*)
    (buffer-set-local! buf 'setup-wizard-step step)
    (buffer-set-local! buf 'setup-wizard-row 0)
    (setup-wizard-redraw! buf)))

(define (setup-wizard-go! buf step)
  ;; Next without a choice asks which model new chats use: nothing is
  ;; chosen for the user, and Choose later goes on with no choice saved
  (let ((go (lambda ()
              (buffer-set-local! buf 'setup-wizard-step step)
              (buffer-set-local! buf 'setup-wizard-row 0)
              (setup-wizard-redraw! buf)))
        (later "Choose later"))
    (if (and (equal? (setup-wizard-step buf) "model")
             (not (equal? step "model"))
             (not (setup-chosen-connector))
             (pair? (setup-inference-available)))
        (minibuffer-read "No model is chosen. New chats use: "
                         (append (setup-inference-available) (list later))
          (lambda (v)
            (let ((v (string-trim v)))
              (when (member v (setup-inference-available)) (setup-wizard-use! buf v))
              (go))))
        (go))))

(define (setup-wizard-use! buf name)
  ;; a chosen model is tested at once; its card shows the reply
  (setup-use-connector! name)
  (llm-connectors-test! name)
  (setup-wizard-redraw! buf))

;; a choice or a test made elsewhere shows on the model step at once
(define (setup-wizard-redraw-open!)
  (when (buffer-exists? *setup-wizard-buffer*) (setup-wizard-redraw! *setup-wizard-buffer*)))
;; Each card names the events that change it, and the wizard listens to all
;; of them for its whole life, open or not: a card that is not on screen
;; costs nothing, and one that is follows the world without a g.
(define *setup-wizard-card-events*
  '(("model cards" setup-connector-chosen-hook)
    ("model cards" llm-connectors-tested-hook)
    ("browser extension" browser-attached-hook)
    ;; an install terminal says it finished (setup--done-signal)
    ("install buttons" terminal-var-hook)
    ;; and the PATH it changed is read (setup-refresh-path!)
    ("install buttons" exec-path-changed-hook)))

(define (setup-wizard--heard &rest args)
  ;; a terminal sets many variables; only the install's own one counts
  (when (or (null? args) (not (string? (car args)))
            (and (pair? (cdr args)) (equal? (cadr args) "compos-setup")))
    (when (boundp 'laya-rescan!) (laya-rescan!))
    (setup-wizard-redraw-open!)))

(for-each (lambda (e) (add-hook! (cadr e) 'setup-wizard--heard)) *setup-wizard-card-events*)

;; The learning space is the onboarding app: the guide chat and its stage.
(define (setup-open-learning-space!)
  ;; the teaching is the tutorial's slides, not a chat
  (run-command "tutorial"))

;; A secret, all in the editor. The secrets are settings of type secret
;; (keys.scm), so the question comes from the declaration: its doc, its
;; env name, and its key page. Then: where is the key? A secret tool
;; (Doppler, 1Password, the Keychain, the Secret Service), a command, or a
;; paste. A tool asks its own names, and secrets.scm keeps the lookup, so the
;; value stays in the tool. The key lives where a user's keys live:
;; (define gemini-api-key ...) in ~/.compos/secrets.scm, mode 600.
;; ~/.compos/ai-config.scm loads that file at boot, and the wizard defines
;; it now as well, so no restart is due.
;;
;; Each step takes the secret S and CTX, a plist: 'connector the connector
;; that asked, 'done the thunk that runs after the answer or the refusal.

(define (setup--config-file name) (string-append (compos-config-dir) "/" name))

(define (setup--scheme-string text)
  (string-append "\"" (string-replace (string-replace text "\\" "\\\\") "\"" "\\\"") "\""))

;; TEXT with the line that starts with PREFIX replaced by LINE, else LINE
;; appended. One define per variable: a second key replaces the first.
(define (setup--put-line text prefix line)
  (let loop ((lines (string-split text "\n")) (out '()) (done? #f))
    (cond ((null? lines)
           (let ((kept (reverse (if done? out (cons line out)))))
             (string-append (string-trim (string-join kept "\n")) "\n")))
          ((string-prefix? prefix (car lines))
           (loop (cdr lines) (if done? out (cons line out)) #t))
          (else (loop (cdr lines) (cons (car lines) out) done?)))))

;; VALUE-FORM is the Scheme text that yields the key: a string literal for a
;; pasted key, or a lookup call (doppler-secret-get, op-secret-get, ...).
(define (setup--write-secret! var value-form)
  (let* ((path (setup--config-file "secrets.scm"))
         (old (or (read-file path)
                  ";;; secrets.scm --- API keys. ai-config.scm loads this file. Keep it private.\n")))
    (write-file! path (setup--put-line old (string-append "(define " var " ")
                        (string-append "(define " var " " value-form ")")))
    (set-file-mode! path "600")))

;; ai-config.scm loads secrets.scm once and registers each provider once.
(define (setup--ensure-secrets-load!)
  (let* ((path (setup--config-file "ai-config.scm"))
         (old (or (read-file path) ";;; ai-config.scm --- models and keys. Compos loads this file at boot.\n"))
         (load-line "(load \"secrets.scm\")"))
    (unless (string-contains? old load-line)
      (write-file! path (string-append (string-trim old) "\n" load-line "\n")))
    path))

(define (setup--ctx-done ctx)
  (let ((done (plist-get ctx 'done)))
    (when (procedure? done) (done))))

;; the name a secret goes by in a tool: its env name, else its own
(define (setup--secret-hint s)
  (or (secret-prop s 'env) (symbol->string s)))

;; Keep VALUE-FORM for the secret S, define it now, and make the connector
;; that asked the default once nothing else is missing. A provider key also
;; picks the model its declaration names.
(define (setup--use-key! s ctx value-form key)
  (let ((var (symbol->string s))
        (connector (plist-get ctx 'connector))
        (provider (secret-prop s 'provider))
        (model (secret-prop s 'model)))
    (setup--write-secret! var value-form)
    (setup--ensure-secrets-load!)
    (eval-string-safe (string-append "(define " var " " value-form ")"))
    ;; a key registered earlier would win over the setting; replace it too
    (when provider (register-llm-key! provider key))
    (message (string-append "Setup: " var " is in ~/.compos/secrets.scm"))
    (when (and connector (null? (setup--unmet (setup-connector-requirements connector))))
      (setup-use-connector! connector model))
    (setup--ctx-done ctx)))

(define (setup-store-key! s ctx key)
  (let ((key (string-trim key)))
    (if (equal? key "")
        (begin (message "Setup: the key was empty; nothing changed") (setup--ctx-done ctx))
        (setup--use-key! s ctx (setup--scheme-string key) key))))

(define (setup-key-paste! s ctx)
  (let ((page (secret-prop s 'key-page)))
    (when (and page (not setup-bot-silent-mode)) (tab-open page))
    (minibuffer-read (string-append "Paste " (setup--secret-hint s)
                                    (if page " (the key page is open in a tab): " ": "))
                     '()
      (lambda (key) (setup-store-key! s ctx key)))))

;; FORM is the Scheme call that reads the key from a secret tool. It runs
;; once now: a lookup that answers nothing is not written to secrets.scm.
(define (setup-key-from-form! s ctx form)
  (let* ((r (eval-string-safe form))
         (key (and (pair? r) (equal? (car r) 'ok) (cadr r))))
    (if (and (string? key) (not (equal? key "")))
        (setup--use-key! s ctx form key)
        (begin
          (message (string-append "Setup: " form " gave no key; check the names and try again"))
          (setup--ctx-done ctx)))))

(define (setup--ask prompt choices k)
  (minibuffer-read prompt choices (lambda (v) (k (string-trim v)))))

;; The Doppler step reads projects, configs and names through the doppler
;; package, which a fresh install has not loaded. The step installs it
;; first and carries on when the packages event says it loaded.
(define *setup--doppler-then* #f)

(define (setup--doppler-loaded e)
  (when (and (equal? (plist-get e 'data) "doppler")
             (memq (plist-get e 'kind) '(loaded failed)))
    (event-unsubscribe! "setup-wizard-doppler")
    (let ((k *setup--doppler-then*))
      (set! *setup--doppler-then* #f)
      (if (and k (eq? (plist-get e 'kind) 'loaded) (boundp 'doppler--project-candidates))
          (k)
          (message "The doppler package did not load: run M-x package-install doppler, then add the key again")))))

(define (setup--with-doppler k)
  (if (boundp 'doppler--project-candidates)
      (k)
      (begin
        (set! *setup--doppler-then* k)
        (event-subscribe! "setup-wizard-doppler" "packages" 'setup--doppler-loaded)
        (message "Installing the doppler package for this step ...")
        (package-install! "doppler"))))

(define (setup-key-doppler! s ctx)
  (setup--with-doppler
    (lambda ()
      (let ((wanted (setup--secret-hint s)))
        (setup--ask "Doppler project: " (doppler--project-candidates)
          (lambda (project)
            (setup--ask "Doppler config: " (doppler--config-candidates project)
              (lambda (config)
                (let* ((names (dp--secret-name-list project config))
                       (ordered (if (member wanted names)
                                    (cons wanted (remove (lambda (n) (equal? n wanted)) names))
                                    names)))
                  (setup--ask "Doppler secret: " ordered
                    (lambda (name)
                      (setup-key-from-form! s ctx
                        (string-append "(doppler-secret-get " (setup--scheme-string project) " "
                                       (setup--scheme-string config) " "
                                       (setup--scheme-string name) ")")))))))))))))

(define (setup-key-1password! s ctx)
  (setup--ask "1Password vault: " '("Private")
    (lambda (vault)
      (setup--ask "1Password item: " (list (symbol->string s))
        (lambda (item)
          (setup--ask "1Password field: " '("credential" "password")
            (lambda (field)
              (setup-key-from-form! s ctx
                (string-append "(op-secret-get "
                               (setup--scheme-string (string-append "op://" vault "/" item "/" field))
                               ")")))))))))

(define (setup-key-keychain! s ctx)
  (setup--ask "Keychain service: " (list (symbol->string s))
    (lambda (service)
      (setup--ask "Keychain account (RET for any): " '("")
        (lambda (account)
          (setup-key-from-form! s ctx
            (string-append "(keychain-secret-get " (setup--scheme-string service)
                           (if (equal? account "") "" (string-append " " (setup--scheme-string account)))
                           ")")))))))

(define (setup-key-secret-tool! s ctx)
  (setup--ask "Secret Service service name: " (list (symbol->string s))
    (lambda (service)
      (setup-key-from-form! s ctx
        (string-append "(secret-tool-get " (setup--scheme-string service) ")")))))

(define (setup-key-command! s ctx)
  (setup--ask "Shell command that prints the key: " '()
    (lambda (cmd)
      (setup-key-from-form! s ctx
        (string-append "(secret-command " (setup--scheme-string cmd) ")")))))

;; (LABEL PROGRAM ASK): a backend appears when its program is installed.
;; A command and a paste need no program.
(define *setup-key-backends*
  (list (list "Doppler" "doppler" setup-key-doppler!)
        (list "1Password" "op" setup-key-1password!)
        (list "macOS Keychain" "security" setup-key-keychain!)
        (list "Linux Secret Service" "secret-tool" setup-key-secret-tool!)
        (list "A command that prints the key" #f setup-key-command!)
        (list "Paste the key" #f setup-key-paste!)))

(define (setup-key-backends-here)
  (filter (lambda (b) (or (not (cadr b)) (setup--program-present? (cadr b))))
          *setup-key-backends*))

;; Ask for the secret S on behalf of CONNECTOR, then DONE.
(define (setup-ask-secret! s connector done)
  (let ((backends (setup-key-backends-here))
        (ctx (list 'connector connector 'done done)))
    (minibuffer-read (string-append "Where is " (setup--secret-hint s) "? ") (map car backends)
      (lambda (where)
        (let ((b (assoc where backends)))
          (if b
              ((caddr b) s ctx)
              (begin (message "Setup: no key added") (setup--ctx-done ctx))))))))

;; The key button of a card asks for the connector's own secrets: one is
;; asked at once, more offer a choice.
(define (setup-wizard-add-key! buf connector &optional on-done)
  (let* ((reqs (filter (lambda (r) (memq (plist-get r 'kind) '(secret one-secret)))
                       (setup-connector-requirements connector)))
         (ss (apply append (map (lambda (r) (if (plist-get r 'secret)
                                                (list (plist-get r 'secret))
                                                (plist-get r 'secrets)))
                                reqs)))
         ;; ON-DONE runs when the key is in; the wizard's own page redraws
         (done (or on-done (lambda () (when (buffer-exists? buf) (setup-wizard-redraw! buf))))))
    (cond
      ((null? ss) (message (string-append "Setup: " connector " declares no key")))
      ((null? (cdr ss)) (setup-ask-secret! (car ss) connector done))
      (else
       (minibuffer-read "Which key? " (map setup-secret-label ss)
         (lambda (label)
           (let ((s (find (lambda (s) (equal? (setup-secret-label s) label)) ss)))
             (if s
                 (setup-ask-secret! s connector done)
                 (message "Setup: no key added")))))))))

(define (setup-model-card-click! buf id &optional on-key)
  "Run the model-card button ID clicked in BUF: wizard:use:NAME,
   wizard:install:NAME or wizard:key:NAME. ON-KEY runs when a key is in.
   wizard:test:NAME tests NAME. Answers #t when ID is a card button."
  (cond
    ;; Use this comes after a passed test, so it only chooses
    ((string-prefix? "wizard:use:" id)
     (let ((name (substring-bytes id 11 (string-byte-length id))))
       (setup-use-connector! name)
       (when (equal? buf *setup-wizard-buffer*) (setup-wizard-redraw! buf)))
     #t)
    ((string-prefix? "wizard:test:" id)
     (llm-connectors-test! (substring-bytes id 12 (string-byte-length id)))
     (when (equal? buf *setup-wizard-buffer*) (setup-wizard-redraw! buf))
     #t)
    ;; the model the user installs is the one they chose; the install
    ;; terminal opens in the other column, so the wizard or the tutorial
    ;; slide stays on screen and the user can leave the shell
    ((string-prefix? "wizard:install:" id)
     (let ((name (substring-bytes id 15 (string-byte-length id))))
       (setup-use-connector! name)
       (setup-install-agent! name display-buffer-other-window!))
     #t)
    ((string-prefix? "wizard:key:" id)
     (setup-wizard-add-key! buf (substring-bytes id 11 (string-byte-length id)) on-key) #t)
    (else #f)))

(define (setup-wizard-click buf id)
  (cond
    ((equal? id "wizard:next") (setup-wizard-go! buf (setup-wizard--step-after buf 1)) #t)
    ((equal? id "wizard:back") (setup-wizard-go! buf (setup-wizard--step-after buf -1)) #t)
    ((string-prefix? "wizard:step:" id)
     (setup-wizard-view! buf (substring-bytes id 12 (string-byte-length id))) #t)
    ((string-prefix? "wizard:embed-use:" id)
     (setup-wizard-embed-use! buf (string->symbol (substring-bytes id 17 (string-byte-length id)))) #t)
    ((string-prefix? "wizard:embed-key:" id)
     (setup-wizard-embed-key! buf (string->symbol (substring-bytes id 17 (string-byte-length id)))) #t)
    ((equal? id "wizard:laya-install") (setup-wizard-install-laya!) #t)
    ((equal? id "wizard:ollama-install") (setup-wizard-install-ollama!) #t)
    ((equal? id "wizard:ollama-pull") (setup-wizard-pull-ollama-remote!) #t)
    ((equal? id "wizard:ollama-host") (setup-wizard-ollama-host!) #t)
    ((string-prefix? "wizard:decide-use:" id)
     (let ((d (string->symbol (substring-bytes id 18 (string-byte-length id)))))
       (customize-save! 'decide-backends (cons d (filter (lambda (x) (not (eq? x d))) decide-backends)))
       (message (string-append "Setup: decisions use " (symbol->string d) " first"))
       (setup-wizard-redraw! buf))
     #t)
    ((string-prefix? "wizard:decide-test:" id)
     (setup-wizard-decide-test! buf (string->symbol (substring-bytes id 19 (string-byte-length id)))) #t)
    ;; a key that is in is tested at once, as a chosen connector is
    ((string-prefix? "wizard:decide-key:" id)
     (let* ((s (string->symbol (substring-bytes id 18 (string-byte-length id))))
            (b 'jev))
       (setup-ask-secret! s #f
         (lambda ()
           (if (setup-wizard--decide-ready? b)
               (setup-wizard-decide-test! buf b)
               (setup-wizard-redraw-open!)))))
     #t)
    ((equal? id "wizard:learn") (setup-open-learning-space!) #t)
    ((equal? id "wizard:start-open") (run-command "find-file") #t)
    ((equal? id "wizard:connectors") (run-command "setup-wizard-connectors") #t)
    ((equal? id "wizard:rescan") (when (featurep 'laya) (laya-rescan!)) (setup-wizard--ollama-check!) (setup-wizard-redraw! buf) (message "Setup: scanned again") #t)
    (else (setup-model-card-click! buf id))))

(add-hook! (list 'block-click 'setup-wizard)
  (lambda (buf id)
    (and (equal? (buffer-local-value 'mode-name buf) "setup-wizard-mode")
         (setup-wizard-click buf id))))

;; Setup chooses the columns layout: buffers open side by side, and the
;; guide's chat, its stage, and the next buffer share the frame as columns.
;; The choice is saved, so every frame and group starts in columns.
(define (setup-choose-columns!)
  (unless (equal? window-layout-default 'columns)
    (customize-save! 'window-layout-default 'columns))
  ;; panes-current-layout answers the default when the group has no
  ;; layout yet, which a first run never has: ask the saved layout itself
  (let ((l (panes-layout)))
    (unless (and l (equal? (panes-layout-name l) 'columns))
      (panes-choose-layout! 'columns))))

(define (setup-wizard! &optional step)
  (setup-choose-columns!)
  (let* ((buf *setup-wizard-buffer*)
         (step (or step (setup-wizard--first-step))))
    (unless (buffer-exists? buf)
      (buffer-create buf)
      (buffer-append! buf "Setup\n"))
    (when step (buffer-set-local! buf 'setup-wizard-step step))
    ;; a window on a blank buffer gives its place to the wizard; a window
    ;; on work keeps it, and the wizard opens in the next column
    (if (member (current-buffer) '("*scratch*" "*Messages*"))
        (switch-to-buffer-here! buf)
        (switch-to-buffer! buf))
    (with-current-buffer buf (lambda () (set-mode! "setup-wizard-mode")))
    buf))

;;; --- the home page -------------------------------------------------------------

;; Setup is done when the user chose a connector, and this machine can
;; still run it. A connector that a reinstall removed opens setup again.
(define (setup-complete?)
  (let ((chosen (setup-chosen-connector)))
    (and chosen (member chosen (setup-inference-available)) #t)))

(define (setup--window-shows-chat? w)
  "W is a window id or one window-list entry, whose car is the id.
   WINDOW-LIST answers entries as (id buffer); WINDOW-BUFFER wants the id."
  (let ((b (window-buffer (if (pair? w) (car w) w))))
    (and (string? b) (string-prefix? "*chat:" b))))

(define *setup-rooms-making* #f)

(define (setup--start-layout!)
  "The welcome in the wide pane, a chat in the narrow one: the layouts menu's
   two-pane (2/3 + 1/3). A chat is opened only when none shows."
  (run-command "window-layout-two-pane")
  (unless (any setup--window-shows-chat? (window-list))
    (run-command "other-window")
    (run-command "chat-new")
    (run-command "other-window")))

(define (setup-start-room!)
  "The Start room: the page on the left, a chat in the narrow pane on the right.
   The layout is two-chat, which the layouts menu already ships. On a home without
   its rooms yet, the rooms are made first and the layout is laid after the way back,
   because a group restores the layout it had when it was left."
  (if (setup-rooms-needed?)
      (setup-rooms!)
      (setup--start-layout!)))

(define (setup-rooms-marker-path)
  (string-append (compos-state-dir) "/rooms-made"))

(define (setup-rooms-needed?)
  (not (file-exists? (setup-rooms-marker-path))))

(define (setup-mark-rooms-made!)
  (write-file! (setup-rooms-marker-path) "1\n"))

;; A room is a saved group with a layout, Blender's workspaces on compos
;; groups. The Start room is the group the welcome opened in. Media and
;; Mail wait for their modes and are not made here.
(define setup-rooms
  '(("Write" . halves)
    ("Code" . columns)
    ("Review" . two-pane)
    ("Agents" . two-chat)))

(define (setup-rooms-missing)
  (filter (lambda (room) (not (member (car room) (group-names-all)))) setup-rooms))

(define (setup--name-the-start-group! start)
  "The group the welcome opened in becomes Start; its id is returned.
   START is an id or a name. The welcome joins the group, so the room
   keeps its page through a switch."
  (let* ((id (and start (not (pseudo-group-id? start)) (group-resolve-id start)))
         (name (and id (group-name id))))
    (cond ((not name) #f)
          ((member "Start" (group-names-all)) id)
          (else
            (group-rename! id "Start")
            (when (buffer-exists? "welcome")
              (buffer-add-group! "welcome" (group-resolve-id "Start")))
            (group-resolve-id "Start")))))

(define (setup--make-missing-rooms!)
  "Each room is created with its layout in its record: a frame command would land
   on whichever group the frame is in when it runs, which is not always the new room."
  (for-each
    (lambda (room)
      (unless (member (car room) (group-names-all))
        (group-create-and-enter! (car room) '() (cdr room))))
    (setup-rooms-missing)))

(define (setup--start-group-id)
  "The group the welcome's chat pane belongs to. FRAME-GROUP answers #f
   while this runs: the frame-local current-group is not recalculated in
   the same synchronous run, so the group is read from the chat window.
   A window-list entry is (id buffer); WINDOW-BUFFER wants the id."
  (let loop ((ws (window-list)))
    (cond ((null? ws) #f)
          ((setup--window-shows-chat? (car ws))
           (let ((id (chat-group-id (window-buffer (car (car ws))))))
             (and id (group-resolve-id id))))
          (else (loop (cdr ws))))))

(define (setup-rooms!)
  "Once per home: name the current group Start and make the other rooms, each with its layout.
   The Start layout is laid first, so a chat exists when the group is read from its window.
   Entering an empty room can show this frame's home page again, so the making
   is guarded, and the way back is by the Start group's record."
  (when (and (setup-rooms-needed?) (not *setup-rooms-making*))
    (set! *setup-rooms-making* #t)
    (setup--start-layout!)
    (let* ((start (setup--start-group-id))
           (start-id (and start (setup--name-the-start-group! start))))
      (when start-id (group-layout-save! start-id))
      (setup--make-missing-rooms!)
      (when start-id (switch-to-group! start-id))
      (setup-mark-rooms-made!)
      (set! *setup-rooms-making* #f)
      (setup--start-layout!)
      (when start-id (group-layout-save! start-id)))))

(define (setup-welcome-here!)
  (let ((buf "welcome"))
    (buffer-create buf)
    (buffer-set-read-only! buf #f)
    (setup--document-set! buf (setup-welcome-document))
    (buffer-set-local! buf 'help-title "Welcome to Compos")
    (switch-to-buffer! buf)
    (with-current-buffer buf (lambda () (set-mode! "help-mode")))
    (unless (minor-mode-on? buf "preview-mode")
      (enable-minor-mode! buf "preview-mode"))
    (setup-start-room!)
    buf))

;; The page a frame shows when it has nothing else: no group is left.
;; Before setup it is the setup status, with the buttons that fix it.
(define (compos-home!)
  (if (setup-complete?)
      (setup-welcome-here!)
      (setup-wizard!)))

;; Start the onboarding over: the connector choice and the welcome marker
;; go, and the home page is the wizard again. Keys in secrets.scm stay:
;; they are the user's, and the wizard offers to change them.
(define (setup-reset!)
  (customize-save! 'setup-default-connector "")
  ;; the plain config setup saved with the choice goes too; a named preset
  ;; is the user's own and stays
  (when (and (boundp 'llm-default-bundle) (pair? llm-default-bundle))
    (customize-save! 'llm-default-bundle ""))
  (when (file-exists? (setup-welcome-marker-path))
    (delete-file-path! (setup-welcome-marker-path) #t))
  (setup-apply-default-connector!)
  (when (buffer-exists? *setup-wizard-buffer*)
    (buffer-set-local! *setup-wizard-buffer* 'setup-wizard-step (setup-wizard--first-step)))
  (compos-home!)
  (message "Setup: reset. Choose a model to start again"))

(define-command "setup-reset" "Start setup over: forget the chosen model and show the setup wizard"
  (lambda () (setup-reset!)))

(define-command "compos-home" "Open the Compos home page: setup until it is done, then the welcome page"
  (lambda () (compos-home!)))

(define-command "setup" "Set up Compos: choose a model and a search model, then learn with the guide"
  (lambda () (setup-wizard!)))

;; The inference step is the wizard's first page: the scan as cards with
;; buttons, not a document to read.
(define-command "setup-inference" "Choose the model that new chats use"
  (lambda () (setup-wizard! "model")))

(define-command "setup-learning-space" "Open the tutorial: practice, a slide that teaches, and the lesson"
  (lambda () (setup-open-learning-space!)))

;; the wizard's own command for c: a mode map that bound llm-connectors
;; itself would take it out of M-x everywhere else
(define-command "setup-wizard-connectors" "Set up and test the model connectors"
  (lambda () (run-command "llm-connectors"))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-next" "Go to the next setup step"
  (lambda () (setup-wizard-go! (current-buffer) (setup-wizard--step-after (current-buffer) 1)))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-back" "Go to the previous setup step"
  (lambda () (setup-wizard-go! (current-buffer) (setup-wizard--step-after (current-buffer) -1)))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-rescan" "Scan this machine for models again"
  (lambda () (when (featurep 'laya) (laya-rescan!)) (setup-wizard-redraw! (current-buffer)))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-decide-test" "Ask the decision model in use a test question"
  (lambda () (setup-wizard-decide-test! (current-buffer)))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-tab-next" "Show the next setup step, and choose nothing"
  (lambda () (setup-wizard-view! (current-buffer) (setup-wizard--step-after (current-buffer) 1)))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-tab-prev" "Show the previous setup step, and choose nothing"
  (lambda () (setup-wizard-view! (current-buffer) (setup-wizard--step-after (current-buffer) -1)))
  'modes '(setup-wizard-mode))

(define (setup-wizard-row-move! buf delta)
  (let ((n (length (or (buffer-local-value 'setup-wizard-rows buf) '())))
        (cur (or (buffer-local-value 'setup-wizard-row buf) 0)))
    (when (> n 0)
      (buffer-set-local! buf 'setup-wizard-row (max 0 (min (- n 1) (+ cur delta))))
      (setup-wizard-redraw! buf))))

(define (setup-wizard-row-act! buf i)
  ;; the Ith action of the cursor's row, 0 the first
  (let* ((rows (or (buffer-local-value 'setup-wizard-rows buf) '()))
         (cur (or (buffer-local-value 'setup-wizard-row buf) 0))
         (acts (if (< cur (length rows)) (list-ref rows cur) '())))
    (if (< i (length acts))
        (setup-wizard-click buf (list-ref acts i))
        (message (if (null? acts) "Setup: this row has nothing to do" "Setup: this row has no such action")))))

(define-command "setup-wizard-row-next" "Move to the next row of the setup table"
  (lambda () (setup-wizard-row-move! (current-buffer) 1))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-row-prev" "Move to the previous row of the setup table"
  (lambda () (setup-wizard-row-move! (current-buffer) -1))
  'modes '(setup-wizard-mode))

(define-command "setup-wizard-row-do" "Run the first action of the row the cursor is on"
  (lambda () (setup-wizard-row-act! (current-buffer) 0))
  'modes '(setup-wizard-mode))

(for-each
  (lambda (n)
    (define-command (string-append "setup-wizard-row-action-" (number->string n))
      (string-append "Run action " (number->string n) " of the row the cursor is on")
      (lambda () (setup-wizard-row-act! (current-buffer) (- n 1)))
      'modes '(setup-wizard-mode)))
  '(2 3 4 5 6 7 8 9))

(define-command "setup-wizard-learn" "Start the tutorial from setup"
  (lambda () (setup-open-learning-space!))
  'modes '(setup-wizard-mode))

(mode-keys! "setup-wizard-mode"
  '(("n" "setup-wizard-next")
    ("p" "setup-wizard-back")
    ("g" "setup-wizard-rescan")
    ("c" "setup-wizard-connectors")
    ("t" "setup-wizard-decide-test")
    ("<right>" "setup-wizard-tab-next")
    ("<left>" "setup-wizard-tab-prev")
    ("<down>" "setup-wizard-row-next")
    ("<up>" "setup-wizard-row-prev")
    ("C-n" "setup-wizard-row-next")
    ("C-p" "setup-wizard-row-prev")
    ("j" "setup-wizard-row-next")
    ("k" "setup-wizard-row-prev")
    ("RET" "setup-wizard-row-do")
    ("2" "setup-wizard-row-action-2") ("3" "setup-wizard-row-action-3")
    ("4" "setup-wizard-row-action-4") ("5" "setup-wizard-row-action-5")
    ("6" "setup-wizard-row-action-6") ("7" "setup-wizard-row-action-7")
    ("8" "setup-wizard-row-action-8") ("9" "setup-wizard-row-action-9")
    ("l" "setup-wizard-learn")
    ("q" "quit-window")))

(define-style! 'setup-wizard "
.wizard { max-width: 760px; margin: 0 auto; padding: 10px 16px 24px; font-family: var(--font-sans); font-size: 12.5px;
  container-type: inline-size; }
.wizard-steps { display: flex; flex-wrap: wrap; gap: 4px 18px; margin-bottom: 12px; }
.wizard-step { color: var(--dim-fg, #8a857a); cursor: pointer; padding-bottom: 4px; border-bottom: 1px solid transparent; }
.wizard-step:hover { color: var(--default-fg, inherit); }
.wizard-step-current { color: var(--default-fg, inherit); border-bottom-color: var(--accent-fg, #26356b); }
.wizard-lede { color: var(--dim-fg, #8a857a); line-height: 1.5; margin-bottom: 10px; }
.wizard-howto { color: var(--dim-fg, #8a857a); line-height: 1.6; margin: 8px 0 0; padding-left: 20px; }
/* the actions are links: quiet until hovered */
.wizard .c-actions { display: flex; gap: 14px; flex-wrap: nowrap; padding: 0; }
.wizard c-action { font: inherit; cursor: pointer; color: var(--accent-fg, #26356b); user-select: none; white-space: nowrap; }
.wizard c-action:hover { text-decoration: underline; }
.wizard .c-action-label { font: inherit; }
.wizard .wizard-tools { margin-bottom: 10px; }
/* a table: name, what it is, state, actions; the status line under each row */
.wizard-grid { display: grid; grid-template-columns: max-content minmax(0, 1fr) max-content max-content; column-gap: 16px; }
.wizard-choice { grid-column: 1 / -1; display: grid; grid-template-columns: subgrid; align-items: baseline;
  padding: 7px 0 7px 10px; border-top: 1px solid var(--border-bg, #cbc4b1); }
.wizard-choice:last-child { border-bottom: 1px solid var(--border-bg, #cbc4b1); }
.wizard-choice.wizard-selected { box-shadow: inset 2px 0 0 var(--accent-fg, #26356b); }
.wizard-choice.wizard-cursor { background: var(--hl-line-bg, rgba(38,53,107,0.08)); }
.wizard .c-action-key { color: var(--dim-fg, #8a857a); margin-right: 4px; }
.wizard-choice-title { white-space: nowrap; font-weight: 600; }
.wizard-choice-detail, .wizard-choice-status { color: var(--dim-fg, #8a857a); }
.wizard-choice-detail { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; min-width: 0; }
.wizard-choice-status { grid-column: 1 / -1; line-height: 1.5; overflow-wrap: anywhere; }
.wizard-choice-status.wizard-tone-bad { color: var(--error-fg, #b3412f); }
.wizard .wizard-choice .c-actions { justify-content: flex-end; }
.wizard .c-badge { font-size: 12px; white-space: nowrap; }
.wizard .c-badge::before { content: '\\25CF  '; }
.wizard-tone-good { color: var(--success-fg, #4f9d6f); }
.wizard-tone-accent { color: var(--accent-fg, #26356b); }
.wizard-tone-plain { color: var(--dim-fg, #8a857a); }
.wizard-tone-bad { color: var(--error-fg, #b3412f); }
/* a narrow window keeps the name and the actions; the status line says the state */
@container (max-width: 560px) {
  .wizard-grid { grid-template-columns: minmax(0, 1fr) max-content; }
  .wizard-choice-detail, .wizard-choice .c-badge { display: none; }
  .wizard-choice-title { overflow: hidden; text-overflow: ellipsis; }
}
.wizard-nav { display: flex; justify-content: space-between; align-items: center; margin-top: 14px; }
")
