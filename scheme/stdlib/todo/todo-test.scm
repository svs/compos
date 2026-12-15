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
  "a daemon with a home of its own finds and files its todos in that home, not in ~/.compos"
  (lambda ()
    (check-equal! (plist-get (cadr (assoc 'todo-directories *custom-vars*)) 'default)
                  (list (string-append (compos-home) "/**/todos.todo") (string-append (compos-home) "/**/todos.md")
                        (string-append (compos-home) "/**/todos.morg"))
                  "the default is the home of this daemon")
    (with-stubs (list (list 'compos-home (lambda () "/tmp/zz-todo-home")))
      (lambda ()
        (check-equal! (todo--home-directories) '("/tmp/zz-todo-home/**/todos.todo" "/tmp/zz-todo-home/**/todos.md" "/tmp/zz-todo-home/**/todos.morg")
                      "the default follows a home that COMPOS_HOME names")
        (with-stubs (list (list 'todo-directories (todo--home-directories))
                          (list 'todo--files (lambda () '())))
          (lambda ()
            (check-equal! (todo--project-file "zz-new")
                          "/tmp/zz-todo-home/zz-new/todos.todo"
                          "a new project's file goes under that home")))))))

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

(define (t--todo-in-group fn)
  ;; FN gets a fresh group and a task filed in it, under a scratch todo dir
  ;; of its own: two runs in one second must not share a file
  (set! t--todo-runs (+ t--todo-runs 1))
  (let ((old todo-directories)
        (dir (string-append "/tmp/zz-todo-test-" (number->string (current-time))
                            "-" (number->string t--todo-runs) "/*.md")))
    (unwind-protect
      (lambda ()
        (set! todo-directories (list dir))
        (todo--rescan!)
        (with-fresh-group "zz-todo-assign"
          (lambda (g) (fn g (todo-create "zz assigned task" (list 'group g 'project "zz"))))))
      (lambda () (set! todo-directories old) (todo--rescan!)))))

(define (t--todo-assign id g &optional status)
  ;; the brief starts no backend; it names the chat's slug as a start would
  (with-stubs (list (list 'agent-continue!
                          (lambda (c text) (buffer-set-local! c 'agent-slug (string-append "zz-slug-" c))))
                    (list 'agent-status (lambda (slug) (or status 'idle))))
    (lambda () (todo-assign-chat! id g))))

(deftest 'a-task-lives-in-its-groups-folder
  "a task is filed in groups/<id>/todos.todo with its project on its own line, and a new group moves it"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let ((t (todo-get id)))
          (check-equal! (plist-get t 'file) (todo--group-file g) "filed in the group's folder")
          (check-equal! (plist-get t 'project) "zz" "the project is the task's, not the folder's"))
        (with-fresh-group "zz-todo-other"
          (lambda (g2)
            (todo-update id (list 'group g2))
            (let ((t (todo-get id)))
              (check-equal! (plist-get t 'file) (todo--group-file g2) "moved to the new group's folder")
              (check-equal! (plist-get t 'project) "zz" "with its project")
              (check-false! (todo--first (lambda (x) (equal? (plist-get x 'id) id))
                                         (todo--parse (todo--group-file g) (todo--text (todo--group-file g))))
                            "and gone from the old one"))))))))

(deftest 'todo-turn-log-is-written-off-the-hook
  "a judged turn's line lands on the chat's task from a task, so the hook does not wait for the write"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (todo-update id (list 'assignee "chat:zz:turn" 'by "agent:zz"))
        (with-stubs (list (list 'chat-stable-id! (lambda (b) "chat:zz:turn")))
          (lambda () (task-await (todo--on-chat-status! "zz" 'working "zz half way") 5000)))
        (check-true! (any (lambda (l) (string-contains? l "turn: working - zz half way")) (plist-get (todo-get id) 'log))
                     "the verdict is in the log")))))

(deftest 'todo-writes-at-the-same-time-keep-every-line
  "each write reads the whole file and writes it back; none drops another's"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (chat-parallel-map (lambda (n) (todo-log id (string-append "zz line " (number->string n)) "agent:zz"))
                           '(1 2 3 4 5 6 7 8))
        (check-equal! (length (filter (lambda (l) (string-contains? l "zz line ")) (plist-get (todo-get id) 'log))) 8
                      "all eight lines are there")))))

(deftest 'todo-reads-a-quiet-file-once
  "a file whose mtime and size stand is not read again; one that changed lately is"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let* ((f (todo--group-file g)) (reads 0) (text todo--text) (stamp '(1 2)))
          (with-stubs (list (list 'todo--text (lambda (p) (when (equal? p f) (set! reads (+ reads 1))) (text p)))
                            (list 'todo--file-stamp (lambda (p) stamp)))
            (lambda ()
              (todo--parsed f)
              (set! reads 0)
              (check-true! (pair? (todo--parsed f)) "the tasks")
              (check-equal! reads 0 "without a read")
              (set! stamp #f)
              (todo--parsed f)
              (check-equal! reads 1 "no stamp, so it reads"))))))))

(deftest 'todo-parsed-upgrades-legacy-three-item-cache-entry
  "a hot-reload can leave a 3-item cache row; todo--parsed reads it and upgrades it to 4 items"
  (lambda ()
    (t--todo-in-group
      (lambda (g id)
        (let* ((f (todo--group-file g))
               (text (todo--text f))
               (key (content-hash text))
               (tasks (todo--parse f text)))
          (set! *todo-parse-cache* (cons (list f key tasks) (alist-delete *todo-parse-cache* f)))
          (with-stubs (list (list 'todo--file-stamp (lambda (p) '(1 2))))
            (lambda ()
              (let ((got (todo--parsed f))
                    (row (assoc f *todo-parse-cache*)))
                (check-true! (pair? got) "reads the tasks without a list-ref error")
                (check-equal! (length row) 4 "upgrades the row to hold the stamp")
                (check-equal! (nth 3 row) '(1 2) "stores the current stamp")))))))))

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

(deftest 'a-groups-todos-md-becomes-todos-todo
  "each group's todos.md is renamed todos.todo once, with a copy left as todos.md.moved, and a .todo opens in text-mode"
  (lambda ()
    (let* ((root (string-append "/tmp/zz-todo-ext-" (number->string (current-time))))
           (md (string-append root "/groups/grp-1-1/todos.md"))
           (new (string-append root "/groups/grp-1-1/todos.todo"))
           (body "# todos\n\n## TODO zz\n#+id: t-zz-ext\n"))
      (make-directory! (string-append root "/groups/grp-1-1"))
      (write-file! md body)
      (with-stubs (list (list 'compos-home (lambda () root)))
        (lambda ()
          (unwind-protect
            (lambda ()
              (check-equal! (todo-migrate-to-todo-files!) (list new) "the group's file moves")
              (check-equal! (read-file new) body "with its text")
              (check-false! (file-exists? md) "the old name is gone")
              (check-equal! (read-file (string-append md ".moved")) body "and a copy stays")
              (check-equal! (todo-migrate-to-todo-files!) '() "a second run moves nothing")
              (check-true! (todo--group-path? new) "a todos.todo is a group's file")
              (check-true! (todo--db-file? new) "and the todo list's own")
              (check-equal! (auto-mode-for "todos.todo") "text-mode" "it opens in text-mode"))
            (lambda () (shell-command->string (string-append "rm -rf '" root "'") "/tmp"))))))))

(deftest 'a-todo-in-a-md-or-morg-file-still-works
  "a todos.md and a todos.morg are read as todo files, keep their morg mode and their place in the agenda; only a .todo leaves it"
  (lambda ()
    (let* ((root (string-append "/tmp/zz-todo-morg-" (number->string (current-time))))
           (md (string-append root "/zz-a/todos.md"))
           (mo (string-append root "/zz-b/todos.morg"))
           (old-dirs todo-directories))
      (make-directory! (string-append root "/zz-a"))
      (make-directory! (string-append root "/zz-b"))
      (write-file! md "# zz-a\n\n## TODO zz md task\n#+id: t-zz-md\n")
      (write-file! mo "# zz-b\n\n## TODO zz morg task\n#+id: t-zz-morg\n")
      (with-stubs (list (list 'compos-home (lambda () root)))
        (lambda ()
          (unwind-protect
            (lambda ()
              (set! todo-directories (todo--home-directories))
              (set! *todo-files* (todo--resolve))
              (check-equal! (plist-get (todo-get "t-zz-md") 'project) "zz-a" "a todos.md task is read")
              (check-equal! (plist-get (todo-get "t-zz-morg") 'project) "zz-b" "a todos.morg task is read")
              (todo-update "t-zz-morg" (list 'status "zz moved on"))
              (check-true! (string-contains? (read-file mo) "zz moved on") "and written back to its .morg file")
              (check-equal! (auto-mode-for "todos.md") "morg-mode" "a .md opens in morg")
              (check-equal! (auto-mode-for "todos.morg") "morg-mode" "a .morg opens in morg")
              (check-false! (todo--db-file? md) "a .md stays in the agenda")
              (check-false! (todo--db-file? mo) "a .morg stays in the agenda"))
            (lambda ()
              (set! todo-directories old-dirs)
              (set! *todo-files* #f)
              (shell-command->string (string-append "rm -rf '" root "'") "/tmp"))))))))

(deftest 'moving-to-group-folders-keeps-every-task
  "each task goes to its group's folder, a gone group's included; a task with no group stays in the old file, which is copied first"
  (lambda ()
    (let* ((root (string-append "/tmp/zz-todo-move-" (number->string (current-time))))
           (old (string-append root "/zz-proj/todos.md"))
           (old-dirs todo-directories))
      (make-directory! (string-append root "/zz-proj"))
      (with-fresh-group "zz-todo-move"
        (lambda (g)
          (write-file! old (string-append "# zz-proj\n\n"
                                          "## TODO zz live\n#+id: t-zz-1\n#+group: " g "\n\n"
                                          "## TODO zz gone\n#+id: t-zz-2\n#+group: grp:1:1\n\n"
                                          "## TODO zz loose\n#+id: t-zz-3\n"))
          (with-stubs (list (list 'compos-home (lambda () root)))
            (lambda ()
              (unwind-protect
                (lambda ()
                  (set! todo-directories (todo--home-directories))
                  (todo--rescan!)
                  (let ((r (todo-move-to-groups!))
                        (where (lambda (id) (plist-get (todo-get id) 'file))))
                    (check-equal! (plist-get r 'moved) 2 "the two grouped tasks move")
                    (check-equal! (where "t-zz-1") (todo--group-file g) "to the live group's folder")
                    (check-equal! (where "t-zz-2") (string-append root "/groups/grp-1-1/todos.todo") "a gone group keeps its own folder")
                    (check-equal! (where "t-zz-3") old "a task with no group stays")
                    (check-equal! (plist-get (todo-get "t-zz-1") 'project) "zz-proj" "the project comes along")
                    (check-true! (file-exists? (string-append old ".moved")) "the old file is copied first")))
                (lambda ()
                  (set! todo-directories old-dirs)
                  (todo--rescan!)
                  (shell-command->string (string-append "rm -rf '" root "'") "/tmp"))))))))))


(deftest 'todo-mode-hides-attached-tasks-and-subtasks-until-toggled
  "tasks with a source and their sub-tasks stay out of todo-mode until todo-toggle-attached asks for them"
  (lambda ()
    (with-fresh-group "zz-todo-attached"
      (lambda (g)
        (let* ((free-id (todo-create "zz standalone task" (list 'group g 'project "zz" 'state "todo")))
               (att-id (todo-create "zz ats application" (list 'group g 'project "zz" 'state "todo" 'source "vidura:app-42")))
               (sub-id (todo-create "zz ats follow-up" (list 'group g 'project "zz" 'state "todo" 'parent att-id)))
               (buf (todo--group-buffer "todo-mode" *todo-buffer* g))
               (old-hide todo-hide-attached)
               (row-ids (lambda () (filter string? (map (lambda (r) (and (not (todo--sep? r)) (plist-get r 'id))) (todo--rows buf)))))
               (open-count (lambda () (car (todo--tab-counts buf (todo--all))))))
          (unwind-protect
            (lambda ()
              (list-facet-set! buf (list-facet buf "group") g)
              (list-refresh! buf)
              (check-false! (todo-attached? (todo-get free-id)) "standalone task is not attached")
              (check-true! (todo-attached? (todo-get att-id)) "sourced task is attached")
              (check-true! (todo-attached? (todo-get sub-id)) "sub-task of a sourced task is attached")
              (let ((api-ids (map (lambda (t) (plist-get t 'id)) (todo-list))))
                (check-true! (and (member att-id api-ids) #t) "todo-list API still returns attached tasks")
                (check-true! (and (member sub-id api-ids) #t) "todo-list API still returns their sub-tasks"))
              (check-true! (and (member free-id (row-ids)) #t) "todo-mode shows standalone tasks")
              (check-false! (member att-id (row-ids)) "todo-mode hides attached tasks by default")
              (check-false! (member sub-id (row-ids)) "todo-mode hides sub-tasks of attached tasks")
              (check-equal! (open-count) 1 "tab count excludes attached tasks")
              (with-current-buffer buf (lambda () (run-command "todo-toggle-attached")))
              (check-true! (and (assoc "attached" (list-filters buf)) #t) "toggle pushes an attached filter")
              (check-true! (and (member att-id (row-ids)) #t) "toggle reveals attached tasks")
              (check-true! (and (member sub-id (row-ids)) #t) "toggle reveals their sub-tasks")
              (check-equal! (open-count) 3 "tab count includes attached tasks when toggled")
              (with-current-buffer buf (lambda () (run-command "list-filter-pop")))
              (check-false! (member att-id (row-ids)) "popping the filter hides attached tasks again")
              (check-equal! (open-count) 1 "tab count drops back after pop")
              (set! todo-hide-attached #f)
              (list-refresh! buf)
              (check-true! (and (member att-id (row-ids)) #t) "todo-hide-attached #f shows attached tasks by default"))
            (lambda ()
              (set! todo-hide-attached old-hide)
              (when (buffer-known? buf) (buffer-kill! buf)))))))))
