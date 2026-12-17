;;; permission-rules.scm --- one rule engine decides what an agent may do.
;;;
;;; An agent's request is judged as ACTIONS, one per thing it does:
;;;   (kind K function F package P domain D effects (E ...) text T path P)
;;; K is tool (a backend tool), call (a Scheme call in an eval payload),
;;; shell (a shell command) or command (an M-x command). Effects, domain and
;;; package come from the catalog stamps; a name with no stamp has the
;;; effect unknown until the decision model classifies it.
;;;
;;; A RULE is
;;;   (id ID selector SEL scope SCOPE gives allow|notify|judge|ask|deny by WHO why TEXT)
;;; SEL is a plist of facets, and every facet it names must match:
;;;   kind, effect, domain, package, function (a trailing * matches a
;;;   prefix), text (a regex on the request text), path (a folder), word
;;;   (a name as a person says it: see "words" below).
;;; SCOPE is everywhere, (group G), (chat ID) or (task ID). A task rule
;;; holds while its task is open.
;;;
;;; The most specific matching rule wins; the first difference decides:
;;;   1. the selector's top facet: path > function = text = word >
;;;      package > domain > effect > kind > none. A word that names a
;;;      whole server or package counts as a package.
;;;   2. the reach: how many words of a shell command the rule names, so
;;;      "git push" beats "git"
;;;   3. more facets
;;;   4. a longer path
;;;   5. the narrower scope: task > chat > group > everywhere
;;;   6. the strictest answer: deny > ask > judge > notify > allow
;;; notify runs the call and tells the user it ran. judge runs the call
;;; when the judge finds it in the normal course of the work, else asks.
;;; A request with several actions gets the strictest answer of its actions.
;;;
;;; Words. A person writes what agents may do as words, in group.scm
;;;   (group-defaults! 'allow '("git" "github") 'ask '("git push"))
;;; and for every group in init.scm: (setq! agent-allow '("rg")). A word
;;; names a tool, a Scheme function, an MCP server or package (every tool
;;; of it), a server's tool (github.create_issue), or the first words of a
;;; shell command. An entry that is a list is a selector as it stands:
;;; '(text "git[-_ ]+push"). The config file is the one place that says
;;; them. A card's answer for one chat, its task or a few turns is a rule
;;; that the chat itself keeps (see "a chat's own rules").

(domain! 'permissions)
(effects! '(read))

;;; --- the person's words -------------------------------------------------
;;; Each entry of these lists, and of a group's 'allow, 'judge, 'ask and
;;; 'deny in its group.scm, is one rule. The group's rules hold in its
;;; chats; these hold in every chat.

(defcustom 'agent-allow '("cd" "pwd")
  "Words an agent runs without a card in every group: a tool, a Scheme function, an MCP server or package, a server's tool (github.create_issue), or the first words of a shell command (git status). An allow is final: no stance, effect or judge stops it. A group's 'allow in group.scm adds to these. The default names the shell commands that change nothing, so cd x && git status is settled by an allow of git."
  'group 'agent)

(defcustom 'agent-judge '()
  "Words an agent runs in every group when the judge finds the call in the normal course of the work, else a card asks. A group's 'judge in group.scm adds to these."
  'group 'agent)

;; The acts that cannot be taken back ask by default, in every stance.
;; Each is a pattern on the text of a shell command.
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

(defcustom 'agent-ask
  (append (map (lambda (p) (list 'text p)) *permission-deny-patterns*)
          '((effect "destroy") (effect "spend") "group-config-set!" "customize-save!"))
  "Words that show a card in every group before an agent runs them. A group's 'ask in group.scm adds to these. The default asks before a shell command that cannot be taken back (git push, rm -rf, sendmail), before a call that destroys or spends, and before a call that writes group.scm or custom.scm."
  'group 'agent)

(defcustom 'agent-deny '()
  "Words an agent never runs in any group. A group's 'deny in group.scm adds to these."
  'group 'agent)

(define (permission--entries v)
  (cond ((string? v) (list v)) ((pair? v) v) (else '())))

(define (permission--entry-selector entry)
  "the selector of one entry: a word, or a selector plist as it stands"
  (cond ((string? entry) (and (not (equal? (string-trim entry) "")) (list 'word (string-trim entry))))
        ((symbol? entry) (list 'word (symbol->string entry)))
        ((and (pair? entry) (symbol? (car entry))) entry)
        (else #f)))

(define (permission--entry-text entry)
  (if (string? entry) entry (value->string entry)))

(define (permission--config-rules-of entries gives scope from)
  (filter pair?
    (map (lambda (e)
           (let ((sel (permission--entry-selector e)))
             (and sel
                  ;; the id names the word and its scope, not its answer: c in
                  ;; M-x permissions moves the word and keeps the id
                  (list 'id (string-append "w-" (substring (content-hash (value->string (list sel scope))) 0 10))
                        'selector sel 'scope scope 'gives gives 'by from
                        'why (string-append from " says " (symbol->string gives) " " (permission--entry-text e))
                        'expires #f 'config #t 'entry e))))
         entries)))

(define *permission-words* '(allow judge ask deny))

(define (permission--words-of g gives)
  "the entries of the GIVES words of the group G's group.scm, or of agent-allow and its kin when G is #f"
  (permission--entries
    (if g
        (and (boundp (quote group-setting)) (group-setting g gives))
        (symbol-value (string->symbol (string-append "agent-" (symbol->string gives)))))))

(define (permission--words-rules g)
  "the rules of the words of the group G, or of the words for every group when G is #f"
  (apply append
    (map (lambda (gives)
           (permission--config-rules-of (permission--words-of g gives) gives
                                        (if g (list 'group g) 'everywhere)
                                        (if g "group.scm" (string-append "agent-" (symbol->string gives)))))
         *permission-words*)))

;; A held server's rule names the package and nothing else, in the widest
;; scope. Every rule of the person that names the server or one of its
;; tools ranks above it: a word or a tool reaches further, a narrower scope
;; ranks higher, and on a tie the stricter gives wins.
(define (permission--held-rules servers)
  "an allow rule for each MCP server in SERVERS, which the chat holds: its package, everywhere"
  (map (lambda (s)
         (list 'id (string-append "h-" s) 'selector (list 'package s) 'scope 'everywhere 'gives 'allow
               'by "held" 'why (string-append "the chat holds the MCP server " s)
               'expires #f 'config #t))
       servers))

(define (permission-config-rules ctx)
  "every rule that can hold in CTX: the words of agent-allow and its kin, the words of the group's group.scm, an allow rule for each MCP server the chat holds, and the chat's own rules"
  (append (permission--words-rules #f)
          (permission--words-rules (and ctx (plist-get ctx 'group)))
          (permission--held-rules (or (and ctx (plist-get ctx 'servers)) '()))
          (or (and ctx (plist-get ctx 'chat-rules)) '())))

(define (permission-rules-for ctx) (permission-config-rules ctx))

;;; --- a chat's own rules ---------------------------------------------------
;;; A card's answer for this chat, its task or a few turns holds in the
;;; chat. 'permission-chat-rules keeps the rules for the chat and its
;;; task: a conversation local, so a restart keeps them and a reset clears
;;; them. 'permission-chat-passes keeps the passes, which end after some
;;; turns: a runtime local, so a restart ends them too.

(define (permission-chat-rules buf)
  "the rules that the chat BUF keeps: for the chat, for its task, and the passes that run"
  (if (and (string? buf) (buffer-exists? buf))
      (append (or (buffer-local-value 'permission-chat-rules buf) '())
              (filter (lambda (r) (not (permission--expired? r)))
                      (or (buffer-local-value 'permission-chat-passes buf) '())))
      '()))

(define (permission--chat-buffers)
  (if (boundp (quote mode-family)) (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)) '()))

(define (permission--rule-buffers)
  "the buffers that keep rules of their own"
  (filter (lambda (b) (or (pair? (buffer-local-value b 'permission-chat-rules))
                          (pair? (buffer-local-value b 'permission-chat-passes))))
          (buffer-list)))

(define (permission--chat-of-scope scope)
  "the chat that keeps the rules of SCOPE: (chat ID) by its chat-id, (task T) by the task it works"
  (find (lambda (b)
          (if (equal? (car scope) 'chat)
              (equal? (buffer-local-value 'chat-id b) (cadr scope))
              (and (boundp (quote mcp-proxy--chat-task)) (equal? (mcp-proxy--chat-task b) (cadr scope)))))
        (permission--chat-buffers)))

(define (permission-rules)
  "every rule a person wrote: the words for every group, the words of each group's group.scm, and the rules each chat keeps"
  (append (permission--words-rules #f)
          (apply append (map permission--words-rules (if (boundp (quote group-ids)) (group-ids) '())))
          (apply append (map permission-chat-rules (permission--rule-buffers)))))

(define (permission-rule id)
  "the rule ID, or #f"
  (find (lambda (r) (equal? (plist-get r 'id) id)) (permission-rules)))

;;; --- matching -----------------------------------------------------------

(define (permission--words s)
  (filter (lambda (w) (not (equal? w ""))) (string-split (string-trim (permission--str s)) " ")))

(define (permission--command-words text)
  "the words of the shell command TEXT, past its VAR=value assignments"
  (let loop ((ws (permission--words text)))
    (if (and (pair? ws) (re-match? "^[A-Za-z_][A-Za-z0-9_]*=" (car ws))) (loop (cdr ws)) ws)))

(define (permission--prefix? xs ys)
  (cond ((null? xs) #t)
        ((null? ys) #f)
        ((equal? (car xs) (car ys)) (permission--prefix? (cdr xs) (cdr ys)))
        (else #f)))

(define (permission--mcp-parts name)
  "(SERVER TOOL) of the name mcp__SERVER__TOOL, else #f"
  (and (string-prefix? "mcp__" name)
       (let ((parts (string-split (substring name 5 (string-length name)) "__")))
         (and (pair? parts) (pair? (cdr parts)) (not (equal? (car parts) ""))
              (list (car parts) (string-join (cdr parts) "__"))))))

(define (permission--word-reach want action)
  "how the word WANT names ACTION: (function N) when it names the call or the first N words of its shell command, (package 1) when it names its whole server or package, else #f"
  (let ((ws (permission--words want)))
    (and (pair? ws)
         (if (equal? (permission--str (plist-get action 'kind)) "shell")
             (and (permission--prefix? ws (permission--command-words (plist-get action 'text)))
                  (list 'function (length ws)))
             (and (null? (cdr ws))
                  (let* ((w (car ws))
                         (f (permission--str (plist-get action 'function)))
                         (mcp (permission--mcp-parts f)))
                    (cond ((equal? w f) (list 'function 1))
                          ((and mcp (equal? w (string-append (car mcp) "." (cadr mcp)))) (list 'function 1))
                          ((and mcp (equal? w (car mcp))) (list 'package 1))
                          ((equal? w (permission--str (plist-get action 'package))) (list 'package 1))
                          (else #f))))))))

(define (permission--str x) (cond ((string? x) x) ((symbol? x) (symbol->string x)) (else "")))

(define (permission--name-match? want have)
  (let ((w (permission--str want)) (h (permission--str have)))
    (if (string-suffix? "*" w)
        (string-prefix? (substring w 0 (- (string-length w) 1)) h)
        (equal? w h))))

(define (permission--under? dir path)
  (let ((d (expand-file-name (permission--str dir))) (p (permission--str path)))
    (and (not (equal? p ""))
         (let ((p (expand-file-name p)))
           (or (equal? p d) (string-prefix? (if (string-suffix? "/" d) d (string-append d "/")) p))))))

(define (permission--facet-match? key want action)
  (cond ((equal? key 'kind) (equal? (permission--str want) (permission--str (plist-get action 'kind))))
        ((equal? key 'effect) (and (member (permission--str want) (or (plist-get action 'effects) '())) #t))
        ((member key '(domain package function))
         (permission--name-match? want (plist-get action key)))
        ((equal? key 'text)
         (let ((t (plist-get action 'text)) (p (permission--str want)))
           (and (string? t)
                (not (and (boundp (quote permission-pattern-suspended?)) (permission-pattern-suspended? p)))
                (re-match? p (string-downcase t)))))
        ((equal? key 'path) (permission--under? want (plist-get action 'path)))
        ((equal? key 'word) (and (permission--word-reach want action) #t))
        (else #f)))

(define (permission--selector-match? sel action)
  (let loop ((s sel))
    (cond ((or (null? s) (null? (cdr s))) #t)
          ((permission--facet-match? (car s) (cadr s) action) (loop (cddr s)))
          (else #f))))

(define (permission--task-open? id)
  (let ((t (and (boundp (quote todo-get)) (ignore-errors (lambda () (todo-get id))))))
    (and t (not (member (plist-get t 'state) '("done" "cancelled" "dropped"))) #t)))

(define (permission--scope-match? scope ctx)
  (cond ((or (not scope) (equal? scope 'everywhere)) #t)
        ((not (pair? scope)) #f)
        ((equal? (car scope) 'group) (equal? (cadr scope) (plist-get ctx 'group)))
        ((equal? (car scope) 'chat) (equal? (cadr scope) (plist-get ctx 'chat)))
        ((equal? (car scope) 'task)
         (and (equal? (cadr scope) (plist-get ctx 'task)) (permission--task-open? (cadr scope))))
        (else #f)))

;;; --- precedence ---------------------------------------------------------

(define *permission-facet-ranks* '((path 6) (function 5) (text 5) (word 5) (package 4) (domain 3) (effect 2) (kind 1)))

(define (permission--facets sel)
  (if (or (null? sel) (null? (cdr sel))) '() (cons (car sel) (permission--facets (cddr sel)))))

(define (permission--pattern-reach p)
  "how many words the regex P names, as a person counts them: git[-_ ]+push names two, and an alternation is one word"
  (let* ((s (permission--str p))
         (s (re-replace-all "\\(\\?<[!=][^)]*\\)" s ""))
         (s (re-replace-all "\\[-_ \\][*+]?" s " "))
         (s (re-replace-all "\\[[^\\]]*\\]" s "x"))
         (s (re-replace-all "\\([^()]*\\)" s "x"))
         (s (re-replace-all "\\\\b" s "")))
    (length (filter (lambda (w) (re-match? "[A-Za-z0-9]" w)) (string-split s " ")))))

(define (permission--reach sel action)
  "(TOP REACH): the top facet rank of SEL and how many words it names; a word reads ACTION to say what it names"
  (let* ((fs (permission--facets sel))
         (top (apply max (cons 0 (map (lambda (f) (let ((r (assq f *permission-facet-ranks*))) (if r (cadr r) 0)))
                                      (filter (lambda (f) (not (equal? f 'word))) fs)))))
         (w (plist-get sel 'word))
         (named (and w action (permission--word-reach w action)))
         (wtop (cond ((not w) 0)
                     ((and named (equal? (car named) 'package)) 4)
                     (else 5)))
         (f (plist-get sel 'function))
         (reach (cond (named (cadr named))
                      (w (length (permission--words w)))
                      ((plist-get sel 'text) (permission--pattern-reach (plist-get sel 'text)))
                      (f (length (permission--words (re-replace-all "\\*$" (permission--str f) ""))))
                      (else 0))))
    (list (max top wtop) reach)))

(define (permission-rule-rank rule &optional action)
  "the rule's precedence as a list of numbers; the greater list wins. ACTION, when given, says what a word of the rule names"
  (let* ((sel (or (plist-get rule 'selector) '()))
         (fs (permission--facets sel))
         (tr (permission--reach sel action))
         (scope (plist-get rule 'scope))
         (srank (cond ((not (pair? scope)) 0)
                      ((equal? (car scope) 'group) 1)
                      ((equal? (car scope) 'chat) 2)
                      ((equal? (car scope) 'task) 3)
                      (else 0))))
    (list (car tr) (cadr tr) (length fs) (string-length (permission--str (plist-get sel 'path))) srank
          (permission--strictness (plist-get rule 'gives)))))

;; notify lets the call run and tells the user it ran: a relaxed rule that
;; stays alert. judge lets it run when the judge agrees, else asks.
(define (permission--strictness g)
  (cond ((equal? g 'deny) 4) ((equal? g 'ask) 3) ((equal? g 'judge) 2) ((equal? g 'notify) 1) (else 0)))

(define (permission--rank>? a b)
  (cond ((null? a) #f)
        ((> (car a) (car b)) #t)
        ((< (car a) (car b)) #f)
        (else (permission--rank>? (cdr a) (cdr b)))))

(define (permission--by-rank rules &optional action)
  "RULES, the winner first; ACTION says what a word names"
  (let ((ranked (map (lambda (r) (cons (permission-rule-rank r action) r)) rules)))
    (map cdr
         (let insert ((rs ranked) (out '()))
           (if (null? rs)
               out
               (insert (cdr rs)
                       (let place ((xs out))
                         (cond ((null? xs) (list (car rs)))
                               ((permission--rank>? (car (car rs)) (car (car xs))) (cons (car rs) xs))
                               (else (cons (car xs) (place (cdr xs))))))))))))

(define (permission-explain action ctx)
  "every rule that matches ACTION in CTX, the winner first: the rules file and the person's words (permission-config-rules)"
  (permission--by-rank
    (filter (lambda (r) (and (not (permission--expired? r))
                             (permission--scope-match? (plist-get r 'scope) ctx)
                             (permission--selector-match? (or (plist-get r 'selector) '()) action)))
            (permission-rules-for ctx))
    action))

(define (permission-decide action ctx)
  "the winning rule for ACTION in CTX, or #f when no rule matches"
  (let ((hits (permission-explain action ctx)))
    (and (pair? hits) (car hits))))

(define (permission-decide-all actions ctx)
  "(GIVES RULE ACTION) for the strictest action of ACTIONS, or #f when no rule matches any"
  (let loop ((as actions) (best #f))
    (if (null? as)
        best
        (let ((r (permission-decide (car as) ctx)))
          (loop (cdr as)
                (if (and r (or (not best) (> (permission--strictness (plist-get r 'gives))
                                             (permission--strictness (car best)))))
                    (list (plist-get r 'gives) r (car as))
                    best))))))

;;; --- actions ------------------------------------------------------------

(define (permission--entry-action kind name entry text)
  (list 'kind kind 'function name
        'package (and entry (plist-get entry 'package))
        'domain (and entry (plist-get entry 'domain))
        'effects (or (and entry (pair? (plist-get entry 'effects)) (plist-get entry 'effects))
                     (permission-classified name)
                     '("unknown"))
        'text text))

(define (permission-call-action name text)
  "the action of calling the Scheme function or command NAME"
  (let ((entry (or (catalog-entry 'function name) (catalog-entry 'command name))))
    ;; a name that changes something (it ends in !) and carries no stamp:
    ;; the model classifies it off the lane; until then it is unknown
    (when (and (not entry) (string-suffix? "!" name) (boundp (string->symbol name)))
      (permission-classify-later! name))
    (permission--entry-action 'call name entry text)))

(define (permission-shell-action cmd)
  "the action of the shell command CMD"
  (list 'kind 'shell 'function (permission-verb cmd) 'package "shell" 'domain #f
        'effects '("execute" "unknown") 'text cmd 'opaque (permission-shell-opaque? cmd)))

;; A shell line is several commands: a && b ; c | d. Each is one action,
;; so a rule or a word judges each command, and the line gets the
;; strictest answer of its commands.
(define (permission--keep-part s out)
  (let ((t (string-trim s))) (if (equal? t "") out (cons t out))))

(define (permission-shell-parts cmd)
  "the simple commands of the shell line CMD: it splits at && || ; | & and newlines outside quotes"
  (let ((n (string-length cmd)))
    (let loop ((i 0) (start 0) (q #f) (out '()))
      (if (>= i n)
          (reverse (permission--keep-part (substring cmd start n) out))
          (let ((c (substring cmd i (+ i 1)))
                (c2 (and (< (+ i 1) n) (substring cmd i (+ i 2))))
                (prev (and (> i 0) (substring cmd (- i 1) i))))
            (cond
              ((and q (equal? c q)) (loop (+ i 1) start #f out))
              ((and (equal? c "\\") (not (equal? q "'"))) (loop (+ i 2) start q out))
              (q (loop (+ i 1) start q out))
              ((member c '("'" "\"")) (loop (+ i 1) start c out))
              ((member c2 '("&&" "||"))
               (loop (+ i 2) (+ i 2) #f (permission--keep-part (substring cmd start i) out)))
              ;; >& and &> redirect; they separate nothing
              ((and (equal? c "&") (or (member prev '(">" "<")) (equal? c2 "&>")))
               (loop (+ i 1) start q out))
              ((member c '(";" "|" "&" "\n"))
               (loop (+ i 1) (+ i 1) #f (permission--keep-part (substring cmd start i) out)))
              (else (loop (+ i 1) start q out))))))))

(define (permission-shell-opaque? part)
  "#t when the shell command PART can do more than its words say: it substitutes a command, or redirects into a file"
  (let* ((bare (re-replace-all "'[^']*'" (or part "") "''"))
         (plain (re-replace-all "\"(\\\\.|[^\"\\\\])*\"" bare "\"\"")))
    (or (re-match? "`|\\$\\(|<\\(|>\\(" bare)
        (re-match? "(^|[^0-9&>])>>?(?!\\s*(&|/dev/null))" plain))))

(define (permission-shell-actions cmd)
  "one action per simple command of the shell line CMD (permission-shell-action)"
  (let ((parts (permission-shell-parts (or cmd ""))))
    (if (null? parts)
        (list (permission-shell-action (or cmd "")))
        (map permission-shell-action parts))))

(define (permission-tool-action title text)
  "the action of a backend tool call TITLE"
  (let ((e (catalog-entry 'function title)))
    (list 'kind 'tool 'function title
          'package (and e (plist-get e 'package)) 'domain (and e (plist-get e 'domain))
          'effects (or (permission-tool-effects title) (and e (plist-get e 'effects)) '("unknown"))
          'text text)))

(define (permission-group-servers buf)
  "the MCP servers the group of the chat BUF gives its agents, by name: its 'mcp-servers in group.scm"
  (let* ((g (and (string? buf) (buffer-exists? buf) (buffer-group buf)))
         (v (and g (boundp (quote group-setting)) (group-setting g 'mcp-servers))))
    (map (lambda (x) (if (symbol? x) (symbol->string x) x))
         (cond ((string? v) (list v)) ((pair? v) v) (else '())))))

;; The person turns a server on for a chat with a preset, or for a group
;; with 'mcp-servers in group.scm; an agent cannot (mcp.scm refuses it).
(define (permission-held-servers buf)
  "the MCP servers the chat BUF holds, by name: the servers of its presets and of its group's 'mcp-servers, compos left out"
  (if (and (string? buf) (buffer-exists? buf))
      (let ((own (if (boundp (quote chat-active-servers))
                     (map (lambda (x) (if (symbol? x) (symbol->string x) x)) (chat-active-servers buf))
                     '())))
        (reverse
          (fold (lambda (acc s)
                  (if (or (not (string? s)) (equal? s "compos") (member s acc)) acc (cons s acc)))
                '() (append own (permission-group-servers buf)))))
      '()))

(define (permission-context buf)
  "(group G chat ID task T servers S chat-rules R) of the chat BUF; S names the MCP servers the chat holds, R the rules the chat keeps"
  (let ((ok (and (string? buf) (buffer-exists? buf))))
    (list 'group (and ok (buffer-group buf))
          'chat (and ok (buffer-local-value 'chat-id buf))
          'task (and ok (boundp (quote mcp-proxy--chat-task)) (mcp-proxy--chat-task buf))
          'servers (if ok (permission-held-servers buf) '())
          'chat-rules (permission-chat-rules buf))))

;;; --- names with no stamp ------------------------------------------------
;;; A name with no catalog entry reads as unknown at once; the decision
;;; model classifies it off the lane and the answer is kept.

(define (permission-classified name) (registry-lookup 'permission-classified name #f))

(define (permission-classify-later! name)
  (unless (or (registry-lookup 'permission-classified name #f)
              (registry-lookup 'permission-classifying name #f)
              (not (boundp (quote decide-choice))))
    (registry-register! 'permission-classifying name #t)
    (task-run!
      (lambda ()
        (decide-choice (string-append "What does the editor function " name " do?")
                       '(pure "computes a value, touches nothing"
                         read "reads editor or file state"
                         write "changes buffers, files or settings"
                         destroy "deletes or kills something"
                         external "sends or fetches over the network"
                         execute "runs a process or a shell command")))
      (lambda (ok v)
        (let ((pick (and ok (pair? v) (plist-get v 'choice))))
          (when pick
            (registry-register! 'permission-classified name (list (permission--str pick)))))))))

;;; --- an agent does not change what agents may do -------------------------
;;; The person decides what agents may do: the words, the mandate, the
;;; stance, the judge, the sandbox, and the files that hold them. An agent
;;; that changes one of them gives itself more than the person gave. So
;;; an agent changes them only in a call that the person allowed on a
;;; card. The rule writers below, the stance, customize-set! and
;;; group-setting-set! ask permission-refuse-change! first, and a write
;;; rule guards the files (agent-permissions.scm).

;; the settings that say what agents may do
(define *permission-settings*
  '(agent-allow agent-judge agent-ask agent-deny agent-mandate
    permission-judge-mode permission-judge-model
    security-gate-mode security-gate-on-uncertain security-gate-on-error
    security-gate-safe-functions security-gate-sensitive-paths
    agent-filesystem-tools agent-sandbox agent-sandbox-writable))

;; the keys of a group's group.scm that say what its agents may do
(define *permission-group-keys* '(allow judge ask deny mandate mcp-servers writable sandbox))

(define (permission-agent-changing?)
  "#t when an agent's call runs now and the person did not allow that call on a card"
  (let ((a (current-edit-author)))
    (and (string? a) (string-prefix? "agent:" a)
         (not (and (boundp (quote *permission-approved*))
                   (find (lambda (e) (equal? (car e) a)) *permission-approved*)))
         #t)))

(define (permission-refuse-change! what)
  "raise a refusal when an agent changes WHAT, which says what agents may do, in a call that the person did not allow"
  (when (permission-agent-changing?)
    (error (string-append "refused: an agent does not change what agents may do (" what
                          "). Ask the person to change it: M-x permissions, Always on a card, or group.scm"))))

;;; --- writing rules ------------------------------------------------------
;;; A rule goes into the store that holds its scope: everywhere into the
;;; words for every group (custom.scm), a group into its group.scm, a chat
;;; or a task into the chat. A word goes in as the person would write it.

(define (permission--word-of sel)
  "the entry a person writes for the selector SEL: its word, a function it names alone, else SEL itself"
  (let ((f (plist-get sel 'function)))
    (cond ((plist-get sel 'word) (plist-get sel 'word))
          ((and (string? f) (not (string-suffix? "*" f))
                (null? (filter (lambda (k) (not (member k '(kind function)))) (permission--facets sel))))
           f)
          (else sel))))

(define (permission--set-words! g gives xs)
  "make XS the GIVES words of the group G's group.scm, or of agent-allow and its kin when G is #f; answers #t when the store took them"
  (if g
      (and (boundp (quote group-config-set!)) (group-config-set! g gives (if (null? xs) #f xs)) #t)
      (let ((name (string->symbol (string-append "agent-" (symbol->string gives)))))
        (if (boundp (quote customize-save!))
            (begin (customize-save! name xs) #t)
            (begin (set-symbol-value! name xs) #t)))))

(define (permission-config-word! g entry gives)
  "move ENTRY into the GIVES words of the group G's group.scm, or of agent-allow and its kin when G is #f, and out of the other words there; answers the id of its rule, or #f when the store did not take it"
  (permission-refuse-change! "a word")
  (unless (member gives *permission-words*)
    (error (string-append "a word gives allow, judge, ask or deny, not " (permission--str gives))))
  (let ((ok (fold (lambda (ok key)
                    (let ((xs (permission--words-of g key)))
                      (cond ((and (equal? key gives) (not (member entry xs)))
                             (and (permission--set-words! g key (append xs (list entry))) ok))
                            ((and (not (equal? key gives)) (member entry xs))
                             (and (permission--set-words! g key (filter (lambda (x) (not (equal? x entry))) xs)) ok))
                            (else ok))))
                  #t *permission-words*)))
    (and ok (plist-get (car (permission--config-rules-of (list entry) gives (if g (list 'group g) 'everywhere)
                                                         (if g "group.scm" (string-append "agent-" (symbol->string gives)))))
                       'id))))

(define (permission--chat-rule-id sel scope expires)
  (string-append (if expires "p-" "c-") (substring (content-hash (value->string (list sel scope))) 0 10)))

(define (permission-rule-add! sel scope gives &optional by why expires buf)
  "add the rule GIVES for SEL at SCOPE to the store that holds SCOPE; answers its id. A chat or task rule goes into BUF, else the chat of the scope. EXPIRES (turns CHAT-ID END) makes it a pass"
  (permission-refuse-change! "a rule")
  (let ((scope (or scope 'everywhere)))
    (if (or (not (pair? scope)) (equal? (car scope) 'group))
        (permission-config-word! (and (pair? scope) (cadr scope)) (permission--word-of sel) gives)
        (let ((chat (or buf (permission--chat-of-scope scope)))
              (key (if expires 'permission-chat-passes 'permission-chat-rules))
              (id (permission--chat-rule-id sel scope expires)))
          (unless chat (error (string-append "no chat keeps the rules of " (value->string scope))))
          (buffer-set-local! chat key
            (append (filter (lambda (r) (not (equal? (plist-get r 'id) id)))
                            (or (buffer-local-value chat key) '()))
                    (list (list 'id id 'selector sel 'scope scope 'gives gives 'by (or by "user") 'why (or why "")
                                'expires (or expires #f) 'created (format-time-string "%Y-%m-%d %H:%M")))))
          id))))

(define (permission-rule-remove! id)
  "take the rule ID back out of its store; answers #t when it was there. The rule of a held server goes with its preset, not here"
  (permission-refuse-change! "a rule")
  (let ((r (permission-rule id)))
    (cond ((not r) #f)
          ((plist-get r 'config)
           ;; the word goes out of every list of its store
           (let ((g (and (pair? (plist-get r 'scope)) (cadr (plist-get r 'scope)))))
             (fold (lambda (ok gives)
                     (let ((xs (permission--words-of g gives)))
                       (if (member (plist-get r 'entry) xs)
                           (and (permission--set-words! g gives (filter (lambda (x) (not (equal? x (plist-get r 'entry)))) xs)) ok)
                           ok)))
                   #t *permission-words*)))
          (else
           (for-each (lambda (b)
                       (for-each (lambda (key)
                                   (let ((xs (or (buffer-local-value b key) '())))
                                     (when (find (lambda (x) (equal? (plist-get x 'id) id)) xs)
                                       (buffer-set-local! b key (filter (lambda (x) (not (equal? (plist-get x 'id) id))) xs)))))
                                 '(permission-chat-rules permission-chat-passes)))
                     (permission--rule-buffers))
           #t))))

(define (permission-rule-set-gives! id gives)
  "give the rule ID the answer GIVES, in the same store; answers its id now"
  (permission-refuse-change! "a rule")
  (let ((r (permission-rule id)))
    (and r
         (let ((sel (if (plist-get r 'config) (plist-get r 'entry) (plist-get r 'selector)))
               (scope (plist-get r 'scope)))
           (if (plist-get r 'config)
               (permission-config-word! (and (pair? scope) (cadr scope)) sel gives)
               (begin (permission-rule-remove! id)
                      (permission-rule-add! sel scope gives (plist-get r 'by) (plist-get r 'why) (plist-get r 'expires))))))))

(define (permission-grant-selector action width)
  "the selector a card answer writes for ACTION: WIDTH is function, package or domain"
  (let ((k (plist-get action 'kind)))
    (cond ((and (equal? width 'package) (plist-get action 'package))
           (list 'kind k 'package (plist-get action 'package)))
          ((and (equal? width 'domain) (plist-get action 'domain))
           (append (list 'kind k 'domain (plist-get action 'domain))
                   (let ((fx (remove (lambda (e) (member e '("pure" "read"))) (or (plist-get action 'effects) '()))))
                     (if (pair? fx) (list 'effect (car fx)) '()))))
          (else (list 'kind k 'function (plist-get action 'function))))))

(define (permission-scope-of ctx scope)
  "SCOPE (everywhere, group, chat, task) made concrete from CTX, or #f when CTX lacks it"
  (cond ((equal? scope 'everywhere) 'everywhere)
        ((plist-get ctx scope) (list scope (plist-get ctx scope)))
        (else #f)))

(define (permission-describe-rule r)
  "one line: what the rule gives, for what, and where"
  (let ((sel (or (plist-get r 'selector) '())) (scope (plist-get r 'scope)))
    (string-append
      (permission--str (plist-get r 'gives)) " "
      (if (null? sel) "everything"
          (string-join (map (lambda (f) (string-append (symbol->string f) " " (permission--str (plist-get sel f))))
                            (permission--facets sel)) ", "))
      (if (pair? scope) (string-append " in " (symbol->string (car scope)) " " (permission--str (cadr scope))) " everywhere")
      (let ((e (plist-get r 'expires)))
        (if (pair? e)
            (let ((left (- (caddr e) (permission-turns (cadr e)))))
              (string-append " for " (number->string left) (if (= left 1) " more turn" " more turns")))
            "")))))

;;; --- the call gate ------------------------------------------------------
;;; The names an agent's eval may not reach without the user's answer: every
;;; catalog function or command a rule gives ask or deny when it is called,
;;; with the refusal to raise. The interpreter checks them when the eval
;;; looks one up (with-call-gate), so a function passed as a value, reached
;;; through apply or eval, or held in a variable meets the same rules as a
;;; call written out. Only rules that can match a call count; with none,
;;; the gate is empty and nothing is armed.

(define *permission-gated-effects* '("write" "destroy" "spend" "external" "execute" "unknown"))

(define (permission--call-rule? r)
  "#t when the rule R can match a call: no text or path facet, and its kind is call or unset"
  (let ((sel (or (plist-get r 'selector) '())))
    (and (not (plist-get sel 'text)) (not (plist-get sel 'path))
         (member (permission--str (or (plist-get sel 'kind) "call")) '("call"))
         #t)))

(define (permission--gate-candidates rules)
  "the names to judge: every function a rule names outright, and the stamped names that change something and match one of RULES; the action is built from the catalog row in hand, with no lookup per name"
  (append
    (apply append
      (map (lambda (r) (let ((f (plist-get (plist-get r 'selector) 'function)))
                         (if (and (string? f) (not (string-suffix? "*" f))) (list f) '())))
           rules))
    (apply append
      (map (lambda (e)
             (if (and (member (plist-get e 'kind) '("function" "command"))
                      (pair? (filter (lambda (x) (member x *permission-gated-effects*)) (or (plist-get e 'effects) '()))))
                 (let ((a (list 'kind 'call 'function (plist-get e 'name) 'package (plist-get e 'package)
                                'domain (plist-get e 'domain) 'effects (plist-get e 'effects))))
                   (if (pair? (filter (lambda (r) (permission--selector-match? (or (plist-get r 'selector) '()) a)) rules))
                       (list (plist-get e 'name)) '()))
                 '()))
           (catalog)))))

(define (permission--gate-refusal name rule)
  (string-append "refused at call time: " name " " (if (equal? (plist-get rule 'gives) 'deny) "is denied" "needs your permission")
                 " (" (permission-describe-rule rule) "). "
                 (if (equal? (plist-get rule 'gives) 'deny)
                     "M-x permissions changes the rule."
                     "Write the call out by its name in the code, so the permission card can ask before the eval runs.")))

(define (permission-call-gate ctx)
  "((NAME REFUSAL) ...) for every name a call rule gives ask or deny in CTX; cached until the rules, the catalog or CTX change"
  (let* ((rules (filter (lambda (r) (and (member (plist-get r 'gives) '(ask deny))
                                         (not (permission--expired? r))
                                         (permission--call-rule? r)
                                         (permission--scope-match? (plist-get r 'scope) ctx)))
                        (permission-rules-for ctx)))
         (key (list (content-hash (value->string (permission-config-rules ctx))) (catalog-generation)
                    (plist-get ctx 'group) (plist-get ctx 'chat) (plist-get ctx 'task)))
         (hit (registry-lookup 'permission-gate-cache (value->string (cdr (cdr key))) #f)))
    (cond ((null? rules) '())
          ((and hit (equal? (car hit) key)) (cadr hit))
          (else
           (let loop ((ns (permission--gate-candidates rules)) (seen '()) (out '()))
             (if (null? ns)
                 (begin (registry-register! 'permission-gate-cache (value->string (cdr (cdr key))) (list key out)) out)
                 (let ((n (car ns)))
                   (if (member n seen)
                       (loop (cdr ns) seen out)
                       (let ((r (permission-decide (permission-call-action n #f) ctx)))
                         (loop (cdr ns) (cons n seen)
                               (if (and r (member (plist-get r 'gives) '(ask deny)))
                                   (cons (list n (permission--gate-refusal n r)) out)
                                   out)))))))))))

(define (permission-call-trust ctx)
  "the names a rule names outright and allows in CTX: a call to one runs its insides unchecked"
  (apply append
    (map (lambda (r) (let ((f (plist-get (plist-get r 'selector) 'function)))
                       (if (and (string? f) (not (string-suffix? "*" f))
                                (member (plist-get r 'gives) '(allow notify))
                                (permission--call-rule? r)
                                (not (permission--expired? r))
                                (permission--scope-match? (plist-get r 'scope) ctx))
                           (list f) '())))
         (permission-rules-for ctx))))

;;; --- passes -------------------------------------------------------------
;;; A pass is a chat rule that ends after some turns of its chat: 'expires
;;; (turns CHAT-ID END) holds while the chat has ended fewer than END turns.
;;; The count lives in memory, and so do the passes (a runtime local of the
;;; chat): a pass does not survive a restart. Each turn end takes the
;;; passes it ended out of the chat.

(define (permission-turns cid) (registry-lookup 'permission-turns cid 0))

(define (permission--expired? r)
  (let ((e (plist-get r 'expires)))
    (and (pair? e) (equal? (car e) 'turns)
         (>= (permission-turns (cadr e)) (caddr e)))))

(define (permission-pass-expires cid turns)
  "the 'expires of a pass for chat CID that lasts TURNS turns, this one included"
  (list 'turns cid (+ (permission-turns cid) turns)))

(define (permission-turn-ended! cid &optional buf)
  "count a turn of chat CID, and take the passes it ended out of the chat BUF"
  (when cid
    (registry-register! 'permission-turns cid (+ 1 (permission-turns cid)))
    (when (and (string? buf) (buffer-exists? buf))
      (let* ((ps (or (buffer-local-value buf 'permission-chat-passes) '()))
             (left (filter (lambda (r) (not (permission--expired? r))) ps)))
        (unless (= (length left) (length ps))
          (buffer-set-local! buf 'permission-chat-passes left))))))

(add-hook! (list 'agent-turn-end "permission-passes")
  (lambda (slug stop-reason ok?)
    (let ((buf (and (boundp (quote agent-buf)) (agent-buf slug))))
      (when (and buf (buffer-exists? buf))
        (permission-turn-ended! (buffer-local-value 'chat-id buf) buf)))))

;;; --- the old rules file -------------------------------------------------
;;; Before the words, one file under the compos home held every rule. Its
;;; rules move once into the stores above. The file then becomes
;;; permission-rules.sexp.migrated, which starts with one line per rule:
;;; where the rule went, or why it went nowhere.

(define (permission-rules-file) (string-append (compos-home) "/permission-rules.sexp"))

;; the rules the first engine made from its defaults: the defaults of
;; agent-ask say them now
(define *permission--seed-whys*
  '("was decide-shell-policy" "was *permission-deny-patterns*" "an action that destroys asks"
    "an action that spends asks" "was agent-sandbox-writable"))

(define (permission--migrate-rule! r)
  "move the old rule R into its store; answers one line that says where it went"
  (let ((sel (plist-get r 'selector)) (scope (plist-get r 'scope))
        (line (permission-describe-rule r)))
    (cond ((member (plist-get r 'why) *permission--seed-whys*) (string-append "a default now: " line))
          ((plist-get r 'expires) (string-append "dropped, a pass ends at a restart: " line))
          ((and (equal? (plist-get sel 'kind) 'shell) (plist-get sel 'domain))
           (string-append "dropped, shell kinds are gone: " line))
          (else
           (let* ((gives (if (equal? (plist-get r 'gives) 'notify) 'allow (plist-get r 'gives)))
                  (id (ignore-errors (lambda () (permission-rule-add! sel scope gives (or (plist-get r 'by) "user")
                                                                      (plist-get r 'why))))))
             (if id
                 (string-append "moved: " line (if (equal? gives (plist-get r 'gives)) "" ", as allow") " -> "
                                (cond ((not (pair? scope)) "custom.scm")
                                      ((equal? (car scope) 'group) "group.scm")
                                      (else "the chat")))
                 (string-append "dropped, no store holds its scope now: " line)))))))

(define (permission-rules-migrate!)
  "move the rules of the old rules file into the words and the chats, once; answers one line per rule"
  (let ((f (permission-rules-file)))
    (if (not (file-exists? f))
        '()
        (let* ((src (read-file-source f))
               (rules (filter pair? (or (ignore-errors (lambda () (scheme-read src))) '())))
               (lines (map permission--migrate-rule! rules)))
          (write-file! (string-append f ".migrated")
                       (string-append ";; the rules of permission-rules.sexp, moved on "
                                      (format-time-string "%Y-%m-%d %H:%M") "\n"
                                      (apply string-append (map (lambda (l) (string-append ";; " l "\n")) lines))
                                      "\n" src))
          (delete-file! f)
          (message (string-append "permissions: " (number->string (length rules))
                                   " rules of permission-rules.sexp moved; permission-rules.sexp.migrated says where"))
          lines))))

(after-init 'permission-rules-migrate!)

(public! 'permission-rules "(permission-rules) — every rule a person wrote, as plists (id selector scope gives by why): the words and the rules each chat keeps")
(public! 'permission-chat-rules "(permission-chat-rules CHAT) — the rules the chat keeps: for the chat, its task, and its passes")
(public! 'permission-rule "(permission-rule ID) — one rule, or #f")
(public! 'permission-explain "(permission-explain ACTION CTX) — every rule that matches ACTION in CTX, the winner first")
(public! 'permission-decide "(permission-decide ACTION CTX) — the winning rule for ACTION in CTX, or #f")
(public! 'permission-decide-all "(permission-decide-all ACTIONS CTX) — (GIVES RULE ACTION) of the strictest action, or #f")
(public! 'permission-rule-rank "(permission-rule-rank RULE) — its precedence as numbers; greater wins")
(public! 'permission-call-action "(permission-call-action NAME TEXT) — the action of calling NAME, from its stamps")
(public! 'permission-shell-action "(permission-shell-action CMD) — the action of a shell command")
(public! 'permission-tool-action "(permission-tool-action TITLE TEXT) — the action of a backend tool call")
(public! 'permission-shell-actions "(permission-shell-actions CMD) — one action per simple command of the shell line CMD")
(public! 'permission-shell-parts "(permission-shell-parts CMD) — the simple commands of a shell line, split outside quotes")
(public! 'permission-shell-opaque? "(permission-shell-opaque? CMD) — #t when a shell command substitutes a command or redirects into a file")
(public! 'permission-config-rules "(permission-config-rules CTX) — every rule that can hold in CTX: the words, the group's group.scm, the held servers and the chat's own rules")
(public! 'permission-rules-for "(permission-rules-for CTX) — permission-config-rules, by its older name")
(public! 'permission-context "(permission-context CHAT) — (group G chat ID task T servers S) of a chat; S names the MCP servers it holds")
(public! 'permission-held-servers "(permission-held-servers CHAT) — the MCP servers the chat holds, by name: its presets' servers and its group's 'mcp-servers")
(public! 'permission-group-servers "(permission-group-servers CHAT) — the MCP servers the group of the chat gives its agents: its 'mcp-servers in group.scm")
(public! 'permission-classified "(permission-classified NAME) — the effects the model gave an unstamped NAME, or #f")
(public! 'permission-describe-rule "(permission-describe-rule RULE) — the rule in one line")
(public! 'permission-grant-selector "(permission-grant-selector ACTION WIDTH) — the selector a card answer writes; WIDTH function, package or domain")
(public! 'permission-scope-of "(permission-scope-of CTX SCOPE) — everywhere, (group G), (chat ID) or (task T) from CTX")
(effects! '(write))
(public! 'permission-rule-add! "(permission-rule-add! SEL SCOPE GIVES [BY WHY EXPIRES BUF]) — add a rule to the store of SCOPE: custom.scm, group.scm or the chat; answers its id")
(public! 'permission-rule-remove! "(permission-rule-remove! ID) — take a rule back out of its store")
(public! 'permission-rule-set-gives! "(permission-rule-set-gives! ID GIVES) — give a rule another answer; answers its id now")
(public! 'permission-config-word! "(permission-config-word! GROUP ENTRY GIVES) — move a word into the GIVES words of GROUP's group.scm, or of agent-allow and its kin when GROUP is #f")
(public! 'permission-refuse-change! "(permission-refuse-change! WHAT) -- raise a refusal when an agent changes WHAT, which says what agents may do, in a call the person did not allow on a card")
(catalog-meta! 'function "permission-refuse-change!" 'effects '(read))
(public! 'permission-agent-changing? "(permission-agent-changing?) -- #t when an agent's call runs now and the person did not allow that call on a card")
(catalog-meta! 'function "permission-agent-changing?" 'effects '(read))
(public! 'permission-turns "(permission-turns CHAT-ID) — how many turns the chat ended since the editor started")
(public! 'permission-pass-expires "(permission-pass-expires CHAT-ID TURNS) — the 'expires of a pass that lasts TURNS turns, this one included")
(public! 'permission-call-gate "(permission-call-gate CTX) — ((NAME REFUSAL) ...): the names a call rule gives ask or deny in CTX")
(public! 'permission-call-trust "(permission-call-trust CTX) — the names a rule allows outright in CTX")
(public! 'permission-rules-migrate! "(permission-rules-migrate!) — move the rules of the old rules file into the words and the chats, once")
(public! 'permission-classify-later! "(permission-classify-later! NAME) — ask the model for an unstamped name's effects, off the lane")
