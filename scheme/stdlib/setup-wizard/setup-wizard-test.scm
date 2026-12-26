;;; setup-wizard-test.scm --- setup-wizard.scm: the two-step first-run wizard.

(domain! 'testing)
(effects! '(write))

(tests-need-a-disposable-editor!
  "opens the wizard, changes the default connector, and lays out the learning space")

(define (t--wiz-text blocks) (value->string blocks))

(deftest 'wizard-steps-mark-the-current-step
  "the steps are tabs: the current one is marked, and every one is a click"
  (lambda ()
    (let ((text (t--wiz-text
                  (component 'wizard/steps
                    '(steps (("a" "One") ("b" "Two") ("c" "Three")) current "b")))))
      (check-contains! text "c-tab-on" "a step is current")
      (check-contains! text "wizard:step:b" "the second step is a click")
      (check-contains! text "wizard:step:a" "the first step is a click")
      (check-contains! text "wizard:step:c" "and so is the third"))))

(deftest 'every-wizard-component-renders-its-example
  "the wizard components render their declared examples without an error"
  (lambda ()
    (for-each
      (lambda (name)
        (let ((e (component-entry name)))
          (check-false! (string-contains? (t--wiz-text (component name (nth 2 e))) "(error")
                        name)))
      '(wizard/steps wizard/choice wizard/nav))))

(deftest 'a-sign-in-file-answers-for-the-secrets
  "a connector whose sign-in left its file needs no key"
  (lambda ()
    (check-false! (setup--signed-in-by-file? '(signin-files (".zz-none"))) "no file")
    (check-true! (setup--signed-in-by-file? '(signin-files ("."))) "a file that exists")))



(deftest 'use-connector-makes-the-connector-the-default
  "setup-use-connector! sets the connector that new chats use and runs the chosen hook"
  (lambda ()
    (let ((old *default-connector*)
          (old-saved setup-default-connector)
          (seen #f))
      (add-hook! 'setup-connector-chosen-hook (lambda () (set! seen #t)))
      (setup-use-connector! "zz-picked")
      (check-equal! *default-connector* "zz-picked" "the default")
      (check-true! seen "the hook ran")
      (customize-save! 'setup-default-connector old-saved)
      (set! *default-connector* old))))

(deftest 'a-secret-define-replaces-the-old-one
  "writing a key replaces the variable's define and keeps the other lines"
  (lambda ()
    (check-equal! (setup--put-line "; head\n(define *a* \"1\")\n(define *b* \"2\")\n"
                                   "(define *a* " "(define *a* \"9\")")
                  "; head\n(define *a* \"9\")\n(define *b* \"2\")\n" "replaced in place")
    (check-contains! (setup--put-line "; head\n" "(define *c* " "(define *c* \"3\")")
                     "(define *c* \"3\")" "appended when absent")
    (check-equal! (setup--scheme-string "a\"b\\c") "\"a\\\"b\\\\c\"" "a key is a safe literal")))

(deftest 'every-secret-setting-names-where-it-comes-from
  "each declared secret has a doc and an env name, and a provider key a page and a model"
  (lambda ()
    (for-each
      (lambda (s)
        (check-true! (string? (secret-prop s 'doc)) s)
        (check-true! (string? (secret-prop s 'env)) s)
        (when (secret-prop s 'provider)
          (check-true! (string-prefix? "https://" (secret-prop s 'key-page)) s)
          (check-true! (string? (secret-prop s 'model)) s)))
      (secret-settings))
    ;; gemini is a community package; when it loads, it declares its key
    (when (featurep 'gemini)
      (check-true! (memq 'gemini-api-key (secret-settings)) "the gemini package declares its key"))))

(deftest 'the-home-page-is-setup-until-setup-is-done
  "before a connector is chosen the home page is the wizard"
  (lambda ()
    (let ((saved setup-default-connector))
      (set! setup-default-connector "")
      (check-false! (setup-complete?) "nothing chosen")
      (compos-home!)
      (check-equal! (current-buffer) *setup-wizard-buffer* "the wizard")
      (buffer-kill! *setup-wizard-buffer*)
      (set! setup-default-connector saved))))

(deftest 'setup-reset-starts-onboarding-over
  "setup-reset forgets the chosen connector and shows the wizard on its first step"
  (lambda ()
    (let ((saved setup-default-connector))
      (set! setup-default-connector "zz-chosen")
      (setup-reset!)
      (check-equal! setup-default-connector "" "the choice is gone")
      (check-equal! (current-buffer) *setup-wizard-buffer* "the wizard shows")
      (check-equal! (setup-wizard-step *setup-wizard-buffer*) "model" "on its first step")
      (customize-save! 'setup-default-connector saved))))

(deftest 'setup-chooses-the-columns-layout
  "opening the wizard puts the frame in the columns layout"
  (lambda ()
    (panes-choose-layout! #f)
    (setup-wizard! "model")
    (check-equal! (panes-current-layout) 'columns "the frame")
    (check-equal! window-layout-default 'columns "the saved default")))

(deftest 'every-machine-can-paste-or-run-a-command-for-a-key
  "the key backends always offer a command and a paste, whatever is installed"
  (lambda ()
    (let ((labels (map car (setup-key-backends-here))))
      (check-true! (member "A command that prints the key" labels) "a command")
      (check-true! (member "Paste the key" labels) "a paste"))))



(deftest 'desktop-clear-leaves-one-window-on-the-home-page
  "a clear leaves one window, and it shows the home page"
  (lambda ()
    (let ((buf (test-buffer! "*zz-clear*" "")))
      (split-window! 'h 0.5)
      (desktop-clear--finish '() (list buf))
      (check-equal! (length (window-list)) 1 "one window")
      (check-true! (member (current-buffer) (list *setup-wizard-buffer* *setup-buffer*))
                   "the home page"))))

;; The Decision step with an OpenRouter key and no other; SAVED collects
;; what the step saves, and no request leaves.
(define t--wiz-saved '())
(define (t--wiz-decide-with backends thunk)
  (set! t--wiz-saved '())
  (with-stubs
    (list (list 'decide-backends backends)
          (list 'jev-openrouter-model "zz/decider")
          (list 'jev-provider-ready? (lambda (p) (eq? p 'openrouter)))
          (list 'customize-save!
                (lambda (name value)
                  (set! t--wiz-saved (cons (list name value) t--wiz-saved))
                  (set-symbol-value! name value)))
          (list 'setup-wizard-redraw! (lambda (buf) #t))
          (list 'setup-wizard-redraw-open! (lambda () #t))
          (list 'setup-wizard-decide-test!
                (lambda (buf &optional b) (set! t--wiz-saved (cons (list 'tested b) t--wiz-saved)))))
    thunk))

(deftest 'the-decision-step-offers-openrouter
  "the card shows the model, and has a button for the key and the model"
  (lambda ()
    (t--wiz-decide-with '(jev laya)
      (lambda ()
        (let ((text (t--wiz-text (setup-wizard--decide-blocks "*Setup*"))))
          (check-contains! text "zz/decider" "the model")
          (check-contains! text "wizard:decide-key:openrouter-api-key" "the key button")
          (check-contains! text "wizard:decide-use:openrouter" "a ready backend that is not in use")
          (check-contains! text "wizard:decide-model" "the model button"))))))

(deftest 'a-custom-decision-model-is-saved-used-and-tested
  "any provider/model slug works; other text changes nothing"
  (lambda ()
    (t--wiz-decide-with '(jev laya)
      (lambda ()
        (setup-wizard-decide-model-set! "*Setup*" "not-a-slug")
        (check-equal! t--wiz-saved '() "no slash, no change")
        (setup-wizard-decide-model-set! "*Setup*" " new/model-9 ")
        (check-equal! t--wiz-saved
                      '((tested openrouter)
                        (decide-backends (openrouter jev laya))
                        (jev-openrouter-model "new/model-9"))
                      "saved, in use, tested")))))

(deftest 'the-decision-model-list-survives-a-failed-request
  "the known models lead, and stand alone when OpenRouter does not answer"
  (lambda ()
    (check-equal! (setup-wizard--decide-model-slugs #f) setup-wizard--decide-models "no reply")
    (check-equal! (setup-wizard--decide-model-slugs
                    '(data ((id "cloudflare/clef-2") (id "zz/new"))))
                  (append setup-wizard--decide-models '("zz/new")) "new ones follow, once")))
