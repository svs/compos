;;; keymap-test.scm --- the key mechanism, on bindings this test makes itself.
;;;
;;; A test must never assert a production binding. A binding is a
;;; preference. It moves, and a test that names one goes red on the day
;;; somebody moves it — reporting a broken editor when the editor is
;;; fine. Eleven switcher tests failed together the night C-x b changed
;;; hands, and every one of them was checking the key, not the command.
;;;
;;; What is worth a test is the MECHANISM under the map: a bound key runs
;;; its command, a buffer-local binding shadows the global one, unbinding
;;; gives the global one back, and a prefix reads as a prefix. So this
;;; file binds its own dummy keys to its own dummy commands. Nothing here
;;; can go red when a real binding moves.
;;;
;;; The dummy keys hang off <f9>, which nothing binds.

(domain! 'testing)
(effects! '(write))

;; The commands are defined at the top level, on purpose. A command
;; defined inside a test body is a closure made mid-eval, and the key
;; runs it from the :ui lane in another process, which cannot resolve a
;; frame that eval has not flushed yet. See
;; docs/BUG-escaped-closure-handlers.md. Loading this file is its own
;; eval, so by the time any test runs these are flushed and shared.
(define *keymap-test-fired* '())

(define (keymap-test-fire! tag)
  (set! *keymap-test-fired* (cons tag *keymap-test-fired*)))

(define (keymap-test-reset!) (set! *keymap-test-fired* '()))

(define (keymap-test-fired? tag) (member tag *keymap-test-fired*))

(define-command "keymap-test-dummy-one" "Test command: record that it ran"
  (lambda () (keymap-test-fire! 'one)))

(define-command "keymap-test-dummy-two" "Test command: record that it ran"
  (lambda () (keymap-test-fire! 'two)))

;; <f9> is the prefix, so <f9> a and <f9> b are two full sequences under it
(define *keymap-test-key* (list "<f9>" "a"))
(define *keymap-test-free* (list "<f9>" "b"))

(define (keymap-test-press! keys)
  (keymap-test-reset!)
  (dispatch-keys keys))

;;; --- the mechanism ------------------------------------------------------------

(deftest 'a-bound-key-runs-the-command-it-names
  "bind a dummy key to a dummy command, press it, and the command ran"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (check-equal! (key-binding *keymap-test-key*) "keymap-test-dummy-one"
                  "the map answers the command the binding named")
    (keymap-test-press! *keymap-test-key*)
    (check-true! (wait-until (lambda () (keymap-test-fired? 'one)) 3000 20)
                 "and pressing the key ran it")))

(deftest 'a-local-binding-shadows-the-global-one-and-unbinding-gives-it-back
  "the same key, two meanings, chosen by the buffer it is pressed in"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    ;; a fresh buffer: test-buffer! keeps a live one's maps and modes
    (when (buffer-exists? "zz-keymap-local") (buffer-kill! "zz-keymap-local"))
    (let ((buf (test-buffer! "zz-keymap-local" "shadowed")))
      (delete-other-windows!)
      (switch-to-buffer! buf)
      (local-set-key* buf "<f9> a" "keymap-test-dummy-two")
      (check-equal! (key-binding *keymap-test-key*) "keymap-test-dummy-two"
                    "in this buffer the local binding wins")
      (keymap-test-press! *keymap-test-key*)
      (check-true! (wait-until (lambda () (keymap-test-fired? 'two)) 3000 20)
                   "and the key ran the local command")
      (check-false! (keymap-test-fired? 'one) "not the global one")

      (local-unset-key* buf "<f9> a")
      (check-equal! (key-binding *keymap-test-key*) "keymap-test-dummy-one"
                    (string-append "unbinding gives the global command back; current "
                                   (format "~a" (list (current-buffer) (buffer-local-map buf)
                                                      (buffer-minor-maps (current-buffer))))))
      (keymap-test-press! *keymap-test-key*)
      (check-true! (wait-until (lambda () (keymap-test-fired? 'one)) 3000 20)
                   "and the key runs it again")
      (buffer-kill! buf))))

(deftest 'a-prefix-reads-as-a-prefix
  "a key that holds a map answers prefix, and an unbound one answers #f"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (check-equal! (key-binding "<f9>") 'prefix
                  "the first key of a two-key sequence is a prefix")
    (check-false! (key-binding *keymap-test-free*)
                  "a sequence under it that nothing bound answers #f")))

(deftest 'key-binding-takes-a-string-or-a-list
  "the introspection every keymap leans on, in both shapes"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (check-equal! (key-binding "<f9> a") (key-binding *keymap-test-key*)
                  "a written sequence and a list agree")
    ;; a bad argument used to raise inside the Editor call, and an Editor
    ;; that dies loses every buffer's local keymap. An empty sequence is a
    ;; prefix of every key, so prefix is the answer — what matters is that
    ;; it answers at all.
    (check-equal! (key-binding "") 'prefix
                  "an empty sequence answers prefix, it does not raise")))

(deftest 'a-global-binding-can-be-removed
  "unbinding one global key leaves sibling keys under the same prefix"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (global-set-key "<f9> b" "keymap-test-dummy-two")
    (global-unset-key "<f9> a")
    ;; the global map itself: key-binding answers the current buffer's map
    ;; first, and a buffer another test left current may bind <f9> a
    (check-false! (keymap-lookup "global" "<f9> a") "the selected binding is gone")
    (check-equal! (keymap-lookup "global" "<f9> b") "keymap-test-dummy-two"
                  "the sibling binding remains")
    ;; leave no global binding behind for the next test
    (global-unset-key "<f9> b")))

;;; --- a list buffer wears its mode's map ---------------------------------------
;;; A list opened by list-mode-show! enters its mode, so the keys the mode
;;; declares answer in its buffer. The mode here is a dummy with one dummy
;;; key; no production list and no production binding is named.

(define-list-mode! "keymap-test-list-mode"
  (list 'buffer "*keymap-test-list*"
        'doc "A test fixture: a list with reserved keys."
        'rows (lambda (buf) (list "one" "two"))
        'render (lambda (buf e) e)
        'regroup (lambda (buf) (keymap-test-fire! 'group))
        'resort (lambda (buf) (keymap-test-fire! 'sort))
        ;; Reserved list grammar wins even over a stale local declaration.
        'keys '(("<" "keymap-test-dummy-one")
                ("<f9> a" "keymap-test-dummy-two"))))

(deftest 'a-list-opened-by-list-mode-show-answers-its-mode-keys
  "the key a list mode declares runs its command in the list's buffer"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (delete-other-windows!)
    (list-mode-show! "keymap-test-list-mode")
    (check-equal! (current-buffer) "*keymap-test-list*" "the list is current")
    (check-equal! (buffer-local-map "*keymap-test-list*") "keymap-test-list-mode-map"
                  "the buffer wears the mode's map")
    (check-equal! (key-binding *keymap-test-key*) "keymap-test-dummy-two"
                  "the mode's key shadows the global one")
    (keymap-test-press! *keymap-test-key*)
    (check-true! (wait-until (lambda () (keymap-test-fired? 'two)) 3000 20)
                 "and pressing it ran the mode's command")
    (buffer-kill! "*keymap-test-list*")
    (global-unset-key "<f9> a")))

(deftest 'list-group-and-sort-keys-run-the-declared-cycles
  "less-than groups and greater-than sorts through the real key dispatcher"
  (lambda ()
    (delete-other-windows!)
    (list-mode-show! "keymap-test-list-mode")
    (check-equal! (key-binding "<") "list-cycle-grouping"
                  "the reserved group key replaced the mode's stale binding")
    (check-equal! (key-binding ">") "list-cycle-sorting" "the reserved sort key")
    (keymap-test-press! (list "<"))
    (check-true! (wait-until (lambda () (keymap-test-fired? 'group)) 3000 20)
                 "< ran the declared grouping cycle")
    (keymap-test-press! (list ">"))
    (check-true! (wait-until (lambda () (keymap-test-fired? 'sort)) 3000 20)
                 "> ran the declared sorting cycle")
    (buffer-kill! "*keymap-test-list*")))

;;; --- the map's own integrity --------------------------------------------------
;;;
;;; This one names no binding, so no rebinding can break it. It fails only
;;; for a key that runs a command no package defines, which is a dead key
;;; whatever anybody prefers.

(deftest 'every-global-binding-names-a-live-command
  "a key bound to a command that does not exist is a dead key"
  (lambda ()
    (let ((names (command-names)) (maps (keymap-names)))
      (for-each
        (lambda (row)
          (let ((keys (car row)) (cmd (nth 1 row)))
            ;; a prefix key leads to a keymap: keymap:NAME names one that exists
            (check-true! (or (member cmd names)
                             (and (string-prefix? "keymap:" cmd)
                                  (member (substring cmd 7 (string-length cmd)) maps)))
                         (string-append keys " runs \"" cmd "\", which no package defines"))))
        (global-keys)))))

;;; --- the trace under the map ---------------------------------------------------
;;; trace-key presses a key the same way the GUI does and returns a state
;;; row per phase. The dummy binding keeps this free of any production key.

(deftest 'trace-key-reports-the-phases-of-one-key
  "the trace names the command it ran and ends on the after-command row"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (keymap-test-reset!)
    (let ((rows (trace-key *keymap-test-key*)))
      (check-true! (wait-until (lambda () (keymap-test-fired? 'one)) 3000 20)
                    "the traced key ran its command")
      (check-false! (null? (filter (lambda (r)
                                     (and (equal? (plist-get r 'phase) "command")
                                          (equal? (plist-get r 'name) "keymap-test-dummy-one")))
                                   rows))
                    "one row names the resolved command")
      (check-equal! (plist-get (car (reverse rows)) 'phase) "after-command"
                    "the last row reports the state after the command"))))

(deftest 'key-for-command-reads-the-buffers-own-keymap
  "the reverse lookup sees a local binding, and only in its buffer"
  (lambda ()
    (let ((buf (test-buffer! "zz-keymap-reverse" "text")))
      (local-set-key* buf "<f9> b" "keymap-test-dummy-two")
      (check-equal! (key-for-command "keymap-test-dummy-two" buf) "<f9> b"
                    "the buffer's map answers")
      (check-equal! (key-for-command "keymap-test-dummy-two" "zz-keymap-elsewhere") ""
                    "another buffer does not")
      (local-unset-key* buf "<f9> b")
      (check-equal! (key-for-command "keymap-test-dummy-two" buf) ""
                    "unbinding takes the answer with it")
      (buffer-kill! buf))))

(deftest 'a-killed-buffer-leaves-no-map-and-a-minibuffer-kill-keeps-the-shared-one
  "buffer-kill! forgets the buffer's map and facts; the minibuffer key is shared"
  (lambda ()
    (let ((buf (test-buffer! "zz-keymap-forget" "text")))
      (local-set-key* buf "<f9> d" "keymap-test-dummy-two")
      (check-true! (keymap--entry buf) "the buffer has its own map")
      (buffer-kill! buf)
      (check-equal! (keymap--entry buf) #f "the kill takes the map")
      (check-equal! (alist-get *buffer-key-facts* (keymap--key buf)) #f
                    "and the facts"))
    (let ((before (keymap--entry keymap--minibuf))
          (mb (test-buffer! " *minibuf-zz-keymap*" "")))
      (buffer-kill! mb)
      (check-equal! (keymap--entry keymap--minibuf) before
                    "a minibuffer kill keeps the shared map"))))

;;; --- keymaps are named, with parents ------------------------------------------
;;; A mode's map answers for every buffer that wears the mode. A minor
;;; mode's map answers ahead of the buffer's own. All on dummy keys.

(define *keymap-test-mode-map* "zz-keymap-test-mode-map")
(define *keymap-test-minor-map* "zz-keymap-test-minor-map")
(define *keymap-test-key-c* (list "<f9>" "c"))

(deftest 'a-mode-map-answers-for-the-buffer-and-the-buffers-own-map-wins
  "use-local-map! chains the buffer's map to the mode's; local-set-key* shadows it"
  (lambda ()
    (define-keymap! *keymap-test-mode-map*)
    (define-key *keymap-test-mode-map* "<f9> c" "keymap-test-dummy-one")
    (let ((buf (test-buffer! "zz-keymap-mode" "x")))
      (delete-other-windows!)
      (switch-to-buffer! buf)
      (use-local-map! buf *keymap-test-mode-map*)
      (check-equal! (buffer-local-map buf) *keymap-test-mode-map* "the parent is the mode's map")
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-one"
                    "the mode's binding answers in the buffer")
      (check-equal! (key-binding-source *keymap-test-key-c*)
                    (list "keymap-test-dummy-one" *keymap-test-mode-map*)
                    "and the source names the mode's map")
      (local-set-key* buf "<f9> c" "keymap-test-dummy-two")
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-two"
                    "the buffer's own binding wins over the mode's")
      (local-unset-key* buf "<f9> c")
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-one"
                    "and unbinding gives the mode's back")
      (buffer-kill! buf))
    (keymap-unset! *keymap-test-mode-map* "<f9> c")))

(deftest 'a-parent-chain-answers-what-the-child-does-not-bind
  "keymap-lookup walks child, parent, grandparent"
  (lambda ()
    (define-keymap! "zz-keymap-test-grand")
    (define-keymap! "zz-keymap-test-parent" "zz-keymap-test-grand")
    (define-keymap! "zz-keymap-test-child" "zz-keymap-test-parent")
    (define-key "zz-keymap-test-grand" "<f9> d" "keymap-test-dummy-one")
    (define-key "zz-keymap-test-child" "<f9> e" "keymap-test-dummy-two")
    (check-equal! (keymap-lookup "zz-keymap-test-child" "<f9> d") "keymap-test-dummy-one"
                  "the grandparent answers through the chain")
    (check-equal! (keymap-lookup "zz-keymap-test-child" "<f9>") 'prefix "and a prefix reads as a prefix")
    (check-equal! (keymap-parent "zz-keymap-test-child") "zz-keymap-test-parent" "keymap-parent reads back")
    (check-equal! (keymap-bindings "zz-keymap-test-child") '(("<f9> e" "keymap-test-dummy-two"))
                  "keymap-bindings lists the map's own only")
    (keymap-unset! "zz-keymap-test-grand" "<f9> d")
    (keymap-unset! "zz-keymap-test-child" "<f9> e")))

(deftest 'a-minor-mode-map-answers-ahead-of-the-buffers-own-and-leaves-with-the-mode
  "register-minor-mode! with a keymap: on puts the map in force, off takes it away"
  (lambda ()
    (define-keymap! *keymap-test-minor-map*)
    (define-key *keymap-test-minor-map* "<f9> c" "keymap-test-dummy-two")
    (register-minor-mode! "zz-keymap-test-minor" (lambda (b) #t) (lambda (b) #t) *keymap-test-minor-map*)
    (let ((buf (test-buffer! "zz-keymap-minor" "x")))
      (delete-other-windows!)
      (switch-to-buffer! buf)
      (local-set-key* buf "<f9> c" "keymap-test-dummy-one")
      (enable-minor-mode! buf "zz-keymap-test-minor")
      (check-equal! (buffer-minor-maps buf) (list *keymap-test-minor-map*) "the map is in force")
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-two"
                    "the minor mode's binding beats the buffer's own")
      (keymap-test-press! *keymap-test-key-c*)
      (check-true! (wait-until (lambda () (keymap-test-fired? 'two)) 3000 20)
                   "and pressing the key ran it")
      (disable-minor-mode! buf "zz-keymap-test-minor")
      ;; the key press ran a command, so the editing state's maps are in
      ;; force too; off takes only this mode's map away
      (check-equal! (member *keymap-test-minor-map* (buffer-minor-maps buf)) #f
                    "off takes the map away")
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-one"
                    "and the buffer's own binding answers again")
      (buffer-kill! buf))))

(deftest 'a-global-minor-map-answers-everywhere-under-the-buffers-minor-maps
  "global-minor-maps! puts a map in force in every buffer, and unsetting it restores the rest"
  (lambda ()
    (define-keymap! "zz-keymap-test-global-minor")
    (define-key "zz-keymap-test-global-minor" "<f9> c" "keymap-test-dummy-two")
    (global-set-key "<f9> c" "keymap-test-dummy-one")
    (let ((before (global-minor-maps)))
      (global-minor-maps! (cons "zz-keymap-test-global-minor" before))
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-two"
                    "the global minor map beats the global map")
      (global-minor-maps! before)
      (check-equal! (key-binding *keymap-test-key-c*) "keymap-test-dummy-one"
                    "taking it away gives the global binding back"))
    (global-unset-key "<f9> c")))

(deftest 'where-is-internal-lists-every-key-of-a-command
  "two keys, one command, both reported, the tersest first"
  (lambda ()
    (global-set-key "<f9> a" "keymap-test-dummy-one")
    (global-set-key "<f9> x y" "keymap-test-dummy-one")
    (check-equal! (where-is-internal "keymap-test-dummy-one") '("<f9> a" "<f9> x y")
                  "both keys, shortest first")
    (global-unset-key "<f9> x y")))

;;; --- a prefix key leads to a keymap ---------------------------------------------

(deftest 'a-prefix-key-leads-to-a-keymap-and-the-rest-resolves-there
  "bind <f9> to a keymap of its own; a key in that map answers under <f9>"
  (lambda ()
    (bind-prefix! "global" "<f9>" "zz-keymap-test-prefix-map")
    (define-key "zz-keymap-test-prefix-map" "z" "keymap-test-dummy-one")
    (check-equal! (key-binding "<f9>") 'prefix "the prefix key alone is a prefix")
    (check-equal! (key-binding "<f9> z") "keymap-test-dummy-one" "the key in the prefix map answers")
    (check-true! (member "<f9> z" (where-is-internal "keymap-test-dummy-one")) "where-is walks through the prefix")
    (keymap-test-press! (list "<f9>" "z"))
    (check-true! (wait-until (lambda () (keymap-test-fired? 'one)) 3000 20) "and pressing it runs the command")
    (check-true! (member '("<f9> z" "keymap-test-dummy-one") (global-keys)) "global-keys lists it under its prefix")
    (global-unset-key "<f9>")))


;;; --- the keymap editor ----------------------------------------------------------

(deftest 'the-keymap-editor-reads-the-source-buffer
  "the editor reads the keymap ladder of its source buffer"
  (lambda ()
    (let ((buf (test-buffer! "zz-keymap-editor-source" "x")))
      (local-set-key* buf "<f9> a" "keymap-test-dummy-one")
      (buffer-create "*keys*")
      (buffer-set-local! "*keys*" 'keys--target buf)
      (buffer-set-local! "*keys*" 'keys--scope "buffer")
      (let ((rows (keys--rows "*keys*")))
        (check-true!
          (pair? (filter
            (lambda (row)
              (and (equal? (keys--seq row) "<f9> a")
                   (equal? (keys--cmd row) "keymap-test-dummy-one")))
            rows))
          "the rows include the source buffer's local binding"))
      (buffer-kill! "*keys*")
      (buffer-kill! buf))))

(deftest 'the-keymap-editor-walks-prefixes-and-records-the-owner
  "a whole key names both its ladder map and the prefix map that owns it"
  (lambda ()
    (define-keymap! "zz-keymap-editor-prefix")
    (bind-prefix! "zz-keymap-test-mode-map" "<f9>" "zz-keymap-editor-prefix")
    (define-key "zz-keymap-editor-prefix" "z" "keymap-test-dummy-one")
    (let ((row (car (keys--expand "zz-keymap-test-mode-map" "" '()))))
      (check-equal! (nth 0 row) "<f9> z" "the row shows the whole key")
      (check-equal! (nth 2 row) "zz-keymap-editor-prefix"
                    "the row records the map that owns the binding")
      (check-equal! (nth 3 row) "z" "the owner key excludes the prefix"))
    (keymap-unset! "zz-keymap-test-mode-map" "<f9>")
    (keymap-unset! "zz-keymap-editor-prefix" "z")))

(deftest 'stored-keymap-edits-apply-to-a-named-map
  "the custom setter applies a saved bind and a saved unbind"
  (lambda ()
    (define-keymap! "zz-keymap-editor-edits")
    (define-key "zz-keymap-editor-edits" "<f9> a" "keymap-test-dummy-one")
    (keys--apply!
      '(("zz-keymap-editor-edits" "<f9> a" "keymap-test-dummy-two"
         "keymap-test-dummy-one")))
    (check-equal! (keymap-lookup "zz-keymap-editor-edits" "<f9> a")
                  "keymap-test-dummy-two" "a saved bind applies")
    (keys--apply!
      '(("zz-keymap-editor-edits" "<f9> a" #f "keymap-test-dummy-one")))
    (check-false! (keymap-lookup "zz-keymap-editor-edits" "<f9> a")
                  "a saved unbind applies")))


(deftest 'the-keymap-editor-filter-matches-a-whole-key
  "the list filter finds a binding by its full key sequence"
  (lambda ()
    (let ((row '("C-x C-f" "find-file" "global" "ctl-x-map" "C-f" "")))
      (check-true! (keys--match? "*keys*" row "C-x C-f")
                   "a complete chord matches")
      (check-true! (keys--match? "*keys*" row "C-f")
                   "part of a chord matches")
      (check-false! (keys--match? "*keys*" row "C-x C-s")
                    "another chord does not match"))))


(deftest 'the-keymap-picker-is-a-filter-over-all-keymaps
  "a selected keymap narrows the full keymap source"
  (lambda ()
    (define-keymap! "zz-keymap-filter-map")
    (define-key "zz-keymap-filter-map" "<f9> a" "keymap-test-dummy-one")
    (buffer-create "*keys*")
    (buffer-set-local! "*keys*" 'keys--scope "zz-keymap-filter-map")
    (let ((rows (keys--rows "*keys*")))
      (check-true! (pair? rows) "the selected keymap has rows")
      (check-true!
        (null? (filter
          (lambda (row) (not (equal? (keys--map row) "zz-keymap-filter-map")))
          rows))
        "every shown row belongs to the selected keymap"))
    (buffer-kill! "*keys*")
    (keymap-unset! "zz-keymap-filter-map" "<f9> a")))
