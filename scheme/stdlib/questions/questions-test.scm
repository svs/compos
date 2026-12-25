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

              ;; answering dismisses the visible detail page and unwinds the window
              (check-equal! (questions-answer! id "Send") "its chat has it" "answered")
              (check-false! (equal? (window-buffer win) page) "answered page is dismissed from window")
              (check-false! (buffer-known? page) "answered page buffer is killed")
              ;; reopening the answered question shows Your answer with no action buttons
              (let ((reopened (questions--page! (questions-get id))))
                (check-contains! (buffer-text reopened) "Your answer" "answered page shows Your answer")
                (check-contains! (buffer-text reopened) "Send" "answered page shows the recorded answer")
                (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks reopened)) "questions-answer") "answered page has no Other button")
                (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks reopened)) "questions-your-choice") "answered page has no Your choice button")))
            (lambda ()
              (set! *questions-sending* (alist-delete *questions-sending* id))
              (when (and saved-buf (buffer-known? saved-buf)) (window-set-buffer! win saved-buf))
              (when (buffer-known? page) (buffer-kill! page)))))))))

(deftest 'questions-blocked-detail-page-updates-on-answer
  "a blocked task question page dismisses when answered and keeps its answered record when kept"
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
              (questions-answer! id "Your choice" #t)
              (check-contains! (buffer-text page) "Your answer" "blocked question page shows Your answer when kept")
              (check-contains! (buffer-text page) "Your choice" "blocked question page shows the answer")
              (check-false! (string-contains? (format "~s" (buffer-local-value 'render-blocks page)) "questions-answer") "blocked question page hides buttons")
              (questions--dismiss-page! id)
              (check-false! (equal? (window-buffer win) page) "dismissed from window")
              (check-false! (buffer-known? page) "dismissed buffer is killed"))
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

(deftest 'questions-show-never-opens-asleep-chat
  "previewing a question page never loads or scans for its asking chat"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((calls 0)
               (id (t--questions-ask g 'line "42"))
               (q (questions-get id))
               (page (questions--page id))
               (win (active-window))
               (saved-buf (window-buffer win)))
          (unwind-protect
            (lambda ()
              (with-stubs (list (list 'questions--chat-buffer (lambda (_q) (set! calls (+ calls 1)) #f)))
                (lambda ()
                  (questions-show! q)))
              (check-equal! calls 0 "questions-show! never calls questions--chat-buffer")
              (check-true! (buffer-known? page) "question page was created")
              (check-contains! (buffer-text page) "zz send it?" "question page rendered"))
            (lambda ()
              (when (and saved-buf (buffer-known? saved-buf)) (window-set-buffer! win saved-buf))
              (when (buffer-known? page) (buffer-kill! page)))))))))

(deftest 'questions-redraw-defers-hidden-detail-pages
  "questions--redraw! defers rendering hidden detail pages via buffer-when-shown! instead of rendering them eagerly"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id (t--questions-ask g))
               (q (questions-get id))
               (page (questions--page! q))
               (renders 0))
          (unwind-protect
            (lambda ()
              (with-stubs (list (list 'questions--render! (lambda (_b _q) (set! renders (+ renders 1)))))
                (lambda ()
                  (questions--redraw!)))
              (check-equal! renders 0 "hidden detail page is not rendered eagerly on redraw")
              (check-true! (pair? (assoc 'questions-page (or (buffer-local-value 'shown-thunks page) '())))
                           "hidden detail page registered a deferred shown thunk"))
            (lambda ()
              (when (buffer-known? page) (buffer-kill! page)))))))))

(deftest 'questions-impact-roundtrips-sorts-and-renders
  "impact values round-trip, order high before medium before low, and show on the detail page"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((id-low (questions-ask! "zz minor question?"
                         (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact 'low
                               'suggest "Pick A." 'options '(("A" "a") ("B" "b")))))
               (id-med (questions-ask! "zz normal question?"
                         (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "medium"
                               'suggest "Pick M.")))
               (id-high (questions-ask! "zz critical question?"
                          (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "HIGH"
                                'suggest "Pick H.")))
               (q-low (questions-get id-low))
               (q-med (questions-get id-med))
               (q-high (questions-get id-high))
               (ids (filter (lambda (x) (member x (list id-low id-med id-high)))
                            (map (lambda (q) (plist-get q 'id)) (questions-open))))
               (page-low (questions--page! q-low))
               (page-high (questions--page! q-high)))
          (unwind-protect
            (lambda ()
              (check-equal! (plist-get q-low 'impact) "low" "low impact normalized")
              (check-equal! (plist-get q-med 'impact) "medium" "medium impact normalized")
              (check-equal! (plist-get q-high 'impact) "high" "high impact normalized")
              (check-true! (string? (plist-get q-low 'auto-at)) "low impact gets auto-at timestamp")
              (check-false! (plist-get q-med 'auto-at) "medium impact gets no auto-at")
              (check-false! (plist-get q-high 'auto-at) "high impact gets no auto-at")
              (check-equal! ids (list id-high id-med id-low) "high sorts before medium before low")
              (let ((low-blks (format "~s" (buffer-local-value 'render-blocks page-low)))
                    (high-blks (format "~s" (buffer-local-value 'render-blocks page-high))))
                (check-contains! low-blks "low impact" "low page meta shows impact")
                (check-contains! low-blks "auto-proceeds at" "low page meta shows auto time")
                (check-contains! high-blks "high impact" "high page meta shows impact")))
            (lambda ()
              (when (buffer-known? page-low) (buffer-kill! page-low))
              (when (buffer-known? page-high) (buffer-kill! page-high)))))))))

(deftest 'questions-low-impact-auto-proceeds-after-wait
  "low-impact questions stay open before auto-at, then auto-proceed with their suggested action; medium/high and no-suggestion questions never auto-proceed"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((past (format-time (- (current-time) 60) "%Y-%m-%d %H:%M:%S"))
               (future (format-time (+ (current-time) 3600) "%Y-%m-%d %H:%M:%S"))
               (id-due (questions-ask! "zz low due?"
                         (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "low"
                               'auto-at past 'suggest "Use the default."
                               'options '(("Default" "uses default") ("Custom" "custom")))))
               (id-wait (questions-ask! "zz low waiting?"
                          (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "low"
                                'auto-at future 'suggest "Wait first.")))
               (id-high (questions-ask! "zz high due?"
                          (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "high"
                                'auto-at past 'suggest "Do not auto.")))
               (id-none (questions-ask! "zz low no suggestion?"
                          (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "low"
                                'auto-at past)))
               (acted '()))
          (with-stubs (list (list 'task-spawn (lambda (fn) (fn))))
            (lambda ()
              (set! acted (questions-sweep-low-impact!))))
          (check-equal! acted (list id-due) "only elapsed low-impact question with suggestion auto-proceeded")
          (check-false! (find (lambda (q) (equal? (plist-get q 'id) id-due)) (questions-open)) "auto-proceeded question left open list")
          (let ((done (questions-get id-due)))
            (check-false! (plist-get done 'open) "marked closed")
            (check-contains! (plist-get done 'answer) "Use the default." "answered with suggested action")
            (check-contains! (plist-get done 'answer) "auto, low impact" "marked as auto low-impact"))
          (check-equal! (length t--questions-woken) 1 "woke asking chat once")
          (check-contains! (cadr (car t--questions-woken)) "Use the default." "chat got suggested action")
          (check-true! (and (find (lambda (q) (equal? (plist-get q 'id) id-wait)) (questions-open)) #t) "future low-impact stays open")
          (check-true! (and (find (lambda (q) (equal? (plist-get q 'id) id-high)) (questions-open)) #t) "high-impact never auto-proceeds")
          (check-true! (and (find (lambda (q) (equal? (plist-get q 'id) id-none)) (questions-open)) #t) "low-impact without suggestion or options stays open"))))))

(deftest 'questions-low-impact-uses-first-option-when-no-suggest
  "when a low-impact question has options but no suggest text, auto-proceed uses the first option"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let* ((past (format-time (- (current-time) 60) "%Y-%m-%d %H:%M:%S"))
               (id (questions-ask! "zz low opt only?"
                     (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "low"
                           'auto-at past 'options '(("Ship it" "goes out") ("Hold" "stays"))))))
          (with-stubs (list (list 'task-spawn (lambda (fn) (fn))))
            (lambda () (questions-sweep-low-impact!)))
          (check-contains! (plist-get (questions-get id) 'answer) "Ship it" "used first option label"))))))

(deftest 'questions-low-impact-default-wait-is-four-hours
  "low-impact auto-proceed defaults to 4 hours (240 minutes)"
  (lambda ()
    (check-equal! questions-low-impact-wait-minutes 240 "default wait is 240 minutes")))

(deftest 'questions-mode-injects-impact-context-and-prompt
  "mode-questions-impact! injects deciding context across mode inheritance and chat-facets into chat prompts"
  (lambda ()
    (let ((buf (test-buffer! "zz-q-impact-chat" "")))
      (unwind-protect
        (lambda ()
          (define-mode "zz-q-impact-parent-mode" (lambda () #t))
          (define-mode "zz-q-impact-child-mode" (lambda () #t))
          (mode-put! "zz-q-impact-child-mode" 'parent "zz-q-impact-parent-mode")
          (define-mode "zz-q-impact-facet-mode" (lambda () #t))
          (with-current-buffer buf (lambda () (set-mode! "zz-q-impact-child-mode")))
          (buffer-set-local! buf 'chat-facets '("zz-q-impact-facet-mode"))
          (mode-questions-impact! "zz-q-impact-parent-mode" "Parent rule: external sends are high impact.")
          (mode-questions-impact! "zz-q-impact-child-mode" (lambda (b) (string-append "Child rule for " b ".")))
          (mode-questions-impact! "zz-q-impact-facet-mode" "Facet rule: drafts are low impact.")
          (let ((ctx (questions-impact-context buf)))
            (check-contains! ctx "Parent rule: external sends are high impact." "inherits parent mode context")
            (check-contains! ctx "Child rule for zz-q-impact-chat." "calls function mode context with buffer")
            (check-contains! ctx "Facet rule: drafts are low impact." "includes chat-facets context"))
          (with-stubs (list (list 'chat-buffer? (lambda (b) (equal? b buf))))
            (lambda ()
              (questions--sync-impact-prompt! buf)
              (let ((part (assoc "questions-impact" (or (buffer-local-value 'prompt-parts buf) '()))))
                (check-true! (pair? part) "sets questions-impact prompt part")
                (check-contains! (cadr part) "Parent rule:" "prompt part carries mode guidance"))
              (mode-questions-impact! "zz-q-impact-parent-mode" #f)
              (mode-questions-impact! "zz-q-impact-child-mode" #f)
              (mode-questions-impact! "zz-q-impact-facet-mode" #f)
              (questions--sync-impact-prompt! buf)
              (let ((base-part (assoc "questions-impact" (or (buffer-local-value 'prompt-parts buf) '()))))
                (check-true! (pair? base-part) "falls back to default non-mode impact prompt")
                (check-contains! (cadr base-part) "Waits 4 hours" "default prompt explains 4-hour low-impact wait")
                (check-false! (string-contains? (cadr base-part) "Parent rule:") "cleared mode rules are gone")))))
        (lambda ()
          (mode-questions-impact! "zz-q-impact-parent-mode" #f)
          (mode-questions-impact! "zz-q-impact-child-mode" #f)
          (mode-questions-impact! "zz-q-impact-facet-mode" #f)
          (when (buffer-known? buf) (buffer-kill! buf)))))))

(deftest 'questions-impact-functions-escalate-and-add-context
  "questions-impact-functions hooks can escalate low to high (blocking auto-at) and attach facts and reason, without downgrading high"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let ((hook (lambda (q props)
                      (cond ((pair? (plist-get props 'whatsapp))
                             (list 'impact "high" 'reason "External WhatsApp recipient" 'facts '("Reaches an external contact.")))
                            (else "low")))))
          (unwind-protect
            (lambda ()
              (add-hook! 'questions-impact-functions hook)
              (let* ((id-esc (questions-ask! "zz send wa?"
                               (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "low"
                                     'suggest "Send it." 'whatsapp '("123@s.whatsapp.net Sam"))))
                     (q-esc (questions-get id-esc))
                     (id-hi (questions-ask! "zz keep high?"
                              (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "high"
                                    'suggest "Wait.")))
                     (q-hi (questions-get id-hi)))
                (check-equal! (plist-get q-esc 'impact) "high" "hook escalated low to high")
                (check-false! (plist-get q-esc 'auto-at) "escalated high question has no auto-at")
                (check-equal! (plist-get q-esc 'impact-note) "External WhatsApp recipient" "hook reason saved as impact-note")
                (check-true! (and (member "Reaches an external contact." (plist-get q-esc 'facts)) #t) "hook facts attached")
                (check-equal! (plist-get q-hi 'impact) "high" "hook returning low never downgrades high")))
            (lambda ()
              (remove-hook! 'questions-impact-functions hook))))))))

(deftest 'questions-and-chats-inherit-source-mode-without-chat-setup
  "a source mode like ats-candidate needs no mode-chat-setup! declaration for chats and questions to inherit its modes, prompt, and impact rules"
  (lambda ()
    (t--questions-in-group
      (lambda (g)
        (let ((src (test-buffer! "zz-ats-cand" "Candidate: Priya")))
          (let ((chat (test-buffer! "zz-ats-chat" "")))
            (unwind-protect
              (lambda ()
                (define-mode "zz-ats-candidate-mode" (lambda () #t))
                (with-current-buffer src (lambda () (set-mode! "zz-ats-candidate-mode")))
                (buffer-relate! chat 'companion src)
                (mode-questions-impact! "zz-ats-candidate-mode" "Candidate outreach is always high impact.")
                (mode-questions-impact-rule! "zz-ats-candidate-mode"
                  (lambda (_q _props) (list 'impact "high" 'reason "ATS candidate protection")))
                (with-stubs (list (list 'chat-buffer? (lambda (b) (equal? b chat))))
                  (lambda ()
                    (chat-take-modes! chat src)
                    (check-true! (and (member "zz-ats-candidate-mode" (buffer-local-value 'chat-source-modes chat)) #t)
                                 "chat-take-modes! records source mode even without mode-chat-setup!")
                    (let ((part (assoc "questions-impact" (or (buffer-local-value 'prompt-parts chat) '()))))
                      (check-true! (pair? part) "chat got questions-impact prompt from source mode")
                      (check-contains! (cadr part) "Candidate outreach is always high impact." "source mode impact guidance injected")
                      (check-contains! (cadr part) "Waits 4 hours" "default rubric included too"))
                    (with-current-buffer chat
                      (lambda ()
                        (let* ((id (questions-ask! "zz email candidate?"
                                     (list 'group g 'chat "chat:zz:1" 'by "agent:zz" 'impact "low" 'suggest "Send email.")))
                               (q (questions-get id)))
                          (check-equal! (plist-get q 'source) src "question records companion source buffer")
                          (check-equal! (plist-get q 'impact) "high" "source mode rule escalated low to high")
                          (check-false! (plist-get q 'auto-at) "escalated question has no auto-at")
                          (check-equal! (plist-get q 'impact-note) "ATS candidate protection" "source mode reason recorded")))))))
              (lambda ()
                (mode-questions-impact! "zz-ats-candidate-mode" #f)
                (mode-questions-impact-rule! "zz-ats-candidate-mode" #f)
                (when (buffer-known? chat) (buffer-kill! chat))
                (when (buffer-known? src) (buffer-kill! src))))))))))
