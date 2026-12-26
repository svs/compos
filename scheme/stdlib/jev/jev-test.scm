;;; jev-test.scm --- jev.scm: which provider answers, and what it is sent.
;;;
;;; No test here reaches a provider: http-post is a stub that records.

(domain! 'testing)
(effects! '(read))

(define t--jev-sent #f)

;; BACKENDS is decide-backends; JEV-KEY and ROUTER-KEY are the keys, or #f
(define (t--jev-with backends jev-key router-key thunk)
  (set! t--jev-sent #f)
  (with-stubs
    (list (list 'decide-backends backends)
          (list 'jev-api-key (lambda () jev-key))
          (list 'secret-value (lambda (name) (and (eq? name 'openrouter-api-key) router-key)))
          (list 'jev-openrouter-model "zz/decider")
          (list 'http-post
                (lambda (url body opts &rest k)
                  (set! t--jev-sent (list url (plist-get body 'model)
                                          (plist-get (plist-get opts 'headers) 'authorization)))
                  (let ((reply '(ok #t json (answers (q (type "noul" noul 0.9))))))
                    (if (pair? k) ((car k) reply) reply)))))
    thunk))

(define t--jev-question '(q (type "noul" instructions "is it?")))

(deftest 'jev-openrouter-answers-when-jev-has-no-key
  "the features that ask JEV directly work with an OpenRouter key alone"
  (lambda ()
    (t--jev-with '(jev openrouter) #f "or-key"
      (lambda ()
        (check-equal! (jev-answer-noul (jev-systemone "text" t--jev-question) 'q) 0.9 "the answer")
        (check-equal! t--jev-sent (list jev-openrouter-url "zz/decider" "Bearer or-key")
                      "the endpoint, the chosen model and the key")
        (let ((got #f))
          (jev-ask "text" t--jev-question (lambda (reply) (set! got reply)))
          (check-equal! (jev-answer-noul got 'q) 0.9 "the async door, the same way"))))))

(deftest 'jev-the-backend-order-chooses-between-two-keys
  "decide-backends decides who answers when both have a key"
  (lambda ()
    (t--jev-with '(openrouter jev) "ts-key" "or-key"
      (lambda () (check-equal! (jev-provider) 'openrouter "openrouter is first")))
    (t--jev-with '(jev openrouter) "ts-key" "or-key"
      (lambda ()
        (jev-systemone "text" t--jev-question)
        (check-equal! t--jev-sent (list jev-api-url jev-model "Bearer ts-key") "jev is first")
        (jev-systemone "text" t--jev-question #f 'openrouter)
        (check-equal! (car t--jev-sent) jev-openrouter-url "a named provider wins")))))

(deftest 'jev-a-chat-key-alone-sends-nothing-to-openrouter
  "an OpenRouter key added for chat is not a choice of decision model"
  (lambda ()
    (t--jev-with '(jev laya haiku) #f "or-key"
      (lambda ()
        (check-false! (jev-systemone "text" t--jev-question) "no answer")
        (check-false! t--jev-sent "and no request")))))

(deftest 'jev-a-doppler-miss-is-not-a-key
  "doppler answers a miss as text"
  (lambda ()
    (t--jev-with '(jev) "no such secret: JEV_API_KEY" #f
      (lambda ()
        (check-false! (jev-provider-ready? 'jev) "not ready")
        (check-false! (jev-systemone "text" t--jev-question) "no request")))))
