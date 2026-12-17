;;; decide.scm --- unified typed-decision API over JEV, Laya, and LLM backends
;;;
;;; User config sets the chain and the purpose-to-model map:
;;;   (setq! decide-backends '(jev laya haiku))
;;;   (setq! decide-default '((default . haiku) (fast . jev)))
;;;
;;; Then just (decide STATE QUESTIONS).

(domain! 'decide)
(effects! '(read external execute spend))

;; ── Variables ──────────────────────────────────────────────

(defcustom 'decide-backends
  '(jev laya haiku)
  "Backends 'decide' tries in priority order. Set in ai-config.scm."
  'group 'decide)

(defcustom 'typesafe-api-key #f
  "TypeSafe: the key JEV classifies with."
  'type 'secret 'group 'decide 'env "TYPESAFE_API_KEY")

(defcustom 'decide-default
  '((fast   . jev)
    (coding . "claude-sonnet-4-20250514"))
  "((purpose . backend-or-model-id) ...). No 'default' row: a purpose that names no model leaves the choice to the backend, and the LLM backend takes the session's fast preset from llm-models!. Pinning an id here made every unnamed call pay for a model nobody had chosen."
  'group 'decide)

;; ── Declaration ───────────────────────────────────────────
;; ai-config.scm declares the setup once, the way it registers an MCP
;; server: one form, and no variable is set by hand.
;;
;; Which model a job uses is not decide's business - that is the
;; llm-model-presets table.
;;
;;   (decide-config! '(jev laya))

(define (decide-config! backends)
  (customize-set! 'decide-backends backends)
  (list 'backends decide-backends))

;; Laya runs as a daemon now, and laya.scm owns it: the python, the
;; checkpoints, and the pipe that holds the weights between questions.
;; Nothing about it is configured twice.

;; ── Entry point ───────────────────────────────────────────

;; &rest is this interpreter's spelling of a rest parameter: a dotted
;; (state questions . opts) reads the dot and the name as two more fixed
;; parameters, so every option a caller passed went nowhere.
(define (decide state questions &rest opts)
  (let* ((backend (or (plist-get opts 'backend) 'auto))
         (purpose (plist-get opts 'purpose))
         (purpose-row (and purpose (assq purpose decide-default)))
         (purpose-val (and purpose-row (cdr purpose-row)))
         (model (or (plist-get opts 'model)
                    (and (string? purpose-val) purpose-val)
                    (let ((d (assq 'default decide-default)))
                      (and d (cdr d)))))
         (timeout (or (plist-get opts 'timeout) 30))
         (effective-backend
          (cond ((equal? backend 'auto)
                 (or (and (symbol? purpose-val) purpose-val)
                     (decide--first-live)))
                (else backend)))
         (fn (assq effective-backend
                    (list (list 'jev decide--call-jev)
                          (list 'laya decide--call-laya)
                          (list 'haiku decide--call-haiku)))))
    (unless fn
      (error (string-append "decide: unknown backend " (symbol->string effective-backend))))
    ;; assq answers (BACKEND FN), so the function is the second element:
    ;; cdr here is a list holding it, and calling that is calling a list
    ((cadr fn) state questions model timeout)))

;; decide, answering K instead of returning. The blocking form waits on its
;; backend through app-await, which looks every 50ms: a laya answer that
;; took 15ms arrived at 51. Here the backend's own continuation is K's, so
;; the answer lands the moment it is ready, and nothing waits on the lane.
;; A backend with no callback of its own runs the blocking form in a task.
(define (decide-async state questions k &rest opts)
  (let* ((backend (or (plist-get opts 'backend) 'auto))
         (timeout (or (plist-get opts 'timeout) 30))
         (effective (if (equal? backend 'auto) (decide--first-live) backend))
         (t0 (monotonic-ms)))
    (cond
      ((and (equal? effective 'laya) (featurep 'laya))
       (laya-predict state questions #f
         (lambda (reply)
           (k (if (and reply (plist-get reply 'ok))
                  (decide--laya->standard (plist-get (plist-get reply 'json) 'result)
                                          (- (monotonic-ms) t0))
                  (list 'answers '() 'usage (list 0 0 'laya (- (monotonic-ms) t0))))))))
      (else
        (task-run! (lambda () (apply decide (append (list state questions) opts)))
          (lambda (ok? v) (k (if ok? v (list 'answers '() 'usage (list 0 0 effective 0))))))))))

(define (decide-jev-ready?)
  "#t when the JEV package is loaded and a real key answers."
  ;; doppler answers a miss as the text "no such secret: NAME", which is
  ;; not a key
  (and (boundp 'jev-systemone) (boundp 'jev-api-key)
       (let ((key (jev-api-key)))
         (and (string? key) (not (equal? key ""))
              (not (string-prefix? "no such secret" key))))))

(define (decide--first-live)
  (let loop ((bs decide-backends))
    (cond ((null? bs) 'jev)
          ;; jev lives in a user package, and needs its key; without
          ;; either, the next backend (laya) decides
          ((equal? (car bs) 'jev)
           (if (decide-jev-ready?) 'jev (loop (cdr bs))))
          ((equal? (car bs) 'laya)
           (if (and (featurep 'laya) (laya-available?)) 'laya (loop (cdr bs))))
          ((equal? (car bs) 'haiku)
           (if (llm-key "anthropic") 'haiku (loop (cdr bs))))
          (else (loop (cdr bs))))))

;; ── JEV backend ───────────────────────────────────────────

(define (decide--call-jev state questions model timeout)
  (let* ((t0 (monotonic-ms))
         (reply (jev-systemone state questions))
         (ms (- (monotonic-ms) t0)))
    (if reply
        (let ((usage (or (plist-get reply 'usage) '(0 0))))
          (list 'answers (decide--answers-from-jev reply)
                'usage (list (or (plist-get usage 'input_tokens) 0)
                             (or (plist-get usage 'output_tokens) 0)
                             'jev ms)))
        (list 'answers '() 'usage (list 0 0 'jev ms)))))

;; JEV answers a plist too - (urgent (noul 0.92 ...) other (...)) - so the
;; same pairing the daemon's reply needs applies here. Reading it as an
;; alist called car on the key symbol and raised out of the backend.
(define (decide--answers-from-jev reply)
  (let ((raw (plist-get reply 'answers)))
    (if (pair? raw) (decide--rows raw) '())))

;; ── Laya backend ──────────────────────────────────────────
;; One question over the daemon laya.scm keeps open. The first question
;; of a cold daemon waits for the weights; the rest pay nothing.

(define (decide--call-laya state questions model timeout)
  ;; The model decide carries is a chat model id, because that is what
  ;; decide-default holds. Laya answers from a checkpoint, which is
  ;; laya-model's business, so nothing about a chat model reaches it.
  ;; app-await answers the moment the daemon's continuation fires, so no
  ;; poll interval stands between the reply and the caller. It blocks, so
  ;; it runs inside a task and never on the editor lane.
  (let* ((t0 (monotonic-ms))
         (reply (task-await
                  (task-spawn
                    (lambda ()
                      (app-await (lambda (k) (laya-predict state questions #f k))
                                 timeout)))
                  (* timeout 1000)))
         (ms (- (monotonic-ms) t0)))
    (if (and reply (plist-get reply 'ok))
        (decide--laya->standard (plist-get (plist-get reply 'json) 'result) ms)
        (begin
          (when reply
            (message (string-append "decide: laya - "
                                    (or (plist-get reply 'error) "no answer"))))
          (list 'answers '() 'usage (list 0 0 'laya ms))))))

(define (decide--laya->standard result &optional ms)
  (let ((raw (if (pair? result) (plist-get result 'answers) '()))
        (usage (or (and (pair? result) (plist-get result 'usage)) '(0 0))))
    (list 'answers (decide--rows (if (pair? raw) raw '()))
          ;; the time rides along when the caller measured it
          'usage (append (list (or (plist-get usage 'input_tokens) 0)
                               (or (plist-get usage 'output_tokens) 0)
                               'laya)
                         (if ms (list ms) '())))))

;; The daemon answers JSON, so one question's answer is a plist pair and
;; not an alist cell: (KEY VALUE KEY VALUE ...) becomes ((KEY VALUE) ...).
(define (decide--rows plist)
  (if (or (null? plist) (null? (cdr plist)))
      '()
      (cons (list (car plist) (decide--normalize (cadr plist)))
            (decide--rows (cddr plist)))))

;; ── Haiku (LLM) backend ───────────────────────────────────

;; The completion arrives as a value, so no scratch buffer stands in for it
;; and no poll waits on a flag. The task carries the block off the lane.
;; The model fallback. It does not pin an id: llm-models! names one model
;; per job, so the fast preset moves every caller at once and no package
;; carries an id of its own. "claude-3-5-haiku-latest" was hard-coded here
;; and in decide-default, which is how a session configured for a different
;; fast model still paid for a model nobody had chosen.
(define (decide--fast-model)
  ;; ignore-errors: a session can have no fast model
  (or (ignore-errors (lambda () (llm-model-for 'fast)))
      "claude-3-5-haiku-latest"))

(define (decide--call-haiku state questions model timeout)
  (let* ((model-id (or model (decide--fast-model)))
         (prompt (decide--build-prompt state questions))
         (t0 (monotonic-ms))
         (text (task-await
                 (task-spawn
                   (lambda ()
                     (app-await (lambda (k) (llm-with-model prompt model-id k))
                                timeout)))
                 (* timeout 1000)))
         (ms (- (monotonic-ms) t0))
         (reply (if (string? text) (string-trim text) "")))
    (if (> (string-length reply) 0)
        (decide--parse-llm reply questions ms)
        (list 'answers '() 'usage (list 0 0 'haiku ms)))))

(define (decide--build-prompt state questions)
  (let ((qlines
         (string-join
          (map (lambda (pair)
                 (let ((k (car pair)) (spec (cdr pair)))
                   (format "- ~a: ~a (type: ~a, criteria: ~a)"
                           k
                           (or (plist-get spec 'instructions) "")
                           (or (plist-get spec 'type) "")
                           (or (plist-get spec 'criteria) "-"))))
               questions)
          "\n")))
    (string-append
     "Given this situation:\n\n"
     (if (string? state) state (json-encode state #t))
     "\n\nAnswer as a single JSON object with keys matching the questions.
For 'choice use the chosen string, for 'score use the number,
for 'noul use true or false.\n\nQuestions:\n" qlines "\n")))

(define (decide--parse-llm text questions ms)
  (let* ((start (string-index text "{"))
         (end (and start (string-rindex text "}")))
         (json-text (and start end (substring text start (+ end 1))))
         (parsed (and json-text (json-parse json-text))))
    (if (and parsed (pair? parsed))
        (list 'answers
              (map (lambda (pair)
                     (let* ((k (car pair))
                            (spec (cdr pair))
                            (sk (if (symbol? k) k (string->symbol k)))
                            (val (or (plist-get parsed sk)
                                     (plist-get parsed (string->symbol (string-downcase (symbol->string sk)))))))
                       (list k (decide--llm-val val spec))))
                   questions)
              'usage (list 0 0 'haiku ms))
        (list 'answers '() 'usage (list 0 0 'haiku ms)))))

(define (decide--llm-val val spec)
  ;; jev-noul and jev-choice write the type as a string ("noul"), so a
  ;; comparison against the symbol never matched and every LLM answer came
  ;; back #f at confidence 1.0 — a confident wrong answer, not an error.
  (let* ((raw (or (plist-get spec 'type) 'noul))
         (type (if (string? raw) (string->symbol raw) raw)))
    (list 'type raw
          'choice (and (equal? type 'choice) (if (string? val) val ""))
          'score (and (equal? type 'score) (if (number? val) val 0))
          'noul (and (member type '(noul noul?)) (if val 1.0 0.0))
          'confidence 1.0
          'action '(act_probability 1.0))))

;; ── Normalizer ────────────────────────────────────────────

(define (decide--normalize v)
  (if (pair? v)
      (let ((type (or (plist-get v 'type)
                      (and (plist-get v 'choice) 'choice)
                      (and (plist-get v 'score) 'score)
                      'noul)))
        (list 'type type
              'choice (plist-get v 'choice)
              'score (plist-get v 'score)
              'noul (plist-get v 'noul)
              'confidence (or (plist-get v 'confidence) 1.0)
              'action (or (plist-get v 'action) '(act_probability 1.0))))
      v))

;; ── Catalog ───────────────────────────────────────────────

;; ── Questions ─────────────────────────────────────────────────────
;; The three question shapes, owned here rather than by any one backend.
;; Packages used to build them with jev-choice and jev-noul, which binds
;; a caller to a user package that may not be loaded and routes past the
;; backend chain; these read the same and work on every backend.

(effects! '(pure))

(define (decide-noul instructions &optional criteria)
  (if criteria
      (list 'type "noul" 'instructions instructions 'criteria criteria)
      (list 'type "noul" 'instructions instructions)))

(define (decide-choice instructions criteria)
  (list 'type "choice" 'instructions instructions 'criteria criteria))

(define (decide-score instructions criteria)
  (list 'type "score" 'instructions instructions 'criteria criteria))

(effects! '(read external execute))

(category! 'decide)
(effects! '(pure))
(public! 'decide-noul "(decide-noul INSTRUCTIONS [CRITERIA]) — a yes/no question")
(public! 'decide-choice "(decide-choice INSTRUCTIONS CRITERIA) — a pick-one question; criteria is a plist of option -> description")
(public! 'decide-score "(decide-score INSTRUCTIONS CRITERIA) — a rated question; criteria is a list of level descriptions")
(effects! '(read external execute))

(public! 'decide
  "(decide STATE QUESTIONS [OPTS ...]) — typed decisions over JEV, Laya, or LLM. Returns (answers ((KEY VALUE) ...) usage (INPUT OUTPUT BACKEND ELAPSED-MS)).")
(public! 'decide-jev-ready?
  "(decide-jev-ready?) — #t when JEV is loaded and has a real API key")
(public! 'decide-async
  "(decide-async STATE QUESTIONS K &rest OPTS) — decide, answering K the moment the backend does; never waits on the lane")
(public! 'decide-config!
  "(decide-config! '(BACKEND ...)) — declare the backend chain. Which model a job uses is llm-model-presets, not this.")
(public! 'decide-backends
  "Backends 'decide' tries in order.")
(public! 'decide-default
  "((purpose . backend-or-model) ...) purpose routing.")

;; ── Refusals ───────────────────────────────────────────────
;;
;; Every no the editor says to an agent is decided here, in one place:
;;
;; - The permission verbs. A tool call, a command or a shell line whose
;;   text names an act that cannot be taken back stops to ask, whatever
;;   the chat's stance. permission-check in agent-permissions.scm
;;   asks permission-denied-verb?.
;; - The shell commands of an eval-scheme payload. decide-shell-calls?
;;   says whether a payload calls a shell. The person's words and rules
;;   judge each command (permission-check), and the stance judges a
;;   shell command that no word settles.
;; - The words of every refusal, (decide-refusal KIND [DETAIL]), so the
;;   agent reads one voice and is told what to do next.

(effects! '(read))

(defcustom 'decide-allow-git #f
  "Let agents run every git command without asking: the ones that rewrite the work tree, and a push."
  'group 'decide)

(define *permission-deny-patterns*
  (list
        ;; Git that rewrites the work tree is a file write by another name:
        ;; it lands text the editor never saw, and it can lose an unsaved
        ;; buffer. Reading git, staging it, and committing it change no
        ;; working file, so they stay out of this list.
        "git[-_ ]+(checkout|restore|stash|clean|apply|pull|merge|rebase|revert)"
        "git[-_ ]+reset[-_ ]+--(hard|merge)"
        "send[-_ ]*mail" "sendmail" "mail[-_ ]*send" "smtp"
        "send[-_ ]*(message|email|sms|text)"
        "(permanently|forever)[-_ ]*delete" "delete[-_ ]*(permanently|forever)"
        "empty[-_ ]*trash" "trash[-_ ]*empty" "expunge"
        "rm[-_ ]+-[a-z]*[rf]"
        ;; a push through jj is always allowed;
        ;; agent identity rides in jj descriptions, never in authors.
        "(?<!jj[-_ ])git[-_ ]+push" "force[-_ ]*push"
        "\\bpublish\\b" "\\bdeploy\\b"))

(define (decide--git-pattern? p) (string-contains? p "git[-_ ]+"))

(define (permission-deny-patterns)
  "the patterns that ask: the text rules everywhere that ask or deny, else *permission-deny-patterns*"
  (if (boundp (quote permission-rules))
      (apply append
        (map (lambda (r) (let ((sel (plist-get r 'selector)))
                           (if (and (= (length sel) 2) (equal? (car sel) 'text)
                                    (equal? (plist-get r 'scope) 'everywhere)
                                    (member (plist-get r 'gives) '(ask deny)))
                               (list (cadr sel)) '())))
             (permission-rules)))
      *permission-deny-patterns*))

(define (permission-pattern-suspended? p)
  "#t when the pattern P does not apply now: git with decide-allow-git on, or a shell pattern the sandbox holds"
  (or (and decide-allow-git (decide--git-pattern? p))
      (and (boundp (quote agent-sandbox-on?))
           (member p agent-sandbox-covered-patterns)
           (agent-sandbox-on?)
           #t)))

(define (permission-denied-verb? text)
  "(permission-denied-verb? TEXT) — the deny pattern TEXT names, or #f; with decide-allow-git on, git never asks"
  (let ((t (string-downcase text)))
    (let loop ((ps (permission-deny-patterns)))
      (cond ((null? ps) #f)
            ((permission-pattern-suspended? (car ps)) (loop (cdr ps)))
            ((re-match? (car ps) t) (car ps))
            (else (loop (cdr ps)))))))

(domain! 'decide)
(effects! '(read))

(define (decide-refusal kind &optional detail)
  "(decide-refusal KIND [DETAIL]) — the words of one refusal: pending with DETAIL naming the card that waits, denied, or policy with DETAIL naming what the policy matched"
  ;; A card nobody answered in time waits in the chat; the agent goes on.
  (cond ((equal? kind 'pending)
         (string-append
           "pending: nobody answered yet. The call waits for the person as a card in the chat"
           (if (string? detail) (string-append ": " detail) "")
           ". Do not try another way to do the same act. Do other work, or end the turn. "
           "The answer wakes you with the result."))
        ((equal? kind 'denied)
         "refused: denied in the chat. Do not retry it — ask what to do instead.")
        (else
         (string-append
           "refused: compos's permission policy did not allow this (" (or detail "no rule") "). "
           "Ask the user to run it, or to approve it in the chat."))))

(effects! '(read external execute))

(define decide--shell-primitives "shell-command->string|start-process!")

;; The payload calls a shell when one of these names stands in its code as
;; a symbol. Text that only names them, in a string or a comment, does
;; not: an agent editing this file must not be taken for a shell read.
(define decide--shell-symbols (list 'shell-command->string 'start-process!))

(define (decide--tree-calls? x)
  (and (pair? x)
       (or (and (member (car x) decide--shell-symbols) #t)
           (decide--tree-calls? (car x))
           (decide--tree-calls? (cdr x)))))

(define (decide-shell-calls? code)
  "(decide-shell-calls? CODE) — #t when the eval-scheme payload CODE calls a shell; a payload that does not read as Scheme is judged by its text"
  (let ((forms (ignore-errors (lambda () (scheme-read code)))))
    (if (pair? forms)
        (decide--tree-calls? forms)
        (re-match? decide--shell-primitives code))))

;; The run-time check judges the shell commands an agent runs. A package the
;; agent calls, such as mail-search running notmuch, runs its own commands:
;; those are the package's, not the agent's. So an eval marks the chat with
;; whether its payload itself calls a shell, and the sandbox judges a shell
;; command only when the mark is not 'no.
(define (decide-with-payload code thunk)
  "(decide-with-payload CODE THUNK) -- run THUNK, an agent's eval of CODE; the shell commands it runs are judged only when CODE itself calls a shell"
  (let ((buf (current-buffer)))
    (buffer-set-local! buf 'decide-payload-shell
                       (if (and (string? code) (not (decide-shell-calls? code))) 'no 'yes))
    (let ((r (thunk)))
      (buffer-set-local! buf 'decide-payload-shell #f)
      r)))

(define (decide-payload-judged? chat)
  "(decide-payload-judged? CHAT) -- #f while CHAT runs a payload that calls no shell itself, so a package's own shell commands run unjudged; else #t"
  (not (and chat (buffer-exists? chat)
            (eq? (buffer-local-value 'decide-payload-shell chat) 'no))))

(define (decide--choice-symbol v)
  (cond ((symbol? v) v)
        ((and (string? v) (not (equal? v ""))) (string->symbol v))
        (else #f)))

;; The one payload the user just approved. The approved call runs in the
;; Task that waited for the answer, so this set! lives in that Task's heap
;; and ends with it.
(define decide--shell-approved #f)

(define (decide-shell-approve! code)
  "(decide-shell-approve! CODE) — let CODE through the run-time shell check's ask, in this Task"
  (set! decide--shell-approved code))

(define (decide-with-shell-approval code thunk)
  "(decide-with-shell-approval CODE THUNK) — run THUNK with the payload CODE let through the run-time shell check's ask, then put the check back"
  (let ((old decide--shell-approved))
    (set! decide--shell-approved code)
    (unwind-protect thunk (lambda () (set! decide--shell-approved old)))))
