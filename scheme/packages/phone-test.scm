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

(deftest 'phone-show-refuses-a-killed-buffer
  "a tap on a buffer that was killed shows nothing"
  (lambda ()
    (check-false! (phone-show! "*zz-phone-never*") "no such buffer")))
