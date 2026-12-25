;;; questions-test.scm --- a question is kept with its answer, and the chat that asked gets it.

(domain! 'testing)
(effects! '(read write))

(define t--questions-notices '())
(define t--questions-woken '())

(define (t--questions-in-group fn)
  ;; FN gets a fresh group; no notice shows and no chat wakes
  (set! t--questions-notices '())
  (set! t--questions-woken '())
  (with-fresh-group "zz-questions"
    (lambda (g)
      (with-stubs (list (list 'notify! (lambda (source title &optional body props)
                                         (set! t--questions-notices (cons (list source title props) t--questions-notices)) 1))
                        (list 'questions--chat-buffer (lambda (q) (plist-get q 'chat)))
                        (list 'agent-wake! (lambda (b source text) (set! t--questions-woken (cons (list b text) t--questions-woken)) #t)))
        ;; the tasks go with the group: a deleted group's folder is still read
        (lambda ()
          (unwind-protect
            (lambda () (fn g))
            (lambda ()
              (for-each (lambda (t) (when (equal? (plist-get t 'group) g) (todo--write-span! (todo-get (plist-get t 'id)) #f)))
                        (todo-list '(all #t))))))))))

(define (t--questions-ask g &rest more)
  (questions-ask! "zz send it?"
    (append more (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'suggest "Send it."
                       'options '(("Send" "It goes out.") ("Leave" "Nothing is sent."))
                       'facts '("You promised it.")))))

(deftest 'questions-ask-keeps-the-context-and-shows-one-notice
  "a filed question reads back whole, and asking it again replaces its context"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (t--questions-ask g)) (q (questions-get id)))
          (check-equal! (plist-get q 'options) '(("Send" "It goes out.") ("Leave" "Nothing is sent.")) "the options and what each does")
          (check-equal! (plist-get q 'suggest) "Send it." "the suggestion")
          (check-equal! (plist-get q 'facts) '("You promised it.") "the facts")
          (check-equal! (plist-get q 'chat) "chat:zz:1" "who asked")
          (check-false! (plist-get (plist-get q 'todo) 'assignee) "no assignee: closing it never archives the chat that asked")
          (check-equal! (length t--questions-notices) 1 "one notice")
          (check-equal! (plist-get (caddr (car t--questions-notices)) 'question) id "which opens the question")
          (check-equal! (t--questions-ask g 'due "2030-01-01") id "the same question is the same todo")
          (check-equal! (plist-get (questions-get id) 'due) "2030-01-01" "with its new context")
          (check-equal! (length t--questions-notices) 1 "and no second notice"))))))

(deftest 'questions-answer-is-kept-and-reaches-the-chat-and-the-task
  "the answer stays with the question, goes on its tasks, and wakes the chat that asked"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((task (todo-create "zz task" (list 'group g))) (id (t--questions-ask g 'todos (list task))))
          (check-equal! (questions-answer! id "Send") "its chat has it" "the chat was woken")
          (check-equal! (car (car t--questions-woken)) "chat:zz:1" "the one that asked")
          (check-contains! (cadr (car t--questions-woken)) "Answer: Send" "with the answer")
          (check-false! (find (lambda (q) (equal? (plist-get q 'id) id)) (questions-open)) "no longer open")
          (let ((q (find (lambda (q) (equal? (plist-get q 'id) id)) (questions-answered))))
            (check-equal! (plist-get q 'answer) "Send" "kept with the answer")
            (check-equal! (length (plist-get q 'options)) 2 "and its options"))
          (check-contains! (plist-get (todo-get task) 'notes) "Send" "the task holds the answer")
          (check-equal! (questions-answer! id "Leave") "that question is already closed" "answered once"))))))

(deftest 'questions-shows-a-blocked-task-until-it-is-answered
  "todo-block is a question too; the answer takes the task back to todo"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let ((id (todo-create "zz blocked" (list 'group g 'state "doing"))))
          (todo-block id "zz which checkout?" "agent:zz")
          (check-equal! (plist-get (questions-get id) 'question) "zz which checkout?" "the question, without its heading")
          (check-equal! (length t--questions-notices) 1 "it shows in the corner")
          (questions-answer! id "the main one")
          (check-equal! (plist-get (todo-get id) 'state) "todo" "the task can move again")
          (check-contains! (plist-get (todo-get id) 'notes) "the main one" "and holds the answer"))))))

(deftest 'questions-log-takes-no-turn-lines
  "a chat's status lines stay out of the log of a question, even one that names the chat as assignee"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let ((id (t--questions-ask g)))
          (todo-update id (list 'assignee "chat:zz:1" 'by "agent:zz"))
          (with-stubs (list (list 'chat-stable-id! (lambda (b) "chat:zz:1")))
            (lambda () (todo--turn-log! "chat:zz:1" 'working "zz unrelated work")))
          (check-false! (any (lambda (l) (string-contains? l "zz unrelated work")) (plist-get (todo-get id) 'log)) "not logged"))))))

(deftest 'questions-verbs-are-on-both-maps
  "every verb and every digit is bound on the list and on the page"
  (lambda ()
    (for-each (lambda (m)
                (for-each (lambda (k) (check-equal! (keymap-lookup (mode-keymap m) (car k)) (cadr k) (string-append m " " (car k))))
                          (questions--key-table)))
              (list *questions-mode* *questions-detail-mode*))))

(deftest 'questions-visit-notice-never-adds-sidebar-column
  "clicking a question notification opens the question page in an existing pane without popping open the sidebar as an extra column"
  (lambda ()
    (with-fresh-group "zz-q-notice-col"
      (lambda (gid)
        (let* ((saved-refs sidebar-buffers)
               (a (test-buffer! "zz-qn-a" "a"))
               (b (test-buffer! "zz-qn-b" "b"))
               (c (test-buffer! "zz-qn-c" "c"))
               (qid (questions-ask! "Ship now?" (list 'group gid 'options '(("Yes" "ship") ("No" "hold"))))))
          (unwind-protect
            (lambda ()
              (for-each (lambda (x) (buffer-add-group! x gid)) (list a b c))
              (set! sidebar-buffers (cons "^\\*questions\\*$" sidebar-buffers))
              (switch-to-group! gid)
              (panes-apply! (panes-default-layout (list a b c) panes--buffer-mode))
              (when (sidebar-window) (sidebar-close!))
              (check-equal! (length (window-list)) 3 "starts with 3 columns and no sidebar")
              (questions-visit! qid)
              (check-equal! (length (window-list)) 3 "notification click adds no column")
              (check-false! (sidebar-window) "sidebar did not pop open")
              (check-equal! (window-buffer (active-window)) (string-append "*questions:" qid "*")
                            "focus is on the question page"))
            (lambda ()
              (set! sidebar-buffers saved-refs)
              (when (sidebar-window) (sidebar-close!))
              (let ((pg (string-append "*questions:" qid "*")))
                (when (buffer-known? pg) (buffer-kill! pg)))
              (ignore-errors (lambda () (notifications-resolve! (questions--page qid)) (questions--close! qid "test over")))
              (for-each (lambda (x) (when (buffer-known? x) (buffer-kill! x))) (list a b c)))))))))

(deftest 'questions-prompts-anchor-to-their-window
  "answering or dropping from a questions buffer anchors the prompt in that window; a corner notice stays on the frame"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (t--questions-ask g))
               (q (questions-get id))
               (win (active-window))
               (buf (window-buffer win)))
          (unwind-protect
            (lambda ()
              (questions--send! q #f #f #t)
              (check-equal! (plist-get (minibuffer-state) 'anchor) win "questions buffer answer anchors to active window")
              (check-equal! (minibuffer-shape) "window" "its shape is window")
              (minibuffer-cancel!)

              (questions--chat-click buf (string-append "chat-question:answer:" id))
              (check-equal! (plist-get (minibuffer-state) 'anchor) win "chat card Other... anchors to that chat window")
              (minibuffer-cancel!)

              (questions--send! q #f #t #f)
              (check-false! (plist-get (minibuffer-state) 'anchor) "corner notice answer stays on the frame")
              (minibuffer-cancel!))
            (lambda ()
              (when (minibuffer-active?) (minibuffer-cancel!)))))))))

(deftest 'questions-page-answer-buttons-are-clickable
  "clicking an option button or Other on a question page runs its answer command in that window"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (t--questions-ask g))
               (q (questions-get id))
               (page (questions--page! q))
               (win (active-window)))
          (unwind-protect
            (lambda ()
              (window-set-buffer! win page)
              (check-true! (block-click-dispatch! page "questions-pick-1") "option 1 button click handled")
              (check-equal! (minibuffer-input) "Send" "option 1 button prefills option label")
              (check-equal! (plist-get (minibuffer-state) 'anchor) win "option 1 prompt anchors in the question window")
              (minibuffer-cancel!)
              (check-true! (block-click-dispatch! page "questions-your-choice") "Your choice button click handled")
              (check-equal! (minibuffer-input) "Your choice" "Your choice button prefills Your choice")
              (check-equal! (plist-get (minibuffer-state) 'anchor) win "Your choice prompt anchors in the question window")
              (minibuffer-cancel!)
              (check-true! (block-click-dispatch! page "questions-answer") "Other button click handled")
              (check-equal! (minibuffer-input) "" "Other button opens empty prompt")
              (check-equal! (plist-get (minibuffer-state) 'anchor) win "Other prompt anchors in the question window")
              (minibuffer-cancel!))
            (lambda ()
              (when (minibuffer-active?) (minibuffer-cancel!))
              (when (buffer-known? page) (buffer-kill! page)))))))))

(deftest 'questions-detail-page-updates-on-answer
  "an open question detail page redraws with the answer and drops action buttons when answered, and shows sending while in flight"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (t--questions-ask g))
               (q (questions-get id))
               (page (questions--page! q))
               (win (active-window))
               (saved-buf (window-buffer win)))
          (unwind-protect
            (lambda ()
              (window-set-buffer! win page)
              (check-contains! (format "~s" (buffer-local-value 'render-blocks page)) "questions-your-choice" "open page has Your choice button")
              (check-false! (string-contains? (buffer-text page) "Your answer") "open page has no answer section")

              ;; in-flight sending state shows sending and drops buttons
              (set! *questions-sending* (alist-put *questions-sending* id "Your choice"))
              (questions--redraw!)
              (check-contains! (buffer-text page) "Your answer" "sending page shows Your answer")
              (check-contains! (buffer-text page) "Your choice" "sending page shows pending answer text")
              (check-contains! (format "~s" (buffer-local-value 'render-blocks page)) "\"sending\"" "sending page shows sending badge")
              (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks page)) "questions-answer") "sending page hides answer buttons")

              ;; failed send restores the open page
              (set! *questions-sending* (alist-delete *questions-sending* id))
              (questions--redraw!)
              (check-contains! (format "~s" (buffer-local-value 'render-blocks page)) "questions-answer" "restored open page shows buttons again")

              ;; final answer updates the visible detail page
              (check-equal! (questions-answer! id "Send") "its chat has it" "answered")
              (check-true! (buffer-known? page) "visible page stays open")
              (check-contains! (buffer-text page) "Your answer" "answered page shows Your answer")
              (check-contains! (buffer-text page) "Send" "answered page shows the recorded answer")
              (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks page)) "questions-answer") "answered page has no Other button")
              (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks page)) "questions-your-choice") "answered page has no Your choice button"))
            (lambda ()
              (set! *questions-sending* (alist-delete *questions-sending* id))
              (when (and saved-buf (buffer-known? saved-buf)) (window-set-buffer! win saved-buf))
              (when (buffer-known? page) (buffer-kill! page)))))))))

(deftest 'questions-blocked-detail-page-updates-on-answer
  "a blocked task question page updates to show the answer when answered"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (todo-create "zz blocked page" (list 'group g 'state "doing")))
               (_ (todo-block id "zz which branch?" "agent:zz"))
               (q (questions-get id))
               (page (questions--page! q))
               (win (active-window))
               (saved-buf (window-buffer win)))
          (unwind-protect
            (lambda ()
              (window-set-buffer! win page)
              (questions-answer! id "Your choice")
              (check-contains! (buffer-text page) "Your answer" "blocked question page shows Your answer")
              (check-contains! (buffer-text page) "Your choice" "blocked question page shows the answer")
              (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks page)) "questions-answer") "blocked question page hides buttons"))
            (lambda ()
              (set! *questions-recent-answers* (alist-delete *questions-recent-answers* id))
              (when (and saved-buf (buffer-known? saved-buf)) (window-set-buffer! win saved-buf))
              (when (buffer-known? page) (buffer-kill! page)))))))))

(deftest 'questions-your-choice-on-notice-and-chat-card
  "Your choice appears on notices and chat cards without duplicating an explicit Your choice option"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (t--questions-ask g))
               (notice-props (caddr (car t--questions-notices)))
               (actions (plist-get notice-props 'actions))
               (card (chat-view--filed-question (list 0 1 "filed-question" id "zz send it?" '("Send" "Leave") #f)))
               (dup-id (questions-ask! "zz already yc?"
                         (list 'group g 'chat "chat:zz:1" 'by "agent:zz"
                               'options '(("Send" "go") ("Your choice" "you pick")))))
               (dup-page (questions--page! (questions-get dup-id))))
          (unwind-protect
            (lambda ()
              (check-equal! actions '("Send" "Leave" "Your choice" "Answer…") "notice includes Your choice before Answer…")
              (check-contains! (format "~s" card) "chat-question:your-choice:" "chat card has Your choice click target")
              (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks dup-page)) "questions-your-choice")
                            "no duplicate Your choice button when already in options"))
            (lambda ()
              (when (buffer-known? dup-page) (buffer-kill! dup-page)))))))))
