;;; phone-test.scm --- what a tap on the phone does.

(domain! 'testing)
(effects! '(read write))

(deftest 'phone-show-wakes-a-sleeping-buffer
  "a tap on a buffer that sleeps wakes it and shows it"
  (lambda ()
    (with-fresh-group "zz-phone-group"
      (lambda (group)
        (let ((buf "*zz-phone-sleeper*"))
          (buffer-create buf)
          (buffer-append! buf "still here")
          (buffer-add-group! buf group)
          (check-true! (buffer-sleep! buf) "the buffer sleeps")
          (check-false! (buffer-exists? buf) "it is not live")
          (check-equal! (phone-show! buf) buf "the tap answers the buffer")
          (check-equal! (current-buffer) buf "the window shows it")
          (check-equal! (buffer-text buf) "still here" "with its text")
          (buffer-kill! buf)
          (group-dissolve! group))))))

(deftest 'phone-star-sets-the-chats-own-star
  "the header's star is the star the chat list shows"
  (lambda ()
    (let ((buf "*zz-phone-star*"))
      (buffer-create buf)
      (check-false! (phone-star! buf #t) "a buffer that is no chat takes no star")
      (with-current-buffer buf (lambda () (set-mode! "chat-mode")))
      (with-stub 'chat-log-save! (lambda (b) #t)
        (lambda ()
          (check-false! (caddr (phone-view buf)) "a new chat has no star")
          (check-true! (phone-star! buf #t) "the tap stars it")
          (check-true! (chat-starred? buf) "the chat list sees the star")
          (check-true! (caddr (phone-view buf)) "and so does the header")
          (check-equal! (cadr (assoc buf (apply append (map cadr (phone-chats "" #f))))) (string-append "★ " buf) "and the phone's list")
          (check-false! (phone-star! buf #f) "the next tap takes it away")
          (check-false! (chat-starred? buf) "everywhere")
          (check-equal! (cadr (assoc buf (apply append (map cadr (phone-chats "" #f))))) buf "the list too")))
      (buffer-kill! buf))))

(deftest 'phone-header-names-the-chats-model
  "the header names the model, led by the preset; a buffer that is no chat names none"
  (lambda ()
    (let ((buf "*zz-phone-llm*"))
      (buffer-create buf)
      (check-false! (nth 3 (phone-view buf)) "no chat, no model")
      (with-current-buffer buf (lambda () (set-mode! "chat-mode")))
      (buffer-set-local! buf 'agent-model "zz-opus")
      (with-stub 'dash--preset (lambda (b) #f)
        (lambda () (check-equal! (nth 3 (phone-view buf)) "zz-opus" "the model alone")))
      (with-stub 'dash--preset (lambda (b) "review")
        (lambda () (check-equal! (nth 3 (phone-view buf)) "review · zz-opus" "the preset leads")))
      (buffer-kill! buf))))

(deftest 'phone-new-group-asks-for-a-name-and-shows-its-chat
  "New group makes the group you name, goes there and shows its chat"
  (lambda ()
    (with-frame
      (lambda (frame)
        (phone-attach!)
        (with-stub 'minibuffer-read (lambda (prompt cands receive . rest) (receive " zz phone made "))
          (lambda () (phone-new-group!)))
        (let ((id (group-resolve-id "zz phone made")))
          (check-true! (string? id) "the group exists under the trimmed name")
          (check-equal! (frame-group) id "the phone is in it")
          (check-true! (chat-buffer? (current-buffer)) "a chat is on show")
          (check-equal! (buffer-group (current-buffer)) id "the group's own")
          (let ((chat (current-buffer)))
            (group-dissolve! id)
            (buffer-kill! chat)))))))

(deftest 'phone-chats-has-this-groups-first
  "the chats of the phone's group lead, and every other chat follows"
  (lambda ()
    (with-frame
      (lambda (frame)
        (let* ((one (group-record-create! "zz phone one"))
               (two (group-record-create! "zz phone two"))
               (a (phone-group! one))
               (b (phone-group! two)))
          (phone-group! one)
          (let ((parts (phone-chats "" a)))
            (check-equal! (map car parts) '("zz phone one" "other groups") "two parts, the group's first")
            (check-equal! (map car (cadr (car parts))) (list a) "the group's own chats only")
            (check-true! (nth 3 (car (cadr (car parts)))) "the chat on show is marked")
            (check-true! (assoc b (cadr (cadr parts))) "the other group's chat is below")
            (check-false! (assoc a (cadr (cadr parts))) "and no chat shows twice"))
          (for-each group-dissolve! (list one two))
          (for-each buffer-kill! (list a b)))))))

(deftest 'phone-app-of-gives-a-mode-to-its-own-app
  "a mode two apps list belongs to the narrower one"
  (lambda ()
    (let* ((ats (list 'entry "ats" 'modes '("ats-mode" "ats-clients-mode" "ats-job-mode")))
           (clients (list 'entry "ats-clients" 'modes '("ats-clients-mode" "ats-clients-detail-mode")))
           (apps (list ats clients)))
      (check-equal! (plist-get (phone--app-of "ats-clients-mode" apps) 'entry) "ats-clients" "the board is the clients app's")
      (check-equal! (plist-get (phone--app-of "ats-job-mode" apps) 'entry) "ats" "a job is ats'")
      (check-false! (phone--app-of "todo-mode" apps) "no app lists it"))))

(deftest 'phone-show-refuses-a-killed-buffer
  "a tap on a buffer that was killed shows nothing"
  (lambda ()
    (check-false! (phone-show! "*zz-phone-never*") "no such buffer")))

(define-list-mode! "zz-phone-list-mode"
  (list 'buffer "*zz-phone-list*"
        'rows (lambda (buf) '("one" "two"))
        'key (lambda (buf row) row)
        'columns (lambda (buf) (list (list "name" #f)))
        'cells (lambda (buf row) (list row))
        'immediate #t
        'preview (lambda (buf row) (zz-phone-open-row! buf row))
        'keys '(("RET" "zz-phone-list-open"))))

(define (zz-phone-open-row! buf row)
  (let ((page (string-append "*zz-phone-page:" row "*")))
    (buffer-create page)
    (display-buffer-detail! page buf)))

(define-command "zz-phone-list-open" "Open the row at point"
  (lambda () (zz-phone-open-row! (current-buffer) (list-current (current-buffer)))))

(deftest 'phone-detail-closes-to-its-list-and-stays-open
  "a tap on a row shows its page alone; the x shows the list again and kills nothing"
  (lambda ()
    (with-fresh-group "zz-phone-detail-group"
      (lambda (group)
        (with-frame
          (lambda (frame)
            (let ((buf "*zz-phone-list*") (page "*zz-phone-page:two*")
                  (shown (lambda () (window-buffer (active-window)))))
              (switch-to-group! group)
              (phone-attach!)
              (list-mode-show! "zz-phone-list-mode")
              (check-equal! (shown) buf "the list is on show")
              (check-false! (nth 4 (phone-view buf)) "a list has no x")
              (list-goto-first-entry buf)
              (list-move-in! buf 1)
              (check-equal! (shown) buf "a moved highlight does not cover the list")
              (check-false! (buffer-known? page) "and opens no page")
              (with-current-buffer buf (lambda () (list-mouse-open buf)))
              (check-equal! (shown) page "a tap shows the row's page")
              (check-equal! (length (window-list)) 1 "alone")
              (check-equal! (nth 4 (phone-view page)) buf "the page has an x, and names its list")
              (check-equal! (phone-close-detail! page) buf "the x answers the list")
              (check-equal! (shown) buf "and shows it")
              (check-true! (buffer-exists? page) "the page is still open")
              (with-current-buffer buf (lambda () (list-mouse-open buf)))
              (check-equal! (shown) page "the next tap shows it again")
              (check-false! (phone-close-detail! buf) "a list closes to nothing")
              (check-equal! (phone-back! page "*scratch*") buf "Back from a page goes to its list, not to what came before")
              (check-equal! (shown) buf "and shows it")
              (check-equal! (phone-back! buf page) page "Back from a list goes to what came before")
              (check-false! (phone-back! buf "*zz-phone-never*") "a killed buffer is no place to go")
              (for-each buffer-kill! (list page buf)))))))))

(deftest 'a-queued-message-shows-at-once
  "queuing a message redraws the chat, and its row has a Send now button"
  (lambda ()
    (let ((buf "*zz-phone-queue*") (drawn '()))
      (buffer-create buf)
      (with-stub 'agent-buf (lambda (slug) buf)
        (lambda ()
          (with-stub 'chat-view-sync! (lambda (b) (set! drawn (cons (buffer-local-value 'chat-queued b) drawn)))
            (lambda () (agent-echo-queued! "zz" "wait for me")))))
      (check-equal! drawn '(("wait for me")) "one redraw, with the message in it")
      (check-true! (string-contains? (value->string (chat-view-tree buf '() "info" '("wait for me") #f 0))
                                     "chat-queued-now:wait for me")
                   "the row sends its own message")
      (buffer-kill! buf))))

(deftest 'phone-steer-takes-the-first-in-the-queue
  "a double tap on Send steers the first queued message; a row's Send now steers that row"
  (lambda ()
    (let ((buf "*zz-phone-steer*") (calls '()) (status 'running) (steering #t))
      (buffer-create buf)
      (with-current-buffer buf (lambda () (set-mode! "chat-mode")))
      (with-stub 'agent-slug-of (lambda (b) "zz-steer")
        (lambda ()
          (with-stub 'agent-info (lambda (s) (list 'status status 'steering steering 'ending #f 'queued 2))
            (lambda ()
              (with-stub 'agent-promote! (lambda (s text) (set! calls (cons (list 'promote text) calls)) #t)
                (lambda ()
                  (with-stub 'agent-steer! (lambda (s) (set! calls (cons 'steer calls)) #t)
                    (lambda ()
                      (check-false! (phone-steer! buf) "nothing waits: nothing steers")
                      (buffer-set-local! buf 'chat-queued '("older" "newest"))
                      (check-true! (phone-steer! buf) "it steers")
                      (check-equal! (reverse calls) '(steer) "the first in the queue goes")
                      (check-equal! (buffer-local-value 'chat-queued buf) '("older" "newest") "and the order stays")
                      (set! calls '())
                      (run-hook-with-args-until-success 'block-click buf "chat-queued-now:newest")
                      (check-equal! (reverse calls) '((promote "newest") steer) "Send now takes its own row")
                      (check-equal! (buffer-local-value 'chat-queued buf) '("newest" "older") "and the rows say so")
                      (check-false! (chat-send-queued-now! buf "gone") "a message that left the queue stays gone")
                      (set! calls '())
                      (set! steering #f)
                      (check-false! (phone-steer! buf) "a backend that cannot steer keeps the queue")
                      (set! steering #t)
                      (set! status 'idle)
                      (check-false! (phone-steer! buf) "no running turn, no steer")
                      (check-equal! calls '() "neither touched the queue")))))))))
      (buffer-set-local! buf 'chat-queued #f)
      (buffer-kill! buf))))

(deftest 'phone-close-chat-closes-an-idle-chat-and-asks-for-a-busy-one
  "the x of a row closes the chat; the chat on show gives way to another of its group"
  (lambda ()
    (with-frame
      (lambda (frame)
        (phone-attach!)
        (let* ((g (group-record-create! "zz phone close"))
               (a (phone-group! g))
               (b (phone-new-chat!))
               (shown (lambda () (window-buffer (active-window))))
               (asked '()) (answer "Keep it"))
          (with-stub 'chat-log-save! (lambda (b) #t)
            (lambda ()
              (with-stub 'minibuffer-read (lambda (prompt cands receive . rest) (set! asked (cons prompt asked)) (receive answer))
                (lambda ()
                  (check-equal! (shown) b "the new chat is on show")
                  (buffer-set-local! b 'chat-queued '("waits"))
                  (check-false! (phone-close-chat! b) "a chat with a queued message is not closed at once")
                  (check-equal! (length asked) 1 "it asks")
                  (check-true! (buffer-known? b) "and Keep it keeps it")
                  (set! answer "Close it")
                  (phone-close-chat! b)
                  (check-false! (buffer-known? b) "Close it closes it")
                  (check-equal! (shown) a "the group's other chat is on show")
                  (check-equal! (phone-close-chat! a) a "an idle chat closes with one tap")
                  (check-equal! (length asked) 2 "and asks nothing")
                  (check-false! (buffer-known? a) "it is gone")
                  (check-true! (chat-buffer? (shown)) "a new chat takes the last one's place")
                  (check-false! (phone-close-chat! "*zz-phone-never*") "no such chat")))))
          (let ((left (shown)))
            (group-dissolve! g)
            (buffer-kill! left)))))))

(deftest 'phone-chats-has-the-starred-ones-first
  "a starred chat leads its part of the list, whatever was used last"
  (lambda ()
    (with-frame
      (lambda (frame)
        (phone-attach!)
        (let* ((g (group-record-create! "zz phone stars"))
               (a (phone-group! g))
               (b (phone-new-chat!))
               (names (lambda () (map car (cadr (car (phone-chats "" b)))))))
          (with-stub 'chat-log-save! (lambda (b) #t)
            (lambda ()
              (phone-show! b)
              (phone-star! a #t)
              (check-equal! (names) (list a b) "the star leads, though the other was used last")
              (phone-star! a #f)
              (phone-star! b #t)
              (check-equal! (names) (list b a) "and it moves with the star")))
          (group-dissolve! g)
          (for-each buffer-kill! (list a b)))))))
