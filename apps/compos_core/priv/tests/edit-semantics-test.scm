;;; edit-semantics-test.scm --- the edit surface an agent reaches.
;;;
;;; buffer-replace! was the only edit an agent could make without byte
;;; arithmetic. These are the rest of it, and the errors they answer
;;; with — the error text is the feature: a model that reads "occurs 3
;;; times" fixes its own next call.

(domain! 'testing)
(effects! '(write))

(define (t--edit-buffer text)
  (test-buffer! "*zzedit*" text))

(define (t--drop-edit!) (when (buffer-exists? "*zzedit*") (buffer-kill! "*zzedit*")))

(deftest 'replace-all-replaces-every-occurrence
  "buffer-replace-all! changes them all and says how many"
  (lambda ()
    (let ((buf (t--edit-buffer "a b a b a\n")))
      (check-contains! (buffer-replace-all! buf "a" "X") "replaced 3 occurrences on lines"
                    "three hits are reported")
      (check-equal! (buffer-text buf) "X b X b X\n" "and all three changed")
      (check-contains! (buffer-replace-all! buf "b" "Y") "replaced 2 occurrences on lines"
                    "two hits are reported")
      (check-equal! (buffer-text buf) "X Y X Y X\n" "and both changed")
      (t--drop-edit!))))

(deftest 'editor-replace-string-replaces-every-occurrence
  "the editor replacement pass searches the target buffer, not the minibuffer"
  (lambda ()
    (let ((buf (t--edit-buffer "one two one"))
          (count 0))
      (with-current-buffer buf
        (lambda () (set! count (replace--all! buf "one" "X" 0))))
      (check-equal! count 2 "two matches are replaced")
      (check-equal! (buffer-text buf) "X two X" "the target buffer changes")
      (t--drop-edit!))))

(deftest 'replace-all-is-one-pass
  "one atomic replacement, whatever the number of hits, so one undo
   puts the text back"
  (lambda ()
    (let ((buf (t--edit-buffer "a a a\n")))
      (buffer-replace-all! buf "a" "X")
      (check-equal! (buffer-text buf) "X X X\n" "the pass landed")
      (with-current-buffer buf
        (lambda () (run-command "undo")))
      (check-equal! (buffer-text buf) "a a a\n" "one undo restores the text")
      (t--drop-edit!))))

(deftest 'insert-before-and-after-place-text-around-an-anchor
  "the anchor stays; the text lands on the side you named"
  (lambda ()
    (let ((buf (t--edit-buffer "def two do\n  2\nend\n")))
      (check-contains! (buffer-insert-before! buf "def two" "@doc false\n") "inserted line"
                    "before answers inserted")
      (check-equal! (buffer-text buf) "@doc false\ndef two do\n  2\nend\n"
                    "and the text is above the anchor")
      (check-contains! (buffer-insert-after! buf "end\n" "\ndef three do\n  3\nend\n")
                    "inserted lines" "after answers inserted")
      (check-contains! (buffer-text buf) "def three do" "and the text is below")
      (t--drop-edit!))))

(deftest 'delete-text-takes-exact-unique-text
  "no byte arithmetic: name the text, and it goes"
  (lambda ()
    (let ((buf (t--edit-buffer "keep\ndrop this line\nkeep\n")))
      (check-contains! (buffer-delete-text! buf "drop this line\n") "deleted, now line"
                    "the delete is reported")
      (check-equal! (buffer-text buf) "keep\nkeep\n" "and only that line went")
      (t--drop-edit!))))

(deftest 'every-edit-helper-answers-the-same-errors
  "the error text is the feature, and a refused edit changes nothing"
  (lambda ()
    (let ((buf (t--edit-buffer "a b a\n")))
      (check-true! (string-prefix? "error:" (buffer-replace! buf "zzz" "x")) "replace! refuses missing text")
      (check-true! (string-prefix? "error:" (buffer-replace-all! buf "zzz" "x")) "replace-all! refuses missing text")
      (check-true! (string-prefix? "error:" (buffer-replace! buf "a" "x")) "replace! refuses a repeated text")
      (check-true! (string-prefix? "error:" (buffer-insert-after! buf "a" "x")) "insert-after! refuses a repeated anchor")
      (check-true! (string-prefix? "error:" (buffer-delete-text! buf "a")) "delete-text! refuses a repeated text")
      (check-true! (string-prefix? "error:" (buffer-insert-before! buf "" "x")) "an empty anchor is refused")
      (check-true! (string? (buffer-replace! "zz-no-such-buffer" "a" "b")) "a missing buffer is refused")
      (check-equal! (buffer-text buf) "a b a\n" "not one refusal touched the buffer")
      (t--drop-edit!))))

(deftest 'narrowing-is-a-core-buffer-operation
  "every mode can narrow a region without changing the underlying text"
  (lambda ()
    (let ((buf (t--edit-buffer "zero\none\ntwo\n")))
      (with-current-buffer buf
        (lambda ()
          (buffer-goto! buf 5)
          (set-mark! 9)
          (run-command "narrow-to-region")))
      (check-equal! (buffer-narrow-range buf) '(5 9)
                    "the core command narrows to point and mark")
      (check-equal! (buffer-text buf) "zero\none\ntwo\n"
                    "narrowing never changes buffer access or text")
      (with-current-buffer buf (lambda () (run-command "widen")))
      (check-false! (buffer-narrow-range buf) "the core command widens")
      (t--drop-edit!))))

(deftest 'context-narrowing-is-explicit-and-widen-always-clears-it
  "C-x n N affects the next LLM context; ordinary narrowing does not"
  (lambda ()
    (let ((buf (t--edit-buffer "zero\none\ntwo\n")))
      (with-current-buffer buf
        (lambda ()
          (buffer-goto! buf 5)
          (set-mark! 9)
          (run-command "narrow-context-also")))
      (check-equal! (buffer-narrow-range buf) '(5 9) "the view is narrow")
      (check-equal! (llm-context-range buf) '(5 9) "the model context is narrow")
      (check-equal! (llm-context-text buf (buffer-text buf)) "one\n"
                    "only the selected bytes are sent")
      (with-current-buffer buf (lambda () (run-command "widen")))
      (check-false! (buffer-narrow-range buf) "the view widens")
      (check-false! (llm-context-range buf) "and model context always widens")
      (t--drop-edit!))))

(deftest 'replace-range-version-cas-refuses-stale-version
  "a version-guarded buffer-replace-range! refuses a stale version without editing"
  (lambda ()
    (let* ((buf (t--edit-buffer "one two\n"))
           (v (buffer-version buf)))
      (check-true! (buffer-replace-range! buf 0 3 "ONE" v)
                   "matching version commits")
      (check-equal! (buffer-text buf) "ONE two\n" "the replacement landed")
      (check-false! (buffer-replace-range! buf 0 3 "STALE" v)
                    "stale version refuses")
      (check-equal! (buffer-text buf) "ONE two\n" "the stale edit changed nothing")
      (t--drop-edit!))))
