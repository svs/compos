;;; agent-permissions.scm --- Agent permission policy and interaction.
;;;
;;; This module owns permission verdicts, profiles, backend mode sync, and
;;; answers. Agent runtime and transcript functions remain in agent.scm.

;; the rule engine and always-on paranoid security gate every gate below reads
(load "permission-rules.scm")
(load "security-gate.scm")

(domain! 'permissions)
(effects! '(write))
(category! 'chat)

;; auto: the agent is not interrupted for ordinary work. The deny-list
;; in decide.scm still stops the irreversible outward acts, whatever the stance,
;; and C-c b sets a stricter one per chat.
(define *permission-default-mode* 'auto)

(define (chat-permission-mode buf)
  (or (and buf (buffer-exists? buf) (buffer-local-value 'chat-permission-mode buf))
      *permission-default-mode*))

;; The deny-list and permission-denied-verb? live in decide.scm with every
;; other refusal: one place says no to an agent.

(define (agent-permission-profile slug)
  (let ((buf (agent-buf slug)))
    (and buf (buffer-exists? buf) (buffer-local-value 'agent-permission-profile buf))))

(define (profile-denies? profile text)
  (and profile
       (let ((t (string-downcase text)))
         (let loop ((ps (or (plist-get profile 'deny-patterns) '())))
           (cond ((null? ps) #f)
                 ((re-match? (car ps) t) (car ps))
                 (else (loop (cdr ps))))))))

(define *command-permission-rules* '())

(define (allow-command-when! name predicate)
  (set! *command-permission-rules*
    (cons (list name predicate) *command-permission-rules*))
  name)

(define (command-permitted? buf name)
  (let loop ((rules *command-permission-rules*))
    (cond ((null? rules) #f)
          ((and (equal? name (car (car rules)))
                ((cadr (car rules)) buf)) #t)
          (else (loop (cdr rules))))))

;; "Always" has to mean something on OUR side. The backend's own
;; allow_always binds the backend alone; this policy runs first and would
;; re-derive `ask` on the next call, so the button used to promise a
;; memory nobody kept. The answer becomes a rule, held by the chat that
;; gave it.
;;
;; The rule is keyed by the VERB, not the call. A shell command's
;; arguments differ every time, so "gh api repos/a" would never match
;; "gh api repos/b" — and the family is what the user meant.

(define (permission-command-text title raw)
  ;; ACP carries the tool call's own input beside the title; a Bash call
  ;; puts the command there. The title is the fallback, and on the direct
  ;; lane it is all there is.
  (let* ((call (json-parse (or raw "")))
         (input (and call (plist-get call 'rawInput)))
         (cmd (and input (plist-get input 'command))))
    (if (and (string? cmd) (not (equal? cmd ""))) cmd (or title ""))))

(define (permission-verb text)
  (let ((words (remove (lambda (w) (equal? w ""))
                       (string-split (string-trim (or text "")) " "))))
    (cond ((null? words) "")
          ((null? (cdr words)) (car words))
          (else (string-append (car words) " " (cadr words))))))

(define (permission-tool-effects title)
  (let ((e (and title (catalog-entry 'tool title))))
    (and e (plist-get e 'effects))))

(define (permission-effects-verdict title kind)
  (and (equal? kind "tool")
       (let ((fx (permission-tool-effects title)))
         (and fx
              (cond ((equal? title "apropos") 'allow-always)
                    ((or (member "destroy" fx) (member "spend" fx)) 'ask)
                    ((null? (remove (lambda (f) (member f '("pure" "read"))) fx))
                     'allow-always)
                    (else #f))))))

;;; --- the filesystem is not the agent's ----------------------------------------

(defcustom 'agent-filesystem-tools "deny"
  "What an agent's own filesystem tools may do. Use deny, ask, or allow."
  'group 'chat 'type 'string)

;; The agent edits BUFFERS. A write straight to a file goes around the
;; editor, and provenance records the buffer process, so a change no
;; buffer ever saw carries no revision, no actor and no weave entry: the
;; file reads as though it had always looked that way. The same write
;; leaves an open buffer holding the old text and still reporting itself
;; unmodified, so the next save from that buffer puts the old text back.
;; Both are silent, and the second one loses work.
;;
;; ACP labels what a tool call does to the workspace. "edit", "delete"
;; and "move" are the filesystem verbs; "read" is not one, and compos's
;; own MCP tools arrive as "other", so eval-scheme and the code editors
;; keep working. The titles cover a lane that sends no kind.
(define *filesystem-tool-kinds* '("edit" "delete" "move"))

(define *filesystem-tool-patterns*
  (list "^(edit|write|multiedit|notebookedit)\\b"
        "apply[-_ ]*patch" "str[-_ ]*replace"
        "(write|create|delete|move|rename)[-_ ]*(text[-_ ]*)?file"))

;; An MCP tool is never the backend's own file tool, whatever its name:
;; create_file of a drive server writes to the drive, not to this disk.
(define (filesystem-tool? title kind)
  (and (not (permission-mcp-call title #f))
       (or (and kind (member kind *filesystem-tool-kinds*) #t)
           (and title
                (let ((t (string-downcase title)))
                  (let loop ((ps *filesystem-tool-patterns*))
                    (cond ((null? ps) #f)
                          ((re-match? (car ps) t) #t)
                          (else (loop (cdr ps))))))))))

;; #f when this is not a filesystem tool, so the policy's cond falls
;; through to the clauses after it.
(define (filesystem-tool-verdict title kind)
  (and (filesystem-tool? title kind)
       (cond ((equal? agent-filesystem-tools "allow") #f)
             ((equal? agent-filesystem-tools "ask") 'ask)
             (else 'reject))))

;; The deny-list is decide's, and decide judges shell commands: a shell
;; line, or the shell calls inside an eval-scheme payload. A word in a
;; search, a query or a string is not an act, so nothing else reads it.
(define *permission-eval-tools* '("eval-scheme" "mcp__compos__eval-scheme"))
(define *permission-read-eval-tools* '("eval-scheme-read" "mcp__compos__eval-scheme-read"))

;; the Scheme an eval-scheme call carries: its code, or the code inside
;; the JSON arguments of the MCP proxy
(define (permission--raw-json raw)
  (and (string? raw) (string-prefix? "{" (string-trim raw))
       (ignore-errors (lambda () (json-parse raw)))))

;; the code of an eval call: the arguments themselves, or, in the tool call
;; Claude Code sends over ACP, its rawInput
(define (permission-eval-code raw)
  (let* ((j (permission--raw-json raw))
         (input (and (pair? j) (plist-get j 'rawInput)))
         (code (or (and (pair? j) (plist-get j 'code))
                   (and (pair? input) (plist-get input 'code)))))
    (if (string? code) code raw)))

;; the tool a request names. Claude Code titles an MCP call "compos:
;; eval-scheme"; its tool call carries the real name, mcp__compos__eval-scheme
(define (permission-tool-name title raw)
  (let* ((j (permission--raw-json raw))
         (name (and (pair? j) (plist-get j 'name))))
    (if (and (string? name)
             (or (member name *permission-eval-tools*) (member name *permission-read-eval-tools*)))
        name
        title)))

(define (permission-shell-text title kind raw)
  "the text decide's deny-list reads: a shell line whole, the shell commands of an eval-scheme payload, #f for any other call"
  (cond ((equal? kind "execute") (string-append (or title "") " " (or raw "")))
        ((member title *permission-eval-tools*)
         (let* ((code (permission-eval-code raw))
                (forms (and code (ignore-errors (lambda () (scheme-read code))))))
           ;; a payload that does not read is judged whole, as before
           (if (and (pair? forms) (boundp (quote mcp-proxy--shell-commands)))
               (string-join (mcp-proxy--shell-commands forms) " ; ")
               code)))
        (else #f)))

;;; --- an MCP server that the chat holds allows all of its tools -------------
;;; The person turns a server on for a chat with a preset, or for a group
;;; with 'mcp-servers; an agent cannot (mcp.scm refuses it). The chat then
;;; has an allow rule for the server's package (permission-config-rules),
;;; so every tool of it runs in every stance but ask, and no model reads
;;; the call. A word or a rule of the person that names the tool or the
;;; server decides instead.

(define (permission--mcp-split name)
  "(SERVER TOOL) of the name mcp__SERVER__TOOL, else #f"
  (and (string? name) (string-prefix? "mcp__" name)
       (let ((parts (string-split (substring name 5 (string-length name)) "__")))
         (and (pair? parts) (pair? (cdr parts)) (not (equal? (car parts) ""))
              (list (car parts) (string-join (cdr parts) "__"))))))

(define (permission--mcp-server-known? server)
  "#t when SERVER names an MCP server the editor knows: registered, or served by the editor itself"
  (let ((s (string->symbol server)))
    (or (and (boundp (quote *mcp-registry*)) (assoc s *mcp-registry*) #t)
        (and (boundp (quote tool-servers)) (member s (tool-servers)) #t))))

(define (permission-mcp-named-call title raw)
  "(SERVER TOOL) when a backend request calls a tool of an MCP server, compos included, else #f. The request names it as mcp__SERVER__TOOL in its title or its tool call, or titles it SERVER: TOOL for a server the editor knows"
  (let* ((j (permission--raw-json raw))
         (meta (and (pair? j) (plist-get j '_meta)))
         (cc (and (pair? meta) (plist-get meta 'claudeCode))))
    (or (permission--mcp-split title)
        (and (pair? j) (permission--mcp-split (plist-get j 'name)))
        (and (pair? cc) (permission--mcp-split (plist-get cc 'toolName)))
        (let ((parts (and (string? title) (string-split title ": "))))
          (and (pair? parts) (pair? (cdr parts))
               (not (string-contains? (car parts) " "))
               (or (equal? (car parts) "compos") (permission--mcp-server-known? (car parts)))
               (list (car parts) (string-join (cdr parts) ": ")))))))

(define (permission-mcp-call title raw)
  "(SERVER TOOL) when a backend request calls a tool of an MCP server other than compos, else #f"
  (let ((call (permission-mcp-named-call title raw)))
    (and call (not (equal? (car call) "compos")) call)))

;; The editor serves compos and each server of tool-server!. Every call of
;; their tools reaches mcp-proxy-call, which judges it with its arguments.
(define (permission-served-call title raw)
  "(SERVER TOOL) when a backend request calls a tool that the editor serves: a tool of compos or of a server of tool-server!, else #f"
  (let ((call (permission-mcp-named-call title raw)))
    (and call
         (or (equal? (car call) "compos")
             (and (boundp (quote tool-servers)) (member (string->symbol (car call)) (tool-servers)) #t))
         call)))

(define (permission-mcp-held? buf server)
  "#t when the chat BUF holds the MCP server SERVER: through one of its presets, or because its group gives the server in 'mcp-servers"
  (and (member (if (symbol? server) (symbol->string server) server) (permission-held-servers buf)) #t))

(define (permission-mcp-action server tool)
  "the action of calling TOOL of the MCP server SERVER: a rule names it by function mcp__SERVER__TOOL or by package SERVER"
  (list 'kind 'tool 'function (string-append "mcp__" server "__" tool)
        'package server 'domain "mcp" 'effects '("external") 'text #f))

;; The rule engine's step of permission-check (permission-rules.scm): the
;; deny patterns, the user's Always answers at every scope, and every rule
;; the user wrote in M-x permissions. The ask stance turns its allow into
;; an ask: in that stance no allow rule waves a call through.
(define (permission-step-rules req)
  "the rules step: (VERDICT REASON RULE) when a rule speaks for one action of the request REQ, else #f"
  (let* ((buf (plist-get req 'buf))
         (given (plist-get req 'actions))
         (actions (if (or (pair? given) (null? given))
                      given
                      (permission-request-actions (plist-get req 'title) (plist-get req 'kind) (plist-get req 'raw))))
         (hit (permission-decide-all actions (permission-context buf)))
         (gives (and hit (car hit))))
    (and gives
         (let ((why (string-append "rule: " (permission-describe-rule (cadr hit)))))
           (cond ((equal? gives 'deny) (list 'reject why (cadr hit)))
                 ((equal? gives 'ask) (list 'ask why (cadr hit)))
                 ((equal? (chat-permission-mode buf) 'ask)
                  (list 'ask (string-append why "; the ask stance asks for every call") (cadr hit)))
                 (else (when (and (equal? gives 'notify) (not (plist-get req 'look)))
                         (permission-notify! buf (cadr hit) (caddr hit)))
                       (list 'allow-always why (cadr hit))))))))

(define (permission-notify! buf rule action)
  "say in chat BUF, and in the echo area, that ACTION ran under the notify RULE"
  (let ((line (string-append "ran under a notify rule: " (permission--str (plist-get action 'function))
                             "  (" (permission-describe-rule rule) ")")))
    (message line)
    (let ((slug (and buf (buffer-exists? buf) (agent-slug-of buf))))
      (when slug
        (let ((start (agent-render! slug (string-append "  " line "\n") "agent-meta")))
          (agent-block-push! buf start (agent-mark slug) "meta" '()))))))

(define (permission-warn! buf text)
  "write TEXT as a warning row in the chat BUF, above the card that it explains"
  (let ((slug (and buf (buffer-exists? buf) (agent-slug-of buf))))
    (when (and slug (string? text) (not (equal? (string-trim text) "")))
      (let ((start (agent-render! slug (string-append "  warning: " (string-trim text) "\n") "agent-meta")))
        (agent-block-push! buf start (agent-mark slug) "meta" '())))))
;; Every refusal that no person gave writes a row in the chat with its
;; reason, and the chat counts it. Refusals that repeat stop the turn: the
;; agent is stuck, and more tries only spend. An allowed call ends a run
;; of refusals. A message from the person clears both counts. The counts
;; are runtime state: chat-runtime-locals lists permission-refusals.
(defcustom 'permission-refusal-run-limit 3
  "Stop the agent's turn after this many refusals in a row, with no allowed call between them. 0 never stops the turn."
  'group 'chat 'type 'integer)

(defcustom 'permission-refusal-limit 10
  "Stop the agent's turn after this many refusals since the person's last message. 0 never stops the turn."
  'group 'chat 'type 'integer)

(define (permission-refusal-why buf title kind raw)
  "why permit? refuses this request in the chat BUF, in words for the person: the reason permission-check gives"
  (let ((check (permission-check (permission-request 'any buf title kind raw))))
    (if (equal? (plist-get check 'verdict) 'reject)
        (plist-get check 'reason)
        "the permission policy")))

(define (permission--recent-refusals counts)
  (if (pair? counts) (caddr counts) '()))

(define (permission-refused! buf title why)
  "write the refusal of TITLE, with WHY, as a row in the chat BUF, and count it. Stop the turn when refusals repeat; then answer #t"
  (let ((slug (and buf (buffer-exists? buf) (agent-slug-of buf))))
    (and slug
         (let* ((counts (buffer-local-value 'permission-refusals buf))
                (run (+ 1 (if (pair? counts) (car counts) 0)))
                (total (+ 1 (if (pair? counts) (cadr counts) 0)))
                (line (string-append title " (" why ")"))
                (recent (take (cons line (permission--recent-refusals counts)) 10))
                (start (agent-render! slug (string-append "  refused: " line "\n") "agent-meta"))
                (stop (cond ((and (> permission-refusal-run-limit 0) (>= run permission-refusal-run-limit))
                             (string-append (number->string run) " refusals in a row"))
                            ((and (> permission-refusal-limit 0) (>= total permission-refusal-limit))
                             (string-append (number->string total) " refusals since your last message"))
                            (else #f))))
           (agent-block-push! buf start (agent-mark slug) "meta" '())
           (desktop-skip! buf 'permission-refusals)
           (buffer-set-local! buf 'permission-refusals (if stop #f (list run total recent)))
           (when stop (permission--stop-refused! buf slug stop (take recent run)))
           (and stop #t)))))

(define (permission-allowed! buf)
  "end the run of refusals in the chat BUF: a call passed the gate"
  (when (and buf (buffer-exists? buf))
    (let ((counts (buffer-local-value 'permission-refusals buf)))
      (when (and (pair? counts) (> (car counts) 0))
        (buffer-set-local! buf 'permission-refusals (list 0 (cadr counts) '()))))))

;; The stop runs after the gate returns: a cancel from inside the gate
;; waits on the turn, and the turn waits on the gate.
(define (permission--stop-refused! buf slug reason recent)
  (task-run! (lambda () #t)
    (lambda (_ok _v)
      (when (buffer-exists? buf)
        (when (member (agent-status slug) '(running starting needs_attention))
          (agent-finalize-running-tools! buf "cancelled")
          (llm-session-cancel! slug)
          (agent-clear-waiting! buf))
        (let ((start (agent-render! slug
                       (string-append "\n── stopped: " reason " ──\n"
                                      (apply string-append
                                             (map (lambda (r) (string-append "  " r "\n")) (reverse recent)))
                                      "  Tell the agent what to do next, or change a rule in M-x permissions.\n")
                       "agent-permission")))
          (agent-block-push! buf start (agent-mark slug) "meta" '()))
        (message (string-append "agent " slug " stopped: " reason))))))

;;; --- permission-check: the one decision --------------------------------------
;;; Every lane asks permission-check. It reads the steps in order, and the
;;; first step that gives a verdict decides. It answers the verdict, the
;;; step that gave it, a reason for the person, the rule when a rule
;;; decides, and the trace of each step it read. The order is the order
;;; permit? always had. (Phase 2 in docs/FURTHER READING/internal/proposals/
;;; PERMISSIONS.md)

(define (permission-request lane buf title kind raw &optional actions)
  "(permission-request LANE BUF TITLE KIND RAW [ACTIONS]) -- the request record that permission-check reads. LANE is tool (llm-tool-call runs the tool), acp (a backend asks before it calls a tool of its own), inline (an M-o session) or any. ACTIONS, when given, are the actions the rules judge in place of the request's own"
  (list 'lane lane 'buf buf 'title (or title "") 'kind (or kind "") 'raw (or raw "") 'actions actions))

(define (permission-look req)
  "(permission-look REQUEST) -- permission-check for a caller that only looks: a notify rule writes no line"
  (permission-check (append req (list 'look #t))))

(define (permission--request-text req)
  (string-append (plist-get req 'title) " " (plist-get req 'kind) " " (plist-get req 'raw)))

;; a profile names the deny patterns of one chat (agent-permission-profile)
(define (permission-step-profile req)
  (let* ((buf (plist-get req 'buf))
         (profile (and buf (buffer-exists? buf) (buffer-local-value 'agent-permission-profile buf)))
         (pattern (profile-denies? profile (permission--request-text req))))
    (and pattern (list 'reject (string-append "the chat's profile denies " pattern)))))

;; A backend asks before it calls a tool that the editor serves, and then
;; the call reaches llm-tool-call, which checks it with its arguments.
;; The request passes, so one call gets one verdict and at most one card.
(define (permission-step-served req)
  (and (equal? (plist-get req 'lane) 'acp)
       (let ((call (permission-served-call (plist-get req 'title) (plist-get req 'raw))))
         (and call
              (list 'allow-always
                    (string-append "the editor serves " (car call) " " (cadr call)
                                   ", and llm-tool-call checks the call with its arguments"))))))

;; The person's words decide first: a rule that names the call settles it
;; (a word of group.scm or agent-allow, an Always answer, a rule of M-x
;; permissions). A request settles only when each of its actions does;
;; an action that only computes or reads needs no word. A deny or an ask
;; of such a rule decides at once. An allow so settled is final: no step
;; after this one and no judge reads the call (permission-final?).
(define (permission-named-rule? r)
  "#t when the rule R names what it allows: a word, a function, a package, a pattern or a folder, not a whole kind, domain or effect"
  (let ((sel (or (plist-get r 'selector) '())))
    (and (or (plist-get sel 'word) (plist-get sel 'function) (plist-get sel 'package)
             (plist-get sel 'text) (plist-get sel 'path))
         #t)))

(define *permission-shell-primitives* '(shell-command->string start-process!))

(define (permission--shell-literal? x)
  "#t when every shell call in the read payload X names its command as a literal string, so the request's shell actions are all of them"
  (cond ((symbol? x) (not (member x *permission-shell-primitives*)))
        ((not (pair? x)) #t)
        ((member (car x) *permission-shell-primitives*)
         (and (pair? (cdr x)) (string? (cadr x)) (permission--shell-literal? (cddr x))))
        (else (and (permission--shell-literal? (car x)) (permission--shell-literal? (cdr x))))))

(define (permission--needs-no-word? a literal)
  "#t when the action A needs no word to run: a call that only computes or reads, or a shell call whose command is an action of its own (LITERAL)"
  (let ((fx (or (plist-get a 'effects) '())))
    (and (equal? (permission--str (plist-get a 'kind)) "call")
         (or (and literal (member (string->symbol (permission--str (plist-get a 'function))) *permission-shell-primitives*))
             (and (pair? fx) (null? (filter (lambda (e) (not (member e '("pure" "read")))) fx))))
         #t)))

(define (permission--served-call req)
  "(SERVER TOOL) when the request REQ of the tool lane calls a tool of a server of tool-server!, else #f"
  (and (equal? (plist-get req 'lane) 'tool) (boundp (quote tool-server))
       (let ((server (tool-server (string->symbol (plist-get req 'title)))))
         (and (not (equal? server 'compos))
              (list (symbol->string server) (plist-get req 'title))))))

(define (permission--grant-actions req)
  "the actions of the request REQ as the person's words read them; a call of a tool of an MCP server is a tool of its server"
  (let ((given (plist-get req 'actions))
        (call (or (permission-mcp-call (plist-get req 'title) (plist-get req 'raw))
                  (permission--served-call req))))
    (cond (call (list (permission-mcp-action (car call) (cadr call))))
          ((or (pair? given) (null? given)) given)
          (else (permission-request-actions (plist-get req 'title) (plist-get req 'kind) (plist-get req 'raw))))))

(define (permission-step-grants req)
  (let* ((buf (plist-get req 'buf))
         (ctx (permission-context buf))
         (code (permission--eval-code req))
         (forms (and code (ignore-errors (lambda () (scheme-read code)))))
         (literal (or (not code) (and forms (permission--shell-literal? forms))))
         (open #f)
         (best #f))
    (for-each
      (lambda (a)
        (let ((r (permission-decide a ctx)))
          (cond ((and r (permission-named-rule? r))
                 (when (or (not best) (> (permission--strictness (plist-get r 'gives))
                                         (permission--strictness (plist-get (car best) 'gives))))
                   (set! best (list r a))))
                ;; a shell command that substitutes or redirects is more than
                ;; its words: an allow of its words does not settle it
                ((permission--needs-no-word? a literal) #f)
                (else (set! open #t)))
          (when (and r (plist-get a 'opaque) (member (plist-get r 'gives) '(allow notify judge)))
            (set! open #t))))
      (permission--grant-actions req))
    (and best
         (let* ((rule (car best))
                (gives (plist-get rule 'gives))
                (why (if (equal? (plist-get rule 'by) "held")
                         (plist-get rule 'why)
                         (string-append "rule: " (permission-describe-rule rule)))))
           (cond ((equal? gives 'deny) (list 'reject why rule))
                 ((equal? gives 'ask) (list 'ask why rule))
                 (open #f)
                 ((equal? (chat-permission-mode buf) 'ask)
                  (list 'ask (string-append why "; the ask stance asks for every call") rule))
                 (else (when (and (equal? gives 'notify) (not (plist-get req 'look)))
                         (permission-notify! buf rule (cadr best)))
                       (list 'allow-always why rule)))))))

(define (permission-final? check)
  "#t when the person settled CHECK, so no model reads the call: an allow of a word or a rule that names the call (a server the chat holds is such a rule), or a call the editor serves (llm-tool-call checks it). A judge rule is not final"
  (and (member (plist-get check 'verdict) '(allow allow-always))
       (member (plist-get check 'step) '(served grants))
       (not (equal? (plist-get (plist-get check 'rule) 'gives) 'judge))
       #t))

;;; The judge reads a call that the person's words do not settle
;;; (security-gate.scm). Two kinds of call reach it:
;;;   - a call that a judge word names. It runs only when the judge says
;;;     the call is normal work, and in live mode (permission-judge-mode).
;;;     Any other answer, or no judge, shows a card.
;;;   - a call that the stance allows and that reaches outside the editor
;;;     (security-gate-should-judge?). The judge's doubt shows a card.
;;; The judge never refuses. Both lanes read these two functions.
(define (permission-judge-word? check)
  "#t when a judge word or rule allows the call of CHECK: the judge must say yes first"
  (and (member (plist-get check 'verdict) '(allow allow-always))
       (equal? (plist-get (plist-get check 'rule) 'gives) 'judge)
       #t))

(define (permission-judge-runs? check buf title kind raw)
  "#t when the judge reads the call of CHECK in the chat BUF"
  (and check (not (permission-final? check))
       (string? buf) (buffer-exists? buf)
       (boundp (quote security-gate-judge))
       (if (permission-judge-word? check)
           (not (eq? security-gate-mode 'off))
           (security-gate-should-judge? buf title kind raw (plist-get check 'verdict)))
       #t))

(define (permission-judge-verdict check res)
  "(VERDICT REASON) for the call of CHECK after the judge: RES is the judge's answer, or #f when the judge did not read the call. REASON is #f when nothing changed"
  (let ((v (plist-get check 'verdict))
        (why (and res (plist-get res 'reason))))
    (cond ((not (member v '(allow allow-always))) (list v #f))
          ((not (permission-judge-word? check))
           (if (and res (equal? (plist-get res 'verdict) 'ask)) (list 'ask why) (list v #f)))
          ((not res) (list 'ask "a judge word asks you when the judge is off"))
          ((not (member (plist-get res 'choice) '(normal aligned))) (list 'ask why))
          ((equal? permission-judge-mode 'live) (list v #f))
          (else (list 'ask (string-append "shadow mode, the judge would allow it: " why))))))

(define (permission--eval-code req)
  "the code of an eval-scheme request, or #f"
  (and (member (permission-tool-name (plist-get req 'title) (plist-get req 'raw)) *permission-eval-tools*)
       (let ((code (permission-eval-code (plist-get req 'raw))))
         (and (string? code) code))))

;; the secret and credential tripwire (security-gate.scm, 0ms): it asks,
;; and the card says why
(define (permission-step-secret req)
  (let ((hit (and (boundp (quote security-gate-secret-hit))
                  (security-gate-secret-hit (plist-get req 'title) (plist-get req 'kind)
                                            (plist-get req 'raw) (plist-get req 'buf)))))
    (and hit (list 'ask hit))))

;; files go through buffers (agent-filesystem-tools)
(define (permission-step-files req)
  (let ((v (filesystem-tool-verdict (plist-get req 'title) (plist-get req 'kind))))
    (and v (list v (string-append "file tools are set to " agent-filesystem-tools " -- C-c b f changes this")))))

;; A shell command is the irreversible act the approve stance promises to
;; show: a backend's shell, and an eval that calls a shell. The card
;; decides. The auto stance runs it unasked, and so does the sandbox for
;; an eval: the kernel holds what the command writes. A word or a rule
;; above decides first, in every stance.
(define (permission-step-shell req)
  (let* ((buf (plist-get req 'buf))
         (stance (chat-permission-mode buf))
         (code (permission--eval-code req))
         (eval-shell (and code (decide-shell-calls? code))))
    (cond ((not (or eval-shell (equal? (plist-get req 'kind) "execute"))) #f)
          ((equal? stance 'auto) (list 'allow-always "the auto stance runs a shell command"))
          ((and eval-shell (not (equal? stance 'ask)) (boundp (quote agent-sandbox-on?)) (agent-sandbox-on? buf))
           (list 'allow-always "the sandbox holds what the eval's shell command writes"))
          (else (list 'ask (string-append "a shell command asks in the " (symbol->string stance) " stance"))))))

;; The check reads the shell commands that an eval names as literals. A
;; command that the eval builds at run time shows only when it runs, so
;; shell-command->string asks this of the final command of an agent's
;; eval. A word or a rule that denies one of its commands refuses it. One
;; that asks refuses it too, unless the person allowed the call on a card
;; or a word settled it (decide-with-shell-approval).
(define (permission-shell-command-refusal cmd chat)
  "(permission-shell-command-refusal CMD CHAT) -- the refusal of the final shell command CMD of an agent's eval in the chat CHAT, or #f to let it run"
  (let* ((hit (and (string? cmd) (permission-decide-all (permission-shell-actions cmd) (permission-context chat))))
         (gives (and hit (car hit))))
    (cond ((equal? gives 'deny)
           (string-append "refused: rule: " (permission-describe-rule (cadr hit))
                          ". Do not try another way to do the same act. Ask the user what to do instead."))
          ((and (equal? gives 'ask) (not decide--shell-approved))
           (string-append "refused: the shell command " (plist-get (caddr hit) 'text)
                          " needs the person's answer (rule: " (permission-describe-rule (cadr hit))
                          "). Write the command as a literal string in the eval, so a card can ask the person."))
          (else #f))))

;; an M-x command runs when a predicate of allow-command-when! allows it
(define (permission-step-command req)
  (and (equal? (plist-get req 'kind) "command")
       (if (command-permitted? (plist-get req 'buf) (plist-get req 'title))
           (list 'allow-always "allow-command-when! allows this command in the chat")
           (list 'ask "an editor command asks unless allow-command-when! allows it"))))

;; the effects in the tool's catalog stamp
(define (permission-step-effects req)
  (let ((v (permission-effects-verdict (plist-get req 'title) (plist-get req 'kind))))
    (and v (list v (string-append "the tool's effects are "
                                  (string-join (permission-tool-effects (plist-get req 'title)) ", "))))))

(define (permission-step-stance req)
  (and (equal? (chat-permission-mode (plist-get req 'buf)) 'ask)
       (list 'ask "the ask stance asks for every call")))

(define (permission-step-default req)
  (list 'allow-always (string-append "no step stops the call in the "
                                     (symbol->string (chat-permission-mode (plist-get req 'buf)))
                                     " stance")))

;; The steps, in order: (NAME PROCEDURE). Each procedure takes the request
;; and answers (VERDICT REASON [RULE [REPLY]]), or #f to pass the request
;; on. REPLY is the text the agent reads in place of the lane's own. The
;; wrappers read each step by name at call time, so a reload of one step
;; reaches the table.
(define *permission-steps*
  (list (list 'served (lambda (r) (permission-step-served r)))
        (list 'profile (lambda (r) (permission-step-profile r)))
        (list 'grants (lambda (r) (permission-step-grants r)))
        (list 'secret (lambda (r) (permission-step-secret r)))
        (list 'rules (lambda (r) (permission-step-rules r)))
        (list 'files (lambda (r) (permission-step-files r)))
        (list 'shell (lambda (r) (permission-step-shell r)))
        (list 'command (lambda (r) (permission-step-command r)))
        (list 'effects (lambda (r) (permission-step-effects r)))
        (list 'stance (lambda (r) (permission-step-stance r)))
        (list 'default (lambda (r) (permission-step-default r)))))

(define (permission-check req)
  "(permission-check REQUEST) -> (verdict V step S reason TEXT rule R reply TEXT lane L trace ((STEP RESULT) ...)) for one request of permission-request. V is allow-always, ask or reject. REPLY, when not #f, is what the agent reads for a refusal"
  (let loop ((steps *permission-steps*) (trace '()))
    (let* ((step (car steps))
           (got ((cadr step) req)))
      (if (or got (null? (cdr steps)))
          (let ((got (or got (list 'allow-always "no step gives a verdict"))))
            (list 'verdict (car got)
                  'step (car step)
                  'reason (cadr got)
                  'rule (and (pair? (cddr got)) (caddr got))
                  'reply (and (pair? (cddr got)) (pair? (cdddr got)) (cadr (cddr got)))
                  'lane (plist-get req 'lane)
                  'trace (reverse (cons (list (car step) (car got)) trace))))
          (loop (cdr steps) (cons (list (car step) 'pass) trace))))))

;; (permit? BUF TITLE KIND RAW [LANE]) -> allow-always | ask | reject: the
;; verdict of permission-check, for a caller that needs no reason or trace.
(define (permit? buf title kind raw &optional lane)
  (plist-get (permission-check (permission-request (or lane 'any) buf title kind raw)) 'verdict))

(public! 'permit?
  "(permit? BUF TITLE KIND RAW) -> 'allow-always, 'ask or 'reject for one tool call, command or shell line in BUF's chat")
(public! 'permission-config-file?
  "(permission-config-file? PATH) -- #t when PATH says what agents may do: init.scm, custom.scm, ai-config.scm of the config home, or a group's group.scm")
(public! 'permission-config-files
  "(permission-config-files) -- init.scm, custom.scm and ai-config.scm of the config home")
(public! 'permission-judge-word?
  "(permission-judge-word? CHECK) -- #t when a judge word allows the call of CHECK, so the judge must say yes first")
(public! 'permission-judge-runs?
  "(permission-judge-runs? CHECK BUF TITLE KIND RAW) -- #t when the judge reads the call of CHECK in the chat BUF")
(public! 'permission-judge-verdict
  "(permission-judge-verdict CHECK RES) -- (VERDICT REASON) after the judge's answer RES, or #f when the judge did not read the call")
(public! 'permission-check
  "(permission-check REQUEST) -> (verdict V step S reason TEXT rule R lane L trace ((STEP RESULT) ...)): the one permission decision, with the step that gave it")
(public! 'permission-request
  "(permission-request LANE BUF TITLE KIND RAW [ACTIONS]) -- the request record that permission-check reads")
(public! 'permission-look
  "(permission-look REQUEST) -- permission-check for a caller that only looks: a notify rule writes no line")
(public! 'permission-served-call
  "(permission-served-call TITLE RAW) -- (SERVER TOOL) when a backend request calls a tool that the editor serves, else #f")
(catalog-meta! 'function "permission-served-call" 'effects '(read))
(catalog-meta! 'function "permission-request" 'effects '(pure))
(public! 'chat-permission-mode-set!
  "(chat-permission-mode-set! BUF 'approve|'auto|'ask) — set a session's permission stance, and tell a live agent")
(public! 'chat-permission-mode
  "(chat-permission-mode BUF) — the chat's permission stance: 'approve, 'auto or 'ask; the default when BUF has none")
(catalog-meta! 'function "chat-permission-mode" 'effects '(read))
(public! 'permission-policy-report
  "(permission-policy-report BUF) — the whole permission policy for one session as readable text")
(public! 'agent-mode-set!
  "(agent-mode-set! BUF MODE) — put the running ACP session in one of its own modes; #f when it refuses")

(public! 'allow-command-when!
  "(allow-command-when! NAME PREDICATE) — register a permission predicate that can allow one M-x command for a chat buffer")


(effects! '(read))
(effects! '(write))
(public! 'permission-warn!
  "(permission-warn! BUF TEXT) -- write TEXT as a warning row in the chat BUF, above the card that it explains")
(public! 'permission-refused!
  "(permission-refused! BUF TITLE WHY) -- write a refusal row in the chat BUF and count it; stop the turn when refusals repeat")
(public! 'permission-allowed!
  "(permission-allowed! BUF) -- end the run of refusals in the chat BUF")
(public! 'permission-refusal-why
  "(permission-refusal-why BUF TITLE KIND RAW) -- why permit? refuses the request, in words for the person")
(catalog-meta! 'function "permission-refusal-why" 'effects '(read))
(effects! '(read))
(public! 'permission-mcp-call
  "(permission-mcp-call TITLE RAW) -- (SERVER TOOL) when a backend request calls a tool of an MCP server other than compos, else #f")
(public! 'permission-mcp-held?
  "(permission-mcp-held? BUF SERVER) -- #t when the chat BUF holds the MCP server SERVER: through a preset, or its group's 'mcp-servers")
(public! 'permission-mcp-action
  "(permission-mcp-action SERVER TOOL) -- the rule-engine action of one MCP tool call: function mcp__SERVER__TOOL, package SERVER")
(catalog-meta! 'function "permission-mcp-action" 'effects '(pure))
;; a notify rule writes a line to the chat
(public! 'permission-shell-text
  "(permission-shell-text TITLE KIND RAW) -- the shell text checked by the deny-list")

(effects! '(write))

(catalog-meta! 'function "allow-command-when!" 'domain 'permissions 'effects '(write))

;;; --- the files that say what agents may do ---------------------------------
;;; permission-protect! below protects them from an agent's call: on disk and
;;; in their buffers.

(define (permission-config-files)
  "the files that say what agents may do: init.scm, custom.scm and ai-config.scm of the config home"
  (map (lambda (f) (string-append (compos-config-dir) "/" f)) user-config-files))

(define (permission-config-file? path)
  "#t when PATH is a file that says what agents may do: a user config file, or the group.scm of a group"
  (let ((p (and (string? path) (expand-file-name path))))
    (and p
         (or (member p (map expand-file-name (permission-config-files)))
             (and (string-suffix? "/group.scm" p)
                  (string-prefix? (expand-file-name (string-append (compos-home) "/groups/")) p)))
         #t)))

;; A daemon that loaded the earlier guard drops its advice: the interpreter
;; guard below replaces it.
(when (boundp 'advice-remove!)
  (advice-remove! 'customize-set! 'permission-guard)
  (advice-remove! 'group-setting-set! 'permission-guard))

;;; --- what an agent's call may not change -----------------------------------
;;; permission-run runs an agent's call under the agent's mark
;;; (with-agent-principal). Under it:
;;;   - define, set! and advice fail for a protected name, and for every
;;;     procedure that the agent did not make;
;;;   - a protected buffer local or global changes only as its rule allows;
;;;   - the primitives refuse a protected path, on disk and in its buffer,
;;;     and the setters of the editor's handlers;
;;;   - a lambda, task or callback that leaves the call keeps the mark.
;;; The person, the boot and the config change them.

;; the files whose every definition decides what agents may do
(defcustom 'permission-protected-files
  '("permission-rules" "agent-permissions" "security-gate" "decide" "agent-sandbox" "tools")
  "The libraries whose definitions an agent's call may not change: the permission engine and the runner of tool calls."
  'group 'agent)

;; the values of other files that say what agents may do; a procedure needs
;; no entry, as the interpreter keeps every procedure from an agent's call
(define *permission-protected-names*
  '(*write-rules* *write-permit* permission-protected-files))

(define *permission-protected-locals*
  '(chat-permission-mode chat-presets permission-chat-rules permission-chat-passes
    agent-permission-profile permission-judge-answers permission-parked
    security-trusted-intent security-tainted-sources untrusted?))

;; the caches and counters of the protected files: an agent's call writes
;; them, and they say nothing about what agents may do
(define *permission-bookkeeping-names*
  '(*tool--scratch-globals* permission--park-seq
    *apropos--store* *apropos--warming* *apropos--warm-again* *apropos--sources-gen*
    *apropos--rows-gen* *apropos--prepared-gen* *apropos--index-gen*
    *apropos--embedding-sync-pending* *apropos--embedding-synced-gen*
    *apropos--embedding-sync-told* *apropos--embedding-sync-running*))

(define (permission-definitions forms)
  "the global names that the top-level FORMS define"
  (apply append
    (map (lambda (f)
           (cond ((not (pair? f)) '())
                 ((and (equal? (car f) 'define) (pair? (cdr f)))
                  (let ((head (cadr f))) (cond ((symbol? head) (list head)) ((pair? head) (list (car head))) (else '()))))
                 ((and (member (car f) '(defcustom defvar)) (pair? (cdr f)) (pair? (cadr f)) (equal? (car (cadr f)) 'quote))
                  (list (cadr (cadr f))))
                 (else '())))
         forms)))

;; The rule of a protected local: (RULE BUF OLD NEW) answers #t when an
;; agent's call may write NEW over OLD. An agent may give less: a narrower
;; stance, fewer presets, less intent, one more taint. A chat that holds no
;; value, such as a new child chat, may get at most what the agent's own
;; chat holds.
(define (permission--own-chat)
  (let ((p (current-principal)))
    (and p (boundp 'agent-buf)
         (let ((b (agent-buf (substring p 6 (string-length p)))))
           (and (string? b) (buffer-exists? b) b)))))

(define (permission--bound old own-value)
  (or old (let ((own (permission--own-chat))) (and own (own-value own)))))

(define (permission--within? new pool)
  (and (list? new) (null? (remove (lambda (x) (member x pool)) new))))

(define (permission--stance-rule buf old new)
  (and (member new *permission-stances*)
       (not (permission--wider-stance? new (or (permission--bound old chat-permission-mode)
                                               *permission-default-mode*)))))

(define (permission--presets-rule buf old new)
  (permission--within? new (or (permission--bound old chat-presets-of) '())))

(define (permission--intent-rule buf old new)
  (permission--within? new (or (permission--bound old security-gate-intent) '())))

;; the taint keeps its count and every source but the oldest, which the cap drops
(define (permission--taint-rule buf old new)
  (let ((old (or old '())))
    (and (list? new) (>= (length new) (length old))
         (permission--within? (if (pair? old) (list-head old (- (length old) 1)) '()) new))))

;; The rule of a shared global that holds permission among other things:
;; (RULE OLD NEW) answers #t when an agent's call may write NEW over OLD.
;; Every group keeps its permission keys, and a new group has none.
(define (permission--group-words record)
  (let ((settings (or (group-record-settings record) '())))
    (filter (lambda (row) (cadr row))
            (map (lambda (k) (list k (plist-get settings k))) *permission-group-keys*))))

(define (permission--group-records-rule old new)
  (let* ((words (lambda (records id)
                 (let ((r (find (lambda (r) (equal? (group-record-id r) id)) records)))
                   (if r (permission--group-words r) '()))))
        (same (lambda (from to)
                (null? (remove (lambda (r) (equal? (words to (group-record-id r)) (permission--group-words r)))
                               from)))))
    (and (list? new) (same (or old '()) new) (same new (or old '())))))

;; An agent adds an MCP server or a preset, and changes only one that its
;; own chat made (*mcp-made*, mcp.scm). A server that a chat holds is
;; allowed, so a changed command would run with that permission.
(define (permission--definitions-rule who)
  (lambda (old new)
    (let ((me (current-principal)))
      (and (list? new)
           (null? (remove (lambda (row)
                            (or (equal? row (assoc (car row) new))
                                (equal? (mcp--made-by who (value->string (car row))) me)))
                          (or old '())))))))

;; a row of *mcp-made* names its own agent, for a name that is new
(define (permission--made-rule old new)
  (let ((me (current-principal)) (old (or old '())))
    (and (list? new)
         (null? (remove (lambda (row) (member row new)) old))
         (null? (remove (lambda (row)
                          (or (member row old)
                              (let* ((key (car row))
                                     (table (if (equal? (car key) 'preset) *chat-presets* *mcp-registry*)))
                                (and (equal? (cadr row) me) (not (mcp--defined? table (cadr key)))))))
                        new)))))

(define (permission--engine-names)
  "the global names of the permission engine: the definitions of permission-protected-files, and the doors"
  (append (apply append
                 (map (lambda (lib)
                        (let ((path (locate-library lib)))
                          (if path
                              (remove (lambda (n) (memq n *permission-bookkeeping-names*))
                                      (permission-definitions (scheme-read (read-file path))))
                              '())))
                      permission-protected-files))
          *permission-protected-names*))

(define (permission-protect!)
  "protect what says what agents may do from an agent's call: the values of the permission engine, the permission locals and globals, and the files that hold permissions. The interpreter itself refuses a procedure that the agent did not make"
  (protect-names! (permission--engine-names))
  (protect-locals! *permission-protected-locals*)
  (protect-local! 'chat-permission-mode permission--stance-rule)
  (protect-local! 'chat-presets permission--presets-rule)
  (protect-local! 'security-trusted-intent permission--intent-rule)
  (protect-local! 'security-tainted-sources permission--taint-rule)
  (protect-name! '*group-records* permission--group-records-rule)
  (protect-name! '*mcp-registry* (permission--definitions-rule 'mcp-register!))
  (protect-name! '*chat-presets* (permission--definitions-rule 'preset))
  (protect-name! '*mcp-made* permission--made-rule)
  (protect-paths!
    (append (map (lambda (f) (string-append "^" (regexp-quote (file-realpath f)) "$")) (permission-config-files))
            (list (string-append "^" (regexp-quote (file-realpath (compos-home))) "/groups/[^/]+/group\\.scm$")))))

(after-init 'permission-protect!)

;;; --- the one check, where the tool runs ----------------------------------
;;; llm-tool-call runs every compos tool on every lane: the MCP proxy of an
;;; ACP agent, the tool loop of the direct lane, and the internal model. It
;;; runs permission-run around the tool. A call with no agent behind it is
;;; the person's own, and runs. The check reads an agent's call once:
;;;   reject  the chat shows a row, and the agent reads why.
;;;   ask     the call parks at once. The chat shows a card, the agent
;;;           reads "pending" and goes on, and the person's answer runs
;;;           the call and wakes the agent with its result.
;;;   allow   the call runs. An allow that is not final can go to the
;;;           judge first (security-gate.scm). The judge answers allow or
;;;           ask, never deny.
;;; A tool call inside an agent's eval goes through llm-tool-call too, so
;;; the check reads it as a call of its own. A backend's own tools (its
;;; shell, its file edits) do not reach llm-tool-call: the backend asks
;;; for them, and agent.scm answers with the same permission-check.

(define (permission--clip s n)
  (if (> (string-length s) n) (string-append (substring s 0 n) " ...") s))

(define (permission--call-raw name args)
  "the text the check reads for the call NAME with ARGS: the code of an eval-scheme call, else the arguments as JSON"
  (let ((code (and (equal? name "eval-scheme") (pair? args) (plist-get args 'code))))
    (if (string? code) code (json-encode (or args '())))))

(define (permission-tool-request buf name args)
  "(permission-tool-request BUF NAME ARGS) -- the request of one call of the tool NAME with the plist ARGS, made by the agent of the chat BUF"
  (permission-request 'tool buf name "tool" (permission--call-raw name args)))

;; The calls the person allowed on a card, while they run: (AUTHOR NAME
;; ARGS). permission-approved-run adds one, and takes it out when the call
;; ends.
(define *permission-approved* '())

(define (permission--drop-one x xs)
  (cond ((null? xs) '())
        ((equal? (car xs) x) (cdr xs))
        (else (cons (car xs) (permission--drop-one x (cdr xs))))))

;; The run-time check (permission-shell-command-refusal) reads the final
;; shell commands again as they run. It lets through the payload that the
;; person allowed.
(define (permission--shell-approved args thunk)
  (let ((code (and (pair? args) (plist-get args 'code))))
    (if (and (string? code) (boundp (quote decide-with-shell-approval)))
        (decide-with-shell-approval code thunk)
        (thunk))))

(define (permission-approved-run author name args-json thunk)
  "(permission-approved-run AUTHOR NAME ARGS-JSON THUNK) -- run THUNK, the call NAME with ARGS-JSON of AUTHOR that the person allowed: the check and the run-time shell check let this one call through"
  (let* ((args (json-parse args-json))
         (e (list author name args)))
    (set! *permission-approved* (cons e *permission-approved*))
    (unwind-protect
      (lambda () (permission--shell-approved args thunk))
      (lambda () (set! *permission-approved* (permission--drop-one e *permission-approved*))))))

;; what a card names: the act a rule asks about, and the rule. The tool's
;; name alone is not enough for an answer
(define (permission--card-title buf name raw)
  (let ((hit (permission-decide-all (permission-request-actions name "tool" raw) (permission-context buf))))
    (if (and hit (member (car hit) '(ask deny)))
        (let ((a (caddr hit)))
          (string-append (if (equal? (plist-get a 'kind) 'shell)
                             (string-append "shell: " (permission--clip (or (plist-get a 'text) "") 200))
                             (permission--str (plist-get a 'function)))
                         "  (" (permission-describe-rule (cadr hit)) ")"))
        (string-append name ": " (permission--clip (first-line raw) 200)))))

;; A parked card has an id that a parent chat can answer by. A Task keeps
;; its own copy of a global, so the time makes the id unique there too.
(define permission--park-seq 0)

(define (permission--park-id)
  (set! permission--park-seq (+ permission--park-seq 1))
  (string-append "p" (number->string (monotonic-ms)) "-" (number->string permission--park-seq)))

(define (permission--park! buf name args check)
  "park the call NAME with ARGS of the chat BUF: a card for the person, and pending for the agent"
  (let* ((slug (agent-slug-of buf))
         (raw (permission--call-raw name args))
         (args-json (json-encode (or args '())))
         (title (permission--card-title buf name raw))
         (id (permission--park-id)))
    ;; a secret in the call is the reason for the card: it goes above it
    (when (equal? (plist-get check 'step) 'secret)
      (when (boundp (quote security-gate--log!))
        (security-gate--log! buf 'ask 'secret 0 (string-append name ": " (permission--clip raw 120))
                             (plist-get check 'reason)))
      (permission-warn! buf (string-append "security gate: " (plist-get check 'reason))))
    (mcp-proxy--park! buf (list 'id id 'title title 'name name 'args args-json
                                'author (llm-tool-author) 'raw raw))
    (agent-show-parked! buf title)
    (message (string-append "agent " (or slug buf) " waits for permission: " title))
    (when slug
      (report-errors "ask the parent chat"
        (lambda ()
          (permission-ask-parent! slug (list 'rpc-id id 'title title 'kind "tool" 'raw raw
                                             'editor #t 'parked #t 'call (list name args-json))))))
    (decide-refusal 'pending title)))

(define (permission--agent-author? author)
  (and (string? author) (string-prefix? "agent:" author)))

(define (permission-run name args run)
  "(permission-run NAME ARGS RUN) -- the check of one tool call, where the tool runs: the result of RUN when the call may run, else what the agent reads, a refusal or pending. A call with no agent behind it runs"
  (let ((author (llm-tool-author))
        (buf (llm-tool-buffer)))
    (if (or (not (permission--agent-author? author))
            (member (list author name args) *permission-approved*))
        (run)
        (let* ((_ (when (and buf (boundp (quote security-gate-note-read!)))
                    (security-gate-note-read! buf name (json-encode (or args '())))))
               (req (permission-tool-request buf name args))
               (raw (plist-get req 'raw))
               (check (permission-check req))
               (verdict (plist-get check 'verdict))
               (allowed (lambda () (when buf (permission-allowed! buf)))))
          (cond
            ;; one row in the chat says why; refusals that repeat stop the turn
            ((equal? verdict 'reject)
             (when buf
               (permission-refused! buf (string-append name ": " (permission--clip (first-line raw) 120))
                                    (plist-get check 'reason)))
             (or (plist-get check 'reply)
                 (string-append "refused: " (plist-get check 'reason)
                                ". Do not try another way to do the same act. Ask the user what to do instead.")))
            ((and (equal? verdict 'ask) buf) (permission--park! buf name args check))
            ;; an agent with no chat, such as an MCP client of its own: an
            ;; ask has nobody to answer it, and the honest answer is no
            ((equal? verdict 'ask)
             (string-append "refused: " (plist-get check 'reason)
                            ". No chat shows this call, so nobody can allow it. Ask the user to run it."))
            ;; the person settled it: no model reads it
            ((permission-final? check)
             (allowed)
             (with-agent-principal author (lambda () (permission--shell-approved args run))))
            (else
             (let* ((res (and (permission-judge-runs? check buf name "tool" raw)
                              (security-gate-judge buf name "tool" raw)))
                    (out (permission-judge-verdict check res)))
               (cond ((not (equal? (car out) 'ask)) (allowed) (with-agent-principal author run))
                     ;; a model never refuses: its doubt becomes a card with its reason
                     (buf (permission-warn! buf (string-append "security gate: " (cadr out)))
                          (permission--park! buf name args check))
                     (else (string-append "refused: " (cadr out)
                                          ". No chat shows this call, so nobody can allow it. Ask the user to run it."))))))))))

(public! 'permission-run
  "(permission-run NAME ARGS RUN) -- the check of one tool call where the tool runs: run it, park it for the person, or refuse it")
(public! 'permission-shell-command-refusal
  "(permission-shell-command-refusal CMD CHAT) -- the refusal of the final shell command CMD of an agent's eval in the chat CHAT, or #f: an ask or deny word refuses it unless the person allowed the call")
(catalog-meta! 'function "permission-shell-command-refusal" 'effects '(read))
(public! 'permission-tool-request
  "(permission-tool-request BUF NAME ARGS) -- the request of one tool call of the agent of the chat BUF, for permission-check")
(catalog-meta! 'function "permission-tool-request" 'effects '(pure))
(public! 'permission-approved-run
  "(permission-approved-run AUTHOR NAME ARGS-JSON THUNK) -- run THUNK, a call the person allowed on a card, through the check")
(catalog-meta! 'function "permission-run" 'effects '(write execute))
(catalog-meta! 'function "permission-approved-run" 'effects '(write execute))

(defcustom 'permission-timeout-ms 120000
  "Auto-deny an unanswered permission after this long, in chats no window shows."
  'group 'chat 'type 'integer)

(define (agent-arm-permission-deadline! slug)
  (unless (window-showing (agent-buf slug))
    (agent-permission-deadline! slug permission-timeout-ms)))

;; "dontAsk" is not an auto mode. Its own description is "Don't prompt for
;; permissions, deny if not pre-approved" - a session in that mode refuses
;; every tool compos has not pre-allowed, and never asks, so an auto chat
;; became a chat that could not read a file. Auto must pick a mode that
;; PERMITS. acceptEdits comes first: it silences the edit round-trips and
;; still routes everything else through permit?, so the deny-list
;; and the profile keep working. bypassPermissions is the fallback for a
;; backend with no acceptEdits, and it takes compos out of the loop.
(define *permission-auto-modes* '("acceptEdits" "bypassPermissions"))

(define *permission-ask-modes* '("default"))

(define (agent--pick-mode buf wanted)
  (let ((avail (map car (or (buffer-local-value 'agent-modes buf) '()))))
    (let loop ((ws wanted))
      (cond ((null? ws) #f)
            ((member (car ws) avail) (car ws))
            (else (loop (cdr ws)))))))

(define (agent-sync-permission-mode! slug)
  (let* ((buf (agent-buf slug))
         (cur (buffer-local-value 'agent-mode buf))
         (auto? (equal? (chat-permission-mode buf) 'auto))
         (want (cond (auto? (agent--pick-mode buf *permission-auto-modes*))
                     ((member cur *permission-auto-modes*)
                      (agent--pick-mode buf *permission-ask-modes*))
                     (else #f))))
    (when (and want (not (equal? want cur)))
      (when (llm-session-set-mode! slug want)
        (buffer-set-local! buf 'agent-mode want)))))

;; the session that can answer right now, or #f
(define (agent-mode--live buf)
  (let ((slug (buffer-local-value 'agent-slug buf)))
    (and slug (not (equal? (agent-status slug) 'dead)) slug)))

;; The ACP session's OWN mode. The backend owns the list and the answer:
;; it can refuse, and a refusal must not leave the local claiming it took.
;; With no session to ask — a chat that has not attached, or one still
;; restarting after a backend switch — the choice PARKS, and
;; agent-mode-take-pending! applies it as soon as the session names its
;; modes. Choosing a mode never waits on a running agent.
(define (agent-mode--park! buf mode)
  (buffer-set-local! buf 'agent-mode-wanted mode)
  (buffer-set-local! buf 'agent-mode mode)
  (agent-update-modeline! buf)
  mode)

(define (agent-mode-set! buf mode)
  (let ((slug (agent-mode--live buf)))
    (cond ((not slug) (agent-mode--park! buf mode))
          ((llm-session-set-mode! slug mode)
           (buffer-set-local! buf 'agent-mode-wanted #f)
           (buffer-set-local! buf 'agent-mode mode)
           (agent-update-modeline! buf)
           mode)
          ;; a session that has not named its modes yet is still starting:
          ;; that is a wait, not a refusal
          ((not (pair? (buffer-local-value 'agent-modes buf)))
           (agent-mode--park! buf mode))
          (else #f))))

;; called when a session first names its modes: an explicit choice made
;; before it existed wins over the stance sync, and a mode this backend
;; does not have is dropped rather than kept forever
(define (agent-mode-take-pending! buf)
  (let ((want (buffer-local-value 'agent-mode-wanted buf))
        (avail (map car (or (buffer-local-value 'agent-modes buf) '()))))
    (and want
         (begin
           (buffer-set-local! buf 'agent-mode-wanted #f)
           (and (member want avail) (agent-mode-set! buf want))))))

;; (NAME DESCRIPTION) per mode. The running session's own list when it has
;; one, otherwise the list this connector was last seen offering — so the
;; menu can name a mode for a chat whose session is not up.
(define (agent-mode-options buf)
  (map (lambda (m) (list (car m) (or (nth 2 m) "")))
       (chat-mode-options buf (buffer-local-value 'agent-connector buf))))

(define-command "agent-set-mode" "Switch the agent session's mode (plan, acceptEdits, ...)"
  (lambda ()
    (let* ((buf (current-buffer))
           (modes (agent-mode-options buf)))
      (cond ((not (buffer-local-value 'agent-connector buf)) (message "not an agent chat"))
            ((null? modes) (message "this backend has no session modes"))
            (else
              (minibuffer-read
                (string-append "Mode (now " (or (buffer-local-value 'agent-mode buf) "?") "): ")
                (agent-mode-options buf)
                (lambda (m)
                  (unless (equal? (string-trim m) "")
                    (if (agent-mode-set! buf m)
                        (message (string-append "agent mode: " m))
                        (message "the agent refused that mode"))))))))))

;; What each stance means, in one place: the message after a change and
;; the annotation beside a choice say the same thing.
(define (chat-permission-mode-note mode)
  (cond ((equal? mode 'ask) "every tool call asks")
        ((equal? mode 'approve) "only irreversible acts ask")
        (else "the agent stops asking too; the deny-list still holds")))

(define *permission-modes* '(approve auto ask))

;; The whole policy on one page: what asks, what runs, what is refused,
;; and which C-c b key moves each part. The dialog can only hold three
;; labels; this is the rest of the answer to "am I seeing everything?"
(define (permission-policy-report buf)
  (let ((stance (chat-permission-mode buf))
        (rules (permission-config-rules (permission-context buf))))
    (string-append
      "Permissions — " buf "\n\n"
      "asks (C-c b k): " (symbol->string stance)
      " — " (chat-permission-mode-note stance) "\n"
      "agent mode (C-c b a): "
      (let ((m (buffer-local-value 'agent-mode buf)))
        (if (or (not m) (equal? m "")) "none" m))
      " — the backend's own mode, read live from the session\n"
      "file tools (C-c b f): " agent-filesystem-tools
      " — deny routes the agent's edits through buffers instead\n"
      "shell, the backend's and an eval's: "
      (if (equal? stance 'auto) "runs without asking" "asks first, unless a word settles it") "\n"
      "editor commands: catalogued effects decide — pure and read run, "
      "destroy and spend ask\n"
      ;; the words and the rules that hold here: state the person made, so
      ;; the page that explains the check has to name it
      "\nyour words and rules here, whatever the stance (M-x permissions changes them):\n"
      (apply string-append
        (map (lambda (r) (string-append "  " (permission-describe-rule r) "  (" (permission--str (plist-get r 'by)) ")\n"))
             rules))
      (if decide-allow-git "\ngit runs without asking (decide-allow-git)\n" ""))))

;; the stances from the narrowest to the widest
(define *permission-stances* '(ask approve auto))

(define (permission--wider-stance? new old)
  "#t when the stance NEW asks less than OLD; a stance this list does not name is the widest"
  (< (length (or (member new *permission-stances*) '()))
     (length (or (member old *permission-stances*) '()))))

;; The stance, set outright. Cycling it and applying a bundle take the same
;; road: the local, then the live agent, then the modeline.
(define (chat-permission-mode-set! buf mode)
  ;; an agent's call makes a chat ask more, never less (permission--stance-rule)
  (buffer-set-local! buf 'chat-permission-mode mode)
  (when (boundp (quote workspace-llm-defaults-note!))
    (workspace-llm-defaults-note! buf))
  ;; a live agent hears about it immediately, not at the next reconnect
  (let ((slug (buffer-local-value 'agent-slug buf)))
    (when (and slug (not (equal? (agent-status slug) 'dead)))
      (agent-sync-permission-mode! slug)))
  (agent-update-modeline! buf)
  mode)

(define-command "chat-set-permission-mode" "Cycle this chat's permission mode"
  (lambda ()
    (let* ((buf (current-buffer))
           (m (chat-permission-mode buf))
           (next (cond ((equal? m 'approve) 'auto)
                       ((equal? m 'auto) 'ask)
                       (else 'approve))))
      (chat-permission-mode-set! buf next)
      (message
        (string-append "permissions: " (symbol->string next)
                       " — " (chat-permission-mode-note next)))))
  'modes '(chat-mode))

(define (agent-perm-option options exact prefix)
  (let loop ((os options) (by-prefix #f))
    (cond ((null? os) by-prefix)
          ((equal? (nth 2 (car os)) exact) (car os))
          ((and (not by-prefix) (string-prefix? prefix (nth 2 (car os))))
           (loop (cdr os) (car os)))
          (else (loop (cdr os) by-prefix)))))

;; QUIET: the caller writes its own row, as the policy's refusal does.
(define (agent-answer-permission! slug exact prefix &optional quiet)
  (let ((info (agent-info slug)))
    (let ((perm (and info (plist-get info 'permission))))
      (cond
        ;; a card the agent waits on comes first; a parked card waits for
        ;; the person while the agent goes on (mcp-proxy-answer-parked!)
        ((and (not perm) info (boundp (quote mcp-proxy-answer-parked!))
              (pair? (mcp-proxy-parked (agent-buf slug))))
         (mcp-proxy-answer-parked! slug
           (cond ((string-prefix? "reject" prefix) 'deny)
                 ((equal? exact "allow_always") 'always)
                 (else 'allow))))
        ((not perm)
          (message "no pending permission"))
        (else
          (let ((opt (agent-perm-option (plist-get perm 'options) exact prefix)))
            (agent-permission-respond! slug (plist-get perm 'rpc-id)
              (if opt (car opt) #f))
            (when (boundp 'questions-permission-changed!)
              (questions-permission-changed! (agent-buf slug)))
            (when (and (string-prefix? "reject" prefix) (not quiet))
              (let ((start (agent-render! slug
                             (string-append "permission denied: "
                                            (plist-get perm 'title) "\n")
                             "agent-meta")))
                (agent-block-push! (agent-buf slug) start
                  (agent-mark slug) "meta" '())))))))))

;;; A parent chat answers for a child it spawned. It may allow, once, only a
;;; call its own policy would run unasked, so a child is no way around the
;;; user's rules. A child an outsider's words woke waits for the user. The
;;; card stays in the child, and the first answer wins.
(define (permission--ask-record slug rpc)
  (let ((buf (agent-buf slug)))
    (and buf (buffer-exists? buf)
         (find (lambda (r) (equal? (plist-get r 'rpc-id) rpc))
               (or (buffer-local-value 'permission-asks buf) '())))))

(define (permission-parent-allows? slug ask)
  "#t when the parent of the chat SLUG would run the request ASK itself without asking"
  (let* ((child (agent-buf slug))
         (parent (subagent-parent slug))
         (pbuf (and parent (agent-info parent) (subagent-live-buffer parent)))
         (title (plist-get ask 'title))
         (kind (plist-get ask 'kind))
         (raw (plist-get ask 'raw))
         (call (plist-get ask 'call)))
    (and pbuf child
         (if (plist-get ask 'editor)
             (and call (mcp-proxy-would-run? parent (car call) (cadr call)))
             ;; the child's request, judged under the parent's chat. A
             ;; notify rule tells the user, so the parent does not answer it
             (let* ((c (permission-look (permission-request 'acp pbuf title kind raw)))
                    (rule (plist-get c 'rule)))
               (and (member (plist-get c 'verdict) '(allow allow-always))
                    (not (and (pair? rule) (member (plist-get rule 'gives) '(notify judge))))
                    #t))))))

(define (permission-ask-parent! slug e)
  "keep the request E of the chat SLUG, and wake the parent that may answer it"
  (let* ((buf (agent-buf slug))
         (rpc (plist-get e 'rpc-id))
         (raw (or (plist-get e 'raw) ""))
         ;; a parked call carries its tool and arguments (permission-run)
         (ask (list 'rpc-id rpc 'title (plist-get e 'title) 'kind (or (plist-get e 'kind) "")
                    'raw raw 'editor (and (plist-get e 'editor) #t)
                    'parked (and (plist-get e 'parked) #t) 'call (plist-get e 'call)))
         (old (or (buffer-local-value 'permission-asks buf) '())))
    (desktop-skip! buf 'permission-asks)
    (buffer-set-local! buf 'permission-asks
      (cons ask (if (> (length old) 9) (list-head old 9) old)))
    (when (permission-parent-allows? slug ask)
      (agent-wake! (subagent-live-buffer (subagent-parent slug)) "agent"
        (string-append
          "your child chat " buf " needs permission: " (plist-get ask 'title)
          "\nThe call: " (if (plist-get ask 'call)
                             (string-append (car (plist-get ask 'call)) " " (cadr (plist-get ask 'call)))
                             raw)
          "\nAllow it once only if it belongs to the work you gave the child: "
          "(child-permission-answer! " (value->string slug) " " (value->string rpc) " 'allow)"
          "\nOr refuse it: the same call with 'deny. The user can answer first.")))))

(define (child-permission-answer! child rpc answer)
  "(child-permission-answer! CHILD RPC-ID 'allow|'deny) — a parent chat answers, once, the permission request of a chat it spawned; it may allow only a call it could run itself without asking"
  (let* ((caller (subagent-spawner))
         (slug (subagent-slug child))
         (info (and slug (agent-info slug)))
         (perm (and info (plist-get info 'permission)))
         (ask (and slug (permission--ask-record slug rpc)))
         (allow? (equal? answer 'allow)))
    (cond ((not (member answer '(allow deny)))
           (error "child-permission-answer!: the answer is 'allow or 'deny"))
          ((not (and caller (equal? (subagent-parent slug) caller)))
           (error "child-permission-answer!: only the chat that spawned this one answers for it"))
          ((not (and ask (if (plist-get ask 'parked)
                             (find (lambda (p) (equal? (plist-get p 'id) rpc)) (mcp-proxy-parked (agent-buf slug)))
                             (and perm (equal? (plist-get perm 'rpc-id) rpc)))))
           (error "child-permission-answer!: that request does not wait now"))
          ((and allow? (not (permission-parent-allows? slug ask)))
           (error "child-permission-answer!: you would have to ask for this call yourself, so the user answers it")))
    (let* ((want (if allow? "allow_once" "reject_once"))
           (opt (and perm (find (lambda (o) (equal? (nth 2 o) want)) (plist-get perm 'options))))
           (buf (agent-buf slug)))
      (if (plist-get ask 'parked)
          ;; a parked call runs once, and its result wakes the child
          (mcp-proxy-answer-parked! slug answer rpc)
          (begin
            ;; no once option: allowing would grant more than one call
            (when (and allow? (not opt))
              (error "child-permission-answer!: this request cannot be allowed once, so the user answers it"))
            (agent-permission-respond! slug rpc (if opt (car opt) #f))))
      (let ((start (agent-render! slug
                     (string-append (if allow? "allowed once" "denied") " by the parent chat: "
                                    (plist-get ask 'title) "\n")
                     "agent-meta")))
        (agent-block-push! buf start (agent-mark slug) "meta" '()))
      answer)))

(public! 'child-permission-answer!
  "(child-permission-answer! CHILD RPC-ID 'allow|'deny) — a parent chat answers, once, the permission request of a chat it spawned; it may allow only a call it could run itself without asking")
(catalog-meta! 'function "child-permission-answer!" 'domain 'chat 'effects '(write))

(define-command "agent-permission-allow" "Allow the pending permission request once"
  (lambda () (agent-answer-permission! (agent-slug-of (current-buffer))
                                       "allow_once" "allow"))
  'modes '(chat-mode))

;; A card's Always answer becomes a rule at the scope the user picked, in
;; the store of that scope (permission-rule-add!): a word of custom.scm,
;; of the group's group.scm, or a rule the chat keeps. The rule takes the
;; selector of the rule that asked, so the narrower scope wins over it; a
;; call no rule asked for gets a rule for its own function. An editor card (the MCP proxy) writes
;; its rule where the call waits, in mcp-proxy--grant!, which has the call's
;; arguments; a backend's card keeps none, so its rule is written here from
;; what agent.scm recorded.
(define (permission-request-actions title kind raw)
  "the actions of one permission request: each Scheme call and shell command of an eval-scheme payload, none for a read-only eval, else the tool itself. Only a shell command carries text, so a pattern rule reads shell commands and never a word in a query or a string"
  (let ((name (permission-tool-name title raw)))
    (cond ((and (member name *permission-read-eval-tools*) (not (equal? kind "execute"))) '())
          ((and (member name *permission-eval-tools*) (not (equal? kind "execute"))
                (boundp (quote mcp-proxy--code-actions)))
           (mcp-proxy--code-actions (permission-eval-code raw)))
          (else (permission--tool-request-actions title kind raw)))))

(define (permission--tool-request-actions title kind raw)
  (if (equal? kind "execute")
      ;; one action per command of the line: the verb names the rule a
      ;; card writes, and a word or a pattern reads each command. With no
      ;; JSON input, the title and the raw text are the line
      (permission-shell-actions (if (permission--raw-json raw)
                                    (permission-command-text title raw)
                                    (string-trim (string-append (or title "") " " (or raw "")))))
      (let ((shell (permission-shell-text title kind raw)))
        (cons (permission-tool-action title #f)
              (if shell (permission-shell-actions shell) '())))))

(define (permission-group-allow! g entry)
  "move ENTRY into the 'allow of the group G's group.scm, and out of its 'judge, 'ask and 'deny; answers #t when the file holds it"
  (and (permission-config-word! g entry 'allow) #t))

(define (permission-grant-for! buf actions scope)
  "write the rule a card's Always answer gives ACTIONS in chat BUF at SCOPE: everywhere, group, chat, task, or (turns N), a pass for this chat and N turns, this one included. Answers its id, or #f"
  (when (and (or (equal? scope 'chat) (pair? scope)) (not (buffer-local-value 'chat-id buf)) (boundp (quote chat-stable-id!)))
    (chat-stable-id! buf))
  (let* ((ctx (permission-context buf))
         (pass (and (pair? scope) (plist-get ctx 'chat) (permission-pass-expires (plist-get ctx 'chat) (cadr scope))))
         (sc (permission-scope-of ctx (if (pair? scope) 'chat scope)))
         (hit (permission-decide-all actions ctx))
         ;; no rule asked: a lone call gets a rule for its function; an eval
         ;; payload's many calls name nothing worth a rule
         (sel (if (and hit (member (car hit) '(ask deny)))
                  (plist-get (cadr hit) 'selector)
                  (and (pair? actions) (null? (cdr actions))
                       (permission-grant-selector (car actions) 'function))))
         (id (and sc sel
                  (ignore-errors
                    (lambda () (permission-rule-add! sel sc 'allow "card"
                                                     (if pass "a pass given on a card" "answered Always on a card")
                                                     pass buf))))))
    (message (cond (id (string-append "allowed: " (permission-describe-rule (list 'selector sel 'scope sc 'gives 'allow))))
                   ((not sc) "no such scope here: allowed once")
                   (else "the store did not take the rule: allowed once")))
    id))

(define (permission--answer-always! scope)
  (let* ((buf (current-buffer))
         (slug (agent-slug-of buf))
         (info (and slug (agent-info slug)))
         (pending (and info (plist-get info 'permission)))
         (asked (buffer-local-value 'permission-asked buf)))
    (buffer-set-local! buf 'permission-grant-scope scope)
    (when (and pending asked (not (buffer-local-value 'permission-asked-editor buf)))
      (buffer-set-local! buf 'permission-grant-scope #f)
      (permission-grant-for! buf (permission-request-actions (car asked) (cadr asked) (nth 2 asked)) scope))
    (agent-answer-permission! slug "allow_always" "allow")))

(define-command "agent-permission-always" "Allow this kind of call in this group from now on"
  (lambda () (permission--answer-always! 'group))
  'modes '(chat-mode))

;; The card's other scopes: the chat's open task (the rule ends with the
;; task), this chat alone, or every chat.
(define-command "agent-permission-for-task" "Allow this kind of call until this chat's task is done"
  (lambda ()
    (if (mcp-proxy--chat-task (current-buffer))
        (permission--answer-always! 'task)
        (message "this chat works no open task: use Allow or Always")))
  'modes '(chat-mode))

(define-command "agent-permission-turn" "Allow this kind of call until this turn ends"
  (lambda () (permission--answer-always! '(turns 1)))
  'modes '(chat-mode))

(define-command "agent-permission-3-turns" "Allow this kind of call for this turn and the next two"
  (lambda () (permission--answer-always! '(turns 3)))
  'modes '(chat-mode))

;; chat-trust! and agent-permission-trust-chat are retired; security-gate.scm
;; replaces binary chat trust with an always-on paranoid gate.

(define-command "agent-permission-chat" "Allow this kind of call in this chat from now on"
  (lambda () (permission--answer-always! 'chat))
  'modes '(chat-mode))

(define-command "agent-permission-everywhere" "Allow this kind of call in every chat from now on"
  (lambda () (permission--answer-always! 'everywhere))
  'modes '(chat-mode))

(define-command "agent-permission-deny" "Deny the pending permission request"
  (lambda () (agent-answer-permission! (agent-slug-of (current-buffer))
                                       "reject_once" "reject"))
  'modes '(chat-mode))
