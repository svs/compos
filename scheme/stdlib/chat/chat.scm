;;;; chat.scm — the conversation of record
;;;;
;;;; What a chat SENT, and everything that reads or rewrites it: the
;;;; record itself, compaction, healing, the tool surface, the usage
;;;; ledger, and the context the direct lane pulls at every turn start.
;;;;
;;;; This is policy, so it is a package. editor.scm supplies the
;;;; mechanism these functions stand on — buffers, buffer-locals,
;;;; commands, the minibuffer — and knows nothing about a turn, a tool
;;;; call, or a token. The rest of chat (the buffer, the backends, .chat
;;;; files, groups) still lives in editor.scm and follows here.
;;;;
;;;; Load order: packages load after the stdlib and alphabetically, so
;;;; agent.scm loads first. Nothing here is called at load time and
;;;; nothing here calls agent.scm at load time — every crossing is a
;;;; runtime one. The two registrations below hand the direct lane its
;;;; context fn and its record fn, and both are primitives.
;;;;
;;;; Desktop restore runs after every package loads, so a restored chat
;;;; finds these definitions in place.

(require 'format)

(category! 'chat)
(domain! 'chat)
(effects! '(read))

;;; --- the conversation of record ------------------------------------------------
;;; ONE list per chat, 'chat-wire-turns, newest first. It is what the model
;;; saw, not what the buffer shows. A turn is a plist:
;;;
;;;   (role "user"|"assistant" blocks BLOCKS wire WIRE)
;;;
;;; BLOCKS is a list of
;;;   ("text" STRING)
;;;   ("tool-use" ID NAME INPUT-JSON)
;;;   ("tool-result" ID OUTPUT ERROR?)
;;; WIRE is the exact user text that was sent, present only when it differs
;;; from the display text (the editor context preamble, a seed transcript).
;;;
;;; The api lane replays this list verbatim. Because the record holds the
;;; tool calls and the tool results too, every turn resends the SAME prefix
;;; and the provider's prompt cache hits. Rendered text can never be the
;;; record: it drops the blocks, and no reconstruction of it matches what
;;; was sent.

(define (chat-record buf) (or (buffer-local-value 'chat-wire-turns buf) '()))
(public! 'chat-record
  "(chat-record BUF) -> the chat's recorded turns, newest first, as plists with role and blocks")

(define (chat-conversation-turn? turn)
  (and (member (plist-get turn 'role) (list "user" "assistant")) #t))

(define (chat-model-record buf)
  (filter chat-conversation-turn? (chat-record buf)))

(define (chat-drop-oldest-conversation-turns record n)
  (reverse
    (let loop ((turns (reverse record)) (left n) (kept '()))
      (cond ((null? turns) (reverse kept))
            ((and (> left 0) (chat-conversation-turn? (car turns)))
             (loop (cdr turns) (- left 1) kept))
            (else (loop (cdr turns) left (cons (car turns) kept)))))))

(define (chat-record-push! buf role blocks wire)
  (buffer-set-local! buf 'chat-wire-turns
    (cons (append (list 'role role 'blocks blocks)
                  (if (and (string? wire) (not (equal? wire ""))) (list 'wire wire) '()))
          (chat-record buf))))

;; the display text of a turn: its text blocks, joined. A turn made only of
;; tool calls or tool results has none — it is wire, not conversation.
(define (chat-turn-display t)
  (let loop ((bs (or (plist-get t 'blocks) '())) (acc ""))
    (cond ((null? bs) acc)
          ((equal? (car (car bs)) "text")
           (loop (cdr bs) (string-append acc (car (cdr (car bs))))))
          (else (loop (cdr bs) acc)))))

;; the same view over any record: (role text) pairs in the record's own
;; order. Replay reads parsed .chat records that never lived in a buffer,
;; so this half takes the record itself.
(define (chat-record-turns record)
  (let loop ((ts record) (acc '()))
    (if (null? ts)
        (reverse acc)
        (let ((txt (chat-turn-display (car ts))))
          (loop (cdr ts)
                (if (equal? txt "")
                    acc
                    (cons (list (plist-get (car ts) 'role) txt) acc)))))))

;; the conversation as (role text) pairs, newest first — what every display
;; surface reads: .chat files, the seed transcript, the input history.
(define (chat-turns buf)
  (chat-record-turns (chat-record buf)))

;; a turn that is only prose — every caller with text and no blocks
(define (chat-turn-push! buf role text)
  (chat-record-push! buf role (list (list "text" text)) #f))

;;; --- parallel agent work -------------------------------------------------------
;;; The runtime supplies cheap shared-world Scheme tasks. Chat chooses the
;;; useful policy: fan out at most four jobs, await them in input order, then
;;; move to the next batch. A task can use the normal agent tool path — apropos,
;;; code-read and buffer edits — and each target buffer remains its own serial
;;; authority.

(define (chat--parallel-batch f xs)
  (let* ((tasks (map (lambda (x) (task-spawn (lambda () (f x)))) xs))
         (values (map task-await tasks)))
    (for-each task-cancel! tasks)
    values))

(define (chat-parallel-map f xs)
  (let loop ((remaining xs) (out '()))
    (if (null? remaining)
        out
        (let ((batch (chat-take remaining 4)))
          (loop (chat-drop remaining 4)
                (append out (chat--parallel-batch f batch)))))))

(public! 'chat-parallel-map
  "(chat-parallel-map FN ITEMS) — apply FN in up to four concurrent shared-world Scheme tasks; return results in input order")

;; Backends that do NOT write the record themselves get it from the event
;; stream instead: an ACP adapter runs its turn in a subprocess, and its
;; events are all we see. A stateless backend replays the record, so it
;; writes the record — and recording its events too would double every
;; turn.
(define (chat-record-event! buf role blocks)
  (unless (chat-stateless? buf)
    (chat-record-push! buf role blocks #f)))

;; does this chat's backend hold the conversation, or do we?
(define (chat-stateless? buf)
  (and (boundp (quote connector-can?))
       (connector-can? (or (buffer-local-value 'agent-connector buf) *default-connector*) 'stateless)))

;;; --- compaction ------------------------------------------------------------------
;;; A conversation that never ends grows without bound, and every turn
;;; resends all of it. The head of the record becomes one summary and the
;;; recent turns stay verbatim — the recent turns are what the model is
;;; working on, and they are also what the cache holds.
;;;
;;; You ask for it: M-x chat-compact. It ran by itself until the prompt
;;; cache started working, and then the arithmetic changed. A cached
;;; prefix costs a tenth of a fresh one, so resending a long chat is
;;; cheap, while a compaction pays for the summary AND rewrites the cache.
;;; Below roughly twenty more turns it does not pay for itself, and it
;;; spends real conversation to save a tenth of a cent.
;;;
;;; The reason that remains is the model's input limit: past it every
;;; request fails, and no cache rate helps. That is a wall to see coming,
;;; not a threshold to cross silently. So the editor SUGGESTS compaction,
;;; at a share of what this chat's own model accepts (chat-compact-limit),
;;; and the user decides.
;;;
;;; It is never silent. The transcript shows a line where the head went,
;;; and the summary is a turn like any other: it saves, restores, and
;;; replays with the rest of the record.

;;; (The two knobs are defcustoms in packages/tools.scm — defcustom itself
;;; is userland and loads after this file.)

(define (chat-block-bytes b)
  (fold (lambda (acc v) (+ acc (if (string? v) (string-byte-length v) 0))) 0 b))

(define (chat-turn-bytes t)
  (+ (fold (lambda (acc b) (+ acc (chat-block-bytes b))) 0 (or (plist-get t 'blocks) '()))
     (string-byte-length (or (plist-get t 'wire) ""))))

;; four bytes to the token: close enough to decide WHEN, and no tokenizer
;; in the editor can be closer than the provider's own count
(define (chat-record-tokens buf)
  (quotient (fold (lambda (acc t) (+ acc (chat-turn-bytes t))) 0 (chat-model-record buf)) 4))

;; A turn the kept window can open on: a message the user wrote. The
;; results of a tool round carry the "user" role too, and a window that
;; opened on one of those cut the round in half — the results stayed, and
;; the call that made them went into the summary. The provider rejects
;; that request: "no tool call found for function call output".
(define (chat-user-message-turn? t)
  (and (equal? (plist-get t 'role) "user")
       (not (equal? (chat-turn-display t) ""))))

;; how many of the newest turns to keep: at least chat-compact-keep, then
;; on to the next user message, so the kept window opens the way a
;; conversation does rather than mid-exchange
(define (chat-compact-keep-count all)
  (let loop ((ts all) (n 0))
    (cond ((null? ts) n)
          ((and (>= n chat-compact-keep)
                (chat-user-message-turn? (car ts)))
           (+ n 1))
          (else (loop (cdr ts) (+ n 1))))))

(define (chat-take xs n)
  (if (or (null? xs) (<= n 0)) '() (cons (car xs) (chat-take (cdr xs) (- n 1)))))

(define (chat-drop xs n)
  (if (or (null? xs) (<= n 0)) xs (chat-drop (cdr xs) (- n 1))))

;; record turns (oldest first) as the portable transcript the summarizer reads
(define (chat-turns-text turns)
  (fold (lambda (acc t)
          (let ((txt (chat-turn-display t))
                (role (plist-get t 'role)))
            (if (equal? txt "")
                acc
                (string-append acc
                  (cond ((equal? role "user") "### You\n")
                        ((equal? role "status") "### Status\n")
                        (else "### Assistant\n"))
                  txt "\n\n"))))
        "" turns))

(define (chat-model-flatten buf)
  (and (buffer-local-value 'agent-saved-mark buf)
       (pair? (chat-model-record buf))
       (let loop ((turns (reverse (chat-record-turns (chat-model-record buf))))
                  (text ""))
         (if (null? turns)
             (string-append text (chat-prompt-marker))
             (loop (cdr turns)
                   (string-append text
                     (if (equal? (car (car turns)) "user")
                         (chat-prompt-marker)
                         (chat-reply-marker))
                     (cadr (car turns)) "\n"))))))

;; is there a head to summarize at all? A chat shorter than its own keep
;; window has nothing to compact, and neither has one already compacting.
(define (chat-can-compact? buf)
  (and (not (buffer-local-value 'chat-compacting buf))
       (let ((all (chat-model-record buf)))
         (> (length all) (chat-compact-keep-count all)))))

;; the model this chat sends to — its own, or the editor's default
(define (chat-model buf)
  (or (buffer-local-value 'agent-model buf) (llm-model)))

;; The record size at which the editor mentions compaction, or #f when it
;; stays quiet. A flat count set by the user wins. Otherwise it is a share
;; of what THIS chat's model accepts, because that limit is the only hard
;; one: a model whose catalog entry we cannot read gets no suggestion,
;; which is honest — we do not know where its wall is.
(define (chat-compact-limit buf)
  (cond ((> chat-compact-threshold 0) chat-compact-threshold)
        ((<= chat-compact-percent 0) #f)
        (else
         (let ((limit (or (llm-context-limit (chat-model buf))
                          chat-context-limit-default)))
           (and limit (quotient (* limit chat-compact-percent) 100))))))

;; big enough that the editor mentions it — a suggestion, not a trigger
(define (chat-should-compact? buf)
  (let ((limit (chat-compact-limit buf)))
    (and limit
         (> (chat-record-tokens buf) limit)
         (chat-can-compact? buf))))

;;; The summary is already written. Every finished turn lands one status
;;; line in the record (chat-summary-land!): what the agent did and what
;;; came of it. The head becomes those lines, oldest first, and a list of
;;; the tool results the head saved to files (tool-results.scm), so the
;;; model can read one of them again. No model call, no wait, no cost.
;;; A head with no status line (an old chat, a connector whose summary
;;; failed) falls back to one summary call.

;; the status lines of the head, oldest first: every status turn that
;; lands before the conversation turn N + 1. A turn's status lands after
;; the turn, so the last head turn's line sits just before the kept window.
(define (chat-compact-head-status record n)
  (let loop ((ts (reverse record)) (seen 0) (acc '()))
    (cond ((null? ts) (reverse acc))
          ((chat-conversation-turn? (car ts))
           (if (>= seen n)
               (reverse acc)
               (loop (cdr ts) (+ seen 1) acc)))
          ((equal? (plist-get (car ts) 'role) "status")
           (let ((txt (string-trim (chat-turn-display (car ts)))))
             (loop (cdr ts) seen (if (equal? txt "") acc (cons txt acc)))))
          (else (loop (cdr ts) seen acc)))))

;; "PATH: SIZE" for every tool result in HEAD that a file holds. The
;; reference starts "[The tool result is N bytes of KIND. It is not in
;; this message: the editor saved it to PATH. Read ...".
(define (chat-compact-saved-result ref)
  (let ((size-at (string-index ref "[The tool result is "))
        (key "the editor saved it to "))
    (and (equal? size-at 0)
         (let ((i (string-index ref key))
               (j (string-index ref ". It is not")))
           (and i j
                (let* ((rest (substring-bytes ref (+ i (string-byte-length key))
                                              (string-byte-length ref)))
                       (k (string-index rest ". Read")))
                  (and k
                       (string-append
                         (substring-bytes rest 0 k) ": "
                         (substring-bytes ref (string-byte-length "[The tool result is ") j)))))))))

(define (chat-compact-head-results head)
  (fold (lambda (acc t)
          (fold (lambda (acc b)
                  (let ((line (and (equal? (car b) "tool-result")
                                   (string? (nth 2 b))
                                   (chat-compact-saved-result (nth 2 b)))))
                    (if line (append acc (list line)) acc)))
                acc
                (or (plist-get t 'blocks) '())))
        '() head))

(define (chat-compact-results-text results)
  (if (null? results)
      ""
      (string-append
        "\n\nThe tool results of that part are in files. Read a part with "
        "(tool-result-read PATH SELECTOR):\n"
        (string-join (map (lambda (r) (string-append "- " r)) results) "\n"))))

;; The fallback summary call is async, and the record can grow while it
;; is in flight. So the head is identified by COUNT at request time and
;; replaced only if the record still ends with it: a turn that landed
;; meanwhile stays put, and a reset that emptied the record cancels it.
;; Answers done when the status lines did it at once, else pending.
(define (chat-compact! buf slug)
  (let* ((all (chat-model-record buf))
         (keep (chat-compact-keep-count all))
         (head (chat-drop all keep))
         (n (length head))
         (status (chat-compact-head-status (chat-record buf) n))
         (results (chat-compact-results-text (reverse (chat-compact-head-results head)))))
    (if (pair? status)
        (begin
          (chat-compact-apply! buf slug n
            (string-append
              "[Earlier in this conversation, compacted to the log of what each turn did:]\n\n"
              (string-join (map (lambda (s) (string-append "- " s)) status) "\n")
              results))
          'done)
        (begin
          (buffer-set-local! buf 'chat-compacting n)
          (llm (string-append
                 "Summarize this conversation between a user and the assistant "
                 "inside their editor. Keep every decision, file name, command, "
                 "and open question. Drop the pleasantries. Write notes the "
                 "assistant can act on, not prose about the conversation. No "
                 "preamble.\n\n"
                 (chat-turns-text (reverse head)))
               (lambda (summary)
                 (chat-compact-apply! buf slug n
                   (string-append "[Earlier in this conversation, compacted to notes:]\n\n"
                                  summary results))))
          'pending))))

;; NOTES is the whole text of the turn that takes the head's place
(define (chat-compact-apply! buf slug n notes)
  (buffer-set-local! buf 'chat-compacting #f)
  (let ((all (chat-record buf)))
    (when (and (buffer-exists? buf) (> (length (chat-model-record buf)) n))
      (buffer-set-local! buf 'chat-wire-turns
        (append (chat-drop-oldest-conversation-turns all n)
                (list (list 'role "user"
                            'blocks (list (list "text" notes))))))
      ;; say so where the reader can see it. A restored chat can have a
      ;; record and no runtime, and agent-render! is keyed by slug: with
      ;; no slug there is no transcript to write the line into, and the
      ;; echo area carries the whole news.
      (when slug
        (let ((start (agent-render! slug
                       (string-append "\n[compacted " (number->string n)
                                      " earlier turns into a summary]\n")
                       "agent-meta")))
          (agent-block-push! buf start (agent-mark slug) "meta" '())))
      (message (string-append "compacted " (number->string n) " turns")))))

(define-command "chat-compact" "Summarize this chat's older turns, keeping the recent ones"
  (lambda ()
    (let ((buf (current-buffer)))
      (cond ((not (or (chat-buffer? buf) (buffer-local-value 'agent-saved-mark buf)))
             (message "not a chat buffer"))
            ((buffer-local-value 'chat-compacting buf)
             (message "a compaction is already in flight"))
            ((not (chat-can-compact? buf))
             (message (string-append "nothing to compact: this chat is "
                                     (number->string (length (chat-model-record buf)))
                                     " turns, and it keeps the last "
                                     (number->string
                                       (chat-compact-keep-count (chat-model-record buf))))))
            (else
             ;; the status lines compact at once and chat-compact-apply!
             ;; says so; only the summary call leaves something to wait for
             (let* ((all (chat-model-record buf))
                    (n (- (length all) (chat-compact-keep-count all))))
               (when (equal? (chat-compact! buf (buffer-local-value 'agent-slug buf)) 'pending)
                 (message (string-append "compacting " (number->string n)
                                         " earlier turns...")))))))))

;;; --- healing the record ----------------------------------------------------------
;;; A tool call and its result are one unit on the wire. The provider
;;; rejects a result whose call it cannot see, and it rejects a call whose
;;; result never came. The record can lose one half: compaction can cut
;;; between the two turns, an aborted turn stops after the call, and an
;;; old .chat file can carry either shape.
;;;
;;; One 400 then wedges the whole chat, because every later turn replays
;;; the same broken prefix. So the record heals itself before each send,
;;; and M-x chat-heal is the manual door. Healing drops blocks; it never
;;; invents a result the tool did not return.

;; every tool-result id in the record
(define (chat-result-ids turns)
  (fold (lambda (acc t)
          (fold (lambda (acc b)
                  (if (equal? (car b) "tool-result") (cons (car (cdr b)) acc) acc))
                acc
                (or (plist-get t 'blocks) '())))
        '() turns))

;; a turn with new blocks, keeping its role and its wire text
(define (chat-turn-with-blocks t blocks)
  (append (list 'role (plist-get t 'role) 'blocks blocks)
          (let ((w (plist-get t 'wire)))
            (if (and (string? w) (not (equal? w ""))) (list 'wire w) '()))))

;; One pass, oldest first. `seen` grows with every tool-use we keep, so a
;; tool-result survives only when its call is still in the record before
;; it. `results` holds every result id, so a tool-use with no result goes.
;; Returns (TURNS DROPPED) with TURNS oldest first.
(define (chat-heal-turns turns results)
  (let loop ((ts turns) (seen '()) (acc '()) (dropped 0))
    (if (null? ts)
        (list (reverse acc) dropped)
        (let ((t (car ts)))
          (let bloop ((bs (or (plist-get t 'blocks) '()))
                      (seen seen)
                      (kept '())
                      (dropped dropped))
            (if (null? bs)
                (loop (cdr ts) seen
                      (if (null? kept) acc (cons (chat-turn-with-blocks t (reverse kept)) acc))
                      dropped)
                (let* ((b (car bs))
                       (kind (car b))
                       (id (if (null? (cdr b)) #f (car (cdr b)))))
                  (cond ((equal? kind "tool-use")
                         (if (member id results)
                             (bloop (cdr bs) (cons id seen) (cons b kept) dropped)
                             (bloop (cdr bs) seen kept (+ dropped 1))))
                        ((equal? kind "tool-result")
                         (if (member id seen)
                             (bloop (cdr bs) seen (cons b kept) dropped)
                             (bloop (cdr bs) seen kept (+ dropped 1))))
                        (else (bloop (cdr bs) seen (cons b kept) dropped))))))))))

;; repair the record in place. Returns the number of blocks it dropped,
;; and writes nothing when the record is already whole — an untouched
;; local keeps the buffer clean of a no-op change.
(define (chat-heal! buf)
  (let* ((turns (reverse (chat-record buf)))
         (r (chat-heal-turns turns (chat-result-ids turns)))
         (dropped (car (cdr r))))
    (when (> dropped 0)
      (buffer-set-local! buf 'chat-wire-turns (reverse (car r))))
    dropped))

(define-command "chat-heal" "Repair this chat's record: drop tool calls and results that lost their other half"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (not (or (chat-buffer? buf) (buffer-local-value 'agent-saved-mark buf)))
          (message "not a chat buffer")
          (let ((n (chat-heal! buf)))
            (message (if (= n 0)
                         "this chat's record is whole"
                         (string-append "healed this chat: dropped "
                                        (number->string n) " orphaned tool "
                                        (if (= n 1) "block" "blocks")))))))))

;; presets (packages/mcp.scm) add MCP tool specs per chat; usage lands in
;; buffer-locals so every chat knows what it cost (persists with the chat)
(define (chat-extra-specs buf)
  (if (boundp (quote chat-extra-tool-specs))
      (chat-extra-tool-specs buf)
      '()))

;;; The tool list is part of the cache prefix, so a chat freezes it at its
;;; first send. An MCP server finishing its handshake mid-conversation used
;;; to change the list under a running chat, and every cached token went
;;; with it. The frozen list is conversation state: it survives a restart,
;;; and a reset starts a new one.
;;;
;;; C-c t adopts the live set. That costs exactly one cache miss, and it is
;;; the user's choice to spend — the modeline says when the two differ.

(define (chat-live-tool-specs buf)
  (chat-extra-specs buf))

;;; An EMPTY surface is not a freeze. A preset's MCP server answers
;;; nothing while it still handshakes, and the first send can arrive in
;;; that window. Freezing that answer gave the chat no tools for the rest
;;; of its life, silently — the model then says it cannot search the web,
;;; and every later turn agrees with it. An empty list is also nothing to
;;; protect: there is no tool prefix in the cache to lose. So the chat
;;; keeps asking until the surface has at least one tool, and freezes
;;; that. ('() is truthy in this dialect, so the test is `pair?`.)

(define (chat-tools buf)
  (let ((frozen (buffer-local-value 'chat-tool-specs buf)))
    (if (pair? frozen)
        frozen
        (let ((specs (chat-live-tool-specs buf)))
          (when (pair? specs)
            (buffer-set-local! buf 'chat-tool-specs specs))
          specs))))

(define (chat-tool-names specs) (map car specs))

;; has the editor's tool surface moved since this chat froze its own?
(define (chat-tools-stale? buf)
  (let ((frozen (buffer-local-value 'chat-tool-specs buf)))
    (and (pair? frozen)
         (not (equal? (chat-tool-names frozen)
                      (chat-tool-names (chat-live-tool-specs buf))))
         #t)))

;; Adopt the live surface without UI. Preset commands use this too: choosing
;; a different surface is already an explicit choice to invalidate the prompt
;; cache, so leaving an API chat on its old frozen list makes the command a
;; silent no-op until the user discovers C-c t.
(define (chat-adopt-live-tools! buf)
  (let ((specs (chat-live-tool-specs buf)))
    (buffer-set-local! buf 'chat-tool-specs specs)
    (when (boundp (quote agent-update-modeline!)) (agent-update-modeline! buf))
    (length specs)))

(define-command "chat-refresh-tools" "Adopt the editor's current tool list in this chat"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (not (buffer-local-value 'agent-saved-mark buf))
          (message "not a chat buffer")
          (let ((n (chat-adopt-live-tools! buf)))
            (message (string-append "tools refreshed: " (number->string n)
                                    " — the next turn rewrites the prompt cache")))))))

;; the chat's running totals, so C-c $ can state a hit rate over the whole
;; conversation rather than the last turn alone
(define (chat-usage-total buf)
  (or (plist-get (buffer-local-value 'chat-usage buf) 'total)
      '(input 0 output 0 cache-read 0 cache-write 0)))

;; the usage the backend reported for the last turn, or #f
(define (chat-last-usage buf)
  (plist-get (buffer-local-value 'chat-usage buf) 'last))

;; One record holds what the backend reports: the last turn (last), the sum
;; of every turn (total) and what the context holds now (context, as
;; (used U size S)). A reset drops it with the conversation.
(define (chat-usage-put! buf key val)
  (buffer-set-local! buf 'chat-usage
    (plist-put (or (buffer-local-value 'chat-usage buf) '()) key val)))

(define (chat-usage-add total u key)
  (+ (or (plist-get total key) 0) (or (plist-get u key) 0)))

(define (chat-usage-note! buf u)
  (let ((cost (plist-get u 'cost))
        (total (chat-usage-total buf)))
    (chat-usage-put! buf 'last u)
    (chat-usage-put! buf 'total
      (list 'input (chat-usage-add total u 'input)
            'output (chat-usage-add total u 'output)
            'cache-read (chat-usage-add total u 'cache-read)
            'cache-write (chat-usage-add total u 'cache-write)))
    (when cost
      (buffer-set-local! buf 'chat-cost
        (+ (or (buffer-local-value 'chat-cost buf) 0) cost)))
    ;; every turn, priced or not: the modeline also carries the tool-drift
    ;; hint, and an unpriced model must not hide it
    (agent-update-modeline! buf)))

;; What the conversation occupies right now: tokens held, and the window
;; they are held in. The backend reports this as the turn runs, so it is a
;; count and not an estimate over the transcript. It is a snapshot, so the
;; latest one replaces the last; only chat-usage-total adds up.
(define (chat-context-note! buf used size)
  (when (and (number? used) (> used 0))
    (chat-usage-put! buf 'context
      (list 'used used
            'size (if (and (number? size) (> size 0))
                      size
                      (plist-get (plist-get (buffer-local-value 'chat-usage buf) 'context) 'size))))
    (agent-update-modeline! buf)))

;; 247773 of 1000000 reads as 248k/1M. The modeline has room for the shape
;; of the answer, not for its digits.
(define (chat-tokens-short n)
  (cond ((>= n 1000000)
         (let ((m (quotient n 1000000))
               (frac (quotient (remainder n 1000000) 100000)))
           (if (= frac 0)
               (string-append (number->string m) "M")
               (string-append (number->string m) "." (number->string frac) "M"))))
        ((>= n 1000)
         (string-append (number->string (quotient (+ n 500) 1000)) "k"))
        (else (number->string n))))

;; what the modeline says: how full this conversation is
(define (chat-context-label buf)
  (let ((ctx (chat-context-tokens buf)))
    (and ctx
         (let ((used (plist-get ctx 'used))
               (size (plist-get ctx 'size)))
           (string-append (chat-tokens-short used)
                          (if size (string-append "/" (chat-tokens-short size)) ""))))))

;; (used U size S), or #f when no backend has reported one
(define (chat-context-tokens buf)
  (let ((ctx (plist-get (buffer-local-value 'chat-usage buf) 'context)))
    (and (number? (plist-get ctx 'used)) ctx)))

;; the share of billed input that came from the cache, as a percentage
;; string, or #f when nothing was billed yet. A cache write is input the
;; cache did not serve: the provider read it fresh and stored it. An ACP
;; backend reports writes apart from input, and a rate without them read
;; 99.998% on a chat that missed 0.8% of its input.
(define (chat-hit-rate total)
  (let ((read (or (plist-get total 'cache-read) 0))
        (fresh (+ (or (plist-get total 'input) 0)
                  (or (plist-get total 'cache-write) 0))))
    (if (= (+ read fresh) 0)
        #f
        (format-percent read (+ read fresh)))))

;;; An ACP backend reports tokens and no dollars, so its chats read
;;; "unpriced". The catalog knows the model's price, and the totals are
;;; here, so the cost is an estimate from the two. The catalog lists the
;;; write price of the 5-minute cache: a chat on the 1-hour cache cost more.

;; "claude-opus-5-5[1m]" names a context variant of one model, one price
(define (chat-model-catalog-name m)
  (let ((i (string-index m "[")))
    (if i (substring-bytes m 0 i) m)))

;; dollars for a usage plist on MODEL, or #f when the catalog has no price
(define (chat-usage-price model u)
  (let ((p (and (string? model) (not (equal? model ""))
                (boundp 'llm-price)
                (llm-price (chat-model-catalog-name model)))))
    (and p
         (/ (+ (* (or (plist-get u 'input) 0) (plist-get p 'input))
               (* (or (plist-get u 'output) 0) (plist-get p 'output))
               (* (or (plist-get u 'cache-read) 0) (plist-get p 'cache-read))
               (* (or (plist-get u 'cache-write) 0) (plist-get p 'cache-write)))
            1000000))))

;; (DOLLARS ESTIMATE?): what the backend billed, else the catalog estimate
;; over the totals, else #f. Only the chat's own model is priced: the
;; editor's default model is not what an ACP chat ran on.
(define (chat-spend buf)
  (let ((billed (buffer-local-value 'chat-cost buf)))
    (if (number? billed)
        (list billed #f)
        (let ((est (chat-usage-price (buffer-local-value 'agent-model buf)
                                     (chat-usage-total buf))))
          (and est (> est 0) (list est #t))))))

;; tokens the model read in the last turn: fresh input, cache reads and
;; cache writes, over every request of the turn. It grows with the context
;; times the tool calls, and it is what a smaller context saves.
(define (chat-turn-tokens buf)
  (let ((u (chat-last-usage buf)))
    (and u
         (let ((n (+ (or (plist-get u 'input) 0) (or (plist-get u 'cache-read) 0)
                     (or (plist-get u 'cache-write) 0))))
           (and (> n 0) n)))))

;; "$0.42", "$3.7", "$231": a column, so short before exact
(define (chat-usd-short x)
  (string-append "$"
    (number->string
      (if (>= x 10) (round x) (/ (round (* x 100)) 100)))))

;;; --- the direct lane's turn context ---------------------------------------------
;;; Backend.ReqLLM pulls this fresh at every turn start: the transcript
;;; truth (the record), the per-send system preamble (group pull-context
;;; can never go stale), and the chat's tool surface (registry + presets).

;; the tool dispatcher the direct lane hands the loop — per slug, so every
;; buffer edit a tool call makes is attributed to the thread (see
;; buffer-authors). Each closure is kept in this global alist because the
;; backend's turn task holds it OUTSIDE the store: a frame only reachable
;; from Elixir is one the interpreter's GC collects mid-turn.
(define *chat-dispatchers* '())

(define (chat-tool-dispatch slug)
  (let ((e (assoc slug *chat-dispatchers*)))
    (if e
        (car (cdr e))
        (let ((d (lambda (name args)
                   (let* ((buf (agent-buf slug))
                          (author (string-append "agent:" slug))
                          ;; the tool call IS this author's burst, so its end
                          ;; is where what it wrote reaches disk, and jj
                          (call (lambda ()
                                  (if (boundp (quote jj-with-burst))
                                      (jj-with-burst author
                                        (lambda () (llm-tool-call name args)))
                                      (llm-tool-call name args)))))
                     ;; this lane sends tool results as text, and a long
                     ;; one as a reference to the file that holds it
                     (tool-result-store buf name (tool-result-text
                       (if (and buf (buffer-exists? buf))
                           (with-current-buffer buf
                             (lambda () (with-edit-author author call)))
                           (with-edit-author author call))))))))
          (set! *chat-dispatchers* (cons (list slug d) *chat-dispatchers*))
          d))))

;; the mcp package loads after this file, and a user can unload it. The
;; note names the servers THIS chat holds, never the whole registry.
(define (chat-mcp-note buf)
  (if (and (boundp (quote mcp-system-note)) (boundp (quote chat-active-servers)))
      (let ((note (mcp-system-note (chat-active-servers buf))))
        (if (equal? note "") "" (string-append note "\n\n")))
      ""))

;; The record, oldest first, exactly as it was sent. The backend appends
;; the new user message itself and records it in the same breath, so there
;; is no in-flight turn to strip here: `display` is now unused, and the
;; dedup hack it used to need is gone with it.
;; Prompt composition is data before it is text.  A named fragment makes
;; ordering, duplication and cache stability inspectable without parsing the
;; final prose.  mcp.scm loads after this package and supplies the tool-side
;; fragments when it is present.
;; a chat goes by its id, every other buffer by its name
(define (chat-context--ref buf)
  (if (chat-buffer? buf) (chat-stable-id! buf) buf))

(define (chat-context &optional buf)
  (let ((chat (if buf (or (chat-buffer buf) buf) (current-buffer))))
    (append (chat-context--standing chat)
            (list 'visible-context
                  (let ((ctx (editor-context chat)))
                    (string-append (if (equal? ctx "") "" (string-append ctx "\n"))
                                   (editor-context-this-chat chat)))))))

;; chat-context less what the windows show: a send reads this one, because
;; its message carries the Editor context block already
(define (chat-context--standing &optional buf)
  (let* ((chat (if buf (or (chat-buffer buf) buf) (current-buffer)))
         (group (buffer-group chat))
         ;; This is the agent's full ambient context, including quiet buffers.
         ;; User-facing lists apply buffer-context-only? at their own boundary.
         (members (if group (group-buffers group) '()))
         (companions (if group (group-docs group) '())))
    (list
      'chat (chat-stable-id! chat)
      'title chat
      'agent (or (buffer-local-value 'agent-slug chat) #f)
      'connector (or (buffer-local-value 'agent-connector chat) *default-connector*)
      'model (or (buffer-local-value 'agent-model chat) (llm-model))
      'group (or group #f)
      'group-name (if group (group-display-name group) #f)
      'group-members (map chat-context--ref members)
      'companions (map chat-context--ref companions)
      'roles (if group
                 (map (lambda (name)
                        (list (chat-context--ref name) (or (buffer-group-role name group) #f)))
                      companions)
                 '())
      'directory (or (buffer-local-value 'default-directory chat) (default-directory))
      'companion-tab (if (boundp (quote companion-tab)) (companion-tab chat) #f)
      'prompt (if (and (boundp (quote chat-prompt-frozen?))
                       (chat-prompt-frozen? chat))
                  'frozen
                  'prospective))))

(define (chat-live-system-prompt-source-parts buf &optional tools?)
  (append
    (if (and tools?
             (boundp (quote chat-tool-system-parts)))
        (chat-tool-system-parts buf)
        '())
    (if (and tools?
             (boundp (quote preset-prompt-parts))
             (boundp (quote chat-presets-of)))
        (preset-prompt-parts (chat-presets-of buf))
        '())
    (list (list "chat-preamble" (chat-preamble buf))
          (list "code" (chat-code-prompt buf)))))

(define (chat-live-system-prompt-parts buf &optional tools?)
  (let* ((source (chat-live-system-prompt-source-parts buf tools?))
         (parts (if (boundp (quote prompt-section-parts))
                    (prompt-section-parts source)
                    source)))
    (if (boundp (quote prompt-parts-enabled))
        (prompt-parts-enabled buf parts)
        parts)))

(define (chat-system-prompt-parts buf &optional tools?)
  (let* ((target (or (buffer-ref buf) buf))
         (live (chat-live-system-prompt-parts target tools?)))
    (if (boundp (quote chat-prompt-snapshot-parts))
        (chat-prompt-snapshot-parts target 'direct live)
        live)))

;; A model can run its tools and end the turn with no text, which leaves
;; the user asking "done?". The direct lane then sends this once, in the
;; same turn. "" turns the nudge off.
(defvar 'chat-empty-reply-nudge
  "You ended your turn without a reply. In two or three sentences, tell the user what you did and what is left.")

;; A steer moves an ACP turn's close off the model result and onto an idle
;; signal the adapter can lose. The turn then never closes on the wire and
;; the chat says "streaming" at an agent that stopped. The runtime waits
;; this many seconds after the result for the close, then ends the turn
;; itself. 0 turns the recovery off. A model can think for a minute
;; and send no event while it thinks, so 45 seconds cancelled turns that
;; still worked. 180 matches the wait for a silent first event.
(defvar 'chat-steer-settle-seconds 180)

;; The other silence. A connector can take the prompt and say nothing at
;; all: no text, no tool, no result, no end. Such a turn never closes on
;; the wire and the chat waits at "waiting..." for good. The runtime waits
;; this many seconds for the connector's FIRST event, then ends the turn
;; and reconnects the session. 0 turns the recovery off.
(defvar 'chat-silent-turn-seconds 180)

(define (chat-thread-context slug display)
  (let* ((name (agent-buf slug))
         (buf (or (buffer-ref name) name))
         (healed (chat-heal! buf))
         (tools? (and (boundp (quote chat-use-tools)) chat-use-tools)))
    (unless (= healed 0)
      (message (string-append "healed this chat: dropped " (number->string healed)
                              " orphaned tool " (if (= healed 1) "block" "blocks"))))
    (list 'turns (reverse (chat-model-record buf))
          'system (prompt-parts-text (chat-system-prompt-parts buf tools?))
          'tools (if tools? (chat-tools buf) '())
          'dispatcher (chat-tool-dispatch slug)
          'empty-reply-nudge chat-empty-reply-nudge
          'steer-settle-seconds chat-steer-settle-seconds
          'silent-turn-seconds chat-silent-turn-seconds)))

(domain! 'chat)
(effects! '(read))
;; The answer of chat-context, compact, for the first message of a task:
;; the agent starts with it and spends no tool round to ask. The visible
;; items ride in the Editor context block, so they are not repeated here.
(define *chat-context-brief-members* 12)

(define (chat-context-brief &optional buf standing)
  (let* ((c (or standing (chat-context--standing buf)))
         ;; a chat id says nothing to a reader: its title follows it
         (q (lambda (s)
              (let ((title (and (string? s) (string-prefix? "chat:" s) (chat-buffer s))))
                (if title (format "~s (~a)" s title) (format "~s" s)))))
         (members (plist-get c 'group-members))
         (n (length members))
         (shown (if (> n *chat-context-brief-members*)
                    (list-head members *chat-context-brief-members*)
                    members))
         (roles (plist-get c 'roles))
         (tab (plist-get c 'companion-tab)))
    (string-append
      "[Chat context — this is what (chat-context) answers now. Call it again only when the group, companions or visible work change.\n"
      "chat " (q (plist-get c 'chat))
      " · agent " (q (or (plist-get c 'agent) "none"))
      " · group " (q (or (plist-get c 'group) "none"))
      (if (plist-get c 'group-name) (string-append " (" (q (plist-get c 'group-name)) ")") "")
      "\ndirectory " (q (plist-get c 'directory))
      " · connector " (format "~a" (plist-get c 'connector))
      " · model " (format "~a" (plist-get c 'model))
      (if (null? roles) ""
          (string-append "\ncompanions: "
            (string-join (map (lambda (r) (if (cadr r)
                                              (string-append (q (car r)) " (" (format "~a" (cadr r)) ")")
                                              (q (car r))))
                              roles) ", ")))
      (if (= n 0) ""
          (string-append "\ngroup members (" (number->string n) "): "
            (string-join (map q shown) ", ")
            (if (> n (length shown))
                (string-append ", and " (number->string (- n (length shown))) " more")
                "")))
      (if tab (string-append "\ncompanion tab: " (format "~s" tab)) "")
      "]\n\n")))

(public! 'chat-context-brief
  "(chat-context-brief [BUF]) — chat-context as a short text block; the first message of a task carries it")
(catalog-meta! 'function "chat-context-brief" 'domain 'chat 'effects '(read))

(public! 'chat-context
  "(chat-context [CHAT]) — the chat's id and title, group, companions, workspace, visible context, and prompt state; every chat in it is an id, and (chat-buffer ID) gives its buffer")
(public! 'chat-context-tokens
  "(chat-context-tokens BUF) — (used U size S): what this chat occupies of its context window, as the backend counted it")
(public! 'chat-live-system-prompt-parts
  "(chat-live-system-prompt-parts BUF [TOOLS?]) — current direct prompt sections before the conversation freeze")
(public! 'chat-live-system-prompt-source-parts
  "(chat-live-system-prompt-source-parts BUF [TOOLS?]) — unfiltered direct prompt fragments")
(effects! '(write))
(public! 'chat-system-prompt-parts
  "(chat-system-prompt-parts BUF [TOOLS?]) — named system-prompt sections in their exact send order")

(llm-session-context-fn! (lambda (slug display) (chat-thread-context slug display)))

;; ...and the other half of that seam: the turn task appends to the record
;; every message it puts on the wire, synchronously, in the order it sends
;; them. Reading and writing from one process is what makes the replayed
;; prefix byte-identical.
(llm-session-record-fn!
  (lambda (slug role blocks wire)
    (let ((buf (agent-buf slug)))
      (when (buffer-exists? buf)
        (chat-record-push! buf role blocks wire))
      #t)))

(define-command "chat-toggle-view" "Toggle between rich and plain chat transcript"
  (lambda ()
    (let* ((buf (current-buffer))
           (rich? (equal? (buffer-local-value 'render-mode buf) "blocks")))
      ;; "plain", not #f: the chosen view is identity (S11), and a cleared
      ;; local reads as "never chosen" — which the setup would re-default
      (buffer-set-local! buf 'render-mode (if rich? "plain" "blocks"))
      (chat-view-sync! buf)
      (message (if rich? "plain transcript" "rich transcript"))))
  'modes '(chat-mode))

;;; (chat auto-titling died with the bare *chat* surface: a group chat is
;;; named for its group, and there is only one chat interface)

;; Models offered by C-c m / M-x chat-set-model — the seed "favorites" list.
;; ReqLLM's credential-aware inventory (llm-available-models) fills the rest,
;; so a provider with its key set appears here with no code change. Override
;; the favorites in ~/.compos/ai-config.scm:
;;   (set! *llm-models* (list "openai:gpt-5.6-luna" "deepseek:deepseek-chat" ...))
(define *llm-models*
  (list "openai:gpt-5.6-luna"
        "openrouter:x-ai/grok-4.7"
        "openrouter:moonshotai/kimi-k3.1-pro"
        "openrouter:anthropic/claude-sonnet-5"
        "claude-sonnet-5"
        "claude-opus-5"
        "claude-haiku-5-5"))

;; the same switch, keeping the connector: in place when the running
;; backend can take the model, a seeded fresh session otherwise
(define-command "chat-set-model" "Choose this chat's model"
  (lambda ()
    (let* ((buf (current-buffer))
           (slug (buffer-local-value 'agent-slug buf))
           (cname (or (buffer-local-value 'agent-connector buf) *default-connector*)))
      (if (not (or slug (buffer-local-value 'agent-saved-mark buf)))
          (message "not a chat buffer")
          (minibuffer-read
            (string-append "Model (now "
                           (or (buffer-local-value 'agent-model buf)
                               (if (connector-can? cname 'stateless)
                                   (llm-model)
                                   "connector default"))
                           "): ")
            (chat-model-options buf cname)
            (lambda (m)
              (unless (equal? (string-trim m) "")
                (if slug
                    (message
                      (string-append cname " · " m
                        (if (equal? (chat-switch! buf #f m) 'in-place)
                            " — switched in place"
                            " — fresh session, the chat carries over")))
                    ;; no runtime yet: the model is just an identity local
                    (begin
                      (buffer-set-local! buf 'agent-model m)
                      (agent-update-modeline! buf)
                      (message (string-append cname " · " m))))
                (when (boundp (quote workspace-llm-defaults-note!))
                  (workspace-llm-defaults-note! buf))))))))
  'modes '(chat-mode))

;; send the region to the chat buffer as context, then open it
(define-command "chat-send-region" "Add the region to the chat buffer as context"
  (lambda ()
    (let ((text (region-text)))
      (if (equal? text "")
          (message "No region")
          (begin
            (unless (chat-buffer? (current-buffer)) (run-command "llm-companion-open"))
            (insert! (string-append "```\n" text "\n```\n"))
            (message "Region added to chat"))))))

(domain! 'chat)
(effects! '(write))

;; Set a chat's title by renaming its buffer in place.
(define (chat-title chat title)
  (let ((buf (or (chat-buffer chat) chat))
        (base (string-trim title)))
    (if (or (equal? base "")
            ;; a chat born with its name keeps it
            (buffer-local-value 'inhibit-retitle buf))
        #f
        ;; a name another buffer wears takes the next free <N>: a retitle
        ;; that fails quietly leaves the chat under its default name
        (let loop ((n 2) (name base))
          (cond
            ;; a chat that already wears this name is titled all the same:
            ;; the local is what says so, and the auto-titler reads it
            ((equal? name buf) (buffer-set-local! name 'chat-title name) name)
            ((rename-buffer! buf name)
             ;; a title, once set, is the chat's own: the auto-titler names
             ;; a chat that has none, and never renames one that has
             (buffer-set-local! name 'chat-title name)
             name)
            ((and (buffer-known? name) (< n 100))
             (loop (+ n 1) (string-append base "<" (number->string n) ">")))
            (else #f))))))

(public! 'chat-title
  "(chat-title CHAT TITLE) — set the title of CHAT, a chat id, by renaming its buffer; the name it took (TITLE, or TITLE<N> when another buffer wears it), or #f when the chat has inhibit-retitle")

(define (chat-title--first-summary buf)
  ;; the label the chat wore first: chat-summary-log is newest-first, so
  ;; its last entry is the opening sentence. A chat that has one summary
  ;; and no log yet answers with that.
  (let ((log (buffer-local-value 'chat-summary-log buf)))
    (if (pair? log)
        (cadr (car (reverse log)))
        (buffer-local-value 'chat-summary buf))))

;; A chat's title is the first label its running summary wrote, and a
;; title does not move: the summary keeps saying what the work is doing
;; now, the title keeps saying what the chat is. The lists and the bar
;; show this. chat-title, typed, renames the buffer and wins over it.
(public! 'chat-title-of
  "(chat-title-of BUF) — the chat's fixed title: the first label its running summary wrote")
(define (chat-title-of buf)
  (let ((t (buffer-local-value 'chat-title buf)))
    (if (and (string? t) (not (equal? t "")))
        t
        (chat-title--first-summary buf))))
(catalog-meta! 'function "chat-title-of" 'domain 'chat 'effects '(read))

(define-command "chat-title" "Set the current chat's title"
  (interactive
    (lambda (k)
      (let ((buf (current-buffer)))
        (if (not (chat-buffer? buf))
            (message "not a chat buffer")
            (minibuffer-read "Chat title: " '()
              (lambda (title)
                ;; empty input takes the chat's first running summary, the
                ;; sentence that already names the work
                (let ((name (if (equal? (string-trim title) "")
                                (chat-title--first-summary buf)
                                title)))
                  (if (not name)
                      (message "No summary yet; type a title")
                      (k (list buf name))))))))))
  chat-title
  'show (lambda (name)
          (message (if name
                       (string-append "Chat title: " name)
                       "Chat title cannot be empty or is already taken")))
  'modes '(chat-mode))

;; the title names the chat, so the key that sets it lives on chat-mode's
;; own map beside C-c C-k and C-c C-v; M-x still reaches it from anywhere,
;; where the chat-buffer? guard turns it away.
(mode-keys! "chat-mode" '(("C-c C-t" "chat-title")))


;;; --- the conversation is named for its group ------------------------------------
;;; A chat's name is DERIVED, never invented: *chat:<group>*, and a group
;;; founded on one buffer carries that buffer's name. So a chat reads as the
;;; work it accompanies, and it follows that work when the name moves.
;;; groups.scm owns the derivation (group-chat-name) and the re-derive
;;; (group-chat-rederive!).
;;;
;;; A small model used to read the recent turns and title the chat. That is
;;; gone: it cost a call every third turn, it made the name drift away from
;;; the buffer it accompanies, and a stale title stranded every store that
;;; named the chat.
;;;
;;; M-x buffer-rename still works on a chat and the name sticks: a name the
;;; person typed is not derived, so no re-derive replaces it.

(domain! 'chat)
(effects! '(read))

(defgroup 'chat "Chats: the conversation of record.")

;; What counts as a turn on this surface: the chat lane records the user's
;; messages, and llm-mode's M-o records one response range per send. One
;; number, so one count covers every chat surface.
(define (chat-turn-count buf)
  (let ((record (chat-record buf)))
    (if (pair? record)
        (length (filter (lambda (t) (equal? (plist-get t 'role) "user")) record))
        (length (or (buffer-local-value 'llm-responses buf) '())))))

(category! 'chat)
(public! 'chat-turn-count
  "(chat-turn-count BUF) — how many user turns a chat surface holds")

;;; --- the chat log: every conversation, saved -------------------------------------
;;; Every chat writes itself to <compos-home>/chats/<id>.chat when a turn
;;; ends. The file is the same .chat format that C-x C-s writes, so it
;;; opens in the editor, revives, and feeds the acceptance replay below.
;;; One conversation is one file: 'chat-log-id is a conversation local,
;;; so a reset keeps the old file as an archive and the next turn starts
;;; a new file. agent.scm calls chat-log-save! on turn-end and on error.

(domain! 'chat)
(effects! '(write))

;; the pre-group flat archive. A chat with no group — none of them once —
;; still lands here, and it stays the fallback so an old archive keeps
;; reading back.
(define (chat-log-legacy-dir) (string-append (compos-home) "/chats"))

;; the directory THIS chat archives to: a member of a group logs into
;; that group's home (group-home-dir, groups.scm), so C-c C-h group-home
;; shows every chat the group ever had, beside whatever else it saved.
;; A chat with no group falls back to the flat legacy archive.
(define (chat-log-dir-for buf)
  (let ((g (and buf (buffer-group buf))))
    (if g
        (string-append (group-home-dir g) "/chats")
        (chat-log-legacy-dir))))

(define (chat-log-files-in dir)
  (if (not (file-exists? dir))
      '()
      (map (lambda (name) (string-append dir "/" name))
           (filter (lambda (name) (string-suffix? ".chat" name))
                   (list-dir dir)))))

;; Every folder that can hold a log. The disk names them, not the group
;; records: a killed group leaves its folder, and its chats stay readable.
(define (chat-log-dirs)
  (let ((homes (string-append (compos-home) "/groups")))
    (cons (chat-log-legacy-dir)
          (filter file-exists?
                  ;; list-dir names a directory with its slash
                  (map (lambda (name) (string-append homes "/" name "chats"))
                       (filter (lambda (name) (string-suffix? "/" name))
                               (if (file-exists? homes) (list-dir homes) '())))))))

(define (chat-log-files)
  (apply append (map chat-log-files-in (chat-log-dirs))))

(effects! '(read))
(public! 'chat-log-files
  "(chat-log-files) — every archived conversation as a .chat path")

;; Reset deliberately forgets 'chat-log-id, so recovery cannot depend on the
;; current buffer remembering which conversation came before it.  Present the
;; concise enough for completion, while the callback resolves the full path.
(define *chat-log-files-newest* #f)
(define (chat-log-files-newest)
  ;; Every saved log, newest first. Listing 70 folders and dating 600 files
  ;; cost ~30 ms on each draw of the chat list, so the answer is kept until
  ;; a folder's own date moves: that is a log added or removed. A log an
  ;; open chat appends to keeps its old place here until then.
  (let* ((dirs (chat-log-dirs))
         (key (map (lambda (d) (list d (and (file-exists? d) (file-mtime d)))) dirs)))
    (if (and *chat-log-files-newest* (equal? (car *chat-log-files-newest*) key))
        (cadr *chat-log-files-newest*)
        (let ((paths (map cadr
                       (sort
                         (map (lambda (path) (list (- 0 (file-mtime path)) path))
                              (chat-log-files))))))
          (set! *chat-log-files-newest* (list key paths))
          paths))))

(public! 'chat-log-files-newest
  "(chat-log-files-newest) — every archived .chat path, newest first; kept until a chats folder changes")

(define (chat-log-leaf path)
  (cadr (path-split path)))

(define (chat-log-path-by-leaf leaf paths)
  (let ((matches
          (filter (lambda (path) (equal? (chat-log-leaf path) leaf)) paths)))
    (and (pair? matches) (car matches))))

(define-command "chat-restore" "Restore a locally archived conversation"
  (lambda ()
    (let ((paths (chat-log-files-newest))
          (g (frame-group)))
      (if (null? paths)
          (message "No archived chats")
          (minibuffer-read* "Restore chat: " (map chat-log-leaf paths)
            (list
              (list 'confirm
                (lambda (leaf)
                  (let ((path (chat-log-path-by-leaf leaf paths)))
                    (if path
                        (let* ((buf (visit-in-group path g))
                               (title (and buf (buffer-local-value 'chat-title buf))))
                          ;; chat-file-init! restores the title local from the
                          ;; archive header. Give the revived chat that name
                          ;; again instead of leaving it named after its file.
                          (when (and (string? title) (not (equal? title "")))
                            (chat-title buf title))
                          ;; the chats it spawned come back with it
                          (when (and buf (boundp 'chat-open-children))
                            (chat-open-children buf))
                          buf)
                        (message "No such archived chat")))))))))))

;; a group title becomes a file name: keep word characters, dot and dash
(define (chat-log-name g)
  (let loop ((s g))
    (let ((r (re-replace "[^A-Za-z0-9._-]" s "-")))
      (if (equal? r s) s (loop r)))))

;; this conversation's id, assigned on first save. The time prefix sorts
;; the directory by age; the suffix loop keeps two same-second chats with
;; the same title in two files.
(define (chat-log-id! buf)
  ;; the file is written later, so a chat minted in the same second as another
  ;; finds no file yet: an id a live chat holds is taken too
  (or (buffer-local-value 'chat-log-id buf)
      (let ((base (string-append
                    (number->string (current-time)) "-"
                    (chat-log-name (or (buffer-group buf)
                                       (buffer-local-value 'agent-slug buf)
                                       "chat")))))
        (let loop ((n 0))
          (let ((id (if (= n 0)
                        base
                        (string-append base "-" (number->string n)))))
            (if (or (file-exists? (string-append (chat-log-dir-for buf) "/" id ".chat"))
                    (find (lambda (b) (equal? (buffer-local-value 'chat-log-id b) id))
        (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t))))
                (loop (+ n 1))
                (begin (buffer-set-local! buf 'chat-log-id id) id)))))))

(public! 'chat-log-path
  "(chat-log-path BUF) — the file this conversation logs itself to")
(define (chat-log-path buf)
  (string-append (chat-log-dir-for buf) "/" (chat-log-id! buf) ".chat"))

(public! 'chat-log-save!
  "(chat-log-save! BUF) — write this conversation to its group's home, else <compos-home>/chats, as a .chat file")
(define (chat-log-save! buf)
  (let ((text (chat-file-text buf)))
    (when text
      (write-file! (chat-log-path buf) text)
      ;; the size a buffer list prints beside this chat. The writer knows
      ;; it; without this every draw of the table stats the log file of
      ;; every chat in the workspace to find the same number out again.
      (buffer-set-local! buf 'chat-log-size (string-byte-length text)))))

;;; --- replay: a saved chat drives the editor again --------------------------------
;;; A .chat file becomes a scripted stub session: the user turns are the
;;; prompts, and everything the assistant did after each prompt is one
;;; stub turn — chunks, tool calls, tool results. The acceptance tests
;;; send the prompts through the real key path and compare the surface
;;; and the rebuilt record with the file. A chat that does not replay
;;; names the affordance the editor is missing.

(effects! '(pure))

;; one recorded block -> stub events, newest first onto ACC
(define (chat-replay-block-events b acc)
  (let ((kind (car b)))
    (cond
      ((equal? kind "text")
       (cons (list 'type 'chunk 'text (car (cdr b))) acc))
      ;; ("tool-use" ID NAME INPUT-JSON) -> a running tool card
      ((equal? kind "tool-use")
       (cons (list 'type 'tool-call
                   'id (car (cdr b))
                   'name (car (cdr (cdr b)))
                   'input (if (pair? (cdr (cdr (cdr b))))
                              (or (car (cdr (cdr (cdr b)))) "")
                              "")
                   'kind "tool" 'status "pending")
             acc))
      ;; ("tool-result" ID OUTPUT ERROR?) -> the card completes
      ((equal? kind "tool-result")
       (cons (list 'type 'tool-update
                   'id (car (cdr b))
                   'status (if (and (pair? (cdr (cdr (cdr b))))
                                    (car (cdr (cdr (cdr b)))))
                               "failed" "completed")
                   'output (if (pair? (cdr (cdr b)))
                               (or (car (cdr (cdr b))) "")
                               ""))
             acc))
      (else acc))))

;; RECORD (oldest first) -> (prompts (P ...) script (EVENTS ...)), aligned:
;; script turn N plays when prompt N is sent. Tool results ride user-role
;; turns on the wire, so they land in the stub turn that is open, not in a
;; new prompt. Assistant content before the first prompt (a seed
;; transcript) does not replay.
(define (chat-replay-plan record)
  (let loop ((ts record) (prompts '()) (script '()) (cur '()) (open #f))
    (if (null? ts)
        (list 'prompts (reverse prompts)
              'script (reverse (if open (cons (reverse cur) script) script)))
        (let* ((t (car ts))
               (role (plist-get t 'role))
               (blocks (or (plist-get t 'blocks) '())))
          (cond
            ((equal? role "user")
             (let ((cur1 (if open
                             (fold (lambda (acc b)
                                     (if (equal? (car b) "tool-result")
                                         (chat-replay-block-events b acc)
                                         acc))
                                   cur blocks)
                             cur))
                   (text (chat-turn-display t)))
               (if (equal? text "")
                   (loop (cdr ts) prompts script cur1 open)
                   (loop (cdr ts)
                         (cons text prompts)
                         (if open (cons (reverse cur1) script) script)
                         '()
                         #t))))
            ((equal? role "assistant")
             (loop (cdr ts) prompts script
                   (if open
                       (fold (lambda (acc b) (chat-replay-block-events b acc))
                             cur blocks)
                       cur)
                   open))
            (else (loop (cdr ts) prompts script cur open)))))))

(effects! '(read))

;; PATH -> the replay plan plus the expected conversation, or #f when the
;; file does not read. A v1 file (or a hand-written one) has only the
;; transcript: its turns replay as plain text turns.
(define (chat-replay-file path)
  (let ((text (read-file path)))
    (and text
         (let* ((nl (string-index text "\n"))
                (line (if nl (substring-bytes text 0 nl) text))
                (header (chat-parse-header line))
                (recorded (chat-file-record text))
                (record
                  (or recorded
                      (map (lambda (t)
                             (list 'role (car t)
                                   'blocks (list (list "text" (car (cdr t))))))
                           (chat-parse-transcript
                             (substring-bytes text (or nl 0)
                               (or (chat-file-record-at text)
                                   (string-byte-length text))))))))
           (append (chat-replay-plan record)
                   (list 'turns (chat-record-turns record)
                         'record record
                         'header (or header '())))))))

(define (chat-log-read path)
  (let ((plan (chat-replay-file path)))
    (and plan
         (list 'path path
               'header (plist-get plan 'header)
               'prompts (plist-get plan 'prompts)
               'turns (plist-get plan 'turns)
               'record (plist-get plan 'record)))))

(effects! '(read))
(public! 'chat-log-read
  "(chat-log-read PATH) — an archived chat as path, header, prompts, display turns, and full record")

(effects! '(write))
(public! 'chat-replay-start!
  "(chat-replay-start! PATH) — replay a saved .chat on a scripted stub backend; sends the first prompt and returns (slug S prompts ALL turns EXPECTED)")

(define (chat-replay-start! path)
  (let ((plan (chat-replay-file path)))
    (cond
      ((not plan) (error "chat-replay: cannot read" path))
      ((null? (plist-get plan 'prompts))
       (error "chat-replay: no user turns in" path))
      (else
        (let* ((prompts (plist-get plan 'prompts))
               (slug (execute* (car prompts)
                       (list 'backend "stub"
                             'script (plist-get plan 'script)))))
          (list 'slug slug
                'prompts prompts
                'turns (plist-get plan 'turns)))))))

;; ---------------------------------------------------------------------------
;; The running summary: one sentence that says what this chat is doing.
;; agent.scm nudges chat-summary-note-tool! on every tool call; the debounce
;; folds a burst into one cheap-model completion, in the background and in
;; silence -- the paragraph only lands in the chat-summary buffer-local. It
;; rides the .chat header line into the archive, and chat-file-init! seeds it
;; back on restore, so a chats list can say what an archived chat was doing
;; from its first line alone.

(domain! 'chat)
(effects! '(write external spend))

(defcustom 'chat-summary-model "claude-haiku-5-5"
  "The cheap model that keeps each chat's one-sentence running summary."
  'group 'chat 'type 'string)

(define *chat-summary-debounce-ms* 10000)
(define *chat-summary-tail-lines* 60)

;; How long a chat's running summary may be. A longer answer is cut at a word. One sentence of a turn summary usually fits inside it.
(define chat-summary-max-bytes 180)

(defcustom 'chat-title-max-bytes 56
  "How long a chat's title may be. The name is a label, not a sentence."
  'group 'chat 'type 'integer)

(defcustom 'chat-title-min-bytes 25
  "The shortest opening prompt that earns a title when JEV cannot judge one. Below it the chat stays untitled and the next prompt tries again."
  'group 'chat 'type 'integer)

;; How many words a chat's title may hold. The card writer answers with a factual title of three to eight words; a chat shows a label.
(define chat-title-max-words 6)

;; one line, because the .chat header is one line
;; N bytes at most, cut at the last word inside the budget so the line
;; ends on a word and not mid-syllable
(define (chat-summary--clip s n)
  (if (<= (string-byte-length s) n)
      s
      (let* ((head (substring-bytes s 0 n))
             (sp (string-rindex head " ")))
        (string-trim (if (and sp (> sp (quotient n 2)))
                         (substring-bytes head 0 sp)
                         head)))))

;; Keep both the opening and the closing of a long reply: clipping only the
;; head dropped closing questions and conclusions, which made the turn judge
;; think the reply cut off mid-answer and mark the chat working.
(define (chat-summary--clip-middle s n)
  (if (<= (string-byte-length s) n)
      s
      (let* ((sep "\n[...]\n")
             (budget (- n (string-byte-length sep))))
        (if (< budget 20)
            (chat-summary--clip s n)
            (let* ((head-n (quotient budget 2))
                   (tail-n (- budget head-n))
                   (head (chat-summary--clip s head-n))
                   (len (string-byte-length s))
                   (tail-raw (substring-bytes s (- len tail-n) len))
                   (sp (string-index tail-raw " "))
                   (tail (string-trim (if (and sp (< sp (quotient tail-n 2)))
                                          (substring-bytes tail-raw (+ sp 1) (string-byte-length tail-raw))
                                          tail-raw))))
              (string-append head sep tail))))))

;; Words that cannot end a label. The clip below is a hard cut at a word
;; count, and a hard cut is what left this chat wearing "A user requests a
;; correction to": a title hanging on its preposition.
(define chat-title--dangling
  '("a" "an" "and" "as" "at" "but" "by" "for" "from" "in" "into" "is"
    "its" "of" "on" "or" "that" "the" "their" "this" "to" "was" "were"
    "with"))

(define (chat-title--trim-dangling words)
  (if (or (null? words) (null? (cdr words)))
      words
      (let ((last (string-downcase (car (reverse words)))))
        (if (member last chat-title--dangling)
            (chat-title--trim-dangling (reverse (cdr (reverse words))))
            words))))

;; A chat's title is a label, not a sentence. The card writer is asked for
;; three to six words; anything longer is clipped here, and then trimmed
;; back to a word that can end a phrase, so a clipped label still names
;; something instead of trailing off.
(define (chat-title--short s)
  (let ((words (filter (lambda (w) (not (equal? w "")))
                       (string-split (string-trim s) " "))))
    (string-join (chat-title--trim-dangling
                   (chat-take words chat-title-max-words))
                 " ")))

;; The bar and the buffer name hold one line, and the card writer answers
;; in one sentence or two: the first names the work, the second elaborates.
;; Take the first, so the line is short because it says less, and not
;; because something cut it.
(define (chat-summary--first-sentence s)
  (let* ((t (string-trim s))
         (i (string-index t ". ")))
    (if i (substring-bytes t 0 (+ i 1)) t)))

(define (chat-summary--flatten s)
  (let loop ((cur s))
    (let ((next (re-replace "[\\s][\\s]+|[\\n\\t\\r]" cur " ")))
      (if (equal? next cur)
          ;; the bar, the buffer name and the .chat header all show this
          ;; line whole, so a model that answers in two sentences must not
          ;; be the thing that decides how wide they are
          (chat-summary--clip (string-trim cur) chat-summary-max-bytes)
          (loop next)))))

;; the tail of the rendered transcript, cut on line boundaries so a
;; multibyte character never splits
(define (chat-summary--tail buf)
  (let* ((lines (string-split
                  (chat-turns-text (reverse (chat-model-record buf))) "\n"))
         (n (length lines)))
    (let loop ((ls lines) (extra (- n *chat-summary-tail-lines*)))
      (if (and (pair? ls) (> extra 0))
          (loop (cdr ls) (- extra 1))
          (string-join ls "\n")))))

;; The passage a card writer is asked to name. The transcript is the wrong
;; passage: it is mostly tool output, greps and source, so a model that
;; names a passage faithfully names that -- one chat came out
;; "Explanation of a specific term", which is a fair title for a slab of
;; Elixir and tells you nothing about the chat. A chat's subject is in what
;; the person asked for. So the passage is the user's own turns: the first,
;; which says what the chat is for, and the most recent, which say what it
;; is on now.
(define *chat-summary-brief-bytes* 1200)

(define (chat-summary--recent-asks asks budget)
  ;; walked newest-first so the newest asks are the ones that survive the
  ;; budget, and consed back into the order they were said in
  (let loop ((rev (reverse asks)) (left budget) (kept '()))
    (if (or (null? rev) (<= left 0))
        kept
        (let* ((a (string-trim (car rev)))
               (n (+ 1 (string-length a))))
          (if (equal? a "")
              (loop (cdr rev) left kept)
              (loop (cdr rev) (- left n) (cons a kept)))))))

(define (chat-summary--brief buf)
  ;; the record is newest-first; a passage reads in the order it was said
  (let* ((turns (reverse (chat-record-turns (chat-model-record buf))))
         (all-asks (map (lambda (p) (car (cdr p)))
                        (filter (lambda (p) (equal? (car p) "user")) turns)))
         (real-asks (filter (lambda (a)
                              (let ((t (string-trim a)))
                                (and (not (equal? t "Continue."))
                                     (not (and (boundp 'agent-wake-source) (agent-wake-source t))))))
                            all-asks))
         (asks (if (null? real-asks) all-asks real-asks)))
    (if (null? asks)
        (chat-summary--tail buf)
        (let* ((recent (chat-summary--recent-asks asks *chat-summary-brief-bytes*))
               (opening (string-trim (car asks)))
               (lines (if (or (null? recent) (equal? opening (car recent)))
                          recent
                          (cons opening recent)))
               (text (string-join lines "\n")))
          (if (equal? (string-trim text) "") (chat-summary--tail buf) text)))))

;;; --- the two moments ------------------------------------------------------
;;; A chat learns two things about itself, at two moments, from the same
;;; on-device card writer.
;;;
;;; The first prompt names it. The passage is that prompt: it is what the
;;; person came to do, and a name that moves under you is worse than a
;;; plain one, so this runs once and never again.
;;;
;;; Every finished turn says what the agent just did. The passage is that
;;; turn alone -- the ask, the reply, and the tools it ran -- so the line
;;; is about the work that just happened and not about the chat, which
;;; the title already names. One line per turn, kept in the summary log.

;; How much of a finished turn the card writer reads when it says what the agent did.
(define chat-summary-turn-bytes 1400)

;; How long one entry of the summary log may be. The bar clips what it
;; shows; the log keeps the whole action and its result.
(define chat-summary-turn-max-bytes 360)

;; The word a summary line starts with in the chat's text.
(define chat-summary-prefix "summary: ")

(define (chat-summary--one-line s n)
  (let loop ((cur s))
    (let ((next (re-replace "[\\s][\\s]+|[\\n\\t\\r]" cur " ")))
      (if (equal? next cur)
          (chat-summary--clip (string-trim cur) n)
          (loop next)))))

;; The prompt for one log entry. The log is read top to bottom as the
;; story of the chat, so each entry says what was done and what came of it.
(define (chat-summary--recent-done buf)
  "Recent completed turn summaries (oldest first, up to 4), so the judge knows what earlier turns already finished."
  (let* ((log (or (buffer-local-value 'chat-summary-log buf) '()))
         (recent (reverse (take log 4))))
    (string-join
      (filter (lambda (s) (not (equal? s "")))
              (map (lambda (entry)
                     (let ((txt (and (pair? entry) (pair? (cdr entry)) (cadr entry))))
                       (if (string? txt) (string-append "- " (chat-summary--clip (string-trim txt) 180)) "")))
                   recent))
      "\n")))

(define (chat-summary--turn-prompt passage &optional goal topic done-earlier)
  (string-append
    "You write one entry of a work log for a chat between a person and a"
    " coding agent, and you judge where the chat stands against its original"
    " goal. Below is GOAL, what the person asked for in order, then what"
    " earlier turns already finished, then the latest turn. The original goal"
    " is the first real request in GOAL: a greeting is not one, and later"
    " requests follow it up but do not replace it.\n"
    "Answer with exactly four lines and nothing else.\n"
    "TITLE: three to six words naming the subject (files, features, people).\n"
    "DESC: what the agent did and what came of it, in past tense, as one or"
    " two short sentences: the action first, then the result. Name the"
    " files, functions and commands. If the agent only answered a question,"
    " give the answer. If it asks the person something or is waiting, say"
    " what for. Do not start with The agent, The assistant or The user;"
    " start with the verb, e.g. Added X to Y; the picker now shows Z.\n"
    "STATUS: one word, a dash, and a reason of at most ten words. Use DONE"
    " EARLIER so you never treat already-finished work as still pending."
    " Finishing the latest request is done. Reaching the original goal is"
    " success. They are not the same. The word is one of:\n"
    "  working: ONLY when the assistant left the latest request visibly"
    " unfinished (stopped mid-step, promised a next action it has not run,"
    " or is still executing a multi-step build), not blocked and not waiting"
    " on the person.\n"
    "  success: the original goal itself is reached, and nothing the person"
    " asked for along the way is still open. The reason says what reached it.\n"
    "  done: the latest request is finished or answered, but the original"
    " goal is not reached, is still being discussed, or you cannot tell. An"
    " answered question or a finished step is done. The reason says what the"
    " goal still lacks.\n"
    "  blocked: the goal cannot move forward because of an error, failure,"
    " or missing access the agent cannot fix.\n"
    "  needs-you: the agent's last message asks the person a question, or for"
    " a choice, an approval or a review, even when it also reports finished"
    " work. A next step it only mentions, without asking, is not a question.\n"
    "  idle: the chat has no concrete goal yet, only greetings or small talk.\n"
    "TOPIC: SAME when the latest request goes on with the current topic;"
    " otherwise three to six words naming the new subject, as a section"
    " heading would. A new topic is a different subject, not the next step"
    " of the same work: a fix, a test or a follow-up on the same feature is"
    " SAME. With no current topic, name the topic.\n"
    "Plain text only: no markdown, no emoji. Write in the passage's language."
    "\n\nGOAL:\n" (if (and (string? goal) (not (equal? goal ""))) goal "(unknown)")
    (if (and (string? done-earlier) (not (equal? (string-trim done-earlier) "")))
        (string-append "\n\nDONE EARLIER:\n" done-earlier)
        "")
    "\n\nCURRENT TOPIC:\n" (if (and (string? topic) (not (equal? topic ""))) topic "(none yet)")
    "\n\nPASSAGE:\n" passage))

(define (chat-summary--first-ask buf)
  ;; the record is newest-first, so the first ask is at the far end
  (let loop ((ts (reverse (chat-record buf))))
    (cond ((null? ts) #f)
          ((and (equal? (plist-get (car ts) 'role) "user")
                (not (equal? (string-trim (chat-turn-display (car ts))) "")))
           (string-trim (chat-turn-display (car ts))))
          (else (loop (cdr ts))))))

;; The goal a turn is judged against: the open todo this chat holds, else
;; the ask that opened the chat. The latest ask alone cannot say whether
;; the work is done -- "go on" is not a goal.
(define (chat-summary--goal buf)
  (let* ((who (buffer-local-value 'chat-id buf))
         (held (and (string? who) (boundp 'todo-list)
                    (report-errors "chat summary: read the assigned todos" (lambda () (todo-list (list 'assignee who))))))
         (t (and (pair? held) (car held))))
    (if t
        (chat-summary--clip
          (string-append (plist-get t 'title)
            (let ((g (plist-get t 'goal)))
              (if (and (string? g) (not (equal? (string-trim g) "")))
                  (string-append "\nGoal: " (string-trim g))
                  ""))
            (let ((n (plist-get t 'notes)))
              (if (and (string? n) (not (equal? (string-trim n) "")))
                  (string-append "\n" n)
                  "")))
          1200)
        (let* ((brief (chat-summary--brief buf))
               (ask (if (and (string? brief) (not (equal? (string-trim brief) "")))
                        brief
                        (chat-summary--first-ask buf))))
          (and ask (chat-summary--clip ask 800))))))

;; done is the latest request; success is the chat's original goal
(define chat-goal-statuses '(working done success blocked needs-you idle))

;; STATUS: WORD - REASON, from the card writer's answer. A word outside
;; these is no status: the turn keeps its line and judges nothing.
(define (chat-summary--strip-md s)
  (string-trim (re-replace "^[*_`#\\s-]+" (string-trim s) "")))

(define (chat-summary--parse-status raw)
  (let loop ((lines (string-split raw "\n")))
    (if (null? lines)
        #f
        (let ((line (chat-summary--strip-md (car lines))))
          (if (string-prefix? "STATUS:" (string-upcase line))
              (let* ((rest (string-trim (re-replace "^[*_`\\s]+" (substring line 7 (string-length line)) "")))
                     (m (re-match "^([A-Za-z_-]+)[*_`\\s]*[-:–—,]*[\\s]*(.*)$" rest))
                     (raw-word (and m (string-downcase (cadr m))))
                     (word (if (equal? raw-word "needs_you") "needs-you" raw-word))
                     (sym (and word (string->symbol word))))
                (and (memq sym chat-goal-statuses)
                     (list sym (chat-summary--one-line (or (caddr m) "") 120))))
              (loop (cdr lines)))))))

;; TOPIC: SAME, or the words that name a new subject. A topic the chat is
;; already on is no change; neither is an empty or missing line.
(define (chat-summary--parse-topic raw current)
  (let loop ((lines (string-split raw "\n")))
    (if (null? lines)
        #f
        (let ((line (chat-summary--strip-md (car lines))))
          (if (string-prefix? "TOPIC:" (string-upcase line))
              (let ((t (string-trim (re-replace "[.]+$" (string-trim (re-replace "^[*_`\\s]+" (substring line 6 (string-length line)) "")) ""))))
                (and (not (equal? t ""))
                     (not (equal? (string-upcase t) "SAME"))
                     (not (and (string? current) (equal? (string-downcase t) (string-downcase current))))
                     (chat-summary--one-line t 80)))
              (loop (cdr lines)))))))

;; Topic headings. The per-turn judge says when the talk moved to a new
;; subject; the rich view draws the heading above the ask that opened it,
;; so the transcript's bytes and every block range stay as they were.
;; 'chat-topics is ((BYTE TOPIC TIME) ...), oldest first, a conversation
;; local: it survives a restart, a reset drops it. The record keeps
;; each topic as a status line, so the .chat file and the chat finder
;; have it too.
(define chat-topic-prefix "Topic: ")

(define (chat-topic-current buf)
  (or (buffer-local-value 'chat-topic buf)
      (let ((ts (buffer-local-value 'chat-topics buf)))
        (and (pair? ts) (cadr (list-ref ts (- (length ts) 1)))))))
(public! 'chat-topic-current "(chat-topic-current BUF) -> the topic the chat BUF is on now, or #f")
(catalog-meta! 'function "chat-topic-current" 'effects '(read))

(define (chat-topic--turn-start buf)
  ;; the ask that opened this turn: the oldest user block since the newest
  ;; summary, a person's words before a hook's or an event's
  (let loop ((bs (or (buffer-local-value 'agent-blocks buf) '())) (any #f) (person #f))
    (cond ((or (null? bs) (equal? (nth 2 (car bs)) "status")) (or person any))
          ((equal? (nth 2 (car bs)) "user")
           (let ((said (and (> (length (car bs)) 3) (nth 3 (car bs)))))
             (loop (cdr bs) (car (car bs))
                   (if (and (string? said) (string-prefix? "[" (string-trim said))) person (car (car bs))))))
          (else (loop (cdr bs) any person)))))

(define (chat-topic-land! buf topic)
  (let ((pos (chat-topic--turn-start buf)))
    (buffer-set-local! buf 'chat-topic topic)
    (when pos
      (buffer-set-local! buf 'chat-topics
        (append (filter (lambda (t) (not (= (car t) pos)))
                        (or (buffer-local-value 'chat-topics buf) '()))
                (list (list pos topic (current-time)))))
      ;; the rich view draws the heading above that ask (chat-view--with-topic)
      (when (boundp 'chat-view-redraw!) (chat-view-redraw! buf)))
    (chat-record-push! buf "status" (list (list "text" (string-append chat-topic-prefix topic))) #f)))

(define-style! "chat-topic"
  ".ag-topic { display: block; font-weight: 600; font-size: 1.15em;
     margin: 1.2em 0 0.4em; padding-bottom: 0.2em; border-bottom: 1px solid var(--border, rgba(127,127,127,.35)); }")

;; the newest turn of work: every turn back to the ask that started it,
;; put back in the order it happened
(define (chat-summary--last-turns buf)
  (let loop ((ts (chat-record buf)) (acc '()))
    (cond ((null? ts) acc)
          ((equal? (plist-get (car ts) 'role) "user") (cons (car ts) acc))
          (else (loop (cdr ts) (cons (car ts) acc))))))

(define (chat-summary--uniq l)
  (let loop ((l l) (seen '()))
    (cond ((null? l) (reverse seen))
          ((member (car l) seen) (loop (cdr l) seen))
          (else (loop (cdr l) (cons (car l) seen))))))

(define (chat-summary--blocks-fold turns kind f init)
  (fold (lambda (acc t)
          (fold (lambda (a b) (if (equal? (car b) kind) (f a b) a))
                acc (or (plist-get t 'blocks) '())))
        init turns))

;; A passage, not a dump. The tool names go in as one sentence of prose:
;; the card writer names passages of text, and a block of raw arguments
;; and results is a passage about Elixir, which is how a chat once came
;; out called "Explanation of a specific term".
(define (chat-summary--turn-passage buf)
  (let* ((ts (chat-summary--last-turns buf))
         (asked (and (pair? ts) (equal? (plist-get (car ts) 'role) "user")))
         (ask (if asked (string-trim (chat-turn-display (car ts))) ""))
         ;; assistant turns only: a landed summary is recorded as status,
         ;; and feeding a summary back in is how a line eats itself
         (work (filter (lambda (t) (equal? (plist-get t 'role) "assistant"))
                       (if asked (cdr ts) ts)))
         (prose (string-trim
                  (chat-summary--blocks-fold work "text"
                    (lambda (a b) (string-append a (car (cdr b)) "\n")) "")))
         (tools (chat-summary--uniq
                  (chat-summary--blocks-fold work "tool-use"
                    (lambda (a b) (append a (list (nth 2 b)))) '())))
         (err (buffer-local-value 'agent-turn-error buf)))
    (string-trim
      (string-append
        (if (equal? ask "")
            ""
            (string-append
              (if (and (boundp 'agent-wake-source) (agent-wake-source ask))
                  "System wake: "
                  "The person asked: ")
              (chat-summary--clip ask 400) "\n\n"))
        ;; Tools ran before the final reply; placing them first stops the judge
        ;; from reading a completed tool call as still pending after the reply.
        (if (null? tools)
            ""
            (string-append "The assistant ran " (string-join tools ", ")
                           (if (equal? prose "") "." ", then replied:\n\n")))
        (chat-summary--clip-middle prose chat-summary-turn-bytes)
        (if (and (string? err) (not (equal? (string-trim err) "")))
            (string-append "\n\nThe turn ended with an error: " (chat-summary--clip (string-trim err) 300))
            "")))))

(define (chat-title--card-ready?)
  (and (boundp 'title-card) (title-ready?)))

(public! 'chat-title-first-prompt!
  "(chat-title-first-prompt! BUF [FORCE?]) -- name a chat from its first prompt, once")
(define (chat-title--long-enough? ask)
  (>= (string-byte-length (string-trim ask)) chat-title-min-bytes))

;; A hello is not a subject. K gets #t once the chat has said something to
;; name it by, and agent.scm asks again on every user message while
;; chat-title is unset, so the first substantive turn is the one that
;; titles. JEV judges it when there is a key to reach it with; without one
;; the length of the ask stands in for the judgement.
(define (chat-title--substantive? ask k)
  (if (and (boundp 'jev-ask) (boundp 'jev-noul))
      (jev-ask ask
        (list 'substantive
              (jev-noul (string-append
                          "Does this passage state a task, a question, or a"
                          " problem the writer wants addressed? Answer no"
                          " when it is only a greeting, thanks, or small"
                          " talk.")))
        (lambda (reply)
          (let ((p (and reply (jev-answer-noul reply 'substantive))))
            (k (if p (>= p 0.5) (chat-title--long-enough? ask))))))
      (k (chat-title--long-enough? ask))))

(define (chat-title--land-card! buf ask force?)
  (title-card ask
    (lambda (card)
      (when (and (pair? card) (buffer-known? buf)
                 (or force? (not (string? (buffer-local-value 'chat-title buf)))))
        (chat-title buf (chat-title--short
                          (chat-summary--clip
                            (chat-summary--flatten (car card))
                            chat-title-max-bytes)))))))

(define (chat-title-first-prompt! buf &optional force?)
  (and (buffer-known? buf)
       (or force? (not (string? (buffer-local-value 'chat-title buf))))
       (chat-title--card-ready?)
       ;; the passage is every ask the chat has made, which at the first
       ;; prompt is that prompt and nothing else -- so this is one door,
       ;; not a special case. It matters when chat-retitle forces it: a
       ;; chat's subject is the whole run of asks, and the opening line
       ;; alone named this one "Desertant integration testing summary"
       ;; where the full brief named it "Desertant title and chat summary
       ;; integration".
       (let ((ask (chat-summary--brief buf)))
         (and (string? ask) (not (equal? (string-trim ask) ""))
              (begin
                ;; a forced retitle is the user naming the chat on purpose:
                ;; it asks for no permission from the greeting gate.
                (if force?
                    (chat-title--land-card! buf ask force?)
                    (chat-title--substantive? ask
                      (lambda (yes)
                        (when yes (chat-title--land-card! buf ask force?)))))
                #t)))))

(public! 'chat-summary-turn!
  "(chat-summary-turn! BUF) -- land a one-line summary of the turn that just finished")
(define (chat-summary-bump! buf)
  ;; monotonic turn generation: a slower judge reply from an earlier turn
  ;; never overwrites a newer turn's status or active work
  (when (buffer-known? buf)
    (let ((g (+ 1 (or (buffer-local-value 'chat-summary-gen buf) 0))))
      (buffer-set-local! buf 'chat-summary-gen g)
      g)))

(add-hook! 'chat-turn-start-hook 'chat-summary-bump!)

(define (chat-summary-turn! buf)
  ;; the judge is the hosted model, so it does not wait on the on-device
  ;; card writer
  (and (buffer-known? buf)
       (let ((passage (chat-summary--turn-passage buf)))
         (buffer-set-local! buf 'agent-turn-error #f)
         (and (not (equal? passage ""))
              (let* ((cid (and (boundp 'chat-stable-id!) (chat-stable-id! buf)))
                     (gen (chat-summary-bump! buf))
                     (resolve (lambda ()
                                (or (and (string? cid) (boundp 'chat-buffer) (chat-buffer cid))
                                    (and (buffer-known? buf) buf)))))
                (llm-with-model (chat-summary--turn-prompt passage (chat-summary--goal buf) (chat-topic-current buf) (chat-summary--recent-done buf))
                                chat-summary-model
                  (lambda (raw)
                    (let ((target (resolve)))
                      (when (and target (= gen (or (buffer-local-value 'chat-summary-gen target) 0)))
                        (let* ((card-raw (and (string? raw)
                                              (string-join
                                                (filter (lambda (l)
                                                          (let ((u (string-upcase (chat-summary--strip-md l))))
                                                            (not (or (string-prefix? "STATUS:" u)
                                                                     (string-prefix? "TOPIC:" u)))))
                                                        (string-split raw "\n"))
                                                "\n")))
                               (card (and (string? card-raw) (not (equal? (string-trim card-raw) "")) (title--parse card-raw)))
                               (status (and (string? raw) (chat-summary--parse-status raw)))
                               (topic (and (string? raw) (chat-summary--parse-topic raw (chat-topic-current target))))
                               (desc (and (pair? card) (pair? (cdr card)) (car (cdr card))))
                               (text (cond ((and (string? desc) (not (equal? (string-trim desc) ""))) desc)
                                           ((and (pair? card) (string? (car card)) (not (equal? (string-trim (car card)) ""))) (car card))
                                           (else #f))))
                          ;; the heading goes in before this turn's summary: the
                          ;; turn's first ask is the oldest one since the last summary
                          (when topic
                            (chat-topic-land! target topic))
                          (cond
                            (text
                             ;; an untitled chat takes its name here, and the
                             ;; buffer wears it: a title only in the local
                             ;; leaves the switcher showing *chat:N*
                             (let* ((title (and (pair? card) (string? (car card)) (car card)))
                                    (name (and title
                                               (not (equal? (string-trim title) ""))
                                               (not (string? (buffer-local-value 'chat-title target)))
                                               (chat-title--short
                                                 (chat-summary--clip
                                                   (chat-summary--flatten title)
                                                   chat-title-max-bytes))))
                                    (b (if (and name (chat-title target name)) name target)))
                               (chat-summary-land! b
                                 (chat-summary--one-line text chat-summary-turn-max-bytes)
                                 (and status (car status)) (and status (cadr status)))))
                            (status
                             (buffer-set-local! target 'chat-goal-status (car status))
                             (buffer-set-local! target 'chat-goal-why (or (cadr status) ""))
                             (unless (buffer-local-value 'chat-turn-active target)
                               (chat-log-save! target))
                             (chat-status-hook-run! target (car status) (or (cadr status) ""))))))))
                  (lambda (err)
                    (let ((target (resolve)))
                      (when target (chat-summary--failed! target err)))))
                #t)))))

;; A summary that cannot be written says so, once per distinct error, at
;; the error level: a silent failure left chats with a title and no
;; summary, and nothing in the editor said why.
(define *chat-summary-last-error* #f)

(define (chat-summary--failed! buf err)
  (let ((text (if (string? err) err (format "~a" err))))
    (when (buffer-known? buf)
      (buffer-set-local! buf 'chat-summary-error text))
    (unless (equal? text *chat-summary-last-error*)
      (set! *chat-summary-last-error* text)
      (message (string-append "chat summary failed: " text) 'error))))

(define (chat-summary-refresh! buf &optional force?)
  (when (buffer-known? buf)
    (let* (;; the name is a label: one clipped line, and only for a chat
           ;; that has none -- unless the user asked for a fresh one;
           ;; re-check chat-title when the async call lands so a late
           ;; reply cannot overwrite a title that arrived first
           (retitle
             (lambda (b t)
               (let ((name (and (string? t)
                                (not (equal? (string-trim t) ""))
                                (or force? (not (string? (buffer-local-value 'chat-title b))))
                                (chat-title--short
                                  (chat-summary--clip
                                    (chat-summary--flatten t)
                                    chat-title-max-bytes)))))
                 (if (and name (chat-title b name)) name b))))
           (land
             (lambda (b text)
               (when (and (string? text) (not (equal? text "")) (buffer-known? b))
                 (let ((flat (chat-summary--flatten
                               (chat-summary--first-sentence text))))
                   (set! *chat-summary-last-error* #f)
                   (unless (equal? flat (buffer-local-value 'chat-summary b))
                     (chat-summary-land! b flat))))))
           ;; The on-device card writer can be missing, still loading, or
           ;; answer nothing for a passage it could not parse. Every one of
           ;; those is the same case to a chat: fall back to the cheap
           ;; hosted model rather than leave the summary stale.
           (fallback!
             (lambda ()
               (llm-with-model
                 (string-append
                   "You maintain a one-sentence label for a work chat between a person"
                   " and a coding agent. The label names the task the chat is on, the"
                   " way a title does: what kind of work, on what. Do not report steps"
                   " taken, findings, or status. Rewrite the label only when the task"
                   " changed. One sentence, plain text, no markdown, five or six words."
                   " Answer with the sentence only.\n\nCurrent label:\n"
                   (or (buffer-local-value 'chat-summary buf) "(none yet)")
                   "\n\nWhat the person has asked for, oldest first:\n"
                   (chat-summary--brief buf))
                 chat-summary-model
                 (lambda (text)
                   (let ((b (if force? (retitle buf text) buf)))
                     (land b text)))
                 (lambda (err) (chat-summary--failed! buf err))))))
      ;; The on-device card writer returns TITLE and DESCRIPTION. TITLE
      ;; names the chat, once. DESCRIPTION is the running summary, and it
      ;; does move. The rename comes first, so the summary lands in the
      ;; buffer that now wears the name.
      (if (and (boundp 'title-card) (title-ready?))
          (title-card (chat-summary--brief buf)
            (lambda (card)
              (cond ((not (buffer-known? buf)) #f)
                    ((pair? card)
                     (let* ((title (car card))
                            (desc (and (pair? (cdr card)) (cadr card)))
                            (b (retitle buf title)))
                       (land b (if (and (string? desc)
                                        (not (equal? (string-trim desc) "")))
                                   desc
                                   title))))
                    (else (fallback!)))))
          (fallback!)))))

(define *chat-summary-log-max* 200)

;; One hook for both facts a chat learns about itself. It runs as (BUF KIND
;; TEXT), KIND being 'title or 'summary: the title fires once, when the chat
;; takes the first label it will keep, and the summary fires on every fresh
;; paragraph. A list, a bar, or an index that wants to follow what a chat is
;; doing adds itself here instead of polling the buffer-local.
(public! 'chat-summary-hook
  "chat-summary-hook — runs (BUF KIND TEXT) when a chat's title or running summary lands; KIND is 'title or 'summary")
(public! 'chat-status-hook
  "chat-status-hook — runs (BUF STATUS WHY) when a turn's summary judges the chat's goal; STATUS is working, done (the latest request), success (the original goal), blocked, needs-you or idle")

(effects! '(read))
(public! 'chat-goal-status
  "(chat-goal-status BUF) — the newest turn's judgement of BUF's goal: (STATUS WHY), or #f before the first")
(define (chat-goal-status buf)
  (let ((s (buffer-local-value 'chat-goal-status buf)))
    (and (symbol? s) (list s (or (buffer-local-value 'chat-goal-why buf) "")))))
(effects! '(write external spend))

;; a fresh paragraph: the bar shows it, the log keeps it, the archive
;; takes it
(define (chat-summary-land! buf text &optional status why)
  (buffer-set-local! buf 'chat-summary text)
  ;; the goal status is the newest turn's judgement: the list shows it,
  ;; the header keeps it, auto-close acts on it
  (when status
    (buffer-set-local! buf 'chat-goal-status status)
    (buffer-set-local! buf 'chat-goal-why (or why "")))
  ;; the first label a chat writes is its title, and it is fixed from
  ;; here on. A chat whose log predates the title takes the oldest entry
  ;; the log holds, so the title is still the label it wore first.
  (let ((titled (string? (buffer-local-value 'chat-title buf))))
    (unless titled
      (buffer-set-local! buf 'chat-title
        (chat-title--short (or (chat-title--first-summary buf) text)))
      (run-hook-with-args 'chat-summary-hook buf 'title (buffer-local-value 'chat-title buf))))
  (run-hook-with-args 'chat-summary-hook buf 'summary text)
  (let ((log (or (buffer-local-value 'chat-summary-log buf) '())))
    (buffer-set-local! buf 'chat-summary-log
      (take (cons (append (list (current-time) text)
                          (if status (list status (or why "")) '()))
                  log)
            *chat-summary-log-max*)))
  ;; A summary is transcript status: ordered where it lands, durable in the
  ;; record, but filtered from every model-facing conversation path. The
  ;; turn's goal status rides on it, so the .chat file keeps one per turn.
  (chat-record-push! buf "status" (list (list "text" text)) #f)
  (when status
    (let ((r (chat-record buf)))
      (buffer-set-local! buf 'chat-wire-turns
        (cons (append (car r) (list 'goal (symbol->string status) 'goal-why (or why "")))
              (cdr r)))))
  (when (buffer-local-value 'agent-saved-mark buf)
    (when (boundp 'agent-adopt-prose-tail!) (agent-adopt-prose-tail! buf))
    ;; the line wears its kind, as an ask wears >>> you:, so the chat's
    ;; outline names every summary; the block starts after the word
    (let* ((rendered (string-append "\n" chat-summary-prefix text "\n\n"))
           (start (chat-render! buf rendered))
           (end (+ start (string-byte-length rendered))))
      (agent-block-push! buf (+ start 1 (string-byte-length chat-summary-prefix)) end "status" '())
      (when (boundp 'agent-add-overlay!)
        (agent-add-overlay! buf start end "agent-meta"))))
  ;; the bar shows the paragraph now, not after the next command
  (dashboard--sync! buf)
  ;; between turns no save is coming -- the archive takes the fresh
  ;; paragraph now; mid-turn the turn-end save carries it
  (unless (buffer-local-value 'chat-turn-active buf)
    (chat-log-save! buf))
  (when status
    (chat-status-hook-run! buf status (or why ""))))

(define (chat-status-hook-run! buf status why)
  "(chat-status-hook-run! BUF STATUS WHY) -- run chat-status-hook for BUF on its own lane, never the UI's"
  ;; the handlers (goal notify, todo log, questions, packages) took ~1.2 s a
  ;; turn on the UI lane on vidura, and keys waited behind every turn end;
  ;; one serial lane keeps their order
  (run-on-lane! 'chat-status
    (lambda ()
      (when (buffer-known? buf)
        (run-hook-with-args 'chat-status-hook buf status why)))))

;; The bar shows the latest line. The log shows every line, the chat's
;; summaries and the repo's open changes in one order of time.
(public! 'buffer-summary-log-entries
  "(buffer-summary-log-entries BUF) -- ((SECS KIND TEXT) ...) oldest first; KIND is summary or jj")
(define (buffer-summary-log-entries buf)
  (let ((summaries (map (lambda (e) (list (car e) 'summary (cadr e)))
                        (let ((log (buffer-local-value 'chat-summary-log buf))
                              (now (buffer-local-value 'chat-summary buf)))
                          ;; a chat from before the log has one undated
                          ;; paragraph: the one the bar shows
                          (cond ((pair? log) log)
                                ((and (string? now) (not (equal? now ""))) (list (list 0 now)))
                                (else '())))))
        (changes (map (lambda (e) (list (car e) 'jj (cadr e)))
                          (jj-line-history buf))))
    (sort (append summaries changes))))

(define (buffer-summary-log--markdown buf)
  (string-append
    "# Summary log: " buf "\n\n"
    (let ((entries (buffer-summary-log-entries buf)))
      (if (null? entries)
          "_No summary and no jj change yet._\n"
          (string-join
            (map (lambda (e)
                   (let ((kind (cadr e)))
                     (string-append
                       "**" (if (> (car e) 0) (format-time (car e) "%H:%M") "--:--") "**"
                       (if (equal? kind 'summary)
                           ""
                           (string-append " " (symbol->string kind)))
                       "  \n" (caddr e) "\n")))
                 entries)
            "\n")))))

(define (buffer-summary-log! buf)
  (help-doc! (string-append "Summary log: " buf) (buffer-summary-log--markdown buf)))

(define-command "buffer-summary-log"
  "Show this buffer's summaries and jj changes, interleaved by time"
  (lambda () (buffer-summary-log! (current-buffer))))

;; The chat as an agent reads it cheaply: the title, then each ask and
;; the summaries of the work it started, oldest first. It reads the
;; chat's outline: an ask is a >>> you: line, a summary a summary: line,
;; so (code-outline CHAT) gives the same story to any reader.
(define chat-read-summary-ask-bytes 300)

(effects! '(read))
(public! 'chat-read-summary
  "(chat-read-summary BUF [N]) -- the chat's title, asks and turn summaries as text, oldest first; N keeps the newest N entries")
(define (chat-read-summary buf &optional n)
  (let* ((lines (filter (lambda (s) s) (map
                  (lambda (row)
                    (let ((text (nth 3 row)))
                      (cond ((string-prefix? ">>> you: " text)
                             (string-append "> " (chat-summary--one-line (substring-bytes text 9 (string-byte-length text))
                                                                     chat-read-summary-ask-bytes)))
                            ((string-prefix? chat-summary-prefix text)
                             (string-append "- " (substring-bytes text (string-byte-length chat-summary-prefix)
                                                                (string-byte-length text))))
                            (else #f))))
                  (code-outline buf))))
         (kept (if (and n (> (length lines) n)) (list-tail lines (- (length lines) n)) lines)))
    (string-join (cons (string-append "# " (or (chat-title-of buf) buf)) kept) "\n")))
(effects! '(write external spend))

;; the wide segment of the bar opens the log for the window's buffer
(add-hook! (list 'block-click 'summary-log)
  (lambda (buf id)
    (and (equal? id "summary-log")
         (begin (buffer-summary-log! buf) #t))))

(public! 'chat-summary-note-tool!
  "(chat-summary-note-tool! BUF) -- refresh the chat's running summary once the tool-call burst settles")
(define (chat-summary-note-tool! buf)
  (debounce! (string-append "chat-summary:" buf) *chat-summary-debounce-ms*
             chat-summary-refresh! buf))

;; Title a chat again. The reader types the title, or leaves the answer
;; blank to ask the model. The model path names the chat from its first
;; prompt again and lands a fresh running summary. Every other path titles
;; a chat once; this is the one that overrules a title already there.
;; AFTER runs when the answer is in.
(define (chat-retitle! buf &optional after)
  (minibuffer-read
    (string-append "Title for " buf " (blank asks the model): ")
    '()
    (lambda (name)
      (if (equal? (string-trim name) "")
          (begin
            (message "chat-retitle: asking the model")
            ;; forced, with no conditions: the card writer names the chat
            ;; from every ask it has made, and when it is away or answers
            ;; nothing the hosted model does. Either way the buffer is
            ;; renamed, whatever title it had.
            (chat-summary-refresh! buf #t))
          (chat-title buf name))
      (when after (after)))))

(define-command "chat-retitle" "Title this chat again; a blank title asks the model"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (not (or (chat-buffer? buf) (buffer-local-value 'agent-saved-mark buf)))
          (message "not a chat buffer")
          (chat-retitle! buf)))))

(domain! 'chat)
(effects! '(write external execute))

;;; --- where a chat works -------------------------------------------------------
;;; root of the buffer the chat was started from), buffer-directory answers from
;;; it, and the modeline's context slot, relative paths and the project root all
;;; move with it. The agent process is the other half: an ACP session is told its
;;; cwd once, at session/new (agent-config-buffer-cwd, agent-connectors.scm), so
;;; a live thread only moves by reconnecting. An idle thread reconnects at once;
;;; a turn in flight is left alone and the move happens at its end, because
;;; killing a running session to change a directory throws the reply away.

(define (chat-cwd-of buf) (buffer-local-value 'chat-directory buf))

(define (chat-cwd-set! buf dir)
  (let ((slash (if (string-suffix? dir "/") dir (string-append dir "/"))))
    ;; both locals: 'chat-directory is the chat's identity, 'default-directory is
    ;; what a re-stamp would read if this buffer is ever set up again
    (buffer-set-local! buf 'default-directory slash)
    (buffer-set-local! buf 'chat-directory slash)
    ;; the modeline shows this directory: redraw it now, not at the next sync
    (when (boundp 'dashboard--sync!) (dashboard--sync! buf))
    slash))

(define (chat-cwd-move-runtime! buf)
  (let ((slug (buffer-local-value 'agent-slug buf)))
    (cond
      ;; an isolated thread's cwd is its worktree and wins over the chat's
      ;; directory — say so rather than pretend the agent moved
      ((buffer-local-value 'workspace-root buf) 'workspace)
      ((not (and slug (member slug (agent-list)))) 'none)
      ((member (agent-status slug) '(running starting needs_attention))
       (buffer-set-local! buf 'chat-cwd-pending #t)
       'deferred)
      (else
        (buffer-set-local! buf 'chat-cwd-pending #f)
        ;; a fresh session in the new directory; chat-attach! replays the
        ;; transcript, so the conversation continues
        (agent-reconnect! slug
          (or (buffer-local-value 'agent-connector buf) *default-connector*)
          (or (buffer-local-value 'agent-model buf) ""))
        'moved))))

(define (chat-cwd-note what dir)
  (cond ((equal? what 'not-a-chat) "not a chat buffer")
        ((equal? what 'no-such-directory)
         (string-append "no such directory: " dir))
        (else
         (string-append "chat directory: " (abbreviate-file-name dir)
           (cond ((equal? what 'moved) " — agent restarted there")
                 ((equal? what 'deferred) " — agent moves when this turn ends")
                 ((equal? what 'workspace) " — agent keeps its own workspace")
                 (else " — no agent attached"))))))

(define (chat-cwd-target? buf)
  (or (chat-buffer? buf) (buffer-local-value 'agent-saved-mark buf)))

(define (chat-cwd-move! buf dir)
  (if (not (chat-cwd-target? buf))
      (list 'not-a-chat "")
      (let ((dir (expand-path (normalize-file-input (string-trim dir)))))
        (if (not (file-directory? dir))
            (list 'no-such-directory dir)
            (list (begin (chat-cwd-set! buf dir)
                         (chat-cwd-move-runtime! buf))
                  dir)))))

;; one listener, registered by name, so a reload replaces it instead of
;; stacking a second one
(add-hook! (list 'agent-turn-end "chat-cwd")
  (lambda (slug stop-reason ok?)
    (let ((buf (agent-buf slug)))
      (when (and (string? buf) (buffer-exists? buf)
                 (buffer-local-value 'chat-cwd-pending buf))
        (message (chat-cwd-note (chat-cwd-move-runtime! buf)
                                (or (chat-cwd-of buf) (buffer-directory buf))))))))

(define-command "chat-cwd" "Set this chat's working directory, and move its agent there"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (not (chat-cwd-target? buf))
          (message (chat-cwd-note 'not-a-chat ""))
          (read-file-name-initial "Chat working directory: " (buffer-directory buf)
            (lambda (input)
              (let ((r (chat-cwd-move! buf input)))
                (message (chat-cwd-note (car r) (cadr r))))))))))

(public! 'chat-cwd-of "(chat-cwd-of BUF) -> the directory this chat works in")
(public! 'chat-cwd-set!
  "(chat-cwd-set! BUF DIR) -> move it; the agent takes it at its next attach")
(public! 'chat-cwd-move-runtime!
  "(chat-cwd-move-runtime! BUF) -> reconnect the thread in the chat's directory: 'moved, 'deferred, 'workspace or 'none")
(public! 'chat-cwd-target?
  "(chat-cwd-target? BUF) -> #t when BUF is a chat the cwd can be moved for")
(public! 'chat-cwd-move!
  "(chat-cwd-move! BUF DIR) -> validate, set and move in one call: (STATUS DIR), STATUS 'not-a-chat, 'no-such-directory, 'moved, 'deferred, 'workspace or 'none")
(public! 'chat-cwd-note
  "(chat-cwd-note STATUS DIR) -> the one-line report for a chat-cwd-move! result")

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'chat)
(effects! '(read))
(public! 'chat-thread-context "(chat-thread-context SLUG DISPLAY) — the context block of a thread")
