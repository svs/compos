;;; evil-test.scm --- evil-local-mode through the key dispatcher.
;;;
;;; Each test makes a buffer, turns evil-local-mode on, and hands its keys
;;; to evil-dispatch!, the entry every evil key command calls.

(domain! 'testing)
(effects! '(write))

(define (et-buffer! text)
  (let ((b (test-buffer! "zz-evil" text)))
    (with-current-buffer b (lambda () (goto-char! 0)))
    (enable-minor-mode! b "evil-local-mode")
    (set! *et-buf* b)
    b))

(define *et-buf* #f)
(define (et-key! k) (with-current-buffer *et-buf* (lambda () (evil-dispatch! k))))
(define (et-keys! . keys) (for-each et-key! keys))
(define (et-type! s)
  (let loop ((i 0))
    (when (< i (string-length s))
      (et-key! (substring s i (+ i 1)))
      (loop (+ i 1)))))
(define (et-point b) (with-current-buffer b (lambda () (point))))
(define (et-state b) (buffer-local-value 'evil-state b))
(define (et-done! b) (disable-minor-mode! b "evil-local-mode") (buffer-kill! b))

(deftest 'evil-i-inserts-and-esc-returns-to-normal
  "starts in normal; i enters insert, ESC returns to normal on the last char"
  (lambda ()
    (let ((b (et-buffer! "abc\n")))
      (check-equal! (et-state b) "normal" "starts normal")
      (et-keys! "i")
      (check-equal! (et-state b) "insert" "i inserts")
      (et-type! "xy")
      (check-equal! (buffer-text b) "xyabc\n" "typed text lands")
      (et-keys! "ESC")
      (check-equal! (et-state b) "normal" "ESC is normal")
      (check-equal! (et-point b) 1 "ESC steps back onto the last insert")
      (et-done! b))))

(deftest 'evil-normal-letters-do-not-self-insert
  "a letter with no command in normal state inserts nothing"
  (lambda ()
    (let ((b (et-buffer! "abc\n")))
      (et-type! "zq")
      (check-equal! (buffer-text b) "abc\n" "unchanged")
      (et-done! b))))

(deftest 'evil-dd-and-p-are-linewise
  "dd deletes the line into the register; p pastes it below"
  (lambda ()
    (let ((b (et-buffer! "one\ntwo\nthree\n")))
      (et-type! "dd")
      (check-equal! (buffer-text b) "two\nthree\n" "dd")
      (et-type! "p")
      (check-equal! (buffer-text b) "two\none\nthree\n" "p below")
      (check-equal! (et-point b) 4 "point on the pasted line")
      (et-done! b))))

(deftest 'evil-a-A-o-insert-around-the-cursor
  "a appends after the cursor, A at end of line, o opens a line below"
  (lambda ()
    (let ((b (et-buffer! "ab\ncd\n")))
      (et-keys! "a") (et-type! "X") (et-keys! "ESC")
      (check-equal! (buffer-text b) "aXb\ncd\n" "a")
      (et-keys! "A") (et-type! "Y") (et-keys! "ESC")
      (check-equal! (buffer-text b) "aXbY\ncd\n" "A")
      (et-keys! "o") (et-type! "new") (et-keys! "ESC")
      (check-equal! (buffer-text b) "aXbY\nnew\ncd\n" "o")
      (et-done! b))))

(deftest 'evil-line-motions-and-counts
  "h l 0 $ ^ move within the line; counts repeat them; j goes down"
  (lambda ()
    (let ((b (et-buffer! "  hello world\nsecond line\n")))
      (et-type! "$") (check-equal! (et-point b) 13 "$")
      (et-type! "0") (check-equal! (et-point b) 0 "0")
      (et-type! "^") (check-equal! (et-point b) 2 "^")
      (et-type! "3l") (check-equal! (et-point b) 5 "3l")
      (et-type! "2h") (check-equal! (et-point b) 3 "2h")
      (et-type! "j0") (check-equal! (et-point b) 14 "j0")
      (et-done! b))))

(deftest 'evil-word-motions
  "w b e with vim word semantics: punctuation is its own word"
  (lambda ()
    (let ((b (et-buffer! "foo bar-baz qux\n")))
      (et-type! "w") (check-equal! (et-point b) 4 "w")
      (et-type! "w") (check-equal! (et-point b) 7 "w onto -")
      (et-type! "2w") (check-equal! (et-point b) 12 "2w")
      (et-type! "b") (check-equal! (et-point b) 8 "b")
      (et-type! "0e") (check-equal! (et-point b) 2 "e is inclusive")
      (et-done! b))))

(deftest 'evil-gg-and-G-with-counts
  "G goes to the last line, gg to the first, a count to that line"
  (lambda ()
    (let ((b (et-buffer! "one\ntwo\nthree\nfour\n")))
      (et-type! "G") (check-true! (>= (et-point b) 18) "G")
      (et-type! "gg") (check-equal! (et-point b) 0 "gg")
      (et-type! "3G") (check-equal! (et-point b) 8 "3G")
      (et-type! "2gg") (check-equal! (et-point b) 4 "2gg")
      (et-done! b))))

(deftest 'evil-f-t-and-semicolon
  "f and t find a char on the line; ; repeats; a count finds the nth"
  (lambda ()
    (let ((b (et-buffer! "abcabca\n")))
      (et-type! "fa") (check-equal! (et-point b) 3 "fa")
      (et-type! ";") (check-equal! (et-point b) 6 ";")
      (et-type! "0tc") (check-equal! (et-point b) 1 "tc")
      (et-type! "02fa") (check-equal! (et-point b) 6 "2fa")
      (et-done! b))))

(deftest 'evil-dw-fills-the-register
  "dw deletes a word and its space into the unnamed register"
  (lambda ()
    (let ((b (et-buffer! "foo bar\n")))
      (et-type! "dw")
      (check-equal! (buffer-text b) "bar\n" "dw")
      (check-equal! *evil-reg* "foo " "register")
      (et-done! b))))

(deftest 'evil-2dd-and-P
  "2dd deletes two lines; P pastes them above"
  (lambda ()
    (let ((b (et-buffer! "one\ntwo\nthree\n")))
      (et-type! "2dd") (check-equal! (buffer-text b) "three\n" "2dd")
      (et-type! "P") (check-equal! (buffer-text b) "one\ntwo\nthree\n" "P")
      (et-done! b))))

(deftest 'evil-cw-is-ce
  "cw changes to the end of the word and enters insert"
  (lambda ()
    (let ((b (et-buffer! "foo bar\n")))
      (et-type! "cw") (check-equal! (et-state b) "insert" "insert")
      (et-type! "zap") (et-keys! "ESC")
      (check-equal! (buffer-text b) "zap bar\n" "changed")
      (et-done! b))))

(deftest 'evil-D-and-dG
  "D deletes to the end of the line, dG to the end of the buffer"
  (lambda ()
    (let ((b (et-buffer! "hello there\nrest\nmore\n")))
      (et-type! "3l") (et-keys! "D")
      (check-equal! (buffer-text b) "hel\nrest\nmore\n" "D")
      (et-type! "j") (et-type! "dG")
      (check-equal! (buffer-text b) "hel\n" "dG")
      (et-done! b))))

(deftest 'evil-x-count-and-yy-p
  "3x deletes three chars; yy p duplicates the line"
  (lambda ()
    (let ((b (et-buffer! "abcdef\n")))
      (et-type! "3x") (check-equal! (buffer-text b) "def\n" "3x")
      (et-type! "yyp") (check-equal! (buffer-text b) "def\ndef\n" "yyp")
      (et-done! b))))

(deftest 'evil-diw-and-daw
  "diw deletes the inner word, daw the word and a space"
  (lambda ()
    (let ((b (et-buffer! "foo bar baz\n")))
      (et-type! "5l") (et-type! "diw")
      (check-equal! (buffer-text b) "foo  baz\n" "diw")
      (et-done! b))
    (let ((b (et-buffer! "foo bar baz\n")))
      (et-type! "5l") (et-type! "daw")
      (check-equal! (buffer-text b) "foo baz\n" "daw")
      (et-done! b))))

(deftest 'evil-r-tilde-J
  "r replaces a char, ~ toggles its case, J joins the lines"
  (lambda ()
    (let ((b (et-buffer! "cat\ndog\n")))
      (et-type! "rb") (check-equal! (buffer-text b) "bat\ndog\n" "r")
      (et-type! "~") (check-equal! (buffer-text b) "Bat\ndog\n" "~")
      (et-type! "J") (check-equal! (buffer-text b) "Bat dog\n" "J")
      (et-done! b))))

(deftest 'evil-u-walks-back
  "repeated u walks history instead of toggling into redo"
  (lambda ()
    (let ((b (et-buffer! "one two three\n")))
      (et-type! "dw") (et-type! "dw")
      (check-equal! (buffer-text b) "three\n" "two deletes")
      (et-type! "u") (check-equal! (buffer-text b) "two three\n" "first u")
      (et-type! "u") (check-equal! (buffer-text b) "one two three\n" "second u")
      (et-done! b))))

(deftest 'evil-insert-run-undoes-as-one
  "an insert run is one undo step"
  (lambda ()
    (let ((b (et-buffer! "start\n")))
      (et-keys! "A") (et-type! " and more") (et-keys! "ESC")
      (check-equal! (buffer-text b) "start and more\n" "inserted")
      (et-type! "u") (check-equal! (buffer-text b) "start\n" "one undo")
      (et-done! b))))

(deftest 'evil-visual-charwise-and-linewise
  "v with a motion then d deletes inclusively; V j d deletes whole lines"
  (lambda ()
    (let ((b (et-buffer! "hello world\n")))
      (et-type! "ve") (check-equal! (et-state b) "visual" "visual")
      (et-type! "d") (check-equal! (buffer-text b) " world\n" "vd")
      (check-equal! (et-state b) "normal" "back to normal")
      (et-done! b))
    (let ((b (et-buffer! "one\ntwo\nthree\n")))
      (et-type! "Vjd") (check-equal! (buffer-text b) "three\n" "Vjd")
      (et-done! b))))

(deftest 'evil-visual-yank-and-paste
  "v l y yanks two chars; $ p pastes them after the cursor"
  (lambda ()
    (let ((b (et-buffer! "abc\n")))
      (et-type! "vly") (check-equal! *evil-reg* "ab" "yanked")
      (et-type! "$p") (check-equal! (buffer-text b) "abcab\n" "pasted")
      (et-done! b))))

(deftest 'evil-search-n-repeats-and-wraps
  "a / search lands on the match; n repeats it and wraps"
  (lambda ()
    (let ((b (et-buffer! "alpha beta\ngamma beta\n")))
      ;; what RET at the / prompt does: remember the query, jump
      (with-current-buffer b
        (lambda ()
          (set! *evil-search* "beta")
          (set! *evil-search-dir* 1)
          (evil--search-jump "beta" 1 (point))))
      (check-equal! (et-point b) 6 "/beta")
      (et-type! "n") (check-equal! (et-point b) 17 "n")
      (et-type! "n") (check-equal! (et-point b) 6 "n wraps")
      (et-done! b))))

(deftest 'evil-backward-search-wraps-at-the-top
  "? from the top wraps to the last match"
  (lambda ()
    (let ((b (et-buffer! "alpha beta\ngamma beta\n")))
      (with-current-buffer b (lambda () (evil--search-jump "beta" -1 (point))))
      (check-equal! (et-point b) 17 "?beta")
      (et-done! b))))

(deftest 'evil-ex-line-and-command
  ": with a number goes to that line; any M-x name runs"
  (lambda ()
    (let ((b (et-buffer! "one\ntwo\nthree\n")))
      (with-current-buffer b (lambda () (evil--ex-run "3")))
      (check-equal! (et-point b) 8 ":3")
      (with-current-buffer b (lambda () (evil--ex-run "beginning-of-buffer")))
      (check-equal! (et-point b) 0 ":beginning-of-buffer")
      (et-done! b))))

(deftest 'evil-off-is-passthrough
  "with evil-local-mode off, keys self-insert and the state label goes"
  (lambda ()
    (let ((b (et-buffer! "\n")))
      (disable-minor-mode! b "evil-local-mode")
      (et-type! "hi")
      (check-equal! (buffer-text b) "hi\n" "self-inserted")
      (check-false! (buffer-local-value 'modeline-info b) "no state label")
      (buffer-kill! b))))

(deftest 'evil-restore-keeps-the-saved-state
  "restore-minor-modes! re-runs the setup and keeps the state it finds"
  (lambda ()
    (let ((b (et-buffer! "text\n")))
      (et-keys! "i")
      (restore-minor-modes! b)
      (check-equal! (et-state b) "insert" "state kept")
      (check-equal! (buffer-local-value 'modeline-info b) "INSERT" "label kept")
      (et-keys! "ESC")
      (check-equal! (et-state b) "normal" "ESC still works")
      (et-done! b))))
