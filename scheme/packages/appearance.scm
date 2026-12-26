;;; --- text scale (Emacs text-scale-mode, on the Cmd chords) ---------------
;;; Two scales. Each is a ladder of factors 1.2^N (text-scale-mode-step).
;;;
;;; The application scale: Cmd-= / Cmd-- / Cmd-0. It sets the zoom of the
;;; 'ui face. The page applies that root variable as `zoom` on the editor
;;; root, so every window, the modeline, the minibuffer, and every rendered
;;; page grow together. It persists in custom.scm like a setting.
;;;
;;; The buffer scale: Cmd-Shift-= / Cmd-Shift-- / Cmd-Shift-0. Shift rides
;;; the character, so the chords arrive as s-+, s-_, and s-). The scale
;;; writes a factor into the buffer's face remap. A text window multiplies
;;; its default size by the factor. A rendered page is an iframe, a separate
;;; document that inherits no variable, so the page zooms by the factor.
;;; The remap MERGES: a buffer's own family, size, and line-height stay.

(define *scale-factors*
  '((-4 "0.482") (-3 "0.579") (-2 "0.694") (-1 "0.833") (0 "1")
    (1 "1.2") (2 "1.44") (3 "1.728") (4 "2.074") (5 "2.488") (6 "2.986")))

(define (scale-clamp n) (max -4 (min 6 n)))
(define (scale-factor n) (cadr (assoc (scale-clamp n) *scale-factors*)))
(define (scale-label what n)
  (if (= n 0)
      (string-append what " scale reset")
      (string-append what " scale " (if (> n 0) "+" "") (number->string n))))

;; The 'text-scale local is the truth. It rides the buffer's checkpoint,
;; so the scale survives a restart and a wake. The remap and the window
;; style derive from it: sync writes them again after a mode restores a
;; remap it saved before the scale was set.
(define (text-scale-sync! buf)
  (let ((n (scale-clamp (or (buffer-local-value 'text-scale buf) 0))))
    (face-remap-in! buf 'text-scale
      (if (= n 0) '() (list 'factor (scale-factor n))))
    ;; the window wears the factor too: the header line sits outside the
    ;; buffer's own style and grows with it
    (window-style-set! buf "--text-scale-factor"
      (if (= n 0) #f (format "~a" (scale-factor n))))))

(define (text-scale-apply! buf n0)
  (let ((n (scale-clamp n0)))
    (buffer-set-local! buf 'text-scale n)
    (text-scale-sync! buf)
    (message (scale-label "text" n))))

(define (text-scale-step! d)
  (let ((buf (current-buffer)))
    (text-scale-apply! buf (+ (or (buffer-local-value 'text-scale buf) 0) d))))

(define-command "text-scale-increase" "Make this buffer's text larger"
  (lambda () (text-scale-step! 1)))
(define-command "text-scale-decrease" "Make this buffer's text smaller"
  (lambda () (text-scale-step! -1)))
(define-command "text-scale-reset" "Give this buffer the normal text size"
  (lambda () (text-scale-apply! (current-buffer) 0)))

;; A buffer keeps its own size, so a size set once in a buffer you no
;; longer remember stays set. This is the one door back to normal for
;; every buffer at once. It touches only the buffers that carry a
;; scale, so a dormant buffer at the normal size is never woken.
(define (text-scale-reset-all!)
  (let loop ((bs (buffer-list)) (n 0))
    (if (null? bs)
        n
        (let* ((b (car bs))
               (s (buffer-local-value 'text-scale b)))
          (if (and s (not (= s 0)))
              (begin (buffer-set-local! b 'text-scale 0)
                     (text-scale-sync! b)
                     (loop (cdr bs) (+ n 1)))
              (loop (cdr bs) n))))))

(define-command "text-scale-reset-all" "Give every buffer the normal text size"
  (lambda ()
    (let ((n (text-scale-reset-all!)))
      (message (if (= n 0)
                   "every buffer already has the normal text size"
                   (string-append "normal text size in "
                                  (number->string n)
                                  (if (= n 1) " buffer" " buffers")))))))

;; How a buffer writes its name. editor.scm owns the grammar and the
;; default; this declares it, so a name reads the same way after a restart.
;; *strong* ~dim~ `mono` :icon:, and :mode: is the buffer's own icon.
;; groups.scm declares group-name-format, the same grammar for a group.
(defcustom 'buffer-name-format ":mode: %n"
  "How a buffer names itself: %n the compact name, %N the buffer name, %m the mode, %p the project. *strong*, ~dim~, `mono`, :icon:."
  'group 'appearance)

(defcustom 'ui-scale 0
  "Text scale of the whole application: a step on the 1.2 ladder. 0 is normal."
  'group 'appearance
  'set (lambda (n) (set-face-attribute! 'ui 'zoom (scale-factor n))))

;; defcustom stores the value; the face must say it too, on load and
;; after a restart
(set-face-attribute! 'ui 'zoom (scale-factor ui-scale))

;; The frame echo area can sit at the top or bottom of the frame.
;; The CSS order is a face variable, so the choice persists with custom.scm.
(defcustom 'echo-area-position 'bottom
  "Position of the frame echo area: 'top or 'bottom. The design puts it at the bottom, under every window."
  'group 'appearance
  'type 'choice
  'set (lambda (position)
         (set-face-attribute! 'ui 'echo-order
           (if (equal? position 'bottom) "10" "-1"))))

(set-face-attribute! 'ui 'echo-order
  (if (equal? echo-area-position 'bottom) "10" "-1"))

;; The which-key panel waits before it shows, so a fast prefix chord
;; never draws it (Emacs which-key-idle-delay). The view arms its timer
;; with the chrome value which-key-delay-ms.
(define (which-key-delay-publish! seconds)
  (frame-chrome-set! "which-key-delay-ms" (max 0 (round (* 1000 seconds)))))

(defcustom 'which-key-idle-delay 0.5
  "Seconds a prefix key waits before the which-key panel shows."
  'group 'appearance
  'set which-key-delay-publish!)

(which-key-delay-publish! which-key-idle-delay)

;; Motion is a setting, not a constant. Every duration the page animates
;; over reads --chrome-anim, which is the 'chrome face's anim attribute:
;; FaceCSS publishes every face attribute as a :root variable, so one
;; Scheme value moves them all. Zero is off, and off is the default: a
;; zero-length transition lands its element at the new value in the same
;; frame, and a zero-length animation draws the unanimated state.
(define (animation-css on) (if on "140ms" "0ms"))

(defcustom 'ui-animation #f
  "Whether editor chrome moves: panes resizing, spinners, the caret blink."
  'group 'appearance 'type 'boolean
  'set (lambda (on)
         (set-face-attribute! 'chrome 'anim (animation-css on))))

;; A theme load clears every face attribute it is about to set, and this
;; one is set by hand rather than from *face-defaults*, so it was cleared
;; and never restored: --chrome-anim went missing and every
;; var(--chrome-anim, DURATION) fell back to its duration. Motion came
;; back on with the theme, whatever the setting said. Re-apply it after a
;; theme, and keep every fallback in the stylesheets at zero, so a
;; missing variable can only ever mean no motion.
(define (appearance--anim-apply!)
  (set-face-attribute! 'chrome 'anim (animation-css ui-animation)))
(add-hook! 'theme-change-hook 'appearance--anim-apply!)
(appearance--anim-apply!)

;; The motion of the desk: a split, a delete, a swap, a buffer that takes
;; a window, a strip scroll and a group switch move on screen, so the
;; user sees what went where (window-motion.js, strip-slide.js). It reads
;; --chrome-motion, the 'chrome face's motion attribute. It is apart from
;; ui-animation: that one is the decoration, this one is the map. Zero is
;; off, and the system's reduced-motion setting turns it off too.
(define (motion-css ms) (string-append (number->string ms) "ms"))

(defcustom 'window-motion-duration 180
  "Milliseconds a window, a buffer or a group takes to move to its new place. 0 turns the motion off."
  'group 'appearance 'type 'integer
  'set (lambda (ms)
         (set-face-attribute! 'chrome 'motion (motion-css ms))))

(defcustom 'window-motion-buffer-switch #t
  "Slide the new buffer in when a window switches buffers. #f shows it at once; splits, swaps and moves still move."
  'group 'appearance 'type 'boolean
  'set (lambda (on)
         (set-face-attribute! 'chrome 'motion-buffer (if on "1" "0"))))

(defcustom 'list-motion-duration 160
  "Milliseconds a list row takes to slide to its new place when the list's order changes. 0 turns it off."
  'group 'appearance 'type 'integer
  'set (lambda (ms)
         (set-face-attribute! 'chrome 'motion-list (motion-css ms))))

(define (appearance--motion-apply!)
  (set-face-attribute! 'chrome 'motion (motion-css window-motion-duration))
  (set-face-attribute! 'chrome 'motion-list (motion-css list-motion-duration))
  (set-face-attribute! 'chrome 'motion-buffer (if window-motion-buffer-switch "1" "0")))
(add-hook! 'theme-change-hook 'appearance--motion-apply!)
(appearance--motion-apply!)

;; The size of buffer text is the default face's size. 13px was the
;; design size and 20.8px was the reading size, which was too large: every
;; buffer that wanted to be read carried a negative text-scale to undo it.
;; 14px is the size chosen by measuring the rendered page. A defface!
;; default survives a theme load, because no theme names a size on the
;; default face.
(defcustom 'default-font-size "14px"
  "The size of buffer text: the default face's size, as CSS."
  'group 'appearance
  'set (lambda (size) (defface! 'default 'size size)))

(defface! 'default 'size default-font-size)

;; The application has three font slots: mono, sans, and serif. Each slot
;; is the family attribute of a face, and the page reads that face
;; variable as the fallback of --font-mono, --font-sans and --font-serif.
;; An empty value writes no variable, so the page keeps its own stack.
;; Buffer text follows the mono slot, because the default face names no
;; family of its own.
(defcustom 'mono-font-family ""
  "The monospace font of the application, as a CSS font stack. Empty means the built-in stack."
  'group 'appearance
  'set (lambda (stack) (defface! 'mono 'family stack)))

(defcustom 'sans-font-family ""
  "The sans-serif font of the application, as a CSS font stack. Empty means the built-in stack."
  'group 'appearance
  'set (lambda (stack) (defface! 'sans 'family stack)))

(defcustom 'serif-font-family ""
  "The serif font of the application, as a CSS font stack. Empty means the built-in stack."
  'group 'appearance
  'set (lambda (stack) (defface! 'serif 'family stack)))

;; the face must say the saved value again on load and after a restart
(defface! 'mono 'family mono-font-family)
(defface! 'sans 'family sans-font-family)
(defface! 'serif 'family serif-font-family)

(define (ui-scale-apply! n0)
  (let ((n (scale-clamp n0)))
    (customize-save! 'ui-scale n)
    (message (scale-label "ui" n))))

(define (ui-scale-step! d)
  (ui-scale-apply! (+ (or ui-scale 0) d)))

(define-command "ui-scale-increase" "Make the whole application's text larger"
  (lambda () (ui-scale-step! 1)))
(define-command "ui-scale-decrease" "Make the whole application's text smaller"
  (lambda () (ui-scale-step! -1)))
(define-command "ui-scale-reset" "Give the whole application the normal text size"
  (lambda () (ui-scale-apply! 0)))

;; A frame can keep its own application scale, for a monitor of another
;; density: its 'ui zoom is laid over the global faces like a frame theme
;; (themes.scm frame-ui-zoom), and ui-scale no longer moves it.
(define (frame-ui-scale &optional frame)
  (let ((z (frame-ui-zoom frame)))
    (and z (let ((e (find (lambda (e) (equal? (cadr e) z)) *scale-factors*)))
             (if e (car e) 0)))))

(define (frame-ui-scale-apply! n0 &optional frame)
  (let ((frame (or frame (selected-frame)))
        (n (and n0 (scale-clamp n0))))
    (set-frame-local-in! frame 'ui-zoom (and n (scale-factor n)))
    (desktop-dirty!)
    (frame-theme--push! frame)
    (message (if n (scale-label "frame ui" n) "frame ui scale follows ui-scale"))
    n))

(define (frame-ui-scale-step! d)
  (frame-ui-scale-apply! (+ (or (frame-ui-scale) ui-scale 0) d)))

(define-command "frame-ui-scale-increase" "Make this frame's text larger"
  (lambda () (frame-ui-scale-step! 1)))
(define-command "frame-ui-scale-decrease" "Make this frame's text smaller"
  (lambda () (frame-ui-scale-step! -1)))
(define-command "frame-ui-scale-reset" "Give this frame the application's text size again"
  (lambda () (frame-ui-scale-apply! #f)))

(global-set-key "s-=" "ui-scale-increase")
(global-set-key "s--" "ui-scale-decrease")
(global-set-key "s-0" "ui-scale-reset")

(global-set-key "s-+" "text-scale-increase")
(global-set-key "s-_" "text-scale-decrease")
(global-set-key "s-)" "text-scale-reset")

;; the Ctrl shapes of the buffer chords: Ctrl-Shift-+ and Ctrl-Shift--
;; arrive as C-+ and C-_. Undo keeps C-/ and C-x u; C-_ joins the scale.
(global-set-key "C-+" "text-scale-increase")
(global-set-key "C-_" "text-scale-decrease")

(category! 'ui)
(public! 'text-scale-apply!
  "(text-scale-apply! BUF N) — set BUF's text scale to step N on the 1.2 ladder; 0 is normal")
(public! 'text-scale-sync!
  "(text-scale-sync! BUF) — write BUF's remap again from its 'text-scale local")
(public! 'text-scale-reset-all!
  "(text-scale-reset-all!) — give every buffer the normal text size; answer how many changed")
(public! 'ui-scale-apply!
  "(ui-scale-apply! N) — set the whole application's text scale to step N; 0 is normal")
(public! 'frame-ui-scale
  "(frame-ui-scale [FRAME]) — FRAME's own text scale step, or #f when it follows ui-scale")
(catalog-meta! 'function "frame-ui-scale" 'domain 'ui 'effects '(read))
(public! 'scale-factor
  "(scale-factor N) — the zoom factor string of step N on the 1.2 ladder, clamped to -4..6: 1 is \"1.2\"")
(catalog-meta! 'function "scale-factor" 'domain 'ui 'effects '(pure))
(public! 'frame-ui-scale-apply!
  "(frame-ui-scale-apply! N [FRAME]) — give FRAME its own text scale step N; #f makes it follow ui-scale again")

;;; --- the frame chrome ---------------------------------------------------------
;;; Scheme composes the chrome that every frame draws, and publishes each
;;; value with frame-chrome-set!. The view draws what it gets and fills in
;;; only what it alone knows: the line, the column, the size, the scroll
;;; position. A setting set later publishes again.

;; Keys as a keycap prints them: each modifier is its symbol, the hyphens
;; stay, and the key keeps its case. C-x C-s is ⌃-x ⌃-s, C-M-f is ⌃-⌥-f,
;; s-P is ⌘-P and s-<right> is ⌘-→. Every keycap draws its keys with this.
(domain! 'commands)
(effects! '(pure))

(define *key-symbol-modifiers* '(("C-" "⌃") ("M-" "⌥") ("S-" "⇧") ("s-" "⌘")))

(define *key-symbol-names*
  '(("RET" "⏎") ("<return>" "⏎") ("SPC" "SPC") ("TAB" "⇥") ("<tab>" "⇥")
    ("DEL" "⌫") ("<backspace>" "⌫") ("<delete>" "⌦") ("ESC" "esc")
    ("<left>" "←") ("<right>" "→") ("<up>" "↑") ("<down>" "↓")
    ;; a laptop keyboard has no Home, End, PageUp or PageDown: fn and an arrow
    ("<home>" "fn ←") ("<end>" "fn →") ("<prior>" "fn ↑") ("<next>" "fn ↓")))

(define (key-symbol token)
  ;; one key as a keycap prints it, or #f when TOKEN is not a key
  (let loop ((t token) (syms '()))
    (let ((m (find (lambda (p) (and (string-prefix? (car p) t) (> (string-length t) 2)))
                   *key-symbol-modifiers*)))
      (if m
          (loop (substring t 2 (string-length t)) (cons (cadr m) syms))
          (let* ((fkey (and (> (string-length t) 3) (string-prefix? "<f" t) (string-suffix? ">" t)
                            (string->number (substring t 2 (- (string-length t) 1)))
                            (string-append "F" (substring t 2 (- (string-length t) 1)))))
                 (named (assoc t *key-symbol-names*))
                 (base (cond (named (cadr named))
                             (fkey fkey)
                             ;; the key keeps its case: s-P is not s-p
                             ((= (string-length t) 1) t)
                             (else #f))))
            (and base
                 (string-join (reverse (cons base syms)) "-")))))))

(define (key-symbols keys)
  ;; KEYS that start with a key: each key as symbols, the rest as it is
  (let ((tokens (string-split keys " ")))
    (if (and (pair? tokens) (key-symbol (car tokens)))
        (string-join (map (lambda (t) (or (key-symbol t) t)) tokens) " ")
        keys)))

(public! 'key-symbol "(key-symbol KEY) — one key as a keycap prints it: \"C-M-f\" is \"⌃-⌥-f\"; #f when KEY is not a key")
(public! 'key-symbols "(key-symbols KEYS) — a key sequence as a keycap prints it: \"C-x C-s\" is \"⌃-x ⌃-s\"")

(domain! 'ui)
(effects! '(write))

(define (chrome-publisher key)
  (lambda (value) (frame-chrome-set! key value)))

;; What packages keep after the hints, such as the build that runs
;; (build-identity.scm): (KEY HINT) pairs, in the order they came.
;; defvar: a hot patch reloads this file, and the hints other packages
;; set (the build line, vscode's keys) must survive it
(defvar '*echo-extra-hints* '())

(define (echo-hints-of hints)
  ;; each hint's key as a keycap prints it; a name that is not a key stays
  (map (lambda (h) (cons (key-symbols (car h)) (cdr h)))
       (append hints (map cadr *echo-extra-hints*))))

(effects! '(read))
(public! 'echo-hints-of "(echo-hints-of HINTS) — HINTS and the extra hints packages keep, each key as a keycap prints it")
(effects! '(write))

(defcustom 'echo-key-hints
  '(("*Messages*" "" "view-messages"))
  "The hints in the echo area, as (KEY VERB [COMMAND]) lists. An empty verb draws the key alone. A hint with a COMMAND is a link: a click runs it."
  'group 'appearance
  'set (lambda (value) (frame-chrome-set! "echo-hints" (echo-hints-of value))))

(define (echo-extra-hint-set! key hint)
  "keep HINT, a (KEY VERB [COMMAND]) list, after echo-key-hints under KEY; #f removes it"
  (let ((rest (alist-delete *echo-extra-hints* key)))
    (set! *echo-extra-hints* (if hint (append rest (list (list key hint))) rest))
    (frame-chrome-set! "echo-hints" (echo-hints-of echo-key-hints))))

(domain! 'ui)
(effects! '(read))
(define (echo-hint-command? cmd)
  "Is CMD the command of a hint in echo-key-hints? Only those run from an echo-area click."
  (let loop ((hs (echo-hints-of echo-key-hints)))
    (cond ((null? hs) #f)
          ((and (= (length (car hs)) 3) (equal? (caddr (car hs)) cmd)) #t)
          (else (loop (cdr hs))))))

;; Emacs's mode-line-format, as constructs in order. (position SEGS
;; PTY-SEGS) draws (CLASS TEXT) segments, the PTY ones in a terminal; the
;; view fills %I (size), %l (line), %c (column), %p (Top, Bot, All, N%).
;; (text CLASS TEXT) draws literal text. A buffer-local mode-line-format
;; overrides this one for its buffer.
(defcustom 'mode-line-format
  '(("dot") ("project") ("selected" "● selected") ("preview" "preview") ("info") ("facts")
    ("spacer")
    ("position" (("ml-pos-size" "%I · ") ("" "L%l:C%c") ("ml-pos-pct" " · %p"))
                (("" "PTY · ") ("ml-pos-size" "transcript %I"))))
  "The window mode line, as a list of constructs: dot, project, selected, preview, info, facts, spacer, position, text."
  'group 'appearance
  'set (chrome-publisher "mode-line-format"))

(define workspace-bar-help "M-x sessions new tab · C-x D switch daemon")
(define frame-tabs-more-title "every group (M-x groups)")

(frame-chrome-set! "echo-hints" (echo-hints-of echo-key-hints))
(frame-chrome-set! "mode-line-format" mode-line-format)
(frame-chrome-set! "workspace-help" workspace-bar-help)
(frame-chrome-set! "tabs-more-title" frame-tabs-more-title)

;; This daemon's logo. Several daemons run at once, and each saves its own
;; in its own custom.scm, so a tab, the frame header and the compos preset
;; say which daemon they belong to. /logo (Compos.Ui.Logo) draws what the
;; three chrome values say.
(define (logo-publish! spec)
  (let ((field (lambda (key)
                 (let ((m (and (pair? spec) (memq key spec))))
                   (if (and m (pair? (cdr m)) (string? (cadr m))) (cadr m) "")))))
    (frame-chrome-set! "logo-file" (if (and (string? spec) (not (string=? spec "")))
                                        (expand-file-name spec)
                                        ""))
    (frame-chrome-set! "logo-tint" (field 'tint))
    (frame-chrome-set! "logo-label" (field 'label))))

(defcustom 'compos-logo #f
  "This daemon's logo in the tab, the frame header and the compos preset: #f for the stock logo, the path of an image file, or (tint COLOR label TEXT) for the stock logo recoloured to COLOR with up to three letters of TEXT in a badge. Either of tint and label may be left out."
  'group 'appearance
  'set logo-publish!)

(logo-publish! compos-logo)

;; The menu titles at rest. Off, the bar keeps its SPC leader and shows the
;; titles when SPC arms it; the palette and the echo hints work either way.
;; On, the titles show as they always did.
(defcustom 'menubar-visible #f
  "Show the menu titles in the top bar at rest. SPC arms the bar and shows them either way."
  'group 'appearance
  'set (lambda (v) (frame-chrome-set! "menubar-visible" (if v "#t" "#f"))))

(frame-chrome-set! "menubar-visible" (if menubar-visible "#t" "#f"))

;; The frame's groups as tabs. Stock shows them only while a walk steps
;; through them; on, they stay, and a room is one click away.
(defcustom 'group-tabs-visible #t
  "Show the frame's groups as tabs in the top bar at all times, not only during a walk."
  'group 'appearance
  'set (lambda (v) (frame-chrome-set! "tabs-always" (if v "#t" "#f"))))

(frame-chrome-set! "tabs-always" (if group-tabs-visible "#t" "#f"))

(domain! 'unknown)
(effects! '(unknown))

;;; --- theme-monospace ----------------------------------------------------
;;; It lives here, not in priv/themes.scm: the kernel loads themes.scm before
;;; custom.scm, and a defcustom there stopped the boot.

(domain! 'faces)
(effects! '(write))

;; theme-monospace: any theme draws its sans and serif text in its mono
;; font. A stylesheet over the theme, so a theme switch keeps it and
;; turning it off needs no theme reload.
(define (theme-monospace--css on)
  (if on
      ":root:root { --sans-family: var(--mono-family); --serif-family: var(--mono-family); --font-sans: var(--font-mono); --font-serif: var(--font-mono); }"
      ""))

;; a rendered page draws in a frame of its own, where these variables do
;; not reach: theme-monospace-hook tells it (preview.scm)
(define (theme-monospace--refresh! on)
  (define-style! 'theme-monospace (theme-monospace--css on))
  (run-hook-with-args 'theme-monospace-hook on))

(defcustom 'theme-monospace #f
  "Draw all text in the theme's monospace font, whatever the theme."
  'group 'faces 'type 'boolean 'set theme-monospace--refresh!)

(theme-monospace--refresh! theme-monospace)

(define-command "toggle-theme-monospace" "Draw all text in the theme's monospace font, or stop"
  (lambda ()
    (customize-save! 'theme-monospace (not theme-monospace))
    (message (if theme-monospace "Monospace everywhere" "Theme fonts"))))

;; theme-follow-system: the browser tells the system's light or dark
;; appearance when it connects and when it changes, and the theme goes to
;; its canonical light or dark variant (theme-variant).
(define *system-dark* 'unknown)

(domain! 'faces)
(effects! '(write display))
(define (system-appearance! dark?)
  "the system appearance is dark (DARK? #t) or light; the theme follows when theme-follow-system is on"
  (set! *system-dark* (and dark? #t))
  (when theme-follow-system (theme-brightness! *system-dark*)))

(define (theme-follow-system--set! on)
  (when (and on (boolean? *system-dark*)) (theme-brightness! *system-dark*)))

(defcustom 'theme-follow-system #t
  "Use the system's light or dark appearance: the theme changes to its light or dark variant when the system does."
  'group 'faces 'type 'boolean 'set theme-follow-system--set!)

(effects! '(read))
(define (system-dark?)
  "#t when the system appearance is dark, #f when light, 'unknown before a browser tells it"
  *system-dark*)

;; effects stamps for the names declared above without one, so
;; eval-scheme-read takes or refuses them by what they do
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write display)))
  '(text-scale-apply! text-scale-reset-all! text-scale-sync!
    ui-scale-apply! frame-ui-scale-apply!))
