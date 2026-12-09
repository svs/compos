;;; prompt-test.scm --- prompt ownership, composition, and inspection.

(domain! 'testing)
(effects! '(write display))

(define (t--prompt-chat name connector)
  (let ((buf (test-buffer! name "")))
    (buffer-set-local! buf 'mode-name "chat-mode")
    (buffer-set-local! buf 'agent-saved-mark 0)
    (buffer-set-local! buf 'agent-connector connector)
    (buffer-set-local! buf 'chat-presets '(compos))
    buf))

(define (t--prompt-cleanup &rest buffers)
  (for-each
    (lambda (buf) (when (buffer-known? buf) (buffer-kill! buf)))
    (cons "*Help*" buffers)))

(deftest 'direct-and-acp-agents-share-the-same-standing-guidance
  "both lanes compose the same named Markdown files in the same order"
  (lambda ()
    (let ((direct (compos-direct-prompt-parts))
          (acp (compos-acp-prompt-parts)))
      (check-equal! direct acp "the lane guidance is identical")
      (check-equal! (map car direct)
                    '("identity" "scope" "chat-context"
                      "scheme" "discovery" "reading" "repository"
                      "browser" "components" "catalog")
                    "the checked-in fragment order is explicit")
      (for-each
        (lambda (part)
          (check-true! (> (string-length (cadr part)) 0)
                       (string-append (car part) " is not empty")))
        direct)
      (check-equal! (hello) (prompt-parts-text acp)
                    "hello is only the shared composition")
      (check-contains! (hello) "(chat-context)"
                       "every agent learns to inspect its context")
      (check-contains! (hello) "(code-sexp-replace! BUF ANCHOR NEW [LEVELS])"
                       "agents know surgical source editing is available")
      (check-true! (< (string-length (prompt-file-text "identity.md")) 2400)
                   "identity, with the quiet-editor policy, stays compact")
      (check-true! (< (string-length (prompt-file-text "discovery.md")) 2000)
                   "discovery stays compact")
      (check-true! (< (string-length (prompt-file-text "repository.md")) 1600)
                   "repository guidance stays compact"))))

(deftest 'chat-context-names-the-conversation-and-its-companions
  "the structured context reports identity and full ambient membership"
  (lambda ()
    (with-fresh-group "prompt-context-group"
      (lambda (id)
        (let ((chat (t--prompt-chat "*prompt-context*" "api"))
              (doc "prompt-context.md")
              (hidden "prompt-context-hidden.ex"))
          (test-buffer! doc "work")
          (test-buffer! hidden "def hidden, do: :context")
          (chat-set-group! chat id)
          (buffer-add-group! doc id)
          (buffer-add-group! hidden id)
          (buffer-set-local! doc 'mode-name "text-mode")
          (buffer-set-local! hidden 'mode-name "elixir-mode")
          (buffer-context-only! hidden)
          (buffer-set-local! chat 'agent-slug "prompt-agent")
          (buffer-set-local! chat 'default-directory "/tmp/prompt-context")
          (let ((ctx (with-current-buffer chat (lambda () (chat-context)))))
            (check-equal! (plist-get ctx 'chat) (chat-stable-id! chat) "the chat goes by its id")
            (check-equal! (plist-get ctx 'agent) "prompt-agent" "the agent name")
            (check-true! (member (chat-stable-id! chat) (plist-get ctx 'group-members))
                         "the chat belongs to the group")
            (check-true! (member hidden (plist-get ctx 'group-members))
                         "context-only buffers remain agent context")
            (check-true! (member hidden (group-buffers id))
                         "context-only buffers remain raw group members")
            (check-true! (member doc (plist-get ctx 'companions))
                         "the work buffer is a companion")
            (check-equal! (plist-get ctx 'directory) "/tmp/prompt-context"
                          "the workspace directory")
            (check-equal! (plist-get ctx 'prompt) 'prospective
                          "the prompt starts prospective"))
          (chat-prompt-freeze! chat)
          (check-equal! (plist-get (chat-context chat) 'prompt) 'frozen
                        "the context reports the frozen prompt")
          (t--prompt-cleanup chat doc hidden))))))

(deftest 'the-first-message-carries-the-chat-context
  "the agent starts with chat-context in hand; it rides again when the companions change"
  (lambda ()
    (with-fresh-group "prompt-brief-group"
      (lambda (id)
        (let ((chat (t--prompt-chat "*prompt-brief*" "api"))
              (member-buf "prompt-brief.md"))
          (chat-set-group! chat id)
          (let ((first (agent-chat-context-once chat)))
            (check-true! (string-prefix? "[Chat context" first) "the first message opens with the block")
            (check-contains! first (format "~s" (chat-stable-id! chat)) "the block names the chat by its id")
            (check-contains! first (format "~s" id) "the block names the group")
            (check-equal! (agent-chat-context-once chat) "" "the next message does not repeat it")
            (test-buffer! member-buf "x\n")
            (buffer-add-group! member-buf id)
            (check-true! (string-prefix? "[Chat context" (agent-chat-context-once chat))
                         "a new companion sends it again")
            (check-equal! (agent-chat-context-once chat) "" "and only once")
            (check-true! (string-prefix? "[Chat context" (agent-chat-context-once chat #t))
                         "a fresh session sends it again"))
          (t--prompt-cleanup chat member-buf))))))

(deftest 'a-chat-id-outlives-a-rename
  "an agent holds the id; a title renames the buffer under it"
  (lambda ()
    (let* ((chat (t--prompt-chat "*prompt-rename*" "api"))
           (id (chat-stable-id! chat)))
      (check-equal! (chat-buffer id) chat "the id finds the chat")
      (let ((name (chat-title id "Prompt renamed chat")))
        (check-false! (equal? name chat) "the title renamed the buffer")
        (check-false! (chat-buffer chat) "the old name is gone")
        (check-equal! (chat-buffer id) name "the same id finds the new name")
        (check-equal! (chat-stable-id! id) id "an id is its own id")
        (check-equal! (plist-get (chat-context id) 'chat) id "chat-context takes the id")
        (check-contains! (editor-context-this-chat name) id "the Editor context names the id")
        (buffer-kill! name))
      (check-false! (chat-buffer "chat:0:0") "an unknown id finds nothing"))))

(deftest 'group-members-come-from-chat-context-not-the-system-prompt
  "changing group membership leaves the cached prompt byte-identical"
  (lambda ()
    (with-fresh-group "prompt-ambient-group"
      (lambda (id)
        (let ((chat (t--prompt-chat "*prompt-ambient*" "api"))
              (source "prompt-ambient.ex")
              (notes "prompt-ambient.md"))
          (test-buffer! source "def zz_ambient_secret, do: :hidden\n")
          (test-buffer! notes "# ZZ Ambient Heading\nprivate body text\n")
          (chat-set-group! chat id)
          (let ((before (chat-prompt-source-parts chat)))
            (buffer-add-group! source id)
            (buffer-add-group! notes id)
            (buffer-set-local! source 'mode-name "elixir-mode")
            (buffer-set-local! notes 'mode-name "morg-mode")
            (let* ((after (chat-prompt-source-parts chat))
                   (context (cadr (assoc "chat-context" after)))
                   (live (chat-context chat)))
              (check-equal! after before
                            "group changes do not invalidate the prompt prefix")
              (check-contains! context "(chat-context)"
                               "the static section tells the agent how to pull context")
              (check-true! (member source (plist-get live 'group-members))
                           "chat-context returns the new source member")
              (check-true! (member notes (plist-get live 'group-members))
                           "chat-context returns the new notes member")
              (check-false! (string-contains? (prompt-parts-text after) source)
                            "the system prompt does not hardcode buffer names")
              (check-false! (string-contains? (prompt-parts-text after) "private body text")
                            "the system prompt does not attach member text")))
          (t--prompt-cleanup chat source notes))))))

(deftest 'chat-show-prompt-shows-the-direct-prompt-and-its-composition
  "the help page names each section and includes the canonical join"
  (lambda ()
    (let ((chat (t--prompt-chat "*prompt-direct*" "api")))
      (chat-prompt-freeze! chat)
      (with-current-buffer chat (lambda () (run-command "chat-show-prompt")))
      (let ((page (buffer-text "*Help*"))
            (parts (chat-prompt-parts chat)))
        (check-contains! page "`*prompt-direct*`" "the page names the chat")
        (check-contains! page "## Composition" "the page explains the join")
        (check-contains! page "`identity`" "the page names a fragment")
        (check-contains! page "## Final joined text" "the page includes the wire text")
        (check-contains! page (prompt-parts-text parts) "the joined value is exact")
        (check-equal! (chat-prompt-report chat) (chat-prompt-report chat)
                      "recomposition is byte-identical without state changes"))
      (let ((meta (catalog-entry 'command "chat-show-prompt")))
        (check-equal! (plist-get meta 'package) "prompts" "the prompt package owns the command")
        (check-true! (member "display" (plist-get meta 'effects))
                     "the presentation effect is checked-in metadata"))
      (t--prompt-cleanup chat))))

(deftest 'chat-prompt-report-explains-the-acp-session-lifecycle
  "the ACP view distinguishes a prospective prompt from a frozen session"
  (lambda ()
    (let* ((chat (t--prompt-chat "*prompt-acp*" "codex-app-server"))
           (page (chat-prompt-report chat))
           (parts (chat-prompt-parts chat)))
      (check-true! (> (string-length page) 0) "the page renders")
      (check-equal! (car (car parts)) "identity"
                    "ACP starts with the identity section")
      (check-true! (assoc "chat-context" parts)
                   "ACP receives the chat-context section")
      (t--prompt-cleanup chat))))

(deftest 'modes-compose-named-buffer-local-prompt-fragments
  "set replaces in place; remove leaves the other mode fragments intact"
  (lambda ()
    (let ((buf (test-buffer! "*prompt-modes*" "")))
      (prompt-part-set! buf "first-mode" "first text")
      (prompt-part-set! buf "second-mode" "second text")
      (prompt-part-set! buf "first-mode" "new first text")
      (check-equal! (prompt-buffer-parts buf)
                    '(("first-mode" "new first text")
                      ("second-mode" "second text"))
                    "replacement preserves composition order")
      (prompt-part-remove! buf "first-mode")
      (check-equal! (prompt-buffer-parts buf)
                    '(("second-mode" "second text"))
                    "one mode cannot remove another mode's fragment")
      (check-true! (member 'prompt-parts chat-runtime-locals)
                   "mode setup rebuilds the derived local after restore")
      (t--prompt-cleanup buf))))

(deftest 'the-last-fragment-of-a-name-wins
  "a later fragment replaces an earlier one of the same name, in its place"
  (lambda ()
    (check-equal! (prompt-section-parts
                    '(("scope" "file") ("todo" "") ("mode" "m") ("scope" "mine")))
                  '(("scope" "mine") ("mode" "m"))
                  "one section per name, empty ones dropped")))

(deftest 'a-config-turns-one-section-off-and-on
  "the switch holds whether it runs before or after the part it names"
  (lambda ()
    (let ((buf (test-buffer! "*prompt-switch*" "")))
      (prompt-section-off! buf "todo")
      (prompt-section-off! buf 'todo)
      (check-equal! (prompt-disabled-parts buf) '("todo") "off once, by string or symbol")
      (prompt-part-set! buf "todo" "the list")
      (prompt-part-set! buf "other" "kept")
      (check-equal! (prompt-parts-enabled buf (prompt-buffer-parts buf))
                    '(("other" "kept"))
                    "a part added after the switch stays out")
      (prompt-section-on! buf "todo")
      (check-equal! (prompt-disabled-parts buf) '() "on again")
      (t--prompt-cleanup buf))))

(deftest 'the-driver-preset-takes-its-short-prompt-alone
  "the builtin Driver preset holds the driver section and turns the primer off"
  (lambda ()
    (let* ((buf (test-buffer! "*prompt-driver*" ""))
           (d (llm-bundle-named "Driver"))
           (parts (append (compos-acp-prompt-parts)
                          (preset-prompt-parts (llm-bundle-presets d))
                          (list (list "todo" "t")))))
      (check-true! d "Driver is a preset")
      (check-false! (assoc "preset:driver" (preset-prompt-parts '(compos)))
                    "no other preset carries the driver text")
      (chat-prompt-sections-set! buf (llm-bundle-prompt-disabled d))
      (check-equal! (map car (prompt-parts-enabled buf parts))
                    '("preset:driver" "todo")
                    "the driver keeps its section and the task parts")
      (buffer-set-local! buf 'agent-env (llm-bundle-get d 'env #f))
      (check-contains! (value->string (plist-get (agent-resolve-config* (list 'connector "claude-code" 'buffer buf 'model "haiku")) 'env))
                       "ENABLE_TOOL_SEARCH" "the Driver's tools load up front")
      (check-equal! (plist-get (agent-resolve-config* (list 'connector "claude-code" 'buffer buf 'model "haiku")) 'model)
                    "haiku" "and the model stays in the resolved config")
      (t--prompt-cleanup buf))))

(deftest 'the-palette-chat-runs-on-driver-api
  "Driver API is a builtin beside Driver; the palette's chat takes it, or Driver with no Anthropic key"
  (lambda ()
    (let ((a (llm-bundle-named "Driver API"))
          (d (llm-bundle-named "Driver")))
      (check-equal! (llm-bundle-connector a) "api" "Driver API runs on the direct API")
      (check-equal! (llm-bundle-prompt-disabled a) (llm-bundle-prompt-disabled d)
                    "with the Driver's prompt cuts")
      (check-equal! (llm-bundle-name (llm-palette-bundle))
                    (if (llm-key "anthropic") "Driver API" "Driver")
                    "the palette's preset falls back to Driver without a key"))))

(deftest 'a-direct-chat-keeps-its-first-prompt-until-refresh
  "source changes do not alter the wire prompt during a conversation"
  (lambda ()
    (let ((chat (t--prompt-chat "*prompt-frozen-direct*" "api")))
      (prompt-part-set! chat "mode-note" "first prompt")
      (let ((first (chat-system-prompt-parts chat #t)))
        (prompt-part-set! chat "mode-note" "changed prompt")
        (check-equal! (chat-system-prompt-parts chat #t) first
                      "later source changes do not alter the frozen prompt")
        (check-contains! (prompt-parts-text (chat-live-system-prompt-parts chat #t))
                         "changed prompt" "the live source still changes")
        (with-current-buffer chat (lambda () (run-command "chat-refresh-prompt")))
        (check-contains! (prompt-parts-text (chat-prompt-parts chat))
                         "changed prompt" "the command replaces the snapshot"))
      (check-true! (member 'chat-prompt-snapshot chat-conversation-locals)
                   "the snapshot survives restart with the conversation")
      (let ((snapshot (chat-prompt-snapshot chat)))
        (chat-clear-locals! chat chat-runtime-locals)
        (check-equal! (chat-prompt-snapshot chat) snapshot
                      "a runtime sweep preserves the frozen prompt"))
      (chat-clear-locals! chat chat-conversation-locals)
      (check-false! (chat-prompt-snapshot chat) "chat reset clears the snapshot")
      (t--prompt-cleanup chat))))

(deftest 'an-acp-chat-keeps-its-session-prompt-until-refresh
  "ACP and direct chats use the same conversation snapshot contract"
  (lambda ()
    (let* ((chat (t--prompt-chat "*prompt-frozen-acp*" "codex-app-server"))
           (conf (list 'buffer chat 'presets '(compos))))
      (prompt-part-set! chat "mode-note" "first ACP prompt")
      (let ((first (agent-system-prompt-parts conf)))
        (prompt-part-set! chat "mode-note" "changed ACP prompt")
        (check-equal! (agent-system-prompt-parts conf) first
                      "the running session keeps its frozen append")
        (check-contains! (prompt-parts-text (agent-live-system-prompt-parts conf))
                         "changed ACP prompt" "the current sources are inspectable")
        (chat-refresh-prompt! chat)
        (check-contains! (prompt-parts-text (chat-prompt-parts chat))
                         "changed ACP prompt" "refresh replaces the ACP snapshot"))
      (t--prompt-cleanup chat))))

(deftest 'prompt-sections-are-buffer-local-switches
  "both lanes omit disabled sections while inspection still lists them"
  (lambda ()
    (let ((direct (t--prompt-chat "*prompt-switch-direct*" "api"))
          (acp (t--prompt-chat "*prompt-switch-acp*" "codex-app-server")))
      (prompt-parts-set-disabled! direct '("reading"))
      (prompt-parts-set-disabled! acp '("reading"))
      (check-false! (assoc "reading" (chat-prompt-live-parts direct))
                    "the direct wire omits the section")
      (check-false! (assoc "reading" (chat-prompt-live-parts acp))
                    "the ACP wire omits the same section")
      (check-true! (and (assoc "reading" (chat-prompt-source-parts direct)) #t)
                   "inspection retains the available section")
      (check-contains! (chat-prompt-report direct) "○ `reading`"
                       "chat-show-prompt marks it off")
      (t--prompt-cleanup direct acp))))

(deftest 'semantic-sections-separate-reading-code-editing-and-scope
  "each concern is its own file section: scope, reading, and repository"
  (lambda ()
    (let* ((chat (t--prompt-chat "*prompt-taxonomy*" "api"))
           (parts (chat-prompt-source-parts chat))
           (reading (cadr (assoc "reading" parts)))
           (code (cadr (assoc "repository" parts))))
      (check-true! (and (assoc "scope" parts) #t) "scope is its own section")
      (check-contains! reading "(block-list BUF)"
                       "reading discovers generic fenced blocks")
      (check-contains! reading "(block-at-line BUF LINE)"
                       "reading locates a generic block")
      (check-contains! reading "(block-text BUF LINE)"
                       "reading reads a generic block")
      (check-contains! reading "(block-body BLOCK)"
                       "reading extracts generic block contents")
      (check-false! (string-contains? reading "(code-outline BUF)")
                    "reading does not prescribe the code API")
      (check-contains! code "## Code reading"
                       "code-specific reading belongs to code")
      (check-contains! code "## Versioning"
                       "versioning is inside editing")
      (check-true! (< (string-length code) 3200)
                   "the composed code section stays compact")
      (t--prompt-cleanup chat))))

(deftest 'a-prompt-snapshot-follows-a-rename-during-composition
  "direct, ACP and freeze: the snapshot follows identity, even when another buffer reuses the name"
  (lambda ()
    (for-each
      (lambda (lane)
        (let ((suffix (nth 0 lane)) (source (nth 1 lane))
              (install! (nth 2 lane)) (compose (nth 3 lane)))
          (for-each
            (lambda (reuse?)
              (let* ((chat (t--prompt-chat (string-append "*prompt-rename-" suffix "*") "api"))
                     (renamed (string-append "*prompt-renamed-" suffix "*"))
                     (parts '(("identity" "rename test"))))
                (install!
                  (lambda (&rest args)
                    ;; Restore the source before the tested call can fail.
                    (install! source)
                    (rename-buffer! chat renamed)
                    (when reuse? (test-buffer! chat "replacement"))
                    parts))
                (check-equal! (compose chat) parts
                              (string-append suffix ": composition succeeds"))
                (check-equal! (plist-get (chat-prompt-snapshot renamed) 'parts) parts
                              (string-append suffix ": the original conversation owns its snapshot"))
                (check-false! (chat-prompt-snapshot chat)
                              (string-append suffix ": the old name gets no snapshot"))
                (t--prompt-cleanup chat renamed)))
            '(#f #t))))
      (list
        (list "direct" chat-live-system-prompt-parts
              (lambda (v) (set! chat-live-system-prompt-parts v))
              (lambda (chat) (chat-system-prompt-parts chat #t)))
        (list "acp" agent-live-system-prompt-parts
              (lambda (v) (set! agent-live-system-prompt-parts v))
              (lambda (chat) (agent-system-prompt-parts (list 'buffer chat))))
        (list "freeze" chat-prompt-live-parts
              (lambda (v) (set! chat-prompt-live-parts v))
              (lambda (chat) (chat-prompt-freeze! chat)))))))

(deftest 'chat-thread-context-keeps-its-buffer-through-a-rename
  "record, tools, and prompt still belong to the conversation after healing"
  (lambda ()
    (let* ((chat (t--prompt-chat "*prompt-context-rename*" "api"))
           (renamed "*prompt-context-renamed*")
           (heal chat-heal!)
           (record '((role "user" blocks (("text" "original conversation")))))
           (parts '(("identity" "original prompt"))))
      (buffer-set-local! chat 'agent-slug "prompt-context-rename-slug")
      (buffer-set-local! chat 'chat-wire-turns record)
      (buffer-set-local! chat 'chat-tool-specs '(("original-tool")))
      (chat-prompt-snapshot-parts chat 'direct parts)
      (set! chat-heal!
        (lambda (buf)
          (set! chat-heal! heal)
          (rename-buffer! chat renamed)
          (test-buffer! chat "replacement")
          (heal buf)))
      (let ((context (chat-thread-context "prompt-context-rename-slug" #f)))
        (check-equal! (plist-get context 'turns) record "the original record")
        (check-equal! (plist-get context 'system) (prompt-parts-text parts)
                      "the original frozen prompt")
        (when chat-use-tools
          (check-equal! (plist-get context 'tools) '(("original-tool"))
                        "the original tool snapshot")))
      (check-false! (chat-prompt-snapshot chat) "the replacement stays untouched")
      (t--prompt-cleanup chat renamed))))
