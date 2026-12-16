;;; buffer-relations.scm --- one local for every parent/child link.
;;;
;;; A buffer points at its parent under a KIND, and the parent keeps the
;;; index of its children under the same KIND. Both halves live in one
;;; local, 'relations: ((KIND PARENT CHILDREN) ...).
;;;
;;;   owner      the buffer whose q dismisses this one (dismiss.scm)
;;;   detail     the list this page was opened from (detail.scm)
;;;   companion  the document a chat works (chat-follow, the chat header)
;;;   inline     the document a chat renders its replies into; the
;;;              document's inline child is its hidden chat
;;;   linked     the buffer a chat last named in its transcript
;;;
;;; The child's pointer is the truth and the parent's list is its index.
;;; Both halves store immutable buffer ids (legacy buffer names still
;;; resolve on read), so renaming a buffer requires no rewrite.
;;; A pointer can still name a buffer that is not open, as an archived
;;; chat names its page; buffer-relation reads it, and buffer-parent
;;; answers only a live parent. A kill drops the buffer from its parents'
;;; indices and, for an owner, frees its children.

(require 'advice)

(domain! 'buffers)
(effects! '(read))

;; kinds whose children are let go when their parent dies
(define *relations-unlink-on-kill* '(owner))

(define (relations--of buf)
  (or (and (string? buf) (buffer-known? buf) (buffer-local-value 'relations buf)) '()))

(define (relations--token buf)
  (and (string? buf) (or (buffer-id buf) buf)))

(define (relations--resolve tok)
  (and (string? tok) (or (car (buffer-ids->names (list tok))) tok)))

(define (relations--same? a b)
  (and (string? a) (string? b)
       (or (equal? a b)
           (equal? (relations--token a) (relations--token b))
           (equal? (relations--resolve a) (relations--resolve b)))))

(define (relations--entry buf kind)
  (or (assoc kind (relations--of buf)) (list kind #f '())))

(define (relations--raw-parent buf kind)
  (car (cdr (relations--entry buf kind))))

(define (buffer-relation buf kind)
  (relations--resolve (relations--raw-parent buf kind)))

(define (relations--index buf kind)
  (car (cdr (cdr (relations--entry buf kind)))))

(define (buffer-parent buf &optional kind)
  (let ((p (buffer-relation buf (or kind 'owner))))
    (and (string? p) (buffer-known? p) p)))

(define (buffer-children buf &optional kind)
  (let* ((k (or kind 'owner))
         (raw (relations--index buf k))
         (names (if (null? raw) '() (buffer-ids->names raw))))
    (let loop ((rs raw) (ns names) (acc '()))
      (if (null? rs)
          (reverse acc)
          (let ((child (or (car ns) (car rs))))
            (loop (cdr rs) (cdr ns)
                  (if (and (string? child) (buffer-known? child)
                           (equal? (buffer-relation child k) buf)
                           (not (member child acc)))
                      (cons child acc)
                      acc)))))))

(public! 'buffer-relation "(buffer-relation BUF KIND) - the buffer BUF names as its KIND parent, open or not, or #f")
(public! 'buffer-parent "(buffer-parent BUF [KIND]) - BUF's live KIND parent, or #f; KIND defaults to owner, the dismissal parent")
(public! 'buffer-children "(buffer-children BUF [KIND]) - BUF's live KIND children, newest first; KIND defaults to owner")

(effects! '(write))

(define (relations--put! buf kind parent children)
  (when (buffer-known? buf)
    (let* ((rest (filter (lambda (e) (not (equal? (car e) kind))) (relations--of buf)))
           (all (if (or parent (pair? children))
                    (cons (list kind parent children) rest)
                    rest)))
      (unless (equal? all (relations--of buf))
        (buffer-set-local! buf 'relations (if (null? all) #f all))))))

(define (relations--unindex! parent kind child)
  (let ((pname (relations--resolve parent)))
    (when (and (string? pname) (buffer-known? pname))
      (relations--put! pname kind (relations--raw-parent pname kind)
        (remove (lambda (b) (relations--same? b child)) (relations--index pname kind))))))

;; CHILD's KIND parent becomes PARENT, or nothing when PARENT is #f. A
;; parent that is not open yet keeps no index; the pointer still names it.
(define (buffer-relate! child kind parent)
  (let ((old (buffer-relation child kind))
        (parent-tok (relations--token parent))
        (child-tok (relations--token child)))
    (unless (equal? old parent) (relations--unindex! old kind child))
    (relations--put! child kind parent-tok (relations--index child kind))
    (when (and (string? parent) (buffer-known? parent))
      (relations--put! parent kind (relations--raw-parent parent kind)
        (cons child-tok (remove (lambda (b) (relations--same? b child)) (relations--index parent kind)))))
    child))

(define (relations--before-kill! buf)
  (for-each
    (lambda (e)
      (let ((kind (car e)))
        (relations--unindex! (car (cdr e)) kind buf)
        (when (member kind *relations-unlink-on-kill*)
          (for-each (lambda (raw-child)
                      (let ((child (relations--resolve raw-child)))
                        (when (and (string? child) (buffer-known? child)
                                   (equal? (buffer-relation child kind) buf))
                          (relations--put! child kind #f (relations--index child kind)))))
                    (car (cdr (cdr e)))))))
    (relations--of buf)))

(advice-add! 'buffer-kill! 'before 'buffer-relations 'relations--before-kill!)
(remove-hook! 'buffer-renamed-hook 'relations--renamed!)

(public! 'buffer-relate! "(buffer-relate! CHILD KIND PARENT) - make PARENT CHILD's KIND parent, both halves; #f unlinks")
