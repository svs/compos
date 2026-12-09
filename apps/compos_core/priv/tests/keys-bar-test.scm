;;; keys-bar-test.scm — the keymap card every list-mode buffer carries.

(domain! 'testing)
(effects! '(write execute))

(define (t--keys-bar buf)
  (car (list-keys-bar-blocks buf)))

(define (t--keys-bar-lines blocks)
  ;; the card's lines: the row keys, then the view keys when the mode lists any
  (filter (lambda (b) (string-prefix? "keys-line" (or (plist-get b 'class) "")))
          (plist-get blocks 'children)))

(define (t--keys-bar-more blocks)
  ;; the word of the `?` control: it leads the folded line and ends the open card
  (let* ((kids (apply append (map (lambda (l) (plist-get l 'children)) (t--keys-bar-lines blocks))))
         (more (car (filter (lambda (k) (equal? (plist-get k 'class) "keys-more")) kids))))
    (cadr (cadr (plist-get more 'segs)))))

(deftest 'a-list-buffer-carries-its-mode-keys-on-a-card
  "the mode declares the main keys as its footer; the folded card leads with ? more"
  (lambda ()
    (let ((buf "*zz-keys-bar*"))
      (test-buffer! buf "")
      (with-current-buffer buf (lambda () (set-mode! "ibuffer-mode")))
      (let ((bar (t--keys-bar buf)))
        (check-equal! (plist-get bar 'tag) "c-keys-bar" "the card is one block")
        (check-equal! (plist-get bar 'class) "c-keys-bar compact" "folded at first")
        (check-equal! (length (t--keys-bar-lines bar)) 1 "one line, clamped to two rows")
        (check-equal! (t--keys-bar-more bar) "more" "? more leads it")
        ;; every pressable key is one element, so it is always one colour
        (let* ((line (car (plist-get bar 'children)))
               (strip (cadr (plist-get line 'children)))
               (row (car (plist-get strip 'children)))
               (key (car (plist-get row 'segs))))
          (check-equal! (caddr key) "c-action-key" "a key draws as c-action-key")))
      (buffer-kill! buf))))

(deftest 'question-mark-opens-the-card-then-the-whole-map
  "? opens the card a little, ? again shows the whole map, a third ? folds it"
  (lambda ()
    (let ((buf "*zz-keys-bar-grow*"))
      (test-buffer! buf "")
      (with-current-buffer buf (lambda () (set-mode! "ibuffer-mode")))
      (with-current-buffer buf (lambda () (run-command "list-keys-toggle")))
      (let ((bar (t--keys-bar buf)))
        (check-equal! (plist-get bar 'class) "c-keys-bar expanded" "the card opened")
        (check-equal! (t--keys-bar-more bar) "all" "and offers every key")
        (check-equal! (length (plist-get bar 'children)) (length (t--keys-bar-lines bar)) "no grid of the whole map yet"))
      (with-current-buffer buf (lambda () (run-command "list-keys-toggle")))
      (let ((bar (t--keys-bar buf))
            (grids (list-keys-grids buf)))
        (check-equal! (plist-get bar 'class) "c-keys-bar expanded all" "the second ? shows the whole map")
        (check-equal! (t--keys-bar-more bar) "fewer" "and offers to fold")
        (check-true! (> (length (plist-get bar 'children)) (length (t--keys-bar-lines bar))) "a grid per keymap follows")
        (check-equal! (car (car grids)) "ibuffer" "the mode's own map leads")
        (check-equal! (car (car (reverse grids))) "list" "every list's map closes"))
      (with-current-buffer buf (lambda () (run-command "list-keys-toggle")))
      (check-equal! (plist-get (t--keys-bar buf) 'class) "c-keys-bar compact" "the third ? folds it back")
      (buffer-kill! buf))))

(deftest 'a-list-without-a-footer-carries-no-card
  "a mode that declared no keys gets no card, not an empty one"
  (lambda ()
    (let ((buf "*zz-keys-bar-none*"))
      (test-buffer! buf "")
      (check-false! (list-keys-bar-blocks buf) "no footer, no card")
      (buffer-kill! buf))))
