;;; habit-hints --- depth by habit. The first time a command runs any way,
;;; the echo line names its key, once per command, and the count keeps the
;;; command's name only, never text. M-x learned-keys lists what the editor
;;; has learned. The third rung of the ladder (a chord retires after three
;;; presses of it) needs the raw key sequence at the command layer and waits
;;; for that hook.

(require 'appearance) ; key-symbols prints the key as a keycap does

(domain! 'commands)
(effects! '(read write))

(defvar '*habit-counts* '())
(defvar '*habit-writes* 0)

(define (habit--path)
  (string-append (compos-state-dir) "/habit-counts"))

(define (habit--load!)
  (set! *habit-counts* '())
  (when (file-exists? (habit--path))
    (for-each
     (lambda (line)
       (let ((parts (string-split (string-trim line) " ")))
         (when (= (length parts) 3)
           (set! *habit-counts*
                 (cons (list (car parts)
                             (string->number (cadr parts))
                             (string->number (caddr parts)))
                       *habit-counts*)))))
     (string-split (read-file (habit--path)) "\n"))))

(define (habit--save!)
  ;; one small file, rewritten in place; the counts are disposable, so a
  ;; cut loses nothing that matters
  (write-file! (habit--path)
               (string-join
                (map (lambda (r)
                       (string-join (list (car r)
                                          (number->string (cadr r))
                                          (number->string (caddr r)))
                                    " "))
                     *habit-counts*)
                "\n")))

(define (habit--entry command)
  (let loop ((cs *habit-counts*))
    (cond ((null? cs) #f)
          ((equal? (car (car cs)) command) (car cs))
          (else (loop (cdr cs))))))

(define (habit--bump command field)
  ;; FIELD is 'runs or 'keys
  (define (bump r)
    (list (car r)
          (if (and (equal? field 'runs) (equal? (car r) command))
              (+ (cadr r) 1)
              (cadr r))
          (if (and (equal? field 'keys) (equal? (car r) command))
              (+ (caddr r) 1)
              (caddr r))))
  (if (habit--entry command)
      (set! *habit-counts* (map bump *habit-counts*))
      (set! *habit-counts*
            (cons (list command
                        (if (equal? field 'runs) 1 0)
                        (if (equal? field 'keys) 1 0))
                  *habit-counts*))))

(define (habit--self-insert? command)
  ;; every printable key is self-insert-command: its "tersest key" is
  ;; whatever letter came first, and naming keys for typing is noise
  (or (equal? command "self-insert-command") (equal? command "newline")))

(define (habit--after-command!)
  ;; post-command-hook: the first run of a command names its key, once per
  ;; command, and the count keeps the name only
  (let ((cmd (let ((this (this-command)))
               (if (and (string? this) (not (equal? this ""))) this (last-command)))))
    (when (and (string? cmd) (not (equal? cmd "")) (not (habit--self-insert? cmd))
               (boundp 'habit-hints) habit-hints)
      (let ((key (key-for-command cmd)))
        (when (and (string? key) (not (equal? key "")))
          (let ((first (not (habit--entry cmd))))
            (habit--bump cmd 'runs)
            (set! *habit-writes* (+ *habit-writes* 1))
            ;; save the first run of a command at once, then every 25th run:
            ;; the counts are disposable and the disk is not
            (when (or first (= (* 25 (quotient *habit-writes* 25)) *habit-writes*))
              (habit--save!))
            (when first
              (let ((doc (command-doc cmd)))
                (message
                 (string-append (or (key-symbols key) key)
                                (if (and (string? doc) (not (equal? doc "")))
                                    (string-append " — " doc)
                                    " — the same key does this")))))))))))

(add-hook! 'post-command-hook 'habit--after-command!)

(domain! 'ui)
(effects! '(write))

(define-command "learned-keys"
  "List the commands the editor has learned, with their keys and run counts"
  (lambda ()
    (let ((buf " *learned keys*"))
      (buffer-create buf)
      (switch-to-buffer! buf)
      (with-current-buffer buf
        (lambda ()
          (set-mode! "help-mode")
          (buffer-set-read-only! buf #t)
          (buffer-set-text! buf
                            (string-append
                             "Learned keys\n\n"
                             (if (null? *habit-counts*)
                                 "Nothing yet. Run a command by menu, mouse or palette, and its key is named once here.\n"
                                 (string-join
                                  (map (lambda (r)
                                         (string-append
                                          (let ((k (key-for-command (car r))))
                                            (if (equal? k "") "(no key)" (or (key-symbols k) k)))
                                          "  " (car r)
                                          "  run " (number->string (cadr r)) " times\n"))
                                       (reverse *habit-counts*))
                                  "")))))))))
