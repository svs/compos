;;; habit-hints-test.scm --- the habit counters keep command names only, the
;;; first run of a command is learned at once, the save round-trips, and the
;;; learned-keys page exists.

(domain! 'commands)
(effects! '(read write))

(deftest 'habit-hints-learn-on-the-first-run
  "the first run of a command creates its entry, the second only counts"
  (lambda ()
    (habit--bump "zz-habit-dummy" 'runs)
    (check-equal! (cadr (habit--entry "zz-habit-dummy")) 1 "one run")
    (habit--bump "zz-habit-dummy" 'runs)
    (check-equal! (cadr (habit--entry "zz-habit-dummy")) 2 "two runs")
    (check-equal! (caddr (habit--entry "zz-habit-dummy")) 0 "no key press counted yet")))

(deftest 'habit-hints-save-and-load-round-trip
  "the counts survive a load from the state dir"
  (lambda ()
    (habit--bump "zz-habit-roundtrip" 'runs)
    (habit--bump "zz-habit-roundtrip" 'keys)
    (habit--save!)
    (habit--load!)
    (check-equal! (cadr (habit--entry "zz-habit-roundtrip")) 1 "runs read back")
    (check-equal! (caddr (habit--entry "zz-habit-roundtrip")) 1 "key presses read back")))

(deftest 'habit-hints-self-insert-is-never-named
  "typing letters names no key"
  (lambda ()
    (check-true! (habit--self-insert? "self-insert-command") "self-insert is skipped")))

(deftest 'habit-hints-the-learned-keys-page-opens
  "M-x learned-keys opens a buffer that lists what was learned"
  (lambda ()
    (habit--bump "zz-habit-page" 'runs)
    (run-command "learned-keys")
    (check-true! (buffer-known? " *learned keys*") "the page opened")
    (check-true! (re-match "zz-habit-page" (buffer-text " *learned keys*")) "the page lists the command")))
