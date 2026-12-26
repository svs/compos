defmodule Compos.SchemeTest do
  use ExUnit.Case, async: true

  alias Compos.Scheme

  defp run(src) do
    {:ok, val, _} = Scheme.eval_string(Scheme.new(), src)
    val
  end

  test "arithmetic and comparison" do
    assert run("(+ 1 2 3)") == 6
    assert run("(- 10 3 2)") == 5
    assert run("(* 2 3.5)") == 7.0
    assert run("(< 1 2 3)") == true
    assert run("(= 2 2)") == true
  end

  test "define, lambda, closures share state via set!" do
    src = """
    (define (make-counter)
      (let ((n 0))
        (lambda () (set! n (+ n 1)) n)))
    (define c (make-counter))
    (c) (c) (c)
    """

    assert run(src) == 3
  end

  test "recursion is tail-call safe" do
    src = """
    (define (loop n acc) (if (= n 0) acc (loop (- n 1) (+ acc 1))))
    (loop 100000 0)
    """

    assert run(src) == 100_000
  end

  test "prelude: map / filter / fold" do
    assert run("(map (lambda (x) (* x x)) '(1 2 3))") == [1, 4, 9]
    assert run("(filter (lambda (x) (> x 1)) '(0 1 2 3))") == [2, 3]
    assert run("(fold + 0 '(1 2 3 4))") == 10
  end

  test "dotted pairs read, print, and bind rest formals" do
    assert run("'(1 . 2)") == [1 | 2]
    assert run("'(1 2 . 3)") == [1, 2 | 3]
    assert run("'(1 . (2 3))") == [1, 2, 3]
    assert run("(list (car (cons 1 2)) (cdr (cons 1 2)) (pair? (cons 1 2)) (list? (cons 1 2)))") == [1, 2, true, false]
    assert run("(assoc 'b '((a . 1) (b . 2)))") == [{:sym, "b"} | 2]
    assert run("(last-pair '(1 2 . 3))") == [2 | 3]
    assert Compos.Scheme.Printer.print(run("'(a b . c)")) == "(a b . c)"
    assert run("(define (f a . r) (list a r)) (f 1 2 3)") == [1, [2, 3]]
    assert run("((lambda r r) 1 2)") == [1, 2]
    assert {:error, _} = Scheme.eval_string(Scheme.new(), "'(. a)")
    assert {:error, _} = Scheme.eval_string(Scheme.new(), "'(a . b c)")
  end

  test "prelude: list accessors, list?, any and every" do
    assert run("(list (cadddr '(1 2 3 4 5)) (cdddr '(1 2 3 4 5)) (caar '((1 2) 3)) (cdar '((1 2) 3)))") == [4, [4, 5], 1, [2]]
    assert run("(list (list? '()) (list? '(1 2)) (list? \"x\") (list? 3))") == [true, true, false, false]
    assert run("(list (any (lambda (x) (and (> x 2) x)) '(1 2 3 4)) (any (lambda (x) (> x 9)) '(1 2)))") == [3, false]
    assert run("(list (every (lambda (x) (> x 0)) '(1 2)) (every (lambda (x) (> x 1)) '(1 2)) (every (lambda (x) #f) '()))") == [true, false, true]
    assert run("(list (last '(1 2 3)) (last-pair '(1 2 3)))") == [3, [3]]
  end

  test "string escapes reach the bytes a protocol needs" do
    # \n and \t were already here; a line protocol needs CR, and a binary
    # one needs every byte. Without these a package cannot speak CRLF.
    assert run(~S|"a\nb"|) == "a\nb"
    assert run(~S|"a\tb"|) == "a\tb"
    assert run(~S|"a\rb"|) == "a\rb"
    assert run(~S|"a\r\nb"|) == "a\r\nb"
    assert run(~S|"\\"|) == "\\"
    assert run(~S|"a\"b"|) == ~s|a"b|
  end

  test "the hex escape yields one raw byte, NUL and high bytes included" do
    assert run(~S|"\x41;"|) == "A"
    assert run(~S|"\x00;"|) == <<0>>
    assert run(~S|"\xff;"|) == <<255>>
    assert run(~S|"\x00;Q\xff;"|) == <<0, ?Q, 255>>
    # uppercase digits and a codepoint above one byte
    assert run(~S|"\x0D;\x0A;"|) == "\r\n"
    assert run(~S|"\x3bb;"|) == "λ"
  end

  test "a hex escape without its terminator is an error, not a silent literal" do
    # The reader raises; eval_string answers with the message, like every
    # other error a caller can hit.
    assert {:error, _} = Scheme.eval_string(Scheme.new(), ~S|"\x41"|)
    assert {:error, _} = Scheme.eval_string(Scheme.new(), ~S|"\xzz;"|)
  end

  test "byte accessors read and build a binary protocol message" do
    assert run(~S|(string-byte "ABC" 0)|) == 65
    assert run(~S|(string-byte "ABC" 2)|) == 67
    assert run(~S|(string-byte "ABC" 9)|) == false
    assert run(~S|(string-bytes "AB")|) == [65, 66]
    assert run(~S|(string-bytes "ABCD" 1 3)|) == [66, 67]
    assert run(~S|(bytes->string (list 65 0 255))|) == <<65, 0, 255>>
  end

  test "integers cross the byte boundary both ways" do
    # a PostgreSQL Int32 length: big-endian by default
    assert run(~S|(bytes->integer "\x00;\x00;\x00;\x12;" 0 4)|) == 18
    assert run(~S|(bytes->integer "\x12;\x00;\x00;\x00;" 0 4 "little")|) == 18
    assert run(~S|(integer->bytes 18 4)|) == <<0, 0, 0, 18>>
    assert run(~S|(integer->bytes 18 4 "little")|) == <<18, 0, 0, 0>>
    # the round trip a length prefix actually needs
    assert run(~S|(bytes->integer (integer->bytes 99999 4) 0 4)|) == 99_999
  end

  test "a byte operation that cannot fit says so" do
    # eval errors come back as {:error, msg}; the run/1 helper matches :ok
    assert {:error, m1} = Scheme.eval_string(Scheme.new(), ~S|(integer->bytes 256 1)|)
    assert m1 =~ "does not fit"
    assert {:error, m2} = Scheme.eval_string(Scheme.new(), ~S|(bytes->integer "ab" 0 4)|)
    assert m2 =~ "out of"
    assert {:error, m3} = Scheme.eval_string(Scheme.new(), ~S|(bytes->string (list 300))|)
    assert m3 =~ "not a byte"
  end

  test "strings and symbols" do
    assert run(~s{(string-append "a" "b" "c")}) == "abc"
    assert run(~s{(string-contains? "hello" "ell")}) == true
    assert run("(symbol->string 'foo)") == "foo"
    assert run("'foo") == {:sym, "foo"}
  end

  test "string=? compares every string to the first" do
    assert run(~s{(string=? "a" "a")}) == true
    assert run(~s{(string=? "a" "a" "a")}) == true
    assert run(~s{(string=? "a" "b")}) == false
    assert run(~s{(string=? "a" "a" "b")}) == false
  end

  test "format builds a string from its directives" do
    assert run(~s{(format "~a has ~s tabs" "chrome" 42)}) == "chrome has 42 tabs"
    # ~a shows a string bare, ~s keeps the quotes that make it readable back
    assert run(~s{(format "~s vs ~a" "hi" "hi")}) == ~s{"hi" vs hi}
    assert run(~s{(format "a~%b")}) == "a\nb"
    assert run(~s{(format "100~~")}) == "100~"
    assert run(~s{(format "~a" '(1 "a" b))}) == ~s{(1 "a" b)}
  end

  test "a format string that does not match its arguments says so" do
    # eval errors come back as {:error, msg}; the run/1 helper matches :ok
    assert {:error, m1} = Scheme.eval_string(Scheme.new(), ~s{(format "~a ~a" "one")})
    assert m1 =~ "no argument for ~a"
    assert {:error, m2} = Scheme.eval_string(Scheme.new(), ~s{(format "~a" "one" "two")})
    assert m2 =~ "unused argument"
    assert {:error, m3} = Scheme.eval_string(Scheme.new(), ~s{(format "~q" 1)})
    assert m3 =~ "unknown directive ~q"
  end

  test "string-edit-distance is the Levenshtein distance" do
    assert run(~s{(string-edit-distance "kitten" "sitting")}) == 3
    assert run(~s{(string-edit-distance "" "abc")}) == 3
    assert run(~s{(string-edit-distance "abc" "")}) == 3
    assert run(~s{(string-edit-distance "same" "same")}) == 0
    assert run(~s{(string-edit-distance "forward-line!" "forward-line")}) == 1
  end

  test "quote, let, and/or" do
    assert run("'(1 2 3)") == [1, 2, 3]
    assert run("(let ((a 1) (b 2)) (+ a b))") == 3
    assert run("(and 1 2 3)") == 3
    assert run("(or #f 7)") == 7
    assert run("(and #f (error \"never\"))") == false
  end

  test "host primitives injection and register/2" do
    interp = Scheme.new(primitives: %{"shout" => fn [s] -> String.upcase(s) end})
    {:ok, val, interp} = Scheme.eval_string(interp, ~s{(shout "hey")})
    assert val == "HEY"

    interp = Scheme.register(interp, %{"twice" => fn [n] -> n * 2 end})
    {:ok, val, _} = Scheme.eval_string(interp, "(twice 21)")
    assert val == 42
  end

  test "errors are returned, not raised" do
    assert {:error, msg} = Scheme.eval_string(Scheme.new(), "(nope 1)")
    assert msg =~ "unbound"
    assert {:error, _} = Scheme.eval_string(Scheme.new(), "(car '())")
    assert {:error, _} = Scheme.eval_string(Scheme.new(), "(+ 1")
  end

  test "printer round-trips" do
    assert Scheme.print(run("'(1 \"a\" foo #t)")) == ~s{(1 "a" foo #t)}
  end

  test "defun supports Scheme and Emacs syntax, docstrings, and optional/rest params" do
    assert run("""
           (defun (add a b) "Add A and B." (+ a b))
           (add 20 22)
           """) == 42

    assert run("""
           (defun mul (a b) "Multiply A and B." (* a b))
           (mul 6 7)
           """) == 42

    # a sole string body is the return value, not a docstring
    assert run("""
           (defun (greeting) "hello")
           (greeting)
           """) == "hello"

    assert run("""
           (defun (opt-rest a &optional b &rest more) "Opts." (list a b more))
           (opt-rest 1 2 3 4)
           """) == [1, 2, [3, 4]]

    # interactive form passes through cleanly when defun--register! is absent
    assert run("""
           (defun (step n) "Step." (interactive 'p) (+ n 1))
           (step 5)
           """) == 6
  end

  test "defun delegates registration to defun--register! when bound" do
    code = """
    (define seen '())
    (define (defun--register! name params doc spec fn &optional decl)
      (set! seen (cons (list name params doc spec (fn 3) decl) seen))
      name)
    (define (interactive &rest codes) (cons 'interactive codes))
    (defun (f a &optional b) "Doc f." (declare (domain data) (effects pure)) (+ a (if b b 0)))
    (defun g (n) "Doc g." (declare (domain editing) (effects write)) (interactive 'p) (* n 2))
    (reverse seen)
    """

    assert run(code) == [
             [
               {:sym, "f"},
               [{:sym, "a"}, {:sym, "&optional"}, {:sym, "b"}],
               "Doc f.",
               false,
               3,
               [[{:sym, "domain"}, {:sym, "data"}], [{:sym, "effects"}, {:sym, "pure"}]]
             ],
             [
               {:sym, "g"},
               [{:sym, "n"}],
               "Doc g.",
               [{:sym, "interactive"}, {:sym, "p"}],
               6,
               [[{:sym, "domain"}, {:sym, "editing"}], [{:sym, "effects"}, {:sym, "write"}]]
             ]
           ]
  end
end
