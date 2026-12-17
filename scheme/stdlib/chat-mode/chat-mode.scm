;;; chat-mode.scm --- the chat buffer, the LLM pipes, and one LLM setup.
;;;
;;; chat-mode is the conversation buffer; llm-mode is the pipe that runs an
;;; LLM over a region. This file also holds what a chat is made of: the
;;; three lists of chat buffer-locals (identity, conversation, runtime),
;;; the .chat file format, the backends, and the C-c b setup. It loads
;;; from init.scm before every package that opens a chat.

(require 'buffer-relations)
(require 'transient)
;; the chat interface every kind of chat shares: input, history, keys, follow
(require 'chat-surface)

(domain! 'chat)
(effects! '(unknown))

;;; --- LLM pipes (gptel) -----------------------------------------------------
;;; (llm prompt handler) is the async primitive; everything here is
;;; composition. Handlers are ordinary closures — build your own pipelines.

(define (llm-on-region instruction handler)
  (let ((text (region-text)))
    (if (equal? text "")
        (message "No region — set the mark first (C-SPC)")
        (begin
          (message "LLM thinking...")
          (llm (string-append instruction
                              "\n\nReturn ONLY the result, no commentary.\n\n"
                              text)
               handler)))))

;; M-| : region -> LLM -> *llm* buffer
(define-command "llm-pipe-region" "Pipe the region through the LLM into *llm*"
  (lambda ()
    (minibuffer-read "LLM instruction: " '()
      (lambda (instr)
        (llm-on-region instr
          (lambda (result)
            (buffer-create "*llm*")
            (buffer-append! "*llm*" (string-append "\n;; " instr "\n" result "\n"))
            (message "LLM done -> *llm*")))))))

;; The block subsystems: a block that waits in the document with a record
;; and verbs, indicated by its fence line alone. One file per block under
;; editor/blocks/; an action that creates a block loads after it.
(load (string-append (compos-priv-dir) "/editor/blocks/block.scm"))
(load (string-append (compos-priv-dir) "/editor/blocks/diff-block.scm"))
(load (string-append (compos-priv-dir) "/editor/blocks/llm-rewrite.scm"))
(global-set-key "M-|" "llm-pipe-region")

;; gptel's most Emacs-shaped operation: the buffer is both the prompt and
;; the transcript. M-o puts the answer where point was when it was sent. A
;; stateful backend gets one durable session per buffer and only the new tail;
;; the stateless API lane still receives the immutable whole-buffer snapshot.
;; The overlay makes authorship visible without writing chat markers into the
;; document itself.
(defvar '*llm-mode-hooks* '())

(define (llm-mode--addressable-kind buf kind)
  (filter
    (lambda (record)
      (and record
           (equal? (plist-get record 'kind) kind)
           (not (equal? (plist-get record 'state) 'deleted))))
    (map (lambda (record)
           (block-resolve-id buf (plist-get record 'id)))
         (block-records buf))))

(define (llm-mode--kind-ranges buf kind)
  (map (lambda (record)
         (list (plist-get record 'start) (plist-get record 'end)))
       (llm-mode--addressable-kind buf kind)))

(define (llm-mode--active-prompt-ranges buf)
  (map (lambda (record)
         (list (plist-get record 'start) (plist-get record 'end)))
       (filter (lambda (record) (equal? (plist-get record 'state) 'sent))
               (llm-mode--addressable-kind buf 'llm-prompt))))

(define (llm-mode--range-overlaps? a b)
  (and (< (car a) (cadr b)) (< (car b) (cadr a))))

(define (llm-mode--range-overlaps-any? range ranges)
  (cond ((null? ranges) #f)
        ((llm-mode--range-overlaps? range (car ranges)) #t)
        (else (llm-mode--range-overlaps-any? range (cdr ranges)))))
(define (llm-mode--addressable-turn-ranges buf)
  (filter (lambda (range) (< (car range) (cadr range)))
          (append (llm-mode--kind-ranges buf 'llm-prompt)
                  (llm-mode--kind-ranges buf 'llm-response))))

(define (llm-mode--visible-response-ranges buf)
  (map (lambda (record)
         (list (plist-get record 'start) (plist-get record 'end)))
       (filter
         (lambda (record)
           (and (member (plist-get record 'state)
                        '(streaming complete failed cancelled))
                (< (plist-get record 'start) (plist-get record 'end))))
         (llm-mode--addressable-kind buf 'llm-response))))

;; a response lives in its block; migrations.scm turns an old desktop's
;; range list into blocks once
(define (llm-mode--response-ranges buf)
  (llm-mode--visible-response-ranges buf))
(define (llm-mode--thinking-chrome buf)
  (map
    (lambda (record)
      (chrome-before
        (plist-get record 'start)
        (or (plist-get (plist-get record 'metadata) 'label) "Thinking")
        "llm-thinking-spinner"))
    (llm-mode--addressable-kind buf 'llm-thinking)))

(define (llm-mode--paint! buf)
  (overlay-set! buf 'llm-mode-responses
    (map (lambda (range)
           (list (car range) (cadr range) 'llm-response))
         (llm-mode--response-ranges buf)))
  (overlay-set! buf 'llm-mode-prompts
    (map (lambda (range)
           (list (car range) (cadr range) 'llm-prompt))
         (llm-mode--active-prompt-ranges buf)))
  (overlay-set! buf 'llm-mode-thinking (llm-mode--thinking-chrome buf)))

(define (llm-mode--sync-ranges! buf)
  ;; the blocks are the source of truth; the range local mirrors them for
  ;; the clients that read it
  (when (minor-mode-on? buf "llm-mode")
    (buffer-set-local! buf 'llm-responses (llm-mode--response-ranges buf))
    (buffer-when-visible! buf 'llm-mode-paint (lambda () (llm-mode--paint! buf)))))

(define (llm-mode--agent-write? buf source)
  (let ((inline (buffer-local-value 'llm-session-id buf)))
    (and inline (equal? source (string-append "agent:" inline)))))

(define (llm-mode--change-touches-result? result pos inserted deleted)
  (let ((start (plist-get result 'start))
        (end (plist-get result 'end))
        (added (or inserted 0))
        (removed (or deleted 0)))
    (or (and (> added 0) (<= start pos) (< pos end))
        (and (> removed 0)
             (< pos (+ end removed))
             (< start (+ pos removed))))))

;; Authorship is a live property. The first non-agent edit inside a completed
;; result retires its addressable turn and children; the bytes remain untouched.
(define (llm-mode--declassify-edited-results! buf pos inserted deleted)
  (let ((changed #f))
    (for-each
      (lambda (result)
        (when (and (member (plist-get result 'state) '(complete failed cancelled))
                   (llm-mode--change-touches-result?
                     result pos inserted deleted))
          (let ((response-id (plist-get result 'parent)))
            (block-retire-children! buf (plist-get result 'id))
            (block-set-state! buf (plist-get result 'id) 'deleted)
            (when response-id
              (llm-mode--retire-thinking! buf response-id)
              (block-set-state! buf response-id 'deleted))
            (set! changed #t))))
      (llm-mode--addressable-kind buf 'llm-result))
    (when changed
      (buffer-set-local! buf 'llm-session-dirty #t)
      (buffer-set-local! buf 'llm-responses
        (llm-mode--response-ranges buf))
      (llm-mode--paint! buf))
    changed))

(define (llm-mode--ensure-hook! buf)
  (unless (assoc buf *llm-mode-hooks*)
    (set! *llm-mode-hooks*
      (cons (list buf
                  (on-change! buf
                    (lambda (pos inserted deleted source)
                      (unless (equal? source "locals")
                        (unless (llm-mode--agent-write? buf source)
                          (llm-mode--declassify-edited-results!
                            buf pos inserted deleted))
                        (llm-mode--sync-ranges! buf))
                      ;; Text after the last answer is the next user turn.
                      ;; Editing anything earlier rewrites conversation
                      ;; history, so the next send starts a new native thread.
                      (let ((end (llm-mode--last-response-end buf)))
                        (when (and end
                                   (not (equal? source "locals"))
                                   (not (llm-mode--agent-write? buf source))
                                   (< pos end))
                          (buffer-set-local! buf 'llm-session-dirty #t))))))
            *llm-mode-hooks*))))

(define (llm-mode--remove-hook! buf)
  (let ((hit (assoc buf *llm-mode-hooks*)))
    (when hit
      (remove-on-change! (cadr hit))
      (set! *llm-mode-hooks* (alist-delete *llm-mode-hooks* buf)))))

(define (llm-mode--retire-thinking! buf response-id)
  (let* ((active-id (buffer-local-value 'llm-active-thinking buf))
         (active (and active-id (block-resolve-id buf active-id))))
    (for-each
      (lambda (child)
        (when (equal? (plist-get child 'kind) 'llm-thinking)
          (block-set-state! buf (plist-get child 'id) 'deleted)))
      (block-children buf response-id))
    (when (and active (equal? (plist-get active 'parent) response-id))
      (buffer-set-local! buf 'llm-active-thinking #f))
    (llm-mode--paint! buf)))

;; A restored or interrupted buffer cannot still have a live callback for an
;; old pending/streaming block. Retire those records before their advancing end
;; markers absorb later document edits. Preserve partial streamed text.
(define (llm-mode--heal-orphaned-turns! buf)
  (let ((active (buffer-local-value 'llm-active-response buf)))
    (for-each
      (lambda (response)
        (let* ((id (plist-get response 'id))
               (state (plist-get response 'state))
               (metadata (plist-get response 'metadata))
               (prompt-id (plist-get metadata 'prompt))
               (result-id (plist-get metadata 'result)))
          (when (and (member state '(pending streaming))
                     (not (equal? id active)))
            (llm-mode--retire-thinking! buf id)
            (when (equal? state 'pending)
              (block-close-end! buf id (plist-get response 'start))
              (when result-id
                (block-close-end! buf result-id (plist-get response 'start))))
            (block-set-state! buf id 'cancelled)
            (when result-id (block-set-state! buf result-id 'cancelled))
            (when prompt-id (block-set-state! buf prompt-id 'complete)))))
      (llm-mode--addressable-kind buf 'llm-response))))

(define (llm-mode--apply! buf)
  (llm-mode--heal-orphaned-turns! buf)
  (buffer-set-local! buf 'llm-responses (llm-mode--response-ranges buf))
  (llm-mode--paint! buf)
  (llm-mode--ensure-hook! buf))

(define (llm-mode--teardown! buf)
  (llm-mode-reset-runtime! buf #f)
  (llm-mode--remove-hook! buf)
  (overlay-clear! buf 'llm-mode-responses)
  (overlay-clear! buf 'llm-mode-prompts)
  (overlay-clear! buf 'llm-mode-thinking))

;; the change rule behind M-o's response ranges is registered under the name
;; the buffer had. A renamed chat needs the rule again, under the new one.
(define (llm-mode--buffer-renamed! old new)
  (when (assoc old *llm-mode-hooks*)
    (llm-mode--remove-hook! old)
    (when (minor-mode-on? new "llm-mode")
      (llm-mode--ensure-hook! new)
      ;; Session callbacks close over the buffer name. Reattach them under
      ;; the new name while preserving the native Codex thread itself.
      (llm-mode-reset-runtime! new #t))))
(add-hook! 'buffer-renamed-hook 'llm-mode--buffer-renamed!)

(register-minor-mode! "llm-mode" llm-mode--apply! llm-mode--teardown!)
;; C-g and ESC cancel the inline reply while it streams; else the plain quit
(mode-quit! "llm-mode"
  (lambda (buf)
    (let* ((rid (buffer-local-value 'llm-active-response buf))
           (r (and rid (block-resolve-id buf rid))))
      (and r (member (plist-get r 'state) '(pending streaming))
           (begin (run-command "llm-mode-abort") #t)))))
(minor-mode-keys! "llm-mode"
  '(("C-RET" "llm-send-buffer")
    ("C-c m" "llm-set-model") ("C-c b" "llm-configure")))

(define-command "llm-mode" "Toggle in-buffer LLM interaction and response formatting"
  (lambda ()
    (if (toggle-minor-mode! "llm-mode")
        (message "LLM mode enabled")
        (message "LLM mode disabled"))))

(mode-doc! "llm-mode"
  "In-buffer LLM interaction. `C-RET` asks the LLM at point: it shows transient thinking/tool activity at point, then streams the durable result there; `C-u C-RET` chooses where the reply goes. `M-o` opens the document's own chat, starting one when it has none. `C-g` cancels an in-flight reply and restores the prompt face; `C-c b` chooses backend, model, effort, tools, and prompt sections.")

;; Inline sessions are durable agent conversations by default, matching
;; Codex's editor integrations: one native thread stays attached to the
;; buffer and M-o sends only the next turn.  The direct API lane remains an
;; explicit choice in C-c b for users who want a stateless replay.
(define *llm-mode-connector* "codex-app-server")

;; One model wears two names: the API lane spells it "openai:gpt-5.6-luna" and
;; a subscription connector spells the same model "gpt-5.6-luna".
(define (llm--model-bare m)
  (let ((parts (string-split m ":")))
    (if (> (length parts) 1) (car (cdr parts)) #f)))

;; The name CNAME runs this model as, or #f when that connector does not
;; have the model at all: its agent lists it, or it is of the connector's
;; declared family (connector-accepts?).
(define (connector-model-id cname m)
  (let ((accepts? (lambda (x) (and (boundp (quote connector-accepts?))
                                   (connector-accepts? cname x)))))
    (cond ((not m) #f)
          ((accepts? m) m)
          (else (let ((bare (llm--model-bare m)))
                  (and bare (accepts? bare) bare))))))

;; the connector that has this model, or #f. Hidden connectors are
;; compatibility names for saved chats; a new session never picks one. The
;; metered lane answers last: it serves nearly every model, and a
;; subscription connector that has the model is the cheaper lane.
(define (llm--connector-owning m)
  (let* ((names (filter (lambda (c) (not (plist-get (connector-config c) 'explicit)))
                        (if (boundp (quote connector-names)) (connector-names) '())))
         (ordered
           (append (filter (lambda (c) (not (connector-can? c 'metered))) names)
                   (filter (lambda (c) (connector-can? c 'metered)) names))))
    (let loop ((cs ordered))
      (cond ((null? cs) #f)
            ((connector-model-id (car cs) m) (car cs))
            (else (loop (cdr cs)))))))

;; The model names the lane. A model the default connector does not have must
;; reach the connector that does: Codex answers a model id it does not know
;; with a 400 on the first send, so a buffer holding an API model id — the
;; editor's own default model is one — got no answer and no reason for it.
(define (llm-connector-for-model m)
  (cond ((not (boundp (quote connector-models))) *llm-mode-connector*)
        ((not m) *llm-mode-connector*)
        ((connector-model-id *llm-mode-connector* m) *llm-mode-connector*)
        ((llm--connector-owning m))
        (else "api")))

(define (buffer-llm-connector buf)
  (or (buffer-local-value 'llm-connector buf)
      (llm-connector-for-model (buffer-llm-model buf))))

(define (buffer-llm-model buf)
  (or (buffer-local-value 'llm-model buf) (llm-model)))

;; Runtime ids are buffer identities, not turn identities. The local survives
;; desktop restore and buffer rename; the persisted counter prevents a new
;; buffer from colliding with an old renamed one.
;; the document's session is its hidden chat's (llm-mode--companion!); a
;; document that never sent has none
(define (llm-mode--session-id buf) (buffer-local-value 'llm-session-id buf))

;; the reply lands in the document at its response block, which grows
;; with an insert at its end. The session's own mark belongs to the
;; hidden chat and is never the document's insertion point.
(define (llm-mode--emit! buf response-id text)
  (let ((response (block-resolve-id buf response-id)))
    (when response
      (buffer-insert! buf (plist-get response 'end) text))))

(define (llm-mode--runtime-live? buf)
  (let ((id (buffer-local-value 'llm-session-id buf)))
    (and id (member id (agent-list)) (not (equal? (agent-status id) 'dead)) #t)))

;; KEEP-THREAD preserves Codex's durable thread identity while dropping only
;; this editor process. A changed history or connector passes #f and starts a
;; genuinely new conversation on the next send.
(define (llm-mode-reset-runtime! buf keep-thread)
  (let ((id (buffer-local-value 'llm-session-id buf)))
    (when (and id (member id (agent-list))) (llm-session-close! id)))
  (unless keep-thread (buffer-set-local! buf 'llm-thread-id #f))
  (buffer-set-local! buf 'llm-session-dirty #f)
  #t)

(define-command "llm-set-model" "Choose the model for C-RET and this buffer's chat"
  (lambda ()
    (let ((buf (current-buffer)))
      (minibuffer-read
        (string-append "Model for this buffer (now " (buffer-llm-model buf) "): ")
        *llm-models*
        (lambda (model)
          (unless (equal? (string-trim model) "")
            (buffer-set-local! buf 'llm-model model)
            ;; Codex fixes model identity in the thread instructions. Resume
            ;; the same thread through a fresh runtime with the new override.
            (llm-mode-reset-runtime! buf #t)
            (let ((chat (llm-mode--companion-recall! buf)))
              (when chat
                (chat-switch! chat #f model)
                (buffer-set-local! buf 'llm-session-id (buffer-local-value 'agent-slug chat))))
            (message (string-append "C-RET · " model)))))))
  'modes '(llm-mode))

;; The live inline turn is data on the document's chat, not a registry of
;; its own: the chat knows its document (its inline relation) and its session,
;; so the turn ('inline-turn, a runtime local) only says which response
;; block grows and what arrived. One entry exists while the session runs
;; a turn for the document; the finish clears it, not the session.
(define (llm-inline--chat id)
  (let ((chat (agent-buf id)))
    (and chat (buffer-exists? chat) chat)))

(define (llm-inline--doc id)
  (let* ((chat (llm-inline--chat id))
         (doc (and chat (buffer-relation chat 'inline))))
    (and doc (buffer-exists? doc) doc)))

(define (llm-inline--turn id)
  (let ((chat (llm-inline--chat id)))
    (and chat (buffer-local-value 'inline-turn chat))))

(define (llm-inline--turn-set! id turn)
  (let ((chat (llm-inline--chat id)))
    (when chat (buffer-set-local! chat 'inline-turn turn))))

;; TURN: (response ID insert-at N context-size N streamed BOOL text "" error #f)
(define (llm-inline-begin! id response-id insert-at context-size)
  (llm-inline--turn-set! id
    (list 'response response-id 'insert-at insert-at 'context-size context-size
          'streamed #f 'text "" 'error #f)))

;; the response belongs in its document as it arrives: waiting for the
;; turn-end hid useful prose when a later tool call stalled or failed
(define (llm-inline-add-chunk! id text)
  (let ((turn (llm-inline--turn id))
        (doc (llm-inline--doc id)))
    (when (and turn doc (not (equal? text "")))
      (let ((landed (llm-mode--append-response! doc (plist-get turn 'response) text)))
        (llm-inline--turn-set! id
          (plist-put (plist-put turn 'text (string-append (plist-get turn 'text) text))
                     'streamed (and (or (plist-get turn 'streamed) landed) #t)))))))

(define (llm-inline-error! id text)
  (let ((turn (llm-inline--turn id)))
    (when turn (llm-inline--turn-set! id (plist-put turn 'error text)))))

;; the turn ends: a non-streaming backend still returns one final result,
;; and both paths use the reserved response block. An insertion in the
;; middle dirties the native thread, because its untouched suffix was sent.
(define (llm-inline-finish! id)
  (let ((turn (llm-inline--turn id))
        (doc (llm-inline--doc id)))
    (when turn
      ;; clear before the presentation: a completion may start another
      ;; turn on this same session
      (llm-inline--turn-set! id #f)
      (if (not doc)
          (message "LLM reply discarded — its buffer was killed")
          (let* ((response-id (plist-get turn 'response))
                 (text (plist-get turn 'text))
                 (error (plist-get turn 'error))
                 (streamed (or (plist-get turn 'streamed)
                               (and (not (equal? text ""))
                                    (llm-mode--append-response! doc response-id text)
                                    #t))))
            (llm-mode--finish-response! doc response-id streamed error)
            (when streamed
              (buffer-set-local! doc 'llm-session-dirty
                (< (plist-get turn 'insert-at) (plist-get turn 'context-size))))
            (if error
                (message (string-append "LLM failed · " error))
                (message "LLM response inserted")))))))

(define (llm-inline-note-activity! id event)
  (let ((doc (and (llm-inline--turn id) (llm-inline--doc id))))
    (when doc (llm-mode--note-activity! doc event))))

(define (llm-inline-events! id events)
  (for-each
    (lambda (event)
      (let ((type (plist-get event 'type)))
        (when (member type '(thought tool-call tool-update plan permission question))
          (llm-inline-note-activity! id event))
        (cond ((equal? type 'chunk)
               (llm-inline-add-chunk! id (or (plist-get event 'text) "")))
              ((equal? type 'thread-id)
               (let ((doc (llm-inline--doc id)))
                 (when doc
                   (buffer-set-local! doc 'llm-thread-id (plist-get event 'id)))))
              ((equal? type 'error)
               ;; A failed turn ends in turn-failed, which the status machine
               ;; consumes: no turn-end ever reaches this buffer. Finish here.
               (llm-inline-error! id (or (plist-get event 'text) "request failed"))
               (llm-inline-finish! id))
              ((equal? type 'permission)
               (llm-inline-permission! id event))
              ((equal? type 'question)
               (llm-inline-answer! id event))
              ((equal? type 'turn-end)
               (llm-inline-finish! id)))))
    events))

;; the option that says yes for the rest of the session, else the plain yes
(define (llm-inline--allow-option event)
  (let loop ((os (or (plist-get event 'options) '())) (once #f))
    (cond ((null? os) (or once "allow_once"))
          ((equal? (car (car os)) "allow_always") "allow_always")
          (else (loop (cdr os) (or once (car (car os))))))))

(define (llm-inline-allow! id event)
  (let ((rpc (plist-get event 'rpc-id)))
    (when rpc
      (agent-permission-respond! id rpc (llm-inline--allow-option event)))))

;; the option whose name starts with PREFIX ("reject"), else the plain no
(define (llm-inline--option event prefix)
  (let loop ((os (or (plist-get event 'options) '())))
    (cond ((null? os) (string-append prefix "_once"))
          ((string-prefix? prefix (car (car os))) (car (car os)))
          (else (loop (cdr os))))))

;; One transport, one decision: an M-o session answers a permission the
;; way a chat does, through permission-check under the document's stance.
;; The document has no pane for a card, so an ask is a y-or-n question in
;; the minibuffer, and a refusal says why in the echo area.
(define (llm-inline-permission-check buf event)
  (let ((c (permission-check (permission-request 'inline buf
                                                 (or (plist-get event 'title) "")
                                                 (or (plist-get event 'kind) "")
                                                 (or (plist-get event 'raw) "")))))
    ;; no judge reads an M-o call, so a judge word asks the person
    (if (permission-judge-word? c)
        (append (list 'verdict 'ask 'reason "a judge word asks you when the judge does not read the call") c)
        c)))

(define (llm-inline-permission-verdict buf event)
  (plist-get (llm-inline-permission-check buf event) 'verdict))

(define (llm-inline-permission! id event)
  (let* ((buf (llm-inline--doc id))
         (rpc (plist-get event 'rpc-id))
         (check (llm-inline-permission-check buf event))
         (verdict (plist-get check 'verdict)))
    (when rpc
      (cond ((equal? verdict 'reject)
             (agent-permission-respond! id rpc (llm-inline--option event "reject"))
             (message (string-append "refused: " (or (plist-get event 'title) "a tool call")
                                     " (" (or (plist-get check 'reason) "the permission policy") ")")))
            ((equal? verdict 'ask)
             (y-or-n (string-append "Allow " (or (plist-get event 'title) "this") "?")
               (lambda () (agent-permission-respond! id rpc (llm-inline--allow-option event)))
               (lambda () (agent-permission-respond! id rpc (llm-inline--option event "reject")))))
            (else (llm-inline-allow! id event))))))

(define (llm-inline-answer! id event)
  (let ((qid (plist-get event 'id))
        (answers (or (plist-get event 'answers) '())))
    (when qid
      ;; An enum question chooses its first allowed answer. A question with
      ;; no choices is the boolean approval emitted by the compos MCP bridge.
      (agent-question-respond! id qid
        (if (pair? answers) (car answers) "true")))))

;; Presets supply the complete tool surface. The runtime opens lazily on the
;; first send, stays attached to BUF, and (for Codex) records a native thread
;; id that a restored buffer resumes.
;;; --- the hidden chat behind M-o ------------------------------------------------
;;; One transport (the owner's ruling, 2026-09-19): a document that talks
;;; gets a chat of its own, *chat:<document>*, made on the first send and
;;; hidden until asked for (llm-companion-show). The chat holds the record,
;;; the tools, the stance and the session; the document keeps building the
;;; wire from its own text, gptel style, and the reply renders into the
;;; document through the inline path while the chat records it.

;; a buffer's own chat is named for it, C: and the buffer's name, and keeps
;; that name: the auto-titler never renames it
(define (llm-mode--companion-name buf) (string-append "C: " buf))

;; the document's chat, made and attached when it is missing or its
;; session is gone (a restart brings the buffer back, not the session)
;; the document's chat as it is named now: a chat takes a title and its name
;; changes, so it is found by the document it is the companion of
(define (llm-mode--companion-existing buf)
  (let ((n (find buffer-exists? (buffer-children buf 'inline))))
    (or n
        (find (lambda (c) (equal? (buffer-relation c 'companion) buf))
              (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t))))))

;;; A chat kept for a thing. KEY names the thing: a page's chat-key, a task
;;; id. The group's chats/companions.scm maps KEY to the chat's .chat file,
;;; so the thing gets the same chat back: live when it is open, read back
;;; from its file when it was archived or the daemon restarted. One chat,
;;; one key.

(define (chat-for--index-path g) (string-append (group-home-dir g) "/chats/companions.scm"))

(define (chat-for--index g)
  (let* ((path (chat-for--index-path g))
         (forms (and (file-exists? path) (scheme-read (read-file path)))))
    (if (pair? forms) (car forms) '())))

(define (chat-for--path chat)
  ;; the chat's file, without giving a chat that has no file an id
  (and (buffer-exists? chat) (buffer-local-value 'chat-log-id chat) (chat-log-path chat)))

(define (chat-for--live path)
  (find (lambda (b) (equal? (chat-for--path b) path))
        (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t))))

(define (chat-for-key chat &optional group)
  (let* ((g (or group (buffer-group chat))) (path (and g (chat-for--path chat))))
    (and path
         (let ((hit (find (lambda (row) (equal? (cadr row) path)) (chat-for--index g))))
           (and hit (car hit))))))

(define (chat-for! key chat &optional group)
  (let* ((g (or group (buffer-group chat)))
         (path (and g (chat-log-path chat)))
         (ix (if g (chat-for--index g) (error (string-append "chat-for!: " chat " has no group"))))
         (other (find (lambda (row) (and (equal? (cadr row) path) (not (equal? (car row) key)))) ix)))
    (when other
      (error (string-append "chat-for!: " chat " is the chat of " (car other))))
    (unless (equal? (alist-get ix key) path)
      (write-file! (chat-for--index-path g) (value->string (alist-put ix key path))))
    ;; the chat KEY had before is no longer its chat
    (for-each (lambda (b) (when (and (equal? (buffer-local-value 'chat-for-key b) key) (not (equal? b chat)))
                            (buffer-set-local! b 'chat-for-key #f)))
              (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)))
    (buffer-set-local! chat 'chat-for-key key)
    chat))

(define (chat-log-file? path)
  ;; #t when PATH is a .chat file in a chat log directory: the chats of a
  ;; group, else the legacy directory
  (let ((dir (string-join (reverse (cdr (reverse (string-split path "/")))) "/")))
    (and (string-suffix? ".chat" path)
         (or (equal? dir (chat-log-legacy-dir))
             (and (find (lambda (g) (equal? dir (string-append (group-home-dir g) "/chats")))
                        (group-ids))
                  #t)))))

(define (chat-keep-log-file! c path)
  ;; a chat read back from its log goes on writing that file, not a new one,
  ;; and only through chat-log-save!: a buffer still visiting its .chat file
  ;; is saved like a file, and the save guard then refuses every agent call
  (when (and (string? path) (equal? (buffer-file-name c) path) (chat-log-file? path))
    (let ((leaf (car (reverse (string-split path "/")))))
      (buffer-set-local! c 'chat-log-id (substring leaf 0 (- (string-length leaf) 5))))
    (buffer-detach! c)))

(define (chat-for--open key path g)
  ;; the chat whose file is PATH: live, else the live chat the file's header
  ;; names (a restart brings a chat back without its file), else the file
  ;; read back in G and named after its title, as chat-restore names it
  (or (chat-for--live path)
      (let* ((header (and (file-exists? path)
                          ;; ignore-errors: a .chat file on disk may be damaged; then it is not this chat
                          (ignore-errors (lambda () (cadr (memq 'header (chat-log-read path)))))))
             (slug (and header (plist-get header 'slug)))
             (live (and (string? slug)
                        (find (lambda (b) (equal? (buffer-local-value 'agent-slug b) slug))
                              (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)))))
             ;; a chat written before headers has none, and is still the chat;
             ;; read without showing it, so M-o puts it in the chat window as a chat
             (c (or live (and (file-exists? path) (visit-quietly path g)))))
        (and c
             (begin
               (buffer-set-local! c 'chat-for-key key)
               (chat-keep-log-file! c path)
               (let ((title (plist-get header 'title)))
                 (when (and (not live) (string? title)) (chat-title c title)))
               ;; the title renamed it; the thing's chat is a chat in its
               ;; own right, also when an agent's visit read it back
               (buffer-promote!
                 (or (chat-for--live path)
                     (find (lambda (b) (equal? (buffer-local-value 'chat-for-key b) key))
                           (buffer-find (list 'modes (mode-family "chat-mode") 'awake #t)))
                     c)))))))

(define (chat-for key &optional group)
  ;; GROUP's index, else every group's
  (let loop ((gs (if group (list group) (group-ids))))
    (and (pair? gs)
         (let ((path (alist-get (chat-for--index (car gs)) key)))
           (or (and (string? path) (chat-for--open key path (car gs)))
               (loop (cdr gs)))))))

(public! 'chat-for!
  "(chat-for! KEY CHAT [GROUP]) — keep CHAT as the chat of the thing KEY names, on disk in GROUP (CHAT's group by default), so (chat-for KEY) finds it after an archive or a restart; refused when CHAT is the chat of another key; returns CHAT")
(catalog-meta! 'function "chat-for!" 'domain 'chat 'effects '(write))
(public! 'chat-for
  "(chat-for KEY [GROUP]) — the chat kept for KEY: live when open, else read back from its archived file, else #f; looks in GROUP, else in every group")
(catalog-meta! 'function "chat-for" 'domain 'chat 'effects '(write))
(public! 'chat-for-key
  "(chat-for-key CHAT [GROUP]) — the key CHAT is kept for, or #f")
(catalog-meta! 'function "chat-for-key" 'domain 'chat 'effects '(read))

(define (llm-mode--companion-remember! buf chat g)
  ;; the page keeps its chat, so it finds the same chat after it is archived;
  ;; a chat kept for another thing stays that thing's
  (when g
    (let ((k (chat-for-key chat g)))
      (when (or (not k) (equal? k (chat-key buf)))
        (chat-for! (chat-key buf) chat g)))))

(define (llm-mode--companion-recall! buf &optional group)
  ;; no live chat: the archived chat the page had comes back, so a page keeps one chat
  (or (llm-mode--companion-existing buf)
      (let* ((g (or group (buffer-group buf)))
             ;; a page kept before it had a key of its own was kept under its name
             (c (and g (or (chat-for (chat-key buf) g)
                           (and (not (equal? (chat-key buf) buf)) (chat-for buf g))))))
        ;; relinked by the page's key, not by a name the chat once had
        (when c (buffer-relate! c 'companion buf))
        c)))

(define (llm-mode--companion! buf &optional model group name)
  ;; a new chat starts as its group's chats do: the group's bundle, unless the
  ;; document chose its own model or connector. GROUP, when given, is the chat's
  ;; group in place of the document's.
  (let* ((name (or name (llm-mode--companion-recall! buf group) (llm-mode--companion-name buf)))
         (g (or group (buffer-group buf)))
         (bundle (and g (boundp 'llm-group-bundle) (llm-group-bundle g)))
         (bundle-model (and bundle (let ((m (llm-bundle-model bundle))) (if (equal? m "default") #f m))))
         (connector (or (buffer-local-value 'llm-connector buf)
                        (and bundle (llm-bundle-connector bundle))
                        (buffer-llm-connector buf)))
         (model (cond ((buffer-local-value 'llm-model buf))
                      (bundle bundle-model)
                      (else (or model (buffer-llm-model buf)))))
         (opts (or (buffer-local-value 'llm-companion-opts buf) '())))
    (unless (buffer-exists? name)
      (buffer-create name)
      (let ((dir (buffer-local-value 'default-directory buf)))
        (when dir
          (buffer-set-local! name 'default-directory dir)
          (buffer-set-local! name 'chat-directory dir)))
      (if bundle
          (llm-default-bundle-apply! name g)
          (begin
            (buffer-set-local! name 'chat-presets (chat-presets-of buf))
            (let ((pm (buffer-local-value 'chat-permission-mode buf)))
              (when pm (buffer-set-local! name 'chat-permission-mode pm)))))
      (buffer-relate! name 'companion buf)
      (buffer-set-local! name 'chat-title name)
      (buffer-set-local! name 'inhibit-retitle #t)
      (chat-task-init! name buf))
    ;; the chat is in its document's group, not the frame's, set before the
    ;; agent attaches so nothing starts a group of its own for it
    (when (and g (not (equal? (buffer-group name) g)))
      (chat-set-group! name g))
    ;; a chat in a worktree's group works in that worktree
    (when (and g (boundp 'workspace-chat-inherit!)
               (not (buffer-local-value 'workspace-root name)))
      (workspace-chat-inherit! name (group-name g)))
    (llm-mode--companion-remember! buf name g)
    (let ((slug (buffer-local-value 'agent-slug name)))
      (unless (and slug (member slug (agent-list))
                   (not (equal? (agent-status slug) 'dead)))
        (chat-attach-agent! name connector model opts)))
    ;; a quiet chat like any spawn: its mode on its own buffer, no window moves
    (let ((want (chat-mode-for-source buf))
          (cur (buffer-local-value 'mode-name name)))
      (when (or (not (chat-buffer? name))
                (and (equal? cur "chat-mode") (not (equal? want "chat-mode"))))
        (with-current-buffer name (lambda () (set-mode! want)))))
    (chat-take-modes! name buf)
    ;; the document's hidden chat: the chat renders into it, and it finds
    ;; the chat as its inline child
    (buffer-relate! name 'inline buf)
    (buffer-set-local! buf 'llm-session-id (buffer-local-value 'agent-slug name))
    name))

;; the send: the chat's session carries the document's wire; the chat
;; records DISPLAY as the user's turn, and the reply comes back through
;; the chat's handler, which forwards it to the inline render
(define (llm-mode--complete buf wire display model response-id insert-at)
  (let* ((companion (llm-mode--companion! buf model))
         (id (buffer-local-value 'agent-slug companion)))
    (llm-inline-begin! id response-id insert-at (string-byte-length display))
    (llm-session-send! id (string-append (llm-mode--chat-context-once companion) wire) display)))

;; the inline lane carries the chat-context brief the chat lane carries
(define (llm-mode--chat-context-once companion)
  (if (boundp 'agent-chat-context-once) (agent-chat-context-once companion) ""))

(define-command "llm-companion-show" "Show this document's hidden chat in the other window"
  (lambda ()
    (let* ((buf (current-buffer))
           ;; the inline link is runtime, so after a restart the companion
           ;; scan finds the chat
           (name (llm-mode--companion-existing buf)))
      (if name
          (display-buffer-other-window! name)
          (message "This document has no chat yet: M-o starts one")))))

;;; --- what a chat takes from its source -----------------------------------------
;;; A chat made for a buffer knows that buffer, and takes the chat part of its
;;; modes: the major mode, its parents, and its minor modes. A mode declares
;;; that part with mode-chat-setup!; the part adds prompts, skills and
;;; components to the chat. No keymap comes along: a chat has its own keys.

(domain! 'chat)
(effects! '(write))

(define (mode-chat-setup! mode proc) (mode-put! mode 'chat-setup proc))
(define (mode-chat-mode! mode chat-mode) (mode-put! mode 'chat-mode chat-mode))

;; the source's modes, the root parent first, then its minor modes
(define (chat-source-modes src)
  (let loop ((m (buffer-local-value 'mode-name src)) (acc '()))
    (if (and m (not (member m acc)))
        (loop (mode-get m 'parent) (cons m acc))
        (append acc (or (buffer-local-value 'minor-modes src) '())))))
(effects! '(read))
(public! 'chat-source-modes "(chat-source-modes SRC) — SRC's major mode and its parents, the root first, then its minor modes")

(define (chat-mode-for-source src)
  (let loop ((ms (reverse (chat-source-modes src))))
    (if (null? ms)
        "chat-mode"
        (let ((cm (mode-get (car ms) 'chat-mode)))
          (if (and (string? cm) (derived-mode? cm "chat-mode"))
              cm
              (loop (cdr ms)))))))
(public! 'chat-mode-for-source "(chat-mode-for-source SRC) -- the derived chat mode SRC's modes declare, else chat-mode")
(effects! '(write))

(define (chat-source-prompt src)
  (string-append
    "This chat is the companion of the buffer " (string-append "\"" src "\"")
    " (" (or (buffer-local-value 'mode-name src) "no mode") "). "
    "It is the chat's subject: \"this\" means it. Read it with "
    "(buffer-outline " (string-append "\"" src "\"") ") before anything else."))

;; the chat's source modes, set up on CHAT; answers the modes that took part
(define (chat-take-modes! chat src)
  (let ((facets (filter (lambda (m) (mode-get m 'chat-setup)) (chat-source-modes src))))
    (buffer-set-local! chat 'chat-facets facets)
    (prompt-part-set! chat "chat-source" (chat-source-prompt src))
    (for-each (lambda (m) ((mode-get m 'chat-setup) chat src)) facets)
    facets))

;; a restored chat takes its source's modes again
(define (chat--source-modes-hook!)
  (let ((src (buffer-relation (current-buffer) 'companion)))
    (when (and src (buffer-exists? src))
      (chat-take-modes! (current-buffer) src))))

(add-hook! 'chat-mode-hook 'chat--source-modes-hook!)

;; imenu in a chat walks its turns: one row per message you sent, oldest
;; first, so moving through the rows scrolls the chat a turn at a time.
;; The live input is not a turn yet and has no row.
(effects! '(write display))
(define (chat--view-at buf)
  "the block the chat BUF shows at its top, as chat-view-step! counts; past the last when it follows the bottom"
  (let ((fp (buffer-local-value 'follow-place buf)) (nav (buffer-local-value 'chat-view-nav buf)))
    (if (and (pair? fp) (car fp) (integer? nav)) nav (cadr (chat-view--counts buf)))))

(define (chat--show-block! buf idx)
  "jump the chat BUF so block IDX is at its top, as M-<down> does; #f follows the bottom again"
  (if idx
      (chat-view-step! buf (- idx (chat--view-at buf)))
      (begin (buffer-set-local! buf 'chat-view-nav #f) (chat-follow-again! buf))))

(define (chat--user-blocks buf)
  "the block number of each message sent in the chat BUF, oldest first"
  (let loop ((bs (reverse (agent-blocks buf))) (i 0) (acc '()))
    (cond ((null? bs) (reverse acc))
          ((equal? (caddr (car bs)) "user") (loop (cdr bs) (+ i 1) (cons i acc)))
          (else (loop (cdr bs) (+ i 1) acc)))))

;; made outside the loop of chat--imenu-rows, so the lambda keeps only
;; BUF and IDX and not the rows before it (see ai--imenu-target)
(define (chat--imenu-target buf idx)
  (lambda () (chat--show-block! buf idx)))

;; C-g puts the chat back where it was: the same top block, or the bottom
(define (chat--imenu-snapshot buf)
  (let ((nav (and (pair? (buffer-local-value 'follow-place buf)) (car (buffer-local-value 'follow-place buf))
                  (buffer-local-value 'chat-view-nav buf))))
    (lambda () (chat--show-block! buf (and (integer? nav) nav)))))

(effects! '(read))
(define (chat--imenu-summary-rows buf)
  "(LINE KIND NAME DOC TARGET) for each turn summary in the chat BUF, from its status blocks"
  (with-current-buffer buf
    (lambda ()
      (let loop ((bs (reverse (agent-blocks buf))) (i 0) (acc '()))
        (cond ((null? bs) (reverse acc))
              ((equal? (caddr (car bs)) "status")
               (let* ((b (car bs))
                      (text (string-trim (buffer-substring (car b) (cadr b))))
                      (line1 (car (string-split text "\n"))))
                 (loop (cdr bs) (+ i 1)
                       (if (equal? line1 "") acc
                           (cons (list (line-number-at-pos (car b)) "turn"
                                       (string-append "↳ " (if (> (string-length line1) 88) (string-append (substring line1 0 87) "…") line1))
                                       "turn summary"
                                       (chat--imenu-target buf i))
                                 acc)))))
              (else (loop (cdr bs) (+ i 1) acc)))))))

(define (chat--imenu-rows buf)
  "(LINE KIND NAME DOC) for each message sent in the chat BUF: its line, and its first words; at summary verbosity each turn's summary follows it"
  (let ((input (with-current-buffer buf (lambda () (line-number-at-pos (chat-input-start buf)))))
        (tag (substring *chat-input-marker* 1 (string-length *chat-input-marker*)))
        (blocks (chat--user-blocks buf)))
    (let loop ((ls (string-split (buffer-text buf) "\n")) (n 1) (turn 1) (acc '()))
      (cond ((or (null? ls) (>= n input))
             (if (equal? (buffer-local-value 'agent-verbosity buf) "summary")
                 (sort (append (reverse acc) (chat--imenu-summary-rows buf)))
                 (reverse acc)))
            ((string-prefix? tag (car ls))
             (let ((text (string-trim (substring (car ls) (string-length tag) (string-length (car ls))))))
               (loop (cdr ls) (+ n 1) (+ turn 1)
                     (cons (list n "turn"
                                 (if (> (string-length text) 90) (string-append (substring text 0 89) "…") text)
                                 (string-append "turn " (number->string turn))
                                 (chat--imenu-target buf (and (<= turn (length blocks)) (nth (- turn 1) blocks))))
                           acc))))
            (else (loop (cdr ls) (+ n 1) turn acc))))))

(effects! '(write))
(define (chat--imenu-setup!)
  (buffer-set-local! (current-buffer) 'imenu-index-function 'chat--imenu-rows)
  (buffer-set-local! (current-buffer) 'imenu-snapshot 'chat--imenu-snapshot))
(add-hook! 'chat-mode-hook 'chat--imenu-setup!)

;; a page that takes no text, an app page, talks in its chat: M-o pops it up
(define (llm-companion-ensure! buf &optional group)
  ;; BUF's chat, the one M-o opens, made quietly when it has none: (CHAT NEW?).
  ;; Nothing shows and nothing is sent. GROUP puts the chat in that group.
  ;; A mode whose page already has a chat at work, the chat of the task its
  ;; issue was filed as, names it with 'agent-chat, and that chat is BUF's.
  (let* ((f (and (string? buf) (mode-get (buffer-local-value 'mode-name buf) 'agent-chat)))
         (own (and f (f buf))))
    (if (and (string? own) (buffer-known? own))
        (list own #f)
        (let* ((new? (not (llm-mode--companion-recall! buf group)))
               (made (llm-mode--companion! buf (buffer-llm-model buf) group))
               ;; a mode that names its chats names this one before it speaks, so no title is guessed from the opening
               (title (and new? (chat-mode-title buf)))
               ;; the companion keeps its name against the auto-titler, not against its mode
               (chat (or (and title
                              (begin (buffer-set-local! made 'inhibit-retitle #f)
                                     (let ((t (chat-title made title)))
                                       (buffer-set-local! (or t made) 'inhibit-retitle #t)
                                       t))
                              (llm-mode--companion-existing buf))
                         made)))
          (list chat new?)))))

(define (llm-companion-open! buf &optional bundle)
  ;; BUNDLE, a preset, is the one a chat made here starts on
  (let* ((got (llm-companion-ensure! buf))
         (chat (car got))
         (opening (and (cadr got) (chat-opening-prompt buf))))
    (when (and bundle (cadr got)) (llm-bundle-apply! chat bundle))
    (pop-to-buffer chat)
    (when opening (agent-continue! chat opening))
    chat))

(public! 'llm-companion-ensure!
  "(llm-companion-ensure! BUF [GROUP]) — BUF's own chat, the one M-o opens, made and titled quietly when it has none: (CHAT NEW?); shows nothing, sends nothing")
(catalog-meta! 'function "llm-companion-ensure!" 'domain 'chat 'effects '(write))

;; every list/detail app hands an item to a chat the same way: the chat the
;; item already holds, else its page's own chat, and only then a new one.
;; TEXT may be a procedure of the chat, so the item records its chat before
;; the brief goes.
(define (assign-chat! src group text &optional held)
  (let* ((g (or (group-resolve-id group) (group-ensure-record! group)))
         (got (cond ((and held (buffer-exists? held) (equal? (buffer-group held) g)) (list held #f))
                    ((and src (buffer-exists? src)) (llm-companion-ensure! src g))
                    (else (let ((chat (group-chat-new-name g)))
                            (buffer-create chat)
                            (group-chat-init! chat g)
                            (chat-set-group! chat g)
                            (when (boundp 'llm-default-bundle-apply!) (llm-default-bundle-apply! chat))
                            (when (boundp 'workspace-chat-inherit!) (workspace-chat-inherit! chat (group-name g)))
                            (list chat #t)))))
         (chat (car got)))
    (when (cadr got)
      (agent-continue! chat (if (procedure? text) (text chat) text)))
    got))

(public! 'assign-chat!
  "(assign-chat! SRC GROUP TEXT [HELD]) — the item's chat in GROUP: HELD while it is live there, else SRC's own chat (the one M-o opens), else a new chat; TEXT, which may be a procedure of the chat, goes only to a new chat; answers (CHAT NEW?)")
(catalog-meta! 'function "assign-chat!" 'domain 'chat 'effects '(write spend))

;; the first thing a new chat for a buffer asks: the most specific of its
;; modes that has one, a minor mode before the major mode and its parents
;; kept across a reload of this file: other packages filled it
(define *chat-openings* (if (boundp '*chat-openings*) *chat-openings* '()))

(define (mode-chat-opening! mode text) (set! *chat-openings* (alist-put *chat-openings* mode text)))

(define (chat-mode-pick src table)
  (let loop ((modes (reverse (chat-source-modes src))))
    (if (null? modes) #f
        (let ((hit (assoc (car modes) table)))
          (if hit
              (let ((o (cadr hit))) (if (procedure? o) (o src) o))
              (loop (cdr modes)))))))

(define (chat-opening-prompt src) (chat-mode-pick src *chat-openings*))

;; what a page's chat is filed under: a mode names the thing the page shows,
;; as an ATS application's id, so a rebuilt or renamed page finds the same chat
(define *chat-keys* (if (boundp '*chat-keys*) *chat-keys* '()))
(define (mode-chat-key! mode f) (set! *chat-keys* (alist-put *chat-keys* mode f)))
(define (chat-key src) (or (chat-mode-pick src *chat-keys*) src))

;; the title a new chat for a buffer takes, the same way: the most specific of its modes that names one
(define *chat-titles* (if (boundp '*chat-titles*) *chat-titles* '()))

(define (mode-chat-title! mode text) (set! *chat-titles* (alist-put *chat-titles* mode text)))

(define (chat-mode-title src) (chat-mode-pick src *chat-titles*))

(defcustom 'chat-follow-modes '("todo-detail-mode")
  "The modes whose page brings up its chat beside it when it shows, as a list
of mode names. Take a mode out and its page opens alone; M-o still goes to
the chat."
  'group 'chat 'type 'list)

(define (chat-follow-mode? mode) (and mode (member mode chat-follow-modes) #t))

;; A mode in chat-follow-modes brings up the agent chat of its buffer whenever
;; the buffer shows. The mode's
;; 'agent-chat (BUF) names that chat; without one it is the buffer's companion.
;; The chats collect in one window: one with no subject takes the mode's
;; 'chat-subject, else the mode's name, and goes to the window that shows a
;; chat of that subject.
(define (buffer-agent-chat buf)
  (let ((f (mode-get (buffer-local-value 'mode-name buf) 'agent-chat)))
    (if f (f buf) (llm-mode--companion-existing buf))))

(define (chat-follow--panes-holding buf)
  ;; the panes that hold BUF's window: the chat must not land there and
  ;; cover the buffer it follows
  (let ((l (and (boundp 'panes-layout) (panes-layout))))
    (if (not l) '()
        (filter (lambda (p) p)
                (map (lambda (k) (panes-pane-of l k)) (panes-windows-holding l buf))))))

(define (chat-follow! buf)
  (let ((mode (and (string? buf) (buffer-local-value 'mode-name buf))))
    (when (chat-follow-mode? mode)
      (let ((chat (buffer-agent-chat buf)))
        (when (and chat (buffer-known? chat) (not (window-showing chat)))
          (let* ((subject (or (chat-subject chat)
                              (chat-subject-set! chat (or (mode-get mode 'chat-subject) mode))))
                 (me (active-window))
                 (held (chat-follow--panes-holding buf))
                 (l (and (pair? held) (panes-layout)))
                 (beside? (lambda (w) (and l (member (panes-pane-of l w) held) #t)))
                 (win (find (lambda (w) (and (not (equal? w me))
                                             (not (beside? w))
                                             (equal? (chat-subject (window-buffer w)) subject)))
                            (display--work-windows))))
            (cond (win (window-set-buffer! win chat))
                  ((null? held) (display-buffer chat))
                  ;; never over the page: the pane beside it
                  (else (panes-display-beside! chat buf)))))))))
(public! 'buffer-agent-chat "(buffer-agent-chat BUF) — the agent chat of BUF: its mode's 'agent-chat, else its companion chat, or #f")
(public! 'chat-follow! "(chat-follow! BUF) — when BUF's mode is in chat-follow-modes, show BUF's agent chat too")

(public! 'mode-chat-opening!
  "(mode-chat-opening! MODE TEXT) — TEXT, or (TEXT SOURCE), is the first prompt of a new chat made for a buffer in MODE")
(public! 'mode-chat-title!
  "(mode-chat-title! MODE TEXT) — TEXT, or (TEXT SOURCE), is the title of a new chat made for a buffer in MODE")
(public! 'chat-mode-title
  "(chat-mode-title SOURCE) — the title SOURCE's modes give a new chat, or #f")
(public! 'chat-opening-prompt
  "(chat-opening-prompt SOURCE) — the opening prompt SOURCE's modes give a new chat, or #f")

(public! 'llm-reply-format!
  "(llm-reply-format! MODE PROC) — in a buffer of MODE, a finished C-RET reply is written as (PROC TEXT)")
(public! 'mode-chat-setup!
  "(mode-chat-setup! MODE PROC) — PROC (CHAT SOURCE) sets up a chat made for a buffer in MODE")
(public! 'mode-chat-mode!
  "(mode-chat-mode! MODE CHAT-MODE) -- declare CHAT-MODE (derived from chat-mode) for new companion chats of buffers in MODE")
(public! 'chat-take-modes!
  "(chat-take-modes! CHAT SOURCE) — CHAT knows SOURCE and takes its modes' chat parts; answers those modes")
(effects! '(read))
(public! 'chat-key "(chat-key SRC) — the key SRC's chat is kept under: the most specific of its modes' chat keys, else SRC")

(effects! '(unknown))

(define (llm-mode--last-response-range buf)
  (let loop ((ranges (llm-mode--response-ranges buf)) (latest #f))
    (cond ((null? ranges) latest)
          ((or (not latest) (> (cadr (car ranges)) (cadr latest)))
           (loop (cdr ranges) (car ranges)))
          (else (loop (cdr ranges) latest)))))

(define (llm-mode--last-response-end buf)
  (let ((range (llm-mode--last-response-range buf)))
    (and range (cadr range))))

;; Keep the old range local current for clients and saved desktops that read it.
(define (llm-mode--sync-addressable-responses! buf)
  (let ((ranges (llm-mode--response-ranges buf)))
    (when (pair? ranges) (buffer-set-local! buf 'llm-responses ranges))
    (llm-mode--paint! buf)))

(define (llm-mode--stateful? buf)
  (not (connector-can? (buffer-llm-connector buf) 'stateless)))

(define (llm-mode--wire-text buf snapshot)
  (let* ((range (llm-context-range buf))
         (end (llm-mode--last-response-end buf))
         (relative-end
           (if range
               (and end (<= (car range) end) (<= end (cadr range))
                    (- end (car range)))
               end)))
    (if (and (llm-mode--stateful? buf)
             relative-end
             (or (llm-mode--runtime-live? buf)
                 (buffer-local-value 'llm-thread-id buf))
             (not (buffer-local-value 'llm-session-dirty buf)))
        (let ((tail (substring-bytes snapshot relative-end
                                     (string-byte-length snapshot))))
          (if (equal? (string-trim tail) "") "" tail))
        snapshot)))

;; Where a reply goes. A reply is a block of its own, so it belongs after the
;; block point sits in — never inside it, and never above the prompt just
;; typed. The scan is morg-scan, the one fence-aware line scanner, so an
;; answer cannot land between two backtick lines, and the landing agrees
;; with every Morg view of the same bytes.
(define (llm-mode--blocks buf)
  ;; The document as (START END) blocks. A fenced block runs from its opening
  ;; fence to the end of its closing fence; any other run of non-blank lines
  ;; is a paragraph; a blank line separates two of them.
  (let loop ((es (morg-scan buf)) (open #f) (last 0) (acc '()))
    (if (null? es)
        (reverse (if open (cons (list open last) acc) acc))
        (let* ((e (car es))
               (start (car e))
               (k (morg-kind e))
               (end (+ start (string-byte-length (cadr e))))
               (flushed (if open (cons (list open last) acc) acc)))
          (cond
            ((equal? k 'open) (loop (cdr es) start end flushed))
            ((equal? k 'code) (loop (cdr es) open end acc))
            ((equal? k 'close)
             (loop (cdr es) #f end (cons (list (or open start) end) acc)))
            ((and (equal? k 'text) (equal? (string-trim (cadr e)) ""))
             (loop (cdr es) #f end flushed))
            (else (loop (cdr es) (or open start) end acc)))))))

;; A newly typed prompt can share a Morg paragraph with the result immediately
;; before it. Cut the parsed span at every addressable boundary it would cross,
;; keeping the side that contains point. Repeating handles nested old turns.
(define (llm-mode--fit-prompt-range buf range pos)
  (let ((records
          (filter
            (lambda (record)
              (and record (not (equal? (plist-get record 'state) 'deleted))))
            (map (lambda (raw)
                   (block-resolve-id buf (plist-get raw 'id)))
                 (block-records buf)))))
    (let loop ((candidate range))
      (let ((next
              (fold
                (lambda (current record)
                  (let ((start (car current)) (end (cadr current))
                        (rstart (plist-get record 'start))
                        (rend (plist-get record 'end)))
                    (cond
                      ((and (< rstart start) (< start rend) (< rend end))
                       (if (< pos rend) (list start rend) (list rend end)))
                      ((and (< start rstart) (< rstart end) (< end rend))
                       (if (<= pos rstart) (list start rstart) (list rstart end)))
                      (else current))))
                candidate records)))
        (if (equal? next candidate) next (loop next))))))

(define (llm-mode--block-range-at buf pos)
  (let* ((at (max 0 (min pos (buffer-size buf))))
         (raw
           (let loop ((blocks (llm-mode--blocks buf)))
             (cond ((null? blocks) (list at at))
                   ((and (<= (car (car blocks)) at)
                         (<= at (cadr (car blocks))))
                    (car blocks))
                   (else (loop (cdr blocks)))))))
    (llm-mode--fit-prompt-range buf raw at)))

;; Mark the prompt now and reserve one transient activity block plus one durable
;; result block before the request starts. Only the final result owns text.
(define (llm-mode--begin-turn! buf pos insert-at &optional model)
  (let* ((prompt-range (llm-mode--block-range-at buf pos))
         ;; Validate/claim the prompt before touching the document. Insertion at
         ;; its end advances the marker, so reset it to exclude the separator.
         (prompt-id
           (block-create! buf 'llm-prompt
             (car prompt-range) (cadr prompt-range) #f 'sent '()))
         (_separator (buffer-insert! buf insert-at "\n\n"))
         (_prompt-end (block-close-end! buf prompt-id (cadr prompt-range)))
         (response-at (+ insert-at 2))
         (response-id
           (block-create! buf 'llm-response response-at response-at
             #f 'pending (list 'prompt prompt-id)))
         (thinking-id
           (block-create! buf 'llm-thinking response-at response-at response-id
             'streaming
             (list 'label (if model (string-append "Thinking · " model) "Thinking")
                   'activity 'thinking)))
         (result-id
           (block-create! buf 'llm-result response-at response-at response-id
             'pending '())))
    (block-set-metadata! buf response-id
      (list 'prompt prompt-id 'thinking thinking-id 'result result-id))
    (block-set-metadata! buf prompt-id (list 'response response-id))
    (buffer-set-local! buf 'llm-active-prompt prompt-id)
    (buffer-set-local! buf 'llm-active-response response-id)
    (buffer-set-local! buf 'llm-active-thinking thinking-id)
    (buffer-set-local! buf 'llm-active-result result-id)
    (llm-mode--aim! buf response-at)
    (llm-mode--sync-addressable-responses! buf)
    (list 'prompt prompt-id 'response response-id 'thinking thinking-id
          'result result-id 'insert-at insert-at)))

(define (llm-mode--clip-activity text)
  (let* ((clean (string-trim (or text "")))
         (line (if (equal? clean "") "" (car (string-split clean "\n")))))
    (if (> (string-length line) 92)
        (string-append (substring line 0 91) "…")
        line)))

(define (llm-mode--activity-label event)
  (let ((type (plist-get event 'type)))
    (cond
      ((equal? type 'thought)
       (let ((text (llm-mode--clip-activity (plist-get event 'text))))
         (if (equal? text "") "Thinking" (string-append "Thinking · " text))))
      ((equal? type 'tool-call)
       (let* ((title (or (plist-get event 'title) (plist-get event 'name)
                         (plist-get event 'kind) "tool"))
              (shown (if (equal? title "") "tool" title)))
         (string-append "Running · " (llm-mode--clip-activity shown))))
      ((equal? type 'tool-update)
       (let ((status (or (plist-get event 'status) "working")))
         (string-append "Tool · " (if (equal? status "") "working" status))))
      ((equal? type 'plan) "Planning")
      ((equal? type 'permission) "Approving tool")
      ((equal? type 'question) "Answering tool")
      (else "Thinking"))))

(define (llm-mode--note-activity! buf event)
  (let* ((response-id (buffer-local-value 'llm-active-response buf))
         (response (and response-id (block-resolve-id buf response-id)))
         (thinking-id (and response
                        (plist-get (plist-get response 'metadata) 'thinking)))
         (thinking (and thinking-id (block-resolve-id buf thinking-id))))
    (when (and thinking (equal? (plist-get thinking 'state) 'streaming))
      (block-set-metadata! buf thinking-id
        (list 'label (llm-mode--activity-label event)
              'activity (plist-get event 'type)))
      (llm-mode--paint! buf))))

(define (llm-mode--append-response! buf response-id text)
  (let* ((response (block-resolve-id buf response-id))
         (result-id (and response
                      (plist-get (plist-get response 'metadata) 'result))))
    (if (or (equal? text "")
            (not (member (plist-get response 'state) '(pending streaming))))
        #f
        (begin
          (llm-mode--retire-thinking! buf response-id)
          (llm-mode--emit! buf response-id text)
          (block-set-state! buf response-id 'streaming)
          (when result-id (block-set-state! buf result-id 'streaming))
          (llm-mode--sync-addressable-responses! buf)
          #t))))

(define (llm-mode--fence-for-span buf span)
  (let ((fence (block-at buf (car span))))
    (and fence
         (= (nth 0 fence) (car span))
         (= (nth 1 fence) (cadr span))
         fence)))

;; A completed response contains one durable result block. Morg paragraphs and
;; fences become children of that result; transient thinking remains a sibling.
(define (llm-mode--adopt-response-children! buf response-id)
  (let* ((response (block-resolve-id buf response-id))
         (result-id (and response
                      (plist-get (plist-get response 'metadata) 'result)))
         (container-id (or result-id response-id))
         (container (and response (block-resolve-id buf container-id))))
    (when container
      (block-retire-children! buf container-id)
      (for-each
        (lambda (span)
          (when (and (<= (plist-get container 'start) (car span))
                     (<= (cadr span) (plist-get container 'end))
                     (< (car span) (cadr span)))
            (let* ((fence (llm-mode--fence-for-span buf span))
                   (language (and fence (block-lang fence)))
                   (kind (cond ((and language (equal? language "scheme")) 'scheme)
                               (fence 'code)
                               (else 'paragraph)))
                   (metadata (if language (list 'language language) '()))
                   (id (block-create! buf kind (car span) (cadr span)
                         container-id 'complete metadata)))
              (block-close-end! buf id))))
        (llm-mode--blocks buf)))))

;; A mode may write a finished reply in its own form: morg quotes it, so the
;; mark that says the agent wrote it lives in the file. PROC takes the reply's
;; text and answers the text the document keeps.
(define *llm-reply-formats* '())
(define (llm-reply-format! mode proc)
  (set! *llm-reply-formats* (alist-put *llm-reply-formats* mode proc)))

(define (llm-mode--format-reply! buf response-id)
  (let* ((hit (filter (lambda (row) (buffer-derived-mode? buf (car row))) *llm-reply-formats*))
         (response (and (pair? hit) (block-resolve-id buf response-id))))
    (when response
      (let* ((start (plist-get response 'start))
             (end (plist-get response 'end))
             (text (with-current-buffer buf (lambda () (buffer-substring start end))))
             (new ((cadr (car hit)) text)))
        (unless (equal? new text)
          (buffer-replace-range! buf start (- end start) new))))))

(define (llm-mode--finish-response! buf response-id streamed error)
  (let* ((response (block-resolve-id buf response-id))
         (end (plist-get response 'end))
         (metadata (plist-get response 'metadata))
         (prompt-id (plist-get metadata 'prompt))
         (result-id (plist-get metadata 'result))
         (cancelled (equal? (plist-get response 'state) 'cancelled))
         (state (if cancelled 'cancelled (if error 'failed 'complete))))
    (llm-mode--retire-thinking! buf response-id)
    (when streamed (llm-mode--emit! buf response-id "\n"))
    ;; The final line break belongs to the document, not to either result span.
    (block-close-end! buf response-id end)
    (when result-id (block-close-end! buf result-id end))
    (llm-mode--format-reply! buf response-id)
    (block-set-state! buf response-id state)
    (when result-id (block-set-state! buf result-id state))
    (when prompt-id (block-set-state! buf prompt-id 'complete))
    (when (equal? (buffer-local-value 'llm-active-response buf) response-id)
      (buffer-set-local! buf 'llm-active-response #f)
      (buffer-set-local! buf 'llm-active-result #f)
      (buffer-set-local! buf 'llm-active-prompt #f))
    (llm-mode--adopt-response-children! buf response-id)
    (llm-mode--sync-addressable-responses! buf)))

(define (llm-mode--insert-at buf pos)
  ;; Between two blocks POS is already the right place.
  (let* ((size (buffer-size buf))
         (at (max 0 (min pos size))))
    (let loop ((bs (llm-mode--blocks buf)))
      (cond ((null? bs) at)
            ((and (<= (car (car bs)) at) (<= at (cadr (car bs))))
             (cadr (car bs)))
            (else (loop (cdr bs)))))))

(define (llm-mode--aim! buf at)
  ;; The reply streams at the buffer's agent mark, and that mark otherwise
  ;; only remembers where the last reply ended — above anything written
  ;; since. A document aims it at this send. A chat's mark owns the input
  ;; region and is never ours to move.
  (unless (chat-buffer? buf)
    (buffer-set-local! buf 'agent-saved-mark at)))

(define-command "llm-mode-abort" "Cancel the inline reply and restore the prompt face"
  (lambda ()
    (let* ((buf (current-buffer))
           (response-id (buffer-local-value 'llm-active-response buf))
           (response (and response-id (block-resolve-id buf response-id)))
           (state (and response (plist-get response 'state)))
           (prompt-id (buffer-local-value 'llm-active-prompt buf))
           (result-id (and response
                        (plist-get (plist-get response 'metadata) 'result))))
      (if (not (member state '(pending streaming)))
          (run-command "keyboard-quit")
          (begin
            (when (and (llm-mode--runtime-live? buf)
                       (member (agent-status (llm-mode--session-id buf))
                               '(running starting needs_attention)))
              (llm-session-cancel! (llm-mode--session-id buf)))
            (llm-mode--retire-thinking! buf response-id)
            (block-set-state! buf response-id 'cancelled)
            (when result-id
              (block-set-state! buf result-id 'cancelled)
              (block-close-end! buf result-id (plist-get response 'end)))
            (when prompt-id (block-set-state! buf prompt-id 'complete))
            (block-close-end! buf response-id (plist-get response 'end))
            (buffer-set-local! buf 'llm-active-response #f)
            (buffer-set-local! buf 'llm-active-result #f)
            (buffer-set-local! buf 'llm-active-prompt #f)
            (llm-mode--sync-addressable-responses! buf)
            (message "LLM response cancelled"))))))
;;; --- where the reply goes -----------------------------------------------------
;;; C-RET answers at point. C-u C-RET asks where (gptel: the send menu directs
;;; the output): at point, in the document's chat shown in the other
;;; window, in a new document, or over the region as a rewrite. Every
;;; target talks through the document's hidden chat; only the landing
;;; differs.

;; the reply streams into BUF below the block AT sits in
(define (llm-send-at-point! buf at)
    (let* ((context (llm-context-text buf (buffer-text buf)))
           ;; Where the answer belongs: after the block point sits in.
           (insert-at (llm-mode--insert-at buf at))
           (model (buffer-llm-model buf)))
      (unless (minor-mode-on? buf "llm-mode")
        (enable-minor-mode! buf "llm-mode"))
      ;; A rewritten earlier turn cannot be reconciled with a native thread.
      ;; Close it and send the edited whole transcript as a new conversation.
      (let ((resync (buffer-local-value 'llm-session-dirty buf)))
        (when resync (llm-mode-reset-runtime! buf #f))
        (let ((wire (if resync context (llm-mode--wire-text buf context))))
          (cond
            ((and (llm-mode--runtime-live? buf)
                  (not (equal? (agent-status (llm-mode--session-id buf)) 'idle)))
             (message "LLM is still working"))
            ((and (llm-mode--stateful? buf) (equal? wire ""))
             (message "Nothing new to send"))
            (else
              ;; Claim both sides of the turn before the request begins. The
              ;; response block is the only place the reply may land.
              (let* ((turn (llm-mode--begin-turn! buf at insert-at model))
                     (response-id (plist-get turn 'response)))
                (message (string-append "LLM thinking · " model))
                (llm-mode--complete buf wire context model response-id insert-at))))))))

;; the chat target: the same send with no inline render, and the chat
;; comes into the other window to show the reply. The document keeps no
;; block for this turn, so its next M-o sends the whole document again.
(define (llm-send-in-chat! buf)
  (let* ((context (llm-context-text buf (buffer-text buf)))
         (companion (llm-mode--companion! buf (buffer-llm-model buf)))
         (id (buffer-local-value 'agent-slug companion))
         (wire (llm-mode--wire-text buf context)))
    (unless (minor-mode-on? buf "llm-mode")
      (enable-minor-mode! buf "llm-mode"))
    (cond ((and (llm-mode--runtime-live? buf)
                (not (equal? (agent-status id) 'idle)))
           (message "LLM is still working") #f)
          ((and (llm-mode--stateful? buf) (equal? wire ""))
           (message "Nothing new to send") #f)
          (else
            (llm-session-send! id (string-append (llm-mode--chat-context-once companion) wire) context)
            (display-buffer-other-window! companion)
            (message (string-append "LLM answers in " companion))
            companion))))

(define (llm-send--new-document-name buf)
  (let loop ((n 1))
    (let ((name (string-append "*llm:" buf
                               (if (= n 1) "" (string-append "<" (number->string n) ">"))
                               "*")))
      (if (buffer-exists? name) (loop (+ n 1)) name))))

;; the new-document target: a document of its own carries the prompt and
;; the reply, with the source document's model and connector. It is an
;; llm-mode document like any other, so it gets a hidden chat of its own
;; and its next M-o continues there.
(define (llm-send-in-new-document! buf)
  (let ((name (llm-send--new-document-name buf))
        (text (llm-context-text buf (buffer-text buf))))
    (buffer-create name)
    (for-each (lambda (key)
                (let ((v (buffer-local-value key buf)))
                  (when v (buffer-set-local! name key v))))
              '(llm-connector llm-model llm-companion-opts chat-presets
                chat-permission-mode default-directory))
    (buffer-insert! name 0 text)
    (with-current-buffer name (lambda () (set-mode! "morg-mode")))
    (enable-minor-mode! name "llm-mode")
    (display-buffer-other-window! name)
    (llm-send-at-point! name (buffer-size name))
    name))

(define (llm-send--groups buf)
  (list
    (list "Where the reply goes"
      (transient-suffix "p" "At point, in this document" "llm-send-here")
      (transient-suffix "c" "In the document's chat, in the other window" "llm-send-chat")
      (transient-suffix "n" "In a new document, in the other window" "llm-send-new-document")
      (transient-suffix "r" "Over the region, as a rewrite" "writing-rewrite"))))

(transient-define-prefix "llm-send-to" "Choose where the LLM reply goes" llm-send--groups)

(define-command "llm-send-here" "Send this document and stream the reply below the block at point"
  (lambda ()
    (let ((buf (or (transient-scope) (current-buffer))))
      (with-current-buffer buf (lambda () (llm-send-at-point! buf (point)))))))
(define-command "llm-send-chat" "Send this document; the reply shows in its chat in the other window"
  (lambda () (llm-send-in-chat! (or (transient-scope) (current-buffer)))))
(define-command "llm-send-new-document" "Send this document; a new document in the other window carries the reply"
  (lambda () (llm-send-in-new-document! (or (transient-scope) (current-buffer)))))

(define-command "llm-send-buffer" "Send this document to the LLM and stream its reply below the block at point; with C-u, choose where the reply goes"
  (lambda ()
    (cond ((current-prefix-arg) (transient-setup "llm-send-to" (current-buffer)))
          ((buffer-read-only? (current-buffer)) (llm-companion-open! (current-buffer)))
          (else (llm-send-at-point! (current-buffer) (point))))))

(define (llm-companion-selection-input buf text draft)
  (string-append
    "Use only this selection from \"" buf "\" as context; do not read the rest of the document.\n"
    "```\n" text "\n```\n"
    (if (equal? (string-trim draft) "") "" draft)))

(define-command "llm-companion-open" "Open this document's own chat, starting one when it has none; with a region, the region is the chat's only context"
  (lambda ()
    (let ((buf (current-buffer))
          (text (region-text)))
      (if (chat-buffer? buf)
          ;; from a buffer's own chat, back to the buffer
          (let ((src (buffer-relation buf 'companion)))
            (cond ((not (and (string? src) (buffer-known? src))) (message "Already in a chat"))
                  ((window-showing src) (select-window! (window-showing src)))
                  (else (switch-to-buffer! src))))
          (let ((chat (llm-companion-open! buf)))
            (unless (equal? text "")
              (with-current-buffer chat
                (lambda ()
                  (chat-replace-input! chat
                    (llm-companion-selection-input buf text (chat-input-text chat)))))))))))

(global-set-key "C-RET" "llm-send-buffer")
(global-set-key "M-o" "llm-companion-open")
(global-set-key "C-c m" "llm-set-model")
(global-set-key "C-c b" "llm-configure")
(for-each (lambda (c) (catalog-meta! 'command c 'domain "llm" 'effects '("write" "external" "spend")))
  '("llm-send-buffer" "llm-send-here" "llm-send-chat" "llm-send-new-document" "llm-companion-open"))
(catalog-meta! 'command "llm-send-to" 'domain "llm" 'effects '("read"))
(catalog-meta! 'command "llm-mode" 'domain "llm" 'effects '("write"))
(catalog-meta! 'mode "llm-mode" 'domain "llm" 'effects '("write"))

;;; --- chat buffer (gptel-style) -------------------------------------------------
;;; *chat* is an ordinary editable buffer. Type after the "### You" marker,
;;; press C-c RET, and the whole buffer becomes the conversation context.

(define (chat-prompt-marker) "\n### You\n")
(define (chat-reply-marker) "\n### Assistant\n")

;; a real mode so desktop restore can rebuild the local keys. A chat that
;; carries the block model ('agent-saved-mark) is a rich companion surface:
;; it opts into the same native renderer as agent threads, RET sends, and
;; a stale "⋯ thinking" from before a restart is swept away.
(mode-doc! "chat-mode"
  "A conversation with a model. `RET` sends what you typed and `S-RET` starts a new line. `C-c C-c` stops the answer. `C-g` or `ESC` leaves the input, and `SPC` then opens the menu bar; typing goes back to the input. `C-c C-k` clears the conversation but keeps the model.")

(define *chat-restart-message*
  "Continue the work interrupted by the editor restart. Recheck the current workspace state before acting.")

;; The mode setup calls this for a chat whose turn a restart interrupted.
;; The setup reads the turn flag BEFORE chat-sweep-runtime-locals! clears
;; it, so this fn must not read the flag again: it is always #f here.
;; A live runtime means the user or a retry already restarted the chat.
(define (chat-recover-interrupted! buf)
  (when (and (buffer-exists? buf)
             (not (chat-live-runtime? buf)))
    (if (boundp (quote agent-send-msg!))
        (begin
          (chat-finalize-hung-tools! buf)
          (let ((slug (chat-attach! buf)))
            (agent-send-msg! slug *chat-restart-message*)
            (message (string-append "agent " slug ": continuing after restart"))))
        (debounce! (string-append "chat-recover:" buf) 100
                   chat-recover-interrupted! buf))))

;; the transcript half of a lost turn: tool cards still "running", and
;; permission or question blocks that nobody can answer any more.
;; agent-transcript.scm owns these fns and loads later, so guard each call.
(define (chat-finalize-hung-tools! buf)
  (when (boundp (quote agent-finalize-running-tools!))
    (agent-finalize-running-tools! buf "failed"))
  (when (boundp (quote agent-block-drop-kind!))
    (agent-block-drop-kind! buf "permission")
    (if (boundp 'agent-block-drop-open-questions!) (agent-block-drop-open-questions! buf) (agent-block-drop-kind! buf "question")))
  (when (boundp (quote chat-activity!))
    (chat-activity! buf #f)))

;; #t when the buffer says a turn runs and its live runtime says none does.
;; A real turn holds the agent in 'running or 'needs_attention, so 'idle
;; under the flag means the turn-end event was lost — a reload mid-turn,
;; or a crashed event handler. A restart cannot clear this state: the flag
;; is a conversation local, and the dead-runtime recovery does not fire
;; because the runtime is alive.
(define (chat-turn-stale? buf)
  (and (buffer-local-value 'chat-turn-active buf)
       (chat-live-runtime? buf)
       (equal? (agent-status (buffer-local-value 'agent-slug buf)) 'idle)))

;; land what the lost turn-end would have landed. Never invents a reply.
(define (chat-drop-stale-turn! buf)
  (buffer-set-local! buf 'chat-turn-active #f)
  (buffer-set-local! buf 'agent-cancelling #f)
  (buffer-set-local! buf 'agent-turn-text #f)
  (buffer-set-local! buf 'agent-turn-any #f)
  (chat-finalize-hung-tools! buf)
  (message "chat unstuck: the hung turn is cleared, RET sends again"))

;; The chat's companion directory: the git root of the directory the chat
;; was born in (buffer-create copies the spawner's default-directory), or
;; that directory outside a repo. One git-root call per chat, at birth.
(define (chat-stamp-directory! buf)
  (let* ((born (or (buffer-local-value 'default-directory buf)
                   (string-append (expand-path "~") "/")))
         (root (git-root born)))
    (buffer-set-local! buf 'chat-directory
      (if (and (string? root) (not (equal? root "")))
          (string-append root "/")
          born))))

(define-mode "chat-mode"
  (lambda ()
    (let ((buf (current-buffer))
          (interrupted? (buffer-local-value 'chat-turn-active (current-buffer)))
          (opened #f))
      (buffer-provenance-stop! buf "mode:chat-mode" "mode-policy" "mode")
      ;; On desktop restore EVERY runtime local is a lie: the process it
      ;; described died with the daemon. Clear the whole class — not just
      ;; the 'agent-queued that once deadlocked RET — so that bug cannot
      ;; grow a new head. Guarded on the runtime being gone, because this
      ;; same setup fn also runs via set-mode! on LIVE chats, where the
      ;; slug is the only handle on a running thread.
      (chat-sweep-runtime-locals! buf)
      (when interrupted?
        (if (chat-live-runtime? buf)
            ;; the runtime survived but its turn did not: land the lost
            ;; turn-end so the chat does not stay hung on a tool call
            (when (chat-turn-stale? buf) (chat-drop-stale-turn! buf))
            (debounce! (string-append "chat-recover:" buf) 100
                       chat-recover-interrupted! buf)))
      ;; the companion directory is identity: stamped once, never derived
      (unless (buffer-local-value 'chat-directory buf)
        (chat-stamp-directory! buf))
      ;; a .chat file just opened from disk: if we wrote it, its header
      ;; restores the identity and its transcript becomes the record, so
      ;; the conversation continues instead of restarting. Headerless files
      ;; (hand-written, or saved before this) are left exactly as they are.
      (when (and (buffer-path buf)
                 (not (buffer-local-value 'agent-saved-mark buf))
                 (boundp (quote chat-file-init!)))
        (set! opened (chat-file-init! buf)))
      (when (buffer-local-value 'agent-saved-mark buf)
        ;; the view is identity: default it only when never chosen (S11)
        (when (member (buffer-local-value 'render-mode buf) '(#f "agent"))
          (buffer-set-local! buf 'render-mode "blocks"))
        ;; Rebuild presentation from the CONVERSATION locals — overlays and
        ;; folds come back, and chrome belonging to a runtime that didn't
        ;; survive the restart is dropped. None of this depends on there
        ;; being a live thread (the sweep above may just have removed the
        ;; slug), so it is not gated on one.
        (when (boundp (quote agent-block-drop-kind!))
          (agent-block-drop-kind! buf "permission")
          ;; a LIVE runtime owns its waiting line, its queue, and its
          ;; pending prose tail; a dead one leaves stale chrome to sweep
          (unless (chat-live-runtime? buf)
            ;; a parked card's call left with the runtime that held it
            (agent-block-drop-kind! buf "parked")
            ;; the waiting line and its block leave together
            (agent-sweep-waiting! buf)
            ;; a queued message the dead runtime never read returns to
            ;; the input
            (agent-unqueue-renders-to-input! buf)
            ;; prose the dead runtime streamed but never revealed joins
            ;; the prose block
            (agent-adopt-prose-tail! buf))
          ;; coalesced once here: a chat saved before the join in
          ;; agent-add-overlay! holds one range per streamed delta
          (let ((ovs (buffer-local-value 'agent-overlays buf)))
            (when ovs
              (let ((joined (agent-overlays-coalesce ovs)))
                (unless (= (length joined) (length ovs))
                  (buffer-set-local! buf 'agent-overlays joined))
                (overlay-set! buf 'agent joined))))
          (agent-apply-folds! buf))
        ;; the modeline states the chat's identity — its connector, which
        ;; survives everything. A chat that has never attached one will
        ;; get "api" on its first send, so that is what it advertises.
        (if (and (buffer-local-value 'agent-connector buf)
                 (boundp (quote agent-update-modeline!)))
            (agent-update-modeline! buf)
            (begin
              (buffer-set-local! buf 'modeline-info #f)
              (buffer-set-local! buf 'modeline-info-command #f)
              (buffer-set-local! buf 'modeline-preset #f)))
        (agent-clear-waiting! buf)
        ;; ONE key set for every chat: RET is agent-send everywhere — a
        ;; chat without a runtime attaches the api backend on first send
        (when (boundp (quote agent-install-keys!))
          (agent-install-keys! buf))
        ;; a restored point can land inside the marker — typing/pasting
        ;; there corrupts the input boundary (bytes end up pre-marker)
        (chat-snap-to-input!))
      ;; a chat read from its file takes its title once it is set up
      (when opened (chat-file-retitle-later! buf)))))

;; the chat's editor keys; agent-session.scm adds the send and permission
;; keys to the same map
(mode-keys! "chat-mode"
  '(("C-c m" "chat-set-model") ("C-c $" "chat-cost") ("C-c b" "llm-configure")
    ("C-c C-k" "chat-reset") ("S-RET" "newline") ("C-c C-v" "chat-toggle-view")))

;; Stop the chat runtime but keep its transcript.
(mode-keys! "chat-mode" '(("C-c k" "kill-buffer")))


;;; The system prompt is the cache prefix. Every byte is resent on every turn
;;; and tool round, so changing group membership must not change it. The static
;;; context section tells the agent to call chat-context for current members,
;;; roles, companions, workspace, and visible state.

;; Stable instructions for reading and changing live buffers. Prompt composition
;; places this text in the selectable code section.
(define *chat-edit-protocol*
  (string-append
    "Treat \"buffer\" and \"window\" precisely. \"Open it in the other buffer\" "
    "or \"show it in the other buffer\" means (display-buffer-other-window! NAME) "
    "on the named target; \"switch to the other buffer\" means "
    "(run-command \"previous-buffer\"). When the target is clear, act without asking."))

;; The dynamic group belongs to chat-context, not to the cached prompt.
;; These fragments stay stable while buffers join, leave, or change roles.
(define (chat-code-prompt _buf)
  (string-append
    *chat-edit-protocol*
    (if (and (boundp (quote code-instructions))
             (not (equal? code-instructions "")))
        (string-append "\n\n" code-instructions)
        "")))

(define (chat-preamble _buf)
  (chat-preamble-body #f '()))

(define (chat-preamble-body _g _docs)
  (string-append
    "You are the assistant in an editor chat buffer. The transcript "
    "follows; reply to the last user turn only, in markdown.\n\n"))

;;; --- chat backends -------------------------------------------------------------
;;; A chat can ride an ACP agent (claude-code, codex — subscription billing)
;;; instead of the metered API: the buffer stays the same conversation, a
;;; thread binds to it by slug, and the agent's MCP servers come from the
;;; chat's presets plus the editor's own tool proxy. C-c b switches.

;; An idle adapter is two OS processes and a few hundred MB for a
;; conversation that nobody is having. A chat idle this long closes its
;; adapter and keeps the session. The next message reopens that session.
(defcustom 'agent-idle-seconds 600
  "Close the agent adapter of a chat after this many idle seconds; the next message reopens the same session. 0 keeps every adapter running."
  'group 'chat 'type 'integer)

;; opts (a config plist) rides in front, so per-call keys — cmd, model,
;; cwd — win over the connector's declared config, first-wins
;; the slug IS the chat's durable id ('chat-id), made git-ref safe for
;; the agent/<slug> worktree branch. A per-boot counter collides across
;; restarts — a restored buffer can claim a live slug and take its
;; events — and a stale 'agent-slug local from an old boot is just as
;; wrong, so neither is consulted: the chat's runtime belongs to the chat.
(define (chat-runtime-slug buf)
  (string-join (string-split (chat-stable-id! buf) ":") "-"))

;; The chat resumes its session only when the same connector issued it and
;; the adapter said it can load it again (ACP loadSession). An adapter that
;; cannot load answers with a new, empty session; the chat must then replay
;; the conversation into the first prompt, and it decides that before the
;; adapter answers. No answer recorded (an older session) counts as yes.
(define (chat-session-resumable? buf connector)
  (and (buffer-local-value 'agent-session buf)
       (equal? (buffer-local-value 'agent-session-connector buf) connector)
       (not (eq? (buffer-local-value 'agent-session-loadable buf) 'no))))

(define (chat-attach-agent! buf connector &optional model opts)
  (let ((slug (chat-runtime-slug buf))
        ;; a model pinned on the buffer (C-c m before the first send, or a
        ;; .chat header) is part of the chat's identity — carry it in, but
        ;; only if it actually belongs to THIS connector: a bare id left
        ;; over from an earlier ACP session (its own "default" sentinel,
        ;; say) must not ride into the api lane's wire unmodified
        (model (if (and model (not (equal? model "")))
                   model
                   (agent-model-for-connector buf connector))))
    (buffer-set-local! buf 'agent-slug slug)
    (buffer-set-local! buf 'agent-connector connector)
    (when (and model (not (equal? model "")))
      (buffer-set-local! buf 'agent-model model))
    (let ((mark (or (buffer-local-value 'agent-saved-mark buf)
                    ;; plain chat: give it the marker structure threads use
                    (let ((m (buffer-size buf)))
                      (buffer-set-local! buf 'agent-marker-bytes 0)
                      (buffer-set-local! buf 'render-mode "blocks")
                      m))))
      (buffer-set-local! buf 'agent-saved-mark mark)
      (agent-install-keys! buf)
      (agent-update-modeline! buf)
      ;; the previous incarnation of this chat's session can still be
      ;; registered — a dead backend keeps its process. Free the id so the
      ;; same chat can open it again.
      (when (member slug (agent-list))
        (llm-session-close! slug))
      (llm-session-open! slug
        (append (list 'buffer buf 'mark mark)
                (agent-resolve-config
                  (append
                    ;; isolation (packages/worktrees.scm): an isolated
                    ;; thread gets its own worktree as cwd
                    (if (boundp (quote agent-worktree-opts))
                        (agent-worktree-opts buf slug opts)
                        (or opts '()))
                    (list 'connector connector 'buffer buf
                          'presets (if (boundp (quote chat-presets-of))
                                       (chat-presets-of buf)
                                       '()))
                    ;; the session this conversation already lives in, when
                    ;; the same connector issued it: the adapter loads it
                    ;; instead of starting empty
                    (if (chat-session-resumable? buf connector)
                        (list 'resume-session (buffer-local-value 'agent-session buf))
                        '())
                    (list 'idle-seconds agent-idle-seconds)
                    (let ((effort (buffer-local-value 'agent-effort buf)))
                      (if effort (list 'effort effort) '()))
                    (if (and model (not (equal? model "")))
                        (list 'model model)
                        '())))))
      slug)))

;; Every chat surface is built the same way: one meta card of help, then
;; the >>> you: input region. Only the card's words differ, so only the
;; words are a parameter — the two builders had drifted into setting
;; different locals for the same layout.
(define (chat-surface-init! buf title lines)
  (let ((help (string-append title "\n" lines)))
    (buffer-append! buf help)
    (agent-block-push! buf 0 (string-byte-length help) "meta" '())
    (buffer-set-local! buf 'agent-saved-mark (string-byte-length help))
    (buffer-set-local! buf 'agent-marker-bytes 0)
    buf))

;; a task chat's surface, used by (execute ...)
(define (chat-task-init! buf label)
  (chat-surface-init! buf (string-append "chat · " label)
    (string-append
      "RET sends · C-c C-c aborts · C-RET interrupts · TAB folds tool output · "
      "C-c b LLM and tools · C-c m model\n")))

;; a chat saved as a file IS a revivable conversation: the transcript
;; format is ### You / ### Assistant (whole buffer = context) and .chat
;; files open straight into chat-mode. One save gesture — C-x C-s — does
;; the right thing: block chats flatten to that portable form via this
;; helper; everything else saves its text.
(define (chat-flatten buf)
  (and (buffer-local-value 'agent-saved-mark buf)
       (pair? (chat-turns buf))
       (let loop ((ts (reverse (chat-turns buf))) (acc ""))
         (if (null? ts)
             (string-append acc (chat-prompt-marker))
             (loop (cdr ts)
                   (string-append acc
                     (cond ((equal? (car (car ts)) "user")
                            (chat-prompt-marker))
                           ((equal? (car (car ts)) "status")
                            "\n### Status\n")
                           (else (chat-reply-marker)))
                     (cadr (car ts)) "\n"))))))

;;; --- .chat files carry their identity ------------------------------------------
;;; A flattened transcript is text; a chat is text PLUS who was running it.
;;; One optional header line closes that gap, so an opened .chat continues
;;; where it ran instead of starting over on the default backend:
;;;
;;;   #+chat: (connector "codex" model "gpt-5.5" presets (dev) permission-mode approve)
;;;
;;; The header is written by us and read on visit. It never reaches a
;;; model: chat-flatten (the seed) does not include it. Headerless files —
;;; anything written before this, or by hand — behave exactly as before.

(define *chat-file-header* "#+chat:")

;; connector, model and effort are strings everywhere else that touches
;; them: the bundle vocabulary compares them with equal?, the modeline
;; appends them, and the llm-configure transient prints them. A header
;; that spells one as a bare symbol — an old file, a hand edit — puts a
;; symbol in the buffer-local, and the writer below then spells it bare
;; again, so the two keep each other alive until something tries to
;; print it. Coerce on the way out and on the way in. presets and
;; permission-mode stay symbols, which is what they are.
(define (chat-header-string v)
  (if (symbol? v) (symbol->string v) v))

(define *chat-header-strings* '(connector model effort title summary subject directory slug companion-of))

(define (chat-header-line buf)
  (string-append *chat-file-header* " (connector "
    (value->string (chat-header-string (or (buffer-local-value 'agent-connector buf) *default-connector*)))
    (let ((m (buffer-local-value 'agent-model buf)))
      (if m (string-append " model " (value->string (chat-header-string m))) ""))
    (let ((effort (buffer-local-value 'agent-effort buf)))
      (if effort (string-append " effort " (value->string (chat-header-string effort))) ""))
    (let ((ps (buffer-local-value 'chat-presets buf)))
      (if (pair? ps) (string-append " presets " (value->string ps)) ""))
    (let ((d (buffer-local-value 'chat-directory buf)))
      (if (string? d) (string-append " directory " (value->string d)) ""))
    (let ((s (and (boundp (quote chat-title-of)) (chat-title-of buf))))
      (if (and (string? s) (not (equal? s "")))
          (string-append " title " (value->string s))
          ""))
    (let ((s (buffer-local-value 'chat-summary buf)))
      (if (and (string? s) (not (equal? s "")))
          (string-append " summary " (value->string s))
          ""))
    (let ((c (buffer-local-value 'chat-subject buf)))
      (if (and (string? c) (not (equal? c "")))
          (string-append " subject " (value->string c))
          ""))
    (if (buffer-local-value 'chat-starred buf) " starred #t" "")
    ;; the newest turn's judgement of the goal, so a dormant or archived
    ;; chat still says where it stands
    (let ((g (buffer-local-value 'chat-goal-status buf)))
      (if (symbol? g)
          (string-append " goal " (symbol->string g)
                         " goal-why " (value->string (or (buffer-local-value 'chat-goal-why buf) "")))
          ""))
    ;; a chat that waits to see its work hold says so after a sleep too
    (let ((o (and (boundp (quote chat-observing)) (chat-observing buf))))
      (if o (string-append " observing " (value->string (or (plist-get o 'what) ""))) ""))
    ;; who this chat is: its spawn slug and the page it is the companion of,
    ;; so an archived chat comes back linked to its parent and its page
    (let ((sl (buffer-local-value 'agent-slug buf)))
      (if (string? sl) (string-append " slug " (value->string sl)) ""))
    (let ((p (buffer-relation buf 'companion)))
      (if (string? p) (string-append " companion-of " (value->string p)) ""))
    (let ((m (buffer-local-value 'mode-name buf)))
      (if (and (string? m) (not (equal? m "chat-mode")) (derived-mode? m "chat-mode"))
          (string-append " mode " (value->string m))
          ""))
    " permission-mode "
    (symbol->string (if (boundp (quote chat-permission-mode))
                        (chat-permission-mode buf)
                        'approve))
    ")\n"))

;;; The v2 section carries what the transcript cannot: the conversation of
;;; record, tool calls and tool results included, as one JSON line below
;;; the transcript. Everything above it is exactly what v1 wrote, so a v2
;;; file still reads as a v1 file, and a v1 file (or a hand-written one)
;;; still opens — it simply has no blocks to replay.

(define *chat-record-marker* "#+chat-record: ")

;; what C-x C-s writes: identity, the portable transcript, then the record
(define (chat-file-text buf)
  (let ((body (chat-flatten buf)))
    (and body
         (string-append (chat-header-line buf) body
           (let ((r (chat-record buf)))
             (if (null? r)
                 ""
                 (string-append "\n" *chat-record-marker*
                                (json-encode (reverse r)) "\n")))))))

;; where the record section starts, in bytes, or #f
(define (chat-file-record-at text)
  (string-index text (string-append "\n" *chat-record-marker*)))

;; the recorded turns, oldest first, or #f
(define (chat-file-record text)
  (let ((i (chat-file-record-at text)))
    (and i
         (let* ((start (+ i 1 (string-byte-length *chat-record-marker*)))
                (rest (substring-bytes text start (string-byte-length text)))
                (nl (string-index rest "\n"))
                (v (json-parse (if nl (substring-bytes rest 0 nl) rest))))
           (and (pair? v) v)))))

;; the header's plist, or #f. Read INSIDE a quote so a hand-edited file can
;; never execute anything: the reader sees one quoted datum, and a failed
;; read just means "no header".
(define (chat-parse-header line)
  (and (string-prefix? *chat-file-header* line)
       (let ((forms (scheme-read (substring line (string-length *chat-file-header*)
                                            (string-length line)))))
         (and (pair? forms) (null? (cdr forms)) (pair? (car forms)) (car forms)))))
(effects! '(pure))
(public! 'chat-parse-header "(chat-parse-header LINE) — the plist of a chat file header LINE, or #f; reads the text as data, never runs it")
(effects! '(unknown))

;; "### You\nhi\n\n### Assistant\nhello\n" -> (("user" "hi") ("assistant" "hello"))
(define (chat-parse-transcript text)
  (let loop ((parts (cdr (string-split text "\n### "))) (acc '()))
    (if (null? parts)
        (reverse acc)
        (let* ((p (car parts))
               (role (cond ((string-prefix? "You\n" p) "user")
                           ((string-prefix? "Assistant\n" p) "assistant")
                           ((string-prefix? "Status\n" p) "status")
                           (else #f)))
               ;; string-index counts bytes, so the cut must too — a
               ;; transcript is arbitrary prose, not ASCII
               (body (and role
                          (string-trim
                            (substring-bytes p (string-index p "\n")
                                             (string-byte-length p))))))
          (loop (cdr parts)
                (if (and role (not (equal? body "")))
                    (cons (list role body) acc)
                    acc))))))

;; a headered .chat opened from disk becomes a live chat again: its
;; identity comes back, its turns become the conversation of record (the
;; truth every backend runs against), and the rich surface is rebuilt from
;; those turns so RET continues the conversation.
(define (chat-file-retitle-later! buf)
  ;; A chat wears its title, not its file name. chat-restore renamed
  ;; the buffer itself; every other door into an archived conversation
  ;; -- the desktop, the chats list, plain find-file -- left it named
  ;; after the .chat path, so the modeline said the path. The rename
  ;; waits until the mode is set: the setup and the mode hooks after it
  ;; still address the buffer by its path, and renaming under them
  ;; left a raw file with the chat's name. So the delay starts when the
  ;; setup ends: started when the file was read, a long transcript
  ;; outlasted it and the visit lost its buffer.
  (let ((title (buffer-local-value 'chat-title buf)))
    (when (and (string? title) (not (equal? (string-trim title) "")))
      (debounce! (string-append "chat-title:" buf) 250
                 (lambda (old)
                   (when (and (buffer-known? old) (not (buffer-known? title)))
                     (rename-buffer! old title)))
                 buf))))

(define (chat-file-init! buf)
  (let* ((text (buffer-text buf))
         (nl (string-index text "\n"))
         (line (if nl (substring-bytes text 0 nl) text))
         (header (chat-parse-header line)))
    (when header
      (for-each
        (lambda (pair)
          (let ((v (plist-get header (car pair))))
            (when v
              (buffer-set-local! buf (cadr pair)
                (if (member (car pair) *chat-header-strings*)
                    (chat-header-string v)
                    v)))))
        '((connector agent-connector) (model agent-model) (effort agent-effort)
          (presets chat-presets) (permission-mode chat-permission-mode)
          (title chat-title) (summary chat-summary) (subject chat-subject) (starred chat-starred)
          (goal chat-goal-status) (goal-why chat-goal-why) (observing chat-observing)
          (directory chat-directory) (slug agent-slug)))
      ;; a chat we wrote: from now on chat-log-save! writes its file
      (chat-keep-log-file! buf (buffer-file-name buf))
      (let ((doc (plist-get header 'companion-of)))
        (when doc (buffer-relate! buf 'companion (chat-header-string doc))))
      (let ((slug (buffer-local-value 'agent-slug buf)))
        ;; the slug names the chat's id: read back, it is the same chat, and
        ;; what was keyed on that id (listeners, todos) finds it again
        (when (and (string? slug) (string-prefix? "chat-" slug) (not (buffer-local-value 'chat-id buf)))
          (let ((id (string-append "chat:" (string-join (cdr (string-split slug "-")) ":"))))
            (unless (pair? (buffer-find (list 'chat-ids (list id) 'awake #t)))
              (buffer-set-local! buf 'chat-id id))))
        (when (and (string? slug) (boundp 'subagent-cache-rebuild!))
          (subagent-cache-rebuild! slug)))
      (let* ((end (or (chat-file-record-at text) (string-byte-length text)))
             (recorded (chat-file-record text))
             (turns (chat-parse-transcript (substring-bytes text (or nl 0) end))))
        ;; v2 replays the record whole — tool calls and tool results come
        ;; back, so the next request repeats the prefix the file recorded.
        ;; v1 has only the transcript: its turns become text turns.
        (buffer-set-local! buf 'chat-wire-turns
          (if recorded
              (reverse recorded)
              (map (lambda (t) (list 'role (car t)
                                     'blocks (list (list "text" (car (cdr t))))))
                   (reverse turns))))
        ;; rebuild the surface from the turns, exactly as a live chat
        ;; renders them — the header and the ### markers are file format,
        ;; not transcript
        (buffer-delete-range! buf 0 (buffer-size buf))
        (buffer-set-local! buf 'agent-blocks '())
        (buffer-set-local! buf 'agent-saved-mark 0)
        (for-each
          (lambda (t)
            (let* ((role (car t))
                   (start (chat-render! buf
                            (cond ((equal? role "user")
                                   (string-append "\n>>> you: " (cadr t) "\n\n"))
                                  ((equal? role "status")
                                   (string-append "\n" chat-summary-prefix (cadr t) "\n\n"))
                                  (else (string-append (cadr t) "\n"))))))
              (agent-block-push! buf
                (if (equal? role "status")
                    (+ start 1 (string-byte-length chat-summary-prefix))
                    start)
                (chat-mark buf)
                (cond ((equal? role "user") "user")
                      ((equal? role "status") "status")
                      (else "prose"))
                (if (equal? role "user") (list (cadr t)) '()))))
          turns)
        (buffer-set-local! buf 'agent-marker-bytes 0)
        (buffer-set-local! buf 'render-mode "blocks")
        ;; a fresh ACP session has to be told what was already said; the
        ;; api lane replays the record on every request anyway
        (buffer-set-local! buf 'agent-seed-context
          (and (pair? turns)
               (boundp (quote connector-can?))
               (not (chat-stateless? buf))))
        ;; the rewrite is presentation, not an edit the user made
        (buffer-mark-saved! buf))
      (let ((m (plist-get header 'mode)))
        (when m
          (let ((ms (chat-header-string m)))
            (when (and (string? ms)
                       (not (equal? ms (buffer-local-value 'mode-name buf)))
                       (mode-get ms 'kind)
                       (derived-mode? ms "chat-mode"))
              (with-current-buffer buf (lambda () (set-mode! ms)))))))
      buf)))

;;; --- what a chat is made of -----------------------------------------------------
;;; The reset/restore bug class (a stale 'agent-queued deadlocking RET, a
;;; banner from a runtime that no longer exists, a help card fed back to a
;;; model as context) had ONE cause: which local means what was implicit,
;;; and reset, restore, and save each kept their own partial list. So the
;;; partition is defined once, here, and everything else consults it.
;;;
;;; STANDING RULE: any new chat buffer-local goes into exactly one of these
;;; three lists, in the same commit that introduces it.

;; who the chat IS — survives reset, restart, and save
;; ('default-directory is on every buffer, chats included: where it was
;; opened from, which is identity, not conversation or runtime)
;; 'render-mode is the chat's chosen VIEW ("blocks" rich, "plain" text) —
;; a choice about the chat, so identity (S11)
(define chat-identity-locals
  '(group group-id modeline-cache chat-id group-meta group-layout group-noise
    ;; the last name the chat DERIVED from its group: a name the person
    ;; typed does not match it, and that is what makes a manual rename stick
    chat-derived-name
    agent-connector agent-model agent-effort
    chat-presets prompt-disabled-parts agent-env chat-permission-mode render-mode default-directory
    ;; the directory the spawner chose; group companions never override it
    chat-directory
    agent-permission-profile window-class header-line
    ;; which locals are markers is a fact about how the buffer works, so
    ;; it survives a reset with the rest of the identity
    marker-locals
    code-agent-saved
    workspace-id workspace-name workspace-root workspace-project-root
    workspace-backend workspace-daemon workspace-llm-defaults
    workspace-isolation-choice project-defaults-inherited
    ;; the chat's links (buffer-relations.scm): the document it works;
    ;; its inline link is runtime, and chat-clear-runtime! drops it
    relations
    ;; the group whose group-on-chat hooks this chat already ran: a chat takes them
    ;; once, so the mark has to outlive a restart
    group-config-loaded))

;; what was SAID — survives restart and save; reset clears it
;; ('chat-turns is the pre-record shape: migrations.scm reads it once on
;; restore and clears it, and it stays listed so a reset cannot leave one
;; behind for the migration to read again)
(define chat-conversation-locals
  '(chat-wire-turns chat-turns agent-blocks agent-overlays agent-folds
    agent-open-cards
    chat-turn-active
    ;; where the unrevealed prose tail starts: text the model said that
    ;; the prose block does not cover yet — restore adopts it, reset
    ;; clears it with the transcript
    agent-prose-from
    chat-tool-specs
    ;; The exact named system fragments this conversation sends. The first
    ;; turn sets them. Prompt refresh replaces them. Reset clears them.
    chat-prompt-snapshot
    chat-cost chat-usage
    ;; a one-shot note for the next send (a skill body a mode pushed):
    ;; undelivered it must survive a restart, and a reset drops it
    chat-note-once
    ;; images the user pasted and did not send yet: same rule as the note,
    ;; they survive a restart and a reset drops them
    chat-pending-images
    ;; messages queued behind a running turn, and the Up walk through
    ;; them: same rule again; a restore with no runtime puts them back
    ;; in the input, a reset drops them
    chat-queued chat-queued-walk
    ;; the file this conversation logs itself to under <compos-home>/chats:
    ;; a reset starts a new conversation, which gets a new file, and the
    ;; old file stays as the archive
    chat-log-id chat-log-size
    ;; the running summary and every paragraph before it: a reset starts
    ;; a new conversation with nothing to say yet
    chat-summary chat-summary-log
    ;; the topic the judge last named and the headings drawn for each
    chat-topic chat-topics
    ;; the backend session this conversation lives in, and the connector
    ;; that issued it: a parked adapter, a revive and a restart reopen the
    ;; same session (ACP session/load); a reset starts a new one
    ;; and whether its adapter said it can load a session again
    agent-session agent-session-connector agent-session-loadable
    ;; and the goal status the newest summary judged
    chat-goal-status chat-goal-why
    ;; trusted user intent and untrusted read sources for security-gate.scm
    security-trusted-intent security-tainted-sources
    ;; the rules a card wrote for this chat and its task (permission-rules.scm):
    ;; the person gave them to this conversation, so a reset clears them
    permission-chat-rules
    ;; this chat had a runtime and something took it away, so chats-start-all
    ;; knows what to open again. A conversation local, not a global: the flag
    ;; outlives a daemon restart the way chat-turn-active does, and a reset
    ;; drops it with the rest of the conversation
    chat-was-running
    ;; and the title the first one wrote, fixed for the life of the
    ;; conversation: a reset earns a new one
    chat-title
    agent-saved-mark agent-marker-bytes))

;; PROCESS state — mirrors a live runtime, so it is always stale after a
;; restart and meaningless after a reset: both clear it wholesale
;; ('agent-queued is retired — queued messages live in the transcript as
;; "queued" blocks now — but stays listed so old sessions' stale values
;; are still swept)
(define chat-runtime-locals
  '(agent-slug agent-queued agent-waiting chat-activity
    inline-turn
    agent-cancelling agent-seed-context agent-tool-bodies
    agent-turn-text agent-turn-any chat-compacting
    agent-models agent-mode agent-modes chat-mcp-dirty
    chat-history-pos chat-history-draft
    ;; the rich view's tree, rebuilt from the conversation by
    ;; chat-view-sync!, and the reader's place in it
    render-blocks render-root render-input follow-place follow-seq
    ;; how many earlier budgets of the transcript the reader revealed
    chat-view-reveal
    code-agent-switch-pending prompt-parts editing-state
    ;; set by a turn the connector answered with silence, read once by the
    ;; reconnect at the end of that batch
    chat-connector-suspect
    ;; tool calls that closed with no input in this turn (agent.scm)
    agent-orphan-tools
    ;; turn summary generation, last error, notice guard and summary failure
    chat-summary-gen agent-turn-error chat-goal-noted chat-summary-error
    ;; auto-close and auto-continue turn guards
    chat-auto-close-armed chat-auto-continue-armed chat-auto-continue-count chat-auto-continuing
    ;; proxied calls whose card parked at its deadline (tools.scm), and
    ;; the refusals since the person's last message (agent-permissions.scm)
    permission-parked permission-refusals
    ;; the passes a card gave for some turns: the turn count lives in
    ;; memory, so a restart ends them (permission-rules.scm)
    permission-chat-passes
    ;; the judge's answers, by the state it read (security-gate.scm)
    permission-judge-answers))

(define (chat-clear-locals! buf keys)
  ;; One write for the set: each buffer-set-local! is a broadcast, a frame
  ;; refresh and a checkpoint, and a wake clears ~30 of them. The batched
  ;; write also answers nothing when every key is already clear.
  (unless (null? keys)
    (buffer-set-locals! buf (apply append (map (lambda (k) (list k #f)) keys)))))

;; a chat whose runtime is gone (restored from desktop, or crashed) is
;; carrying a description of a process that no longer exists — drop it.
;; A LIVE runtime's locals are the handle on it and must never be swept.
(define (chat-live-runtime? buf)
  (let ((slug (buffer-local-value 'agent-slug buf)))
    (and slug
         (boundp (quote agent-list))
         (member slug (agent-list))
         ;; slugs restart at a1 on every boot: a live slug bound to a
         ;; DIFFERENT buffer is another chat's runtime, not this one's.
         ;; Say #f so the sweep clears the stale local.
         (let ((owner (plist-get (agent-info slug) 'buffer)))
           (or (not owner) (equal? owner buf)))
         #t)))

;; the runtime locals, and the document the runtime renders into: a chat
;; with no runtime renders nowhere
(define (chat-clear-runtime! buf)
  (chat-clear-locals! buf chat-runtime-locals)
  (buffer-relate! buf 'inline #f))

(define (chat-sweep-runtime-locals! buf)
  (unless (chat-live-runtime? buf)
    (chat-clear-runtime! buf)
    ;; chat-turn-active is a CONVERSATION local, so it outlives a restart --
    ;; and the process that was running the turn does not. No status event
    ;; can ever arrive for a runtime that is gone, so this is the one place
    ;; the news can reach the view: no runtime, no turn. Without it a
    ;; restored chat waits on a turn nobody is running, and every RET queues
    ;; behind it.
    (buffer-set-local! buf 'chat-turn-active #f)))

;; wipe the conversation, keep the identity: group, backend, model,
;; presets and permission mode survive; every chat comes back as the one
;; rich surface (a legacy plain chat upgrades on reset). Idempotent.
(define (chat-reset-next-title name)
  "The next free NAME<N> after NAME: Foo gives Foo<2>, Foo<2> gives Foo<3>."
  (let* ((m (re-match "^(.*)<([0-9]+)>$" name))
         (base (if m (cadr m) name)))
    (let loop ((n (if m (+ 1 (string->number (caddr m))) 2)))
      (let ((cand (string-append base "<" (number->string n) ">")))
        (cond ((>= n 1000) #f)
              ((buffer-known? cand) (loop (+ n 1)))
              (else cand))))))

(define-command "chat-reset" "Reset this chat: clear the transcript, start fresh"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (not (or (chat-buffer? buf) (buffer-local-value 'agent-saved-mark buf)))
          (message "not a chat buffer")
          (let ((g (buffer-group buf))
                (orig-mode (buffer-local-value 'mode-name buf))
                (titled? (string? (buffer-local-value 'chat-title buf))))
            ;; FIRST: resolve anything the runtime is waiting on. A pending
            ;; permission answered after its blocks are gone is the
            ;; blind-banner race; killing the thread resolves it cancelled.
            (let ((slug (buffer-local-value 'agent-slug buf)))
              (when (and slug (boundp (quote llm-session-close!)))
                (unless (equal? (agent-status slug) 'dead)
                  (llm-session-close! slug))))
            ;; a reset never throws a conversation away: write it to its
            ;; .chat file, then forget the id so the next turn starts a new
            ;; file and cannot overwrite this one
            (report-errors "chat reset: save the .chat file" (lambda () (chat-log-save! buf)))
            (buffer-set-local! buf 'chat-log-id #f)
            (overlay-clear! buf "all")
            ;; every tag: a reset empties the buffer, so no owner's ranges
            ;; still mean anything
            (fold-clear! buf 'all)
            (chat-clear-locals! buf chat-conversation-locals)
            (chat-clear-runtime! buf)
            (buffer-delete-range! buf 0 (buffer-size buf))
            ;; a titled chat keeps its title with the next free <N>
            ;; suffix: Foo becomes Foo<2>, Foo<2> becomes Foo<3>
            (let ((buf (let ((fresh (and titled? (chat-reset-next-title buf))))
                         (if (and fresh (rename-buffer! buf fresh))
                             (begin (buffer-set-local! fresh 'chat-title fresh) fresh)
                             buf))))
              (group-chat-init! buf (or g buf))
              (let ((target-mode (if (and (string? orig-mode) (derived-mode? orig-mode "chat-mode"))
                                     orig-mode
                                     "chat-mode")))
                (with-current-buffer buf
                  (lambda () (set-mode! target-mode) (end-of-buffer!))))
              (message "Chat reset"))))))
  'modes '(chat-mode))

;; the manual door for the same repair the mode setup runs on restore. A
;; turn that shows as running while the runtime is idle or gone stays hung
;; forever without it, because no event will ever clear the flag.
(define-command "chat-unstick" "Clear a turn this chat shows as running when no runtime runs one"
  (lambda ()
    (let ((buf (current-buffer)))
      (cond
        ((not (or (chat-buffer? buf) (buffer-local-value 'agent-saved-mark buf)))
         (message "not a chat buffer"))
        ((not (buffer-local-value 'chat-turn-active buf))
         (message "no turn is stuck in this chat"))
        ((and (chat-live-runtime? buf) (not (chat-turn-stale? buf)))
         (message "this turn is live: C-c C-c cancels it"))
        (else (chat-drop-stale-turn! buf))))))

;;; --- switching, transparently ---------------------------------------------------
;;; "Transparent" means testable: the buffer, its group, the record,
;;; presets, permission mode, cost history, and keybindings survive EVERY
;;; switch — the user just keeps typing. Keys are free (RET is agent-send
;;; on every lane), so one function with two mechanisms covers it:
;;;
;;;   live session + backend takes the model + target is offered
;;;       -> set_model in place; server-side context survives
;;;   anything else (lane change, dead session, model not takeable)
;;;       -> close the handle, attach the new backend, seed the transcript

;; can this chat's RUNNING backend take this model without a new session?
(define (chat-model-takeable? buf slug model)
  (and slug
       (not (equal? (agent-status slug) 'dead))
       (let ((cname (or (buffer-local-value 'agent-connector buf) *default-connector*)))
         (or (connector-can? cname 'stateless)   ; no session to lose
             (let ((offered (map car (or (buffer-local-value 'agent-models buf) '()))))
               (and (pair? offered) (member model offered)))))))

;; ONE attach. A chat that never had a runtime and a chat whose runtime
;; died are the same situation: put a fresh thread on the chat's OWN
;; connector — identity survives resets, restarts, and the runtime sweep,
;; so a restored claude-code chat comes back as claude-code — and tell it
;; what was already said. The two functions that did this had drifted:
;; one reset 'agent-queued and rescued a legacy mark, the other decided
;; seeding from a different test.
(define (chat-attach! buf)
  (let* ((cname (or (buffer-local-value 'agent-connector buf) *default-connector*))
         (mark (or (buffer-local-value 'agent-saved-mark buf) (buffer-size buf)))
         (said (string-trim (agent-seed-transcript buf))))
    (buffer-set-local! buf 'agent-saved-mark mark)
    ;; a fresh ACP session starts empty and has to be seeded; one the same
    ;; connector issued before (agent-session) remembers the conversation
    ;; and loads instead; the api lane replays the record on every request
    ;; anyway
    (let ((resume (chat-session-resumable? buf cname)))
      (buffer-set-local! buf 'agent-seed-context
        (and (not resume) (not (connector-can? cname 'stateless))
             (> mark 0) (not (equal? said ""))))
      (let ((slug (chat-attach-agent! buf cname)))
        ;; a chat that comes back leaves no "[agent stopped]" line behind
        (when (boundp (quote agent-drop-stopped-markers!))
          (agent-drop-stopped-markers! buf))
        (unless (equal? said "")
          (message (string-append "agent " slug
                                  (if resume
                                      ": reopening its session"
                                      ": revived (fresh session)"))))
        slug))))

(define (chat-ensure-runtime! buf)
  (or (buffer-local-value 'agent-slug buf) (chat-attach! buf)))

;; the one switch. connector #f keeps the current one; model "" means the
;; connector's own default. An omitted effort preserves it on the same lane;
;; "default" asks the backend to use the selected model's default.
(define (chat-switch! buf connector model &optional effort)
  (let* ((slug (buffer-local-value 'agent-slug buf))
         (cur (or (buffer-local-value 'agent-connector buf) *default-connector*))
         (cname (or connector cur))
         (same-lane? (equal? cname cur)))
    (cond
      ;; in place: nothing restarts, so nothing can be lost
      ((and same-lane? slug (not (equal? (agent-status slug) 'dead))
            (or (equal? model "")
                (and (chat-model-takeable? buf slug model)
                     (llm-session-set-model! slug model)))
            (or (not effort) (llm-session-set-effort! slug effort)))
       (unless (equal? model "") (buffer-set-local! buf 'agent-model model))
       (when effort
         (buffer-set-local! buf 'agent-effort
           (if (equal? effort "default") #f effort)))
       (agent-update-modeline! buf)
       'in-place)
      (else
        ;; identity that belongs to the OLD backend must not follow the
        ;; conversation across (a foreign model id is silently ignored by
        ;; an adapter while the modeline keeps repeating it)
        (unless same-lane?
          (buffer-set-local! buf 'agent-models #f)
          (buffer-set-local! buf 'agent-modes #f)
          (buffer-set-local! buf 'agent-mode #f)
          ;; a mode parked for the old backend names nothing on the new one
          (buffer-set-local! buf 'agent-mode-wanted #f)
          (buffer-set-local! buf 'agent-effort #f))
        (when effort
          (buffer-set-local! buf 'agent-effort
            (if (equal? effort "default") #f effort)))
        (buffer-set-local! buf 'chat-mcp-dirty #f)
        ;; the restart itself is agent-reconnect!'s job — the same one
        ;; C-RET and a preset change use. Reimplementing it here is how
        ;; the two paths drifted.
        (if slug
            (agent-reconnect! slug cname model)
            (begin
              (buffer-set-local! buf 'agent-connector cname)
              (buffer-set-local! buf 'agent-model (if (equal? model "") #f model))
              (chat-attach! buf)))
        'reattached))))

(define (chat-llm-apply! buf connector model effort)
  (chat-switch! buf connector (if (equal? model "default") "" model) effort)
  (message
    (string-append "chat LLM: " connector
      (if (equal? model "default") "" (string-append " · " model))
      (if (equal? effort "default") "" (string-append " · " effort))
      " — the conversation carries over")))

;;; --- one LLM setup, whole -------------------------------------------------
;;; A bundle is the ENTIRE choice behind C-c b: the backend, the model, the
;;; reasoning effort, the tool presets that session loads, and the permission
;;; stance it runs under. Remembering three of those five and dropping the
;;; rest is how a recalled combination came back with the wrong tools. A
;;; bundle that carries a name is one you keep.
;;;
;;; The representation is a plist, so a new field costs nothing that is
;;; already on disk:
;;;   (name "review" key "A" connector "claude-code" model "opus[1m]" effort "high"
;;;    presets (compos web) permission "ask" agent-mode "plan")

(define (llm-bundle-get bundle key fallback)
  (let loop ((xs bundle))
    (cond ((or (not (pair? xs)) (not (pair? (cdr xs)))) fallback)
          ((equal? (car xs) key) (cadr xs))
          (else (loop (cdr (cdr xs)))))))

(define (llm-bundle-put bundle key value)
  (append (list key value)
    (let loop ((xs bundle))
      (cond ((or (not (pair? xs)) (not (pair? (cdr xs)))) '())
            ((equal? (car xs) key) (loop (cdr (cdr xs))))
            (else (cons (car xs) (cons (cadr xs) (loop (cdr (cdr xs))))))))))

;; The persisted history predates presets: an old entry is a bare
;; (CONNECTOR MODEL EFFORT) list. It reads as a bundle that names no presets
;; and takes no stance, so recalling it changes only what it knew.
(define (llm-bundle-normalize b)
  (if (and (pair? b) (string? (car b)))
      (list 'connector (car b)
            'model (if (pair? (cdr b)) (cadr b) "default")
            'effort (if (and (pair? (cdr b)) (pair? (cdr (cdr b))))
                        (caddr b)
                        "default"))
      b))

(define (llm-bundle-name b) (llm-bundle-get b 'name #f))
(define (llm-bundle-key b) (llm-bundle-get b 'key #f))
(define (llm-bundle-connector b) (llm-bundle-get b 'connector *default-connector*))
(define (llm-bundle-model b) (llm-bundle-get b 'model "default"))
(define (llm-bundle-effort b) (llm-bundle-get b 'effort "default"))

;; #f is "this bundle recorded no presets", and applying it keeps the ones
;; already loaded. The empty list is "exactly none", which is a choice.
(define (llm-bundle-presets b) (llm-bundle-get b 'presets #f))
(define (llm-bundle-permission b) (llm-bundle-get b 'permission #f))
(define (llm-bundle-agent-mode b) (llm-bundle-get b 'agent-mode #f))
(define (llm-bundle-prompt-disabled b) (llm-bundle-get b 'prompt-disabled #f))
;; The accessors only read the bundle plist; the connector also reads its global default.
(domain! 'chat)
(effects! '(pure))
(public! 'llm-bundle-get "(llm-bundle-get BUNDLE KEY FALLBACK) - KEY of a bundle plist, else FALLBACK")
(public! 'llm-bundle-name "(llm-bundle-name B) - the name of bundle B, or #f")
(public! 'llm-bundle-key "(llm-bundle-key B) - the key of bundle B, or #f")
(public! 'llm-bundle-model "(llm-bundle-model B) - the model of bundle B")
(public! 'llm-bundle-effort "(llm-bundle-effort B) - the effort of bundle B")
(public! 'llm-bundle-presets "(llm-bundle-presets B) - the presets of bundle B, #f when it recorded none")
(public! 'llm-bundle-permission "(llm-bundle-permission B) - the permission of bundle B, or #f")
(public! 'llm-bundle-agent-mode "(llm-bundle-agent-mode B) - the agent mode of bundle B, or #f")
(public! 'llm-bundle-prompt-disabled "(llm-bundle-prompt-disabled B) - the prompts bundle B turns off, or #f")
(effects! '(read))
(public! 'llm-bundle-connector "(llm-bundle-connector B) - the connector of bundle B, else the default connector")
(effects! '(unknown))

;; What a bundle SETS, without its name: two bundles that configure the
;; same session are one recent choice, however each was reached.
(define (llm-bundle-setup b)
  (list (llm-bundle-connector b) (llm-bundle-model b) (llm-bundle-effort b)
        (llm-bundle-presets b) (llm-bundle-permission b)
        (llm-bundle-agent-mode b) (llm-bundle-prompt-disabled b)))

;; The whole setup on one line, with every part that is already the default
;; left out: a label says what is unusual about this bundle.
(define (llm-bundle-label b)
  (string-join
    (append
      (list (llm-bundle-connector b))
      (let ((m (llm-bundle-model b))) (if (equal? m "default") '() (list m)))
      (let ((e (llm-bundle-effort b))) (if (equal? e "default") '() (list e)))
      (let* ((p (llm-bundle-presets b))
             (extra (and p (remove (lambda (x) (equal? x 'compos)) p))))
        (cond ((not p) '())
              ((null? p) (list "no tools"))
              ;; the compos bridge is on in every session; naming it says nothing
              ((null? extra) '())
              (else (list (string-join (map symbol->string extra) "+")))))
      (let ((k (llm-bundle-permission b)))
        (if (or (not k) (equal? k "approve")) '() (list k)))
      (let ((a (llm-bundle-agent-mode b)))
        (if (or (not a) (equal? a "") (equal? a "default")) '() (list a)))
      (let ((off (llm-bundle-prompt-disabled b)))
        (if (and off (pair? off))
            (list (string-append (number->string (length off)) " prompt off"))
            '()))
      (let ((s (llm-bundle-get b 'sandbox #f)))
        (if (member s '("on" "off")) (list (string-append "sandbox " s)) '())))
    " · "))

;; The buffer whose LLM session the presets and the stance belong to. A chat
;; or an llm-mode buffer is its own session; a grouped work buffer shares its
;; group chat's session. This never CREATES a chat: the menu redraws on every
;; keystroke.
;; The session of a work buffer is its group's most recent chat. The scan
;; walks the MRU list once and asks each buffer the cheap question first
;; (is it a chat?); group-buffers-mru asked every buffer for its groups,
;; which was 60 ms per call in a hundred-buffer editor, and the dashboard
;; asks after every command. A group whose chat never reached the MRU
;; answers with its primary chat.
(define (llm-config-session buf)
  ;; No buffer means the caller had no scope: M-x runs a config command
  ;; outside the transient, and the answer must still be this buffer's
  ;; session rather than #f, which reads as "the defaults" everywhere
  ;; downstream and reports a stance the chat does not have.
  (let ((buf (or buf (current-buffer))))
    (cond ((or (chat-buffer? buf) (minor-mode-on? buf "llm-mode")) buf)
          ((and (boundp (quote buffer-group)) (buffer-group buf))
           ;; the most recent chat of the group, so the walk stops at it:
           ;; this runs on every mode-line draw, and resolving every
           ;; chat's group for the first one cost a full walk each time
           (let* ((g (buffer-group buf))
                  (chat (find (lambda (b)
                                (and (chat-buffer? b)
                                     (equal? (chat-group-id b) g)))
                              (buffer-list-mru))))
             (cond (chat chat)
                   ((and (boundp (quote group-primary-chat)) (group-primary-chat g)))
                   (else buf))))
          (else buf))))

(define (llm-config-permission buf)
  (if (boundp (quote chat-permission-mode)) (chat-permission-mode buf) 'auto))

;; The configuration menu keeps recent complete choices, not three unrelated
;; input histories. The transient records one final choice when it closes.
(defvar '*llm-config-history* '())
(define llm-config-history-limit 10)

;; Named bundles, newest first. These outlive the history: the history
;; forgets at ten, a named bundle is kept until it is forgotten by name.
(defvar '*llm-bundles* '())

;; A named bundle keeps its first menu key. List order may change; identity does not.
(define *llm-config-bundle-keys*
  '("a" "b" "c" "d" "e" "f" "g" "h" "i" "j" "k" "l" "m" "n" "o" "p" "q" "r"
    "t" "v" "w" "y" "z"))

(define (llm-bundle-next-key used)
  (let loop ((keys *llm-config-bundle-keys*))
    (cond ((null? keys) #f)
          ((member (car keys) used) (loop (cdr keys)))
          (else (car keys)))))

;; Old persisted bundles had no key, or an upper-case one from the first
;; menu. Assign one from the pool once, and keep a key that is in the pool.
;; The pool is the lower-case letters minus the menu's own keys (s u x).
(define (llm-bundles-assign-keys bundles)
  (let loop ((bs (map llm-bundle-normalize bundles)) (used '()) (out '()))
    (if (null? bs)
        (reverse out)
        (let* ((bundle (car bs))
               (saved (llm-bundle-key bundle))
               (key (if (and (member saved *llm-config-bundle-keys*)
                             (not (member saved used)))
                        saved
                        (llm-bundle-next-key used)))
               (keyed (if key (llm-bundle-put bundle 'key key) bundle)))
          (loop (cdr bs) (if key (cons key used) used) (cons keyed out))))))

(persist-global! 'llm-config-history
  (lambda () *llm-config-history*)
  (lambda (v) (set! *llm-config-history* (map llm-bundle-normalize (or v '())))))

;; The builtin presets ship with compos. A saved preset of the same name is
;; the user's edit and wins; a builtin the saved list lacks comes back. The
;; Driver drives the editor for a task (buffers, todos, groups, settings,
;; mail): its preset section is the short driver prompt (the driver preset,
;; mcp.scm) and its prompt-disabled list turns off the coding primer.
(define *llm-driver-prompt-cuts*
  '("identity" "quiet-editor" "chat-context"
    "scheme" "discovery" "reading" "repository"
    "components" "catalog" "recipes"
    "skills" "code" "code-agent"))

(define *llm-builtin-bundles*
  (list (list 'name "Driver" 'connector "claude-code" 'model "haiku"
              'presets '(compos driver)
              ;; its few tools load up front: a tool search costs a round
              'env '(("ENABLE_TOOL_SEARCH" "false"))
              'prompt-disabled *llm-driver-prompt-cuts*)
        ;; the palette's chats: Driver's tools and cuts on the direct API
        (list 'name "Driver API" 'connector "api" 'model "claude-haiku-5-5"
              'presets '(compos driver)
              'prompt-disabled *llm-driver-prompt-cuts*)))

(domain! 'llm)
(effects! '(read external execute))
(define (llm-palette-bundle)
  ;; a chat the command palette starts: Driver API, else Driver when no
  ;; Anthropic key is set
  (or (and (boundp 'llm-key) (llm-key "anthropic") (llm-bundle-named "Driver API"))
      (llm-bundle-named "Driver")))
(public! 'llm-palette-bundle
  "(llm-palette-bundle) — the preset a chat the command palette starts runs on: Driver API, or Driver when no Anthropic API key is set")
(effects! '(read))
(public! 'llm-config-session "(llm-config-session BUF) - the chat whose LLM settings BUF uses: BUF itself when it is a chat, else its group's most recent chat")
(public! 'llm-config-permission "(llm-config-permission BUF) - the permission mode of BUF, auto when none is set")
(public! 'llm-config-core "(llm-config-core BUF) - the connector, model and effort of BUF's session as a plist")
(public! 'llm-config-combination "(llm-config-combination BUF) - the whole LLM setup of BUF's session as a plist: connector, model, effort, presets, permission, agent-mode, prompt-disabled, sandbox")
(domain! 'chat)
(effects! '(unknown))

(define (llm-bundles-with-builtins bundles)
  ;; a saved builtin keeps the user's values and takes the keys it lacks
  (define (fill b)
    (let ((base (find (lambda (x) (equal? (llm-bundle-name x) (llm-bundle-name b)))
                      *llm-builtin-bundles*)))
      (if (not base)
          b
          (let loop ((ps base) (out b))
            (if (or (null? ps) (null? (cdr ps)))
                out
                (loop (cddr ps)
                      (if (memq (car ps) out) out (append out (list (car ps) (cadr ps))))))))))
  (append (map fill bundles)
          (filter (lambda (b)
                    (not (member (llm-bundle-name b) (map llm-bundle-name bundles))))
                  *llm-builtin-bundles*)))

(set! *llm-bundles* (llm-bundles-assign-keys (llm-bundles-with-builtins *llm-bundles*)))

(persist-global! 'llm-bundles
  (lambda () *llm-bundles*)
  (lambda (v) (set! *llm-bundles* (llm-bundles-assign-keys (llm-bundles-with-builtins (or v '()))))))

;; The three parts that are always cheap to read: buffer-locals, and no
;; walk to find the session. The menu redraws on every keystroke, so what
;; the menu shows comes from here.
(define (llm-config-core buf)
  ;; read from the session, as llm-config-combination does for the rest: a
  ;; plain buffer in a group shows its chat's model, not a codex fallback
  (let* ((buf (llm-config-session buf))
         (chat? (chat-buffer? buf)))
    (list
      'connector
      (or (buffer-local-value (if chat? 'agent-connector 'llm-connector) buf)
          (if chat? *default-connector* "codex-app-server"))
      'model
      (or (buffer-local-value (if chat? 'agent-model 'llm-model) buf) "default")
      'effort
      (or (buffer-local-value (if chat? 'agent-effort 'llm-effort) buf) "default"))))

;; The whole setup, including the parts that belong to the session rather
;; than to this buffer. This is what gets remembered and what gets saved.
(define (llm-config-combination buf)
  (let ((session (llm-config-session buf)))
    (append (llm-config-core buf)
      (list
        'presets
        (if (boundp (quote chat-presets-of)) (chat-presets-of session) '())
        'permission
        (symbol->string (llm-config-permission session))
        'agent-mode
        (or (buffer-local-value 'agent-mode session) "")
        'prompt-disabled
        (or (buffer-local-value 'prompt-disabled-parts session) '())
        'sandbox
        (or (buffer-local-value 'sandbox session) "group")))))

(define (llm-config-remember! bundle)
  (let ((b (llm-bundle-normalize bundle)))
    (set! *llm-config-history*
      (take
        (cons b
          (remove (lambda (old)
                    (equal? (llm-bundle-setup (llm-bundle-normalize old))
                            (llm-bundle-setup b)))
                  *llm-config-history*))
        llm-config-history-limit))
    b))

(define (llm-bundle-named name)
  (let loop ((bs *llm-bundles*))
    (cond ((null? bs) #f)
          ((equal? (llm-bundle-name (car bs)) name) (car bs))
          (else (loop (cdr bs))))))
(effects! '(read))
(public! 'llm-bundle-named "(llm-bundle-named NAME) - the saved LLM bundle called NAME, or #f")
(effects! '(unknown))

;; The name is the identity: saving over one replaces it without changing its key.
(define (llm-bundle-save! name bundle)
  (set! *llm-bundles* (llm-bundles-assign-keys *llm-bundles*))
  (let* ((old (llm-bundle-named name))
         (used (filter string? (map llm-bundle-key *llm-bundles*)))
         (key (or (and old (llm-bundle-key old)) (llm-bundle-next-key used)))
         (named (llm-bundle-put (llm-bundle-normalize bundle) 'name name))
         (b (if key (llm-bundle-put named 'key key) named)))
    (set! *llm-bundles*
      (cons b (remove (lambda (old) (equal? (llm-bundle-name old) name))
                      *llm-bundles*)))
    b))

(define (llm-bundle-forget! name)
  (set! *llm-bundles*
    (remove (lambda (old) (equal? (llm-bundle-name old) name)) *llm-bundles*))
  name)

;; One configuration surface for every LLM frontend. Chat buffers apply the
;; choice to their durable session; ordinary buffers persist it as llm-mode
;; locals, and their next turn resumes or starts the matching session.
(define (llm-config-apply! buf connector model effort)
  ;; the model belongs to the same session the presets and stance do: from a
  ;; plain buffer in a group, that is the group's chat, not the buffer itself
  (let ((buf (llm-config-session buf)))
    (if (chat-buffer? buf)
        (chat-llm-apply! buf connector model effort)
        (begin
          (let ((same-connector
                  (equal? connector (buffer-llm-connector buf))))
            ;; A model/effort change can resume the same Codex thread with new
            ;; overrides. A connector change cannot carry a foreign thread id.
            (llm-mode-reset-runtime! buf same-connector))
          (buffer-set-local! buf 'llm-connector connector)
          (buffer-set-local! buf 'llm-model
            (if (equal? model "default") #f model))
          (buffer-set-local! buf 'llm-effort
            (if (equal? effort "default") #f effort))
          (unless (minor-mode-on? buf "llm-mode")
            (enable-minor-mode! buf "llm-mode"))
          (message
            (string-append "LLM: " connector
              (if (equal? model "default") "" (string-append " · " model))
              (if (equal? effort "default") "" (string-append " · " effort))))))
    (when (boundp (quote workspace-llm-defaults-note!))
      (workspace-llm-defaults-note! buf))))

;; Applying a bundle applies ALL of it, in one pass: the stance and the
;; presets go in first so the reattach that a connector or model change
;; already performs carries the new tool surface too. A preset change on an
;; otherwise unchanged session reconnects at the end, without asking —
;; naming a whole setup IS the answer to that question.
(define (llm-bundle-apply! buf bundle)
  (if (not (buffer-exists? buf))
      #f
      (llm-bundle-apply-live! buf bundle)))

(define (llm-bundle-apply-live! buf bundle)
  (let* ((b (llm-bundle-normalize bundle))
         (session (llm-config-session buf))
         (presets (llm-bundle-presets b))
         (permission (llm-bundle-permission b))
         (mode (llm-bundle-agent-mode b))
         (prompt-disabled (llm-bundle-prompt-disabled b))
         (sandbox (llm-bundle-get b 'sandbox #f)))
    ;; the preset's adapter environment; the next session start reads it
    (buffer-set-local! session 'agent-env (llm-bundle-get b 'env #f))
    ;; on or off holds for this chat; group hands it back to the group
    (when sandbox
      (buffer-set-local! session 'sandbox (if (member sandbox '("on" "off")) sandbox #f)))
    (when (and permission (boundp (quote chat-permission-mode-set!)))
      (chat-permission-mode-set! session (string->symbol permission)))
    (when (and presets (boundp (quote chat-presets-set!)))
      (chat-presets-set! session presets))
    (when (and (not (equal? prompt-disabled #f))
               (boundp (quote chat-prompt-sections-set!)))
      (chat-prompt-sections-set! session prompt-disabled))
    (llm-config-apply! buf (llm-bundle-connector b) (llm-bundle-model b)
                       (llm-bundle-effort b))
    (when (boundp (quote chat-apply-pending-presets!))
      (chat-apply-pending-presets! session))
    (when (and mode (not (equal? mode "")) (boundp (quote agent-mode-set!)))
      (agent-mode-set! session mode))
    b))

;; Transient uses these catalog helpers to show the live model choices.
(define (chat-live-model-entry buf connector model)
  (and (equal? connector (buffer-local-value 'agent-connector buf))
       (let loop ((entries (or (buffer-local-value 'agent-models buf) '())))
         (cond ((null? entries) #f)
               ((and (pair? (car entries))
                     (equal? (car (car entries)) model))
                (car entries))
               (else (loop (cdr entries)))))))

;; A live backend model/list wins. Its compact entry is
;; (id display-name effort-values default-effort). Before that arrives (or
;; while choosing another connector), use the same normalized LLMDB catalog
;; that req_llm uses. Unknown is deliberately empty: never offer a
;; connector-wide superset that the selected model may reject.
(define (chat-model-effort-info buf connector model)
  (let* ((actual (if (equal? model "default")
                     (or (and (equal? connector (buffer-local-value 'agent-connector buf))
                              (buffer-local-value 'agent-model buf))
                         (and (connector-can? connector 'stateless) (llm-model)))
                     model))
         (live (and actual (chat-live-model-entry buf connector actual))))
    (if live
        ;; a live entry is (ID LABEL [EFFORTS [DEFAULT-EFFORT]]) and a
        ;; connector that reports neither sends only the first two
        (let* ((tail (if (pair? live) (cdr live) '()))
               (tail (if (pair? tail) (cdr tail) '()))
               (efforts (if (pair? tail) (car tail) '()))
               (tail (if (pair? tail) (cdr tail) '())))
          (list (if (pair? efforts) efforts '())
                (if (pair? tail) (car tail) "")))
        (let* ((r (and actual (llm-model-reasoning actual)))
               (effort (and r (plist-get r 'effort))))
          (list (or (and effort (plist-get effort 'values)) '())
                (or (and effort (plist-get effort 'default)) ""))))))

;; A live backend tells its session which models it serves. That answer is
;; the truth about the CONNECTOR, not about one session, so keep it: the
;; next chat on that connector — and the picker aimed at a connector nothing
;; is attached to — offers the same list, instead of a hand-written seed
;; that ages the day the provider ships a model.
(defvar '*llm-connector-models* '() 'persist #t)

(define (llm-models-remembered connector)
  (let ((e (assoc connector *llm-connector-models*)))
    (if e (cadr e) '())))

(define (llm-models-seen! connector entries)
  (when (and connector (pair? entries))
    (set! *llm-connector-models* (alist-put *llm-connector-models* connector entries)))
  entries)

;; Ask a connector for its models with no chat: open a session that nobody
;; talks to, keep the list it reports at start, and close it. A backend that
;; never answers is closed at the deadline. K hears the connector and the
;; count, or #f.
(define *llm-models-probe-deadline-ms* 30000)

(define (llm-models-probe! connector &optional k)
  (let ((id (string-append "models-probe-" connector))
        (done #f))
    (define (finish! n)
      (unless done
        (set! done #t)
        (when (member id (agent-list)) (llm-session-close! id))
        (when k (k connector n))))
    (define (handler slug events)
      (for-each
        (lambda (e)
          (let ((type (plist-get e 'type)))
            (cond ((and (equal? type 'model-state) (pair? (plist-get e 'available)))
                   (llm-models-seen! connector (plist-get e 'available))
                   (finish! (length (plist-get e 'available))))
                  ((member type '(dead error)) (finish! #f)))))
        events))
    (when (member id (agent-list)) (llm-session-close! id))
    (if (report-errors "llm-models-probe: open the session"
          (lambda ()
            (llm-session-open! id
              (agent-resolve-config (list 'connector connector 'cwd (getenv "HOME")))
              #f handler #f #f)
            #t))
        (debounce! id *llm-models-probe-deadline-ms* (lambda (_) (finish! #f)) #f)
        (finish! #f))
    id))

;; The connectors that run an agent process and report their own models
(define (llm-models-probe-connectors)
  (filter (lambda (name)
            (let ((conf (connector-config name)))
              (and (plist-get conf 'cmd) (not (plist-get conf 'hidden)))))
          (map car *agent-connectors*)))

;; The backend's own list is the menu. The declared seed shows only for a
;; connector that has not reported yet, and the picker asks it once.
(defvar '*llm-models-probed* '())

(define (chat-model-options buf connector)
  (let* ((live (and (equal? connector (buffer-local-value 'agent-connector buf))
                    (buffer-local-value 'agent-models buf)))
         (entries (if (pair? live) live (llm-models-remembered connector))))
    (when (and (null? entries)
               (not (member connector *llm-models-probed*))
               (member connector (llm-models-probe-connectors)))
      (set! *llm-models-probed* (cons connector *llm-models-probed*))
      (llm-models-probe! connector))
    (if (pair? entries)
        ;; a declared model that the connector does not list yet (a new
        ;; release the adapter has no alias for) comes after its own list
        (append
          (map (lambda (e)
                 (list (car e) (if (pair? (cdr e)) (or (cadr e) "") "")))
               entries)
          (map (lambda (m) (list m ""))
               (filter (lambda (m) (not (assoc m entries)))
                       (connector-models connector))))
        (map (lambda (m) (list m "")) (connector-models connector)))))

;; What a switch to CONNECTER offers while a thread reattaches: the models
;; its own backend reported, live from this chat when it already runs the
;; connector, the remembered list otherwise. A probe-capable connector that
;; has not spoken yet offers nothing but its default — never its declared
;; seeds, which age the day the provider ships a model the adapter has no
;; alias for — and the probe asks it now, so the list is here the next time
;; the prompt opens. A connector with no process of its own (the api lane)
;; keeps its declared list: nothing will ever report for it.
(define (chat-models-for-switch buf connector)
  (if (member connector (llm-models-probe-connectors))
      (let ((entries (or (and (equal? connector (buffer-local-value 'agent-connector buf))
                              (buffer-local-value 'agent-models buf))
                         (llm-models-remembered connector))))
        (if (pair? entries)
            (map car (chat-model-options buf connector))
            (begin
              (unless (member connector *llm-models-probed*)
                (set! *llm-models-probed* (cons connector *llm-models-probed*))
                (llm-models-probe! connector))
              '())))
      (connector-models connector)))

;; A backend's session modes are the connector's truth as well, and they
;; arrive on the same asynchronous event. Remembering them is what lets the
;; menu offer them to a chat that has not attached yet, and to one whose
;; session is still restarting after a backend switch — the wait for the
;; first mode-state event is why the row used to read "none".
(defvar '*llm-connector-modes* '() 'persist #t)

(define (llm-modes-remembered connector)
  (let ((e (assoc connector *llm-connector-modes*)))
    (if e (cadr e) '())))

(define (llm-modes-seen! connector entries)
  (when (and connector (pair? entries))
    (set! *llm-connector-modes* (alist-put *llm-connector-modes* connector entries)))
  entries)

;; the live session's own list when it has one, the connector's remembered
;; list otherwise. Entries are (id label description), as the adapter sends.
(define (chat-mode-options buf connector)
  (let ((live (and (equal? connector (buffer-local-value 'agent-connector buf))
                   (buffer-local-value 'agent-modes buf))))
    (if (pair? live) live (llm-modes-remembered connector))))

;; NOTE is the rail's footer: one line on what RET does here.
(define (llm-config-read! prompt candidates confirm cancel &optional note)
  (minibuffer-read* prompt candidates
    (append
      (list (list 'confirm confirm)
            (list 'cancel cancel)
            (list 'style "palette")
            (list 'legend '(("RET" "pick") ("C-n C-p" "select") ("TAB" "complete")
                            ("C-g" "back"))))
      (if (string? note) (list (list 'note note)) '()))))

;; A palette row with facts: (LABEL HINT "" () "" ((KEY VALUE) ...)). The
;; rail shows the facts while the row is highlighted.
(define (llm-config-row label hint facts)
  (list label hint "" '() "" facts))

;; Candidate palettes select their first row. Put CURRENT there and label it
;; explicitly; unlike pre-filling the minibuffer, this keeps every alternative
;; visible while still showing which value is active. A row's other columns
;; (its facts) ride along.
(define (llm-config-current-first candidates current)
  (let ((selected
          (map (lambda (c)
                 (cons (car c)
                       (cons (string-append "current"
                               (if (equal? (cadr c) "") ""
                                   (string-append " · " (cadr c))))
                             (cddr c))))
               (filter (lambda (c) (equal? (car c) current)) candidates)))
        (others (filter (lambda (c) (not (equal? (car c) current))) candidates)))
    (append selected others)))

;; Compatibility command for saved bindings and existing callers.
(define-command "chat-set-backend" "Choose this chat's LLM backend, model, and effort"
  (lambda () (run-command "llm-configure")))

;;; --- rich chat transcript (the agent thread design) ---------------------------
;;; A companion chat maintains the locals the chat view reads (render-mode
;;; "blocks", 'agent-blocks byte ranges, 'agent-saved-mark), so
;;; chat-view-sync! draws its prose, user cards and tool cards as any chat.
;;; No runtime behind it: the mark lives in 'agent-saved-mark, the
;;; conversation in 'chat-wire-turns.
;;; Buffer layout: [help][transcript … mark][input].

;; the prefix of a user line in the transcript. RET writes it in front of
;; the sent message; the live input carries no marker bytes at all, so no
;; edit can damage the input boundary. A chat saved before this change
;; still holds the marker at its mark; migrations.scm removes it once.
(define *chat-input-marker* "\n>>> you: ")

;; the mark never points past the end: an edit the local did not see
;; (undo, a whole-region replace from the client) could leave it there.
;; A stranded local is written back to the end, so the next keystroke
;; lands in the input instead of behind a mark nobody can reach. A whole
;; local is not written: a read must not dirty the buffer.
(define (chat-mark buf)
  (let ((saved (or (buffer-local-value 'agent-saved-mark buf) 0))
        (size (buffer-size buf)))
    (if (> saved size)
        (begin (buffer-set-local! buf 'agent-saved-mark size) size)
        saved)))

;; append at the mark — after every recorded range, so stored offsets
;; never shift; the input region past the marker slides along
(define (chat-render! buf text)
  (- (buffer-insert-at-local! buf 'agent-saved-mark text)
     (string-byte-length text)))

;;; --- the input region ------------------------------------------------------------
;;; Layout: [transcript … mark][live input]
;;;
;;; ONE function says where it starts. "Where does the input begin" used to
;;; be computed five ways — twice in Scheme off the runtime mark, once off
;;; the buffer-local, once in the payload builder, once in the renderer —
;;; and only one of them knew about 'agent-marker-bytes. Every reader takes
;;; it from here now, and the payload ships the same number to the client.
;;; 'agent-marker-bytes is 0 for every chat made after the marker left the
;;; live input; a restored chat keeps its old value until it migrates.
;;;
;;; It reads buffer-locals, never a runtime: a restored chat has no thread
;;; until its first send, and up-arrow has to work before then.

;; where the live input begins, never past the end of the buffer. A
;; message queued mid-turn does not live here — RET echoes it into the
;; transcript as a muted "queued" block (agent-echo-queued!), and the
;; input clears.
(define (chat-input-start buf)
  (min (+ (chat-mark buf) (or (buffer-local-value 'agent-marker-bytes buf) 0))
       (buffer-size buf)))

;; (START END) of the LIVE input — what RET sends
(define (chat-input-region buf)
  (list (chat-input-start buf) (buffer-size buf)))

(define (chat-input-text buf)
  (let ((r (chat-input-region buf)))
    (substring-bytes (buffer-text buf) (car r) (car (cdr r)))))
(public! 'chat-input-text
  "(chat-input-text BUF) — the text in the input area of chat BUF, the draft not yet sent")
(catalog-meta! 'function "chat-input-text" 'domain 'chat 'effects '(read))

(define (chat-clear-input! buf &optional read)
  "Delete the input. READ is the input text as the caller read it: the
input is the tail of the buffer, so those exact bytes go from the end.
A turn-end that renders between the read and this delete moves the
input start, and a region worked out again would cut the wrong bytes."
  (let ((size (buffer-size buf)))
    (if (and (string? read)
             (not (equal? read ""))
             (string-suffix? read (buffer-text buf)))
        (let ((n (string-byte-length read)))
          (buffer-delete-range! buf (- size n) n))
        (let ((r (chat-input-region buf)))
          (buffer-delete-range! buf (car r) (- (car (cdr r)) (car r)))))))

(define (chat-replace-input! buf text)
  (chat-clear-input! buf)
  (end-of-buffer!)
  (unless (equal? text "") (insert! text)))

;;; --- the conversation of record ------------------------------------------------
;;; ...moved to packages/chat.scm: the record, compaction, healing, the
;;; tool surface, the usage ledger, and the direct lane's turn context.
;;; Policy about a conversation is not the editor's business.

;; a mode whose buffer went stale OFF screen registers a catch-up
;; here; the switcher runs it for every window it just (re)filled.
;; diff-mode uses it: hidden diffs skip the expensive re-render and
;; catch up the moment they show.
;; buffer-shown-hook: (FN BUFFER)
(define (windows-shown-catchup!)
  (for-each (lambda (w) (run-hook-with-args 'buffer-shown-hook (car (cdr w))))
            (window-list)))

;;; --- llm cost inspection -----------------------------------------------------
;;; Each chat sums its own spend in the 'chat-cost buffer-local. The ledger of
;;; every turn and its report, M-x llm-costs, are in the llm-costs package.

;; What a chat cost, and — the number that decides whether it was worth it
;; — how much of its input the provider served from cache. A conversation
;; resends its whole history every turn. At a healthy hit rate that history
;; bills at about a tenth of the price; at 0% it bills at full price twice
;; over, because a cache WRITE costs more than a plain read.
(define-command "chat-cost" "Show what this chat has cost, and its cache hit rate"
  (lambda ()
    (let* ((buf (current-buffer))
           ;; billed by the backend, or estimated from the catalog
           (s (chat-spend buf))
           (c (and s (car s)))
           (u (chat-last-usage buf))
           (ctx (chat-context-tokens buf))
           (total (chat-usage-total buf))
           (rate (chat-hit-rate total)))
      (if (not (or c u ctx))
          (message "No usage reported in this chat yet")
          (message
            (string-append
              "This chat: " (if c
                                  (if (cadr s)
                                      ;; a subscription bills by its limits,
                                      ;; not by tokens: say what this is
                                      (string-append "about " (format-usd c)
                                                     " at API prices (a subscription bills by its limits)")
                                      (format-usd c))
                                  "unpriced")
              ;; what it occupies right now, which is the number a reader
              ;; asks for when a conversation feels long
              (if ctx
                  (string-append " · context "
                    (number->string (plist-get ctx 'used))
                    (let ((size (plist-get ctx 'size)))
                      (if size (string-append " of " (number->string size)) ""))
                    " tokens")
                  "")
              " · cache " (number->string (or (plist-get total 'cache-read) 0)) " read / "
              (number->string (or (plist-get total 'cache-write) 0)) " written"
              (if rate (string-append " · " rate " of input cached") "")
              (if u
                  (string-append " · last turn "
                    (number->string (or (plist-get u 'input) 0)) "→"
                    (number->string (or (plist-get u 'output) 0)) " tokens"
                    (let ((tc (plist-get u 'cost)))
                      (if tc (string-append " (" (format-usd tc) ")") "")))
                  ""))))))
  'modes '(chat-mode))

;; a new chat buffer in the current group; the old conversation stays.
;; The frame's group wins; a buffer outside any group founds one only
;; when the frame stands in none.
(define-command "chat-new" "Start a new chat buffer; with a prefix, hand a task to a new chat in a group and stay here"
  (interactive 'P)
  (lambda (prefix)
    (if prefix
        ;; fire and forget: the task goes to the todo list and its chat
        ;; works in the background; neither the group nor a window moves
        (group-read-or-create! "New chat in group: "
          (lambda (g)
            (minibuffer-read (string-append "Task for " (group-name g) ": ") '()
              (lambda (task)
                (if (equal? (string-trim task) "")
                    (message "No task, no chat")
                    (let ((r (todo-spawn-chat!
                               (todo-create task (list 'project (if (member (group-name g) (todo-projects)) (group-name g) todo-default-project)
                                                       'state "todo" 'group g))
                               g)))
                      (message (string-append "Task " (car r) " handed to " (cadr r)))))))))
        (let ((g (or (frame-group) (group-ensure! (current-buffer)))))
          (if (not g)
              (message "No group for a chat")
              (group-chat-new! g))))))

;; C-c q from anywhere: the prompt becomes a turn in this buffer's group
;; chat (founding the group first if needed) — one chat interface, always
(define-command "llm-ask" "Ask the LLM from anywhere via the minibuffer"
  (lambda ()
    (group-ask! (group-ensure! (current-buffer)))))

(define-command "chat-send-new" "Send the input to a new chat in this group; this chat keeps its conversation"
  (lambda ()
    (let* ((buf (current-buffer))
           (raw (chat-input-text buf))
           (typed (string-trim raw))
           (g (or (frame-group) (group-ensure! buf))))
      (cond ((equal? typed "") (message "Nothing to send"))
            ((not g) (message "No group for a chat"))
            (else
             (chat-clear-input! buf raw)
             (when (group-chat-new! g)
               (insert! typed)
               (run-command "agent-send"))))))
  'modes '(chat-mode))

(define-command "chat-new-here" "Start a new chat in the selected window, whatever mode that window is for"
  (lambda ()
    (let ((g (or (frame-group) (group-ensure! (current-buffer)))))
      (if (not g)
          (message "No group for a chat")
          (group-chat-new! g 'here)))))

(global-set-key "C-c n" "chat-new-here")
(global-set-key "C-c r" "chat-send-region")
(global-set-key "C-c q" "llm-ask")
;; C-c c goes to the companion, C-c C to the chat window you used last
;; the group's chat is deprecated: C-c c opens this buffer's own chat, as M-o does
(global-set-key "C-c c" "llm-companion-open")
(global-set-key "C-c C" "chat-window-select")

(global-set-key "C-c RET" "chat-companion-ask")


;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'chat)
(effects! '(write external execute))
(public! 'chat-attach-agent! "(chat-attach-agent! BUF CONNECTOR [MODEL OPTS]) — start an agent of CONNECTOR in chat BUF")
(effects! '(read))
(public! 'chat-preamble "(chat-preamble BUF) — the preamble text of chat BUF")
