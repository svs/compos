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

(define (permission-signature title kind raw)
  (string-downcase
    (if (equal? kind "execute")
        (permission-verb (permission-command-text title raw))
        (string-trim (string-append (or kind "") " " (or title ""))))))

(define (permission-always-rules buf)
  (or (and buf (buffer-exists? buf) (buffer-local-value 'permission-always-rules buf))
      '()))

(define (permission-always-allow! buf sig)
  (when (and buf (buffer-exists? buf) (not (equal? sig "")))
    (buffer-set-local! buf 'permission-always-rules
      (cons sig (remove (lambda (s) (equal? s sig))
                        (permission-always-rules buf)))))
  sig)

(define (permission-always-allowed? buf title kind raw)
  ;; ask mode says every tool call asks, and it means it: a standing rule
  ;; does not survive the user turning the stance back up.
  (and buf
       (not (equal? (chat-permission-mode buf) 'ask))
       (member (permission-signature title kind raw)
               (permission-always-rules buf))
       #t))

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

;; A turn that an outsider's words started may not send unasked. It holds
;; text that nobody the user trusts wrote, and the editor holds the user's
;; data, so a send in that turn waits for the user, whatever the stance:
;; untrusted input, private data and a way out never meet without a
;; person (the "Rule of Two"). The mark is the well-known untrusted? local
;; at #t (docs/07. AGENTS.md); agent-note-turn-source!
;; (agent-session.scm) sets it, and so may a security package. A read and
;; a local write still run.
(define *permission-send-effects* '("external" "spend" "destroy" "unknown" "execute"))

;; Binary chat trust (untrusted? / chat-trusted?) is retired; security-gate.scm
;; enforces an always-on paranoid posture on every turn instead.

(define (permission-send-effects? fx)
  (and (pair? fx)
       (pair? (filter (lambda (f) (member f *permission-send-effects*)) fx))))

(define (permission-may-send? title kind raw)
  "#t when the call can send, spend or destroy: a shell line, an eval-scheme payload that runs a shell command, calls a function with such an effect or does not read, a tool or command with such an effect or none on record"
  (let ((title (permission-tool-name title raw)))
  (cond ;; eval-scheme-read refuses any code that writes, so it never sends
        ((member title *permission-read-eval-tools*) #f)
        ((member title *permission-eval-tools*)
         (let* ((code (permission-eval-code raw))
                (forms (and code (ignore-errors (lambda () (scheme-read code))))))
           (or (not (pair? forms))
               (not (boundp (quote mcp-proxy--calls)))
               (pair? (mcp-proxy--shell-commands forms))
               (pair? (filter (lambda (name)
                                (let ((e (catalog-entry 'function name)))
                                  (and e (permission-send-effects? (plist-get e 'effects)))))
                              (mcp-proxy--calls forms))))))
        ((equal? kind "execute") #t)
        ((equal? kind "tool")
         (let ((fx (permission-tool-effects title)))
           (or (not fx) (permission-send-effects? fx))))
        ((equal? kind "command")
         (let ((e (catalog-entry 'command title)))
           (or (not e) (permission-send-effects? (plist-get e 'effects)))))
        ;; the adapter's own kinds: delete destroys, fetch goes out, and
        ;; other says nothing of what it does
        (else (and (member kind '("delete" "fetch" "other")) #t)))))

;;; --- an MCP server that the chat holds allows all of its tools -------------
;;; The person turns a server on for a chat with a preset; an agent cannot
;;; (mcp.scm refuses it). Every tool of a held server then runs, on every
;;; lane and in every stance but ask. No title pattern, effect guess,
;;; secret scan or model reads the call. Only a rule that names the tool or
;;; the server in M-x permissions stops it, and the person writes that rule.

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

(define (permission-group-servers buf)
  "the MCP servers the group of the chat BUF gives its agents, by name: its 'mcp-servers in group.scm"
  (let* ((g (and (string? buf) (buffer-exists? buf) (buffer-group buf)))
         (v (and g (boundp (quote group-setting)) (group-setting g 'mcp-servers))))
    (map (lambda (x) (if (symbol? x) (symbol->string x) x))
         (cond ((string? v) (list v)) ((pair? v) v) (else '())))))

(define (permission-mcp-held? buf server)
  "#t when the chat BUF holds the MCP server SERVER: through one of its presets, or because its group gives the server in 'mcp-servers"
  (let ((s (if (symbol? server) server (string->symbol server))))
    (and (string? buf) (buffer-exists? buf)
         (not (equal? s 'compos))
         (or (and (boundp (quote chat-active-servers)) (member s (chat-active-servers buf)))
             (member (symbol->string s) (permission-group-servers buf)))
         #t)))

(define (permission-mcp-held-call buf title raw)
  "(SERVER TOOL) when the request calls a tool of an MCP server that the chat BUF holds, else #f"
  (let ((call (permission-mcp-call title raw)))
    (and call (permission-mcp-held? buf (car call)) call)))

(define (permission-mcp-action server tool)
  "the action of calling TOOL of the MCP server SERVER: a rule names it by function mcp__SERVER__TOOL or by package SERVER"
  (list 'kind 'tool 'function (string-append "mcp__" server "__" tool)
        'package server 'domain "mcp" 'effects '("external") 'text #f))

(define (permission--names-call? r)
  "#t when the rule R names a call outright, by function, by package or by a word"
  (let ((sel (or (plist-get r 'selector) '())))
    (and (or (plist-get sel 'function) (plist-get sel 'package) (plist-get sel 'word)) #t)))

(define (permission-mcp-decision buf call &optional look)
  "(VERDICT REASON RULE) for the call (SERVER TOOL) of a server the chat BUF holds: a rule that names the tool or the server decides; else ask in the ask stance and allow-always in the others. LOOK: a notify rule writes no line"
  (let* ((action (permission-mcp-action (car call) (cadr call)))
         (hits (filter permission--names-call? (permission-explain action (permission-context buf))))
         (rule (and (pair? hits) (car hits)))
         (gives (and rule (plist-get rule 'gives)))
         (why (if rule
                  (string-append "rule: " (permission-describe-rule rule))
                  (string-append "the chat holds the MCP server " (car call)))))
    (cond ((equal? gives 'deny) (list 'reject why rule))
          ((equal? gives 'ask) (list 'ask why rule))
          ((equal? (chat-permission-mode buf) 'ask)
           (list 'ask (string-append why "; the ask stance asks for every call") rule))
          (else (when (and (equal? gives 'notify) (not look)) (permission-notify! buf rule action))
                (list 'allow-always why rule)))))

(define (permission-mcp-verdict buf call)
  "the verdict of permission-mcp-decision: allow-always, ask or reject"
  (car (permission-mcp-decision buf call)))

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
  "(permission-request LANE BUF TITLE KIND RAW [ACTIONS]) -- the request record that permission-check reads. LANE is acp (a backend asks before it calls a tool), proxy (mcp-proxy-call), direct (the direct lane's gate), inline (an M-o session) or any. ACTIONS, when given, are the actions the rules judge in place of the request's own"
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

;; a tool of an MCP server the chat holds: no step after this one reads it
;; A backend asks before it calls a tool that the editor serves, and then
;; the call reaches mcp-proxy-call, which judges it with its arguments.
;; The request passes, so one call gets one verdict and at most one card.
(define (permission-step-served req)
  (and (equal? (plist-get req 'lane) 'acp)
       (let ((call (permission-served-call (plist-get req 'title) (plist-get req 'raw))))
         (and call
              (list 'allow-always
                    (string-append "the editor serves " (car call) " " (cadr call)
                                   ", and the proxy judges the call with its arguments"))))))

;; a tool of an MCP server the chat holds: no step after this one reads it.
;; The proxy names a tool of a server of tool-server! by its own name.
(define (permission-step-held req)
  (let* ((buf (plist-get req 'buf))
         (call (if (and (equal? (plist-get req 'lane) 'proxy) (boundp (quote mcp-proxy--held-call)))
                   (mcp-proxy--held-call buf (plist-get req 'title))
                   (permission-mcp-held-call buf (plist-get req 'title) (plist-get req 'raw)))))
    (and call (permission-mcp-decision buf call (plist-get req 'look)))))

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

(define (permission--grant-actions req)
  "the actions of the request REQ as the person's words read them; a backend's call of an MCP tool is a tool of its server"
  (let ((given (plist-get req 'actions))
        (call (permission-mcp-call (plist-get req 'title) (plist-get req 'raw))))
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
                (why (string-append "rule: " (permission-describe-rule rule))))
           (cond ((equal? gives 'deny) (list 'reject why rule))
                 ((equal? gives 'ask) (list 'ask why rule))
                 (open #f)
                 ((equal? (chat-permission-mode buf) 'ask)
                  (list 'ask (string-append why "; the ask stance asks for every call") rule))
                 (else (when (and (equal? gives 'notify) (not (plist-get req 'look)))
                         (permission-notify! buf rule (cadr best)))
                       (list 'allow-always why rule)))))))

(define (permission-final? check)
  "#t when the person settled CHECK, so no model reads the call: an allow of a word or a rule that names the call, a server the chat holds, or a call the editor serves (the proxy reads it). A judge rule is not final"
  (and (member (plist-get check 'verdict) '(allow allow-always))
       (member (plist-get check 'step) '(served grants held))
       (not (equal? (plist-get (plist-get check 'rule) 'gives) 'judge))
       #t))

;; The shell policy (decide-shell-policy in decide.scm) gives each kind of
;; shell command in an eval-scheme payload allow, ask or refuse. A refuse
;; holds whatever a rule allows; an ask yields to a rule that allows.
(define (permission--eval-code req)
  "the code of an eval-scheme request, or #f"
  (and (member (permission-tool-name (plist-get req 'title) (plist-get req 'raw)) *permission-eval-tools*)
       (let ((code (permission-eval-code (plist-get req 'raw))))
         (and (string? code) code))))

(define (permission--shell-rule req)
  "(KIND allow|ask|refuse) for the shell commands of an eval-scheme request, or #f"
  (let ((code (permission--eval-code req)))
    (and code (boundp (quote decide-shell-calls?)) decide-shell-gate
         (decide-shell-calls? code)
         (let ((kind (decide--shell-kind-seen code)))
           (and kind (decide--shell-rule kind (permission-context (plist-get req 'buf))))))))

(define (permission-step-shell-refuse req)
  (let ((rule (permission--shell-rule req)))
    (and rule (equal? (cadr rule) 'refuse)
         (list 'reject (string-append "the shell policy refuses a " (symbol->string (car rule)) " command")
               #f (decide-refusal (car rule))))))

(define (permission-step-shell-ask req)
  (let ((rule (permission--shell-rule req)))
    (and rule (equal? (cadr rule) 'ask)
         (list 'ask (string-append "the shell policy asks before a " (symbol->string (car rule)) " command")))))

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

;; a shell command is the irreversible act the approve stance promises to
;; show: the card decides. Only the auto stance runs it unasked, and the
;; rules above still stop it even then.
(define (permission-step-shell req)
  (and (equal? (plist-get req 'kind) "execute")
       (if (equal? (chat-permission-mode (plist-get req 'buf)) 'auto)
           (list 'allow-always "the auto stance runs a shell command")
           (list 'ask (string-append "a shell command asks in the "
                                     (symbol->string (chat-permission-mode (plist-get req 'buf)))
                                     " stance")))))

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
        (list 'shell-refuse (lambda (r) (permission-step-shell-refuse r)))
        (list 'held (lambda (r) (permission-step-held r)))
        (list 'secret (lambda (r) (permission-step-secret r)))
        (list 'rules (lambda (r) (permission-step-rules r)))
        (list 'shell-ask (lambda (r) (permission-step-shell-ask r)))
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
(public! 'permission-check
  "(permission-check REQUEST) -> (verdict V step S reason TEXT rule R lane L trace ((STEP RESULT) ...)): the one permission decision, with the step that gave it")
(public! 'permission-request
  "(permission-request LANE BUF TITLE KIND RAW [ACTIONS]) -- the request record that permission-check reads")
(public! 'permission-look
  "(permission-look REQUEST) -- permission-check for a caller that only looks: a notify rule writes no line")
(public! 'permission-direct-policy
  "(permission-direct-policy SLUG NAME KIND RAW) -- the stock policy of the direct lane: permission-check of one tool call")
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

(public! 'permission-signature
  "(permission-signature TITLE KIND RAW) — the verb an Always answer is remembered by")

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
  "(permission-mcp-held? BUF SERVER) -- #t when the chat BUF holds the MCP server SERVER through one of its presets")
(public! 'permission-mcp-held-call
  "(permission-mcp-held-call BUF TITLE RAW) -- (SERVER TOOL) when the request calls a tool of a server the chat BUF holds, else #f")
(public! 'permission-mcp-decision
  "(permission-mcp-decision BUF (SERVER TOOL)) -- (VERDICT REASON RULE) for a tool of a server the chat BUF holds")
(public! 'permission-mcp-verdict
  "(permission-mcp-verdict BUF (SERVER TOOL)) -- allow-always, ask or reject for a tool of a server the chat BUF holds")
(public! 'permission-mcp-action
  "(permission-mcp-action SERVER TOOL) -- the rule-engine action of one MCP tool call: function mcp__SERVER__TOOL, package SERVER")
(catalog-meta! 'function "permission-mcp-action" 'effects '(pure))
;; a notify rule writes a line to the chat
(catalog-meta! 'function "permission-mcp-verdict" 'effects '(write))
(catalog-meta! 'function "permission-mcp-decision" 'effects '(write))
(public! 'permission-shell-text
  "(permission-shell-text TITLE KIND RAW) -- the shell text checked by the deny-list")

(effects! '(write))
(public! 'permission-always-rules
  "(permission-always-rules BUF) — the verbs this chat answered Always for")

(catalog-meta! 'function "allow-command-when!" 'domain 'permissions 'effects '(write))

;; The direct lane's policy answers the whole result of permission-check,
;; so the gate (llm-tool-gate) has the reason for its row and its card. The
;; wrapper reads the policy by name, so a reload of it reaches the lane.
(define (permission-direct-policy slug name kind raw)
  "(permission-direct-policy SLUG NAME KIND RAW) -- the stock policy of the direct lane: permission-check of one tool call of the chat SLUG"
  (permission-check (permission-request 'direct (agent-buf slug) name kind raw)))

(llm-session-permission-fn!
  (lambda (slug name kind raw) (permission-direct-policy slug name kind raw)))

(defcustom 'permission-timeout-ms 120000
  "Auto-deny an unanswered permission after this long, in chats no window shows."
  'group 'chat 'type 'integer)

(defcustom 'permission-ask-timeout-ms 30000
  "Park a permission card the editor raised itself, such as the shell gate's ask, when nobody answers it in this long. The agent hears pending and goes on; the card waits for the person, and the answer runs the call and wakes the agent."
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
        (rules (permission-always-rules buf)))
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
      "shell (execute): "
      (if (equal? stance 'auto) "runs without asking" "asks first") "\n"
      "editor commands: catalogued effects decide — pure and read run, "
      "destroy and spend ask\n"
      ;; what "Always" built. A standing rule is state the user made, so
      ;; the page that explains the gate has to name it.
      (if (null? rules)
          ""
          (string-append
            "\nyou answered Always here, so these no longer ask:\n"
            (apply string-append
              (map (lambda (r) (string-append "  " r "\n")) rules))))
      "\nalways stops to ask, whatever the stance:\n"
      (apply string-append
        (map (lambda (p) (string-append "  " p "\n"))
             (filter (lambda (p) (not (and decide-allow-git (decide--git-pattern? p))))
                     *permission-deny-patterns*)))
      (if decide-allow-git "\ngit runs without asking (decide-allow-git)\n" "")
      "\nshell gate: "
      (if decide-shell-gate
          (string-append "on — "
            (string-join (map (lambda (r) (string-append (symbol->string (car r)) " " (symbol->string (cadr r))))
                              decide-shell-policy)
                         ", "))
          "off")
      "\n")))

;; The stance, set outright. Cycling it and applying a bundle take the same
;; road: the local, then the live agent, then the modeline.
(define (chat-permission-mode-set! buf mode)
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
                    (not (and (pair? rule) (equal? (plist-get rule 'gives) 'notify)))
                    #t))))))

(define (permission-ask-ms slug name args-json)
  "how long an editor card in the chat SLUG waits: longer when its parent can answer, which takes a turn"
  (if (ignore-errors
        (lambda () (permission-parent-allows? slug (list 'editor #t 'call (list name args-json)))))
      (max permission-ask-timeout-ms permission-timeout-ms)
      permission-ask-timeout-ms))

(define (permission-ask-parent! slug e)
  "keep the request E of the chat SLUG, and wake the parent that may answer it"
  (let* ((buf (agent-buf slug))
         (rpc (plist-get e 'rpc-id))
         (raw (or (plist-get e 'raw) ""))
         ;; two waiting calls with one text cannot be told apart: the user answers
         (calls (filter (lambda (c) (equal? (car c) raw))
                        (or (buffer-local-value 'permission-proxy-calls buf) '())))
         (ask (list 'rpc-id rpc 'title (plist-get e 'title) 'kind (or (plist-get e 'kind) "")
                    'raw raw 'editor (and (plist-get e 'editor) #t)
                    'call (and (pair? calls) (null? (cdr calls)) (cdr (car calls)))))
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
          ((not (and perm ask (equal? (plist-get perm 'rpc-id) rpc)))
           (error "child-permission-answer!: that request does not wait now"))
          ((and allow? (not (permission-parent-allows? slug ask)))
           (error "child-permission-answer!: you would have to ask for this call yourself, so the user answers it")))
    (let* ((want (if allow? "allow_once" "reject_once"))
           (opt (find (lambda (o) (equal? (nth 2 o) want)) (plist-get perm 'options)))
           (buf (agent-buf slug)))
      ;; no once option: allowing would grant more than one call
      (when (and allow? (not opt))
        (error "child-permission-answer!: this request cannot be allowed once, so the user answers it"))
      (agent-permission-respond! slug rpc (if opt (car opt) #f))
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

;; A card's Always answer becomes a rule of the engine (permission-rules.scm)
;; at the scope the user picked. The rule takes the selector of the rule
;; that asked, so the narrower scope wins over it; a call no rule asked for
;; gets a rule for its own function. An editor card (the MCP proxy) writes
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
                                    (string-trim (string-append (or title "") " " (or raw ""))))
                                #f)
      (let ((shell (permission-shell-text title kind raw)))
        (cons (permission-tool-action title #f)
              (if shell (permission-shell-actions shell #f) '())))))

(define (permission--word-of sel)
  "the entry a person writes in group.scm for the selector SEL: its word, a function it names alone, else SEL itself"
  (let ((f (plist-get sel 'function)))
    (cond ((plist-get sel 'word) (plist-get sel 'word))
          ((and (string? f) (not (string-suffix? "*" f))
                (null? (filter (lambda (k) (not (member k '(kind function)))) (permission--facets sel))))
           f)
          (else sel))))

(define (permission-group-allow! g entry)
  "move ENTRY into the 'allow of the group G's group.scm, and out of its 'ask and 'judge; answers #t when the file holds it"
  (for-each (lambda (key)
              (let ((xs (permission--entries (group-setting g key))))
                (when (member entry xs)
                  (let ((left (filter (lambda (x) (not (equal? x entry))) xs)))
                    (group-config-set! g key (if (null? left) #f left))))))
            '(ask judge))
  (let ((xs (permission--entries (group-setting g 'allow))))
    (or (and (member entry xs) #t)
        (and (group-config-set! g 'allow (append xs (list entry))) #t))))

(define (permission-grant-for! buf actions scope)
  "write the rule a card's Always answer gives ACTIONS in chat BUF at SCOPE; answers its id, or \"group.scm\" for a group, or #f. A group's rule goes into its group.scm as a word. SCOPE (turns N) is a pass: this chat, for N turns, this one included"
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
         (group (and sc sel (equal? scope 'group) (boundp (quote group-config-set!)) (plist-get ctx 'group)))
         (entry (and group (permission--word-of sel)))
         (id (cond (group (and (permission-group-allow! group entry) "group.scm"))
                   ((and sc sel) (ignore-errors
                                   (lambda () (permission-rule-add! sel sc 'allow "card"
                                                                    (if pass "a pass given on a card" "answered Always on a card")
                                                                    #f pass))))
                   (else #f))))
    (message (cond ((and group id) (string-append "group.scm of " (group-name group) " allows "
                                                  (if (string? entry) entry (value->string entry))))
                   (group "group.scm did not take it: allowed once")
                   (id (string-append "rule added: " (permission-describe-rule (permission-rule id))))
                   ((not sc) "no such scope here: allowed once")
                   (else "that rule is locked: allowed once; M-x permissions changes it")))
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
