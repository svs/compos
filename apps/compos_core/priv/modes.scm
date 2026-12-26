;;; modes.scm --- major modes, minor modes, mode icons, and auto-mode.

(namespace! 'core)
(domain! 'modes)
(effects! '(read))

;;; --- modes ------------------------------------------------------------------
;;; A major mode = mode-name buffer-local + a setup fn (local keys, vars).
;;; The registry table mode holds every fact about every mode, major and
;;; minor, a plist under the name. mode-put! writes one fact, mode-get
;;; reads the mode's own fact, and mode-inherited reads the nearest
;;; ancestor's.
;;; The facts: 'kind (major or minor), 'setup, 'teardown, 'keymap,
;;; 'parent, 'doc, 'icon, 'link-syntax, 'layout, 'headline, 'dismissible.
;;; A package may state a fact before the mode is defined; define-mode
;;; keeps it.

(define (mode-entry name) (or (registry-lookup 'mode name) '()))
(public! 'mode-get "(mode-get NAME KEY) — the mode's own fact KEY, such as 'doc or 'parent, or #f.")
(define (mode-get name key) (and name (plist-get (mode-entry name) key)))

;; the mode's own fact, or the nearest ancestor's. The walk carries what
;; it has seen, so a parent loop ends instead of hanging the editor.
(define (mode-inherited name key)
  (let loop ((m name) (seen '()))
    (cond ((or (not m) (member m seen)) #f)
          (else (let ((v (mode-get m key)))
                  (if v v (loop (mode-get m 'parent) (cons m seen))))))))

;; the keymap a mode owns: MODE-map. set-mode! makes it the parent of
;; the buffer's own map, so a binding made once on the mode's map answers
;; in every buffer that wears the mode, and a buffer's own binding wins.
(defun (mode-keymap name)
  "the name of the keymap MODE owns, MODE-map; bind there with define-key and every buffer in the mode answers"
  (declare (domain commands) (effects pure))
  (string-append name "-map"))

(define (mode-put! name key val)
  (registry-register! 'mode name (plist-put (mode-entry name) key val))
  (cond ((equal? key 'parent)
         ;; the child's map falls back to the parent's
         (keymap-parent! (mode-keymap name) (mode-keymap val)))
        ((equal? key 'doc) (mode--catalog-doc! name val)))
  name)

(define (mode-forget! name)
  (registry-forget! 'mode name))

;; (define-mode NAME SETUP 'parent P 'doc D 'icon I ...): every fact in
;; the same form. 'minor #t makes a minor mode: SETUP and 'teardown take
;; the buffer, and 'keymap names a map that answers while the mode is on,
;; as minor-mode-map-alist does in Emacs.
(defun (define-mode name setup &rest opts)
  "major mode; SETUP must rebuild from locals"
  (declare (domain commands) (effects write))
  (let ((minor (plist-get opts 'minor)))
    (mode-put! name 'kind (if minor 'minor 'major))
    (mode-put! name 'setup setup)
    (let loop ((o opts))
      (when (and (pair? o) (pair? (cdr o)))
        (unless (or (equal? (car o) 'minor) (not (cadr o)))
          (mode-put! name (car o) (cadr o)))
        (loop (cddr o))))
    (cond (minor (let ((map (mode-get name 'keymap))) (when map (define-keymap! map))))
          (else
            (define-keymap! (mode-keymap name))
            ;; a map bound before its mode was: its Cmd keys count now
            (when (and *cmd-keys-live*
                       (pair? (cmd-keys--add (keymap-bindings (mode-keymap name)) '())))
              (cmd-keys-publish!))
            ;; every mode is an M-x command, like Emacs, and like Emacs the
            ;; command puts the buffer in the mode; running it again keeps
            ;; it there. The modeline click is the toggle.
            (define-command name (lambda () (major-mode-set! name)))
            (unless (mode-get name 'doc)
              (catalog-register! 'mode name "Major mode"
                'use (string-append "(run-command \"" name "\")")))))
    (reload--touch! name)
    name))

;; (register-minor-mode! NAME SETUP TEARDOWN KEYMAP): define-mode's minor form
(defun (register-minor-mode! name setup &optional teardown keymap)
  "define a minor mode"
  (declare (domain commands) (effects write))
  (define-mode name setup 'minor #t 'teardown teardown 'keymap keymap))

;; (define-derived-mode NAME PARENT SETUP): NAME is PARENT with SETUP on
;; top. Its keymap falls back to PARENT-map, its setup runs PARENT's
;; setup first, and set-mode! runs PARENT-hook before NAME-hook, as
;; Emacs's define-derived-mode does.
(defun (define-derived-mode name parent setup)
  "NAME is PARENT with SETUP on top: PARENT's setup, keymap and hook come first"
  (declare (domain commands) (effects write))
  (define-mode name (lambda () (mode-setup! parent) (setup)) 'parent parent))

(defun (mode-parent! name parent)
  "record that NAME is built from PARENT"
  (declare (domain commands) (effects write))
  (mode-put! name 'parent parent))
(define (mode-parent name) (mode-get name 'parent))

;; A mode declares dismissal independently of its parent or q command.
(define (mode-dismissible! mode) (mode-put! mode 'dismissible #t))

(effects! '(write))
(public! 'mode-dismissible! "(mode-dismissible! MODE) — declare that MODE and its derived modes support dismissal; dismiss-mode supplies child-first q and window chrome")

;; the hooks a mode runs, the root's first: fundamental has none
(define (mode-hook-chain name)
  (let loop ((m name) (acc '()) (seen '()))
    (if (or (not m) (member m seen))
        (map (lambda (n) (string->symbol (string-append n "-hook"))) acc)
        (loop (mode-parent m) (cons m acc) (cons m seen)))))
(public! 'mode-hook-chain "(mode-hook-chain MODE) — the hook symbols run when MODE turns on, root ancestor first, e.g. (prog-mode-hook elixir-mode-hook)")
(catalog-meta! 'function "mode-hook-chain" 'domain 'buffers 'effects '(read))

;; #t when MODE is NAME, or descends from it
(defun (derived-mode? mode name)
  "#t when MODE is NAME or descends from it"
  (declare (domain commands) (effects pure))
  (let loop ((m mode) (seen '()))
    (cond ((not m) #f)
          ((equal? m name) #t)
          ((member m seen) #f)
          (else (loop (mode-parent m) (cons m seen))))))

(defun (buffer-derived-mode? buf name)
  "#t when the buffer's major mode is NAME or descends from it"
  (declare (domain commands) (effects read))
  (derived-mode? (buffer-local-value 'mode-name buf) name))

(defun (mode-ancestors name)
  "NAME followed by each parent mode in order"
  (declare (domain commands) (effects read))
  (let loop ((m name) (acc '()) (seen '()))
    (if (or (not m) (member m seen))
        (reverse acc)
        (loop (mode-parent m) (cons m acc) (cons m seen)))))

(defun (mode-family name)
  "NAME and every registered mode derived from it"
  (declare (domain commands) (effects read))
  (let ((all (filter (lambda (m) (derived-mode? m name)) (registry-names 'mode))))
    (if (member name all) all (cons name all))))

;; Run a major mode's setup. A derived mode inherits the behavior instead
;; of copying it, so the two cannot drift apart.
;; A mode whose package did not load is not a mode. The buffer used to
;; come back from it silently half-alive: set-mode! writes the mode-name
;; local and installs an EMPTY local map, mode-setup! finds no setup and
;; does nothing, and the buffer claims a mode it does not have -- no keys,
;; no overlays, no folds. A restored chat whose RET fell through to the
;; global map is this, and it reads as "the restart lost chat-mode".
;;
;; Boot no longer dies of one bad package (Session.load_stdlib!), which is
;; right, so this path is now reachable rather than theoretical. It must
;; never be quiet: say which mode is missing, in the buffer it happened to.
(defun (mode-setup! name)
  "run NAME's setup in the current buffer, the way a derived mode inherits it"
  (declare (domain commands) (effects write))
  (cond ((equal? (mode-get name 'kind) 'major)
         ((mode-get name 'setup)))
        ((not (mode-get name 'kind))
         (message (string-append "mode " name " is not defined, so "
                                 (current-buffer) " has none of its keys: "
                                 "its package did not load — see *Messages*")
                  "error"))
        (else #f)))

;; What a mode is for, in the mode's own words. describe-mode prints it
;; above the key table. A mode without one still gets its keys.
(define (mode-doc! name doc) (mode-put! name 'doc doc))
(define (mode-doc name) (mode-get name 'doc))

(define (mode--catalog-doc! name doc)
  (let ((e (catalog-entry 'mode name)))
    (if e
        (catalog-register! 'mode name doc
          'package (string->symbol (catalog--get e 'package))
          'namespace (string->symbol (catalog--get e 'namespace))
          'domain (string->symbol (catalog--get e 'domain))
          'effects (map string->symbol (catalog--get e 'effects))
          'use (string-append "(run-command \"" name "\")"))
        (catalog-register! 'mode name doc))))

;;; --- mode icons ---------------------------------------------------------------
;;; One glyph names a mode, and every list that shows a mode shows it:
;;; dired, ibuffer, the buffer prompt and the file prompt. A mode declares
;;; its own icon; a mode that declares none reads as a plain document. An
;;; icon is ONE character: a Nerd Font glyph, or a plain Unicode character
;;; where one says it better — λ names a Scheme file. Never an emoji, which
;;; draws two cells and colours a column that must stay quiet.

(define *default-mode-icon* "")

(defun (mode-icon! name icon)
  "the one wide glyph that names MODE in every list"
  (declare (domain interaction) (effects write))
  (mode-put! name 'icon icon))

(defun (mode-icon name)
  "MODE's icon, or the plain document icon"
  (declare (domain interaction) (effects pure))
  (let loop ((ms (if (string? name) (mode-ancestors name) '())))
    (cond ((null? ms) *default-mode-icon*)
          ((mode-own-icon (car ms)))
          (else (loop (cdr ms))))))

;; The icon MODE registered for itself, or #f. A mode that never registered
;; one answers #f rather than the generic default, and a mode that registered
;; the empty string has said it wants no glyph. A caller that means to show
;; the icon INSTEAD of the name must ask this one: the default glyph says
;; nothing, so it can never stand in for a name.
(define (mode-own-icon name)
  (let ((i (mode-get name 'icon)))
    (and i (not (equal? i "")) i)))

;; the icon a buffer wears is its mode's
(defun (buffer-icon b)
  "the icon of the mode NAME is in"
  (declare (domain interaction) (effects read))
  (mode-icon (buffer-local-value 'mode-name b)))

;; the icon a file NAME wears is the icon of the mode it would open in. A
;; directory opens in Dired, and a listing marks one with a trailing "/".
(defun (file-icon name)
  "the icon of the mode the file NAME would open in; a name ending in / is a directory"
  (declare (domain interaction) (effects pure))
  (if (string-suffix? "/" name)
      (mode-icon "Dired")
      (mode-icon (auto-mode-for name))))

;; a mode name with its icon in front, for a column that shows the mode
(defun (mode-label name)
  "MODE's icon and name, for a column that shows the mode"
  (declare (domain interaction) (effects pure))
  (string-append (mode-icon name) " " (or name "Fundamental")))

;; the modes this file defines. A package stamps its own icons.
(mode-icon! "Dired" "")
(mode-icon! "text-mode" "")
(mode-icon! "scheme-mode" "λ")
(mode-icon! "elixir-mode" "")
(mode-icon! "json-mode" "")
(mode-icon! "rust-mode" "")
(mode-icon! "html-mode" "")
(mode-icon! "chat-mode" "")
(mode-icon! "term-mode" "")
(mode-icon! "comint-shell-mode" "")
(mode-icon! "tail-mode" "")
(mode-icon! "collect-mode" "")

;;; --- mode link syntax ---------------------------------------------------------
;;; How a mode writes a link to a file: Markdown writes [LABEL](PATH), Org
;;; writes [[file:PATH][LABEL]]. A mode declares its own syntax, and a child
;;; mode inherits its parent's. A mode that declares none writes the path
;;; alone, which is a link in every buffer (goto-address.scm).

(defun (mode-link-syntax! name fn)
  "FN of (PATH LABEL) writes a file link in MODE's syntax; a child mode inherits it"
  (declare (domain commands) (effects write))
  (mode-put! name 'link-syntax fn))

;; the syntax of MODE or of its nearest ancestor: (lambda (PATH LABEL) TEXT),
;; or #f when the mode writes the path alone
(defun (mode-link-syntax mode)
  "the link syntax fn of MODE or its nearest ancestor; #f when the path alone is the link"
  (declare (domain commands) (effects read))
  (mode-inherited mode 'link-syntax))

;; The buffers whose mode setup ran in this daemon run. A buffer that
;; comes back from a checkpoint carries its mode-name but none of the
;; keys, overlays or folds its setup builds; restore-buffer-runtime! does
;; that work. A boot queues it without waiting, and a queued job that
;; fails is lost, so a key looked up in a buffer this set does not name
;; runs the restore first (keymap--lookup-here). The set lives in memory
;; only: a restart starts it empty.
(define *runtime-restored* (if (boundp '*runtime-restored*) *runtime-restored* '()))
(defvar '*mode-reload-gen* '())

(define (runtime--mode-gen name)
  (or (alist-get *mode-reload-gen* name) 0))

(define (reload--bump-modes! modes)
  (for-each (lambda (m)
              (set! *mode-reload-gen*
                (alist-put *mode-reload-gen* m (+ 1 (runtime--mode-gen m)))))
            modes))

(define (runtime--stamp-mode! buf name)
  (let ((g (runtime--mode-gen name)))
    (when (and (> g 0) (buffer-exists? buf))
      (let ((seen (or (buffer-local-value 'runtime-mode-gens buf) '())))
        (unless (equal? (alist-get seen name) g)
          (desktop-skip! buf 'runtime-mode-gens)
          (buffer-set-local! buf 'runtime-mode-gens (alist-put seen name g)))))))

(define (runtime--modes-stale? buf)
  (if (or (null? *mode-reload-gen*) (not (buffer-exists? buf)))
      #f
      (let ((seen (or (buffer-local-value 'runtime-mode-gens buf) '()))
            (names (cons (buffer-local-value 'mode-name buf)
                         (or (buffer-local-value 'minor-modes buf) '()))))
        (let loop ((ns names))
          (cond ((null? ns) #f)
                ((and (car ns)
                      (> (runtime--mode-gen (car ns))
                         (or (alist-get seen (car ns)) 0)))
                 #t)
                (else (loop (cdr ns))))))))

(define (runtime--mark! buf)
  (unless (member buf *runtime-restored*)
    (set! *runtime-restored* (cons buf *runtime-restored*))))

;; a woken buffer whose rebuild is queued owes its setup again
(define (runtime--unmark! buf)
  (set! *runtime-restored* (filter (lambda (b) (not (equal? b buf))) *runtime-restored*)))

(define (runtime-owed? buf)
  (and (string? buf)
       (or (and (buffer-local-value 'mode-name buf)
                (not (member buf *runtime-restored*)))
           (runtime--modes-stale? buf))))
(public! 'runtime-owed? "(runtime-owed? BUF) — #t when BUF has a mode but its mode setup has not run in this daemon run")
(catalog-meta! 'function "runtime-owed?" 'domain 'buffers 'effects '(read))

;; A buffer on screen is whole. A wake off a lane queues the mode setup on
;; the buffer's own lane, and a busy lane (a chat reviving its agent) kept
;; the buffer in its window with its text and no mode until a key lookup on
;; focus ran the restore. Every change of the windows runs it now for each
;; shown buffer that still owes it.
(define (runtime--repair-shown!)
  (for-each (lambda (w)
              (let ((buf (cadr w)))
                (when (runtime-owed? buf) (restore-buffer-runtime! buf))))
            (window-list-all)))
(add-hook! 'window-configuration-change-hook 'runtime--repair-shown!)

(define (runtime-restored--buffer-renamed! old new)
  (when (member old *runtime-restored*)
    (set! *runtime-restored*
      (cons new (filter (lambda (b) (not (equal? b old))) *runtime-restored*)))))
(add-hook! 'buffer-renamed-hook 'runtime-restored--buffer-renamed!)

(defun (set-mode! name)
  "on the current buffer"
  (declare (domain commands) (effects write))
  (let* ((buf (current-buffer))
         (old (buffer-local-value 'mode-name buf))
         (changed (and old (not (equal? old name)))))
    (runtime--mark! buf)
    (runtime--stamp-mode! buf name)
    (when changed (run-hooks 'change-major-mode-hook))
    ;; a change of major mode starts the buffer's own map afresh, as
    ;; use-local-map does in Emacs. The mode's setup puts its keys back,
    ;; and the minor modes put theirs back after it.
    (when changed
      (clear-local-map! buf)
      ;; Semantic projections belong to the old mode; the new setup rebuilds them.
      (for-each (lambda (key) (buffer-set-local! buf key #f))
                '(render-root render-text-root render-records header-line-blocks footer-line-blocks)))
    (define-keymap! (mode-keymap name))
    (use-local-map! buf (mode-keymap name))
    (buffer-set-local! buf 'mode-name name)
    ;; a mode of a package that is not loaded yet: its autoload loads it now
    (unless (mode-get name 'kind) (mode-autoload! name))
    (mode-setup! name)
    (when changed (restore-minor-modes! buf))
    ;; a mode with font-lock keywords is painted from here on
    (when (pair? (font-lock-keywords name)) (font-lock-enable! buf))
    ;; the parent's hook runs before the child's, as in Emacs
    (apply run-hooks (mode-hook-chain name))
    (run-hooks 'after-change-major-mode-hook)
    ;; the mode is on: if it declares a layout, the engine arranges the frame
    (layout-enter! buf)))

;; the M-x form of a major mode: enter it, and say so. Running it in a
;; buffer that wears the mode already keeps the mode.
(defun (major-mode-set! name)
  "enter the major mode NAME and say so; the M-x form of a mode"
  (declare (domain commands) (effects write))
  (set-mode! name)
  (message (string-append name " on")))

;;; --- kill-all-local-variables ---------------------------------------------------
;;; Emacs forgets a buffer's locals when the major mode changes, and keeps
;;; the ones marked permanent-local. Here a local can hold what a buffer
;;; IS (a chat's identity, its file), so set-mode! does not call this. It
;;; is the mechanism for a mode or a command that wants a clean buffer.

(define *permanent-locals* (if (boundp '*permanent-locals*) *permanent-locals* '(mode-name minor-modes)))

(defun (permanent-local! name)
  "kill-all-local-variables! keeps the local NAME"
  (declare (domain commands) (effects write))
  (unless (member name *permanent-locals*)
    (set! *permanent-locals* (cons name *permanent-locals*))))

(define (permanent-local? name)
  (or (member name *permanent-locals*)
      (member name chat-identity-locals)))

;; forget every local that is not permanent, and the buffer's own keys
(defun (kill-all-local-variables! buf)
  "forget every local that is not permanent, and the buffer's own keys"
  (declare (domain commands) (effects write))
  (for-each
    (lambda (entry)
      (unless (permanent-local? (car entry))
        (buffer-set-local! buf (car entry) #f)))
    (buffer-locals buf))
  (clear-local-map! buf)
  buf)

;; desktop restore's entry: set BUF's mode with BUF current, so the setup
;; fn rebuilds presentation from the locals restore already laid down.
(define (desktop-apply-mode! buf mode)
  (begin
      (with-current-buffer buf (lambda () (set-mode! mode)))
      ;; The compact dashboard is derived state. Rebuild it during restore so
      ;; a saved desktop shows it before the first command runs.
      (when (boundp (quote dashboard--sync!))
        (dashboard--sync! buf))))


;;; --- minor modes --------------------------------------------------------------
;;; A minor mode = its name in the buffer-local 'minor-modes list + an
;;; idempotent setup fn taking the buffer. Desktop restore re-runs the
;;; setup (restore-minor-modes!) after locals come back, the same way
;;; set-mode! re-runs major-mode setup — so setup fns must rebuild
;;; presentation from the locals they find, never stack hooks twice.

(defun (minor-mode-keymap name)
  "the keymap a minor mode registered, or #f"
  (declare (domain commands) (effects read))
  (mode-get name 'keymap))

;; give a registered minor mode its keymap after the fact
(defun (minor-mode-keymap! name map)
  "give a registered minor mode its keymap"
  (declare (domain commands) (effects write))
  (define-keymap! map)
  (mode-put! name 'keymap map))

;; (mode-keys! MODE ((KEYS COMMAND) ...)): bind once on MODE's map, at
;; load; every buffer that wears the mode answers, and a buffer's own
;; binding still wins
(defun (mode-keys! mode pairs)
  "bind once on MODE's map; every buffer in the mode answers"
  (declare (domain commands) (effects write))
  (define-keymap! (mode-keymap mode))
  (for-each (lambda (p) (define-key (mode-keymap mode) (car p) (cadr p))) pairs)
  mode)

;; (minor-mode-keys! NAME ((KEYS COMMAND) ...)): the minor mode's map,
;; NAME-map, in force while the mode is on and gone when it is off
(defun (minor-mode-keys! name pairs)
  "the minor mode's map, in force while the mode is on"
  (declare (domain commands) (effects write))
  (let ((map (string-append name "-map")))
    (minor-mode-keymap! name map)
    (for-each (lambda (p) (define-key map (car p) (cadr p))) pairs)
    map))

;; the mode's map joins the buffer's minor maps, first
(define (minor-mode--attach-map! buf name)
  (let ((map (minor-mode-keymap name)))
    (when map
      (buffer-minor-maps! buf
        (cons map (remove (lambda (m) (equal? m map)) (buffer-minor-maps buf)))))))

(define (minor-mode--detach-map! buf name)
  (let ((map (minor-mode-keymap name)))
    (when map
      (buffer-minor-maps! buf
        (remove (lambda (m) (equal? m map)) (buffer-minor-maps buf))))))

(defun (minor-mode-on? buf name)
  "#t while the minor mode NAME is on in BUF"
  (declare (domain buffers) (effects read))
  (let ((ms (buffer-local-value 'minor-modes buf)))
    (if (and ms (member name ms)) #t #f)))

(defun (enable-minor-mode! buf name)
  "turn minor mode NAME on in BUF"
  (declare (domain commands) (effects write))
  (let ((cur (or (buffer-local-value 'minor-modes buf) '())))
    (unless (member name cur)
      (buffer-set-local! buf 'minor-modes (cons name cur))))
  (minor-mode--attach-map! buf name)
  (runtime--stamp-mode! buf name)
  (let ((setup (mode-get name 'setup)))
    (when setup (setup buf)))
  ;; NAME-hook runs in the buffer, as a minor mode's hook does in Emacs
  (with-current-buffer buf
    (lambda () (run-hooks (string->symbol (string-append name "-hook")))))
  ;; anything that shows the buffer's modes hears of it (the dash panel)
  (run-hook-with-args 'minor-mode-change-hook buf name)
  ;; the setup fn named the buffers its layout wants; now place them
  (layout-enter! buf))

(defun (disable-minor-mode! buf name)
  "turn minor mode NAME off in BUF"
  (declare (domain commands) (effects write))
  (buffer-set-local! buf 'minor-modes
    (remove (lambda (n) (equal? n name))
            (or (buffer-local-value 'minor-modes buf) '())))
  (minor-mode--detach-map! buf name)
  (let ((teardown (mode-get name 'teardown)))
    (when teardown (teardown buf)))
  (run-hook-with-args 'minor-mode-change-hook buf name))

(defun (toggle-minor-mode! name)
  "toggle minor mode NAME in the current buffer"
  (declare (domain commands) (effects write))
  (let ((buf (current-buffer)))
    (if (minor-mode-on? buf name)
        (begin (disable-minor-mode! buf name) #f)
        (begin (enable-minor-mode! buf name) #t))))

;;; --- globalized minor modes ---------------------------------------------------
;;; (define-globalized-minor-mode! GLOBAL LOCAL ELIGIBLE?): the command
;;; GLOBAL turns LOCAL on in every buffer ELIGIBLE? accepts, now and as
;;; buffers appear, and off everywhere. Emacs's define-globalized-minor-mode.

(define *globalized-minor-modes* (if (boundp '*globalized-minor-modes*) *globalized-minor-modes* '()))  ; ((global local eligible? on?) ...)

(defun (globalized-minor-mode-on? global)
  "#t while the globalized mode is on"
  (declare (domain commands) (effects read))
  (let ((e (assoc global *globalized-minor-modes*)))
    (and e (nth 3 e))))

(define (globalized-minor-mode--set! global on?)
  (let ((e (assoc global *globalized-minor-modes*)))
    (when e
      (set! *globalized-minor-modes*
        (cons (list global (nth 1 e) (nth 2 e) on?)
              (alist-delete *globalized-minor-modes* global))))))

(define (globalized-minor-mode--apply! e buf)
  (let ((local (nth 1 e)) (eligible? (nth 2 e)))
    (when (and (eligible? buf) (not (minor-mode-on? buf local)))
      (enable-minor-mode! buf local))))

(define (globalized-minor-mode-on! global)
  (globalized-minor-mode--set! global #t)
  (let ((e (assoc global *globalized-minor-modes*)))
    (when e (for-each (lambda (b) (globalized-minor-mode--apply! e b)) (buffer-list)))))

(define (globalized-minor-mode-off! global)
  (globalized-minor-mode--set! global #f)
  (let ((e (assoc global *globalized-minor-modes*)))
    (when e
      (for-each (lambda (b)
                  (when (minor-mode-on? b (nth 1 e))
                    (disable-minor-mode! b (nth 1 e))))
                (buffer-list)))))

;; a buffer that appears while a globalized mode is on gets the mode
(define (globalized-minor-mode--new-buffer! name)
  (for-each (lambda (e) (when (nth 3 e) (globalized-minor-mode--apply! e name)))
            *globalized-minor-modes*))

(define (globalized-minor-mode--find-file-hook!)
  (globalized-minor-mode--new-buffer! (current-buffer)))

(add-hook! 'buffer-created-hook 'globalized-minor-mode--new-buffer!)
(add-hook! 'find-file-hook 'globalized-minor-mode--find-file-hook!)

(defun (define-globalized-minor-mode! global local eligible? &optional doc)
  "the command GLOBAL turns LOCAL on in every buffer ELIGIBLE? accepts, now and as buffers appear"
  (declare (domain commands) (effects write))
  (set! *globalized-minor-modes*
    (cons (list global local eligible? (globalized-minor-mode-on? global))
          (alist-delete *globalized-minor-modes* global)))
  (define-command global (or doc (string-append "Toggle " local " in every buffer"))
    (lambda ()
      (if (globalized-minor-mode-on? global)
          (begin (globalized-minor-mode-off! global)
                 (message (string-append global " disabled")))
          (begin (globalized-minor-mode-on! global)
                 (message (string-append global " enabled")))))))

;; Fundamental, the state a buffer has before any mode claims it. Nothing
;; remembers the mode you left, as in Emacs. normal-mode reads the file
;; name again and the mode comes back. The echo area states each result.

(define (major-mode-off! buf name)
  (buffer-set-local! buf 'render-mode #f)
  (buffer-set-local! buf 'preview-renderer #f)
  ;; the grammar is the mode's: no mode, no colours
  (buffer-set-local! buf 'ts-lang #f)
  (buffer-set-read-only! buf #f)
  (buffer-set-local! buf 'mode-name #f))

;; Emacs's normal-mode: the mode the file name asks for, applied again.
(define-command "normal-mode"
  "Set the major mode the buffer's file name asks for"
  (lambda ()
    (let* ((buf (current-buffer))
           (path (buffer-path buf))
           (m (and path (auto-mode-for path))))
      (if m
          (begin (set-mode! m) (message (string-append m " on")))
          (message "no mode for this buffer")))))

;;; --- global-mode-string ------------------------------------------------------
;;; The segments at the right edge of the frame modeline, as Emacs's
;;; global-mode-string. A package owns one segment by key. A segment is a
;;; string, a (FACE-CLASS TEXT) pair, or a thunk that returns one of those;
;;; #f or "" removes it. The registry composes every segment into the
;;; frame's extra text; the client draws one span per segment.

(define *global-mode-string* (if (boundp '*global-mode-string*) *global-mode-string* '()))  ; ((key value) ...) in insertion order

(define (global-mode-string--segment value)
  (let ((v (if (procedure? value) (value) value)))
    (cond ((and (string? v) (not (equal? v ""))) (list "ml-segment" v))
          ((and (pair? v) (string? (cadr v)) (not (equal? (cadr v) ""))) (list (car v) (cadr v)))
          (else #f))))

(defun (global-mode-string-segments)
  "((CLASS TEXT) ...) the frame modeline shows now"
  (declare (domain interaction) (effects read))
  (filter (lambda (x) x)
          (map (lambda (e) (global-mode-string--segment (cadr e))) *global-mode-string*)))

(defun (global-mode-string-refresh!)
  "recompose the segments; call after a thunk's answer changed"
  (declare (domain interaction) (effects write display))
  (set-modeline-extra! (global-mode-string-segments)))

(defun (global-mode-string-set! key value)
  "own one segment at the right of the frame modeline; VALUE is a string, a (CLASS TEXT) pair, or a thunk; #f removes it"
  (declare (domain interaction) (effects write display))
  (let ((rest (alist-delete *global-mode-string* key)))
    (set! *global-mode-string*
      (if (or (not value) (equal? value ""))
          rest
          (append rest (list (list key value)))))
    (global-mode-string-refresh!)))

(defun (global-mode-string-remove! key)
  "drop a package's segment"
  (declare (domain interaction) (effects write display))
  (global-mode-string-set! key #f))

(define (modeline-toggle-mode! name)
  (let* ((buf (current-buffer))
         (major (or (buffer-local-value 'mode-name buf) "Fundamental")))
    (cond
      ;; a minor mode toggles in place
      ((equal? (mode-get name 'kind) 'minor)
       (if (member name (command-names))
           (run-command name)
           (toggle-minor-mode! name))
       (message (string-append name
                               (if (minor-mode-on? buf name)
                                   " enabled"
                                   " disabled"))))
      ;; the buffer is in another mode: enter this one
      ((not (equal? name major))
       (set-mode! name)
       (message (string-append name " on")))
      ;; Fundamental is no mode: there is nothing to leave, so read the
      ;; file name again. This is the way back for a file buffer.
      ((equal? major "Fundamental")
       (run-command "normal-mode"))
      (else
        (major-mode-off! buf name)
        (message (string-append name " off"))))))

;; the minor maps live in the editor, not in the locals: put them back
;; with the setup
(define (restore-minor-modes! buf)
  (for-each
    (lambda (name)
      (minor-mode--attach-map! buf name)
      (runtime--stamp-mode! buf name)
      (let ((setup (mode-get name 'setup)))
        (when setup (setup buf))))
    (reverse (or (buffer-local-value 'minor-modes buf) '()))))

;; Every mode the editor knows, sorted: (mode-names) names them all,
;; (mode-names 'major) or (mode-names 'minor) one kind. A name with facts
;; but no definition yet is not a mode.
(define (mode-names &optional kind)
  (sort (map car (filter (lambda (e)
                           (let ((k (plist-get (cadr e) 'kind)))
                             (and k (or (not kind) (equal? k kind)))))
                         (registry-list 'mode)))))
(public! 'mode-names "(mode-names [KIND]) — every mode name, sorted; KIND 'major or 'minor gives one kind")
(catalog-meta! 'function "mode-names" 'domain 'modes 'effects '(read))

;; Put the current buffer in the mode NAME. This is the same toggle the
;; modeline click and the mode's own M-x command run, so a major mode
;; enters and a minor mode flips.
(define (load-mode! name)
  (modeline-toggle-mode! name))

(domain! 'modes)
(effects! '(write))
(define-command "load-mode" "Choose a mode by name and put this buffer in it"
  (lambda ()
    (minibuffer-read "Mode: " (mode-names)
      (lambda (name)
        (if (member name (mode-names))
            (load-mode! name)
            (message (string-append "no mode named " name)))))))
(domain! 'unknown)
(effects! '(unknown))

;; #t while a wake rebuilds a buffer's runtime. A wake is not an open:
;; the switcher previews a dormant buffer by re-running its mode setup,
;; and a list whose rows come from the network must not pay that fetch
;; inside a preview. list-mode-init! reads this. It belongs to the job that
;; wakes the buffer: lanes wake buffers at the same time, and one shared flag
;; that each saved and put back could stay on for good.
(define (buffer-waking?) (and (job-local 'buffer-waking) #t))

(define (with-buffer-waking thunk)
  ;; unwind-protect: a setup that raises must not leave the rest of the job
  ;; believing it wakes a buffer
  (let ((was (job-local 'buffer-waking)))
    (job-local-set! 'buffer-waking #t)
    (unwind-protect thunk (lambda () (job-local-set! 'buffer-waking was)))))

;; A dormant buffer wakes with literal persisted locals but none of the
;; runtime machinery those locals describe. Re-run both setup layers with a
;; logical current buffer: restoration must not display or select BUF.
(defun (restore-buffer-runtime! buf)
  "give a woken dormant buffer its runtime state again"
  (declare (domain commands) (effects write))
  (runtime--mark! buf)
  ;; A setup that raises does not end the wake. A Scheme file whose language
  ;; server was not there raised here, the owners below never ran, and the
  ;; buffer kept a text older than its file. The error goes to the log.
  (report-errors (string-append "restore-buffer-runtime! " buf)
    (lambda ()
      (with-current-buffer buf
        (lambda ()
          (with-buffer-waking
            (lambda ()
              ;; the one-shot migrations run first: a mode setup reads the
              ;; shape they write (migrations.scm)
              (run-hook-with-args 'buffer-restore-hook buf)
              (let ((mode (buffer-local-value 'mode-name buf)))
                (when mode (set-mode! mode)))
              (restore-minor-modes! buf)))))))
  ;; The modeline is derived state. Rebuild it here so a restored desktop
  ;; shows its top line and its short name before the first command runs.
  (when (boundp (quote dashboard--sync!))
    (dashboard--sync! buf))
  ;; The buffer is whole again, so an owner can act on it. Outside
  ;; with-buffer-waking on purpose: the wake is over, and a list an owner
  ;; opens here is an open.
  (buffer-woken! buf))


(define *auto-mode-alist*
  (if (boundp '*auto-mode-alist*)
      *auto-mode-alist*
      '((".scm" "scheme-mode") (".el" "scheme-mode")
        (".ex" "elixir-mode") (".exs" "elixir-mode")
        (".json" "json-mode") (".rs" "rust-mode")
        (".html" "html-mode") (".htm" "html-mode")
        (".md" "morg-mode") (".markdown" "morg-mode")
        (".txt" "text-mode") (".org" "org-mode")
        (".chat" "chat-mode"))))

;; the mode a file name would open in, without switching anything —
;; dired filters by it, and (auto-mode) applies it
;; an entry is a suffix (".scm") or a regexp ("\\.scm$", "^Makefile"), as
;; auto-mode-alist takes a regexp in Emacs. A pattern with a regexp
;; character is a regexp; a plain suffix compares case-insensitively.
(define (auto-mode--regexp? pattern)
  (or (string-contains? pattern "\\")
      (string-contains? pattern "^")
      (string-contains? pattern "$")
      (string-contains? pattern "[")
      (string-contains? pattern "(")
      (string-contains? pattern "*")
      (string-contains? pattern "?")))

(define (auto-mode--matches? pattern name)
  (if (auto-mode--regexp? pattern)
      (re-match? pattern name)
      (string-suffix? (string-downcase pattern) (string-downcase name))))

(define (auto-mode--lookup alist name)
  (let loop ((es alist))
    (cond ((null? es) #f)
          ((auto-mode--matches? (car (car es)) name) (car (cdr (car es))))
          (else (loop (cdr es))))))

(defun (auto-mode-for name)
  "the mode a file named NAME opens in by auto-mode-alist, or #f"
  (declare (domain commands) (effects read))
  (auto-mode--lookup *auto-mode-alist* name))

;; the mode for a script by the interpreter its first line names:
;; #!/usr/bin/env guile, #!/bin/sh. Emacs's interpreter-mode-alist.
(define *interpreter-mode-alist*
  (if (boundp '*interpreter-mode-alist*)
      *interpreter-mode-alist*
      '(("guile" "scheme-mode") ("scheme" "scheme-mode") ("chibi-scheme" "scheme-mode")
        ("elixir" "elixir-mode"))))

;; the mode for a buffer by a regexp on its first line: Emacs's
;; magic-mode-alist. Empty by default; a package adds its own.
(define *magic-mode-alist* (if (boundp '*magic-mode-alist*) *magic-mode-alist* '()))

(define (auto-mode--first-line buf)
  (let* ((size (buffer-size buf))
         (text (with-current-buffer buf
                 (lambda () (buffer-substring 0 (if (< size 256) size 256)))))
         (lines (string-split text "\n")))
    (if (pair? lines) (car lines) "")))

;; the program a shebang names: the last word of the line, after the
;; last slash. "#!/usr/bin/env guile" and "#!/usr/local/bin/guile" both
;; answer guile.
(define (auto-mode--interpreter line)
  (and (string-prefix? "#!" line)
       (let* ((words (filter (lambda (w) (> (string-length w) 0))
                             (string-split (substring line 2 (string-length line)) " ")))
              (last (if (pair? words) (car (reverse words)) ""))
              (prog (car (reverse (string-split last "/")))))
         (let loop ((es *interpreter-mode-alist*))
           (cond ((null? es) #f)
                 ((equal? (car (car es)) prog) (car (cdr (car es))))
                 (else (loop (cdr es))))))))

;; the mode a buffer would open in: its first line first (magic, then the
;; interpreter), then its name
(defun (auto-mode-for-buffer buf &optional name)
  "the mode BUF would open in: magic-mode-alist, then the interpreter line, then the name"
  (declare (domain commands) (effects read))
  (let ((line (auto-mode--first-line buf)))
    (or (let loop ((es *magic-mode-alist*))
          (cond ((null? es) #f)
                ((re-match? (car (car es)) line) (car (cdr (car es))))
                (else (loop (cdr es)))))
        (auto-mode--interpreter line)
        (auto-mode-for (or name buf)))))

;; A buffer that already wears the mode its name implies is done: the
;; setup fn ran when the buffer opened. Re-running it re-parses the whole
;; buffer, and a preview calls auto-mode on every step. One 18 MB file
;; under the point cost 950 ms per keystroke before this guard.
;; A caller that WANTS the setup fn again (a reload, a desktop restore)
;; calls set-mode! by name; auto-mode only decides a new buffer's mode.
(define (auto-mode path)
  (let ((m (auto-mode-for-buffer (current-buffer) path)))
    (when (and m (not (buffer-derived-mode? (current-buffer) m)))
      (set-mode! m))))


(define-mode "text-mode" (lambda () #t))

;; The base every language mode is built from, the way Emacs builds one.
;; It adds no keys and no setup of its own. What it gives is one ancestor
;; to ask about — (buffer-derived-mode? BUF "prog-mode") is "is this
;; buffer source code" — one map to hang a key every source buffer wants
;; on, and prog-mode-hook, which runs before the language's own hook.
(define-mode "prog-mode" (lambda () #t))
(define-derived-mode "scheme-mode" "prog-mode" (lambda () #t))   ; scheme grammar pending

(mode-doc! "prog-mode"
  "The base of every language mode. It adds no keys of its own: `prog-mode-map` and `prog-mode-hook` are where a key or a setting for every source buffer goes.")

(mode-doc! "text-mode"
  "Plain prose: `.txt`. The mode adds no keys. `C-c C-v` renders the file, because the renderer reads the extension.")


(define (ts-mode lang)
  (lambda () (buffer-set-local! (current-buffer) 'ts-lang lang)))

(mode-doc! "html-mode"
  "HTML, parsed. You get the colours, and `C-M-f` and `C-M-b` step over whole elements. `C-c C-v` shows the rendered page, because the renderer reads the extension. `C-c C-a` runs the page as an app: its own scripts, its own storage, and the files beside it. A save reloads it, and `C-g` gives the keyboard back.")


(define-mode "elixir-mode" (ts-mode "elixir"))
(define-mode "rust-mode" (ts-mode "rust"))

;; A language mode sets one buffer-local: `ts-lang`. That local starts the
;; incremental parser, and the parser supplies the colours, the sexp
;; motion and imenu. The mode adds no keys of its own — the global keys do
;; the work, and they need the parser to answer.
(mode-doc! "elixir-mode"
  "Elixir, parsed. You get the colours, `C-M-f` and `C-M-b` over forms, and `M-g i` for the definitions in the file.")
(mode-doc! "json-mode"
  "JSON, parsed. You get the colours, and `C-M-f` and `C-M-b` step over whole objects and arrays.")
(mode-doc! "rust-mode"
  "Rust, parsed. You get the colours, `C-M-f` and `C-M-b` over forms, and `M-g i` for the definitions in the file.")

