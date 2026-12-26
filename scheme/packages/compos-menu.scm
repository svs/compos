;;; compos-menu.scm --- dropdown menu on the compos icon.
;;;
;;; Policy for the top-left compos menu: Buffers, Chats, Layouts, and a short
;;; bottom section for commands, settings, theme, and help. LiveView renders
;;; the tree returned by (compos-menu-items) and dispatches clicks through
;;; (compos-menu-act! ID).

(require 'custom)

(domain! 'ui)
(effects! '(write))

(defcustom 'compos-menu-buffer-limit 5
  "Maximum number of recent buffers shown in the Buffers submenu."
  'group 'ui
  'type 'integer)

(defcustom 'compos-menu-chat-limit 5
  "Maximum number of recent chats shown in the Chats submenu."
  'group 'ui
  'type 'integer)

(effects! '(read))

(define (compos-menu--take xs n)
  (let loop ((rest xs) (k n) (acc '()))
    (if (or (null? rest) (<= k 0))
        (reverse acc)
        (loop (cdr rest) (- k 1) (cons (car rest) acc)))))

(define (compos-menu--format-key key)
  (if (or (not (string? key)) (string=? key ""))
      ""
      (string-join
        (map (lambda (tok)
               (or (and (boundp 'key-symbol) (key-symbol tok)) tok))
             (string-split key " "))
        " ")))

(define (compos-menu--cmd-key cmd)
  (compos-menu--format-key
    (if (boundp 'key-for-command)
        (or (ignore-errors (lambda () (key-for-command cmd))) "")
        "")))

(define (compos-menu--cmd-item cmd label &optional hint)
  (list "item"
        (string-append "cmd:" cmd)
        label
        (compos-menu--cmd-key cmd)
        #f
        (or hint "")))

(define (compos-menu--chat? buf)
  (and (boundp 'chat-buffer?) (chat-buffer? buf)))

(define (compos-menu--visible-buffer? buf)
  (and (string? buf)
       (not (string-prefix? " " buf))
       (not (equal? buf "*switch*"))
       (not (string-prefix? "*pane overview " buf))
       (not (string-prefix? "*pane card" buf))))

(define (compos-menu--group-mru)
  (let* ((g (and (boundp 'frame-group) (frame-group)))
         (rows (cond ((and g (boundp 'group-user-buffers-mru)) (group-user-buffers-mru g))
                     (else (map car (cadr (buffer-rows '(sort recent))))))))
    (filter compos-menu--visible-buffer? rows)))

(define (compos-menu--buffer-label buf)
  (cond
    ((compos-menu--chat? buf)
     (or (buffer-local-value 'chat-title buf)
         (and (boundp 'buffer-modeline-name) (buffer-modeline-name buf))
         buf))
    ((boundp 'buffer-modeline-name)
     (or (buffer-modeline-name buf) buf))
    (else buf)))

(define (compos-menu--buffers-submenu mru active visible)
  (let* ((bufs (filter (lambda (b) (not (compos-menu--chat? b))) mru))
         (shown (compos-menu--take bufs compos-menu-buffer-limit))
         (rows (if (null? shown)
                   (list (list "note" "No open buffers in this group"))
                   (map (lambda (b)
                          (let ((cur? (equal? b active))
                                (vis? (and (not (equal? b active)) (member b visible))))
                            (list "item"
                                  (string-append "buf:" b)
                                  (compos-menu--buffer-label b)
                                  ""
                                  cur?
                                  (if vis? "open" ""))))
                        shown)))
         (more-label (if (> (length bufs) (length shown))
                         (string-append "More... (" (number->string (length bufs)) ")")
                         "More...")))
    (list "submenu"
          "buffers"
          "Buffers"
          (if (null? bufs) "" (number->string (length bufs)))
          (append rows
                  (list (compos-menu--cmd-item "ibuffer" more-label)
                        (list "sep")
                        (compos-menu--cmd-item "find-file" "Find file...")
                        (compos-menu--cmd-item "kill-buffer" "Close buffer"))))))

(define (compos-menu--chats-submenu mru active visible)
  (let* ((chats (filter compos-menu--chat? mru))
         (shown (compos-menu--take chats compos-menu-chat-limit))
         (rows (if (null? shown)
                   (list (list "note" "No chats in this group"))
                   (map (lambda (b)
                          (let ((cur? (equal? b active))
                                (vis? (and (not (equal? b active)) (member b visible))))
                            (list "item"
                                  (string-append "chat:" b)
                                  (compos-menu--buffer-label b)
                                  ""
                                  cur?
                                  (if vis? "open" ""))))
                        shown)))
         (more-label (if (> (length chats) (length shown))
                         (string-append "More... (" (number->string (length chats)) ")")
                         "More...")))
    (list "submenu"
          "chats"
          "Chats"
          (if (null? chats) "" (number->string (length chats)))
          (append rows
                  (list (compos-menu--cmd-item "chat-list" more-label)
                        (list "sep")
                        (compos-menu--cmd-item "chat-new" "New chat"))))))

(define (compos-menu--layout-doc sym)
  (or (and (boundp 'panes-layout-spec)
           (let ((spec (panes-layout-spec sym)))
             (and spec (plist-get spec 'doc))))
      ""))

(define (compos-menu--layouts-submenu)
  (let* ((cur (and (boundp 'panes-current-layout) (panes-current-layout)))
         (cur-str (if cur (symbol->string cur) ""))
         (tiles (if (boundp 'panes-layout-tiles)
                    panes-layout-tiles
                    '(("1" single (1) #f)
                      ("2" halves (1 1) #f)
                      ("3" two-pane (2 1) #f)
                      ("4" columns (1 1 1) #f)
                      ("5" two-chat (5 5 3) #t))))
         (preset-rows
           (map (lambda (tile)
                  (let* ((sym (cadr tile))
                         (name (symbol->string sym)))
                    (list "item"
                          (string-append "layout:" name)
                          name
                          ""
                          (equal? sym cur)
                          (compos-menu--layout-doc sym))))
                tiles)))
    (list "submenu"
          "layouts"
          "Layouts"
          cur-str
          (append preset-rows
                  (list (list "sep")
                        (compos-menu--cmd-item "vscode-windows" "Layout & windows...")
                        (compos-menu--cmd-item "pane-overview" "Pane overview")
                        (list "sep")
                        (compos-menu--cmd-item "column-add" "Add column")
                        (compos-menu--cmd-item "column-remove" "Drop column")
                        (compos-menu--cmd-item "split-window-below" "Split")
                        (compos-menu--cmd-item "unsplit" "Unsplit")
                        (compos-menu--cmd-item "window-wider" "Wider")
                        (compos-menu--cmd-item "window-narrower" "Narrower")
                        (compos-menu--cmd-item "delete-window" "Close pane")
                        (compos-menu--cmd-item "delete-other-windows" "Only this pane"))))))

(define (compos-menu-items)
  "Return the dropdown menu tree for the compos icon."
  (let* ((mru (compos-menu--group-mru))
         (active (ignore-errors (lambda () (window-buffer (active-window)))))
         (visible (if (boundp 'get-visible-buffers)
                      (or (ignore-errors (lambda () (get-visible-buffers))) '())
                      '())))
    ;; with the menu bar on, the bar holds the rest: the logo keeps setup
    ;; and the tutorial, the two ways in for a new user
    (if (and (boundp 'menu-bar-mode) menu-bar-mode)
        (list
          (compos-menu--cmd-item "setup" "Setup...")
          (compos-menu--cmd-item "help-with-tutorial" "Tutorial"))
        (list
          (compos-menu--buffers-submenu mru active visible)
          (compos-menu--chats-submenu mru active visible)
          (compos-menu--layouts-submenu)
          (list "sep")
          (compos-menu--cmd-item "command-palette" "Command palette...")
          (compos-menu--cmd-item "setup" "Setup...")
          (compos-menu--cmd-item "help-with-tutorial" "Tutorial")
          (compos-menu--cmd-item "load-theme" "Theme...")
          (compos-menu--cmd-item "help-guide" "Help guide")))))

(public! 'compos-menu-items
  "(compos-menu-items) -- build the top-left compos dropdown menu tree for the current frame")

(effects! '(write display))

(define (compos-menu--switch-buffer! name)
  (when (buffer-known? name)
    (let ((vis (find (lambda (w) (equal? (cadr w) name)) (window-list))))
      (cond
        (vis (select-window! (car vis)))
        ((boundp 'switch-to-buffer-in-chosen-pane!)
         (switch-to-buffer-in-chosen-pane! name))
        (else (switch-to-buffer! name))))
    #t))

(define (compos-menu-act! id)
  "Invoke one leaf item ID from (compos-menu-items)."
  (cond
    ((not (string? id)) #f)
    ((string-prefix? "buf:" id)
     (compos-menu--switch-buffer! (substring id 4 (string-length id))))
    ((string-prefix? "chat:" id)
     (compos-menu--switch-buffer! (substring id 5 (string-length id))))
    ((string-prefix? "group:" id)
     (when (boundp 'frame-tab!) (frame-tab! (substring id 6 (string-length id))) #t))
    ((string-prefix? "daemon:" id)
     (let ((url (substring id 7 (string-length id))))
       (when (> (string-length url) 0)
         (cond
           ((boundp 'daemon-switch-to!)
            (daemon-switch-to! url)
            #t)
           ((and (boundp 'editor-url) (equal? url (editor-url)))
            (message "this tab already uses that daemon")
            #t)
           ((boundp 'navigate-url!)
            (navigate-url!
              (string-append url
                (if (string-contains? url "?") "&" "?")
                "daemon-switch=1"))
            #t)
           (else #f)))))
    ((string-prefix? "daemon-window:" id)
     (let ((url (substring id 14 (string-length id))))
       (when (> (string-length url) 0)
         (cond
           ((boundp 'daemon-open-new-window!)
            (daemon-open-new-window! url)
            #t)
           (else #f)))))
    ((string-prefix? "layout:" id)
     (let ((name (substring id 7 (string-length id))))
       (when (and (> (string-length name) 0) (boundp 'panes-choose-layout!))
         (panes-choose-layout! (string->symbol name))
         (message (string-append "Layout " name))
         #t)))
    ((string-prefix? "cmd:" id)
     (let ((cmd (substring id 4 (string-length id))))
       (when (and (> (string-length cmd) 0) (command-doc cmd))
         (run-command cmd)
         #t)))
    (else #f)))

(public! 'compos-menu-act!
  "(compos-menu-act! ID) -- execute one action item from the compos dropdown menu")

(provide 'compos-menu)

;;; --- the menu bar ------------------------------------------------------------
;;; Emacs's menu-bar-mode: a row of menus across the top of the frame. The
;;; global menus come first, then the menu of the selected buffer's major
;;; mode, made from that mode's keymap. The page draws the titles and opens
;;; one menu at a time; each menu is the same tree the compos menu uses, and
;;; compos-menu-act! runs an item. The group's name, after the logo, opens
;;; the groups menu.

(domain! 'ui)
(effects! '(write))

(defcustom 'menu-bar-mode #t
  "Show the menu bar across the top of the frame: the global menus and the menu of the selected buffer's mode."
  'group 'ui
  'type 'boolean
  'set (lambda (on) (frame-chrome-set! "menu-bar" (if on "1" ""))))

(frame-chrome-set! "menu-bar" (if menu-bar-mode "1" ""))

(define-command "menu-bar-mode" "Show or hide the menu bar across the top of the frame"
  (lambda ()
    (customize-save! 'menu-bar-mode (not menu-bar-mode))
    (message (if menu-bar-mode "Menu bar on" "Menu bar off"))))

;; SPC leads the menu bar wherever SPC types nothing: in a list and in a
;; special-mode buffer. SPC and a title's letter open that menu, and the
;; arrow keys and RET walk it. SPC SPC opens File, as F10 does in Emacs.
(define menu-bar-keys
  '(("groups" "g") ("file" "f") ("edit" "e") ("buffers" "b") ("chats" "c")
    ("layouts" "l") ("daemons" "d") ("tools" "t") ("help" "h") ("mode" "m")))

;; the letter that opens the menu ID after SPC, or ""
(define (menu-bar-key id)
  (let ((row (assoc id menu-bar-keys))) (if row (cadr row) "")))

;; ask the page to open the menu ID. The time makes a second request for
;; the same menu differ from the first one.
(define (menu-bar-open! id)
  (frame-chrome-set! "menu-bar-open" (string-append id " " (number->string (monotonic-ms)))))
(public! 'menu-bar-open! "(menu-bar-open! ID) -- ask the page to open the menu-bar menu ID")

;; a buffer's SPC began or stopped leading the menu bar without a change
;; of buffer (the buffer left or entered the editing state): the page asks
;; menu-bar-leader? again
(define (menu-bar-leader-changed!)
  (frame-chrome-set! "menu-bar-state" (number->string (monotonic-ms))))
(public! 'menu-bar-leader-changed! "(menu-bar-leader-changed!) -- tell the page that SPC in the active buffer began or stopped leading the menu bar")

(define-command "menu-bar-open" "Open the first menu of the menu bar; the arrow keys and RET walk it"
  (lambda () (menu-bar-open! "file")))

(define (menu-bar--register-keys!)
  (for-each
    (lambda (row)
      (define-command (string-append "menu-bar-open-" (car row))
        (string-append "Open the " (car row) " menu of the menu bar")
        (lambda () (menu-bar-open! (car row)))))
    menu-bar-keys)
  (define-keymap! "menu-bar-leader-map")
  (define-key "menu-bar-leader-map" "SPC" "menu-bar-open")
  (for-each (lambda (row) (define-key "menu-bar-leader-map" (cadr row) (string-append "menu-bar-open-" (car row))))
            menu-bar-keys)
  (bind-prefix! "special-mode-map" "SPC" "menu-bar-leader-map")
  ;; the movement state: SPC leads the menu bar in a window you land on,
  ;; after C-g or ESC, and in every read-only buffer whose mode binds no SPC
  (bind-prefix! "movement-state-map" "SPC" "menu-bar-leader-map")
  ;; a menu opened from the movement state leaves the buffer in that state
  (editing-neutral-commands! (cons "menu-bar-open" (map (lambda (row) (string-append "menu-bar-open-" (car row))) menu-bar-keys))))

(menu-bar--register-keys!)
(define (menu-bar--editing-state-changed buf) (menu-bar-leader-changed!))
(add-hook! 'editing-state-hook 'menu-bar--editing-state-changed)

(effects! '(read))

;; ITEMS without the command items whose command does not exist
(define (menu-bar--live items)
  (filter (lambda (it)
            (not (and (pair? it) (equal? (car it) "item")
                      (string-prefix? "cmd:" (cadr it))
                      (not (command-doc (substring (cadr it) 4 (string-length (cadr it))))))))
          items))

(define (menu-bar--cmds pairs)
  (menu-bar--live (map (lambda (p) (if (equal? p "sep") (list "sep") (compos-menu--cmd-item (car p) (cadr p)))) pairs)))

(define (menu-bar--groups)
  (let* ((tabs (and (boundp 'frame-tabs) (ignore-errors (lambda () (frame-tabs)))))
         (rows (if (pair? tabs) (car tabs) '()))
         (more (if (and (pair? tabs) (pair? (cdr tabs)) (integer? (cadr tabs))) (cadr tabs) 0)))
    ;; the groups the bar would show, then every group with the count
    ;; this list leaves out, then a new one
    (append
      (map (lambda (r) (list "item" (string-append "group:" (car r)) (cadr r) "" (if (caddr r) #t #f) ""))
           rows)
      (menu-bar--cmds (list (list "groups" (if (> more 0)
                                                (string-append "All groups (" (number->string more) " more)")
                                                "All groups..."))
                            "sep"
                            (list "group-new" "New group"))))))

(define (menu-bar--daemons)
  (let* ((cur (and (boundp 'editor-url) (ignore-errors (lambda () (editor-url)))))
         (entries (if (boundp 'daemon-registry-entries)
                      (or (ignore-errors (lambda () (daemon-registry-entries))) '())
                      '()))
         (rows (map (lambda (e)
                      (let* ((url (plist-get e 'url))
                             (name (or (plist-get e 'name) url ""))
                             (loc (or (plist-get e 'location) ""))
                             (hint (if (and (string? loc) (not (equal? loc "")) (not (equal? loc name)))
                                       loc
                                       "")))
                        (list "item"
                              (string-append "daemon:" url)
                              name
                              ""
                              (if (equal? url cur) #t #f)
                              hint)))
                    entries))
         (win-rows (map (lambda (e)
                          (let* ((url (plist-get e 'url))
                                 (name (or (plist-get e 'name) url ""))
                                 (loc (or (plist-get e 'location) ""))
                                 (hint (if (and (string? loc) (not (equal? loc "")) (not (equal? loc name)))
                                           loc
                                           "")))
                            (list "item"
                                  (string-append "daemon-window:" url)
                                  name
                                  ""
                                  #f
                                  hint)))
                        entries))
         (win-sub (if (pair? win-rows)
                      (list (list "submenu" "daemon-new-window" "New window" "" win-rows))
                      '()))
         (cmds (menu-bar--cmds '(("daemons" "All daemons...")
                                 ("daemon-connect" "Connect remote daemon...")))))
    (append rows
            (if (and (pair? rows) (pair? win-sub)) (list (list "sep")) '())
            win-sub
            (if (and (or (pair? rows) (pair? win-sub)) (pair? cmds)) (list (list "sep")) '())
            cmds)))

;; the major mode of BUF, or #f for a buffer in no mode
(define (menu-bar--mode buf)
  (let ((m (and (string? buf) (buffer-known? buf) (buffer-local-value 'mode-name buf))))
    (and (string? m) (not (equal? m "")) m)))

;; "chat-list-mode" reads "Chat-list", as Emacs titles a mode's menu
(define (menu-bar--mode-title mode)
  (let* ((base (if (string-suffix? "-mode" mode) (substring mode 0 (- (string-length mode) 5)) mode)))
    (if (equal? base "") mode
        (string-append (string-upcase (substring base 0 1)) (substring base 1 (string-length base))))))

;; the editing commands a mode binds for its input line: not menu items
(define menu-bar--plain-commands
  '("newline" "self-insert-command" "delete-char" "delete-backward-char"
    "backward-delete-char" "indent-for-tab-command" "keyboard-quit"))

;; a menu label for CMD: its command-label, else its name without the
;; mode's own prefix, in words: chat-toggle-view in chat-mode is "Toggle view"
(define (menu-bar--label cmd mode)
  (or (let ((l (and (boundp 'command-label) (command-label cmd))))
        (and (string? l) (not (equal? l cmd)) l))
      (let* ((base (if (string-suffix? "-mode" mode) (substring mode 0 (- (string-length mode) 5)) mode))
             (pre (string-append base "-"))
             (name (if (and (string-prefix? pre cmd) (> (string-length cmd) (string-length pre)))
                       (substring cmd (string-length pre) (string-length cmd))
                       cmd))
             (words (string-join (string-split name "-") " ")))
        (string-append (string-upcase (substring words 0 1)) (substring words 1 (string-length words))))))

;; the commands the mode's own keymap binds, each once, with its first key
(define (menu-bar--mode-items mode)
  (let ((map (and (boundp 'mode-keymap) (mode-keymap mode))))
    (let loop ((bs (if map (or (ignore-errors (lambda () (keymap-bindings map))) '()) '()))
               (seen '()) (out '()))
      (cond ((or (null? bs) (>= (length out) 30)) (reverse out))
            (else
             (let ((keys (car (car bs))) (cmd (cadr (car bs))))
               (if (or (not (string? cmd)) (string-prefix? "keymap:" cmd) (member cmd seen)
                       (member cmd menu-bar--plain-commands) (not (command-doc cmd)))
                   (loop (cdr bs) seen out)
                   (loop (cdr bs) (cons cmd seen)
                         (cons (list "item" (string-append "cmd:" cmd)
                                     (menu-bar--label cmd mode)
                                     (compos-menu--format-key keys) #f "")
                               out)))))))))

;; #t when SPC in BUF leads the menu bar: the page lights the bar while
;; SPC waits for its letter
(define (menu-bar-leader? buf)
  (let* ((maps (if (and (string? buf) (buffer-exists? buf)) (buffer-keymaps buf) '("global")))
         (first (filter (lambda (map) (keymap-lookup map "SPC")) maps)))
    (and (pair? first)
         (equal? (keymap-lookup (car first) "SPC f") "menu-bar-open-file"))))

;; the titles across the bar, ((ID LABEL KEY) ...): the groups menu that
;; the group's name opens, the global menus, then the mode's menu when BUF's
;; mode binds commands of its own. KEY opens the menu after SPC.
(define (menu-bar-titles &optional buf)
  (let ((mode (menu-bar--mode buf)))
    (map (lambda (row) (list (car row) (cadr row) (menu-bar-key (car row))))
         (append '(("groups" "Groups") ("file" "File") ("edit" "Edit") ("buffers" "Buffers")
                   ("chats" "Chats") ("layouts" "Layouts") ("daemons" "Daemons")
                   ("tools" "Tools") ("help" "Help"))
                 (if (and mode (not (equal? mode "daemons-mode")) (pair? (menu-bar--mode-items mode)))
                     (list (list "mode" (menu-bar--mode-title mode)))
                     '())))))

;; the items of the menu ID, in the tree the compos menu uses
(define (menu-bar-menu id &optional buf)
  (let* ((mru (compos-menu--group-mru))
         (active (ignore-errors (lambda () (window-buffer (active-window)))))
         (visible (if (boundp 'get-visible-buffers)
                      (or (ignore-errors (lambda () (get-visible-buffers))) '())
                      '())))
    (cond
      ((equal? id "file")
       (menu-bar--cmds '(("find-file" "Open file...") ("save-buffer" "Save") ("write-file" "Save as...")
                         ("revert-buffer" "Revert") "sep" ("kill-buffer" "Close buffer"))))
      ((equal? id "edit")
       (menu-bar--cmds '(("undo" "Undo") ("redo" "Redo") "sep" ("kill-region" "Cut") ("kill-ring-save" "Copy")
                         ("yank" "Paste") "sep" ("mark-whole-buffer" "Select all") ("isearch-forward" "Search..."))))
      ((equal? id "buffers") (nth 4 (compos-menu--buffers-submenu mru active visible)))
      ((equal? id "chats") (nth 4 (compos-menu--chats-submenu mru active visible)))
      ((equal? id "groups") (menu-bar--groups))
      ((equal? id "layouts") (nth 4 (compos-menu--layouts-submenu)))
      ((equal? id "daemons") (menu-bar--daemons))
      ((equal? id "tools")
       (menu-bar--cmds '(("command-palette" "Command palette...")
                         ("load-theme" "Theme...") "sep"
                         ("menu-bar-mode" "Menu bar"))))
      ((equal? id "help")
       (menu-bar--cmds '(("help-guide" "Help guide") ("describe-key" "Describe key...")
                         ("describe-function" "Describe function...") ("describe-mode" "Describe mode"))))
      ((equal? id "mode")
       (let ((mode (menu-bar--mode (or buf active))))
         (if mode (menu-bar--mode-items mode) '())))
      (else '()))))

(public! 'menu-bar-leader? "(menu-bar-leader? BUF) -- #t when SPC in BUF leads the menu bar")
(public! 'menu-bar-titles "(menu-bar-titles [BUF]) -- the menu bar's ((ID LABEL KEY) ...): groups, the global menus, then the menu of BUF's mode; KEY follows SPC")
(public! 'menu-bar-menu "(menu-bar-menu ID [BUF]) -- the items of the menu-bar menu ID, in the tree compos-menu-items uses")

;; the whole menu bar in one answer, ((ID LABEL ITEMS) ...): the desktop
;; shell draws it as the system menu bar, which cannot ask for a menu
;; when it opens
(define (menu-bar-tree &optional buf)
  (map (lambda (row) (list (car row) (cadr row) (menu-bar-menu (car row) buf)))
       (menu-bar-titles buf)))

(public! 'menu-bar-tree "(menu-bar-tree [BUF]) -- every menu-bar menu as ((ID LABEL ITEMS) ...), for the desktop shell's system menu bar")
