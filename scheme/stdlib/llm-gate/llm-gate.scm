;;; llm-gate.scm --- what the direct model lane may do, and when it tries again.
;;;
;;; The tool loop in llm.ex runs the rounds, the HTTP call and the waits.
;;; Every decision it makes on the way is here:
;;;
;;;   llm-tool-gate        may this tool call run? It is the permission
;;;                        chokepoint of the direct lane, and it answers the
;;;                        intrinsic ask tool.
;;;   llm-read-only-tools  which tools of a turn may run side by side.
;;;   llm-loop-plan        the rules of one turn's tool loop: those tools, how
;;;                        many run at once and for how long, the round cap.
;;;   llm-retry-delay      whether a failed model call tries again, and when.
;;;   llm-request-plan     what one model call sends, and to whom: the
;;;                        provider, the key, the address, the prompt cache.
;;;
;;; The gate fails closed. Elixir denies the call when this file gives no
;;; verdict: a policy that raises, a gate that raises, an answer it does not
;;; know. So a bug here stops tools; it never lets one through.

(domain! 'permissions)
(category! 'chat)

;; --- the gate --------------------------------------------------------------

;; the policy is the user's own function, so the gate can do what it does
(effects! '(unknown))

;; ask is the tool the model uses to ask the user a question. It is not
;; gated: the answer comes from the user, which is the gate. A bad call gets
;; an error result, and the model can try again.
(define (llm-gate--answers v)
  (if (list? v)
      (map (lambda (a)
             (cond ((string? a) a)
                   ((number? a) (number->string a))
                   ((eq? a #t) "true")
                   ((not a) "")
                   (else (value->string a))))
           v)
      '()))

(define (llm-gate--ask-user input)
  (let ((q (and (list? input) (plist-get input 'question))))
    (if (string? q)
        (list 'ask-user q (llm-gate--answers (plist-get input 'answers)))
        (list 'error "ask requires a question and an answers array"))))

;; POLICY is the chat's permission function (slug name kind raw), or #f for
;; a loop that has none. The stock policy answers the whole result of
;; permission-check, so the gate has its reason; a policy of the user's own
;; may answer a bare symbol. Only ask and reject stop a call: any other
;; answer allows it, as it always has. RAW is the text the policy matches
;; its patterns against; Elixir writes it, so it stays the text the ACP
;; lane and the always-rules have always seen.
(define (llm-tool-gate policy slug name raw input)
  (cond ((equal? name "ask") (llm-gate--ask-user input))
        ((not policy) 'allow)
        (else
         (let* ((r (policy slug name "tool" raw))
                (check (and (pair? r) r))
                (v (if check (plist-get check 'verdict) r)))
           (cond ((eq? v 'reject) (list 'deny (llm-gate--refused slug name raw check)))
                 ((eq? v 'ask)
                  (llm-gate--warn slug name raw check)
                  (llm-gate--note-shell-ask! slug name input)
                  (list 'ask-permission))
                 (else (llm-gate--allowed slug)
                       ;; a call the person allowed by name runs through the
                       ;; shell gate's ask, as an allowed card does
                       (when (and check (boundp 'permission-final?) (permission-final? check))
                         (llm-gate--note-shell-ask! slug name input))
                       'allow))))))

(define (llm-gate--code name input)
  (and (equal? name "eval-scheme") (list? input)
       (let ((code (plist-get input 'code))) (and (string? code) code))))

;; One card covers the whole call. The person's allow, on a card or by a
;; word that names the call, reaches the tool dispatch of this chat, which
;; runs the payload through the shell gate's ask (decide-shell-take-asked!),
;; so the shell gate does not ask again.
(define (llm-gate--note-shell-ask! slug name input)
  (let ((code (llm-gate--code name input)))
    (when (and code (boundp 'decide-shell-asked!))
      (decide-shell-asked! slug code))))

;; A refusal writes its row in the chat, and the model reads the same
;; reason, or the step's own words (the shell policy says what to use
;; instead). Refusals that repeat stop the turn (permission-refused!).
(define (llm-gate--refused slug name raw check)
  (let* ((buf (and (boundp 'agent-buf) (agent-buf slug)))
         (why (or (and check (plist-get check 'reason))
                  (and buf (boundp 'permission-refusal-why)
                       (report-errors "permission-refusal-why"
                         (lambda () (permission-refusal-why buf name "tool" raw))))
                  "the permission policy"))
         (reply (and check (plist-get check 'reply))))
    (when (and buf (boundp 'permission-refused!))
      (permission-refused! buf name why))
    (if (string? reply)
        reply
        (string-append "denied by policy: " why
                       ". Do not try another way to do the same act. Ask the user what to do instead."))))

(define (llm-gate--allowed slug)
  (when (boundp 'permission-allowed!)
    (let ((buf (and (boundp 'agent-buf) (agent-buf slug))))
      (when buf (permission-allowed! buf)))))

;; The card of this lane is the editor's own, so the lane writes the reason
;; above it: a secret in the call is the reason the policy asks.
(define (llm-gate--warn slug name raw check)
  (let* ((buf (and (boundp 'agent-buf) (agent-buf slug)))
         (why (if check
                  (and (equal? (plist-get check 'step) 'secret) (plist-get check 'reason))
                  (and buf (boundp 'security-gate-secret-hit) (security-gate-secret-hit name "tool" raw buf)))))
    (when (and buf why (boundp 'permission-warn!))
      (permission-warn! buf (string-append "security gate: " why)))))

;; --- concurrency -------------------------------------------------------------

(effects! '(pure))

;; SPECS are the turn's tool specs: (name description params [effects]).
;; A tool whose first declared effect is pure or read may run beside other
;; reads; one without a declaration never does.
(define (llm-gate--name x) (if (symbol? x) (symbol->string x) x))

(define (llm-read-only-tools specs)
  (let loop ((ss specs) (acc '()))
    (if (null? ss)
        (reverse acc)
        (let* ((s (car ss))
               (effects (and (pair? s) (= (length s) 4) (list-ref s 3)))
               (effects (if (list? effects) effects (if effects (list effects) '())))
               (level (and (pair? effects) (llm-gate--name (car effects)))))
          (loop (cdr ss)
                (if (member level '("pure" "read"))
                    (cons (llm-gate--name (car s)) acc)
                    acc))))))

;; How many rounds one turn may run. A coding turn reads, edits and checks
;; its work, and each step is a round: 25 stopped real work in the middle
;; of a task.
(define llm-loop-max-rounds 200)

;; How many read-only tools of one round run at once, and how long each may
;; take before its result is an error.
(define llm-loop-read-concurrency 4)
(define llm-loop-tool-timeout-ms 35000)

;; The rules llm.ex runs one turn's tool loop by, asked once per turn.
(define (llm-loop-plan specs)
  (list 'read-only (llm-read-only-tools specs)
        'max-rounds llm-loop-max-rounds
        'concurrency llm-loop-read-concurrency
        'tool-timeout-ms llm-loop-tool-timeout-ms))

;; --- retry -------------------------------------------------------------------

;; 500 and 529 are the provider saying "not now". req_llm retries transport
;; errors and 429; it does not retry these, so the user did, by resending a
;; whole uncached transcript. Three tries, jittered, then the error stands.
(define llm-retry-max 3)
(define llm-retry-statuses '(500 502 503 529))

;; A Finch HTTP/2 pool takes requests only while its one connection is up.
;; After a start or a close it waits 500 ms or more before it connects
;; again, and every request in that gap fails at once: pool_not_available
;; while the pool is out of the registry, disconnected or read_only when the
;; request reaches it. deadline is our own: the pool that never answered.
(define llm-retry-transport
  '("pool_not_available" "disconnected" "read_only" "connection_closed" "closed" "deadline"))

(define (llm-gate--status-number s)
  (let ((m (re-match "^[+-]?[0-9]+" s)))
    (and m (string->number (car m)))))

;; E is a failed call as Elixir saw it: (STATUS REASON). STATUS is a
;; number, text, or #f. REASON is a symbol (an atom), text, a nested
;; (STATUS REASON), or #f. req_llm wraps a provider error inside a request
;; error and reports a status as a number on one and as text on the other,
;; so the whole chain is read. A status that is text decides alone; a
;; number not in the list leaves the reason to decide.
(define (llm-retryable? e)
  (and (pair? e)
       (let ((s (car e)) (r (cadr e)))
         (cond ((and (integer? s) (memv s llm-retry-statuses)) #t)
               ((string? s)
                (let ((n (llm-gate--status-number s)))
                  (and n (memv n llm-retry-statuses) #t)))
               ((symbol? r) (and (member (symbol->string r) llm-retry-transport) #t))
               ;; a request error carries the transport failure as text,
               ;; "http2 error: :connection_closed", not as the atom
               ((string? r)
                (let loop ((ts llm-retry-transport))
                  (cond ((null? ts) #f)
                        ((string-contains? r (string-append ":" (car ts))) #t)
                        (else (loop (cdr ts))))))
               ((pair? r) (llm-retryable? r))
               (else #f)))))

;; Milliseconds to wait before try ATTEMPT + 1, or #f to give up. BASE,
;; then twice BASE, each plus up to half its own width: two clients hitting
;; the same overloaded provider must not march in step.
(define (llm-retry-delay attempt e base)
  (and (< attempt llm-retry-max)
       (llm-retryable? e)
       (let ((b (* base (expt 2 (- attempt 1)))))
         (+ b 1 (random (max (quotient b 2) 1))))))

;; --- the request plan ------------------------------------------------------

;; the key may come from the secret store
(effects! '(read external))

;; Anthropic caches a prompt prefix. Its own API takes request options for
;; it. req_llm's OpenRouter provider refuses those options, so an Anthropic
;; model through OpenRouter is cached by cache_control marks on the content.
;; Every other provider gets neither.
(define (llm-gate--cache provider id)
  (cond ((equal? provider "anthropic") 'options)
        ((and (equal? provider "openrouter") (string-prefix? "anthropic/" id)) 'marks)
        (else #f)))

(define (llm-gate--text v) (and (string? v) (not (equal? v "")) v))

;; MODEL is "provider:id", or a bare id, which is Anthropic's. The plan is
;; what llm.ex sends for one call, as a plist:
;;   spec      provider:id, the name the catalog and the ledger read
;;   wire      the name req_llm speaks. An endpoint registered with a shape
;;             (register-llm-endpoint!) goes as that shape: "local:qwen" as
;;             "openai:qwen". Its key and address stay its own.
;;   key       the key value, by provider (llm-key). No key is an error,
;;             not a fallback to the environment.
;;   base-url  the address (llm-base-url), or #f for the provider's own cloud
;;   cache     options, marks or #f (llm-gate--cache)
;;   ttl       how long the provider holds the cached prefix (llm-cache-ttl)
;;   cached-inside-input  #t when the provider counts cached tokens inside
;;             its input count, as OpenAI and every provider of its shape do,
;;             OpenRouter included. Anthropic counts them beside it.
;;   error     the text the call fails with, before it sends anything
(define (llm-request-plan model)
  (let* ((spec (if (string-contains? model ":") model (string-append "anthropic:" model)))
         (provider (car (string-split spec ":")))
         (id (substring spec (+ (string-length provider) 1) (string-length spec)))
         (shape (llm-gate--text (llm-provider-shape provider)))
         (key (llm-gate--text (llm-key provider)))
         (ttl (if (boundp 'llm-cache-ttl) llm-cache-ttl "1h")))
    (if key
        (list 'spec spec
              'wire (if (and shape (not (equal? shape provider))) (string-append shape ":" id) spec)
              'key key
              'base-url (llm-gate--text (llm-base-url provider))
              'cache (llm-gate--cache provider id)
              'ttl (if (string? ttl) ttl (value->string ttl))
              'cached-inside-input (not (equal? provider "anthropic")))
        (list 'spec spec 'error (string-append "no api key provided for " provider)))))

(public! 'llm-tool-gate
  "(llm-tool-gate POLICY SLUG NAME RAW INPUT) — the direct lane's verdict on one tool call: allow, (deny REASON), (ask-permission), (ask-user QUESTION ANSWERS) or (error TEXT)")
(public! 'llm-read-only-tools
  "(llm-read-only-tools SPECS) — the names of the tools in SPECS that may run side by side")
(public! 'llm-retryable?
  "(llm-retryable? E) — #t when the failed model call E, as (STATUS REASON), is worth another try")
(public! 'llm-retry-delay
  "(llm-retry-delay ATTEMPT E BASE) — milliseconds before the next try of a failed model call, or #f")
(public! 'llm-loop-plan
  "(llm-loop-plan SPECS) — the rules of one turn's tool loop: (read-only NAMES max-rounds N concurrency N tool-timeout-ms MS)")
(public! 'llm-request-plan
  "(llm-request-plan MODEL) — what one model call sends: (spec S wire W key K base-url U cache C ttl T cached-inside-input B), or (spec S error TEXT)")
