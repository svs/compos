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
  (let* ((mru (if (boundp 'buffer-list-mru) (buffer-list-mru) (buffer-list)))
         (g (and (boundp 'frame-group) (frame-group)))
         (scoped (if (and g (boundp 'group-members-of))
                     (group-members-of mru g)
                     mru)))
    (filter compos-menu--visible-buffer? scoped)))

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
                        (compos-menu--cmd-item "split-window-right" "Split right")
                        (compos-menu--cmd-item "split-window-below" "Split below")
                        (compos-menu--cmd-item "delete-window" "Close pane")
                        (compos-menu--cmd-item "delete-other-windows" "Only this pane"))))))

(define (compos-menu-items)
  "Return the dropdown menu tree for the compos icon."
  (let* ((mru (compos-menu--group-mru))
         (active (ignore-errors (lambda () (window-buffer (active-window)))))
         (visible (if (boundp 'get-visible-buffers)
                      (or (ignore-errors (lambda () (get-visible-buffers))) '())
                      '())))
    (list
      (compos-menu--buffers-submenu mru active visible)
      (compos-menu--chats-submenu mru active visible)
      (compos-menu--layouts-submenu)
      (list "sep")
      (compos-menu--cmd-item "command-palette" "Command palette...")
      (compos-menu--cmd-item "customize" "Settings...")
      (compos-menu--cmd-item "load-theme" "Theme...")
      (compos-menu--cmd-item "help-guide" "Help guide"))))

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
