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
          (check-equal! (cadr (assoc buf (phone-chats "" #f))) (string-append "★ " buf) "and the phone's list")
          (check-false! (phone-star! buf #f) "the next tap takes it away")
          (check-false! (chat-starred? buf) "everywhere")
          (check-equal! (cadr (assoc buf (phone-chats "" #f))) buf "the list too")))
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

(deftest 'phone-show-refuses-a-killed-buffer
  "a tap on a buffer that was killed shows nothing"
  (lambda ()
    (check-false! (phone-show! "*zz-phone-never*") "no such buffer")))
