;;; r7rs-test.scm --- the R7RS names answer as the Elixir builtins did.

(require 'r7rs)

(domain! 'testing)
(effects! '(read))

(define (t--r7rs-error thunk) (let ((r (try-call thunk))) (and (pair? r) (eq? (car r) 'error))))

(deftest 'r7rs-comparisons
  "any number of arguments, and none is true"
  (lambda ()
    (check-equal! (list (string>=? "b" "a" "a") (string>=? "a" "b") (string>=? "a") (string>=?)) '(#t #f #t #t) "string>=?")
    (check-equal! (list (string-ci<? "a" "B" "c") (string-ci>? "C" "b" "A") (string-ci<=? "a" "A" "b")
                        (string-ci>=? "B" "b" "a") (string-ci<? "B" "a") (string-ci<?))
                  '(#t #t #t #t #f #t) "without case")
    (check-equal! (list (char<? "a" "b" "c") (char<? "b" "a") (char>? "b" "a") (char<=? "a" "a") (char>=? "a" "b")
                        (char-ci=? "a" "A" "a") (char-ci<? "A" "b") (char-ci>? "B" "a"))
                  '(#t #f #t #t #f #t #t #t) "characters")
    (check-equal! (list (boolean=? #t #t #t) (boolean=? #t #f) (boolean=? #f #f) (symbol=? 'a 'a 'a) (symbol=? 'a 'b))
                  '(#t #f #t #t #f) "booleans and symbols")
    (check-true! (t--r7rs-error (lambda () (boolean=? 1 1))) "a number is not a boolean")
    (check-true! (t--r7rs-error (lambda () (symbol=? "a" "a"))) "a string is not a symbol")))

(deftest 'r7rs-characters
  "a character is a string of one character, accents included"
  (lambda ()
    (check-equal! (map char? (list "a" "" "ab" 5 "é")) '(#t #f #f #f #t) "char?")
    (check-equal! (list (char-upcase "é") (char-foldcase "É") (string-foldcase "ÀbC")) '("É" "é" "àbc") "case")
    (check-equal! (map char-upper-case? (list "A" "a" "1" "É" "AB" "" 5)) '(#t #f #f #t #f #f #f) "upper case")
    (check-equal! (map char-lower-case? (list "a" "A" "é" "1" "ß" "ab")) '(#t #f #t #f #t #f) "lower case")
    (check-equal! (map digit-value (list "7" "0" "x" "12" "")) '(7 0 #f #f #f) "digit-value")))

(deftest 'r7rs-copies
  "START and END count characters, and a range past the end is an error"
  (lambda ()
    (check-equal! (list (string-copy "héllo") (string-copy "héllo" 1) (string-copy "héllo" 1 3)) '("héllo" "éllo" "él") "string-copy")
    (check-equal! (list (string->vector "abc") (string->vector "abc" 1 2)) '(("a" "b" "c") ("b")) "string->vector")
    (check-equal! (list (vector->string '("a" "b" "c")) (vector->string '("a" "b" "c") 1)) '("abc" "bc") "vector->string")
    (check-equal! (list (vector-copy '(1 2 3)) (vector-copy '(1 2 3) 1) (vector-copy '(1 2 3) 1 2)) '((1 2 3) (2 3) (2)) "vector-copy")
    (check-equal! (list (vector-append '(1) '(2 3) '()) (vector-append)) '((1 2 3) ()) "vector-append")
    (for-each (lambda (t) (check-true! (t--r7rs-error t) "out of range"))
      (list (lambda () (vector-copy '(1 2) 1 5)) (lambda () (string-copy "ab" -1)) (lambda () (string->vector "ab" 2 1))
            (lambda () (string-copy 5))))))
