;;; window-settings.scm --- the settings of the windows, one owner for each.
;;;
;;; The layouts (panes-mode.scm) and the previews (window.scm) read these
;;; when they run, never at load. init.scm loads this file right after
;;; custom.scm, so each name is bound before any package that reads it.

(category! 'windows)
(domain! 'windows)
(effects! '(write))

(defgroup 'windows "Window layout and responsive popup policy.")

;; the ripgrep previews (window.scm) read this one.
(defcustom 'preview-max-file-size 1048576
  "The largest file a preview opens. A preview of a bigger file shows nothing and says the size; RET still opens it. 0 removes the cap."
  'group 'windows 'type 'number)

;; visit and visit-quietly (editor.scm) read this one.
(defcustom 'large-file-warning-threshold 10485760
  "The largest file a visit opens without asking (Emacs large-file-warning-threshold). A visit of a bigger file refuses and says the size; M-x find-file asks, and a yes opens it for this session only. 0 removes the cap."
  'group 'files 'type 'number)

(defcustom 'next-screen-context-lines 2
  "Rows a page scroll keeps from the screen before it. A page overlaps by this much and never leaves a gap (Emacs next-screen-context-lines)."
  'group 'windows 'type 'number)

;; A frame's target layout; the frame goes free on its own when it holds
;; more windows than the layout has panes.
(defcustom 'window-layout-default 'columns
  "The layout a new group takes: 'single, 'two-pane, 'halves, 'columns or 'two-chat. Windows are added as buffers open, up to the layout's panes."
  'group 'windows 'type 'choice)

;; The two-pane layout reads this one: two thirds, as its doc says.
(defcustom 'window-layout-main-ratio (- 1 (/ 1 3))
  "The first pane's share of the frame in the two-pane layout: a fraction between 0.3 and 0.9."
  'group 'windows 'type 'number)

(defcustom 'window-layout-columns 3
  "How many panes the columns layout shows; it keeps no hidden windows."
  'group 'windows 'type 'integer)

;; The two-chat layout reads this one.
(defcustom 'window-layout-chat-ratio 0.25
  "The chat pane's share of the frame in the two-chat layout, such as 0.25. The other two panes share the rest equally."
  'group 'windows 'type 'number)

;; The gap between windows and the border around each one belong to the
;; theme (its chrome face and skin). window-gap overrides the theme's gap
;; when it is a number; window-border turns the theme's border off.
(define (window-chrome--css)
  (string-append
    (if (and (number? window-gap) (>= window-gap 0))
        (string-append ":root:root { --chrome-gap: " (number->string window-gap) "px; }\n")
        "")
    (if window-border
        ""
        (string-append
          ".windows .window, .windows .window.inactive, .windows .window.active { border: 0 !important; }\n"
          ".split.h > .split-child + .split-child { border-left: 0 !important; }\n"))))

(define (window-chrome-publish!)
  (define-style! 'window-chrome (window-chrome--css)))

(defcustom 'window-gap 'theme
  "The space between windows and around them, in pixels, such as 0 or 6. 'theme keeps the gap the theme sets."
  'group 'windows 'type 'sexp
  'set (lambda (_) (window-chrome-publish!)))

(defcustom 'window-border #t
  "Draw the border the theme gives each window. #f draws none, whatever the theme."
  'group 'windows 'type 'boolean
  'set (lambda (_) (window-chrome-publish!)))

(defcustom 'minibuffer-window-anchor #f
  "When #t, anchor freeform minibuffer prompts (no candidates) to the active window by default instead of the frame."
  'group 'windows 'type 'boolean)

(window-chrome-publish!)

(domain! 'unknown)
(effects! '(unknown))
