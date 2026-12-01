;;; todo-test.scm --- the todo list's policy.

(domain! 'testing)
(effects! '(read write))

(deftest 'todo-chat-event-redraws-only-when-the-card-changes
  "a second event that leaves the chat-status row the same asks for no redraw"
  (lambda ()
    (let ((topic (string-append "chat:todo-test-" (number->string (current-time)))))
      (check-equal! (todo--chat-changed? topic) #t "the first event changes the card")
      (check-equal! (todo--chat-changed? topic) #f "the same row changes nothing")
      (set! *todo-chat-sigs* (filter (lambda (s) (not (equal? (car s) topic))) *todo-chat-sigs*)))))


;; the files a pattern names: file-glob walks, todo-skip-directories decides
(deftest 'todo-glob-reaches-any-depth-and-skips-the-named-folders
  "** finds a todos.md at each depth, and enters no skipped folder and no dot folder"
  (lambda ()
    (let ((root (string-append "/tmp/zz-todo-glob-" (number->string (current-time))
                               "-" (number->string (random 100000)))))
      (for-each (lambda (d)
                  (make-directory! (string-append root d))
                  (write-file! (string-append root d "/todos.md") "# zz\n"))
                '("/a" "/a/b" "/node_modules" "/a/.hidden"))
      (write-file! (string-append root "/a/notes.md") "zz\n")
      (check-equal! (todo--glob (string-append root "/**/todos.md"))
                    (list (string-append root "/a/todos.md") (string-append root "/a/b/todos.md"))
                    "the two files outside the skipped folders, the shallow one first")
      (check-equal! (todo--glob (string-append root "/*/*.md"))
                    (list (string-append root "/a/notes.md") (string-append root "/a/todos.md")
                          (string-append root "/node_modules/todos.md"))
                    "* stays in one name and skips nothing by name")
      (check-equal! (todo--glob (string-append root "/none/**/todos.md")) '()
                    "a folder that is not there names no file"))))

(deftest 'todo-directories-default-follows-the-compos-home
  "a daemon with a home of its own finds, imports and keeps its todos in that home, not in ~/.compos"
  (lambda ()
    (check-equal! (plist-get (cadr (assoc 'todo-directories *custom-vars*)) 'default)
                  (list (string-append (compos-home) "/**/todos.todo") (string-append (compos-home) "/**/todos.md")
                        (string-append (compos-home) "/**/todos.morg"))
                  "the default is the home of this daemon")
    (check-equal! (plist-get (cadr (assoc 'todo-database *custom-vars*)) 'default)
                  (string-append (compos-home) "/todos.db")
                  "the database is in the home of this daemon")
    (with-stubs (list (list 'compos-home (lambda () "/tmp/zz-todo-home")))
      (lambda ()
        (check-equal! (todo--home-directories) '("/tmp/zz-todo-home/**/todos.todo" "/tmp/zz-todo-home/**/todos.md" "/tmp/zz-todo-home/**/todos.morg")
                      "the default follows a home that COMPOS_HOME names")))))

(deftest 'a-pane-page-counts-no-tasks-until-the-todo-files-are-found
  "a page that draws when its buffer wakes does not start the walk of the folders"
  (lambda ()
    (with-stubs (list (list 'todo-ready? (lambda () #f))
                      (list 'todo-list (lambda args (error "the page read the todo list"))))
      (lambda () (check-equal! (pane-home--review-count) 0 "0 and no read of the list")))
    (with-stubs (list (list 'todo-ready? (lambda () #t))
                      (list 'frame-group (lambda () #f))
                      (list 'todo-list (lambda args '((id "zz-1") (id "zz-2")))))
      (lambda () (check-equal! (pane-home--review-count) 2 "the count, once the files are found")))))

;; todo-assign-chat!: a new chat shows nowhere until asked, is the calling
;; agent's subagent, and a kept chat gives way when its backend is gone or
;; its connector is not the group's now.

(define t--todo-runs 0)

(define (t--todo-db fn)
  ;; FN runs against a scratch todo database of its own, and no todo file:
  ;; two runs in one second must not share one
  (set! t--todo-runs (+ t--todo-runs 1))
  (let* ((old-db todo-database)
         (old-dirs todo-directories)
         (dir (string-append "/tmp/zz-todo-test-" (number->string (current-time))
                             "-" (number->string t--todo-runs))))
    (make-directory! dir)
    (unwind-protect
      (lambda ()
        (set! todo-database (string-append dir "/todos.db"))
        (set! todo-directories (list (string-append dir "/**/todos.todo")))
        (todo--db)
        (fn dir))
      (lambda ()
        (set! todo-database old-db)
        (set! todo-directories old-dirs)
        (todo--db)
        (shell-command->string (string-append "rm -rf '" dir "'") "/tmp")))))

(define (t--todo-in-group fn)
  ;; FN gets a fresh group and a task filed in it, in a scratch database
  (t--todo-db
    (lambda (dir)
      (with-fresh-group "zz-todo-assign"
        (lambda (g) (fn g (todo-create "zz assigned task" (list 'group g 'project "zz"))))))))

(define (t--todo-assign id g &optional status)
  ;; the brief starts no backend; it names the chat's slug as a start would
  (with-stubs (list (list 'agent-continue!
                          (lambda (c text) (buffer-set-local! c 'agent-slug (string-append "zz-slug-" c))))
                    (list 'agent-status (lambda (slug) (or status 'idle))))
    (lambda () (todo-assign-chat! id g))))

(deftest 'a-task-is-a-row-of-the-todo-database
  "a task is one row, with its group and project; a new group changes the row, and no todo file is written"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let ((t (todo-get id))
              (row (lambda () (car (db-rows (db-query (todo--db) "SELECT grp, project, state FROM tasks WHERE id = ?1" (list id)))))))
          (check-equal! (plist-get t 'group) g "the task names its group")
          (check-equal! (plist-get t 'project) "zz" "and its project")
          (check-false! (plist-get t 'file) "and no file")
          (check-equal! (row) (list g "zz" "inbox") "the row's columns follow the task")
          (check-false! (file-exists? (todo--group-file g)) "no todos.todo is written")
          (with-fresh-group "zz-todo-other"
            (lambda (g2)
              (todo-update id (list 'group g2 'state "todo"))
              (check-equal! (plist-get (todo-get id) 'group) g2 "the task moves to the new group")
              (check-equal! (row) (list g2 "zz" "todo") "in the same row")
              (check-equal! (db-value (db-query (todo--db) "SELECT count(*) FROM tasks")) 1 "one row still"))))))))

(deftest 'todo-a-sub-task-result-lands-on-the-task-and-its-parent
  "the task is the record: a review summary is the sub-task's status and goes to the parent's log"
  (lambda ()
    (t--todo-in-group
      (lambda (g parent)
        (let ((sub (todo-create "zz sub-task" (list 'group g 'project "zz" 'parent parent 'state "doing"))))
          (todo-review sub "zz measured 3 rounds\nmore detail" "agent:zz")
          (check-equal! (plist-get (todo-get sub) 'status) "zz measured 3 rounds\nmore detail"
                        "the summary is the sub-task's status, both lines, read back from the file")
          (todo-review sub "" "agent:zz")
          (check-equal! (plist-get (todo-get sub) 'status) "zz measured 3 rounds\nmore detail"
                        "a blank summary keeps the status")
          (check-true! (any (lambda (l) (string-contains? l (string-append "sub-task " sub " zz sub-task -> review: zz measured 3 rounds")))
                            (plist-get (todo-get parent) 'log))
                       "the parent's log names the sub-task, its state and the summary's first line")
          (todo-log sub "zz progress" "agent:zz")
          (check-equal! (length (filter (lambda (l) (string-contains? l "sub-task ")) (plist-get (todo-get parent) 'log))) 1
                        "progress without a state change stays on the sub-task"))))))

(deftest 'todo-block-holds-a-question-for-the-user
  "blocked: the question is the status, the task sorts first and shows on its own tab, and the user's answer takes it back to todo"
  (lambda ()
    (t--todo-in-group
      (lambda (g parent)
        (let ((sub (todo-create "zz blocked" (list 'group g 'project "zz" 'parent parent 'state "doing"))))
          (todo-block sub "zz which checkout?" "agent:zz")
          (let ((t (todo-get sub)))
            (check-equal! (plist-get t 'state) "blocked" "todo-block parks it as blocked")
            (check-equal! (plist-get t 'status) "Blocked on your answer: zz which checkout?" "the question is the status"))
          (check-true! (todo-can-move? "review" "blocked") "review may go to blocked")
          (check-true! (not (todo-can-move? "blocked" "review")) "blocked goes out only to todo, doing, waiting, done or cancelled")
          (check-true! (not (todo-can-move? "inbox" "blocked")) "an inbox task is not blocked yet")
          (check-equal! (plist-get (car (todo-list (list 'project "zz"))) 'id) sub "a blocked task sorts first")
          (check-true! (assoc "blocked" *todo-views*) "blocked has its own status tab")
          (check-true! (any (lambda (l) (string-contains? l (string-append "sub-task " sub " zz blocked -> blocked")))
                            (plist-get (todo-get parent) 'log))
                       "the parent hears the task is blocked")
          (todo-update sub (list 'state "todo" 'by todo-user))
          (check-equal! (plist-get (todo-get sub) 'state) "todo" "the answer takes it back to todo"))))))

(deftest 'todo-handover-archives-the-chat-and-a-new-one-takes-the-task
  "the old chat goes, a new chat is the assignee, and the task no longer names the old one"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let* ((old (t--todo-assign id g))
               (old-ref (chat-stable-id! old))
               (new (with-stubs (list (list 'agent-continue!
                                            (lambda (c text) (buffer-set-local! c 'agent-slug (string-append "zz-slug-" c))))
                                      (list 'agent-status (lambda (slug) 'idle))
                                      ;; the test chat runs no agent to stop
                                      (list 'agents-kill-runtime! (lambda (c) #f)))
                      (lambda () (todo-handover! id "agent:zz"))))
               (t (todo-get id)))
          ;; the new chat takes the task's title, so it may reuse the old name: compare ids
          (check-true! (and (string? new) (buffer-exists? new) (not (equal? (chat-stable-id! new) old-ref)))
                       "a new chat took the task")
          (check-false! (find (lambda (b) (equal? (buffer-local-value 'chat-id b) old-ref)) (buffer-list))
                        "the old chat is archived")
          (check-equal! (plist-get t 'assignee) (chat-stable-id! new) "the task names the new chat")
          (check-false! (member old-ref (or (plist-get t 'chats) '())) "the old chat is off the task")
          (check-true! (any (lambda (l) (string-contains? l (string-append "handed over: " old-ref))) (plist-get t 'log))
                       "the log says who handed over")
          (buffer-kill! new))))))

(deftest 'todo-handover-of-a-running-chat-waits-for-its-turn-end
  "a chat that hands over its own task finishes its turn first"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let* ((old (t--todo-assign id g))
               (said (with-stubs (list (list 'agent-status (lambda (slug) 'running)))
                       (lambda () (todo-handover! id "agent:zz")))))
          (check-true! (string? said) "it answers a note, not a chat")
          (check-true! (buffer-exists? old) "the chat stays until its turn ends")
          (check-equal! (buffer-local-value 'todo-handover old) (list id "agent:zz") "the handover waits on the chat")
          (buffer-kill! old))))))

(deftest 'todo-assign-chat-shows-the-new-chat-in-no-window
  "the chat starts quiet, in no frame of its group or another, until someone shows it"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let ((chat (t--todo-assign id g)))
          (check-equal! (buffer-group chat) g "the chat is in the task's group")
          (check-true! (buffer-context-only? chat) "panes leaves it out until a show promotes it")
          (check-false! (member chat (map cadr (with-frame-windows (lambda () (window-list-all)))))
                        "no window shows it")
          (buffer-kill! chat))))))

(deftest 'todo-assign-chat-from-an-agent-records-the-spawn-edge
  "the agent that starts the task is the new chat's parent, by the chat's slug"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let ((edge #f))
          (with-stubs (list (list 'subagent-spawner (lambda () "zz-parent"))
                            (list 'subagent-record!
                                  (lambda (p c) (set! edge (list p (agent-slug-of c))))))
            (lambda ()
              (let ((chat (t--todo-assign id g)))
                (check-equal! edge (list "zz-parent" (agent-slug-of chat))
                              "the edge names the chat's slug")
                (check-true! (string-prefix? "zz-slug-" (cadr edge))
                             "recorded once the brief gave the chat its slug, not its buffer name")
                (check-true! (buffer-local-value 'subagent-notify chat) "the parent hears its turn ends")
                (buffer-kill! chat)))))))))

(deftest 'todo-assign-chat-reuses-a-kept-chat-only-while-it-is-current
  "a live chat on the group's connector goes on; a dead one or another connector gives way"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let* ((want (or (plist-get (llm-group-bundle g) 'connector) *default-connector*))
               (first (t--todo-assign id g)))
          (buffer-set-local! first 'agent-connector want)
          (check-equal! (t--todo-assign id g) first "a live chat on the group's connector is kept")
          (let ((second (t--todo-assign id g 'dead)))
            (check-false! (equal? second first) "a chat whose backend is gone gives way")
            (buffer-set-local! second 'agent-connector "zz-other-connector")
            (let ((third (t--todo-assign id g)))
              (check-false! (equal? third second) "a chat on another connector gives way")
              (for-each (lambda (c) (when (buffer-known? c) (buffer-kill! c))) (list first second third)))))))))

(deftest 'todo-assign-chat-a-person-starts-is-listed-after-the-command
  "no window at birth; in the chat lists once the command ends"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (with-stub 'subagent-spawner (lambda () #f)
          (lambda ()
            (let ((chat (t--todo-assign id g)))
              (check-true! (buffer-context-only? chat) "out of panes' placement while the command runs")
              (chat-quiet--list!)
              (check-false! (buffer-context-only? chat) "listed once the command ends")
              (check-false! (member chat (map cadr (with-frame-windows (lambda () (window-list-all)))))
                            "and still in no window")
              (buffer-kill! chat))))))))

(deftest 'todo-assign-chat-an-agent-starts-stays-out-of-the-lists
  "an agent's chat, by eval or by WHO, is hidden until . or a show asks for it"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (with-stub 'subagent-record! (lambda (p c) #f)
          (lambda ()
            (let ((by-eval (with-stub 'subagent-spawner (lambda () "zz-parent")
                             (lambda () (t--todo-assign id g)))))
              (chat-quiet--list!)
              (check-true! (buffer-context-only? by-eval) "the eval's agent: hidden after the command")
              (buffer-kill! by-eval))
            (let ((by-who (with-stubs (list (list 'subagent-spawner (lambda () #f))
                                            (list 'agent-continue!
                                                  (lambda (c text) (buffer-set-local! c 'agent-slug (string-append "zz-slug-" c))))
                                            (list 'agent-status (lambda (s) 'dead)))
                            (lambda () (todo-assign-chat! id g "agent:zz-parent")))))
              (chat-quiet--list!)
              (check-true! (buffer-context-only? by-who) "WHO agent:...: hidden after the command")
              (buffer-kill! by-who))))))))

(deftest 'todo-agent-max-queues-an-agents-task-and-starts-it-on-a-free-slot
  "past todo-agent-max an agent's task waits with no chat; a person's still starts; a turn end starts the queued one"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let ((full #t) (saved *todo-agent-queue*))
          (set! *todo-agent-queue* '())
          (with-stubs (list (list 'todo-agents-full? (lambda () full))
                            (list 'subagent-spawner (lambda () #f)))
            (lambda ()
              (check-false! (todo-assign-chat! id g "agent:zz-parent") "an agent's task past the max answers #f")
              (check-equal! (map car (todo-agent-queue)) (list id) "and waits in the queue")
              (check-false! (plist-get (todo-get id) 'assignee) "with no chat")
              (todo--agent-dequeue! "zz" 'idle "")
              (check-equal! (map car (todo-agent-queue)) (list id) "a turn end with no free slot starts nothing")
              (set! full #f)
              (let ((started #f))
                (with-stub 'todo-assign-chat! (lambda (i gg who) (set! started (list i who)) "zz-chat")
                  (lambda () (todo--agent-dequeue! "zz" 'idle "")))
                (check-equal! started (list id "agent:zz-parent") "a free slot starts it for the same agent")
                (check-equal! (todo-agent-queue) '() "and empties the queue"))))
          (set! *todo-agent-queue* saved))))))

(deftest 'todo-source-a-returning-source-opens-the-same-task-again
  "a done task whose source comes back is the same task, in doing, its chat woken with the reason, one round counted"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (todo-update id (list 'source "zz:ISSUE-1" 'state "doing"))
        (check-equal! (plist-get (todo-of-source "zz:ISSUE-1") 'id) id "the source finds its task")
        (todo-done id "zz finished" "agent:zz")
        (check-equal! (plist-get (todo-of-source "zz:ISSUE-1") 'id) id "a closed task is still the source's")
        (let ((woken '()))
          (with-stubs (list (list 'todo-assign-chat! (lambda (i gg . r) "zz-chat"))
                            (list 'agent-wake! (lambda (c src text) (set! woken (cons (list c text) woken)))))
            (lambda () (check-equal! (todo-source-returned! id "zz sent back" "zz") "zz-chat" "answers the chat that has it")))
          (check-equal! (plist-get (todo-get id) 'state) "doing" "the task is open again, in doing")
          (check-equal! (todo-source-rounds (todo-get id)) 1 "one round back")
          (check-equal! (map car woken) '("zz-chat") "its chat wakes")
          (check-true! (string-contains? (cadr (car woken)) "zz sent back") "with the reason"))))))

(deftest 'todo-source-an-open-task-logs-and-a-cancelled-one-stays
  "a source that speaks while the task is open goes to the log; a cancelled task stays cancelled"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (todo-update id (list 'source "zz:ISSUE-2"))
        (let ((before (plist-get (todo-get id) 'state)))
          (check-false! (todo-source-returned! id "zz a note" "zz") "an open task wakes nothing")
          (check-equal! (plist-get (todo-get id) 'state) before "and keeps its state"))
        (check-true! (any (lambda (l) (string-contains? l "from its source: zz a note")) (plist-get (todo-get id) 'log)) "the log has it")
        (todo-update id (list 'state "cancelled"))
        (check-false! (todo-source-returned! id "zz back" "zz") "a cancelled task wakes nothing")
        (check-equal! (plist-get (todo-get id) 'state) "cancelled" "and stays cancelled")))))

(deftest 'todo-assign-chat-gives-the-task-to-its-source-page-chat
  "a task with no chat, whose source page has its own chat open, goes to that chat with the brief: one chat an issue"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let ((page "*zz-source-page*") (chat "zz-source-page-chat") (old *todo-source-pages*) (sent '()))
          (buffer-create page)
          (buffer-create chat)
          (chat-set-group! chat g)
          (todo-update id (list 'source "zzpage:1"))
          (todo-source-page-register! "zzpage:" (lambda (k) page))
          (unwind-protect
            (lambda ()
              (with-stubs (list (list 'llm-mode--companion-existing (lambda (b) (and (equal? b page) chat)))
                                (list 'chat-buffer? (lambda (b) (equal? b chat)))
                                (list 'agent-continue! (lambda (c text) (set! sent (cons c sent)))))
                (lambda () (check-equal! (todo-assign-chat! id g) chat "the page's chat takes the task")))
              (check-equal! sent (list chat) "and gets the brief")
              (check-equal! (plist-get (todo-get id) 'assignee) (chat-stable-id! chat) "it is the assignee")
              (check-equal! (plist-get (todo-get id) 'state) "doing" "and the task is in doing"))
            (lambda ()
              (set! *todo-source-pages* old)
              (for-each (lambda (b) (when (buffer-known? b) (buffer-kill! b))) (list page chat)))))))))

(deftest 'todo-item-at-asks-the-mode-then-falls-back-to-the-line
  "a mode's provider says what its row is; any other buffer files its line at point, and a file line is its own source"
  (lambda ()
    (let ((buf "*zz-todo-item*") (old *todo-item-providers*))
      (buffer-create buf)
      (buffer-append! buf "  first row  \nsecond")
      (with-current-buffer buf (lambda () (buffer-goto-line! buf 1)))
      (unwind-protect
        (lambda ()
          (let ((it (todo-item-at buf)))
            (check-equal! (plist-get it 'title) "first row" "the line at point is the title")
            (check-equal! (plist-get it 'source) #f "a buffer with no file has no source"))
          (buffer-set-local! buf 'mode-name "zz-item-mode")
          (todo-item-register! "zz-item-mode" (lambda (b) (list 'title "row" 'source "zz:1")))
          (check-equal! (plist-get (todo-item-at buf) 'source) "zz:1" "the mode's provider wins"))
        (lambda ()
          (set! *todo-item-providers* old)
          (buffer-kill! buf))))))

(deftest 'an-import-moves-every-todo-file-into-the-database
  "each todo file found is imported, task for task, with its group and project; a taken id gets a new one; the file is renamed .imported and a second run imports nothing"
  (lambda ()
    (t--todo-db
      (lambda (dir)
        (with-fresh-group "zz-todo-import"
          (lambda (g)
            (let ((grouped (string-append dir "/groups/grp-1-1/todos.todo"))
                  (loose (string-append dir "/zz-proj/todos.todo")))
              (make-directory! (string-append dir "/groups/grp-1-1"))
              (make-directory! (string-append dir "/zz-proj"))
              (write-file! grouped (string-append "# todos\n\n"
                                                  "## TODO zz live :a:b:\nDEADLINE: <2026-12-24>\n#+id: t-zz-1\n#+state: doing\n#+group: " g "\n#+project: zz\n#+status: Done: x\n#+status: Left: y\n\nzz notes\n\n#+log: 2026-11-30 10:00 svs created\n\n"
                                                  "## DONE zz twin\n#+id: t-zz-1\n#+state: done\n#+group: " g "\n\n"
                                                  "## TODO zz note without an id\n"))
              (write-file! loose "# zz-proj\n\n## TODO zz loose\n#+id: t-zz-3\n")
              (let ((r (todo-import-files!)))
                (check-equal! (plist-get r 'imported) 3 "three tasks with ids come in")
                (check-equal! (plist-get r 'renumbered) 1 "the twin takes a new id")
                (let ((t (todo-get "t-zz-1")))
                  (check-equal! (list (plist-get t 'title) (plist-get t 'state) (plist-get t 'group) (plist-get t 'project)
                                      (plist-get t 'tags) (plist-get t 'deadline) (plist-get t 'status) (plist-get t 'notes) (plist-get t 'log))
                                (list "zz live" "doing" g "zz" '("a" "b") "2026-12-24" "Done: x\nLeft: y" "zz notes" '("2026-11-30 10:00 svs created"))
                                "every field comes along"))
                (check-equal! (plist-get (todo-get "t-zz-1-2") 'title) "zz twin" "the twin is t-zz-1-2")
                (check-true! (string-contains? (car (reverse (plist-get (todo-get "t-zz-1-2") 'log))) "t-zz-1 was another task's")
                             "and its log says why")
                (check-equal! (plist-get (todo-get "t-zz-3") 'project) "zz-proj" "a file outside groups/ names the project")
                (check-false! (file-exists? grouped) "the file goes")
                (check-true! (file-exists? (string-append grouped ".imported")) "renamed, not deleted")
                (check-equal! (plist-get (todo-import-files!) 'imported) 0 "a second run finds nothing")
                (check-equal! (plist-get (todo-import-files! (list (string-append grouped ".imported"))) 'imported) 0
                              "a task already in the database is not filed twice")))))))))

(deftest 'an-export-reads-back-as-the-same-tasks
  "todo-export! writes a group's tasks as todos.todo text; todo-adopt-file! files them in another group"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (todo-update id (list 'status "Done: a\nLeft: b" 'note "zz note" 'deadline "2026-12-24" 'tags "x y"))
        (let ((path (string-append (expand-path todo-database) ".export.todo")))
          (check-equal! (todo-export! g path) 1 "one task written")
          (let ((back (car (todo--parse path (read-file path))))
                (t (todo-get id)))
            (for-each (lambda (k) (check-equal! (plist-get back k) (plist-get t k) (symbol->string k)))
                      '(id title state group project status notes deadline tags log)))
          (with-fresh-group "zz-todo-adopt"
            (lambda (g2)
              (check-equal! (todo-adopt-file! path g2) 0 "a task already here stays out")
              (db-query (todo--db) "DELETE FROM tasks WHERE id = ?1" (list id))
              (todo--wrote!)
              (check-equal! (todo-adopt-file! path g2) 1 "once gone, it comes in")
              (check-equal! (plist-get (todo-get id) 'group) g2 "under the new group"))))))))
