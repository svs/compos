;;; help-guide.scm --- M-?: agent-guided help app with live cheat sheets and shipped animations.
;;;
;;; M-? works everywhere (buffers, terminals, app iframes, minibuffer prompts,
;;; transient menus, and pending prefix chords). It opens *help-guide* in the
;;; current group with a live "Here right now" sheet plus concept cheat sheets
;;; mapped to docs/02..16, looping concept animations (ui/video), and one-key
;;; handoff (`a`) to the compos help agent.

(require 'help)
(require 'howto)
(require 'help-chat)

(domain! 'learning)
(effects! '(pure))

(define *help-guide-id* "help-guide")
(define *help-guide-mode* "help-guide-mode")
(define *help-guide-detail-mode* "help-guide-detail-mode")

;; Shared verbs on BOTH listing and detail: (KEY COMMAND LABEL [TONE])
(define help-guide-verbs
  '(("a" "help-guide-ask-agent" "Ask guide" "good")
    ("t" "help-guide-tutorial" "Tutorial")
    ("k" "help-guide-describe-key" "Key?")
    ("s" "help-guide-apropos" "Search")
    ("d" "help-guide-open-doc" "Open doc")
    ("g" "help-guide-refresh" "Refresh")))

(define (help-guide--keys-card extra)
  "the keys a buffer draws: every verb, then EXTRA"
  (append (map (lambda (v) (list (car v) (string-downcase (caddr v)))) help-guide-verbs) extra))

;;; ----------------------------------------------------------- video assets

(effects! '(read))

(define (help-guide-video-path slug)
  "(help-guide-video-path SLUG) -- absolute path to the shipped .webm animation for SLUG, or #f"
  (if (not (and (string? slug) (not (equal? slug ""))))
      #f
      (let* ((file (string-append slug ".webm"))
             (root (and (boundp 'compos-project-dir) (compos-project-dir)))
             (dev (and root (string-append root "/apps/compos_core/priv/help/videos/" file)))
             (priv (string-append (compos-priv-dir) "/help/videos/" file)))
        (cond ((and dev (file-exists? dev)) dev)
              ((file-exists? priv) priv)
              (else #f)))))

(define (help-guide--doc-path rel)
  "absolute path to a docs chapter REL in the checkout, or #f"
  (let ((root (and (boundp 'compos-project-dir) (compos-project-dir))))
    (and root rel
         (let ((p (string-append root "/" rel)))
           (and (file-exists? p) p)))))

;;; ----------------------------------------------------------- live keys

(define (help-guide--tersest keys)
  (if (null? keys) "" (car (keymap--tersest keys))))

(define (help-guide--global-key cmd global)
  "live global key for CMD from GLOBAL rows, or M-x CMD when unbound"
  (let* ((matches (map car (filter (lambda (r) (equal? (cadr r) cmd)) global)))
         (k (help-guide--tersest matches)))
    (if (equal? k "") (string-append "M-x " cmd) k)))

(define (help-guide--resolve-sheet rows global)
  "turn cheat-sheet specs into ui/keymap rows ((KEY CMD DOC) ...).
A spec is (CMD DOC) for a live global lookup, or (KEY CMD DOC) for a fixed/mode key."
  (map (lambda (row)
         (if (= (length row) 2)
             (let* ((cmd (car row))
                    (doc (cadr row))
                    (k (help-guide--global-key cmd global)))
               (list k cmd doc))
             row))
       rows))

(define (help-guide--prefix-bindings prefix global)
  "every binding in GLOBAL that starts with PREFIX (e.g. \"C-x\"), as ui/keymap rows"
  (let ((pfx (string-append prefix " ")))
    (map (lambda (r)
           (let* ((cmd (cadr r))
                  (doc (if (string-prefix? "keymap:" cmd)
                           (string-append "prefix -> " (substring cmd 7 (string-length cmd)))
                           (or (ignore-errors (lambda () (command-doc cmd))) ""))))
             (list (car r) cmd doc)))
         (filter (lambda (r) (string-prefix? pfx (car r))) global))))

;;; ----------------------------------------------------------- topics (docs 02..16)

(effects! '(pure))

(define *help-guide-topics*
  (list
    (list 'id "here" 'order 1 'name "Here right now" 'section "1 Live" 'tag "live"
          'doc #f 'video #f 'video-sub #f
          'summary "Live context for the exact buffer, mode, prompt, or key prefix you pressed M-? from."
          'sections '() 'keys '() 'tips '())

    (list 'id "concepts" 'order 2 'name "Core concepts" 'section "2 Start" 'tag "docs 02"
          'doc "docs/02. CONCEPTS.md" 'video #f 'video-sub #f
          'summary "Five ideas explain all of compos: buffers, windows, groups, modes, and commands."
          'sections
          '(("The mental model"
             "A buffer holds text or a view in memory — closing a pane never kills the buffer. A window is a viewport showing one buffer; panes tile windows across your frame. A group is a workspace that keeps one task's buffers, window layout, and agent chat together. Every buffer has a major mode (its behaviour and keys), and every action is a named command you can run by key or M-x.")
            ("Everything is live Scheme"
             "Commands, modes, keymaps, UI components, and prompts are Scheme in the running editor. Press C-h k then any key to see what runs it, and M-. on any name to jump straight to its source."))
          'keys
          '(("execute-extended-command" "Run any command by name")
            ("command-palette" "Search actions by what they do")
            ("keyboard-quit" "Cancel any prompt, prefix, or selection")
            ("describe-key" "Press any key to inspect what it runs")
            ("apropos" "Search commands, functions, modes, and settings")
            ("help-chat" "Summon the compos help agent into this group")
            ("help-with-tutorial" "Open the interactive learn-by-doing tutorial"))
          'tips
          '("Press a right now to ask the compos help agent anything about compos."
            "Press C-g whenever you feel stuck in a prompt, prefix, or editing mode."))

    (list 'id "panes" 'order 3 'name "Windows, panes & focus" 'section "2 Start" 'tag "video"
          'doc "docs/03. BUFFERS, PANES, WINDOWS.md" 'video "navigation-panes"
          'video-sub "⌃x 3 · ⌘←/→ · ⌃x 2 · ⌃x o · ⌃x 0"
          'summary "Split panes side by side or stacked, glide focus spatially, and close panes without losing buffers."
          'sections
          '(("How windows and panes work"
             "Windows are stacks of buffers; closing a window hides the view but leaves the buffer open. The active window has the accent border and receives your keys. Use Cmd-arrows (s-<left>/<right>/<up>/<down>) to glide focus by direction, or C-x o to cycle.")
            ("Undo your window layout"
             "Accidentally closed a split? C-c <left> (winner-previous) brings back the window arrangement you just had."))
          'keys
          '(("split-window-right" "Split side by side")
            ("split-window-below" "Split stacked top/bottom")
            ("focus-left" "Move focus to pane on the left")
            ("focus-right" "Move focus to pane on the right")
            ("focus-up" "Move focus to pane above")
            ("focus-down" "Move focus to pane below")
            ("other-window" "Cycle focus to the next window")
            ("delete-window" "Close active window (buffer stays open)")
            ("delete-other-windows" "Keep only the active window")
            ("winner-previous" "Restore previous window layout")
            ("scroll-other-window" "Scroll the other window without leaving this one"))
          'tips
          '("Closing a pane with C-x 0 never deletes your work — the buffer is still in C-x b."
            "In an editable buffer, press C-g to return to movement mode if arrow keys are moving the caret."))

    (list 'id "buffers" 'order 4 'name "Buffers & groups" 'section "2 Start" 'tag "video"
          'doc "docs/03. BUFFERS, PANES, WINDOWS.md" 'video "buffers-groups"
          'video-sub "⌃x b · ⌃x ⌃b · ⌃x ⌃g g · ⌃x ⌃g n"
          'summary "Switch buffers inside a task, and switch groups to swap whole workspaces and layouts."
          'sections
          '(("Buffers vs files"
             "Every open file, chat, directory, list, and terminal is a buffer. C-x b switches fast inside the current group; C-x C-b opens ibuffer to see, filter, and manage all open buffers.")
            ("Groups are task workspaces"
             "A group holds one task's buffers, its saved window layout, and its own agent chat. Switching groups swaps the whole screen and remembers where you left off."))
          'keys
          '(("ibuffer-prompt" "Switch buffer in this group")
            ("ibuffer" "Open the full buffer list (mark, filter, kill)")
            ("find-file" "Open a file into a buffer")
            ("save-buffer" "Save the current buffer")
            ("kill-buffer" "Close a buffer completely")
            ("dired" "Browse a directory")
            ("buffer-goto-group" "Switch to another group")
            ("group-new" "Create a new group")
            ("group-switch-last" "Toggle back to your previous group")
            ("group-rename" "Rename the current group")
            ("group-next-mode-buffer" "Walk buffers of the same mode (e.g. chats or details)"))
          'tips
          '("Keep one group per task (e.g. a feature, an essay, an investigation) so your agent chat has clean context."))

    (list 'id "commands" 'order 5 'name "M-x, palettes & discovery" 'section "2 Start" 'tag "video"
          'doc "docs/02. CONCEPTS.md" 'video "commands-mx"
          'video-sub "⌥x · ⌘p · ⌃h k · ⌃h a · ⌃g"
          'summary "Never memorize everything: find any command by name or intent, and inspect any key live."
          'sections
          '(("M-x and the Command Palette"
             "Every editor action has a name. M-x fuzzy-searches commands and displays each command's live keybinding beside it. s-p opens the Command Palette to search by intent.")
            ("Self-documenting editor"
             "You never need to guess what a key or mode does: C-h k inspects the next key you press, C-h m describes the current mode, C-h a searches everything by words, and M-? brings you right here from anywhere."))
          'keys
          '(("execute-extended-command" "Run any command by name")
            ("command-palette" "Search commands by intent")
            ("help-guide" "Open this Help Guide from anywhere")
            ("describe-key" "Press a key to see what command it runs")
            ("describe-mode" "Describe the current buffer's mode and keys")
            ("describe-bindings" "List every binding active in this buffer")
            ("apropos" "Search commands, functions, modes, and settings")
            ("help-for-help" "List all help commands and how-to tasks")
            ("how-do-i" "Search task-oriented how-to answers")
            ("keyboard-quit" "Cancel any prompt or command immediately"))
          'tips
          '("If you started a prefix like C-x and forgot the second key, press M-? — 'Here right now' lists every binding under that prefix."))

    (list 'id "editing" 'order 6 'name "Everyday editing & search" 'section "3 Core" 'tag "video"
          'doc "docs/04. EVERYDAY EDITING.md" 'video "everyday-editing"
          'video-sub "⌃s · ⌥% · ⌃/ · ⌃x r m · ⌃g"
          'summary "Fast incremental search, query replace, reliable undo, bookmarks, and familiar editing keys."
          'sections
          '(("Search and replace"
             "C-s searches forward live as you type; press C-s again to hop to the next match, C-r for previous, RET to land, or C-g to snap back where you started. M-% walks replacements interactively.")
            ("Familiar keys work too"
             "Arrows, Shift-select, Home/End, Cmd-C/Cmd-V, and Cmd-A work out of the box. C-/ undoes cleanly, and bookmarks (C-x r m / C-x r b) remember spots across files."))
          'keys
          '(("isearch-forward" "Search forward as you type")
            ("isearch-backward" "Search backward as you type")
            ("query-replace" "Interactive search and replace")
            ("undo" "Undo the last change")
            ("goto-line" "Jump directly to a line number")
            ("bookmark-set" "Save a named bookmark at point")
            ("bookmark-jump" "Jump to a saved bookmark")
            ("cua-select-all" "Select the whole buffer")
            ("beginning-of-buffer" "Jump to the start of the buffer")
            ("end-of-buffer" "Jump to the end of the buffer"))
          'tips
          '("Press M-x text-scale-increase or s-+ / s-- to zoom text in a buffer."))

    (list 'id "code" 'order 7 'name "Working on code" 'section "3 Core" 'tag "video"
          'doc "docs/05. CODE.md" 'video "code-mode"
          'video-sub "⌃x p f · ⌃x p g · ⌥. · ⌥g i"
          'summary "Project file finder, ripgrep search, jump to definition, imenu outlines, diffs, and Scheme REPL."
          'sections
          '(("Navigate by project and structure"
             "C-x p f jumps to any file in your git/jj project; C-x p g runs ripgrep across it. Inside a source file, M-g i (imenu) lists every definition and M-. jumps to the definition under point.")
            ("Scheme is live"
             "In Scheme files, C-x C-e evaluates the expression before point right inside the running editor, and M-x scheme-repl opens a live REPL."))
          'keys
          '(("project-find-file" "Fuzzy-find a file in the current project")
            ("project-ripgrep" "Search text across the project")
            ("project-dired" "Open Dired at the project root")
            ("imenu" "Jump to any function or heading in this buffer")
            ("M-." "jump-to-definition" "Jump to definition of symbol at point (in code/help modes)")
            ("eval-last-sexp" "Evaluate the Scheme expression before point")
            ("eval-expression" "Evaluate a quick Scheme expression in the minibuffer")
            ("scheme-repl" "Open or jump to the Scheme REPL"))
          'tips
          '("In *Help* or code buffers, click any symbol name or press M-. to read its live implementation."))

    (list 'id "writing" 'order 8 'name "Writing, Markdown & Morg" 'section "3 Core" 'tag "video"
          'doc "docs/06. WRITING.md" 'video "writing-morg"
          'video-sub "⇥ fold · ⌃c ⌃v preview · ⌥o inline AI"
          'summary "Structured Markdown & Morg outlines, clean rendered preview, executable blocks, and inline AI."
          'sections
          '(("Structure and preview"
             "Morg turns Markdown into an outliner: press TAB on any heading to fold or unfold its section, and C-c C-v to flip between editable source and clean rendered preview.")
            ("Inline AI and live blocks"
             "Select text or place point and press M-o to ask an AI model right inside the document, or run ```scheme fenced blocks directly in place."))
          'keys
          '(("TAB" "morg-cycle" "Fold or unfold the heading at point (in morg-mode)")
            ("preview-mode" "Toggle rendered Markdown preview")
            ("llm-companion-open" "Open inline AI companion on this document")
            ("imenu" "Jump to any heading in the document")
            ("narrow-to-region" "Focus the buffer on just the selected region")
            ("widen" "Reveal the whole buffer again after narrowing"))
          'tips
          '("Try M-x writing-mode for a calm centered reading and writing column."))

    (list 'id "agents" 'order 9 'name "Agents & chat" 'section "3 Core" 'tag "video"
          'doc "docs/07. AGENTS.md" 'video "agents-chat"
          'video-sub "⌃c ↩ · ⌃c b · ⌃c h · ⌃`"
          'summary "Every group has an agent that sees your workspace, works quietly on buffers, and renders rich cards."
          'sections
          '(("Work together in a group"
             "Press C-c RET from any buffer to ask your group's agent about what you're looking at. The agent works on buffers quietly without stealing your focus or panes, unless you ask it to show something.")
            ("The compos help agent"
             "Press a right here (or C-c h anywhere) to summon the compos help agent into your current group. It knows where you pressed M-?, teaches keys live, and can play these concept animations directly in chat."))
          'keys
          '(("chat-companion-ask" "Ask this group's agent about the current buffer")
            ("help-chat" "Summon or return from the compos help agent")
            ("llm-configure" "Choose model, connector, preset, or prompt sections")
            ("chat-new" "Start a fresh chat in this group")
            ("group-next-mode-buffer" "Cycle through chats in this group")
            ("chat-toggle-view" "Toggle rendered vs source chat view")
            ("M-<up> / M-<down>" "chat-select-block" "Step through component cards in a chat")
            ("M-RET" "chat-card-action" "Run the default action on a chat card"))
          'tips
          '("Press a in this Help Guide to ask the help agent to walk you through any command live."))

    (list 'id "todos" 'order 10 'name "Todos & workflows" 'section "4 Workflows" 'tag "docs 09"
          'doc "docs/09. TODOS + WORKFLOWS.md" 'video #f 'video-sub #f
          'summary "One shared todo list for you and every agent, plus event listeners, cron jobs, and workflows."
          'sections
          '(("Shared tasks across groups"
             "You and your agents share one todo app (M-x todo). Each task keeps its goal, notes, current status, and log — so any agent can pick up a task cleanly without reading old chat history.")
            ("Reactivity and workflows"
             "Agents listen to events (tests finishing, incoming mail, webhooks, schedules) instead of polling, and wake up automatically when work completes."))
          'keys
          '(("todo" "Open the shared Todos app")
            ("todo-new" "Create a new todo task")
            ("notifications" "See recent notices and jump to them")
            ("events-list" "Inspect the live event bus"))
          'tips
          '("Ask any agent to 'file a todo in <group>' — it files the task and kicks off work in that group."))

    (list 'id "apps" 'order 11 'name "Apps & lists" 'section "4 Workflows" 'tag "video"
          'doc "docs/10. APPS.md" 'video "apps-lists"
          'video-sub "n/p · / filter · > sort · < group · ⌥↩ · q"
          'summary "Every compos app shares one muscle memory: a filterable list, a live detail pane, and identical keys on both."
          'sections
          '(("One pattern everywhere"
             "Whether you're in Help Guide, Todos, Dired, ibuffer, Mail, or Sentry, the keys are the same: n/p moves rows and updates the detail pane beside it, / filters, > sorts, < groups, and ? shows the full keys card.")
            ("Walk and keep details"
             "Every row you visit gets its own detail buffer in the same pane. Press C-` in a detail to flip through ones you visited, M-RET to keep one permanently, and q on the list to close the app cleanly."))
          'keys
          '(("n / p" "next / prev" "Move rows (updates the detail pane live)")
            ("/" "list-filter" "Narrow rows by typing")
            ("> / >>" "list-cycle-sorting" "Cycle sort column / reverse sort order")
            ("<" "list-cycle-grouping" "Cycle row grouping")
            ("?" "list-keys-toggle" "Expand the full keys card")
            ("C-`" "detail-next" "Walk recently viewed detail pages")
            ("M-RET" "detail-keep" "Keep this detail buffer even after q")
            ("q" "quit-window" "Close the app and its unkept details"))
          'tips
          '("You are using a compos app right now! Try pressing /, >, <, and ? on the *help-guide* list."))

    (list 'id "customize" 'order 12 'name "Customize & extend" 'section "5 Reference" 'tag "docs 12"
          'doc "docs/12. CUSTOMIZE.md" 'video #f 'video-sub #f
          'summary "Change themes, fonts, settings, keybindings, and write your own live Scheme in ~/.compos/init.scm."
          'sections
          '(("Settings and appearance"
             "M-x customize browses settings and saves changes persistently. M-x load-theme switches colour themes immediately, and M-x keys shows every binding so you can rebind any key.")
            ("Extend with Scheme"
             "Put personal Scheme in ~/.compos/init.scm. Changes to packages reload live on save — no restart needed."))
          'keys
          '(("customize" "Browse and save editor settings")
            ("load-theme" "Switch colour theme")
            ("keys" "Inspect and rebind keys")
            ("reload-file" "Reload a modified Scheme file into the live session")
            ("describe-variable" "Inspect a customizable variable and its value"))
          'tips
          '("Ask any agent to 'change my font' or 'bind a key' — it uses customize-save! so settings persist."))

    (list 'id "troubleshooting" 'order 13 'name "Stuck? Quick fixes" 'section "5 Reference" 'tag "docs 16"
          'doc "docs/16. TROUBLESHOOTING.md" 'video #f 'video-sub #f
          'summary "Escape any mode, recover windows, read error messages, or restart cleanly without losing buffers."
          'sections
          '(("First aid"
             "C-g cancels almost anything — prompts, prefixes, searches, or focus inside an app iframe. C-c <left> restores closed windows. M-x view-messages shows recent editor output and errors.")
            ("Clean restart"
             "M-x restart-daemon saves all buffers, windows, and groups, restarts the BEAM daemon, and restores your workspace right where you left it."))
          'keys
          '(("keyboard-quit" "Cancel current prompt, search, prefix, or app focus")
            ("winner-previous" "Restore previous window layout")
            ("view-messages" "Inspect *Messages* log")
            ("describe-buffer-locals" "Inspect this buffer's local variables")
            ("restart-daemon" "Save workspace and cleanly restart compos"))
          'tips
          '("Press a to ask compos help to diagnose whatever is happening in your current buffer."))))

;;; ----------------------------------------------------------- origin context

(effects! '(read))

(define *help-guide-origin* (if (boundp '*help-guide-origin*) *help-guide-origin* #f))
(define *help-guide-current-topic* (if (boundp '*help-guide-current-topic*) *help-guide-current-topic* "here"))

(define (help-guide-origin)
  "(help-guide-origin) -- where the user pressed M-?, as a plist (buffer mode mode-doc group group-name symbol routed suggested-topic current-topic)"
  (if *help-guide-origin*
      (plist-put *help-guide-origin* 'current-topic *help-guide-current-topic*)
      #f))

(define (help-guide-topics) *help-guide-topics*)

(define (help-guide-topic id)
  "(help-guide-topic ID) -- topic record plist for ID, or #f"
  (find (lambda (t) (equal? (plist-get t 'id) id)) *help-guide-topics*))

(define (help-guide-videos)
  "(help-guide-videos) -- every shipped help animation as (SLUG TITLE SUB PATH) for topics whose video exists on disk"
  (filter (lambda (x) x)
    (map (lambda (t)
           (let* ((slug (plist-get t 'video))
                  (path (and slug (help-guide-video-path slug))))
             (and path (list slug (plist-get t 'name) (or (plist-get t 'video-sub) "") path))))
         *help-guide-topics*)))

(define (help-guide--suggest-topic mode routed)
  "best concept topic id for MODE and ROUTED context"
  (let ((m (or mode ""))
        (surf (and routed (plist-get routed 'surface))))
    (cond ((or (equal? surf 'minibuffer) (equal? surf 'prefix) (equal? surf 'transient)) "commands")
          ((or (string-contains? m "chat") (string-contains? m "agent")) "agents")
          ((or (string-contains? m "morg") (string-contains? m "markdown") (string-contains? m "writing")) "writing")
          ((or (string-contains? m "code") (string-contains? m "scheme") (string-contains? m "elixir")
               (string-contains? m "diff") (string-contains? m "prog") (string-contains? m "ts-")) "code")
          ((string-contains? m "todo") "todos")
          ((or (string-contains? m "dired") (string-contains? m "ibuffer") (string-contains? m "list")) "apps")
          ((string-contains? m "term") "panes")
          (else "concepts"))))

(define (help-guide--buffer-of-guide? buf)
  (let ((m (and buf (buffer-known? buf) (buffer-local-value 'mode-name buf))))
    (or (equal? m *help-guide-mode*)
        (equal? m *help-guide-detail-mode*))))

(effects! '(write))

(define (help-guide--capture-origin!)
  "record where the user pressed M-?, unless already inside the help guide"
  (let* ((routed (and (boundp '*help-routed-context*) *help-routed-context*))
         (here (current-buffer)))
    (when (boundp '*help-routed-context*) (set! *help-routed-context* #f))
    (unless (help-guide--buffer-of-guide? here)
      (let* ((mode (or (buffer-local-value 'mode-name here) "fundamental-mode"))
             (mdoc (or (mode-doc mode) ""))
             (minors (if (boundp 'buffer-minor-modes) (or (ignore-errors (lambda () (buffer-minor-modes here))) '()) '()))
             (g (and (boundp 'group-here) (group-here)))
             (gname (and g (ignore-errors (lambda () (group-name g)))))
             (sym (ignore-errors (lambda () (help--symbol-at))))
             (lkeys (ignore-errors (lambda () (local-keys here))))
             (sug (help-guide--suggest-topic mode routed)))
        (set! *help-guide-origin*
              (list 'buffer here
                    'mode mode
                    'mode-doc mdoc
                    'minor-modes minors
                    'group g
                    'group-name gname
                    'read-only (buffer-read-only? here)
                    'symbol sym
                    'local-keys (or lkeys '())
                    'routed routed
                    'suggested-topic sug))))))

;;; ------------------------------------------------------------- listing

(effects! '(read))

(define help-guide-groupings '("section" "none" "media"))
(define (help-guide--group-by buf) (or (buffer-local-value 'help-guide-group buf) "section"))
(define (help-guide--sep? p) (equal? (plist-get p 'kind) "sep"))

(define (help-guide--section buf t)
  (let ((g (help-guide--group-by buf)))
    (cond ((equal? g "section") (plist-get t 'section))
          ((equal? g "media") (if (plist-get t 'video) "1 With animation" "2 Reference"))
          (else ""))))

(define (help-guide--sort-key buf t)
  (let ((s (list-sort-by buf)))
    (cond ((equal? s "topic") (plist-get t 'name))
          ((equal? s "kind") (or (plist-get t 'tag) ""))
          (else (plist-get t 'order)))))

(define (help-guide--uniq xs)
  (let loop ((xs xs) (out '()))
    (cond ((null? xs) (reverse out))
          ((member (car xs) out) (loop (cdr xs) out))
          (else (loop (cdr xs) (cons (car xs) out))))))

(define (help-guide--rows buf)
  (let* ((by (lambda (t) (help-guide--section buf t)))
         (secs (sort (help-guide--uniq (map by *help-guide-topics*))))
         (grouped? (not (equal? (help-guide--group-by buf) "none"))))
    (apply append
      (map (lambda (sec)
             (let* ((in (filter (lambda (t) (equal? (by t) sec)) *help-guide-topics*))
                    (up (map caddr (sort (map (lambda (t) (list (help-guide--sort-key buf t) (plist-get t 'order) t)) in))))
                    (rows (if (list-sort-desc? buf) (reverse up) up))
                    (label (if (and (> (string-length sec) 2) (equal? (substring sec 1 2) " "))
                               (substring sec 2 (string-length sec))
                               sec)))
               (if grouped?
                   (cons (list 'kind "sep" 'id (string-append "sep:" sec) 'name label) rows)
                   rows)))
           secs))))

(effects! '(write))

(define (help-guide--regroup! buf)
  (let* ((now (help-guide--group-by buf))
         (tail (member now help-guide-groupings))
         (next (if (and tail (pair? (cdr tail))) (cadr tail) (car help-guide-groupings))))
    (buffer-set-local! buf 'help-guide-group next)
    (list-refresh! buf)
    (message (string-append "Help Guide grouped by " next))))

(effects! '(read))

(define (help-guide--badge-tone t)
  (let ((id (plist-get t 'id)))
    (cond ((equal? id "here") "good")
          ((plist-get t 'video) "info")
          (else "warn"))))

(define (help-guide--badge-text t)
  (if (equal? (plist-get t 'id) "here")
      (if *help-guide-origin* (or (plist-get *help-guide-origin* 'mode) "live") "live")
      (if (and (plist-get t 'video) (help-guide-video-path (plist-get t 'video)))
          "▶ video"
          (or (plist-get t 'tag) "guide"))))

(define (help-guide--cells buf t)
  (if (help-guide--sep? t)
      (list (list (plist-get t 'name) "list-section-name") "" "")
      (list (plist-get t 'name)
            (help-guide--badge-text t)
            (plist-get t 'summary))))

(define (help-guide--columns buf)
  (list (list "TOPIC" 26 'style 'title 'sort "topic")
        (list "TYPE" 12 'style (lambda (b t) (if (help-guide--sep? t) #f (list 'badge (help-guide--badge-tone t)))) 'sort "kind")
        (list "ABOUT" #f 'style 'dim)))

(define (help-guide--listing)
  (list-mode-group-buffer *help-guide-mode*))

(define (help-guide--list-imenu buf)
  (filter (lambda (r) r)
    (map (lambda (t off)
           (and (not (help-guide--sep? t))
                (list (with-current-buffer buf (lambda () (line-number-at-pos off)))
                      "topic" (plist-get t 'name) (plist-get t 'summary))))
         (help-guide--rows buf) (list-offsets buf))))

(effects! '(write display))

(mode-icon! *help-guide-mode* "")

(define-list-mode! *help-guide-mode*
  (list
    'doc (string-append
           "The compos Help Guide (M-?). Pick any topic to read its live-key cheat sheet and watch its short animation. "
           "a summons the compos help agent with your current context, t opens the tutorial, k describes a key, s searches with apropos, d opens the full doc chapter, g refreshes. "
           "/ filters topics, > sorts, < groups, q closes the guide and its detail pages.")
    'buffer "*help-guide*"
    'transient #f
    'selection-face "select"
    'selection-trim 1
    'rows help-guide--rows
    'key (lambda (buf t) (plist-get t 'id))
    'markable? (lambda (buf t) #f)
    'columns help-guide--columns
    'cells help-guide--cells
    'layouts (list (list 'name 'narrow 'max-cols (lambda (buf) 56)
                         'columns (lambda (buf) (let ((c (help-guide--columns buf))) (list (car c) (cadr c))))
                         'cells (lambda (buf t) (let ((c (help-guide--cells buf t))) (list (car c) (cadr c)))))
                   (list 'name 'wide 'default #t))
    'regroup help-guide--regroup!
    'section? (lambda (buf t) (help-guide--sep? t))
    'separator? (lambda (buf t) (help-guide--sep? t))
    'preview (lambda (buf t) (help-guide-show-detail! t))
    'title (lambda (buf)
             (if *help-guide-origin*
                 (string-append "Help Guide  ·  from " (plist-get *help-guide-origin* 'buffer)
                                " (" (plist-get *help-guide-origin* 'mode) ")")
                 "Help Guide  ·  learn compos"))
    'noun "topic"
    'footer (lambda (buf) (help-guide--keys-card '(("/" "filter") (">" "sort") ("<" "group") ("q" "quit"))))
    'keys (append (map (lambda (v) (list (car v) (cadr v))) help-guide-verbs)
                  '(("q" "quit-window")))))

;;; -------------------------------------------------------------- detail

(mode-icon! *help-guide-detail-mode* "")

(define-mode *help-guide-detail-mode* (lambda () (buffer-set-read-only! (current-buffer) #t)))
(mode-keys! *help-guide-detail-mode*
  (append (map (lambda (v) (list (car v) (cadr v))) help-guide-verbs)
          '(("q" "quit-window"))))
(mode-doc! *help-guide-detail-mode*
  "One Help Guide cheat sheet: concept explanation, looping animation, and live keybindings. a asks the compos help agent, t opens the tutorial, k describes a key, s searches with apropos, d opens the full doc, g refreshes, C-` walks opened sheets, M-RET keeps this one.")

(detail-name! *help-guide-detail-mode*
  (lambda (buf) (string-append "*Help: " (or (buffer-local-value 'help-guide-name buf) buf) "*")))
(app-detail-keys! *help-guide-mode* *help-guide-detail-mode*)
(app-watch-define! *help-guide-mode*)
(app-watch-define! *help-guide-detail-mode*)

(effects! '(pure))
(define (help-guide-detail-buffer t) (string-append "*help-guide:" (plist-get t 'id) "*"))

(effects! '(read))

(define (help-guide--actions-bar)
  (component 'ui/actions
    (list 'actions (map (lambda (v) (if (pair? (cdddr v))
                                        (list (cadr v) (caddr v) (car v) (cadddr v))
                                        (list (cadr v) (caddr v) (car v))))
                        help-guide-verbs))))

(define (help-guide--symbol-block sym)
  (if (not (and (string? sym) (not (equal? sym ""))))
      '()
      (let* ((cmd? (and (command-fn sym) #t))
             (fn (ignore-errors (lambda () (help--api-entry sym))))
             (md (mode-doc sym)))
        (cond
          (cmd?
            (let ((k (help-guide--global-key sym (global-keys))))
              (list (component 'ui/callout
                      (list 'label (string-append "At point: command " sym) 'tone "note"
                            'body (list (list 'tag "c-group" 'class "c-prose"
                                              'text (string-append (or (command-doc sym) "") "  (" k ")"))
                                        (component 'ui/actions
                                          (list 'actions (list (list (string-append "help-guide:source:cmd:" sym) "Open source" "M-."))))))))))
          (fn
            (list (component 'ui/callout
                    (list 'label (string-append "At point: function " (car fn)) 'tone "note"
                          'body (list (list 'tag "c-group" 'class "c-prose"
                                            'text (string-append (nth 2 fn) " — " (nth 1 fn)))
                                      (component 'ui/actions
                                        (list 'actions (list (list (string-append "help-guide:source:def:" (car fn)) "Open source" "M-.")))))))))
          (md
            (list (component 'ui/callout
                    (list 'label (string-append "At point: mode " sym) 'tone "note"
                          'body (list (list 'tag "c-group" 'class "c-prose" 'text md))))))
          (else '())))))

(define (help-guide--routed-block routed global)
  (if (not routed)
      '()
      (let ((surf (plist-get routed 'surface))
            (pending (plist-get routed 'pending))
            (prompt (plist-get routed 'prompt))
            (input (plist-get routed 'input))
            (tr (plist-get routed 'transient)))
        (cond
          ((and (equal? surf 'prefix) (pair? pending))
            (let* ((pfx (string-join pending " "))
                   (sub (help-guide--prefix-bindings pfx global)))
              (list (component 'ui/callout
                      (list 'label (string-append "Pending prefix: " pfx) 'tone "note"
                            'body (append
                                    (list (list 'tag "c-group" 'class "c-prose"
                                                'text (string-append "You pressed " pfx " then M-?. Here are the bindings under " pfx " (C-g cancels any prefix):")))
                                    (if (pair? sub)
                                        (list (component 'ui/keymap (list 'keys (take sub (min 24 (length sub))))))
                                        (list (list 'tag "c-group" 'class "c-prose c-dim" 'text "No bindings under this prefix.")))))))))
          ((equal? surf 'minibuffer)
            (list (component 'ui/callout
                    (list 'label "Active prompt" 'tone "note"
                          'body (list (list 'tag "c-group" 'class "c-prose"
                                            'text (string-append "You pressed M-? inside prompt: " (or prompt "minibuffer")
                                                                 (if (and (string? input) (not (equal? input "")))
                                                                     (string-append " (typed: \"" input "\")") "")
                                                                 ". Type to filter, Up/Down or C-n/C-p to pick, RET to accept, C-g to cancel.")))))))
          ((equal? surf 'transient)
            (list (component 'ui/callout
                    (list 'label (string-append "Transient menu" (if tr (string-append ": " (format "~a" tr)) "")) 'tone "note"
                          'body (list (list 'tag "c-group" 'class "c-prose"
                                            'text "You pressed M-? inside a transient menu. Press any highlighted key to toggle or run an option, or C-g / ESC to close."))))))
          ((equal? surf 'completion)
            (list (component 'ui/callout
                    (list 'label "Completion popup" 'tone "note"
                          'body (list (list 'tag "c-group" 'class "c-prose"
                                            'text "You pressed M-? while completing at point. Use Up/Down to choose, RET or TAB to insert, or C-g to dismiss."))))))
          (else '())))))

(define (help-guide--here-blocks global)
  (let* ((o *help-guide-origin*)
         (buf (if o (plist-get o 'buffer) (current-buffer)))
         (mode (if o (plist-get o 'mode) (or (buffer-local-value 'mode-name buf) "fundamental-mode")))
         (mdoc (if o (plist-get o 'mode-doc) (or (mode-doc mode) "")))
         (gname (and o (plist-get o 'group-name)))
         (minors (if o (plist-get o 'minor-modes) '()))
         (sym (and o (plist-get o 'symbol)))
         (routed (and o (plist-get o 'routed)))
         (lkeys (if o (plist-get o 'local-keys) '()))
         (sug-id (if o (plist-get o 'suggested-topic) "concepts"))
         (sug (help-guide-topic sug-id))
         (vslug (and sug (plist-get sug 'video)))
         (vpath (and vslug (help-guide-video-path vslug)))
         (local-rows (map (lambda (r)
                            (list (car r) (cadr r)
                                  (or (ignore-errors (lambda () (command-doc (cadr r)))) "")))
                          (take lkeys (min 20 (length lkeys)))))
         (essentials (help-guide--resolve-sheet
                       '(("execute-extended-command" "Run any command by name")
                         ("command-palette" "Search commands by intent")
                         ("keyboard-quit" "Cancel prompt / return to movement")
                         ("split-window-right" "Split side by side")
                         ("focus-right" "Glide focus to pane on the right")
                         ("ibuffer-prompt" "Switch buffer in this group")
                         ("chat-companion-ask" "Ask this group's agent")
                         ("help-chat" "Summon compos help agent")
                         ("describe-key" "Inspect any key"))
                       global)))
    (append
      (list
        (component 'ui/title (list 'text "Here right now" 'badge mode 'tone "good"))
        (component 'ui/meta
          (list 'segs (append
                        (list (list "" (string-append "Buffer: " buf)))
                        (if gname (list '("c-sep" "  ·  ") (list "c-dim" (string-append "Group: " gname))) '())
                        (if (pair? minors) (list '("c-sep" "  ·  ") (list "c-dim" (string-join minors ", "))) '()))))
        (help-guide--actions-bar))
      (help-guide--routed-block routed global)
      (help-guide--symbol-block sym)
      (if (and (string? mdoc) (not (equal? mdoc "")))
          (list (component 'ui/group
                  (list 'title (string-append "About " mode)
                        'body (list (list 'tag "c-group" 'class "c-prose" 'text mdoc)))))
          '())
      (if sug
          (list (component 'ui/callout
                  (list 'label "Recommended guide for where you are" 'tone "note"
                        'body (append
                                (list (list 'tag "c-group" 'class "c-prose"
                                            'text (string-append (plist-get sug 'name) " — " (plist-get sug 'summary))))
                                (list (component 'ui/actions
                                        (list 'actions (list (list (string-append "help-guide:topic:" sug-id)
                                                                   (string-append "Open " (plist-get sug 'name))
                                                                   "RET" "good")))))))))
          '())
      (if vpath
          (list (component 'ui/video
                  (list 'path vpath
                        'title (string-append "Quick visual: " (plist-get sug 'name))
                        'sub (or (plist-get sug 'video-sub) "")
                        'loop #t)))
          '())
      (list
        (component 'ui/group
          (list 'title (string-append "Keys in " buf " (" (number->string (length lkeys)) ")")
                'body (if (pair? local-rows)
                          (list (component 'ui/keymap (list 'keys local-rows)))
                          (list (list 'tag "c-group" 'class "c-prose c-dim"
                                      'text "This buffer adds no mode-specific keys of its own; global keys below apply.")))))
        (component 'ui/group
          (list 'title "Essential keys everywhere"
                'body (list (component 'ui/keymap (list 'keys essentials)))))
        (list 'tag "c-group" 'class "c-dim" 'text "Press a to ask compos help about this buffer · q closes")))))

(define (help-guide--topic-blocks t global)
  (let* ((vslug (plist-get t 'video))
         (vpath (and vslug (help-guide-video-path vslug)))
         (doc-rel (plist-get t 'doc))
         (doc-exists? (and doc-rel (help-guide--doc-path doc-rel) #t))
         (sections (plist-get t 'sections))
         (keys (help-guide--resolve-sheet (plist-get t 'keys) global))
         (tips (plist-get t 'tips)))
    (append
      (list
        (component 'ui/title (list 'text (plist-get t 'name)
                                   'badge (help-guide--badge-text t)
                                   'tone (help-guide--badge-tone t)))
        (component 'ui/meta
          (list 'segs (append
                        (list (list "" (plist-get t 'summary)))
                        (if doc-rel
                            (list '("c-sep" "  ·  ")
                                  (list "c-dim" (if doc-exists? doc-rel (string-append doc-rel " (bundled sheet)"))))
                            '()))))
        (help-guide--actions-bar))
      (if vpath
          (list (component 'ui/video
                  (list 'path vpath
                        'title (plist-get t 'name)
                        'sub (or (plist-get t 'video-sub) "")
                        'loop #t)))
          '())
      (map (lambda (sec)
             (component 'ui/group
               (list 'title (car sec)
                     'body (list (list 'tag "c-group" 'class "c-prose" 'text (cadr sec))))))
           sections)
      (if (pair? keys)
          (list (component 'ui/group
                  (list 'title "Live key cheat sheet"
                        'body (list (component 'ui/keymap (list 'keys keys))))))
          '())
      (if (pair? tips)
          (list (component 'ui/callout
                  (list 'label "Try it" 'tone "note"
                        'body (map (lambda (tip) (list 'tag "c-group" 'class "c-bullet" 'text tip)) tips))))
          '())
      (list (list 'tag "c-group" 'class "c-dim" 'text "Press a to ask compos help · d opens full doc · C-` walks pages · q closes")))))

(define (help-guide--page-blocks t)
  (let ((global (global-keys)))
    (if (equal? (plist-get t 'id) "here")
        (help-guide--here-blocks global)
        (help-guide--topic-blocks t global))))

(effects! '(write))

(define (help-guide--render-page! buf t)
  (buffer-set-read-only! buf #f)
  (anchor-page! buf (help-guide--page-blocks t))
  (buffer-set-local! buf 'footer-line-blocks
    (list (component 'ui/keys-bar
            (list 'main (help-guide--keys-card '(("C-`" "next sheet") ("M-RET" "keep") ("q" "quit")))))))
  (buffer-set-read-only! buf #t))

(define (help-guide--claim! buf role)
  (let ((g (and (boundp 'group-here) (group-here))))
    (when (and g (not (equal? (buffer-group buf) g))) (buffer-move-to-group! buf g))
    (app-claim! buf *help-guide-id* role)))

(effects! '(write display))

(define (help-guide-show-detail! t)
  "(help-guide-show-detail! TOPIC) -- show TOPIC's cheat sheet beside the listing"
  (when (and t (not (help-guide--sep? t)))
    (let ((buf (help-guide-detail-buffer t)))
      (set! *help-guide-current-topic* (plist-get t 'id))
      (buffer-create buf)
      (help-guide--claim! buf 'detail)
      (with-current-buffer buf (lambda () (set-mode! *help-guide-detail-mode*)))
      (buffer-set-local! buf 'help-guide-id (plist-get t 'id))
      (buffer-set-local! buf 'help-guide-name (plist-get t 'name))
      (help-guide--render-page! buf t)
      (display-buffer-detail! buf (help-guide--listing))
      buf)))

;;; ------------------------------------------------------------- actions

(effects! '(read))

(define (help-guide--at)
  (let ((id (buffer-local-value 'help-guide-id (current-buffer))))
    (or (and id (help-guide-topic id))
        (let ((l (help-guide--listing))) (and (buffer-known? l) (list-current l)))
        (help-guide-topic *help-guide-current-topic*)
        (help-guide-topic "here"))))

(effects! '(write display))

(define-command "help-guide-ask-agent"
  "Summon the compos help agent into this group with your M-? context and current topic"
  (lambda ()
    (let* ((t (help-guide--at))
           (g (and (boundp 'group-here) (group-here))))
      (when t (set! *help-guide-current-topic* (plist-get t 'id)))
      (if (not g)
          (message "There is no group here for compos help")
          (let ((chat (help-chat-ensure! g)))
            (set! help-chat--origin
                  (list 'group g
                        'group-name (ignore-errors (lambda () (group-name g)))
                        'buffer (or (and *help-guide-origin* (plist-get *help-guide-origin* 'buffer))
                                    (current-buffer))
                        'topic (and t (plist-get t 'id))
                        'topic-name (and t (plist-get t 'name))))
            (group-chat-buffer-show! chat)
            (message (string-append "compos help ready"
                                    (if t (string-append " · topic: " (plist-get t 'name)) ""))))))))

(define-command "help-guide-tutorial"
  "Open the interactive learn-by-doing tutorial (C-h t)"
  (lambda () (run-command "help-with-tutorial")))

(define-command "help-guide-describe-key"
  "Press any key to see what command runs it (C-h k)"
  (lambda () (run-command "describe-key")))

(define-command "help-guide-apropos"
  "Search commands, functions, modes, and settings by words (C-h a)"
  (lambda () (run-command "apropos")))

(define-command "help-guide-open-doc"
  "Open the full Markdown documentation chapter for the current topic"
  (lambda ()
    (let* ((t (help-guide--at))
           (rel (and t (plist-get t 'doc)))
           (path (and rel (help-guide--doc-path rel))))
      (cond
        (path
          (let ((b (visit path (and (boundp 'group-here) (group-here)))))
            (display-buffer-other-window! b)
            (ignore-errors (lambda () (enable-minor-mode! b "preview-mode")))
            (message (string-append "Opened " rel))))
        (rel (message (string-append rel " is not on disk in this installation; ask compos help (a) for more.")))
        (else (message "No doc chapter for this live view — pick a concept topic or press a to ask compos help."))))))

(define-command "help-guide-refresh"
  "Refresh the Help Guide listing and current cheat sheet"
  (lambda ()
    (let ((l (help-guide--listing))
          (t (help-guide--at)))
      (when (buffer-known? l) (list-refresh! l))
      (when (and t (not (help-guide--sep? t)))
        (let ((buf (help-guide-detail-buffer t)))
          (when (buffer-known? buf) (help-guide--render-page! buf t))))
      (message "Help Guide refreshed"))))

;; Click handler for inline buttons inside Help Guide detail pages
(add-hook! (list 'block-click 'help-guide)
  (lambda (buf id)
    (cond
      ((and (string? id) (string-prefix? "help-guide:topic:" id))
       (let ((tid (substring id 17 (string-length id))))
         (help-guide-open! tid)
         #t))
      ((and (string? id) (string-prefix? "help-guide:source:cmd:" id))
       (help--goto-source (substring id 22 (string-length id)) 'command)
       #t)
      ((and (string? id) (string-prefix? "help-guide:source:def:" id))
       (help--goto-source (substring id 22 (string-length id)))
       #t)
      (else #f))))

;;; ---------------------------------------------------------- the way in

(define (help-guide-open! &optional topic-id)
  "(help-guide-open! [TOPIC-ID]) -- open the Help Guide app, optionally jumping to TOPIC-ID"
  (let* ((buf (help-guide--listing))
         (target (or (and topic-id (help-guide-topic topic-id))
                     (help-guide-topic "here"))))
    (buffer-create buf)
    (help-guide--claim! buf 'list)
    (with-current-buffer buf (lambda () (set-mode! *help-guide-mode*)))
    (buffer-set-local! buf 'imenu-index-function 'help-guide--list-imenu)
    (list-refresh! buf)
    (app-open! buf)
    (when target
      (let ((idx (list-index-of buf (list-entries buf) (plist-get target 'id))))
        (when idx (list-goto-index! buf idx)))
      (help-guide-show-detail! target))
    buf))

;;;###autoload
(define-command "help-guide"
  "Open the compos Help Guide: live context, doc cheat sheets, animations, and compos help agent"
  (lambda ()
    (help-guide--capture-origin!)
    (help-guide-open! "here"))
  'aliases "help cheat sheet guide learn docs videos")

;; M-? opens the Help Guide everywhere (buffers, terminals, app iframes, prompts, prefixes)
(global-set-key "M-?" "help-guide")
(define-key "help-map" "g" "help-guide")

(effects! '(read))
(public! 'help-guide-origin
  "(help-guide-origin) -- where the user pressed M-?: buffer, mode, group, symbol, routed prompt/prefix, suggested-topic, current-topic")
(public! 'help-guide-topics
  "(help-guide-topics) -- every Help Guide topic as a plist")
(public! 'help-guide-topic
  "(help-guide-topic ID) -- one Help Guide topic plist by id, or #f")
(public! 'help-guide-video-path
  "(help-guide-video-path SLUG) -- absolute path to a shipped Help Guide .webm animation, or #f")
(public! 'help-guide-videos
  "(help-guide-videos) -- shipped Help Guide animations as (SLUG TITLE SUB PATH)")
(effects! '(write display))
(public! 'help-guide-open!
  "(help-guide-open! [TOPIC-ID]) -- open the Help Guide app on TOPIC-ID (default \"here\")")
(public! 'help-guide-show-detail!
  "(help-guide-show-detail! TOPIC) -- show TOPIC's cheat sheet beside *help-guide*")

(provide 'help-guide)
