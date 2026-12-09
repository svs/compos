;;; acp-registry-test.scm --- acp-registry.scm: agents of the ACP Registry.

(domain! 'testing)
(effects! '(write execute))

(define t--acp-sum "7f2e4e0ab0a6aebccf1a1cf361b32ebc57a98c9f5098e2966beedebca55451b1")

(define (t--acp-doc version binary)
  (list 'agents
        (list (list 'id "zz-other" 'version "1")
              (list 'id "zz-acp" 'version version
                    'distribution (list 'binary (list 'zz-os binary))))))

;; run FN with the registry's answer DOC and INSTALLED on a machine named zz-os
(define (t--acp-with doc installed fn)
  (with-stubs
    (list (list '*acp-registry* (list 'fetched 1 'agents (map (lambda (a) (list (plist-get a 'id) a))
                                                              (plist-get doc 'agents))))
          (list '*acp-installed* installed)
          (list '*acp-registry--platform* "zz-os"))
    fn))

(define t--acp-binary
  (list 'archive "https://example.com/zz.tar.gz" 'cmd "./zz-agent" 'sha256 t--acp-sum))

(deftest 'the-registry-offers-what-is-not-installed
  "a new version is an offer; the installed one and an unknown agent are not"
  (lambda ()
    (t--acp-with (t--acp-doc "2.0" t--acp-binary) '()
      (lambda ()
        (check-equal! (acp-registry-offer "zz-acp")
                      (list 'version "2.0" 'url "https://example.com/zz.tar.gz" 'sha256 t--acp-sum 'cmd "zz-agent")
                      "not installed")
        (check-false! (acp-registry-offer "zz-nobody") "an agent the registry does not have")
        (check-false! (acp-registry-offer "zz-other") "an agent with no program")))
    (t--acp-with (t--acp-doc "2.0" t--acp-binary) '(("zz-acp" (version "1.0" cmd "zz-agent")))
      (lambda () (check-equal! (plist-get (acp-registry-offer "zz-acp") 'version) "2.0" "an update")))
    (t--acp-with (t--acp-doc "2.0" t--acp-binary) '(("zz-acp" (version "2.0" cmd "zz-agent")))
      (lambda () (check-false! (acp-registry-offer "zz-acp") "up to date")))))

(deftest 'the-registry-cannot-name-a-path-or-skip-the-checksum
  "an entry with no checksum, plain http, or a path for a name is no offer"
  (lambda ()
    (for-each
      (lambda (c)
        (t--acp-with (t--acp-doc (cadr c) (caddr c)) '()
          (lambda () (check-false! (acp-registry-offer "zz-acp") (car c)))))
      (list
        (list "no checksum" "2.0" '(archive "https://example.com/zz.tar.gz" cmd "./zz-agent"))
        (list "plain http" "2.0" (list 'archive "http://example.com/zz.tar.gz" 'cmd "./zz-agent" 'sha256 t--acp-sum))
        (list "a program above" "2.0" (list 'archive "https://example.com/zz.tar.gz" 'cmd "../zz-agent" 'sha256 t--acp-sum))
        (list "a version that is a path" "../../zz" t--acp-binary)))))

(deftest 'a-connector-runs-the-installed-program
  "the installed program is the command and the sign-in; without one the connector's own stay"
  (lambda ()
    (let ((config '(cmd "zz-agent" signin "zz" registry "zz-acp" registry-signin "zz-login")))
      (t--acp-with (t--acp-doc "2.0" t--acp-binary) '(("zz-acp" (version "1.0" cmd "zz-agent")))
        (lambda ()
          (let ((c (acp-registry-config config)))
            (check-true! (string-suffix? "/agents/zz-acp/1.0/zz-agent" (plist-get c 'cmd)) "the command")
            (check-true! (string-suffix? "/agents/zz-acp/1.0/zz-login" (plist-get c 'signin)) "the sign-in"))))
      (t--acp-with (t--acp-doc "2.0" t--acp-binary) '()
        (lambda () (check-equal! (acp-registry-config config) config "not installed"))))))

;; an archive with the program zz-agent, as an offer of VERSION
(define (t--acp-archive! dir version body)
  (write-file! (string-append dir "/src/zz-agent") body)
  (shell-command->string
    (string-append "tar -czf " (sh-quote (string-append dir "/zz.tar.gz")) " -C " (sh-quote (string-append dir "/src")) " zz-agent"))
  (list 'version version 'cmd "zz-agent"
        'url (string-append "file://" dir "/zz.tar.gz")
        'sha256 (car (string-split
                       (shell-command->string
                         (string-append "f=" (sh-quote (string-append dir "/zz.tar.gz"))
                                        "; shasum -a 256 \"$f\" 2>/dev/null || sha256sum \"$f\""))
                       " "))))

(deftest 'an-install-changes-nothing-until-the-program-is-right
  "a good archive installs and updates; a wrong checksum and a program that fails leave the old one"
  (lambda ()
    (let* ((id "zz-acp-install")
           (dir (string-append (compos-state-dir) "/zz-acp-src"))
           (run! (lambda (offer) (shell-command->string (acp-registry-install-command id offer))))
           (good "#!/bin/sh\necho 1\n"))
      (with-stub '*acp-installed* '()
        (lambda ()
          (run! (t--acp-archive! dir "1.0" good))
          (check-true! (and (member id (acp-registry-rescan!)) #t) "the install is seen")
          (check-equal! (acp-registry-installed id) "1.0" "installed")
          (check-contains! (run! (plist-put (t--acp-archive! dir "2.0" good) 'sha256 t--acp-sum))
                           "checksum" "it says what is wrong")
          (run! (t--acp-archive! dir "2.1" "#!/bin/sh\nexit 3\n"))
          (check-equal! (acp-registry-rescan!) '() "nothing changed")
          (check-equal! (acp-registry-installed id) "1.0" "the old one stays")
          (run! (t--acp-archive! dir "2.2" good))
          (acp-registry-rescan!)
          (check-equal! (acp-registry-installed id) "2.2" "updated")
          (check-true! (file-exists? (acp-registry--program id "1.0" "zz-agent")) "a running chat keeps its files")
          (run! (t--acp-archive! dir "2.3" good))
          (check-false! (file-exists? (acp-registry--program id "1.0" "zz-agent")) "the version before the last goes")
          (check-equal! (string-trim (shell-command->string (string-append "ls -A " (sh-quote (acp-registry--dir id)) " | grep -c '^.new'")))
                        "0" "no download is left")))
      (shell-command->string (string-append "rm -rf " (sh-quote dir) " " (sh-quote (acp-registry--dir id)))))))

(deftest 'the-registry-step-replaces-the-npm-steps
  "setup installs the standalone program where there is one, and npm's where there is not"
  (lambda ()
    (with-stubs
      (list (list 'setup--program-present? (lambda (p) #f))
            (list 'agent-connector-command-overrides '())
            (list '*acp-installed* '())
            (list 'acp-registry-offer
                  (lambda (id) (list 'version "9.9" 'url "https://example.com/z.zip" 'sha256 t--acp-sum 'cmd "claude-agent-acp"))))
      (lambda ()
        (let ((steps (setup-agent-missing-steps "claude-code")))
          (check-equal! (map car steps) '("claude-agent-acp") "one step")
          (check-contains! (caddr (car steps)) "9.9" "the version")
          (check-contains! (setup-agent-install-script "claude-code" steps)
                           "/agents/claude-acp/9.9/claude" "the sign-in of the new version"))))
    (with-stubs
      (list (list 'setup--program-present? (lambda (p) #f))
            (list 'agent-connector-command-overrides '())
            (list '*acp-installed* '())
            (list 'acp-registry-offer (lambda (id) #f)))
      (lambda ()
        (check-equal! (map car (setup-agent-missing-steps "claude-code"))
                      '("claude" "claude-agent-acp") "no archive for this machine")))))

(deftest 'an-update-leaves-a-command-of-your-own
  "an agent on PATH can move to the standalone program; a command the user set cannot"
  (lambda ()
    (let ((stubs (lambda (overrides)
                   (list (list 'setup--program-present? (lambda (p) #t))
                         (list 'setup--npm-program (lambda (p) (string-append "/zz/npm/" p)))
                         (list 'agent-connector-command-overrides overrides)
                         (list '*acp-installed* '())
                         (list 'acp-registry-offer
                               (lambda (id) (list 'version "9.9" 'url "https://example.com/z.zip" 'sha256 t--acp-sum 'cmd "claude-agent-acp")))))))
      (with-stubs (stubs '())
        (lambda () (check-true! (pair? (setup-agent-update-step "claude-code")) "on PATH")))
      (with-stubs (stubs '(("claude-code" "/zz/npm/claude-agent-acp")))
        (lambda () (check-true! (pair? (setup-agent-update-step "claude-code")) "the npm path setup saved")))
      (with-stubs (stubs '(("claude-code" "/opt/zz/claude-agent-acp")))
        (lambda () (check-false! (setup-agent-update-step "claude-code") "the user's own"))))))
