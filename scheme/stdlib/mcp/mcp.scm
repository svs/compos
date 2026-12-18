;;; mcp.scm --- MCP client policy: server registry, presets, chat wiring.
;;;
;;; Mechanism is Compos.Core.MCP (stdio/http JSON-RPC, handshake, tool
;;; bridging); this file decides which servers exist, when to connect, and
;;; which chats see which tools. Bridged tools surface in the LLM loop as
;;; mcp__<server>__<tool> and dispatch in Elixir — never through the
;;; session — so a slow web fetch can't block a keystroke.
;;;
;;; Servers are user config: their mcp-register! forms live in
;;; ~/.compos/ai-config.scm. A chat may write that file to configure a
;;; server, but it cannot load one: mcp-register!, mcp-connect! and
;;; define-preset! refuse an agent caller. The user loads the config and
;;; starts the server (C-c a m, mcp-hub).
;;;
;;; (mcp-register! 'name SPEC) declares a server without connecting:
;;;   stdio: (list 'command "npx" 'args (list "-y" "pkg") 'env (list 'K "v"))
;;;   http:  (list 'url "https://host/mcp" 'headers (list 'authorization "..."))
;;; A trusted local override can mark every tool as read-only:
;;;   'read-only #t
;;; Per-tool effects can replace that default for exceptions:
;;;   'tool-effects (list 'publish '(write))
;;; MCP calls always add the 'external modifier to local effects.
;;; A "@VAR" in 'env, 'headers or 'url is a key reference, resolved by
;;; packages/keys.scm here in Scheme, just before the spec leaves for
;;; Elixir. The connection layer sees only literal values: it never learns
;;; what a secret is or where this machine keeps one. A value that is only
;;; PART secret takes a list of parts:
;;;   'headers (list 'Authorization (list "Bearer " "@ATS_ASH_TOKEN"))
;;;
;;; (define-preset! 'name DESC SERVERS) names a collection; M-x
;;; llm-set-preset enables it for an LLM session. The choice currently lives
;;; in the persisted 'chat-presets buffer-local, so it persists with the
;;; session itself; servers reconnect lazily on the next send. M-x
;;; chat-tool-list shows the tools the chat's model holds, and
;;; chat-tool-surface the servers behind them.

(define *mcp-registry* '())

;; A chat never widens its own tool surface. Adding a server, naming a
;; preset or turning one on is the user's act: an agent that could do it
;; from eval-scheme would walk around every permission the chat holds.
;; An agent's call runs under its mark (current-principal). No code in the
;; call takes the mark off; the edit author only labels edits.
(define (mcp--agent-eval?)
  (and (current-principal) #t))

;; the definitions that an agent made: ((WHO NAME) AUTHOR) rows. An agent's
;; call adds a row for a name that is new, and changes no row
;; (permission-protect!, agent-permissions.scm).
(define *mcp-made* '())

(define (mcp--made-by who name)
  (let ((row (assoc (list who name) *mcp-made*)))
    (and row (cadr row))))

;; A chat may write the definitions: register an MCP server, define a
;; preset, give it a prompt. Turning one on in a chat, connecting a server,
;; and changing a definition that already exists stay the user's acts: a
;; changed server command or preset would reach every chat that has it on.
(define (mcp-refuse-agent! who)
  (when (mcp--agent-eval?)
    (error (string-append (symbol->string who)
                          ": a chat cannot connect MCP servers or turn presets on in a chat; ask the user"))))

;; a definition named as a string or a symbol is the same definition
(define (mcp--defined? table name)
  (let ((s (if (symbol? name) (symbol->string name) name)))
    (and (pair? (filter (lambda (e) (equal? (if (symbol? (car e)) (symbol->string (car e)) (car e)) s)) table)) #t)))

(define (mcp-refuse-agent-change! who exists? &optional name)
  ;; the chat that made a definition may keep working on it
  (when (and exists? (mcp--agent-eval?)
             (not (and name (equal? (mcp--made-by who name) (current-principal)))))
    (error (string-append (symbol->string who)
                          ": a chat may define a new MCP server or preset, not change one that exists; ask the user, or pick a new name")))
  (when (and name (mcp--agent-eval?) (not exists?))
    (set! *mcp-made* (cons (list (list who name) (current-principal)) *mcp-made*))))

(define (mcp-register! name spec)
  (mcp-refuse-agent-change! 'mcp-register! (mcp--defined? *mcp-registry* name) (value->string name))
  (set! *mcp-registry* (alist-put *mcp-registry* name spec))
  name)

(define (mcp-connected? name)
  (member (symbol->string name) (map car (mcp-connections))))

;; a spec with its "@VAR" references replaced by the keys they name. The
;; registry keeps the references, so a secret lives in the registry for no
;; longer than one connect. This is the ONE place a spec resolves —
;; resolving twice would re-read a secret whose own text starts with "@".
;;
;; 'url resolves too: some servers take the key as a query parameter
;; (mcp.exa.ai/mcp?exaApiKey=…) and refusing to resolve there only moved
;; the secret back into the config file. A url that carries a key must
;; never print — mcp-url-shown cuts the query string off every display.
;; 'args is NOT a reference site. An npm package name starts with "@"
;; ("-y" "@adenot/mcp-google-search"), so resolving there reads a package
;; name as a key name. A match would put the secret itself into argv, where
;; every process listing can read it.
(define (mcp-resolve-spec spec)
  (spec-resolve spec '(env plist headers plist url value)))

;; a url without its query string. Every line that shows a url goes on a
;; screen or into a chat buffer, and a key can ride in the query.
(define (mcp-url-shown u)
  (let ((i (string-index u "?")))
    (if i (string-append (substring-bytes u 0 i) "?…") u)))

;; connect a registered server unless it already is — safe to call every send
;; mcp--connect is the builtin; Compos.Core.SchemeRawNames registers it.
;; mcp-ensure! connects only registered servers, so it calls the builtin.

(define (mcp-connect! name spec)
  (mcp-refuse-agent! 'mcp-connect!)
  (mcp--connect name spec))

(define (mcp-ensure! name)
  (let ((e (assoc name *mcp-registry*)))
    (cond ((not e)
           (message (string-append "mcp: unknown server " (symbol->string name))))
          ((mcp-connected? name) #t)
          (else
            (message (string-append "mcp: connecting " (symbol->string name) "…"))
            (mcp--connect (symbol->string name)
                          (mcp-resolve-spec (car (cdr e))))))))

;;; --- presets -----------------------------------------------------------------

(define *chat-presets* '())

(define (preset-get name key)
  (let ((e (assoc name *chat-presets*)))
    (and e (plist-get (cadr e) key))))

;; A preset bundles servers and the prompt that says how to use them: a chat
;; holding the preset gets PROMPT as its own section, "preset:NAME", in both
;; lanes. A define-preset! without PROMPT keeps the one the preset already has,
;; so the app that owns the guidance can set it apart with preset-prompt!
(define (define-preset! name description servers &rest opts)
  ;; OPTS is the prompt, then keys: 'focus (NAME ...) names what apropos ranks
  ;; first for a chat holding the preset; by default the preset's own name, so
  ;; an ats preset lifts the ats package and every ats- function
  (mcp-refuse-agent-change! 'preset (mcp--defined? *chat-presets* name) (value->string name))
  (let* ((prompt (and (pair? opts) (string? (car opts)) (car opts)))
         (keys (if prompt (cdr opts) opts)))
    (set! *chat-presets*
          (alist-put *chat-presets* name
                     (list 'description description 'servers servers
                           'prompt (or prompt (preset-get name 'prompt))
                           'focus (or (plist-get keys 'focus) (preset-get name 'focus))))))
  name)

(define (preset-prompt! name text)
  (mcp-refuse-agent-change! 'preset (mcp--defined? *chat-presets* name) (value->string name))
  (let ((e (assoc name *chat-presets*)))
    (set! *chat-presets*
          (alist-put *chat-presets* name
                     (plist-put (if e (cadr e) (list 'description "" 'servers '())) 'prompt text))))
  name)

(define (preset-prompt-parts presets)
  (fold (lambda (acc p)
          (let ((text (preset-get p 'prompt)))
            (if (and (string? text) (not (equal? text "")))
                (append acc (list (list (string-append "preset:" (symbol->string p)) text)))
                acc)))
        '() (or presets '())))

;; what apropos ranks first for a chat holding PRESETS: each preset's 'focus,
;; else its name
(define (preset-focus presets)
  ;; compos is in every chat, so it lifts nothing
  (fold (lambda (acc p)
          (if (eq? p 'compos)
              acc
              (append acc (or (preset-get p 'focus) (list (symbol->string p))))))
        '() (or presets '())))

(define (preset-servers name)
  ;; A named bundle resolves to its server list; a name the hub registered
  ;; directly (no bundle) resolves to just itself, so toggling a bare
  ;; server in the picker starts exactly that server.
  (let ((e (assoc name *chat-presets*)))
    (cond (e (plist-get (car (cdr e)) 'servers))
          ((assoc name *mcp-registry*) (list name))
          (else '()))))

(define (chat-presets-of buf)
  ;; The editor bridge is infrastructure, not an optional integration.  Every
  ;; LLM surface receives eval-scheme/apropos/act even when an old restored
  ;; chat has no preset local (or explicitly stored the empty list).  Other
  ;; presets remain buffer-local and user-selectable.
  (let ((presets (or (buffer-local-value 'chat-presets buf) '())))
    (if (member 'compos presets) presets (cons 'compos presets))))

(define (chat-active-servers buf)
  (fold (lambda (acc p)
          (fold (lambda (acc2 srv) (if (member srv acc2) acc2 (cons srv acc2)))
                acc (preset-servers p)))
        '() (chat-presets-of buf)))

;; The intrinsic `compos` surface already lives in this process. ACP receives
;; its MCP proxy; the API lane mounts the same registry natively and sends
;; only the remaining, optional servers through the MCP client.
;; the servers the editor serves itself (tool-servers) skip the
;; MCP client too: this process holds their tools already.
(define (chat-compos-served buf)
  (let ((own (if (boundp (quote tool-servers)) (tool-servers) '())))
    (filter (lambda (s) (member s own)) (chat-active-servers buf))))

(define (chat-remote-servers buf)
  (let ((own (if (boundp (quote tool-servers)) (tool-servers) '())))
    (remove (lambda (s) (or (equal? s 'compos) (member s own))) (chat-active-servers buf))))

(define (chat-compos-tools? buf)
  (and (member 'compos (chat-active-servers buf)) #t))

;; the hook chat-llm-rich pulls at send time: specs are read fresh from
;; Elixir, so tools appear the moment a connecting server becomes ready
(define (chat-extra-tool-specs buf)
  (let ((servers (chat-remote-servers buf)))
    (append
      (if (and (chat-compos-tools? buf) (boundp (quote llm-tool-specs)))
          (llm-tool-specs)
          '())
      (if (boundp (quote llm-tool-specs))
          (apply append (map llm-tool-specs (chat-compos-served buf)))
          '())
      (if (null? servers)
          '()
          (begin
            (for-each mcp-ensure! servers)
            (mcp-tool-specs (map symbol->string servers)))))))

(define (chat-tool-system-parts buf)
  (let* ((compos? (chat-compos-tools? buf))
         (note (mcp-system-note (chat-remote-servers buf)))
         ;; the skill index (packages/skills.scm, loads after this file)
         ;; rides here — the one system-prompt carrier every lane shares.
         ;; Only a chat that holds eval-scheme can load a skill.
         (code-active?
           (and compos? (minor-mode-on? buf "code-agent-mode")))
         (sk (if (and compos? (boundp (quote skills-note-for)))
                 (skills-note-for buf (and code-active? "code-editing"))
                 ""))
         (mode-parts
           (if (boundp (quote prompt-buffer-parts))
               (prompt-buffer-parts buf)
               '()))
         (guidance
           (if (and compos? (boundp (quote compos-direct-prompt-parts)))
               (compos-direct-prompt-parts)
               '())))
    (filter
      (lambda (part) (not (equal? (car (cdr part)) "")))
      (append
        guidance
        (list (list "mcp" note)
              (list "skills" sk))
        mode-parts))))

(define (chat-tool-system buf)
  (prompt-parts-text (chat-tool-system-parts buf)))

(domain! 'chat)
(effects! '(read))
(public! 'chat-tool-system-parts
  "(chat-tool-system-parts BUF) — named tool-prompt fragments in their exact send order")
(effects! '(write))

;; Which LLM surface does a preset command act on? The shared LLM session
;; layer owns this configuration; chat-mode and inline llm-mode are its UIs.
(define (llm-preset-target)
  (let ((cur (current-buffer)))
    (cond ((or (chat-buffer? cur) (minor-mode-on? cur "llm-mode")) cur)
          ((buffer-group cur) (group-chat (buffer-group cur)))
          (else #f))))

;; Is there a running ACP session here, whose tool list is pinned until it
;; restarts? The api lane answers #f: it reads its specs fresh every send.
(define (chat-presets-live-session? buf)
  (let ((slug (buffer-local-value 'agent-slug buf)))
    (and slug
         (not (connector-can? (or (buffer-local-value 'agent-connector buf)
                                  *default-connector*)
                              'stateless))
         (not (equal? (agent-status slug) 'dead))
         #t)))

;; What a preset change means where no ACP session pins the tool list.
(define (chat-presets-settled! buf)
  ;; Direct API chats freeze their tool specs for prompt-cache stability.
  ;; Selecting a preset is the user's explicit request to change that
  ;; surface, so make it effective on the very next turn. Plain llm-mode
  ;; buffers have no frozen list and already read live.
  (when (and (boundp (quote chat-adopt-live-tools!))
             (buffer-local-value 'chat-tool-specs buf))
    (chat-adopt-live-tools! buf))
  ;; A stateful llm-mode runtime mounted its MCP servers when the native
  ;; thread attached. Drop only the process; the next M-o resumes the same
  ;; Codex thread with the changed preset surface.
  (when (and (minor-mode-on? buf "llm-mode")
             (boundp (quote llm-mode-reset-runtime!)))
    (llm-mode-reset-runtime! buf #t)))

;; An ACP session's mcpServers are fixed at session/new, so changing a
;; preset under a live agent changes NOTHING until the session restarts —
;; a silent no-op reads as a broken feature. Mark the chat dirty, say so,
;; and let the next send reattach (the ordinary reconnect path: same
;; connector and model, transcript seeded, new server list). The api lane
;; needs none of this: its specs are read fresh at every send.
(define (chat-presets-changed! buf what)
  ;; the modeline names the tool surface — it follows every preset change
  (when (boundp (quote agent-update-modeline!)) (agent-update-modeline! buf))
  (if (chat-presets-live-session? buf)
      (begin
        (buffer-set-local! buf 'chat-mcp-dirty #t)
        (minibuffer-read
          (string-append what " — the agent's tools are fixed for this "
                         "session. Reconnect now? ")
          '("yes" "no")
          (lambda (answer)
            (if (equal? answer "yes")
                (begin
                  (chat-reattach-for-presets! buf)
                  (message (string-append what " — reconnected with the new tools")))
                (message (string-append
                           what " — takes effect on the next send"))))))
      (begin
        (chat-presets-settled! buf)
        (message (string-append what " for " buf)))))

;; The loaded presets set to exactly NAMES, as one change. A bundle names a
;; whole tool surface, so it lands whole — not as a run of toggles that each
;; stop to ask whether to reconnect. Answers #t when something changed; the
;; caller reconnects once, when the rest of the setup has landed too.
(define (chat-presets-set! buf names)
  (let ((wanted (if (member 'compos names) names (cons 'compos names)))
        (now (chat-presets-of buf)))
    (unless (null? (filter (lambda (p) (not (member p now))) wanted))
      (mcp-refuse-agent! 'chat-presets-set!))
    (if (and (= (length wanted) (length now))
             (null? (filter (lambda (p) (not (member p now))) wanted)))
        #f
        (begin
          (buffer-set-local! buf 'chat-presets wanted)
          (when (boundp (quote agent-update-modeline!)) (agent-update-modeline! buf))
          (for-each mcp-ensure! (chat-active-servers buf))
          (if (chat-presets-live-session? buf)
              (buffer-set-local! buf 'chat-mcp-dirty #t)
              (chat-presets-settled! buf))
          (when (boundp (quote workspace-llm-defaults-note!))
            (workspace-llm-defaults-note! buf))
          #t))))

;; kill + attach the same connector/model: a fresh session with the new
;; server list, seeded from the transcript so the conversation continues
(define (chat-reattach-for-presets! buf)
  (let ((slug (buffer-local-value 'agent-slug buf))
        (cname (or (buffer-local-value 'agent-connector buf) *default-connector*))
        (model (or (buffer-local-value 'agent-model buf) "")))
    (buffer-set-local! buf 'chat-mcp-dirty #f)
    (agent-reconnect! slug cname model)))

;; the next send honours a pending preset change before prompting
(define (chat-apply-pending-presets! buf)
  (when (buffer-local-value 'chat-mcp-dirty buf)
    (chat-reattach-for-presets! buf)))

;;; One preset switch for every UI. The M-x commands and the C-c b menu
;;; change the same buffer-local, start the same servers, and report the
;;; change the same way. A second copy of this logic is how one UI keeps a
;;; live agent and the other silently does not.

;; Every registered preset, each marked with its state in THIS session.
;; The glyphs are the MCP hub's: ● is on, ○ is off.
(define (chat-preset-candidates buf)
  ;; Named bundles first, then every server the MCP hub knows that no
  ;; bundle already names — so a server added with mcp-register! is
  ;; toggleable here without a define-preset!. A bundle's glyph tracks
  ;; whether it is loaded; a bare server's tracks whether it is active,
  ;; so a server a bundle pulls in reads on.
  (let* ((loaded (chat-presets-of buf))
         (active (chat-active-servers buf))
         (preset-names (map car *chat-presets*))
         (bundles
          (map (lambda (e)
                 (let ((name (car e)))
                   (list (symbol->string name)
                         (string-append (if (member name loaded) "● " "○ ")
                                        (plist-get (car (cdr e)) 'description)))))
               *chat-presets*))
         (servers
          (map (lambda (srv)
                 (let ((name (car srv)))
                   (list (symbol->string name)
                         (string-append (if (member name active) "● " "○ ") "server"))))
               (filter (lambda (srv) (not (member (car srv) preset-names)))
                       *mcp-registry*))))
    (append bundles servers)))

(define (chat-preset-on! buf name)
  (mcp-refuse-agent! 'chat-preset-on!)
  (unless (member name (chat-presets-of buf))
    (buffer-set-local! buf 'chat-presets (cons name (chat-presets-of buf))))
  (for-each mcp-ensure! (preset-servers name))
  (chat-presets-changed! buf (string-append "Preset " (symbol->string name) " on"))
  (when (boundp (quote workspace-llm-defaults-note!))
    (workspace-llm-defaults-note! buf)))

;; The editor bridge is infrastructure: chat-presets-of adds `compos` back
;; to every surface. Removing it would report a change that does not
;; happen, so say why instead.
(define (chat-preset-off! buf name)
  (if (equal? name 'compos)
      (message "The compos preset is the editor bridge — it stays on")
      (begin
        (buffer-set-local! buf 'chat-presets
          (remove (lambda (p) (equal? p name)) (chat-presets-of buf)))
        (chat-presets-changed! buf (string-append "Preset " (symbol->string name) " off"))
        (when (boundp (quote workspace-llm-defaults-note!))
          (workspace-llm-defaults-note! buf)))))

(define (chat-preset-toggle! buf name)
  (if (member name (chat-presets-of buf))
      (chat-preset-off! buf name)
      (chat-preset-on! buf name)))

(define-command "llm-set-preset" "Enable a tool preset (MCP servers) for this LLM session"
  (lambda ()
    (let ((buf (llm-preset-target)))
      (if (not buf)
          (message "No LLM session here — enable llm-mode first")
          (minibuffer-read "Set LLM preset: " (chat-preset-candidates buf)
            (lambda (name)
              (unless (equal? name "")
                (chat-preset-on! buf (string->symbol name)))))))))

(define-command "llm-unset-preset" "Disable a tool preset for this LLM session"
  (lambda ()
    (let ((buf (llm-preset-target)))
      (if (or (not buf) (null? (chat-presets-of buf)))
          (message "No presets loaded here")
          (minibuffer-read "Unload preset: "
            (map (lambda (p) (list (symbol->string p) "loaded")) (chat-presets-of buf))
            (lambda (name)
              (unless (equal? name "")
                (chat-preset-off! buf (string->symbol name)))))))))

;;; A preset for one use: it goes on now and off again when the next turn
;;; of the chat ends. The chat keeps (NAME . TURNS) in chat-presets-once,
;;; TURNS being its user turns when the preset went on, so a turn already
;;; in flight does not use up the one use. A preset that was on before
;;; stays on.

(define (chat-preset-once! buf name)
  (if (member name (chat-presets-of buf))
      (message (string-append "Preset " (symbol->string name) " is already on"))
      (begin
        (chat-preset-on! buf name)
        (buffer-set-local! buf 'chat-presets-once
          (cons (cons name (chat-turn-count buf))
                (or (buffer-local-value 'chat-presets-once buf) '())))
        (message (string-append "Preset " (symbol->string name) " on for the next turn")))))

(define (chat-presets-once-expire! buf)
  (let ((once (or (buffer-local-value 'chat-presets-once buf) '()))
        (turns (chat-turn-count buf)))
    (unless (null? once)
      (let ((used (filter (lambda (e) (> turns (cdr e))) once)))
        (buffer-set-local! buf 'chat-presets-once
          (filter (lambda (e) (<= turns (cdr e))) once))
        (for-each (lambda (e)
                    (when (member (car e) (chat-presets-of buf))
                      (chat-preset-off! buf (car e))))
                  used)))))

(add-hook! (list 'agent-turn-end "preset-once")
  (lambda (slug stop-reason ok?)
    (let ((buf (agent-buf slug)))
      (when (and buf (buffer-known? buf))
        (chat-presets-once-expire! buf)))))

(define-command "llm-set-preset-once" "Enable a tool preset for the next turn of this LLM session only"
  (lambda ()
    (let ((buf (llm-preset-target)))
      (if (not buf)
          (message "No LLM session here — enable llm-mode first")
          (minibuffer-read "Set LLM preset once: "
            (filter (lambda (c) (not (member (string->symbol (car c)) (chat-presets-of buf))))
                    (chat-preset-candidates buf))
            (lambda (name)
              (unless (equal? name "")
                (chat-preset-once! buf (string->symbol name)))))))))

;;; --- calling a tool -----------------------------------------------------------
;;; The chat tool loop calls MCP tools on its own, off this process. Every
;;; other caller — a command, a hook, an agent through the compos proxy —
;;; calls them here. mcp-call! connects the server first and waits for the
;;; handshake, because a caller that names a server means to use it.
;;;
;;;   (mcp-call! 'ats-ash "whoami" "{}")       waits, returns the text
;;;   (mcp-call! 'ats-ash "whoami" '() CB)     returns now, CB gets the text
;;;   (mcp-call! 'ats-ash "whoami" '() 5000)   waits 5 seconds, then fails
;;;
;;; ARGS is a JSON string or a plist ('(limit 5)). The fourth argument is a
;;; (lambda (ok text) ...) callback or a timeout in milliseconds. The
;;; waiting form stops the editor until the server answers, up to 25
;;; seconds — interactive code passes a callback instead.

;; 'compos is this editor served back to itself: the proxy answers
;; tools/list by calling the session over the socket, so a caller that
;; waits for its handshake INSIDE the session waits for itself. Nobody
;; needs to — a caller running Scheme already holds every tool that proxy
;; serves.
(define (mcp-self? name) (equal? name 'compos))

;; An agent's chat sees only the servers its bundle holds: the rest are
;; invisible to it, through Scheme as through its own tools. Outside a
;; chat, the user's own eval sees every server.
(define (mcp-visible? name)
  (let ((buf (current-buffer)))
    (or (mcp-self? name)
        (not (and buf (buffer-local-value 'agent-slug buf)))
        (and (member name (chat-active-servers buf)) #t))))

(define (mcp-invisible-note name)
  (string-append "mcp: " (symbol->string name) " is not in this chat's bundle"))

(define (mcp-call! name tool args &optional cb)
  (cond
    ((mcp-self? name)
     (message "mcp: compos is this editor — call its functions directly") #f)
    ((not (mcp-visible? name)) (mcp-invisible-note name))
    (else
        (mcp-ensure! name)
        (if cb
            (mcp-tool-call (symbol->string name) tool args cb)
            (mcp-tool-call (symbol->string name) tool args)))))

;; What a server serves, whether or not this chat can see it: (NAME
;; DESCRIPTION) per tool. It connects the server and waits, like mcp-call!:
;; a registered server that nobody called yet serves an empty list, and
;; that reads as an answer instead of as "not connected yet".
(define (mcp-tools name)
  (if (mcp-self? name)
      '()
      (begin
        (mcp-ensure! name)
        (mcp-await-ready (symbol->string name))
        (let ((d (conn-detail 'mcp (symbol->string name))))
          (if d (plist-get d 'tools) '())))))

;; ...and the arguments one tool takes, as its JSON schema. Without this a
;; model knows a tool's name and guesses its parameters; it went looking
;; for the schema in describe-function, which documents Scheme and knows
;; nothing about the server. mcp-tools/mcp-tool-schema are to a server what
;; apropos/describe-function are to the editor.
(define (mcp-tool-schema name tool)
  (if (not (mcp-visible? name))
      (mcp-invisible-note name)
      (mcp-tool-schema--visible name tool)))

(define (mcp-tool-schema--visible name tool)
  (unless (mcp-self? name)
    (mcp-ensure! name)
    (mcp-await-ready (symbol->string name)))
  (let* ((server (symbol->string name))
         (prefix (string-append "mcp__" server "__"))
         (n (string-length prefix)))
    (let loop ((ss (mcp-tool-specs (list server))))
      (cond ((null? ss) "")
            ((equal? (substring (car (car ss)) n (string-length (car (car ss)))) tool)
             (car (cdr (cdr (car ss)))))
            (else (loop (cdr ss)))))))

;; The note every tool-using model gets. A model knows only the tools it
;; holds: an assistant asked to "run whoami on ats-ash" read the name as a
;; hostname and reached for ssh, because nothing said the name belongs to
;; an MCP server. The shared browser prompt fragment exists for the same reason.
;; Search every registered server's tools by name and description. This is
;; apropos for MCP: the prompt carries the server names and this verb,
;; nothing more, and the model pulls the one tool it needs. Injecting 66
;; tool schemas into every send buys the same knowledge for tens of
;; thousands of tokens a turn.
;;
;; PATTERN is words separated by "|", matched case-insensitively against
;; the tool name and its description. Searching connects each registered
;; server, which is the point: the model asked.
(define (mcp-find pattern &optional server)
  (let ((words (map string-downcase (string-split (string-downcase pattern) "|")))
        (names (filter (lambda (n) (and (not (mcp-self? n)) (mcp-visible? n)))
                       (if server
                           (list server)
                           (map car (reverse *mcp-registry*))))))
    (fold (lambda (acc name) (append acc (mcp-find-in name words))) '() names)))

;; a search waits less than a call does: one server that will never answer
;; must not hold the search for the full call budget
(define *mcp-find-wait* 5000)

(define (mcp-find-in name words)
  (let ((server (symbol->string name)))
    (mcp-ensure! name)
    (mcp-await-ready server *mcp-find-wait*)
    (let ((d (conn-detail 'mcp server)))
      (if (not d)
          '()
          (filter (lambda (row) (mcp-find-hit? row words))
                  (map (lambda (t) (cons server t)) (plist-get d 'tools)))))))

(define (mcp-find-hit? row words)
  (let ((hay (string-downcase (string-append (car (cdr row)) " "
                                             (car (cdr (cdr row)))))))
    (let loop ((ws words))
      (cond ((null? ws) #f)
            ((string-contains? hay (car ws)) #t)
            (else (loop (cdr ws)))))))

;; SERVERS is the list this chat actually holds — its presets' servers,
;; not the editor's whole registry. Advertising a server the chat's tool
;; gate does not hold is worse than silence: the agent believes it has
;; tools it cannot call, and goes looking for the host by ssh.
(define (mcp-system-note servers)
  (let ((names (map symbol->string servers)))
    (if (null? names)
        ""
        (string-append
          "MCP servers registered in this editor: " (string-join names ", ")
          ". A name in that list is a server, not a host — never ssh to one, "
          "and never run a shell command to reach one. For compos editor, "
          "mail, and browser work, always use the compos MCP tools rather "
          "than a shell or host CLI; shell execution is intentionally "
          "disabled in this environment. Tools named mcp__SERVER__TOOL are "
          "already yours to call directly. Reuse editor APIs already named "
          "in the primer or an earlier result. For an unfamiliar operation, "
          "call the compos apropos tool once, then run the best hit's use "
          "expression with eval-scheme; do not repeat an equivalent search "
          "after a usable hit. A server "
          "whose tools you do not hold is three eval-scheme calls away, and "
          "nothing else in the editor API knows anything about it: "
          "(mcp-find \"words|more words\") searches those servers' tools by "
          "name and description and returns (SERVER TOOL DESCRIPTION) — "
          "start here, the way you start with apropos for the editor; "
          "(mcp-tool-schema 'SERVER \"TOOL\") gives that tool's JSON "
          "argument schema, which you read before calling and never guess; "
          "(mcp-call! 'SERVER \"TOOL\" \"JSON\") calls it and returns the "
          "text. describe-function and apropos document Scheme only."))))

;; the hub IS the status display — one line of echo area was a second,
;; worse rendering of the same thing
(define-command "mcp-status" "Show MCP server connections"
  (lambda () (run-command "mcp-hub")))

(category! 'mcp)
(public! 'mcp-register! "(mcp-register! 'name SPEC) — declare an MCP server (stdio or http). User only: a chat configures a server by writing this form into ~/.compos/ai-config.scm")
(public! 'mcp-ensure! "(mcp-ensure! 'name) — connect a registered MCP server if needed")
(public! 'preset-prompt! "(preset-prompt! 'name TEXT) — set a preset's prompt: a section every chat holding the preset gets")
(public! 'preset-prompt-parts "(preset-prompt-parts PRESETS) — the prompt sections PRESETS bring, as (NAME TEXT)")
(public! 'define-preset! "(define-preset! 'name DESC SERVERS [PROMPT] ['focus (NAME ...)]) — name a loadable tool collection, the prompt that says how to use it, and what apropos ranks first for it")
(public! 'preset-focus "(preset-focus PRESETS) — the names apropos ranks first for a chat holding PRESETS")
(public! 'chat-preset-candidates "(chat-preset-candidates BUF) — every preset as (NAME \"●|○ DESC\")")
(public! 'chat-preset-toggle! "(chat-preset-toggle! BUF 'name) — turn one preset on or off for a session")
(public! 'chat-presets-set! "(chat-presets-set! BUF '(name ...)) — set a session's whole tool surface at once; #t when it changed")
(public! 'mcp-call! "(mcp-call! 'name TOOL ARGS [CB]) — call one tool; ARGS is JSON text or a plist")
;; a tool of any server can reach out: fetch a URL, post a message
(catalog-meta! 'function "mcp-call!" 'domain 'mcp 'effects '(write external))
(public! 'mcp-tools "(mcp-tools 'name) — (TOOL DESCRIPTION) per tool an MCP server serves")
(public! 'mcp-find "(mcp-find \"words|words\" ['name]) — search MCP tools; gives (SERVER TOOL DESC)")
(public! 'mcp-tool-schema "(mcp-tool-schema 'name TOOL) — that tool's JSON argument schema")
(for-each (lambda (n) (catalog-meta! 'function n 'effects '(read external)))
  '("mcp-tools" "mcp-find" "mcp-tool-schema"))
(public! 'mcp-system-note "(mcp-system-note) — the line that tells a model which MCP servers exist")

;; Which servers exist is user config, not core: declare them with
;; mcp-register!/define-preset! in ~/.compos/ai-config.scm.

;;; --- ACP: agents get the same servers -----------------------------------------
;;; A registered server translates to an ACP session/new mcpServers entry,
;;; stdio and http alike; the caller (an agent thread's config, a chat's
;;; presets) decides which servers each agent session sees. mcp-acp-server
;;; resolves the whole spec once, so the adapter gets literal values and
;;; config files stay secret-free. The surface line shows the url the user
;;; wrote, cut at the query string: a key can ride there.

;; the editor itself as an MCP server: the daemon serves the define-tool!
;; registry on its MCP socket (Compos.Rpc.McpServer), so external agents
;; read and edit live buffers. Each agent starts compos-mcp-shim
;; (native/compos_mcp_shim, about 1 MB): it sends the agent's slug as the
;; first line, then copies stdio to that socket. The compos build makes
;; it, so it needs nothing installed. The socket is named, not defaulted:
;; a second daemon (COMPOS_HOME) listens on its own path, and its agents
;; must reach IT, not the default one.
(mcp-register! 'compos
  (list 'command (priv-path "native/compos-mcp-shim")
        'env (list 'COMPOS_MCP_SOCK (string-append (compos-socket-path) "-mcp"))))

;; A server the editor serves besides compos (tool-server!) goes through the
;; same shim; COMPOS_MCP_SURFACE names the server, and the daemon lists only
;; its tools on that connection.
(define (mcp-compos-surface-spec name)
  (list 'command (priv-path "native/compos-mcp-shim")
        'env (list 'COMPOS_MCP_SOCK (string-append (compos-socket-path) "-mcp")
                   'COMPOS_MCP_SURFACE name)
        'read-only #t))

;; page fetch over plain HTTP, served by web.scm
(mcp-register! 'fetch (mcp-compos-surface-spec "fetch"))

(define-preset! 'compos "Live compos editor tools" '(compos))
;; the short prompt of a chat that drives the editor: the builtin Driver
;; preset (chat-mode.scm *llm-builtin-bundles*) holds it
(define-preset! 'driver "The short prompt of a chat that drives the editor" '()
  (string-trim (or (read-file (string-append (compos-priv-dir) "/presets/driver.md")) "")))

;; a plist of string values -> ((NAME VALUE) ...). ACP asks for env and
;; headers in this shape, and the two differ only in name. The values are
;; literal already: mcp-acp-server resolves the whole spec once.
(define (mcp-acp-pairs plist)
  (let loop ((es (or plist '())) (acc '()))
    (if (null? es)
        (reverse acc)
        (loop (cdr (cdr es))
              (cons (list (symbol->string (car es)) (car (cdr es))) acc)))))

;; stdio and http both translate: the adapter starts a subprocess for the
;; first and opens a connection to the second. A spec with neither
;; 'command nor 'url is no server, and mcp-acp-servers drops it.
(define (mcp-acp-server name)
  (let* ((e (assoc name *mcp-registry*))
         (spec (and e (mcp-resolve-spec (car (cdr e))))))
    (cond ((not spec) #f)
          ((plist-get spec 'command)
           (list 'name (symbol->string name)
                 'command (plist-get spec 'command)
                 'args (or (plist-get spec 'args) '())
                 'env (mcp-acp-pairs (plist-get spec 'env))))
          ((plist-get spec 'url)
           (list 'name (symbol->string name)
                 'type (or (plist-get spec 'type) "http")
                 'url (plist-get spec 'url)
                 'headers (mcp-acp-pairs (plist-get spec 'headers))))
          (else #f))))

(define (mcp-acp-servers names)
  (filter (lambda (x) x) (map mcp-acp-server names)))

;; What a thread carries, read from the wire list and not from the model.
;; An ACP session fixes its mcpServers at session/new, so the answer is the
;; chat's presets, not the registry: a server the user registers later is
;; invisible to a running thread. Ask the agent and you get a guess.
;; The status column says nothing here on purpose. The adapter opens its
;; own connection to each server; the editor's client is a different
;; connection to the same server, and "ready" in one says nothing about
;; the other. This line reports what compos sent, which is the part compos
;; controls.
(define (mcp-acp-surface-line s)
  (string-append
    "  " (plist-get s 'name)
    (if (plist-get s 'url)
        (string-append "   http    " (mcp-url-shown (plist-get s 'url)))
        (string-append "   stdio   " (plist-get s 'command) " "
                       (string-join (or (plist-get s 'args) '()) " ")))
    "\n"))

;;; --- what the model holds -----------------------------------------------------
;;; Two questions, two buffers. *chat tools* lists the TOOLS the model can
;;; call, which is what a preset is for. *chat servers* lists the server
;;; configuration compos sent to an ACP agent, which is what to read when a
;;; tool is missing.

;; mcp__SERVER__tool names its server; every other name is the editor's own
(define (chat-tool-server name)
  (if (string-prefix? "mcp__" name)
      (let ((parts (string-split name "__")))
        (if (pair? (cdr parts)) (car (cdr parts)) "mcp"))
      "compos"))

;; the servers in force, in the order their tools arrive
(define (chat-tool-servers specs)
  (fold (lambda (acc s)
          (let ((server (chat-tool-server (car s))))
            (if (member server acc) acc (append acc (list server)))))
        '() specs))

;; one line of a description: a tool card that wraps to twenty lines hides
;; the next tool
(define (chat-tool-summary text)
  (let* ((first (car (string-split (or text "") "\n")))
         (n (string-length first)))
    (if (> n 96) (string-append (substring first 0 95) "…") first)))

(define (chat-tool-line spec)
  (string-append "  " (string-pad-right (car spec) 34) "  "
                 (chat-tool-summary (car (cdr spec))) "\n"))

;; a report is context, not a destination: it must never cover the chat
;; that asked for it (display-buffer honors this rule)

(define-command "chat-tool-list" "List the tools this chat's model holds"
  (lambda ()
    (let ((chat (llm-preset-target)))
      (if (not chat)
          (message "No LLM session here — open one with M-x chat first")
          (let* ((out "*chat tools*")
                 (frozen (buffer-local-value 'chat-tool-specs chat))
                 (specs (if (pair? frozen) frozen (chat-live-tool-specs chat)))
                 (state (cond ((not (pair? frozen)) "live — the next send freezes this list")
                              ((chat-tools-stale? chat) "stale — C-c t adopts the live list")
                              (else "frozen at the first send"))))
            (buffer-create out)
            (buffer-set-read-only! out #f)
            (buffer-delete-range! out 0 (buffer-size out))
            (buffer-append! out
              (string-append
                chat "\n"
                "presets: "
                (let ((ps (chat-presets-of chat)))
                  (if (null? ps) "none" (string-join (map symbol->string ps) ", ")))
                "\n"
                (number->string (length specs)) " tools · " state "\n"))
            (for-each
              (lambda (server)
                (buffer-append! out (string-append "\n" server "\n"))
                (for-each
                  (lambda (spec)
                    (when (equal? (chat-tool-server (car spec)) server)
                      (buffer-append! out (chat-tool-line spec))))
                  specs))
              (chat-tool-servers specs))
            (when (null? specs)
              (buffer-append! out "\nNo tools yet. Turn a preset on with C-c b.\n"))
            (buffer-set-read-only! out #t)
            (display-buffer out))))))

(define-command "chat-tool-surface" "Show the MCP servers this chat's agent holds"
  (lambda ()
    (let ((chat (llm-preset-target)))
      (if (not chat)
          (message "No chat here — open one with M-x chat first")
          (let ((out "*chat servers*")
                (servers (presets-acp-servers (chat-presets-of chat))))
            (buffer-create out)
            (buffer-set-read-only! out #f)
            (buffer-delete-range! out 0 (buffer-size out))
            (buffer-append! out
              (string-append
                chat "\n"
                "presets: "
                (let ((ps (chat-presets-of chat)))
                  (if (null? ps)
                      "none"
                      (string-join (map symbol->string ps) ", ")))
                (if (buffer-local-value 'chat-mcp-dirty chat)
                    "   (changed — reconnect to apply)"
                    "")
                "\n\n"))
            (for-each (lambda (s) (buffer-append! out (mcp-acp-surface-line s)))
                      servers)
            (buffer-append! out
              (string-append
                "\nThese servers are the whole surface. The claude-code "
                "connector sets strictMcpConfig, so the agent reads no "
                "MCP server from the user's own config.\n"))
            (buffer-set-read-only! out #t)
            (display-buffer out))))))

;; presets -> an agent session's entire server list. Callers pass
;; chat-presets-of, which guarantees the intrinsic compos editor bridge.
(define (presets-acp-servers presets)
  (mcp-acp-servers
    (fold (lambda (acc p)
            (fold (lambda (a s) (if (member s a) a (cons s a)))
                  acc (preset-servers p)))
          '() presets)))

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'chat)
(effects! '(read))
(public! 'chat-presets-of "(chat-presets-of BUF) — the presets chat BUF wears")
(public! 'preset-get "(preset-get NAME KEY) — the value of KEY in preset NAME")
