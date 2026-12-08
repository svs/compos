;;; r7rs.scm --- the R7RS-small names the editor itself never calls.
;;;
;;; Agents reach for them first, so they exist. A character is a string of
;;; one character and a vector is a list, so each name is thin: it calls a
;;; builtin that the editor does use.

(domain! 'data)
(effects! '(pure))

;; the elements START..END of LST, as the R7RS copy procedures take them
(define (r7rs--slice lst range)
  (let* ((n (length lst))
         (start (if (pair? range) (car range) 0))
         (end (if (and (pair? range) (pair? (cdr range))) (cadr range) n)))
    (if (or (< start 0) (< end start) (> end n))
        (error "index range out of bounds")
        (take (list-tail lst start) (- end start)))))

(define (r7rs--fold-case strings) (map string-downcase strings))

;;; --- comparing ---------------------------------------------------------------

;;;###autoload
(define (string>=? . strings)
  "(string>=? S ...) — true if no string sorts before the next"
  (apply string<=? (reverse strings)))
(public! 'string>=? "(string>=? S ...) — true if no string sorts before the next")

;;;###autoload
(define (string-ci<? . strings)
  "(string-ci<? S ...) — string<? with case ignored"
  (apply string<? (r7rs--fold-case strings)))
(public! 'string-ci<? "(string-ci<? S ...) — string<? with case ignored")

;;;###autoload
(define (string-ci>? . strings)
  "(string-ci>? S ...) — string>? with case ignored"
  (apply string>? (r7rs--fold-case strings)))
(public! 'string-ci>? "(string-ci>? S ...) — string>? with case ignored")

;;;###autoload
(define (string-ci<=? . strings)
  "(string-ci<=? S ...) — string<=? with case ignored"
  (apply string<=? (r7rs--fold-case strings)))
(public! 'string-ci<=? "(string-ci<=? S ...) — string<=? with case ignored")

;;;###autoload
(define (string-ci>=? . strings)
  "(string-ci>=? S ...) — string>=? with case ignored"
  (apply string>=? (r7rs--fold-case strings)))
(public! 'string-ci>=? "(string-ci>=? S ...) — string>=? with case ignored")

;;;###autoload
(define (char<? . chars)
  "(char<? C ...) — true if each character comes before the next"
  (apply string<? chars))
(public! 'char<? "(char<? C ...) — true if each character comes before the next")

;;;###autoload
(define (char>? . chars)
  "(char>? C ...) — true if each character comes after the next"
  (apply string>? chars))
(public! 'char>? "(char>? C ...) — true if each character comes after the next")

;;;###autoload
(define (char<=? . chars)
  "(char<=? C ...) — true if no character comes after the next"
  (apply string<=? chars))
(public! 'char<=? "(char<=? C ...) — true if no character comes after the next")

;;;###autoload
(define (char>=? . chars)
  "(char>=? C ...) — true if no character comes before the next"
  (apply string>=? chars))
(public! 'char>=? "(char>=? C ...) — true if no character comes before the next")

;;;###autoload
(define (char-ci=? . chars)
  "(char-ci=? C ...) — char=? with case ignored"
  (apply string-ci=? chars))
(public! 'char-ci=? "(char-ci=? C ...) — char=? with case ignored")

;;;###autoload
(define (char-ci<? . chars)
  "(char-ci<? C ...) — char<? with case ignored"
  (apply string-ci<? chars))
(public! 'char-ci<? "(char-ci<? C ...) — char<? with case ignored")

;;;###autoload
(define (char-ci>? . chars)
  "(char-ci>? C ...) — char>? with case ignored"
  (apply string-ci>? chars))
(public! 'char-ci>? "(char-ci>? C ...) — char>? with case ignored")

;;;###autoload
(define (boolean=? a . rest)
  "(boolean=? A B ...) — true if every boolean is the same"
  (if (boolean? a) (every (lambda (b) (eq? a b)) rest) (error "boolean=?: not a boolean")))
(public! 'boolean=? "(boolean=? A B ...) — true if every boolean is the same")

;;;###autoload
(define (symbol=? a . rest)
  "(symbol=? A B ...) — true if every symbol is the same"
  (if (symbol? a) (every (lambda (b) (eq? a b)) rest) (error "symbol=?: not a symbol")))
(public! 'symbol=? "(symbol=? A B ...) — true if every symbol is the same")

;;; --- characters --------------------------------------------------------------

;;;###autoload
(define (char? x)
  "(char? X) — true if X is a character: a string of one character"
  (and (string? x) (= (string-length x) 1)))
(public! 'char? "(char? X) — true if X is a character: a string of one character")

;;;###autoload
(define (char-upcase c)
  "(char-upcase C) — C in upper case"
  (string-upcase c))
(public! 'char-upcase "(char-upcase C) — C in upper case")

;;;###autoload
(define (char-foldcase c)
  "(char-foldcase C) — C folded for a comparison without case"
  (string-downcase c))
(public! 'char-foldcase "(char-foldcase C) — C folded for a comparison without case")

;;;###autoload
(define (string-foldcase s)
  "(string-foldcase S) — S folded for a comparison without case"
  (string-downcase s))
(public! 'string-foldcase "(string-foldcase S) — S folded for a comparison without case")

;;;###autoload
(define (char-upper-case? c)
  "(char-upper-case? C) — true if C is an upper-case letter"
  (and (string? c) (re-match? "^[[:upper:]]$" c)))
(public! 'char-upper-case? "(char-upper-case? C) — true if C is an upper-case letter")

;;;###autoload
(define (char-lower-case? c)
  "(char-lower-case? C) — true if C is a lower-case letter"
  (and (string? c) (re-match? "^[[:lower:]]$" c)))
(public! 'char-lower-case? "(char-lower-case? C) — true if C is a lower-case letter")

;;;###autoload
(define (digit-value c)
  "(digit-value C) — the value 0-9 of the digit C, or #f"
  (and (char? c) (string-index "0123456789" c)))
(public! 'digit-value "(digit-value C) — the value 0-9 of the digit C, or #f")

;;; --- copies ------------------------------------------------------------------

;;;###autoload
(define (string-copy s . range)
  "(string-copy S [START [END]]) — S, or its characters START..END"
  (list->string (apply string->list (cons s range))))
(public! 'string-copy "(string-copy S [START [END]]) — S, or its characters START..END")

;;;###autoload
(define (string->vector s . range)
  "(string->vector S [START [END]]) — the characters of S as a vector (a list)"
  (apply string->list (cons s range)))
(public! 'string->vector "(string->vector S [START [END]]) — the characters of S as a vector (a list)")

;;;###autoload
(define (vector->string v . range)
  "(vector->string V [START [END]]) — the characters of V joined as one string"
  (list->string (r7rs--slice v range)))
(public! 'vector->string "(vector->string V [START [END]]) — the characters of V joined as one string")

;;;###autoload
(define (vector-copy v . range)
  "(vector-copy V [START [END]]) — V, or its elements START..END"
  (r7rs--slice v range))
(public! 'vector-copy "(vector-copy V [START [END]]) — V, or its elements START..END")

;;;###autoload
(define (vector-append . vectors)
  "(vector-append V ...) — the vectors as one vector"
  (apply append vectors))
(public! 'vector-append "(vector-append V ...) — the vectors as one vector")

(provide 'r7rs)
