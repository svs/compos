;;; smtp-test.scm --- built-in SMTP parsing, routing, local store, and retry queue.
(domain! 'testing)
(effects! '(read))

(deftest 'smtp-address-parsing
  "address helpers strip display names, angle brackets, and case"
  (lambda ()
    (check-equal! (smtp-address-bare "Vidura <vidura@vidura.local>") "vidura@vidura.local" "bare from angle")
    (check-equal! (smtp-address-bare "  bugs@ludwig.local  ") "bugs@ludwig.local" "bare trimmed")
    (check-equal! (smtp-address-local "Bugs <BUGS@Ludwig.Local>") "bugs" "local part")
    (check-equal! (smtp-address-domain "Bugs <BUGS@Ludwig.Local>") "ludwig.local" "domain part")
    (check-false! (smtp-address-domain "localonly") "no domain without @")))

(deftest 'smtp-parse-and-format-rfc5322
  "formatting and parsing preserve headers, folded lines, threading, and body"
  (lambda ()
    (let* ((raw (smtp-format-message
                  (list 'from "vidura@vidura.local"
                        'to "bugs@ludwig.local"
                        'subject "Pane splits freeze"
                        'in-reply-to "<prev@ludwig.local>"
                        'extra '(("X-Compos-From" . "vidura")))
                  "Line 1\nLine 2"
                  "msg-42"))
           (parsed (smtp-parse-message raw)))
      (check-equal! (plist-get parsed 'from) "vidura@vidura.local" "from")
      (check-equal! (plist-get parsed 'to) "bugs@ludwig.local" "to")
      (check-equal! (plist-get parsed 'subject) "Pane splits freeze" "subject")
      (check-equal! (plist-get parsed 'in-reply-to) "<prev@ludwig.local>" "in-reply-to")
      (check-equal! (smtp-header parsed "x-compos-from") "vidura" "extra header")
      (check-true! (string-contains? (plist-get parsed 'body) "Line 1") "body line 1")
      (check-true! (string-contains? (plist-get parsed 'body) "Line 2") "body line 2"))
    ;; Folded headers unfold cleanly
    (let ((folded (smtp-parse-message "From: a@b\r\nSubject: First part\r\n  second part\r\n\r\nhi")))
      (check-equal! (plist-get folded 'subject) "First part second part" "unfolded subject")
      (check-equal! (plist-get folded 'body) "hi" "body after folded header"))))

(deftest 'smtp-route-resolution
  "smtp-route-for applies smtp-routes, default peer port, and call overrides"
  (lambda ()
    (let ((old-routes smtp-routes)
          (old-port smtp-peer-port))
      (unwind-protect
        (lambda ()
          (set! smtp-peer-port 2525)
          (set! smtp-routes '(("ludwig.local" relay "100.93.101.79" port 2525 tls "never")))
          (let ((r1 (smtp-route-for "bugs@ludwig.local"))
                (r2 (smtp-route-for "bugs@other.local"))
                (r3 (smtp-route-for "bugs@ludwig.local" '(port 3000))))
            (check-equal! (plist-get r1 'relay) "100.93.101.79" "matched route relay")
            (check-equal! (plist-get r1 'port) 2525 "matched route port")
            (check-equal! (plist-get r2 'relay) "other.local" "fallback direct peer host")
            (check-equal! (plist-get r2 'port) 2525 "fallback peer port")
            (check-equal! (plist-get r3 'port) 3000 "explicit opt overrides route")))
        (lambda ()
          (set! smtp-routes old-routes)
          (set! smtp-peer-port old-port))))))

(deftest 'smtp-live-roundtrip-store-and-handler
  "a live SMTP server stores mail, runs the recipient handler, and supports reply threading"
  (lambda ()
    (when (boundp 'smtp-server-start!)
      (let* ((tmp (string-append "/tmp/compos-smtp-test-" (number->string (current-time))))
             (old-store smtp-store-dir)
             (old-peers smtp-peers)
             (old-handlers *smtp-handlers*)
             (received #f))
        (unwind-protect
          (lambda ()
            (set! smtp-store-dir tmp)
            (set! smtp-peers '("127.0.0.1" "::1"))
            (smtp-handle! "bugs" (lambda (msg) (set! received msg) (list 'ok "t-bug-99")))
            (let* ((detail (smtp-start! '(host "127.0.0.1" port 0 domain "ludwig.local")))
                   (port (plist-get detail 'port))
                   (res (smtp-send!
                          (list 'from "vidura@vidura.local"
                                'to "bugs@ludwig.local"
                                'subject "Sidebar flickers on resize")
                          "Observed on vidura release 0.9.36."
                          (list 'relay "127.0.0.1" 'port port 'tls "never" 'auth "never" 'sync #t))))
              (check-equal! (car res) 'ok "send succeeded")
              (check-true! (string-contains? (caddr res) "t-bug-99") "handler receipt propagated")
              (let ((evts (event-log-newest "smtp:*" 10)))
                (check-true! (any (lambda (e) (equal? (plist-get e 'topic) "smtp:received")) evts)
                             "smtp:received event published")
                (check-true! (any (lambda (e) (equal? (plist-get e 'topic) "smtp:bugs")) evts)
                             "smtp:bugs event published"))
              (check-true! (and received #t) "handler received the message")
              (check-equal! (plist-get received 'subject) "Sidebar flickers on resize" "subject")
              (check-equal! (length (smtp-store-list "new")) 1 "stored in new/")
              (check-equal! (length (smtp-store-list "sent")) 1 "stored in sent/")
              (let ((stored (smtp-store-read (plist-get received 'id) "new")))
                (check-true! (and stored #t) "readable from store")
                (check-equal! (plist-get stored 'subject) "Sidebar flickers on resize" "stored subject"))
              (check-true! (smtp-store-archive! (plist-get received 'id)) "archived to cur/")
              (check-equal! (length (smtp-store-list "new")) 0 "removed from new/")
              (check-equal! (length (smtp-store-list "cur")) 1 "present in cur/")
              ;; Reply carries In-Reply-To and Re: subject
              (let ((r2 (smtp-reply! received "Fixed in main."
                                     (list 'relay "127.0.0.1" 'port port 'tls "never" 'auth "never" 'sync #t))))
                (check-equal! (car r2) 'ok "reply delivered")
                (let ((reply-msg (smtp-store-read (car (smtp-store-list "new")) "new")))
                  (check-equal! (plist-get reply-msg 'subject) "Re: Sidebar flickers on resize" "reply subject")
                  (check-equal! (plist-get reply-msg 'in-reply-to)
                                (plist-get received 'message-id)
                                "reply threads via In-Reply-To")))))
          (lambda ()
            (smtp-stop!)
            (set! smtp-store-dir old-store)
            (set! smtp-peers old-peers)
            (set! *smtp-handlers* old-handlers)
            (shell-command->string (string-append "rm -rf " (sh-quote tmp)) (default-directory))))))))

(deftest 'smtp-peer-allowlist-rejects-unlisted-peer
  "smtp--receive rejects peers outside smtp-peers without storing the message"
  (lambda ()
    (when (boundp 'smtp-server-start!)
      (let* ((tmp (string-append "/tmp/compos-smtp-peer-" (number->string (current-time))))
             (old-store smtp-store-dir)
             (old-peers smtp-peers))
        (unwind-protect
          (lambda ()
            (set! smtp-store-dir tmp)
            (set! smtp-peers '("100.110.113.41"))
            (let* ((detail (smtp-start! '(host "127.0.0.1" port 0 domain "ludwig.local")))
                   (port (plist-get detail 'port))
                   (res (smtp-send!
                          (list 'from "stranger@evil.local" 'to "bugs@ludwig.local" 'subject "spam")
                          "nope"
                          (list 'relay "127.0.0.1" 'port port 'tls "never" 'auth "never" 'sync #t))))
              (check-equal! (car res) 'error "550 rejection is permanent error")
              (check-equal! (length (smtp-store-list "new")) 0 "nothing stored in new/")))
          (lambda ()
            (smtp-stop!)
            (set! smtp-store-dir old-store)
            (set! smtp-peers old-peers)
            (shell-command->string (string-append "rm -rf " (sh-quote tmp)) (default-directory))))))))

(deftest 'smtp-offline-peer-queues-and-flushes
  "a transient delivery failure queues the message and smtp-flush-queue! delivers it once the peer listens"
  (lambda ()
    (when (boundp 'smtp-server-start!)
      (let* ((tmp (string-append "/tmp/compos-smtp-queue-" (number->string (current-time))))
             (old-store smtp-store-dir)
             (old-peers smtp-peers)
             (old-retry smtp-retry-seconds))
        (unwind-protect
          (lambda ()
            (set! smtp-store-dir tmp)
            (set! smtp-peers '("127.0.0.1" "::1"))
            (set! smtp-retry-seconds 0)
            ;; Grab a guaranteed unused port by starting and immediately stopping a server
            (let* ((probe (smtp-start! '(host "127.0.0.1" port 0 domain "ludwig.local")))
                   (port (plist-get probe 'port)))
              (smtp-stop!)
              ;; Send while peer is down -> queued
              (let ((res (smtp-send!
                           (list 'from "vidura@vidura.local" 'to "bugs@ludwig.local" 'subject "Queued bug")
                           "Laptop was asleep."
                           (list 'relay "127.0.0.1" 'port port 'tls "never" 'auth "never" 'sync #t))))
                (check-equal! (car res) 'queued "offline send queued")
                (check-equal! (length (smtp-store-list "queue")) 1 "one message in queue/")
                ;; Now peer comes back online on that port
                (smtp-start! (list 'host "127.0.0.1" 'port port 'domain "ludwig.local"))
                (let ((flushed (smtp-flush-queue! '(sync #t))))
                  (check-equal! (cdar flushed) 'sent "flush delivered queued mail")
                  (check-equal! (length (smtp-store-list "queue")) 0 "queue empty after flush")
                  (check-equal! (length (smtp-store-list "sent")) 1 "moved to sent/")
                  (check-equal! (length (smtp-store-list "new")) 1 "received by peer")))))
          (lambda ()
            (smtp-stop!)
            (set! smtp-store-dir old-store)
            (set! smtp-peers old-peers)
            (set! smtp-retry-seconds old-retry)
            (shell-command->string (string-append "rm -rf " (sh-quote tmp)) (default-directory))))))))
