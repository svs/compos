;;; imenu-test.scm --- imenu on the outline contract.
;;;
;;; The index is (code-outline BUF) — or the morg headings — never a
;;; per-language query table.

(domain! 'testing)
(effects! '(write))

(define t--imenu-buf "zzimenu-test.py")

(define (t--imenu-py!)
  (test-buffer! t--imenu-buf
    "def alpha():\n    return 1\n\ndef beta():\n    return 2\n"))

(effects! '(read))

(define (t--imenu-names rows) (map (lambda (r) (caddr r)) rows))
(define (t--imenu-kinds rows) (map (lambda (r) (cadr r)) rows))
(define (t--imenu-labels cands) (map car cands))
(define (t--imenu-hints cands) (map caddr cands))

(effects! '(write))

(deftest 'the-imenu-index-is-the-outline
  "every buffer answers, because every buffer has an outline"
  (lambda ()
    (t--imenu-py!)
    (let ((rows (imenu-rows t--imenu-buf)))
      (check-true! (member "alpha" (t--imenu-names rows)) "the first definition")
      (check-true! (member "beta" (t--imenu-names rows)) "the second definition")
      (check-true! (member "block" (t--imenu-kinds rows)) "the outline kind"))
    (buffer-kill! t--imenu-buf)))

(deftest 'imenu-candidates-carry-kind-and-line
  "a repeated name carries its line, so every row stays reachable"
  (lambda ()
    (let ((cands (imenu--candidates
                   '((1 "block" "bar" "def bar") (5 "block" "bar" "def bar")
                     (9 "block" "baz" "")))))
      (check-true! (member "bar (L5)" (t--imenu-labels cands)) "the repeat carries its line")
      (check-true! (member "bar" (t--imenu-labels cands)) "the first keeps the plain name")
      (check-true! (member "baz" (t--imenu-labels cands)) "a name seen once stays plain")
      (check-contains! (car (t--imenu-hints cands)) "block · L1"
                       "the hint names kind and line"))))

(deftest 'a-morg-buffer-indexes-its-headings
  "the headings are the index, and the body is not"
  (lambda ()
    (test-buffer! t--imenu-buf "# One\nbody\n## Two\n")
    (buffer-set-local! t--imenu-buf 'mode-name "morg-mode")
    (let ((names (t--imenu-names (imenu-rows t--imenu-buf))))
      (check-true! (member "# One" names) "the first heading")
      (check-true! (member "## Two" names) "the second heading")
      (check-false! (member "body" names) "the body is not a heading"))
    (buffer-kill! t--imenu-buf)))

(deftest 'an-empty-buffer-reports-instead-of-prompting
  "no definitions means a message, not a minibuffer"
  (lambda ()
    (test-buffer! t--imenu-buf "")
    (check-equal! (imenu-rows t--imenu-buf) '() "no rows")
    (let ((mark (string-length (messages-text))))
      (with-current-buffer t--imenu-buf (lambda () (run-command "imenu")))
      (let ((said (messages-text)))
        (check-true! (> (string-length (substring said mark (string-length said))) 0)
                         "the command reports instead of prompting")))
    (buffer-kill! t--imenu-buf)))

(deftest 'imenu-previews-the-item-as-the-highlight-moves
  "the highlight puts point on the definition, in the window you came from"
  (lambda ()
    (t--imenu-py!)
    (switch-to-buffer! t--imenu-buf)
    (buffer-goto! t--imenu-buf 0)
    (with-current-buffer t--imenu-buf (lambda () (run-command "imenu")))
    (check-true! (minibuffer-active?) "the prompt is up")
    (run-command "minibuffer-next-candidate")
    (let ((moved (buffer-point t--imenu-buf)))
      (minibuffer-cancel!)
      (check-true! (> moved 0) "the highlight moved point off the first line"))
    (buffer-kill! t--imenu-buf)))

(deftest 'imenu-on-elixir-indexes-definitions-without-doc-attributes
  "@doc, @moduledoc, @impl, and directives stay out; functions lead the tabs"
  (lambda ()
    (let ((buf "zzimenu-elixir.ex"))
      (test-buffer! buf
        (string-append
          "defmodule ZzElixir do\n"
          "  @moduledoc \"Demo module.\"\n"
          "  alias Foo.Bar\n"
          "  require Logger\n"
          "  @limit 10\n"
          "  @type item :: atom()\n"
          "  @doc \"\"\"\n"
          "  Compute one.\n"
          "  \"\"\"\n"
          "  @impl true\n"
          "  def one(x), do: x + 1\n"
          "  defp helper(x), do: x\n"
          "  defstruct name: nil\n"
          "end\n"))
      (buffer-set-local! buf 'mode-name "elixir-mode")
      (buffer-set-local! buf 'ts-lang "elixir")
      (let* ((rows (imenu-rows buf))
             (names (t--imenu-names rows)))
        (check-false! (member "doc" names) "@doc is not an entry")
        (check-false! (member "moduledoc" names) "@moduledoc is not an entry")
        (check-false! (member "true" names) "@impl true is not an entry")
        (check-false! (member "alias" names) "alias is not an entry")
        (check-false! (member "require" names) "require is not an entry")
        (check-true! (member '(11 "function" "one" "Compute one.") rows)
                     "def has kind function and keeps its @doc")
        (check-true! (member '(12 "function" "helper" "defp helper(x), do: x") rows)
                     "defp has kind function")
        (check-true! (member '(13 "module" "defstruct" "defstruct name: nil") rows)
                     "defstruct has kind module")
        (check-true! (member '(6 "type" "item" "@type item :: atom()") rows)
                     "@type has kind type and its name")
        (check-true! (member '(5 "attribute" "limit" "@limit 10") rows)
                     "@limit has kind attribute"))
      (switch-to-buffer! buf)
      (buffer-goto! buf 0)
      (with-current-buffer buf (lambda () (run-command "imenu")))
      (check-true! (minibuffer-active?) "imenu opened")
      (check-equal! (minibuffer-selected) "one"
                    "imenu opens on the functions tab, not attributes or doc")
      (minibuffer-cancel!)
      (buffer-kill! buf))))
