;;; themes.scm --- theming, all in userland Scheme.
;;;
;;; The core knows exactly one primitive: (set-face-attribute! face attr val ...).
;;; Everything else — the theme registry, define-theme, load-theme, the
;;; palettes — is Scheme. Faces map to CSS custom properties (--face-attr)
;;; consumed by the frontend.
;;;
;;; Semantic faces: default (bg fg) · window (bg) · modeline (bg fg)
;;;   modeline-active (bg fg) · cursor (bg) · region (bg) · accent (fg)
;;;   dim (fg) · select (bg)

;;; --- the face table ------------------------------------------------------
;;; Scheme owns what faces and stylesheets mean. A face is a name and a
;;; plist of attributes: a write merges attributes into the face, a clear
;;; forgets it, a theme replaces the faces it and the package defaults
;;; name, and a frame may wear a theme of its own. The editor keeps only
;;; the maps the page renders, and these functions set them: faces--put!
;;; for the global faces, frame-faces--set! and faces--put! with a frame
;;; for a frame's own theme, style--put! for a stylesheet.
;;;
;;; The page's maps are the table: faces--get and style--get read them
;;; back. A copy here would cost a write of the whole table on every face
;;; change, because a global's value is copied each time it is set.

;; a theme's face changes depend only on the theme, the theme it replaces
;; and the package defaults; defface! and define-theme move the version
(define *theme-faces-version* 0)
(define *theme-faces-cache* '())       ; (((NAME BASE VERSION) CHANGES) ...)

(define (face--name face) (if (symbol? face) (symbol->string face) face))
(define (face--key key) (if (string? key) (string->symbol key) key))

;; PLIST with symbol keys; a key with no value reads as #t
(define (face--norm plist)
  (cond ((null? plist) '())
        ((null? (cdr plist)) (list (face--key (car plist)) #t))
        (else (cons (face--key (car plist))
                    (cons (cadr plist) (face--norm (cddr plist)))))))

;; the attributes of OLD with KVS on top. OLD has symbol keys: the page's
;; map and a merge give them, and a theme spec goes through face--norm first
(define (face--merge old kvs)
  (let loop ((p kvs) (acc (or old '())))
    (cond ((null? p) acc)
          ((null? (cdr p)) (plist-put acc (face--key (car p)) #t))
          (else (loop (cddr p) (plist-put acc (face--key (car p)) (cadr p)))))))

;; the attributes face NAME wears now, or #f
(define (face--get name) (faces--get name))

;; CHANGES, ((NAME PLIST-or-#f) ...) oldest first, go onto each frame that
;; wears its own theme, and onto the page as one change
(define (faces--apply! changes)
  (if (pair? *frame-faces*) (frame-faces--follow! changes))
  (faces--put! changes))

(define (set-face-attribute! face &rest kvs)
  (let ((name (face--name face)))
    (faces--apply! (list (list name (face--merge (face--get name) kvs))))))

(define (face-clear! face)
  (let ((name (face--name face)))
    (if (face--get name) (faces--apply! (list (list name #f))))))

;; OPS: (clear FACE) forgets a face, (set FACE KEY VALUE ...) merges; each
;; op reads the faces as the ops before it left them
(define (face-batch! ops)
  (let loop ((ops ops) (changes '()))
    (if (null? ops)
        (if (pair? changes) (faces--apply! (reverse changes)))
        (let* ((op (car ops))
               (name (face--name (cadr op)))
               (seen (assoc name changes))
               (now (if seen (cadr seen) (face--get name))))
          (loop (cdr ops)
                (cons (list name (if (eq? (car op) 'clear) #f (face--merge now (cddr op))))
                      changes))))))

;; the value FACE sets for ATTR, or #f; a symbol reads as its name
(define (face-attribute face attr)
  (let* ((plist (face--get (face--name face)))
         (v (and plist (plist-get plist (face--key attr)))))
    (if (symbol? v) (symbol->string v) v)))

(define (face-list) (map car (faces--snapshot)))

(define (define-style! name css) (style--put! (face--name name) css))

(define (style-css name) (or (style--get (face--name name)) ""))

;; --- a frame's own faces ---
;; ((FRAME RULES) ...): the frames that wear their own theme. RULES is
;; ((NAME CLEARED? SET? PLIST) ...): what the frame's ops do to face NAME,
;; so a global change reaches the frame face by face.
(define *frame-faces* '())

(define (frame-faces--rules ops)
  (fold (lambda (acc op)
          (let* ((name (face--name (cadr op))) (r (assoc name acc)))
            (cons (if (eq? (car op) 'clear)
                      (list name #t #f '())
                      (list name (and r (cadr r)) #t
                            (face--merge (and r (list-ref r 3)) (cddr op))))
                  (if r (alist-delete acc name) acc))))
        '() ops))

;; the attributes the frame wears for a face whose global ones are GLOBAL
(define (frame-faces--value rule global)
  (cond ((not rule) global)
        ((cadr rule) (and (caddr rule) (list-ref rule 3)))
        (global (face--merge global (list-ref rule 3)))
        (else (list-ref rule 3))))

(define (frame-faces--full rules)
  (let ((live (faces--snapshot)))
    (append
      (map (lambda (e) (list (car e) (frame-faces--value (assoc (car e) rules) (cadr e)))) live)
      (fold (lambda (acc r)
              (if (assoc (car r) live) acc (cons (list (car r) (frame-faces--value r #f)) acc)))
            '() rules))))

(define (frame-faces--follow! changes)
  (for-each
    (lambda (entry)
      (let ((rules (cadr entry)))
        (faces--put! (map (lambda (c) (list (car c) (frame-faces--value (assoc (car c) rules) (cadr c))))
                          changes)
                     (car entry))))
    *frame-faces*))

;; FRAME wears face-batch! OPS over the global faces and the SKIN
;; stylesheet; OPS #f gives it the global faces again
(define (frame-faces-set! ops skin &optional frame)
  (let ((frame (or frame (selected-frame))))
    (set! *frame-faces* (alist-delete *frame-faces* frame))
    (if ops
        (let ((rules (frame-faces--rules ops)))
          (set! *frame-faces* (cons (list frame rules) *frame-faces*))
          (frame-faces--set! (frame-faces--full rules) skin frame))
        (frame-faces--set! #f #f frame))))

(define *themes* '())

;; A reload re-runs every define-theme in this file. Consing each time
;; listed "ascii" five times in the theme prompt, so a name already in the
;; registry is replaced where it stands and the order never moves.
(define (define-theme name faces)
  (set! *theme-faces-version* (+ *theme-faces-version* 1))
  (set! *themes*
        (if (assoc name *themes*)
            (map (lambda (t) (if (equal? (car t) name) (list name faces) t))
                 *themes*)
            (cons (list name faces) *themes*))))

;; a theme built on another (dup #33): BASE's faces, with OVERRIDES
;; replacing every face they name. The base must be defined first.
(define (define-theme-from name base overrides)
  (let* ((b (assoc base *themes*))
         (named (map car overrides))
         (kept (filter (lambda (f) (not (member (car f) named)))
                       (if b (car (cdr b)) '()))))
    (define-theme name (append overrides kept))))

;;; --- a theme's own stylesheet ------------------------------------------
;;; Faces carry colour. A skin carries everything a colour cannot say: a
;;; paper grain, an inverted status line, a phosphor glow. The theme owns
;;; it, so `define-style!` writes it under ONE name and a theme without a
;;; skin writes the empty string. The page then holds exactly one skin.

(define *theme-skins* '())              ; ((NAME CSS) ...)

(define (define-theme-skin! name css)
  (set! *theme-skins*
        (cons (list name css)
              (filter (lambda (s) (not (equal? (car s) name))) *theme-skins*)))
  ;; a reload that changes the skin of the theme on screen puts the new
  ;; skin on the page; at boot no theme is current yet
  (when (and (boundp '*current-theme*) (equal? name *current-theme*))
    (define-style! 'theme-skin css)))

;; the CSS NAME wears, or "" for a theme with no skin
(define (theme-skin name)
  (let ((s (assoc name *theme-skins*))) (if s (cadr s) "")))

(define (theme-names) (map car *themes*))

(define (theme-file) (string-append (compos-config-dir) "/theme.scm"))

;; the chosen theme survives daemon restarts as policy, not raw faces:
;; the NAME is written to <home>/theme.scm and re-derived at boot, so
;; theme edits in this file apply on restart instead of stale face values
(define (persist-theme! name)
  (write-file! (theme-file) (string-append "(load-theme \"" name "\")\n")))

;;; --- face defaults ------------------------------------------------------------
;;; A package declares the faces it draws with. The theme owns the color.
;;; `defface!` applies a default only when the current theme does not name
;;; the face, so a package load never overwrites the theme. A package
;;; reload re-runs its declarations; with plain `set-face-attribute!` at
;;; the top level, the package's light color replaced the dark theme's
;;; color every time.

(define *current-theme* #f)
(define *face-defaults* '())            ; ((FACE ATTR VALUE ...) ...)

(define (theme-faces name)
  (let ((t (assoc name *themes*))) (if t (cadr t) '())))

;; #f when no theme is loaded, or when the theme leaves this face alone
(define (theme-face-spec face)
  (assoc face (theme-faces (theme-current))))

;; the value a face wears now, theme first and the package default after,
;; which is the order defface! resolves them in. #f when neither names ATTR.
(define (face-color face attr)
  (let* ((spec (theme-face-spec face))
         (themed (and spec (plist-get (cdr spec) attr))))
    (or themed
        (let ((default (assoc face *face-defaults*)))
          (and default (plist-get (cdr default) attr))))))

(define (theme--hex-digit text at)
  (let ((digit (substring-bytes (string-downcase text) at (+ at 1))))
    (let loop ((digits (string-split "0123456789abcdef" "")) (value 0))
      (cond
        ((null? digits) #f)
        ((equal? (car digits) digit) value)
        (else (loop (cdr digits) (+ value 1)))))))

(define (theme--hex-byte text at)
  (let ((high (theme--hex-digit text at))
        (low (theme--hex-digit text (+ at 1))))
    (and high low (+ (* high 16) low))))

;; Apps cannot read the editor's CSS variables across their origin boundary.
;; Give them the theme's appearance without naming specific palettes.
(define (theme-dark?)
  (let* ((spec (theme-face-spec 'default))
         (background (and spec (plist-get (cdr spec) 'bg))))
    (and (string? background)
         (re-match "^#[0-9A-Fa-f]{6}$" background)
         (let ((red (theme--hex-byte background 1))
               (green (theme--hex-byte background 3))
               (blue (theme--hex-byte background 5)))
           (< (+ (* red 299) (* green 587) (* blue 114)) 128000)))))

;; the keys of a plist (K V K V ...)
(define (theme--plist-keys plist)
  (if (or (null? plist) (null? (cdr plist)))
      '()
      (cons (car plist) (theme--plist-keys (cddr plist)))))

;; the pairs of PLIST whose key is not in KEYS
(define (theme--plist-without plist keys)
  (if (or (null? plist) (null? (cdr plist)))
      '()
      (let ((rest (theme--plist-without (cddr plist) keys)))
        (if (member (car plist) keys)
            rest
            (cons (car plist) (cons (cadr plist) rest))))))

;; A default applies attribute by attribute, as in Emacs: the theme sets
;; the colour of ts-keyword and the package sets its weight, and both
;; hold. Only an attribute the theme names for this face is skipped.
(define (defface! face &rest attrs)
  (set! *theme-faces-version* (+ *theme-faces-version* 1))
  (set! *face-defaults*
        (cons (cons face attrs)
              (filter (lambda (d) (not (equal? (car d) face))) *face-defaults*)))
  (let* ((spec (theme-face-spec face))
         (named (if spec (theme--plist-keys (cdr spec)) '()))
         (free (theme--plist-without attrs named)))
    (if (null? free)
        #f
        (apply set-face-attribute! (cons face free)))))

;; the members of A, then the members of B that are not in A
(define (theme--union a b)
  (append a (filter (lambda (x) (not (member x a))) b)))

;; put NAME's faces on screen, and nothing else: no file, no message. The
;; theme prompt previews through this as the highlight moves. -> #t, or
;; #f for a name that is no theme
(define (theme--ops t base)
  ;; the face-batch! that takes the faces from BASE's to theme T's
  (append
    (map (lambda (f) (list 'clear f))
         (theme--union (map car *face-defaults*)
                       (theme--union (map car (theme-faces base))
                                     (map car (cadr t)))))
    (map (lambda (d) (cons 'set d)) *face-defaults*)
    (map (lambda (spec) (cons 'set spec)) (cadr t))))

;; theme T over BASE as one change: the faces face-batch! of theme--ops
;; leaves, without an op at a time. Every face the defaults, BASE or T
;; name starts empty, the defaults go on, then T on top.
(define (theme--face-changes t base)
  (let* ((fresh (fold (lambda (acc spec)
                        (let* ((name (face--name (car spec))) (had (assoc name acc)))
                          (cons (list name (if had (face--merge (face--norm (cadr had)) (cdr spec)) (cdr spec)))
                                acc)))
                      '() (append *face-defaults* (cadr t))))
         (gone (fold (lambda (acc spec)
                       (let ((name (face--name (car spec))))
                         (if (or (assoc name fresh) (assoc name acc)) acc (cons (list name #f) acc))))
                     '() (theme-faces base))))
    (append gone (reverse fresh))))

(define (theme--faces! t base)
  (let* ((key (list (car t) base *theme-faces-version*))
         (hit (assoc key *theme-faces-cache*))
         (changes (if hit (cadr hit) (theme--face-changes t base))))
    (if (not hit)
        (set! *theme-faces-cache*
              (cons (list key changes)
                    (let keep ((rest *theme-faces-cache*) (n 1))
                      (if (or (null? rest) (>= n 16)) '()
                          (cons (car rest) (keep (cdr rest) (+ n 1))))))))
    (faces--apply! changes)))

(define (theme-apply! name)
  (let ((t (assoc name *themes*)))
    (and t
         (begin
           ;; a face starts empty: an attribute the last theme set and this
           ;; one does not must not survive. set-face-attribute! merges, so
           ;; every face either theme or a default names is cleared first,
           ;; then the package defaults apply, then the theme on top.
           ;;
           ;; The three passes go to the editor as ONE change (theme--faces!).
           ;; Hundreds of single writes each rendered the page, and a
           ;; render between the clear and the defaults showed a default
           ;; face with no size and a 'ui face with no zoom: every window
           ;; reflowed and its scroll moved.
           (theme--faces! t *current-theme*)
           (set! *current-theme* name)
           ;; the skin goes on after the faces, always under one name, so
           ;; the theme you leave takes its stylesheet with it
           (define-style! 'theme-skin (theme-skin name))
           (run-hooks 'theme-change-hook)
           #t))))

;; --- a frame's own theme -------------------------------------------------
;; An isolated frame wears its own theme. Its faces are ops over the
;; global faces: frame-faces-set! makes the frame's face map from them,
;; and a later global change reaches it face by face, so the other
;; frames keep the global theme. The name is a frame local, so it survives
;; with the desktop and goes back on when a client attaches.

(define *theme-frame* #f)  ; the frame a render path colours, else the selected one

(define (frame-theme &optional frame)
  ;; the theme FRAME wears on its own, or #f when it wears the global one.
  ;; themes.scm loads before window.scm defines frame locals, and a face
  ;; read at load comes here: until then, every frame wears the global theme.
  ;; Only an isolated frame wears its own: a stale pin must not hide load-theme.
  (let ((name (and (theme--isolated? frame)
                   (frame-local-in (or frame (selected-frame)) 'theme))))
    (and name (assoc name *themes*) name)))

(define (theme-current)
  ;; the theme on screen in the frame being coloured
  (or (frame-theme (or *theme-frame* (selected-frame))) *current-theme*))

(define (with-theme-frame frame thunk)
  ;; THUNK reads faces as FRAME wears them
  (let ((before *theme-frame*))
    (set! *theme-frame* frame)
    (let ((value (thunk)))
      (set! *theme-frame* before)
      value)))

(define (frame-ui-zoom &optional frame)
  ;; the 'ui zoom FRAME keeps on its own (a factor string), or #f when it
  ;; follows the global ui-scale. appearance.scm sets it: frame-ui-scale-apply!
  (and (boundp 'frame-local-in)
       (frame-local-in (or frame (selected-frame)) 'ui-zoom)))

(define (frame-theme--push! frame)
  ;; FRAME's own faces: its theme, then its own 'ui zoom over it
  (let* ((name (frame-theme frame))
         (zoom (frame-ui-zoom frame))
         (ops (append (if name (theme--ops (assoc name *themes*) *current-theme*) '())
                      (if zoom (list (list 'set 'ui 'zoom zoom)) '()))))
    (if (pair? ops)
        (frame-faces-set! ops (and name (theme-skin name)) frame)
        (frame-faces-set! #f #f frame))))

(define (frame-theme-apply! name &optional frame)
  ;; FRAME wears NAME on its own; NAME #f gives it the global theme again
  (let ((frame (or frame (selected-frame))))
    (and (or (not name) (assoc name *themes*))
         (begin
           (set-frame-local-in! frame 'theme name)
           (desktop-dirty!)
           (frame-theme--push! frame)
           (run-hooks 'theme-change-hook)
           #t))))

(define (frame-themes-refresh!)
  ;; the global faces moved: each frame theme is replayed over the new ones,
  ;; and a frame that is gone stops following them
  (let ((frames (frame-list)))
    (set! *frame-faces* (filter (lambda (e) (member (car e) frames)) *frame-faces*))
    (for-each (lambda (frame) (when (or (frame-theme frame) (frame-ui-zoom frame))
                                (frame-theme--push! frame)))
              frames)))

(define (frame-theme-attach!)
  (when (or (frame-theme) (frame-ui-zoom)) (frame-theme--push! (selected-frame))))

(add-hook! 'theme-change-hook 'frame-themes-refresh!)

(add-hook! 'frame-attach-hook 'frame-theme-attach!)

(define (theme--isolated? &optional frame)
  ;; FRAME wears its own theme. The boot load of theme.scm runs before
  ;; window.scm defines frame locals: then no frame is isolated.
  (and (boundp 'frame-local-in)
       (frame-local-in (or frame (selected-frame)) 'isolated)))

(define (theme--put! name frame)
  ;; an isolated frame takes the theme alone; any other frame takes it globally
  (if (theme--isolated? frame)
      (frame-theme-apply! name frame)
      (theme-apply! name)))

(define (load-theme name)
  (if (theme--isolated?)
      (if (frame-theme-apply! name)
          (message (string-append "Loaded theme " name " in this frame"))
          (message (string-append "No such theme: " name)))
      (load-theme--global name)))

(define (load-theme--global name)
  (if (theme-apply! name)
      (begin
        (persist-theme! name)
        (message (string-append "Loaded theme " name)))
      (message (string-append "No such theme: " name))))

;;; --- palettes ---------------------------------------------------------------

(define-theme "paper"                ; the design default (light) — restorable
  (list
    ;; every theme must set the ts-* faces: load-theme only writes the
    ;; faces a theme names, so a theme without them keeps the previous
    ;; theme's syntax colors on screen
    (list 'ts-keyword 'fg "#26356b")
    (list 'ts-function 'fg "#1b1a17")
    (list 'ts-string 'fg "#3d6b4f")
    (list 'ts-comment 'fg "#8a857a")
    (list 'ts-number 'fg "#7a5a1a")
    (list 'ts-constant 'fg "#7a5a1a")
    (list 'ts-type 'fg "#7a5a1a")
    (list 'ts-module 'fg "#7a5a1a")
    (list 'ts-operator 'fg "#57534a")
    (list 'ts-punctuation 'fg "#57534a")
    (list 'ts-tag 'fg "#26356b")
    (list 'ts-attribute 'fg "#7a5a1a")
    (list 'ts-variable 'fg "#3b3a35")
    (list 'ts-property 'fg "#57534a")
    (list 'ts-escape 'fg "#7a5a1a")
    (list 'default 'bg "#e6e0d2" 'fg "#1b1a17")
    (list 'window 'bg "#fdfcf8")
    (list 'paper 'bg "#efeadf")
    (list 'body 'fg "#3f3b33")
    (list 'border-soft 'bg "#e2dbc9")
    (list 'window-inactive 'bg "#f4f0e6")
    (list 'modeline 'bg "#eae5da" 'fg "#57534a")
    (list 'modeline-active 'bg "#e7e9f1" 'fg "#1b1a17")
    (list 'cursor 'bg "#26356b")
    (list 'region 'bg "#e7e9f1")
    (list 'accent 'fg "#26356b")
    (list 'link 'fg "#26356b" 'decoration "underline")
    (list 'llm-response 'fg "#26356b" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#7a5a1a" 'style "italic")
    (list 'diff-block-source 'fg "#8a857a" 'style "italic")
    (list 'dim 'fg "#8a857a")
    (list 'select 'bg "#e7e9f1")
    (list 'hl-line 'bg "#f5f1e6")
    (list 'linenum 'fg "#b3ac9c")
    (list 'border 'bg "#cbc4b1")
    (list 'warn 'fg "#7a5a1a")
    ;; the list faces: a column label and a rule are fainter than
    ;; `dim`, and a list says good and bad in one word
    (list 'faint 'fg "#b3ac9c")
    (list 'ok 'fg "#2e6b45")
    (list 'alert 'fg "#a83a2b")
    (list 'org-level-1 'fg "#26356b" 'weight "700")
    (list 'org-level-2 'fg "#7a5a1a" 'weight "600")
    (list 'org-level-3 'fg "#3d6b4f" 'weight "600")
    (list 'org-level-4 'fg "#6b3d5b" 'weight "600")
    ;; the group scale: six colours a group is allotted by slot, told
    ;; apart at a glance and readable against this theme's background
    (list 'group-color-1 'fg "#a4402f")
    (list 'group-color-2 'fg "#26356b")
    (list 'group-color-3 'fg "#3d6b4f")
    (list 'group-color-4 'fg "#6b3d5b")
    (list 'group-color-5 'fg "#7a5a1a")
    (list 'group-color-6 'fg "#1f5f5c")
    (list 'org-todo 'fg "#a03020" 'weight "700")
    (list 'org-done 'fg "#3d6b4f" 'decoration "line-through")
    (list 'org-priority 'fg "#7a5a1a" 'weight "600")
    (list 'org-date 'fg "#26356b" 'style "italic")
    (list 'org-tag 'fg "#8a857a")
    (list 'org-checkbox 'fg "#26356b" 'weight "600")
    (list 'org-cookie 'fg "#7a5a1a")
    (list 'org-meta 'fg "#8a857a")
    (list 'fold-marker 'fg "#8a857a")
    ;; the mail faces: the index columns and the show-view header
    (list 'nm-date 'fg "#676257")
    (list 'nm-author 'fg "#515c86" 'weight "400" 'style "italic")
    (list 'nm-tags 'fg "#64603a")
    (list 'nm-subject 'fg "#4a4741")
    (list 'nm-marked 'fg "#a03020")
    (list 'nm-hdr 'fg "#26356b")
    (list 'nm-sep 'fg "#9a9a72")
    ;; window chrome: gap between panels, rounded cards, soft shadow
    (list 'diff-file 'fg "#26356b" 'weight "600")
    (list 'diff-hunk 'fg "#7a5a1a")
    (list 'diff-add 'fg "#20502f" 'bg "rgba(61, 107, 79, 0.13)")
    (list 'diff-del 'fg "#7d2418" 'bg "rgba(160, 48, 32, 0.11)")
    (list 'diff-add-word 'bg "rgba(61, 107, 79, 0.30)")
    (list 'diff-del-word 'bg "rgba(160, 48, 32, 0.26)")
    (list 'code-scope 'bg "rgba(38, 53, 107, 0.07)")
    ;; shadow lifts the current pane; shadow-deep is the floating one, a
    ;; window that can move (the design's shadow-modal)
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #cbc4b1"
          'shadow "0 14px 40px rgba(27, 26, 23, 0.13)"
          'shadow-deep "0 22px 60px rgba(27, 26, 23, 0.13)")))

(define-theme "paper-night"          ; the design's warm dark
  (list
    (list 'ts-keyword 'fg "#9fb0ea")
    (list 'ts-function 'fg "#efe9dc")
    (list 'ts-string 'fg "#79bd93")
    (list 'ts-comment 'fg "#a79d8c")
    (list 'ts-number 'fg "#d5ac66")
    (list 'ts-constant 'fg "#d5ac66")
    (list 'ts-type 'fg "#d5ac66")
    (list 'ts-module 'fg "#d5ac66")
    (list 'ts-operator 'fg "#9a9182")
    (list 'ts-punctuation 'fg "#9a9182")
    (list 'ts-tag 'fg "#9fb0ea")
    (list 'ts-attribute 'fg "#d5ac66")
    (list 'ts-variable 'fg "#d8d0c0")
    (list 'ts-property 'fg "#c2b8a3")
    (list 'ts-escape 'fg "#d5ac66")
    ;; the grounds are the design's own: canvas, paper, paper-soft (a
    ;; raised popup), paper-dim (a sunken bar), hl (the selected row)
    (list 'default 'bg "#080807" 'fg "#efe9dc")
    (list 'window 'bg "#23201a")
    (list 'paper 'bg "#1c1a15")
    (list 'body 'fg "#d6cfc0")
    (list 'border-soft 'bg "#37312a")
    (list 'window-inactive 'bg "#1a1813")
    (list 'modeline 'bg "#1c1a15" 'fg "#b3aa99")
    (list 'modeline-active 'bg "#282f4a" 'fg "#efe9dc")
    (list 'cursor 'bg "#9fb0ea")
    (list 'region 'bg "#445281")
    (list 'accent 'fg "#9fb0ea")
    (list 'link 'fg "#9fb0ea" 'decoration "underline")
    (list 'llm-response 'fg "#9fb0ea" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#d5ac66" 'style "italic")
    (list 'diff-block-source 'fg "#a79d8c" 'style "italic")
    (list 'dim 'fg "#a79d8c")
    (list 'select 'bg "#282f4a")
    (list 'hl-line 'bg "#2a251a")
    (list 'linenum 'fg "#4a443a")
    (list 'border 'bg "#4a4238")
    (list 'warn 'fg "#d5ac66")
    ;; the list faces: a column label and a rule are fainter than
    ;; `dim`, and a list says good and bad in one word
    (list 'faint 'fg "#8d8474")
    (list 'ok 'fg "#79bd93")
    (list 'alert 'fg "#e08d78")
    (list 'org-level-1 'fg "#9fb0ea" 'weight "700")
    (list 'org-level-2 'fg "#d5ac66" 'weight "600")
    (list 'org-level-3 'fg "#79bd93" 'weight "600")
    (list 'org-level-4 'fg "#c99ac2" 'weight "600")
    ;; the group scale: six colours a group is allotted by slot, told
    ;; apart at a glance and readable against this theme's background
    (list 'group-color-1 'fg "#e08d78")
    (list 'group-color-2 'fg "#9fb0ea")
    (list 'group-color-3 'fg "#79bd93")
    (list 'group-color-4 'fg "#c99ac2")
    (list 'group-color-5 'fg "#d5ac66")
    (list 'group-color-6 'fg "#7cc3bd")
    (list 'org-todo 'fg "#e0705a" 'weight "700")
    (list 'org-done 'fg "#79bd93" 'decoration "line-through")
    (list 'org-priority 'fg "#d5ac66" 'weight "600")
    (list 'org-date 'fg "#9fb0ea" 'style "italic")
    (list 'org-tag 'fg "#a79d8c")
    (list 'org-checkbox 'fg "#9fb0ea" 'weight "600")
    (list 'org-cookie 'fg "#d5ac66")
    (list 'org-meta 'fg "#a79d8c")
    (list 'fold-marker 'fg "#a79d8c")
    ;; the mail faces: the index columns and the show-view header
    (list 'nm-date 'fg "#a79d8c")
    (list 'nm-author 'fg "#9fb0ea")
    (list 'nm-tags 'fg "#9a9182")
    (list 'nm-marked 'fg "#e08d78")
    (list 'nm-hdr 'fg "#9fb0ea")
    (list 'nm-sep 'fg "#9a9182")
    (list 'diff-file 'fg "#9fb0ea" 'weight "600")
    (list 'diff-hunk 'fg "#d5ac66")
    (list 'diff-add 'fg "#9fd8b0" 'bg "rgba(121, 189, 147, 0.13)")
    (list 'diff-del 'fg "#eb9282" 'bg "rgba(224, 112, 90, 0.13)")
    (list 'diff-add-word 'bg "rgba(121, 189, 147, 0.32)")
    (list 'diff-del-word 'bg "rgba(224, 112, 90, 0.30)")
    (list 'code-scope 'bg "rgba(213, 172, 102, 0.10)")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #4a4238"
          'shadow "0 14px 40px rgba(0, 0, 0, 0.7)"
          'shadow-deep "0 22px 60px rgba(0, 0, 0, 0.7)")))

;; tokyo-night's base: the old compos-dark, which the block below extends
(define-theme "tokyo-night"
  (list
    (list 'ts-keyword 'fg "#7aa2f7")
    (list 'ts-function 'fg "#d6d8de")
    (list 'ts-string 'fg "#9ece6a")
    (list 'ts-comment 'fg "#8b8fa3")
    (list 'ts-number 'fg "#e0af68")
    (list 'ts-constant 'fg "#e0af68")
    (list 'ts-type 'fg "#2ac3de")
    (list 'ts-module 'fg "#2ac3de")
    (list 'ts-operator 'fg "#8b8fa3")
    (list 'ts-punctuation 'fg "#8b8fa3")
    (list 'ts-tag 'fg "#7aa2f7")
    (list 'ts-attribute 'fg "#e0af68")
    (list 'ts-variable 'fg "#c8ccd4")
    (list 'ts-property 'fg "#a9b1d6")
    (list 'ts-escape 'fg "#e0af68")
    (list 'default 'bg "#1e1f22" 'fg "#d6d8de")
    ;; headings: every theme names them, as it names the ts-* faces
    (list 'org-level-1 'fg "#7aa2f7" 'weight "700")
    (list 'org-level-2 'fg "#e0af68" 'weight "600")
    (list 'org-level-3 'fg "#9ece6a" 'weight "600")
    (list 'org-level-4 'fg "#bb9af7" 'weight "600")
    (list 'window 'bg "#23242a")
    ;; the group scale: six colours a group is allotted by slot, told
    ;; apart at a glance and readable against this theme's background
    (list 'group-color-1 'fg "#f7768e")
    (list 'group-color-2 'fg "#7aa2f7")
    (list 'group-color-3 'fg "#9ece6a")
    (list 'group-color-4 'fg "#bb9af7")
    (list 'group-color-5 'fg "#e0af68")
    (list 'group-color-6 'fg "#7dcfff")
    (list 'window-inactive 'bg "#1e1f22")
    (list 'modeline 'bg "#2f3140" 'fg "#8b8fa3")
    (list 'modeline-active 'bg "#3b4261" 'fg "#d6d8de")
    (list 'cursor 'bg "#c0caf5")
    (list 'region 'bg "#3f5488")
    (list 'accent 'fg "#7aa2f7")
    (list 'link 'fg "#7aa2f7" 'decoration "underline")
    (list 'llm-response 'fg "#7aa2f7" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#e0af68" 'style "italic")
    (list 'diff-block-source 'fg "#8b8fa3" 'style "italic")
    (list 'dim 'fg "#8b8fa3")
    (list 'select 'bg "#3a4c7a")
    (list 'hl-line 'bg "#454754")
    (list 'linenum 'fg "#4a4d59")
    (list 'border 'bg "#15161a")
    (list 'warn 'fg "#e0af68")
    ;; the list faces: a column label and a rule are fainter than
    ;; `dim`, and a list says good and bad in one word. Faint is still
    ;; text: the line-number grey is a mark, not a word.
    (list 'faint 'fg "#6f7387")
    (list 'ok 'fg "#9ece6a")
    (list 'alert 'fg "#f7768e")
    ;; the mail faces: the index columns and the show-view header
    (list 'nm-date 'fg "#8b8fa3")
    (list 'nm-author 'fg "#7aa2f7")
    (list 'nm-tags 'fg "#8b8fa3")
    (list 'nm-marked 'fg "#f7768e")
    (list 'nm-hdr 'fg "#7aa2f7")
    (list 'nm-sep 'fg "#8b8fa3")
    (list 'diff-file 'fg "#7aa2f7" 'weight "600")
    (list 'diff-hunk 'fg "#e0af68")
    (list 'diff-add 'fg "#9ece6a" 'bg "rgba(158, 206, 106, 0.13)")
    (list 'diff-del 'fg "#f7768e" 'bg "rgba(247, 118, 142, 0.13)")
    (list 'diff-add-word 'bg "rgba(158, 206, 106, 0.30)")
    (list 'diff-del-word 'bg "rgba(247, 118, 142, 0.28)")
    (list 'code-scope 'bg "rgba(122, 162, 247, 0.10)")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #15161a"
          'shadow "0 2px 14px rgba(0, 0, 0, 0.4)")))

(define-theme "catppuccin-mocha"
  (list
    (list 'ts-keyword 'fg "#cba6f7")
    (list 'ts-function 'fg "#89b4fa")
    (list 'ts-string 'fg "#a6e3a1")
    (list 'ts-comment 'fg "#6c7086")
    (list 'ts-number 'fg "#fab387")
    (list 'ts-constant 'fg "#fab387")
    (list 'ts-type 'fg "#f9e2af")
    (list 'ts-module 'fg "#f9e2af")
    (list 'ts-operator 'fg "#89dceb")
    (list 'ts-punctuation 'fg "#9399b2")
    (list 'ts-tag 'fg "#89b4fa")
    (list 'ts-attribute 'fg "#f9e2af")
    (list 'ts-variable 'fg "#cdd6f4")
    (list 'ts-property 'fg "#b4befe")
    (list 'ts-escape 'fg "#f2cdcd")
    (list 'default 'bg "#1e1e2e" 'fg "#cdd6f4")
    (list 'org-level-1 'fg "#89b4fa" 'weight "700")
    (list 'org-level-2 'fg "#fab387" 'weight "600")
    (list 'org-level-3 'fg "#a6e3a1" 'weight "600")
    (list 'org-level-4 'fg "#cba6f7" 'weight "600")
    ;; the group scale: six colours a group is allotted by slot, told
    ;; apart at a glance and readable against this theme's background
    (list 'group-color-1 'fg "#f38ba8")
    (list 'group-color-2 'fg "#89b4fa")
    (list 'group-color-3 'fg "#a6e3a1")
    (list 'group-color-4 'fg "#cba6f7")
    (list 'group-color-5 'fg "#fab387")
    (list 'group-color-6 'fg "#94e2d5")
    (list 'window 'bg "#181825")
    (list 'window-inactive 'bg "#11111b")
    (list 'modeline 'bg "#313244" 'fg "#a6adc8")
    (list 'modeline-active 'bg "#45475a" 'fg "#cdd6f4")
    (list 'cursor 'bg "#f5e0dc")
    (list 'region 'bg "#4d5c9b")
    (list 'accent 'fg "#cba6f7")
    (list 'link 'fg "#89b4fa" 'decoration "underline")
    (list 'llm-response 'fg "#cba6f7" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#fab387" 'style "italic")
    (list 'diff-block-source 'fg "#6c7086" 'style "italic")
    (list 'dim 'fg "#6c7086")
    (list 'select 'bg "#3e4a7d")
    (list 'hl-line 'bg "#3b3d52")
    (list 'linenum 'fg "#45475a")
    (list 'border 'bg "#11111b")
    (list 'warn 'fg "#fab387")
    ;; the list faces: a column label and a rule are fainter than
    ;; `dim`, and a list says good and bad in one word
    (list 'faint 'fg "#7f849c")
    (list 'ok 'fg "#a6e3a1")
    (list 'alert 'fg "#f38ba8")
    ;; the mail faces: the index columns and the show-view header
    (list 'nm-date 'fg "#7f849c")
    (list 'nm-author 'fg "#89b4fa")
    (list 'nm-tags 'fg "#9399b2")
    (list 'nm-marked 'fg "#f38ba8")
    (list 'nm-hdr 'fg "#89b4fa")
    (list 'nm-sep 'fg "#9399b2")
    (list 'diff-file 'fg "#89b4fa" 'weight "600")
    (list 'diff-hunk 'fg "#fab387")
    (list 'diff-add 'fg "#a6e3a1" 'bg "rgba(166, 227, 161, 0.13)")
    (list 'diff-del 'fg "#f38ba8" 'bg "rgba(243, 139, 168, 0.13)")
    (list 'diff-add-word 'bg "rgba(166, 227, 161, 0.30)")
    (list 'diff-del-word 'bg "rgba(243, 139, 168, 0.28)")
    (list 'code-scope 'bg "rgba(137, 180, 250, 0.10)")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #11111b"
          'shadow "0 2px 14px rgba(0, 0, 0, 0.4)")))

;; built on the old compos-dark: it inherits the strings, types, cursor, warn and
;; diff faces and overrides the rest of the palette
(define-theme-from "tokyo-night" "tokyo-night"
  (list
    (list 'ts-keyword 'fg "#bb9af7")
    (list 'ts-function 'fg "#7aa2f7")
    (list 'ts-comment 'fg "#565f89")
    (list 'ts-number 'fg "#ff9e64")
    (list 'ts-constant 'fg "#ff9e64")
    (list 'ts-operator 'fg "#89ddff")
    (list 'ts-punctuation 'fg "#565f89")
    (list 'ts-tag 'fg "#f7768e")
    (list 'default 'bg "#1a1b26" 'fg "#c0caf5")
    (list 'org-level-1 'fg "#7aa2f7" 'weight "700")
    (list 'org-level-2 'fg "#ff9e64" 'weight "600")
    (list 'org-level-3 'fg "#9ece6a" 'weight "600")
    (list 'org-level-4 'fg "#bb9af7" 'weight "600")
    (list 'window 'bg "#16161e")
    (list 'window-inactive 'bg "#1a1b26")
    (list 'modeline 'bg "#24283b" 'fg "#565f89")
    (list 'modeline-active 'bg "#414868" 'fg "#c0caf5")
    (list 'region 'bg "#3d59a1")
    (list 'dim 'fg "#565f89")
    (list 'select 'bg "#3f4a78")
    (list 'hl-line 'bg "#333854")
    (list 'linenum 'fg "#3b4261")
    (list 'border 'bg "#101014")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #101014"
          'shadow "0 2px 14px rgba(0, 0, 0, 0.4)")))

;;; --- compos: the logo's inks ------------------------------------------------
;; compos and compos-dark: the logo's inks. Cyan, magenta and yellow are
;; the highlights; the colours where two inks overlap (navy, red, green)
;; carry the text that must stay readable.
(define-theme-from "compos" "paper"
  (list
    (list 'ts-keyword 'fg "#c8106c")
    (list 'ts-function 'fg "#00708f")
    (list 'ts-string 'fg "#2f7d32")
    (list 'ts-comment 'fg "#8a857a")
    (list 'ts-number 'fg "#c62a1c")
    (list 'ts-constant 'fg "#c62a1c")
    (list 'ts-type 'fg "#283593")
    (list 'ts-module 'fg "#283593")
    (list 'ts-operator 'fg "#57534a")
    (list 'ts-punctuation 'fg "#57534a")
    (list 'ts-tag 'fg "#c8106c")
    (list 'ts-attribute 'fg "#00708f")
    (list 'ts-variable 'fg "#3b3a35")
    (list 'ts-property 'fg "#57534a")
    (list 'ts-escape 'fg "#c62a1c")
    (list 'default 'bg "#e9e4d8" 'fg "#1b1a17")
    (list 'window 'bg "#fbf9f4")
    (list 'paper 'bg "#f1ece1")
    (list 'window-inactive 'bg "#f5f1e8")
    (list 'modeline 'bg "#ebe6db" 'fg "#57534a")
    (list 'modeline-active 'bg "#cdeef7" 'fg "#1b1a17")
    (list 'cursor 'bg "#00a3cc")
    (list 'region 'bg "#fbe38a")
    (list 'select 'bg "#d2eef7")
    (list 'hl-line 'bg "#ede4c8")
    (list 'accent 'fg "#00708f")
    (list 'link 'fg "#00708f" 'decoration "underline")
    (list 'agent-you 'bg "#fff0b0" 'fg "#c8106c")
    (list 'llm-response 'fg "#283593" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#c8106c" 'style "italic")
    (list 'warn 'fg "#9a7400")
    (list 'ok 'fg "#2f7d32")
    (list 'alert 'fg "#c62a1c")
    (list 'org-level-1 'fg "#c8106c" 'weight "700")
    (list 'org-level-2 'fg "#00708f" 'weight "600")
    (list 'org-level-3 'fg "#283593" 'weight "600")
    (list 'org-level-4 'fg "#c62a1c" 'weight "600")
    (list 'group-color-1 'fg "#e0147a")
    (list 'group-color-2 'fg "#00708f")
    (list 'group-color-3 'fg "#9a7400")
    (list 'group-color-4 'fg "#283593")
    (list 'group-color-5 'fg "#c62a1c")
    (list 'group-color-6 'fg "#2f7d32")
    (list 'org-todo 'fg "#e0147a" 'weight "700")
    (list 'org-done 'fg "#2f7d32" 'decoration "line-through")
    (list 'org-date 'fg "#00708f" 'style "italic")
    (list 'org-checkbox 'fg "#c8106c" 'weight "600")
    (list 'nm-author 'fg "#283593" 'weight "400" 'style "italic")
    (list 'nm-marked 'fg "#e0147a")
    (list 'nm-hdr 'fg "#c8106c")
    (list 'diff-file 'fg "#c8106c" 'weight "600")
    (list 'diff-hunk 'fg "#00708f")
    (list 'diff-add 'fg "#1f5a22" 'bg "rgba(47, 125, 50, 0.13)")
    (list 'diff-del 'fg "#8f0d4d" 'bg "rgba(224, 20, 122, 0.11)")
    (list 'diff-add-word 'bg "rgba(47, 125, 50, 0.30)")
    (list 'diff-del-word 'bg "rgba(224, 20, 122, 0.26)")
    (list 'code-scope 'bg "rgba(0, 163, 204, 0.07)")))

(define-theme-from "compos-dark" "paper-night"
  (list
    (list 'ts-keyword 'fg "#ff4fa3")
    (list 'ts-function 'fg "#3cc6ea")
    (list 'ts-string 'fg "#f7c600")
    (list 'ts-comment 'fg "#8a8795")
    (list 'ts-number 'fg "#ff7059")
    (list 'ts-constant 'fg "#ff7059")
    (list 'ts-type 'fg "#8f9bff")
    (list 'ts-module 'fg "#8f9bff")
    (list 'ts-operator 'fg "#a7a3b0")
    (list 'ts-punctuation 'fg "#8a8795")
    (list 'ts-tag 'fg "#ff4fa3")
    (list 'ts-attribute 'fg "#3cc6ea")
    (list 'ts-variable 'fg "#e4e0d8")
    (list 'ts-property 'fg "#c9c5cf")
    (list 'ts-escape 'fg "#ff7059")
    (list 'default 'bg "#0c0c10" 'fg "#f1ede4")
    (list 'window 'bg "#16161c")
    (list 'paper 'bg "#121217")
    (list 'body 'fg "#dcd8cf")
    (list 'border-soft 'bg "#2c2b35")
    (list 'window-inactive 'bg "#121217")
    (list 'modeline 'bg "#121217" 'fg "#a7a3b0")
    (list 'modeline-active 'bg "#0d4f63" 'fg "#f1ede4")
    (list 'cursor 'bg "#3cc6ea")
    (list 'region 'bg "#4a3d00")
    (list 'select 'bg "#3a1630")
    (list 'hl-line 'bg "#2d2c3c")
    (list 'linenum 'fg "#46444f")
    (list 'border 'bg "#2c2b35")
    (list 'accent 'fg "#3cc6ea")
    (list 'link 'fg "#3cc6ea" 'decoration "underline")
    (list 'agent-you 'bg "#3a3208" 'fg "#ff4fa3")
    (list 'llm-response 'fg "#8f9bff" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#ff4fa3" 'style "italic")
    (list 'diff-block-source 'fg "#8a8795" 'style "italic")
    (list 'dim 'fg "#8a8795")
    (list 'faint 'fg "#6c6977")
    (list 'warn 'fg "#f7c600")
    (list 'ok 'fg "#5ccb6a")
    (list 'alert 'fg "#ff7059")
    (list 'org-level-1 'fg "#ff4fa3" 'weight "700")
    (list 'org-level-2 'fg "#3cc6ea" 'weight "600")
    (list 'org-level-3 'fg "#f7c600" 'weight "600")
    (list 'org-level-4 'fg "#8f9bff" 'weight "600")
    (list 'group-color-1 'fg "#ff4fa3")
    (list 'group-color-2 'fg "#3cc6ea")
    (list 'group-color-3 'fg "#f7c600")
    (list 'group-color-4 'fg "#8f9bff")
    (list 'group-color-5 'fg "#ff7059")
    (list 'group-color-6 'fg "#5ccb6a")
    (list 'org-todo 'fg "#ff4fa3" 'weight "700")
    (list 'org-done 'fg "#5ccb6a" 'decoration "line-through")
    (list 'org-priority 'fg "#f7c600" 'weight "600")
    (list 'org-date 'fg "#3cc6ea" 'style "italic")
    (list 'org-tag 'fg "#8a8795")
    (list 'org-checkbox 'fg "#ff4fa3" 'weight "600")
    (list 'org-cookie 'fg "#f7c600")
    (list 'org-meta 'fg "#8a8795")
    (list 'fold-marker 'fg "#8a8795")
    (list 'nm-date 'fg "#8a8795")
    (list 'nm-author 'fg "#3cc6ea")
    (list 'nm-tags 'fg "#a7a3b0")
    (list 'nm-marked 'fg "#ff4fa3")
    (list 'nm-hdr 'fg "#ff4fa3")
    (list 'nm-sep 'fg "#6c6977")
    (list 'diff-file 'fg "#ff4fa3" 'weight "600")
    (list 'diff-hunk 'fg "#3cc6ea")
    (list 'diff-add 'fg "#8fe09a" 'bg "rgba(92, 203, 106, 0.13)")
    (list 'diff-del 'fg "#ff8fc3" 'bg "rgba(255, 79, 163, 0.13)")
    (list 'diff-add-word 'bg "rgba(92, 203, 106, 0.32)")
    (list 'diff-del-word 'bg "rgba(255, 79, 163, 0.30)")
    (list 'code-scope 'bg "rgba(60, 198, 234, 0.08)")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #2c2b35"
          'shadow "0 14px 40px rgba(0, 0, 0, 0.7)"
          'shadow-deep "0 22px 60px rgba(0, 0, 0, 0.7)")))

;; a message you typed wears its ink: a magenta edge and magenta words on
;; the yellow ground agent-you gives it
(define compos-theme-skin
  ".ag-user { color: var(--agent-you-fg); box-shadow: inset 3px 0 var(--agent-you-fg); }")
(define-theme-skin! "compos" compos-theme-skin)
(define-theme-skin! "compos-dark" compos-theme-skin)

;; Beginner: stronger separation between text, prompts, and selections.
(domain! 'faces)
(effects! '(write))
(define-theme-from "beginner" "compos-dark"
  (list
    (list 'default 'bg "#090b10" 'fg "#ffffff")
    (list 'window 'bg "#10141c")
    (list 'paper 'bg "#0c1017")
    (list 'window-inactive 'bg "#0c1017")
    (list 'body 'fg "#eeeef4")
    (list 'dim 'fg "#b8bbc9")
    (list 'faint 'fg "#9da3b5")
    (list 'linenum 'fg "#9da3b5")
    (list 'border 'bg "#69758c")
    (list 'border-soft 'bg "#465168")
    (list 'modeline 'bg "#161e2c" 'fg "#c8d0df")
    (list 'modeline-active 'bg "#283b53" 'fg "#ffffff")
    (list 'accent 'fg "#b1ddf5")
    (list 'link 'fg "#b1ddf5" 'decoration "underline")
    (list 'cursor 'bg "#ffffff")
    (list 'hl-line 'bg "#303c50")
    (list 'select 'bg "#70508c" 'fg "#ffffff")
    (list 'region 'bg "#69501b" 'fg "#ffffff")
    (list 'minibuffer-prompt 'bg "#1b2839" 'fg "#ffffff")
    (list 'ts-comment 'fg "#adb5c9")
    (list 'ts-punctuation 'fg "#b8bbc9")
    (list 'ts-operator 'fg "#d0d3df")
    (list 'org-meta 'fg "#b8bbc9")
    (list 'org-tag 'fg "#b8bbc9")
    (list 'fold-marker 'fg "#b8bbc9")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #69758c"
          'shadow "0 14px 40px rgba(0, 0, 0, 0.7)"
          'shadow-deep "0 22px 60px rgba(0, 0, 0, 0.7)")))

(define-theme-skin! "beginner"
  (string-append compos-theme-skin "
.mb-panel:not(.palette) .mb-input-row {
  background: var(--minibuffer-prompt-bg);
  color: var(--minibuffer-prompt-fg);
  border-top: 2px solid var(--border-bg);
}
.mb-panel:not(.palette) .mb-input-row .mb-input .cursor {
  background: var(--cursor-bg); color: var(--window-bg);
}
"))


;;; --- zenburn: the low-contrast classic --------------------------------------
;;; Jani Nurminen's palette, as Emacs has worn it since 2003. A grey-green
;;; ground, a bone foreground, and colours that are all one step muted, so
;;; nothing on the screen is brighter than anything else by much.

(define-theme "zenburn"
  (list
    (list 'ts-keyword 'fg "#f0dfaf" 'weight "600")
    (list 'ts-function 'fg "#efef8f")
    (list 'ts-string 'fg "#cc9393")
    (list 'ts-comment 'fg "#7f9f7f" 'style "italic")
    (list 'ts-number 'fg "#8cd0d3")
    (list 'ts-constant 'fg "#dca3a3")
    (list 'ts-type 'fg "#dfdfbf")
    (list 'ts-module 'fg "#dfdfbf")
    (list 'ts-operator 'fg "#f0dfaf")
    (list 'ts-punctuation 'fg "#9fafaf")
    (list 'ts-tag 'fg "#e89393")
    (list 'ts-attribute 'fg "#dfaf8f")
    (list 'ts-variable 'fg "#dcdccc")
    (list 'ts-property 'fg "#dfaf8f")
    (list 'ts-escape 'fg "#dca3a3")
    (list 'default 'bg "#2b2b2b" 'fg "#dcdccc")
    (list 'window 'bg "#3f3f3f")
    (list 'paper 'bg "#383838")
    (list 'window-inactive 'bg "#363636")
    (list 'body 'fg "#c8c8b8")
    (list 'border-soft 'bg "#4f4f4f")
    (list 'border 'bg "#5f5f5f")
    (list 'modeline 'bg "#2b2b2b" 'fg "#8fb28f")
    (list 'modeline-active 'bg "#4a4a4a" 'fg "#dcdccc")
    (list 'cursor 'bg "#ffffef")
    (list 'region 'bg "#4f6384")
    (list 'select 'bg "#6e6e5a")
    (list 'hl-line 'bg "#5b5b5b")
    (list 'linenum 'fg "#6f6f6f")
    (list 'accent 'fg "#94bff3")
    (list 'link 'fg "#94bff3" 'decoration "underline")
    (list 'llm-response 'fg "#94bff3" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#dfaf8f" 'style "italic")
    (list 'diff-block-source 'fg "#7f9f7f" 'style "italic")
    (list 'dim 'fg "#9fafaf")
    (list 'faint 'fg "#7f8f8f")
    (list 'warn 'fg "#dfaf8f")
    (list 'ok 'fg "#7f9f7f")
    (list 'alert 'fg "#e37170")
    (list 'org-level-1 'fg "#dfaf8f" 'weight "700")
    (list 'org-level-2 'fg "#f0dfaf" 'weight "600")
    (list 'org-level-3 'fg "#8fb28f" 'weight "600")
    (list 'org-level-4 'fg "#94bff3" 'weight "600")
    (list 'group-color-1 'fg "#dca3a3")
    (list 'group-color-2 'fg "#94bff3")
    (list 'group-color-3 'fg "#7f9f7f")
    (list 'group-color-4 'fg "#dc8cc3")
    (list 'group-color-5 'fg "#f0dfaf")
    (list 'group-color-6 'fg "#8cd0d3")
    (list 'org-todo 'fg "#e37170" 'weight "700")
    (list 'org-done 'fg "#7f9f7f" 'decoration "line-through")
    (list 'org-priority 'fg "#dfaf8f" 'weight "600")
    (list 'org-date 'fg "#94bff3" 'style "italic")
    (list 'org-tag 'fg "#9fafaf")
    (list 'org-checkbox 'fg "#8fb28f" 'weight "600")
    (list 'org-cookie 'fg "#f0dfaf")
    (list 'org-meta 'fg "#7f9f7f")
    (list 'fold-marker 'fg "#dfaf8f")
    (list 'nm-date 'fg "#9fafaf")
    (list 'nm-author 'fg "#94bff3")
    (list 'nm-tags 'fg "#7f9f7f")
    (list 'nm-subject 'fg "#dcdccc")
    (list 'nm-marked 'fg "#e37170")
    (list 'nm-hdr 'fg "#f0dfaf")
    (list 'nm-sep 'fg "#6f6f6f")
    (list 'diff-file 'fg "#f0dfaf" 'weight "600")
    (list 'diff-hunk 'fg "#8cd0d3")
    (list 'diff-add 'fg "#9fc59f" 'bg "rgba(127, 159, 127, 0.18)")
    (list 'diff-del 'fg "#e0a3a3" 'bg "rgba(227, 113, 112, 0.16)")
    (list 'diff-add-word 'bg "rgba(127, 159, 127, 0.38)")
    (list 'diff-del-word 'bg "rgba(227, 113, 112, 0.34)")
    (list 'code-scope 'bg "rgba(148, 191, 243, 0.08)")
    (list 'chrome 'gap "5px" 'radius "0"
          'border "1px solid #5f5f5f"
          'shadow "0 2px 14px rgba(0, 0, 0, 0.35)"
          'shadow-deep "0 16px 40px rgba(0, 0, 0, 0.5)")))

;;; --- ascii: everything is typed ---------------------------------------------
;;; No colour and no paint. The screen has one font and a scale of greys,
;;; and every line on it is a character: a dash for a rule, a dot for a
;;; soft one, a + where two rules cross. A keyword is not blue, it is
;;; bold. A comment is not green, it leans. This is what the editor looks
;;; like when the only thing it can draw is text.

(define-theme "ascii"
  (list
    ;; the only scale there is: weight and slant carry what colour would
    (list 'ts-keyword 'fg "#ffffff" 'weight "700")
    (list 'ts-function 'fg "#e4e4e4" 'weight "500")
    (list 'ts-string 'fg "#a8a8a8")
    (list 'ts-comment 'fg "#6c6c6c" 'style "italic")
    (list 'ts-number 'fg "#e4e4e4")
    (list 'ts-constant 'fg "#e4e4e4")
    (list 'ts-type 'fg "#e4e4e4" 'weight "500")
    (list 'ts-module 'fg "#e4e4e4" 'weight "500")
    (list 'ts-operator 'fg "#8a8a8a")
    (list 'ts-punctuation 'fg "#6c6c6c")
    (list 'ts-tag 'fg "#ffffff" 'weight "700")
    (list 'ts-attribute 'fg "#a8a8a8")
    (list 'ts-variable 'fg "#c6c6c6")
    (list 'ts-property 'fg "#a8a8a8")
    (list 'ts-escape 'fg "#ffffff")
    (list 'default 'bg "#101010" 'fg "#c6c6c6")
    (list 'window 'bg "#101010")
    (list 'paper 'bg "#101010")
    (list 'window-inactive 'bg "#0b0b0b")
    (list 'body 'fg "#ababab")
    (list 'border-soft 'bg "#4a4a4a")
    (list 'border 'bg "#767676")
    (list 'modeline 'bg "#101010" 'fg "#8a8a8a")
    (list 'modeline-active 'bg "#101010" 'fg "#ffffff")
    (list 'cursor 'bg "#ffffff")
    (list 'region 'bg "#666666")
    (list 'select 'bg "#4a4a4a")
    (list 'hl-line 'bg "#333333")
    (list 'linenum 'fg "#4a4a4a")
    (list 'accent 'fg "#ffffff")
    (list 'link 'fg "#ffffff" 'decoration "underline")
    (list 'llm-response 'fg "#e4e4e4" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#a8a8a8" 'style "italic")
    (list 'diff-block-source 'fg "#6c6c6c" 'style "italic")
    (list 'dim 'fg "#8a8a8a")
    (list 'faint 'fg "#5a5a5a")
    ;; three words a list must say, and one grey scale to say them in
    (list 'warn 'fg "#e4e4e4" 'weight "600")
    (list 'ok 'fg "#a8a8a8")
    (list 'alert 'fg "#ffffff" 'weight "700")
    (list 'org-level-1 'fg "#ffffff" 'weight "700")
    (list 'org-level-2 'fg "#e4e4e4" 'weight "700")
    (list 'org-level-3 'fg "#c6c6c6" 'weight "600")
    (list 'org-level-4 'fg "#a8a8a8" 'weight "600")
    ;; six groups, six steps of grey
    (list 'group-color-1 'fg "#ffffff")
    (list 'group-color-2 'fg "#d4d4d4")
    (list 'group-color-3 'fg "#ababab")
    (list 'group-color-4 'fg "#8a8a8a")
    (list 'group-color-5 'fg "#6c6c6c")
    (list 'group-color-6 'fg "#545454")
    (list 'org-todo 'fg "#ffffff" 'weight "700")
    (list 'org-done 'fg "#6c6c6c" 'decoration "line-through")
    (list 'org-priority 'fg "#ffffff" 'weight "700")
    (list 'org-date 'fg "#a8a8a8")
    (list 'org-tag 'fg "#6c6c6c")
    (list 'org-checkbox 'fg "#ffffff" 'weight "700")
    (list 'org-cookie 'fg "#a8a8a8")
    (list 'org-meta 'fg "#6c6c6c")
    (list 'fold-marker 'fg "#8a8a8a")
    (list 'nm-date 'fg "#6c6c6c")
    (list 'nm-author 'fg "#e4e4e4")
    (list 'nm-tags 'fg "#8a8a8a")
    (list 'nm-subject 'fg "#c6c6c6")
    (list 'nm-marked 'fg "#ffffff" 'weight "700")
    (list 'nm-hdr 'fg "#ffffff" 'weight "600")
    (list 'nm-sep 'fg "#4a4a4a")
    ;; a diff says add and remove with the sign and the ground, not a hue
    (list 'diff-file 'fg "#ffffff" 'weight "700")
    (list 'diff-hunk 'fg "#a8a8a8")
    (list 'diff-add 'fg "#ffffff" 'bg "rgba(255, 255, 255, 0.11)")
    (list 'diff-del 'fg "#8a8a8a" 'bg "rgba(255, 255, 255, 0.04)")
    (list 'diff-add-word 'bg "rgba(255, 255, 255, 0.26)")
    (list 'diff-del-word 'bg "rgba(255, 255, 255, 0.12)")
    (list 'code-scope 'bg "rgba(255, 255, 255, 0.05)")
    ;; one font for the whole application, because a teletype has one
    (list 'mono 'family "Menlo, 'DejaVu Sans Mono', 'Liberation Mono', 'Courier New', monospace")
    (list 'sans 'inherit 'mono)
    (list 'serif 'inherit 'mono)
    ;; a gap, because an ASCII screen draws each box and the boxes do not
    ;; share a rule
    (list 'chrome 'gap "7px" 'radius "0"
          'border "1px dashed #767676"
          'shadow "none"
          'shadow-deep "none")))

;; the + where two typed rules cross, as one small drawing, placed at the
;; four corners of every box
(define ascii-plus
  "url(\"data:image/svg+xml,%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%279%27%20height=%279%27%3E%3Cpath%20d=%27M0%204.5H9M4.5%200V9%27%20stroke=%27%23767676%27%20stroke-width=%271%27/%3E%3C/svg%3E\")")

(define-theme-skin! "ascii" (string-append "
/* Nothing is painted. A box is four dashed rules with a + at each corner,
   the way a person draws one with the keys they have. */
.window, .window.active, .window.inactive,
.window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) { box-shadow: none; }
.window { border: 1px dashed var(--border-soft-bg); }
.window.active { border-color: var(--border-bg); }
.window::before {
  content: ''; position: absolute; inset: 0; z-index: 7;
  pointer-events: none;
  background-image: " ascii-plus ", " ascii-plus ", " ascii-plus ", " ascii-plus ";
  background-repeat: no-repeat;
  background-position: left top, right top, left bottom, right bottom;
}
/* a mode line is a dashed rule with words under it */
.modeline, .window.active .modeline {
  background: transparent;
  border-top: 1px dashed var(--border-soft-bg);
}
/* a heading is typed, so it is upper case and ruled underneath */
.buffer-header {
  background: transparent;
  border-bottom: 1px dashed var(--border-bg);
  text-transform: uppercase; letter-spacing: 0.1em;
}
/* the soft rules inside a pane are dotted, never faint grey bands */
.buffer-footer, .dash-live, .dash-top, .echo-bar, .echo-area {
  background: transparent;
  border-color: var(--border-soft-bg);
  border-style: dotted;
}
/* a tab is a word between brackets, not a chip */
.ml-tab-on { text-decoration: underline; }
"))

;;; --- crt: the green phosphor tube -------------------------------------------
;;; One font. One ground. Sixteen colours, and it spends six of them. A
;;; mode line is an inverted strip, the glass blooms around every lit
;;; pixel, and the scan lines never stop. Nothing lifts, nothing rounds,
;;; nothing eases.

(define-theme "crt"
  (list
    ;; the ANSI eight, bright half, on black
    (list 'ts-keyword 'fg "#ffffff" 'weight "700")
    (list 'ts-function 'fg "#5fffff")
    (list 'ts-string 'fg "#ffff5f")
    (list 'ts-comment 'fg "#00a52b" 'style "italic")
    (list 'ts-number 'fg "#ff5fff")
    (list 'ts-constant 'fg "#ff5fff")
    (list 'ts-type 'fg "#5fffff")
    (list 'ts-module 'fg "#5fffff")
    (list 'ts-operator 'fg "#33ff33")
    (list 'ts-punctuation 'fg "#00c231")
    (list 'ts-tag 'fg "#ffffff")
    (list 'ts-attribute 'fg "#ffff5f")
    (list 'ts-variable 'fg "#33ff33")
    (list 'ts-property 'fg "#33ff33")
    (list 'ts-escape 'fg "#ff5fff")
    ;; every ground is the same ground: a terminal has one
    (list 'default 'bg "#000000" 'fg "#33ff33")
    (list 'window 'bg "#000000")
    (list 'paper 'bg "#000000")
    (list 'window-inactive 'bg "#000000")
    (list 'body 'fg "#2be02b")
    (list 'border-soft 'bg "#0d4f18")
    (list 'border 'bg "#00a52b")
    (list 'modeline 'bg "#00a52b" 'fg "#000000")
    (list 'modeline-active 'bg "#33ff33" 'fg "#000000")
    (list 'cursor 'bg "#33ff33")
    (list 'region 'bg "#0f7a26")
    (list 'select 'bg "#10561b")
    (list 'hl-line 'bg "#0a3d12")
    (list 'linenum 'fg "#0d6b21")
    (list 'accent 'fg "#5fffff")
    (list 'link 'fg "#5fffff" 'decoration "underline")
    (list 'llm-response 'fg "#5fffff")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#ffff5f")
    (list 'diff-block-source 'fg "#00a52b")
    (list 'dim 'fg "#00a52b")
    (list 'faint 'fg "#0d6b21")
    (list 'warn 'fg "#ffff5f")
    (list 'ok 'fg "#33ff33")
    (list 'alert 'fg "#ff5f5f")
    (list 'org-level-1 'fg "#ffffff" 'weight "700")
    (list 'org-level-2 'fg "#5fffff" 'weight "700")
    (list 'org-level-3 'fg "#ffff5f" 'weight "700")
    (list 'org-level-4 'fg "#ff5fff" 'weight "700")
    (list 'group-color-1 'fg "#ff5f5f")
    (list 'group-color-2 'fg "#5fffff")
    (list 'group-color-3 'fg "#33ff33")
    (list 'group-color-4 'fg "#ff5fff")
    (list 'group-color-5 'fg "#ffff5f")
    (list 'group-color-6 'fg "#ffffff")
    (list 'org-todo 'fg "#ff5f5f" 'weight "700")
    (list 'org-done 'fg "#00a52b" 'decoration "line-through")
    (list 'org-priority 'fg "#ffff5f" 'weight "700")
    (list 'org-date 'fg "#5fffff")
    (list 'org-tag 'fg "#00a52b")
    (list 'org-checkbox 'fg "#ffff5f" 'weight "700")
    (list 'org-cookie 'fg "#ffff5f")
    (list 'org-meta 'fg "#00a52b")
    (list 'fold-marker 'fg "#ffff5f")
    (list 'nm-date 'fg "#00a52b")
    (list 'nm-author 'fg "#5fffff")
    (list 'nm-tags 'fg "#ffff5f")
    (list 'nm-subject 'fg "#33ff33")
    (list 'nm-marked 'fg "#ff5f5f")
    (list 'nm-hdr 'fg "#ffffff")
    (list 'nm-sep 'fg "#00a52b")
    (list 'diff-file 'fg "#ffffff" 'weight "700")
    (list 'diff-hunk 'fg "#5fffff")
    (list 'diff-add 'fg "#33ff33" 'bg "rgba(51, 255, 51, 0.12)")
    (list 'diff-del 'fg "#ff5f5f" 'bg "rgba(255, 95, 95, 0.12)")
    (list 'diff-add-word 'bg "rgba(51, 255, 51, 0.30)")
    (list 'diff-del-word 'bg "rgba(255, 95, 95, 0.28)")
    (list 'code-scope 'bg "rgba(51, 255, 51, 0.07)")
    ;; one font for the whole application, because a terminal has one
    (list 'mono 'family "Menlo, 'DejaVu Sans Mono', 'Liberation Mono', 'Courier New', monospace")
    (list 'sans 'inherit 'mono)
    (list 'serif 'inherit 'mono)
    (list 'chrome 'gap "0" 'radius "0"
          'border "1px solid #00a52b"
          'shadow "none"
          'shadow-deep "none")))

(define-theme-skin! "crt" "
/* No pane lifts: a terminal has no depth. Every box is rules. */
.window, .window.active, .window.inactive,
.window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) { box-shadow: none; }
.window { border: 1px solid var(--border-soft-bg); }
.window.active { border-color: var(--border-bg); }
/* the status line curses draws: the ink and the ground change places */
.modeline, .window.active .modeline, .buffer-header {
  background: var(--modeline-bg);
  color: var(--modeline-fg);
  border-top: 0; border-bottom: 0;
  letter-spacing: 0;
}
.window.active .modeline, .window.active .buffer-header {
  background: var(--modeline-active-bg);
  color: var(--modeline-active-fg);
}
.modeline .ml-icon, .modeline .ml-group-item, .modeline .ml-state-modified,
.modeline .ml-segment, .modeline .ml-strong, .modeline .ml-extra .ml-segment {
  color: inherit;
}
.modeline .ml-dot { background: var(--modeline-fg); }
.window.active .modeline .ml-dot { background: var(--modeline-active-fg); }
/* phosphor: the glass blooms a little around every lit pixel */
.buf, .ag-prose, .echo { text-shadow: 0 0 6px color-mix(in srgb, var(--default-fg) 42%, transparent); }
/* the scan lines, over everything, catching nothing */
.windows::after {
  content: ''; position: absolute; inset: 0; z-index: 45;
  pointer-events: none;
  background: repeating-linear-gradient(to bottom,
    rgba(0, 0, 0, 0.26) 0 1px, rgba(0, 0, 0, 0) 1px 3px);
}
")

(define-theme "dos"
  (list
    ;; the CGA sixteen on the blue of a text-mode screen
    (list 'ts-keyword 'fg "#ffffff" 'weight "700")
    (list 'ts-function 'fg "#55ffff")
    (list 'ts-string 'fg "#ffff55")
    (list 'ts-comment 'fg "#aaaaaa" 'style "italic")
    (list 'ts-number 'fg "#ff55ff")
    (list 'ts-constant 'fg "#ff55ff")
    (list 'ts-type 'fg "#55ffff")
    (list 'ts-module 'fg "#55ffff")
    (list 'ts-operator 'fg "#ffffff")
    (list 'ts-punctuation 'fg "#aaaaaa")
    (list 'ts-tag 'fg "#ffffff")
    (list 'ts-attribute 'fg "#ffff55")
    (list 'ts-variable 'fg "#ffffff")
    (list 'ts-property 'fg "#55ff55")
    (list 'ts-escape 'fg "#ff55ff")
    (list 'default 'bg "#0000aa" 'fg "#ffffff")
    (list 'window 'bg "#0000aa")
    (list 'paper 'bg "#0000aa")
    (list 'window-inactive 'bg "#00008a")
    (list 'body 'fg "#ffffff")
    (list 'border-soft 'bg "#aaaaaa")
    (list 'border 'bg "#ffffff")
    (list 'modeline 'bg "#aaaaaa" 'fg "#000000")
    (list 'modeline-active 'bg "#00aaaa" 'fg "#000000")
    (list 'cursor 'bg "#ffff55")
    (list 'region 'bg "#00aaaa")
    (list 'select 'bg "#00aaaa")
    (list 'hl-line 'bg "#1010c0")
    (list 'linenum 'fg "#5555ff")
    (list 'accent 'fg "#55ffff")
    (list 'link 'fg "#55ffff" 'decoration "underline")
    (list 'llm-response 'fg "#ffffff")
    (list 'llm-prompt 'fg "#ffffff")
    (list 'diff-block 'fg "#ffff55")
    (list 'diff-block-source 'fg "#aaaaaa")
    (list 'dim 'fg "#aaaaaa")
    (list 'faint 'fg "#5555ff")
    (list 'warn 'fg "#ffff55")
    (list 'ok 'fg "#55ff55")
    (list 'alert 'fg "#ff5555")
    (list 'org-level-1 'fg "#ffffff" 'weight "700")
    (list 'org-level-2 'fg "#55ffff" 'weight "700")
    (list 'org-level-3 'fg "#ffff55" 'weight "700")
    (list 'org-level-4 'fg "#ff55ff" 'weight "700")
    (list 'group-color-1 'fg "#ff5555")
    (list 'group-color-2 'fg "#55ffff")
    (list 'group-color-3 'fg "#55ff55")
    (list 'group-color-4 'fg "#ff55ff")
    (list 'group-color-5 'fg "#ffff55")
    (list 'group-color-6 'fg "#ffffff")
    (list 'org-todo 'fg "#ff5555" 'weight "700")
    (list 'org-done 'fg "#aaaaaa" 'decoration "line-through")
    (list 'org-priority 'fg "#ffff55" 'weight "700")
    (list 'org-date 'fg "#55ffff")
    (list 'org-tag 'fg "#aaaaaa")
    (list 'org-checkbox 'fg "#ffff55" 'weight "700")
    (list 'org-cookie 'fg "#ffff55")
    (list 'org-meta 'fg "#aaaaaa")
    (list 'fold-marker 'fg "#ffff55")
    (list 'nm-date 'fg "#aaaaaa")
    (list 'nm-author 'fg "#55ffff")
    (list 'nm-tags 'fg "#ffff55")
    (list 'nm-subject 'fg "#ffffff")
    (list 'nm-marked 'fg "#ff5555")
    (list 'nm-hdr 'fg "#ffffff")
    (list 'nm-sep 'fg "#aaaaaa")
    (list 'diff-file 'fg "#ffffff" 'weight "700")
    (list 'diff-hunk 'fg "#55ffff")
    (list 'diff-add 'fg "#55ff55" 'bg "rgba(85, 255, 85, 0.15)")
    (list 'diff-del 'fg "#ff5555" 'bg "rgba(255, 85, 85, 0.15)")
    (list 'diff-add-word 'bg "rgba(85, 255, 85, 0.35)")
    (list 'diff-del-word 'bg "rgba(255, 85, 85, 0.35)")
    (list 'code-scope 'bg "rgba(255, 255, 255, 0.06)")
    ;; one fixed-width font for the whole screen
    (list 'mono 'family "'IBM Plex Mono', Menlo, 'DejaVu Sans Mono', 'Courier New', monospace")
    (list 'sans 'inherit 'mono)
    (list 'serif 'inherit 'mono)
    (list 'chrome 'gap "6px" 'radius "0"
          'border "3px double #ffffff"
          'shadow "8px 8px 0 #000000"
          'shadow-deep "8px 8px 0 #000000")))

(define-theme-skin! "dos" "
/* the desktop: a fine dither of two blues behind the windows */
.windows {
  background-color: #0000aa;
  background-image: radial-gradient(#3333cc 1px, transparent 1px);
  background-size: 3px 3px;
}
/* a window is a double white rule with a hard black shadow */
.window, .window.inactive {
  border: 3px double var(--border-soft-bg);
  box-shadow: 8px 8px 0 #000000;
}
.window.active, .window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) {
  border: 3px double var(--border-bg);
  box-shadow: 8px 8px 0 #000000;
}
/* the status line: gray bar, black ink; the live window shows cyan */
.modeline, .window.active .modeline, .buffer-header {
  background: var(--modeline-bg);
  color: var(--modeline-fg);
  border-top: 0; border-bottom: 0;
  letter-spacing: 0;
}
.window.active .modeline, .window.active .buffer-header {
  background: var(--modeline-active-bg);
  color: var(--modeline-active-fg);
}
.modeline .ml-icon, .modeline .ml-group-item, .modeline .ml-state-modified,
.modeline .ml-segment, .modeline .ml-strong, .modeline .ml-extra .ml-segment {
  color: inherit;
}
.modeline .ml-dot { background: var(--modeline-fg); }
.window.active .modeline .ml-dot { background: var(--modeline-active-fg); }
/* chat: your turn is a gray box; the agent's prose sits on the blue */
.ag-user {
  background: #555555; color: #ffffff;
  border-radius: 14px; padding: 8px 14px;
}
")

(define-theme "dos-dark"
  (list
    ;; the development frame: the CGA sixteen on a deep navy text-mode screen
    (list 'ts-keyword 'fg "#55ffff" 'weight "700")
    (list 'ts-function 'fg "#ffff55")
    (list 'ts-string 'fg "#55ff55")
    (list 'ts-comment 'fg "#808080" 'style "italic")
    (list 'ts-number 'fg "#ff55ff")
    (list 'ts-constant 'fg "#ff55ff")
    (list 'ts-type 'fg "#00aaaa")
    (list 'ts-module 'fg "#00aaaa")
    (list 'ts-operator 'fg "#ffffff")
    (list 'ts-punctuation 'fg "#808080")
    (list 'ts-tag 'fg "#55ffff")
    (list 'ts-attribute 'fg "#ffff55")
    (list 'ts-variable 'fg "#d0d0d0")
    (list 'ts-property 'fg "#ffaa00")
    (list 'ts-escape 'fg "#ff5555")
    (list 'default 'bg "#0c1026" 'fg "#c0c0c0")
    (list 'window 'bg "#0c1026")
    (list 'paper 'bg "#0c1026")
    (list 'window-inactive 'bg "#090c1e")
    (list 'body 'fg "#c0c0c0")
    (list 'border-soft 'bg "#4a5078")
    (list 'border 'bg "#2a7a7a")
    (list 'modeline 'bg "#1e2446" 'fg "#aaaaaa")
    (list 'modeline-active 'bg "#0e3a3a" 'fg "#9fdcdc")
    (list 'cursor 'bg "#55ff55")
    (list 'region 'bg "#0000aa")
    (list 'select 'bg "#0000aa")
    (list 'hl-line 'bg "#161c3c")
    (list 'linenum 'fg "#555555")
    (list 'accent 'fg "#55ffff")
    (list 'link 'fg "#55ffff" 'decoration "underline")
    (list 'llm-response 'fg "#c0c0c0")
    (list 'llm-prompt 'fg "#ffffff")
    (list 'diff-block 'fg "#ffff55")
    (list 'diff-block-source 'fg "#808080")
    (list 'dim 'fg "#808080")
    (list 'faint 'fg "#555555")
    (list 'warn 'fg "#ffff55")
    (list 'ok 'fg "#55ff55")
    (list 'alert 'fg "#ff5555")
    (list 'org-level-1 'fg "#ffffff" 'weight "700")
    (list 'org-level-2 'fg "#55ffff" 'weight "700")
    (list 'org-level-3 'fg "#ffff55" 'weight "700")
    (list 'org-level-4 'fg "#ff55ff" 'weight "700")
    (list 'group-color-1 'fg "#ff5555")
    (list 'group-color-2 'fg "#55ffff")
    (list 'group-color-3 'fg "#55ff55")
    (list 'group-color-4 'fg "#ff55ff")
    (list 'group-color-5 'fg "#ffff55")
    (list 'group-color-6 'fg "#ffffff")
    (list 'org-todo 'fg "#ff5555" 'weight "700")
    (list 'org-done 'fg "#555555" 'decoration "line-through")
    (list 'org-priority 'fg "#ffff55" 'weight "700")
    (list 'org-date 'fg "#55ffff")
    (list 'org-tag 'fg "#808080")
    (list 'org-checkbox 'fg "#ffff55" 'weight "700")
    (list 'org-cookie 'fg "#ffff55")
    (list 'org-meta 'fg "#808080")
    (list 'fold-marker 'fg "#ffff55")
    (list 'nm-date 'fg "#808080")
    (list 'nm-author 'fg "#55ffff")
    (list 'nm-tags 'fg "#ffff55")
    (list 'nm-subject 'fg "#ffffff")
    (list 'nm-marked 'fg "#ff5555")
    (list 'nm-hdr 'fg "#ffffff")
    (list 'nm-sep 'fg "#555555")
    (list 'diff-file 'fg "#ffffff" 'weight "700")
    (list 'diff-hunk 'fg "#55ffff")
    (list 'diff-add 'fg "#55ff55" 'bg "rgba(85, 255, 85, 0.12)")
    (list 'diff-del 'fg "#ff5555" 'bg "rgba(255, 85, 85, 0.12)")
    (list 'diff-add-word 'bg "rgba(85, 255, 85, 0.30)")
    (list 'diff-del-word 'bg "rgba(255, 85, 85, 0.30)")
    (list 'code-scope 'bg "rgba(85, 255, 255, 0.05)")
    (list 'mono 'family "'IBM Plex Mono', Menlo, 'DejaVu Sans Mono', 'Courier New', monospace")
    (list 'sans 'inherit 'mono)
    (list 'serif 'inherit 'mono)
    (list 'chrome 'gap "6px" 'radius "0"
          'border "3px double #2a7a7a"
          'shadow "6px 6px 0 #000066"
          'shadow-deep "6px 6px 0 #000066")))

(define-theme-skin! "dos-dark" "
/* the desktop: deep navy, a faint dither so the windows stand off it */
.windows {
  background-color: #060818;
  background-image: radial-gradient(#161c40 1px, transparent 1px);
  background-size: 3px 3px;
}
/* a window is a gray double rule; the live one is cyan; shadows are DOS blue */
.window, .window.inactive {
  border: 3px double var(--border-soft-bg);
  box-shadow: 6px 6px 0 #000066;
}
.window.active, .window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) {
  border: 3px double var(--border-bg);
  box-shadow: 6px 6px 0 #0000aa;
}
.modeline, .window.active .modeline, .buffer-header {
  background: var(--modeline-bg);
  color: var(--modeline-fg);
  border-top: 0; border-bottom: 0;
  letter-spacing: 0;
}
.window.active .modeline, .window.active .buffer-header {
  background: var(--modeline-active-bg);
  color: var(--modeline-active-fg);
}
.modeline .ml-icon, .modeline .ml-group-item, .modeline .ml-state-modified,
.modeline .ml-segment, .modeline .ml-strong, .modeline .ml-extra .ml-segment {
  color: inherit;
}
.modeline .ml-dot { background: var(--modeline-fg); }
.window.active .modeline .ml-dot { background: var(--modeline-active-fg); }
/* chat: your turn is a DOS-blue box */
.ag-user {
  background: #0000aa; color: #ffffff;
  border-radius: 14px; padding: 8px 14px;
}
")

;;; --- paperized: the sheet, the grain, and the ink ---------------------------
;;; The desk is woven, the pane is a sheet laid on it, and the sheet has a
;;; grain that catches the light at the corners. The hand writes in three
;;; inks: black for the text, blue for what it points at, red for what it
;;; marks. A selection is a highlighter stroke. The margin numbers are
;;; pencil, so they lean.

(define-theme "paperized"
  (list
    (list 'ts-keyword 'fg "#2b3a67" 'weight "600")
    (list 'ts-function 'fg "#1f1a14")
    (list 'ts-string 'fg "#3b6b46")
    (list 'ts-comment 'fg "#9a8f77" 'style "italic")
    (list 'ts-number 'fg "#8a5a1f")
    (list 'ts-constant 'fg "#8a5a1f")
    (list 'ts-type 'fg "#6b3d5b")
    (list 'ts-module 'fg "#6b3d5b")
    (list 'ts-operator 'fg "#6b6151")
    (list 'ts-punctuation 'fg "#8f8470")
    (list 'ts-tag 'fg "#2b3a67")
    (list 'ts-attribute 'fg "#8a5a1f")
    (list 'ts-variable 'fg "#3a332b")
    (list 'ts-property 'fg "#6b6151")
    (list 'ts-escape 'fg "#a5342a")
    ;; the desk, the sheet, and the sheet laid over it
    (list 'default 'bg "#d9d0b8" 'fg "#241f1a")
    (list 'window 'bg "#fbf7ec")
    (list 'paper 'bg "#f3ecda")
    (list 'window-inactive 'bg "#efe7d2")
    (list 'body 'fg "#40382f")
    (list 'border-soft 'bg "#e3dac2")
    (list 'border 'bg "#c7bb9e")
    (list 'modeline 'bg "#f3ecda" 'fg "#6b6151")
    (list 'modeline-active 'bg "#f8f2e2" 'fg "#241f1a")
    (list 'cursor 'bg "#a5342a")
    ;; the highlighter: one pass of the pen, and the ink still reads
    (list 'region 'bg "#f6e08a")
    (list 'select 'bg "#f8e9ae")
    (list 'hl-line 'bg "#f6efdc")
    (list 'linenum 'fg "#b6a988")
    (list 'accent 'fg "#2b3a67")
    (list 'link 'fg "#2b3a67" 'decoration "underline")
    (list 'llm-response 'fg "#2b3a67" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#8a5a1f" 'style "italic")
    (list 'diff-block-source 'fg "#9a8f77" 'style "italic")
    (list 'dim 'fg "#9a8f77")
    (list 'faint 'fg "#b6a988")
    (list 'warn 'fg "#8a5a1f")
    (list 'ok 'fg "#3b6b46")
    (list 'alert 'fg "#a5342a")
    (list 'org-level-1 'fg "#241f1a" 'weight "700")
    (list 'org-level-2 'fg "#2b3a67" 'weight "600")
    (list 'org-level-3 'fg "#3b6b46" 'weight "600")
    (list 'org-level-4 'fg "#6b3d5b" 'weight "600")
    (list 'group-color-1 'fg "#a5342a")
    (list 'group-color-2 'fg "#2b3a67")
    (list 'group-color-3 'fg "#3b6b46")
    (list 'group-color-4 'fg "#6b3d5b")
    (list 'group-color-5 'fg "#8a5a1f")
    (list 'group-color-6 'fg "#1f5f5c")
    (list 'org-todo 'fg "#a5342a" 'weight "700")
    (list 'org-done 'fg "#3b6b46" 'decoration "line-through")
    (list 'org-priority 'fg "#a5342a" 'weight "600")
    (list 'org-date 'fg "#2b3a67" 'style "italic")
    (list 'org-tag 'fg "#9a8f77" 'style "italic")
    (list 'org-checkbox 'fg "#2b3a67" 'weight "600")
    (list 'org-cookie 'fg "#8a5a1f")
    (list 'org-meta 'fg "#9a8f77" 'style "italic")
    (list 'fold-marker 'fg "#9a8f77")
    (list 'nm-date 'fg "#6b6151")
    (list 'nm-author 'fg "#2b3a67" 'style "italic")
    (list 'nm-tags 'fg "#8a5a1f")
    (list 'nm-subject 'fg "#241f1a")
    (list 'nm-marked 'fg "#a5342a")
    (list 'nm-hdr 'fg "#2b3a67")
    (list 'nm-sep 'fg "#c7bb9e")
    (list 'diff-file 'fg "#2b3a67" 'weight "600")
    (list 'diff-hunk 'fg "#8a5a1f")
    (list 'diff-add 'fg "#28522f" 'bg "rgba(59, 107, 70, 0.14)")
    (list 'diff-del 'fg "#7d2418" 'bg "rgba(165, 52, 42, 0.12)")
    (list 'diff-add-word 'bg "rgba(59, 107, 70, 0.30)")
    (list 'diff-del-word 'bg "rgba(165, 52, 42, 0.26)")
    (list 'code-scope 'bg "rgba(43, 58, 103, 0.06)")
    ;; the typewriter wrote the text; the press set everything else
    ;; American Typewriter is proportional: it wears a typewriter face but it
    ;; has no fixed advance. A terminal draws one glyph per cell, so a
    ;; proportional fallback ragged every column. Courier New is the
    ;; typewriter this theme wants AND a monospace, and it ships with macOS.
    (list 'mono 'family "'Courier Prime', 'Courier New', 'Nimbus Mono PS', 'IBM Plex Mono', monospace")
    (list 'serif 'family "'Iowan Old Style', 'Palatino Linotype', Palatino, Spectral, Georgia, serif")
    (list 'sans 'inherit 'serif)
    (list 'chrome 'gap "9px" 'radius "0"
          'border "1px solid #c7bb9e"
          'shadow "0 1px 2px rgba(74, 58, 36, 0.14), 0 9px 22px rgba(74, 58, 36, 0.16)"
          'shadow-deep "0 2px 4px rgba(74, 58, 36, 0.16), 0 22px 48px rgba(74, 58, 36, 0.22)")))

;; the fibre: grey fractal noise, tiled, multiplied into the sheet. One
;; data URI, so the texture costs no file and no request.
(define paper-noise
  "url(\"data:image/svg+xml,%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27200%27%20height=%27200%27%3E%3Cfilter%20id=%27p%27%3E%3CfeTurbulence%20type=%27fractalNoise%27%20baseFrequency=%270.8%27%20numOctaves=%274%27%20stitchTiles=%27stitch%27/%3E%3CfeColorMatrix%20type=%27saturate%27%20values=%270%27/%3E%3C/filter%3E%3Crect%20width=%27200%27%20height=%27200%27%20filter=%27url(%23p)%27%20opacity=%270.38%27/%3E%3C/svg%3E\")")

(define-theme-skin! "paperized"
  (string-append "
/* the desk: the same pulp, pressed harder */
.windows {
  background-image: " paper-noise ";
  background-size: 200px 200px;
  background-blend-mode: multiply;
}
/* The sheet. Paper is fibre and mottle: noise at the scale of a
   character, and the places where the pulp settled thick or thin. No
   rules, no hatching. A sheet has no lines on it until someone draws one.

   The grain is a layer of its own, not the pane background-image. Four
   rules in the stylesheet set the `background` SHORTHAND on a window, one
   per state, and a shorthand resets background-image to none: the pane in
   front of you kept coming back flat. A pseudo-element under the text
   cannot be reset by any of them. */
.window::after {
  content: \"\"; position: absolute; inset: 0; z-index: 0;
  pointer-events: none; mix-blend-mode: multiply;
  background-image:
    " paper-noise ",
    radial-gradient(ellipse at 84% 88%, rgba(150, 122, 78, 0.16) 0%, rgba(150, 122, 78, 0) 58%),
    radial-gradient(ellipse at 12% 18%, rgba(160, 134, 88, 0.12) 0%, rgba(160, 134, 88, 0) 50%),
    radial-gradient(ellipse at 52% 46%, rgba(150, 122, 78, 0.07) 0%, rgba(150, 122, 78, 0) 62%);
  background-size: 200px 200px, auto, auto, auto;
}
/* the text, the bars and the rows ride above the grain */
.window > * { position: relative; z-index: 1; }
/* the minibuffer and the echo area are cut from the same sheet */
.echo-bar, .echo-area, .mb-panel, .buffer-footer {
  background-image: " paper-noise ";
  background-size: 200px 200px;
  background-blend-mode: multiply;
}
/* a sheet has a lit top edge and a shadow under it, always */
.window.active {
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.72), var(--chrome-shadow);
}
.window.inactive { box-shadow: 0 1px 2px rgba(74, 58, 36, 0.10); }
/* the chrome is written on the sheet, not printed on a band */
.modeline, .window.active .modeline {
  background: transparent;
  border-top: 1px solid var(--border-soft-bg);
}
.buffer-header {
  background: transparent;
  border-bottom: 1px solid var(--border-bg);
  font-family: var(--font-serif);
  font-weight: 600; font-style: italic; letter-spacing: 0.01em;
  font-size: 12.5px; text-transform: none;
}
/* pencil in the margin leans; ink on the page does not */
.linenum { font-style: italic; }
.buf { text-rendering: optimizeLegibility; }
"))
;;; --- brut: the black rule and the hard shadow -------------------------------
;;; Neobrutalism. Every surface is a flat colour on an amber desk, every box
;;; wears a thick black rule, and a box that lifts drops a solid black shadow
;;; with no blur. Nothing is rounded, nothing fades, nothing is translucent.
;;; The colours are the ones a poster is printed in: one red, one blue, one
;;; green, one violet, and no tints between them.

(define-theme "brut"
  (list
    ;; the syntax is printed, not shaded: flat ink and a heavy weight
    (list 'ts-keyword 'fg "#d1002e" 'weight "700")
    (list 'ts-function 'fg "#2b53ff" 'weight "700")
    (list 'ts-string 'fg "#146b32")
    (list 'ts-comment 'fg "#7d7868" 'style "italic")
    (list 'ts-number 'fg "#8b31c7" 'weight "600")
    (list 'ts-constant 'fg "#8b31c7" 'weight "600")
    (list 'ts-type 'fg "#b34a00" 'weight "700")
    (list 'ts-module 'fg "#b34a00" 'weight "700")
    (list 'ts-operator 'fg "#000000" 'weight "700")
    (list 'ts-punctuation 'fg "#4a4a4a")
    (list 'ts-tag 'fg "#d1002e" 'weight "700")
    (list 'ts-attribute 'fg "#8b31c7")
    (list 'ts-variable 'fg "#000000")
    (list 'ts-property 'fg "#b34a00")
    (list 'ts-escape 'fg "#d1002e" 'weight "700")
    ;; the desk is a flat yellow, the panes are white cards on it
    (list 'default 'bg "#ecd47f" 'fg "#000000")
    (list 'window 'bg "#fffdf7")
    (list 'paper 'bg "#fffdf7")
    (list 'window-inactive 'bg "#efeadb")
    (list 'body 'fg "#1a1a1a")
    ;; there is one rule, and it is black
    (list 'border-soft 'bg "#000000")
    (list 'border 'bg "#000000")
    (list 'modeline 'bg "#efeadb" 'fg "#3a3a3a")
    (list 'modeline-active 'bg "#ecd47f" 'fg "#000000")
    (list 'cursor 'bg "#000000")
    ;; a selection is a highlighter, a match is the other highlighter
    (list 'region 'bg "#b8ff3d")
    (list 'select 'bg "#ff9ecb")
    (list 'hl-line 'bg "#f9eab0")
    (list 'linenum 'fg "#8c8676")
    (list 'accent 'fg "#2b53ff")
    (list 'link 'fg "#2b53ff" 'decoration "underline")
    (list 'llm-response 'fg "#2b53ff")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#b34a00" 'weight "600")
    (list 'diff-block-source 'fg "#7d7868")
    (list 'dim 'fg "#5c5648")
    (list 'faint 'fg "#8c8676")
    (list 'warn 'fg "#b34a00" 'weight "700")
    (list 'ok 'fg "#146b32" 'weight "700")
    (list 'alert 'fg "#d1002e" 'weight "700")
    (list 'org-level-1 'fg "#d1002e" 'weight "800")
    (list 'org-level-2 'fg "#2b53ff" 'weight "800")
    (list 'org-level-3 'fg "#146b32" 'weight "700")
    (list 'org-level-4 'fg "#8b31c7" 'weight "700")
    ;; six groups, six poster colours, no tints
    (list 'group-color-1 'fg "#d1002e")
    (list 'group-color-2 'fg "#2b53ff")
    (list 'group-color-3 'fg "#146b32")
    (list 'group-color-4 'fg "#8b31c7")
    (list 'group-color-5 'fg "#b34a00")
    (list 'group-color-6 'fg "#00807a")
    (list 'org-todo 'fg "#d1002e" 'weight "800")
    (list 'org-done 'fg "#146b32" 'decoration "line-through")
    (list 'org-priority 'fg "#b34a00" 'weight "800")
    (list 'org-date 'fg "#2b53ff" 'weight "600")
    (list 'org-tag 'fg "#5c5648")
    (list 'org-checkbox 'fg "#146b32" 'weight "800")
    (list 'org-cookie 'fg "#8b31c7" 'weight "600")
    (list 'org-meta 'fg "#7d7868")
    (list 'fold-marker 'fg "#d1002e" 'weight "700")
    (list 'nm-date 'fg "#5c5648")
    (list 'nm-author 'fg "#2b53ff" 'weight "600")
    (list 'nm-tags 'fg "#146b32")
    (list 'nm-subject 'fg "#000000")
    (list 'nm-marked 'fg "#d1002e" 'weight "800")
    (list 'nm-hdr 'fg "#b34a00" 'weight "700")
    (list 'nm-sep 'fg "#000000")
    (list 'diff-file 'fg "#000000" 'weight "800")
    (list 'diff-hunk 'fg "#2b53ff" 'weight "600")
    (list 'diff-add 'fg "#0f4f24" 'bg "#ddffb0")
    (list 'diff-del 'fg "#8f0020" 'bg "#ffd4e5")
    (list 'diff-add-word 'bg "#b8ff3d")
    (list 'diff-del-word 'bg "#ff9ecb")
    (list 'code-scope 'bg "#f7eecd")
    ;; a poster is set in a grotesque, and the prose is set in it too
    (list 'sans 'family "'Archivo', 'Inter', 'Helvetica Neue', Helvetica, Arial, sans-serif")
    (list 'serif 'inherit 'sans)
    ;; the rule is three pixels of black, the lift is a solid shadow, and
    ;; the gap is wide enough to see the shadow fall
    (list 'chrome 'gap "10px" 'radius "0"
          'border "3px solid #000000"
          'shadow "5px 5px 0 #000000"
          'shadow-deep "9px 9px 0 #000000")))

(define-theme-skin! "brut" "
/* A box is a black rule and a shadow with no blur. Both are constants
   here, not steps on a scale: neobrutalism has one rule weight and one
   shadow, and the only thing that changes is whether a box has them. */
.window {
  border: 3px solid var(--border-bg);
  box-shadow: 4px 4px 0 var(--border-bg);
}
.window.inactive { box-shadow: 4px 4px 0 var(--border-bg); }
.window.active { box-shadow: 6px 6px 0 var(--border-bg); }
.window.active:has(> .dash-top .dash-state-focus) {
  box-shadow: 10px 10px 0 var(--border-bg);
  border-color: var(--border-bg);
}
.window.active:has(> .dash-top .dash-state-editing) { box-shadow: 6px 6px 0 var(--border-bg); }
/* the desk shows between the cards, so the cards need room to drop */
.windows { gap: 12px; padding: 4px 12px 12px 4px; }

/* A mode line is the amber strip, ruled off the sheet above it. The bar
   stays light on purpose: every fact in it draws in dim or faint ink, and
   a knocked-out bar would leave the facts unreadable. The rule carries
   the weight, not an inversion. */
.modeline {
  border-top: 3px solid var(--border-bg);
  text-transform: uppercase; letter-spacing: 0.06em; font-weight: 700;
}
/* a heading is a printed label: the same strip, ruled underneath */
.buffer-header {
  border-bottom: 3px solid var(--border-bg);
  text-transform: uppercase; letter-spacing: 0.08em; font-weight: 800;
}
.buffer-footer, .dash-live, .dash-top { border-color: var(--border-bg); }

/* a tab is a chip with a rule round it; the one you are on is filled */
.ml-tab {
  border: 2px solid var(--border-bg); padding: 1px 8px;
  text-transform: uppercase; letter-spacing: 0.05em; font-weight: 700;
}
.ml-tab-on {
  background: var(--accent-fg); color: var(--window-bg);
  box-shadow: 3px 3px 0 var(--border-bg); text-decoration: none;
}

/* the echo area is the strip under the desk, ruled off from it */
.echo-bar, .echo-area { border-color: var(--border-bg); border-width: 3px; }

/* a prompt is the loudest box on the screen: the thickest rule and the
   deepest drop, because a modal stops everything behind it */
.mb-panel {
  border: 4px solid var(--border-bg);
  box-shadow: 12px 12px 0 var(--border-bg);
}
.mb-head, .mb-sep { border-color: var(--border-bg); }
.mb-head-title, .mb-sep-label, .mb-label {
  text-transform: uppercase; letter-spacing: 0.08em; font-weight: 800;
}
.mb-cand.selected, .mb-rail-row.selected {
  background: var(--region-bg); border-left-color: var(--border-bg);
}
.mb-preview { border-left: 3px solid var(--border-bg); }

/* the transient is the same box, and its keys are printed keycaps */
.transient-key, .transient-legend-key, .ag-kind, .transient-chip {
  border: 2px solid var(--border-bg); background: var(--hl-line-bg);
  color: var(--default-fg); font-weight: 800;
}
.transient-item.selected { background: var(--region-bg); }
.transient-head, .transient-group-title {
  border-color: var(--border-bg);
  text-transform: uppercase; letter-spacing: 0.08em; font-weight: 800;
}

/* the transcript's cards are cards: a rule and a drop, like everything */
.ag-user {
  border: 3px solid var(--border-bg);
  box-shadow: 4px 4px 0 var(--border-bg);
}
.ag-tool, .ag-thought, .ag-perm, .ag-question {
  border: 3px solid var(--border-bg) !important;
  box-shadow: 4px 4px 0 var(--border-bg);
}
.ag-btn {
  border: 2px solid var(--border-bg); background: var(--window-bg);
  box-shadow: 3px 3px 0 var(--border-bg); font-weight: 800;
}
.ag-label, .ag-title { text-transform: uppercase; letter-spacing: 0.06em; }
.ag-prose code, .ag-prose pre {
  border: 2px solid var(--border-bg);
}
")

;;; --- maharaja: the printed plate, ink and five colours ----------------------
;;; Amar Chitra Katha, on newsprint. The page is turmeric cream, the rule
;;; around a panel is printed ink, and every panel drops a hard shadow the
;;; way a plate sits proud of the page under it. A quiet panel wears a
;;; gold caption strip; the panel in hand wears the hero's blue. Five
;;; printer's colours carry the rest: crimson, royal blue, parrot green,
;;; royal purple, and the ochre a comic book uses for skin and sand alike.

(define-theme "maharaja"
  (list
    (list 'ts-keyword 'fg "#163a7a" 'weight "700")
    (list 'ts-function 'fg "#241407")
    (list 'ts-string 'fg "#1f6b3d")
    (list 'ts-comment 'fg "#8a7550")
    (list 'ts-number 'fg "#8a5a12")
    (list 'ts-constant 'fg "#8a5a12")
    (list 'ts-type 'fg "#8a5a12")
    (list 'ts-module 'fg "#8a5a12")
    (list 'ts-operator 'fg "#5c4a2e")
    (list 'ts-punctuation 'fg "#5c4a2e")
    (list 'ts-tag 'fg "#c62828" 'weight "700")
    (list 'ts-attribute 'fg "#6a2f8f")
    (list 'ts-variable 'fg "#2e2210")
    (list 'ts-property 'fg "#5c4a2e")
    (list 'ts-escape 'fg "#8a5a12")
    (list 'default 'bg "#f4e4c1" 'fg "#241407")
    (list 'window 'bg "#faf1dc")
    (list 'paper 'bg "#f0dfb8")
    (list 'body 'fg "#3a2814")
    (list 'border-soft 'bg "#e3cd9a")
    (list 'window-inactive 'bg "#ede0bd")
    ;; a quiet panel wears the caption strip; the panel in hand wears the
    ;; hero's blue, cream lettering, the way a title box breaks the page
    (list 'modeline 'bg "#e3cd9a" 'fg "#4a3510")
    (list 'modeline-active 'bg "#163a7a" 'fg "#f4e4c1")
    (list 'cursor 'bg "#c62828")
    (list 'region 'bg "#f6d98a")
    (list 'accent 'fg "#163a7a")
    (list 'link 'fg "#0e7373" 'decoration "underline")
    (list 'llm-response 'fg "#163a7a" 'style "italic")
    (list 'llm-prompt 'inherit 'llm-response)
    (list 'diff-block 'fg "#8a5a12" 'style "italic")
    (list 'diff-block-source 'fg "#8a7550" 'style "italic")
    (list 'dim 'fg "#8a7550")
    (list 'select 'bg "#f0c07a")
    (list 'hl-line 'bg "#ecdcae")
    (list 'linenum 'fg "#c2ab7a")
    (list 'border 'bg "#241407")
    (list 'warn 'fg "#c1571a")
    (list 'faint 'fg "#c2ab7a")
    (list 'ok 'fg "#1f6b3d")
    (list 'alert 'fg "#c62828")
    (list 'org-level-1 'fg "#c62828" 'weight "700")
    (list 'org-level-2 'fg "#163a7a" 'weight "600")
    (list 'org-level-3 'fg "#1f6b3d" 'weight "600")
    (list 'org-level-4 'fg "#6a2f8f" 'weight "600")
    ;; the group scale: five printer's colours and the ochre, the palette
    ;; a plate is actually run in
    (list 'group-color-1 'fg "#c62828")
    (list 'group-color-2 'fg "#163a7a")
    (list 'group-color-3 'fg "#1f6b3d")
    (list 'group-color-4 'fg "#6a2f8f")
    (list 'group-color-5 'fg "#8a5a12")
    (list 'group-color-6 'fg "#0e7373")
    (list 'org-todo 'fg "#c62828" 'weight "700")
    (list 'org-done 'fg "#1f6b3d" 'decoration "line-through")
    (list 'org-priority 'fg "#8a5a12" 'weight "600")
    (list 'org-date 'fg "#163a7a" 'style "italic")
    (list 'org-tag 'fg "#8a7550")
    (list 'org-checkbox 'fg "#163a7a" 'weight "600")
    (list 'org-cookie 'fg "#8a5a12")
    (list 'org-meta 'fg "#8a7550")
    (list 'fold-marker 'fg "#8a7550")
    (list 'nm-date 'fg "#6b5c3e")
    (list 'nm-author 'fg "#163a7a" 'weight "400" 'style "italic")
    (list 'nm-tags 'fg "#8a5a12")
    (list 'nm-subject 'fg "#2e2210")
    (list 'nm-marked 'fg "#c62828" 'weight "700")
    (list 'nm-hdr 'fg "#163a7a" 'weight "700")
    (list 'nm-sep 'fg "#b39a68")
    (list 'diff-file 'fg "#163a7a" 'weight "600")
    (list 'diff-hunk 'fg "#8a5a12")
    (list 'diff-add 'fg "#1a5c33" 'bg "rgba(31, 107, 61, 0.14)")
    (list 'diff-del 'fg "#8f1c1c" 'bg "rgba(198, 40, 40, 0.12)")
    (list 'diff-add-word 'bg "rgba(31, 107, 61, 0.32)")
    (list 'diff-del-word 'bg "rgba(198, 40, 40, 0.28)")
    (list 'code-scope 'bg "rgba(22, 58, 122, 0.08)")
    ;; a plate sits proud of the page: square corners, ink around every
    ;; edge, a hard shadow with no blur
    (list 'chrome 'gap "6px" 'radius "3px"
          'border "2px solid #241407"
          'shadow "0 10px 26px rgba(36, 20, 7, 0.22)"
          'shadow-deep "0 18px 46px rgba(36, 20, 7, 0.30)")))

;; the desk between the panels: a jali screen cut in stone, ink on cream
(define maharaja-jali
  "url(\"data:image/svg+xml,%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%2764%27%20height=%2764%27%3E%3Cg%20fill=%27none%27%20stroke=%27%23241407%27%20stroke-width=%271%27%20opacity=%270.10%27%3E%3Cpath%20d=%27M32%200%20L64%2032%20L32%2064%20L0%2032%20Z%27/%3E%3Cpath%20d=%27M32%2012%20L52%2032%20L32%2052%20L12%2032%20Z%27/%3E%3Ccircle%20cx=%2732%27%20cy=%2732%27%20r=%276%27/%3E%3Cpath%20d=%27M32%200%20L32%2012%20M32%2052%20L32%2064%20M0%2032%20L12%2032%20M52%2032%20L64%2032%27/%3E%3C/g%3E%3C/svg%3E\")")

;; the same lattice, cut fine, for a caption strip that has only a few
;; pixels to carve in
(define maharaja-jali-fine
  "url(\"data:image/svg+xml,%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%2724%27%20height=%2724%27%3E%3Cg%20fill=%27none%27%20stroke=%27%23241407%27%20stroke-width=%270.75%27%20opacity=%270.14%27%3E%3Cpath%20d=%27M12%200%20L24%2012%20L12%2024%20L0%2012%20Z%27/%3E%3Ccircle%20cx=%2712%27%20cy=%2712%27%20r=%272.5%27/%3E%3C/g%3E%3C/svg%3E\")")

;; every panel is bossed at its four corners: a carved rosette, gold at
;; the centre, the way a haveli door is fitted with a brass medallion
(define maharaja-medallion
  "url(\"data:image/svg+xml,%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%2722%27%20height=%2722%27%3E%3Cg%20fill=%27none%27%20stroke=%27%23241407%27%20stroke-width=%271%27%3E%3Ccircle%20cx=%2711%27%20cy=%2711%27%20r=%279%27/%3E%3Ccircle%20cx=%2711%27%20cy=%2711%27%20r=%275.5%27/%3E%3Cpath%20d=%27M11%202%20L11%205.5%20M11%2016.5%20L11%2020%20M2%2011%20L5.5%2011%20M16.5%2011%20L20%2011%20M4.6%204.6%20L7.1%207.1%20M14.9%2014.9%20L17.4%2017.4%20M4.6%2017.4%20L7.1%2014.9%20M14.9%207.1%20L17.4%204.6%27/%3E%3C/g%3E%3Ccircle%20cx=%2711%27%20cy=%2711%27%20r=%272%27%20fill=%27%23b3821a%27%20stroke=%27%23241407%27%20stroke-width=%271%27/%3E%3C/svg%3E\")")

(define-theme-skin! "maharaja" (string-append "
/* the desk between the panels: a jali screen, cut in stone */
.windows {
  background-image: " maharaja-jali ";
  background-size: 64px 64px;
}
/* a panel is ink around the edge and a hard drop, never a soft lift */
.window, .window.active, .window.inactive,
.window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) { box-shadow: none; }
.window {
  border: 2px solid var(--border-bg);
  box-shadow: 4px 4px 0 rgba(36, 20, 7, 0.55);
}
.window.inactive { box-shadow: 2px 2px 0 rgba(36, 20, 7, 0.30); }
.window.active { box-shadow: 5px 5px 0 var(--accent-fg); }
.window.active:has(> .dash-top .dash-state-focus) { box-shadow: 6px 6px 0 var(--accent-fg); }
/* the medallion at each corner, on every panel alike */
.window::before {
  content: ''; position: absolute; inset: 0; z-index: 7;
  pointer-events: none;
  background-image: " maharaja-medallion ", " maharaja-medallion ", " maharaja-medallion ", " maharaja-medallion ";
  background-repeat: no-repeat;
  background-position: 2px 2px, calc(100% - 24px) 2px, 2px calc(100% - 24px), calc(100% - 24px) calc(100% - 24px);
}
/* the page behind the words: a cover painting's colours, turned down
   past where they'd name themselves, the way a plate's ground still
   warms the paper under the ink. Jungle green, gold, a touch of
   crimson and peacock, each pooling where a painted cover pools it. */
.buf {
  background-image:
    radial-gradient(ellipse at 14% 18%, rgba(31, 107, 61, 0.05) 0%, rgba(31, 107, 61, 0) 55%),
    radial-gradient(ellipse at 88% 12%, rgba(198, 40, 40, 0.035) 0%, rgba(198, 40, 40, 0) 50%),
    radial-gradient(ellipse at 50% 92%, rgba(217, 164, 65, 0.06) 0%, rgba(217, 164, 65, 0) 60%),
    radial-gradient(ellipse at 92% 88%, rgba(22, 58, 122, 0.035) 0%, rgba(22, 58, 122, 0) 55%);
}
/* the caption strip: gold quiet, the hero's blue when the panel speaks,
   carved fine because a strip has only a few pixels to give it */
.modeline, .window.active .modeline {
  border-top: 2px solid var(--border-bg);
  background-image: " maharaja-jali-fine ";
  text-transform: uppercase; letter-spacing: 0.06em; font-weight: 700;
}
/* the title panel: a caption box ruled off the page, set in full caps */
.buffer-header {
  border-bottom: 2px solid var(--border-bg);
  background-image: " maharaja-jali-fine ";
  text-transform: uppercase; letter-spacing: 0.05em; font-weight: 700;
}
/* a tab is a paper tag stitched to the strip; the open one is inked in */
.ml-tab {
  border: 1px solid var(--border-bg); padding: 1px 7px;
  text-transform: uppercase; letter-spacing: 0.04em; font-weight: 600;
}
.ml-tab-on {
  background: var(--accent-fg); color: var(--window-bg);
  border-color: var(--accent-fg);
}
.buffer-footer, .dash-live, .dash-top, .echo-bar, .echo-area { border-color: var(--border-bg); }
.echo-bar, .echo-area {
  border-width: 2px;
  background-image: " maharaja-jali-fine ";
}
/* a prompt is the splash panel: the thickest rule and the deepest drop */
.mb-panel {
  border: 3px solid var(--border-bg); box-shadow: 8px 8px 0 rgba(36, 20, 7, 0.45);
  background-image: " maharaja-jali-fine ";
}
.mb-head-title, .mb-sep-label, .mb-label {
  text-transform: uppercase; letter-spacing: 0.06em; font-weight: 700;
}
"))

;;; --- the faces a package can count on -------------------------------------
;;; The theme owns the colours. These defaults own the shape of the syntax
;;; faces and give the Emacs names a home, so a package written for Emacs
;;; finds font-lock-keyword-face and a list can say "success". Each Emacs
;;; name inherits the compos face that draws the same thing; a theme that
;;; names the compos face restyles both.

;; syntax: weight and slant are shape, and a theme may override them
(defface! 'ts-keyword 'weight "600")
(defface! 'ts-function 'weight "500")
(defface! 'ts-comment 'style "italic")
(defface! 'ts-type 'weight "500")
(defface! 'ts-module 'weight "500")
(defface! 'ts-tag 'weight "600")

;; the capture heads a grammar emits beyond the ones every theme colours;
;; each takes the colour of the nearest face a theme does name
(defface! 'ts-label 'inherit 'ts-keyword)
(defface! 'ts-conditional 'inherit 'ts-keyword)
(defface! 'ts-repeat 'inherit 'ts-keyword)
(defface! 'ts-include 'inherit 'ts-keyword)
(defface! 'ts-exception 'inherit 'ts-keyword)
(defface! 'ts-parameter 'inherit 'ts-variable)
(defface! 'ts-field 'inherit 'ts-property)
(defface! 'ts-constructor 'inherit 'ts-type)
(defface! 'ts-boolean 'inherit 'ts-constant)
(defface! 'ts-float 'inherit 'ts-number)
(defface! 'ts-character 'inherit 'ts-string)
(defface! 'ts-namespace 'inherit 'ts-module)
(defface! 'ts-delimiter 'inherit 'ts-punctuation)
(defface! 'ts-method 'inherit 'ts-function)
(defface! 'ts-macro 'inherit 'ts-function)

;; the Emacs faces, on the compos faces that draw the same thing
(defface! 'font-lock-keyword-face 'inherit 'ts-keyword)
(defface! 'font-lock-function-name-face 'inherit 'ts-function)
(defface! 'font-lock-string-face 'inherit 'ts-string)
(defface! 'font-lock-comment-face 'inherit 'ts-comment)
(defface! 'font-lock-doc-face 'inherit 'ts-comment)
(defface! 'font-lock-constant-face 'inherit 'ts-constant)
(defface! 'font-lock-type-face 'inherit 'ts-type)
(defface! 'font-lock-variable-name-face 'inherit 'ts-variable)
(defface! 'font-lock-builtin-face 'inherit 'ts-keyword)
(defface! 'font-lock-preprocessor-face 'inherit 'ts-attribute)
(defface! 'font-lock-warning-face 'inherit 'alert)
(defface! 'mode-line 'inherit 'modeline)
(defface! 'mode-line-active 'inherit 'modeline-active)
(defface! 'modeline-inactive 'inherit 'window-inactive)
(defface! 'mode-line-inactive 'inherit 'modeline-inactive)
(defface! 'header-line 'inherit 'modeline)
(defface! 'line-number 'inherit 'linenum)
;; The row under point. On a dark ground a 3-4 point lift off the window
;; background reads as nothing, so every theme keeps a ladder against its
;; own `window' bg: hl-line near 1.6:1, select above it, region above that.
(defface! 'highlight 'inherit 'hl-line)
(defface! 'shadow 'inherit 'dim)
(defface! 'error 'inherit 'alert)
(defface! 'warning 'inherit 'warn)
(defface! 'success 'inherit 'ok)
(defface! 'minibuffer-prompt 'inherit 'accent)
(defface! 'isearch 'inherit 'region)
(defface! 'lazy-highlight 'inherit 'select)
(defface! 'match 'inherit 'select)
(defface! 'vertical-border 'inherit 'border)
(defface! 'bold 'weight "700")
(defface! 'italic 'style "italic")
(defface! 'underline 'decoration "underline")
(defface! 'bold-italic 'weight "700" 'style "italic")
(defface! 'fixed-pitch 'family "var(--font-mono)")
(defface! 'variable-pitch 'family "var(--font-sans)")

;; The three grounds and inks the design names that no theme named yet.
;; `paper` is the ground a pane and the chrome bars share: it sits between
;; the frame canvas and a raised popup. A theme that does not name it keeps
;; the window ground, so nothing moves. `body` is prose: one step back from
;; the strongest ink and one step ahead of a label. `border-soft` is a
;; separator inside a pane, lighter than the frame's own border.
(defface! 'paper 'bg "var(--window-bg)")
(defface! 'body 'fg "color-mix(in srgb, var(--default-fg) 66%, var(--dim-fg))")
(defface! 'border-soft 'bg "color-mix(in srgb, var(--border-bg) 55%, var(--window-bg))")

;; the chat transcript reads these by variable; each is a compos face
(defface! 'agent-meta 'inherit 'dim)
(defface! 'agent-thought 'inherit 'dim)
(defface! 'agent-queued 'inherit 'faint)
(defface! 'agent-tool 'inherit 'accent)
(defface! 'agent-permission 'inherit 'warn)

;; The transcript's three grounds. The stylesheet reads them by variable,
;; and no theme named them, so every theme wore the light-theme literals
;; in editor.css: a blue wash on the card you typed in, and two washes of
;; black on a dark pane. Each one is now a step from the pane the theme
;; itself supplies, so a dark theme gets a dark step. A theme that wants
;; to say something else names the face.
(defface! 'agent-you 'bg "color-mix(in srgb, var(--accent-fg) 12%, var(--window-bg))")
(defface! 'agent-code 'bg "color-mix(in srgb, var(--default-bg) 62%, var(--window-bg))")
(defface! 'agent-card 'border "var(--border-soft-bg)")

;; The terminal is a face, not a constant. The xterm pane reads these
;; variables when it opens, and again after a theme change, so `M-x shell'
;; wears the theme the editor wears. Each ANSI colour takes the theme face
;; that draws the same thing. A theme that wants its own palette names the
;; ansi-color-* faces, as Emacs does.
(defface! 'terminal 'bg "var(--window-bg)" 'fg "var(--default-fg)"
                    'family "var(--font-mono)" 'size "var(--default-size)")
(defface! 'terminal-cursor 'bg "var(--cursor-bg)")
(defface! 'terminal-select 'bg "var(--select-bg)")

;; A theme names three chromatic colours that mean something: alert, ok and
;; warn. They are the ANSI red, green and yellow. A theme does not name a
;; blue, a magenta and a cyan that stay apart, so each of those three is the
;; theme's accent pulled toward a fixed hue. The theme supplies the tint and
;; the anchor keeps the six hues distinct. A theme that wants exact terminal
;; colours names the ansi-color-* faces itself.
(defface! 'ansi-color-black 'fg "color-mix(in srgb, var(--default-fg) 30%, var(--default-bg))")
(defface! 'ansi-color-red 'inherit 'alert)
(defface! 'ansi-color-green 'inherit 'ok)
(defface! 'ansi-color-yellow 'inherit 'warn)
(defface! 'ansi-color-blue 'fg "color-mix(in srgb, var(--accent-fg) 70%, #4f8fd6)")
(defface! 'ansi-color-magenta 'fg "color-mix(in srgb, var(--accent-fg) 45%, #c072d8)")
(defface! 'ansi-color-cyan 'fg "color-mix(in srgb, var(--accent-fg) 45%, #3fb6c2)")
(defface! 'ansi-color-white 'fg "color-mix(in srgb, var(--default-fg) 80%, var(--default-bg))")

;; A bright colour is the same hue with more contrast against the paper,
;; so each one steps toward the theme's own strongest ink. This holds for
;; a light theme and for a dark theme.
(defface! 'ansi-color-bright-black 'inherit 'dim)
(defface! 'ansi-color-bright-red 'fg "color-mix(in srgb, var(--ansi-color-red-fg) 75%, var(--default-fg))")
(defface! 'ansi-color-bright-green 'fg "color-mix(in srgb, var(--ansi-color-green-fg) 75%, var(--default-fg))")
(defface! 'ansi-color-bright-yellow 'fg "color-mix(in srgb, var(--ansi-color-yellow-fg) 75%, var(--default-fg))")
(defface! 'ansi-color-bright-blue 'fg "color-mix(in srgb, var(--ansi-color-blue-fg) 75%, var(--default-fg))")
(defface! 'ansi-color-bright-magenta 'fg "color-mix(in srgb, var(--ansi-color-magenta-fg) 75%, var(--default-fg))")
(defface! 'ansi-color-bright-cyan 'fg "color-mix(in srgb, var(--ansi-color-cyan-fg) 75%, var(--default-fg))")
(defface! 'ansi-color-bright-white 'fg "var(--default-fg)")

;; the prompt previews: the theme under the highlight goes on screen as
;; you move, a rest at a time; RET keeps it and writes it, C-g puts the
;; theme you had back
(define theme-preview-ms 80)

(define (theme--preview! pick)
  ;; PICK is (NAME FRAME): debounce! hands the callback one value
  (let ((n (string-trim (car pick))))
    (when (assoc n *themes*) (theme--put! n (cadr pick)))))

;; light-theme and dark-theme. A theme is dark by its own default
;; background, as theme-dark? reads the theme on screen. Every theme has a
;; canonical light and dark variant: define-theme-pair! names them for a
;; family (paper and paper-night). A theme in no pair is its own variant
;; for its brightness; paper and paper-night stand in for the other.
(define (theme-named-dark? name)
  (let* ((spec (assoc 'default (theme-faces name)))
         (bg (and spec (plist-get (cdr spec) 'bg))))
    (and (string? bg)
         (re-match "^#[0-9A-Fa-f]{6}$" bg)
         (< (+ (* (theme--hex-byte bg 1) 299) (* (theme--hex-byte bg 3) 587) (* (theme--hex-byte bg 5) 114))
            128000))))

(define (theme--dark? name) (if (theme-named-dark? name) #t #f))

;; *theme-pairs*: ((LIGHT . DARK) ...), the canonical pair of each family
(define *theme-pairs* '())

;;; --- emacs: the look of GNU Emacs with no theme loaded ----------------------
;;; The faces copy the Emacs 29 defaults. "emacs" is the light frame,
;;; "emacs-dark" is the frame of a dark background (emacs -rv). The skin
;;; removes the compos chrome: no gap, no card, no shadow, one font. It
;;; reads only faces, so both themes wear the same skin.

(define-theme "emacs"
  (list
    ;; font-lock-*-face for a light background
    (list 'ts-keyword 'fg "#a020f0")          ; Purple
    (list 'ts-function 'fg "#0000ff")         ; Blue1
    (list 'ts-string 'fg "#8b2252")           ; VioletRed4
    (list 'ts-comment 'fg "#b22222")          ; Firebrick
    (list 'ts-number 'fg "#000000")
    (list 'ts-constant 'fg "#008b8b")         ; dark cyan
    (list 'ts-type 'fg "#228b22")             ; ForestGreen
    (list 'ts-module 'fg "#228b22")
    (list 'ts-operator 'fg "#000000")
    (list 'ts-punctuation 'fg "#000000")
    (list 'ts-tag 'fg "#0000ff")
    (list 'ts-attribute 'fg "#a0522d")        ; sienna
    (list 'ts-variable 'fg "#a0522d")
    (list 'ts-property 'fg "#a0522d")
    (list 'ts-escape 'fg "#483d8b")           ; dark slate blue (builtin)
    (list 'default 'bg "#ffffff" 'fg "#000000")
    (list 'window 'bg "#ffffff")
    (list 'paper 'bg "#ffffff")
    (list 'window-inactive 'bg "#ffffff")
    (list 'body 'fg "#000000")
    (list 'border 'bg "#7f7f7f")
    (list 'border-soft 'bg "#bfbfbf")
    ;; mode-line: grey75 with a released-button box; hi and lo are the
    ;; two edges of the box. mode-line-inactive: grey90, grey20 ink.
    (list 'modeline 'bg "#e5e5e5" 'fg "#333333" 'edge "#bfbfbf")
    (list 'modeline-active 'bg "#bfbfbf" 'fg "#000000" 'hi "#ffffff" 'lo "#7f7f7f")
    (list 'header-line 'bg "#e5e5e5" 'fg "#333333")
    ;; the header line of the window you are in: a pale steel blue, so
    ;; focus reads at the top of the window as well as on the mode line
    (list 'header-line-active 'bg "#d3dff2" 'fg "#000000")
    (list 'cursor 'bg "#000000")
    (list 'region 'bg "#eedc82")              ; lightgoldenrod2
    (list 'select 'bg "#b4eeb4")              ; highlight: darkseagreen2
    ;; Emacs draws no current line by default; compos always does, so
    ;; it is a faint grey and not the darkseagreen2 of hl-line-mode
    (list 'hl-line 'bg "#e8e8e8")
    (list 'linenum 'fg "#b3b3b3")
    (list 'accent 'fg "#0000cd")              ; minibuffer-prompt
    (list 'minibuffer-prompt 'fg "#0000cd")
    (list 'link 'fg "#3a5fcd" 'decoration "underline")   ; RoyalBlue3
    (list 'llm-response 'fg "#000000")
    (list 'llm-prompt 'fg "#000000")
    (list 'agent-you 'bg "#f2f2f2" 'fg "#000000")
    (list 'diff-block 'fg "#a020f0")
    (list 'diff-block-source 'fg "#7f7f7f")
    (list 'dim 'fg "#7f7f7f")                 ; shadow
    (list 'faint 'fg "#b3b3b3")
    (list 'warn 'fg "#ff8c00" 'weight "700")  ; warning: DarkOrange
    (list 'ok 'fg "#228b22" 'weight "700")    ; success: ForestGreen
    (list 'alert 'fg "#ff0000" 'weight "700") ; error: Red1
    ;; outline-1..4 take the function, variable, keyword, comment faces
    (list 'org-level-1 'fg "#0000ff")
    (list 'org-level-2 'fg "#a0522d")
    (list 'org-level-3 'fg "#a020f0")
    (list 'org-level-4 'fg "#b22222")
    (list 'group-color-1 'fg "#0000ff")
    (list 'group-color-2 'fg "#b22222")
    (list 'group-color-3 'fg "#228b22")
    (list 'group-color-4 'fg "#a020f0")
    (list 'group-color-5 'fg "#a0522d")
    (list 'group-color-6 'fg "#008b8b")
    (list 'org-todo 'fg "#ff0000" 'weight "700")
    (list 'org-done 'fg "#228b22" 'weight "700")
    (list 'org-priority 'fg "#a020f0")
    (list 'org-date 'fg "#a020f0" 'decoration "underline")
    (list 'org-tag 'fg "#000000" 'weight "700")
    (list 'org-checkbox 'fg "#000000" 'weight "700")
    (list 'org-cookie 'fg "#000000" 'weight "700")
    (list 'org-meta 'fg "#b22222")
    (list 'fold-marker 'fg "#7f7f7f")
    (list 'nm-date 'fg "#000000")
    (list 'nm-author 'fg "#0000ff")
    (list 'nm-tags 'fg "#228b22")
    (list 'nm-subject 'fg "#000000")
    (list 'nm-marked 'fg "#ff0000")
    (list 'nm-hdr 'fg "#0000ff")
    (list 'nm-sep 'fg "#7f7f7f")
    ;; diff-mode: grey headers, green and red lines
    (list 'diff-file 'fg "#000000" 'bg "#b3b3b3" 'weight "700")
    (list 'diff-hunk 'fg "#000000" 'bg "#cccccc")
    (list 'diff-add 'fg "#000000" 'bg "#ddffdd")
    (list 'diff-del 'fg "#000000" 'bg "#ffdddd")
    (list 'diff-add-word 'bg "#aaffaa")
    (list 'diff-del-word 'bg "#ffbbbb")
    (list 'code-scope 'bg "#f2f2f2")
    ;; the mono font stays the user's setting (mono-font-family); the
    ;; skin draws sans and serif text in it
    ;; windows touch: no gap, no corner, no shadow
    (list 'chrome 'gap "0" 'radius "0" 'border "0"
          'shadow "none" 'shadow-deep "none")))

(define-theme-from "emacs-dark" "emacs"
  (list
    ;; font-lock-*-face for a dark background
    (list 'ts-keyword 'fg "#00ffff")          ; Cyan1
    (list 'ts-function 'fg "#87cefa")         ; LightSkyBlue
    (list 'ts-string 'fg "#ffa07a")           ; LightSalmon
    (list 'ts-comment 'fg "#ff7f24")          ; chocolate1
    (list 'ts-number 'fg "#ffffff")
    (list 'ts-constant 'fg "#7fffd4")         ; Aquamarine
    (list 'ts-type 'fg "#98fb98")             ; PaleGreen
    (list 'ts-module 'fg "#98fb98")
    (list 'ts-operator 'fg "#ffffff")
    (list 'ts-punctuation 'fg "#ffffff")
    (list 'ts-tag 'fg "#87cefa")
    (list 'ts-attribute 'fg "#eedd82")        ; LightGoldenrod
    (list 'ts-variable 'fg "#eedd82")
    (list 'ts-property 'fg "#eedd82")
    (list 'ts-escape 'fg "#b0c4de")           ; LightSteelBlue (builtin)
    ;; a GUI Emacs on a dark grey ground, not the pure black of -rv
    (list 'default 'bg "#1c1c1f" 'fg "#d4d4d4")
    (list 'window 'bg "#1c1c1f")
    (list 'paper 'bg "#1c1c1f")
    (list 'window-inactive 'bg "#1c1c1f")
    (list 'body 'fg "#d4d4d4")
    (list 'border 'bg "#3a3a40")
    (list 'border-soft 'bg "#2c2c31")
    ;; a flat mode line: the box edges take the ground of the line
    (list 'modeline 'bg "#232327" 'fg "#8c8c8c" 'edge "#232327")
    (list 'modeline-active 'bg "#3d3d46" 'fg "#ffffff" 'hi "#3d3d46" 'lo "#3d3d46")
    (list 'header-line 'bg "#232327" 'fg "#bdbdbd")
    (list 'header-line-active 'bg "#2a3346" 'fg "#ffffff")
    (list 'cursor 'bg "#d4d4d4")
    (list 'region 'bg "#3a3d5c")
    (list 'select 'bg "#33354a")
    (list 'hl-line 'bg "#2c2c33")
    (list 'linenum 'fg "#55555c")
    (list 'accent 'fg "#87cefa")              ; LightSkyBlue
    (list 'minibuffer-prompt 'fg "#87cefa")
    (list 'link 'fg "#a5b0ff" 'decoration "underline")
    (list 'llm-response 'fg "#d4d4d4")
    (list 'llm-prompt 'fg "#d4d4d4")
    (list 'agent-you 'bg "#26262b" 'fg "#e6e6e6")
    (list 'diff-block 'fg "#00ffff")
    (list 'diff-block-source 'fg "#b3b3b3")
    (list 'dim 'fg "#8c8c8c")
    (list 'faint 'fg "#5a5a61")
    (list 'warn 'fg "#ff8c00" 'weight "700")
    (list 'ok 'fg "#98fb98" 'weight "700")
    (list 'alert 'fg "#ff6347" 'weight "700")
    (list 'org-level-1 'fg "#87cefa")
    (list 'org-level-2 'fg "#eedd82")
    (list 'org-level-3 'fg "#00ffff")
    (list 'org-level-4 'fg "#ff7f24")
    (list 'group-color-1 'fg "#87cefa")
    (list 'group-color-2 'fg "#ff7f24")
    (list 'group-color-3 'fg "#98fb98")
    (list 'group-color-4 'fg "#00ffff")
    (list 'group-color-5 'fg "#eedd82")
    (list 'group-color-6 'fg "#ffa07a")
    (list 'org-todo 'fg "#ffc0cb" 'weight "700")   ; Pink
    (list 'org-done 'fg "#98fb98" 'weight "700")
    (list 'org-priority 'fg "#00ffff")
    (list 'org-date 'fg "#00ffff" 'decoration "underline")
    (list 'org-tag 'fg "#ffffff" 'weight "700")
    (list 'org-checkbox 'fg "#ffffff" 'weight "700")
    (list 'org-cookie 'fg "#ffffff" 'weight "700")
    (list 'org-meta 'fg "#ff7f24")
    (list 'fold-marker 'fg "#b3b3b3")
    (list 'nm-date 'fg "#ffffff")
    (list 'nm-author 'fg "#87cefa")
    (list 'nm-tags 'fg "#98fb98")
    (list 'nm-subject 'fg "#ffffff")
    (list 'nm-marked 'fg "#ff6347")
    (list 'nm-hdr 'fg "#87cefa")
    (list 'nm-sep 'fg "#b3b3b3")
    (list 'diff-file 'fg "#e6e6e6" 'bg "#3a3a40" 'weight "700")
    (list 'diff-hunk 'fg "#e6e6e6" 'bg "#2c2c31")
    (list 'diff-add 'fg "#d4d4d4" 'bg "#2a3d2a")
    (list 'diff-del 'fg "#d4d4d4" 'bg "#432a2a")
    (list 'diff-add-word 'bg "#2f6b2f")
    (list 'diff-del-word 'bg "#7a2f2f")
    (list 'code-scope 'bg "#222226")))

(begin
;; one form, so a hot reload that changes the CSS also installs it
(define emacs-theme-skin "
/* one font: sans and serif text draws in the mono face, whatever the
   font settings say (the rule theme-monospace writes) */
:root:root { --sans-family: var(--mono-family); --serif-family: var(--mono-family);
  --font-sans: var(--font-mono); --font-serif: var(--font-mono); }
/* a window is a flat rectangle; side-by-side windows share one rule */
.windows { padding: 0; background: var(--window-bg); }
.split { gap: 0; }
.split.h > .split-child + .split-child { border-left: 1px solid var(--border-bg); }
.window, .window.inactive, .window.active,
.window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) {
  border: 0; border-radius: 0; box-shadow: none; outline: 0;
  --surface-pane: var(--window-bg);
  --surface-chrome: var(--window-bg);
  --surface-sunken: var(--window-bg);
  --surface-select: var(--select-bg);
  --edge: var(--border-bg);
  --edge-soft: var(--border-soft-bg);
  background: var(--window-bg);
}
/* Emacs does not dim a window at rest: only its mode line changes */
.window.inactive {
  --text-strong: var(--default-fg);
  --text-body: var(--default-fg);
  --text-soft: var(--dim-fg);
  --accent: var(--accent-fg);
}
/* the mode line: the selected one is a raised button, the others flat */
.modeline, .window.active .modeline {
  padding: 2px 6px; gap: 2ch;
  background: var(--modeline-bg); color: var(--modeline-fg);
  border-top: 1px solid var(--modeline-edge); border-bottom: 1px solid var(--modeline-edge);
  font-size: var(--fs-body); letter-spacing: 0;
}
.window.active .modeline {
  background: var(--modeline-active-bg); color: var(--modeline-active-fg);
  border-top: 1px solid var(--modeline-active-hi);
  border-bottom: 1px solid var(--modeline-active-lo);
}
.modeline *, .window.active .modeline * { color: inherit; opacity: 1; }
.modeline .ml-dot { background: currentColor; }
.modeline .ml-dot.modified { background: var(--warn-fg); }
.modeline > .mb-spacer { background: transparent; }
/* the header line: one quiet grey line over a hairline. The window you
   are in tints it and darkens the rule, so focus reads at the top too */
c-headerline, .dash-persistent, .window.active c-headerline.dash-persistent,
.buffer-header, .dash-top {
  background: var(--header-line-bg); color: var(--header-line-fg);
  border-top: 0; border-bottom: 0; box-shadow: none;
  font-weight: 400; letter-spacing: 0;
  --dash-ink: var(--header-line-fg);
}
c-headerline, c-headerline.dash-persistent,
.window.active c-headerline.dash-persistent {
  border-bottom: 1px solid var(--border-soft-bg);
}
.window.active c-headerline, .window.active c-headerline.dash-persistent {
  background: var(--header-line-active-bg); color: var(--header-line-active-fg);
  border-bottom-color: var(--border-bg);
  --dash-ink: var(--header-line-active-fg);
}
/* a list starts at the window edge, as tabulated-list-mode does: no
   inset around the head or the rows */
.blocks-scroll:has(> .semantic-list, > .semantic-list-header, > .c-list-view, > .block-list-root > .semantic-list) { padding: 0 0 4px; }
c-list.semantic-list { padding: 0 4px; }
.semantic-list-header { padding: 0 7px; }
/* the frame bar is a plain line, as the Emacs menu bar is */
.echo-bar {
  background: var(--default-bg); color: var(--default-fg);
  border-bottom: 1px solid var(--border-soft-bg);
}
/* the echo area is empty until a message comes */
.echo-area {
  background: var(--default-bg); color: var(--default-fg);
  border-top: 0;
}
.echo-area .echo { color: var(--default-fg); background: var(--default-bg); }
/* Emacs shows no key hints; the build line (build-identity.scm) stays */
.echo-hint > :not([title='build-info']) { display: none; }
.echo-hint:not(:has([title='build-info'])), .echo-area .ml-rule { display: none; }
/* the minibuffer reads at the foot of the frame, full width; explicit modals stay centered and unclipped */
.mb-modal-layer:not(:has(.mb-geom-modal)) { align-items: flex-end; padding: 0; background: transparent; }
.mb-panel:not(.mb-geom-modal), .mb-panel.palette:not(.mb-geom-modal) {
  width: 100%; height: auto; max-height: 40dvh;
  border: 0; border-top: 1px solid var(--border-bg);
  box-shadow: none;
}
.mb-panel.mb-geom-modal, .mb-panel.palette.mb-geom-modal {
  border: 1px solid var(--border-bg);
  box-shadow: none;
}
.prompt { color: var(--minibuffer-prompt-fg); font-weight: 400; }
")
(define-theme-skin! "emacs" emacs-theme-skin)
(define-theme-skin! "emacs-dark" emacs-theme-skin))

;;; --- symbolics: the Lisp Machine workstation --------------------------------
;;; Pure white panes, jet black ink, zero rounded corners, and crisp solid
;;; rules. Active tabs and the bottom command-processor strip invert to white
;;; on black. Serif titles sit above monospace body and boxed status controls,
;;; with colour spent sparingly on status dots, links, and diffs.

(define-theme "symbolics"
  (list
    ;; syntax: printed ink differentiated by weight, slant, and quiet tones
    (list 'ts-keyword 'fg "#000000" 'weight "700")
    (list 'ts-function 'fg "#000000" 'weight "600")
    (list 'ts-string 'fg "#2b4c32")
    (list 'ts-comment 'fg "#595959" 'style "italic")
    (list 'ts-number 'fg "#1a3a6b")
    (list 'ts-constant 'fg "#1a3a6b" 'weight "600")
    (list 'ts-type 'fg "#000000" 'weight "600" 'style "italic")
    (list 'ts-module 'fg "#1a3a6b" 'weight "600")
    (list 'ts-operator 'fg "#000000")
    (list 'ts-punctuation 'fg "#404040")
    (list 'ts-tag 'fg "#000000" 'weight "700")
    (list 'ts-attribute 'fg "#404040" 'style "italic")
    (list 'ts-variable 'fg "#000000")
    (list 'ts-property 'fg "#262626")
    (list 'ts-escape 'fg "#8a2c20" 'weight "600")
    ;; pure white sheet, pure black ink and rules
    (list 'default 'bg "#ffffff" 'fg "#000000")
    (list 'window 'bg "#ffffff")
    (list 'paper 'bg "#ffffff")
    (list 'window-inactive 'bg "#ffffff")
    (list 'body 'fg "#000000")
    (list 'border 'bg "#000000")
    (list 'border-soft 'bg "#808080")
    (list 'modeline 'bg "#ffffff" 'fg "#4d4d4d")
    (list 'modeline-active 'bg "#ffffff" 'fg "#000000")
    (list 'header-line 'bg "#ffffff" 'fg "#4d4d4d")
    (list 'header-line-active 'bg "#ffffff" 'fg "#000000")
    (list 'cursor 'bg "#000000")
    ;; neutral monochrome row and selection highlights, steel-blue matches
    (list 'hl-line 'bg "#e4e4e4")
    (list 'region 'bg "#c8c8c8")
    (list 'select 'bg "#cfe0f5")
    (list 'linenum 'fg "#767676")
    (list 'accent 'fg "#1a3a6b")
    (list 'minibuffer-prompt 'fg "#000000" 'weight "700")
    (list 'link 'fg "#1a3a6b" 'decoration "underline")
    (list 'llm-response 'fg "#000000")
    (list 'llm-prompt 'fg "#000000" 'weight "600")
    (list 'agent-you 'bg "#f5f5f5" 'fg "#000000")
    (list 'agent-code 'bg "#f7f7f7")
    (list 'agent-card 'border "#000000")
    (list 'diff-block 'fg "#000000" 'weight "600")
    (list 'diff-block-source 'fg "#595959")
    (list 'dim 'fg "#555555")
    (list 'faint 'fg "#767676")
    (list 'warn 'fg "#8a5000" 'weight "700")
    (list 'ok 'fg "#1a6b2e" 'weight "700")
    (list 'alert 'fg "#a82020" 'weight "700")
    (list 'org-level-1 'fg "#000000" 'weight "700")
    (list 'org-level-2 'fg "#1a3a6b" 'weight "700")
    (list 'org-level-3 'fg "#2b4c32" 'weight "600")
    (list 'org-level-4 'fg "#595959" 'weight "600" 'style "italic")
    (list 'group-color-1 'fg "#000000")
    (list 'group-color-2 'fg "#1a3a6b")
    (list 'group-color-3 'fg "#1a6b2e")
    (list 'group-color-4 'fg "#8f3f2a")
    (list 'group-color-5 'fg "#5b2c6f")
    (list 'group-color-6 'fg "#1f5c66")
    (list 'org-todo 'fg "#a82020" 'weight "700")
    (list 'org-done 'fg "#1a6b2e" 'decoration "line-through")
    (list 'org-priority 'fg "#000000" 'weight "700")
    (list 'org-date 'fg "#1a3a6b" 'decoration "underline")
    (list 'org-tag 'fg "#000000" 'weight "600")
    (list 'org-checkbox 'fg "#000000" 'weight "700")
    (list 'org-cookie 'fg "#555555" 'weight "600")
    (list 'org-meta 'fg "#595959")
    (list 'fold-marker 'fg "#595959" 'weight "600")
    (list 'nm-date 'fg "#555555")
    (list 'nm-author 'fg "#000000" 'weight "600")
    (list 'nm-tags 'fg "#1a6b2e")
    (list 'nm-subject 'fg "#000000")
    (list 'nm-marked 'fg "#a82020" 'weight "700")
    (list 'nm-hdr 'fg "#000000" 'weight "700")
    (list 'nm-sep 'fg "#595959")
    (list 'diff-file 'fg "#000000" 'bg "#e4e4e4" 'weight "700")
    (list 'diff-hunk 'fg "#1a3a6b" 'bg "#f2f2f2" 'weight "600")
    (list 'diff-add 'fg "#0d4a1d" 'bg "#e6f4ea")
    (list 'diff-del 'fg "#7a1616" 'bg "#fae6e6")
    (list 'diff-add-word 'bg "#b7e4c4")
    (list 'diff-del-word 'bg "#f2b8b8")
    (list 'code-scope 'bg "#f2f2f2")
    (list 'sans 'inherit 'mono)
    (list 'chat 'family "var(--font-mono)")
    (list 'chrome 'gap "0" 'radius "0" 'border "0"
          'shadow "none" 'shadow-deep "none")))

(define-theme-from "symbolics-dark" "symbolics"
  (list
    ;; syntax: crisp monochrome phosphor ink differentiated by weight, slant, and quiet tones
    (list 'ts-keyword 'fg "#ffffff" 'weight "700")
    (list 'ts-function 'fg "#f0f0f0" 'weight "600")
    (list 'ts-string 'fg "#8fc79c")
    (list 'ts-comment 'fg "#9a9a9a" 'style "italic")
    (list 'ts-number 'fg "#8cb8f0")
    (list 'ts-constant 'fg "#8cb8f0" 'weight "600")
    (list 'ts-type 'fg "#f0f0f0" 'weight "600" 'style "italic")
    (list 'ts-module 'fg "#8cb8f0" 'weight "600")
    (list 'ts-operator 'fg "#f0f0f0")
    (list 'ts-punctuation 'fg "#b8b8b8")
    (list 'ts-tag 'fg "#ffffff" 'weight "700")
    (list 'ts-attribute 'fg "#b8b8b8" 'style "italic")
    (list 'ts-variable 'fg "#f0f0f0")
    (list 'ts-property 'fg "#d8d8d8")
    (list 'ts-escape 'fg "#e88a7d" 'weight "600")
    ;; reverse-video workstation ground, near-white ink and crisp rules
    (list 'default 'bg "#0a0a0a" 'fg "#f0f0f0")
    (list 'window 'bg "#0a0a0a")
    (list 'paper 'bg "#0a0a0a")
    (list 'window-inactive 'bg "#0a0a0a")
    (list 'body 'fg "#f0f0f0")
    (list 'border 'bg "#d8d8d8")
    (list 'border-soft 'bg "#6e6e6e")
    (list 'modeline 'bg "#0a0a0a" 'fg "#a6a6a6")
    (list 'modeline-active 'bg "#0a0a0a" 'fg "#f0f0f0")
    (list 'header-line 'bg "#0a0a0a" 'fg "#a6a6a6")
    (list 'header-line-active 'bg "#0a0a0a" 'fg "#f0f0f0")
    (list 'cursor 'bg "#f0f0f0")
    ;; neutral monochrome row and selection highlights, steel-blue matches
    (list 'hl-line 'bg "#282828")
    (list 'region 'bg "#404040")
    (list 'select 'bg "#223b5e")
    (list 'linenum 'fg "#7a7a7a")
    (list 'accent 'fg "#8cb8f0")
    (list 'minibuffer-prompt 'fg "#f0f0f0" 'weight "700")
    (list 'link 'fg "#8cb8f0" 'decoration "underline")
    (list 'llm-response 'fg "#f0f0f0")
    (list 'llm-prompt 'fg "#ffffff" 'weight "600")
    (list 'agent-you 'bg "#161616" 'fg "#f0f0f0")
    (list 'agent-code 'bg "#141414")
    (list 'agent-card 'border "#d8d8d8")
    (list 'diff-block 'fg "#f0f0f0" 'weight "600")
    (list 'diff-block-source 'fg "#9a9a9a")
    (list 'dim 'fg "#a6a6a6")
    (list 'faint 'fg "#858585")
    (list 'warn 'fg "#e8a848" 'weight "700")
    (list 'ok 'fg "#6fd188" 'weight "700")
    (list 'alert 'fg "#f07070" 'weight "700")
    (list 'org-level-1 'fg "#ffffff" 'weight "700")
    (list 'org-level-2 'fg "#8cb8f0" 'weight "700")
    (list 'org-level-3 'fg "#8fc79c" 'weight "600")
    (list 'org-level-4 'fg "#a6a6a6" 'weight "600" 'style "italic")
    (list 'group-color-1 'fg "#f0f0f0")
    (list 'group-color-2 'fg "#8cb8f0")
    (list 'group-color-3 'fg "#6fd188")
    (list 'group-color-4 'fg "#e89878")
    (list 'group-color-5 'fg "#c79ce8")
    (list 'group-color-6 'fg "#7acbd4")
    (list 'org-todo 'fg "#f07070" 'weight "700")
    (list 'org-done 'fg "#6fd188" 'decoration "line-through")
    (list 'org-priority 'fg "#ffffff" 'weight "700")
    (list 'org-date 'fg "#8cb8f0" 'decoration "underline")
    (list 'org-tag 'fg "#f0f0f0" 'weight "600")
    (list 'org-checkbox 'fg "#ffffff" 'weight "700")
    (list 'org-cookie 'fg "#a6a6a6" 'weight "600")
    (list 'org-meta 'fg "#9a9a9a")
    (list 'fold-marker 'fg "#9a9a9a" 'weight "600")
    (list 'nm-date 'fg "#a6a6a6")
    (list 'nm-author 'fg "#ffffff" 'weight "600")
    (list 'nm-tags 'fg "#6fd188")
    (list 'nm-subject 'fg "#f0f0f0")
    (list 'nm-marked 'fg "#f07070" 'weight "700")
    (list 'nm-hdr 'fg "#ffffff" 'weight "700")
    (list 'nm-sep 'fg "#9a9a9a")
    (list 'diff-file 'fg "#ffffff" 'bg "#282828" 'weight "700")
    (list 'diff-hunk 'fg "#8cb8f0" 'bg "#181d26" 'weight "600")
    (list 'diff-add 'fg "#9be3ae" 'bg "#122617")
    (list 'diff-del 'fg "#f59d9d" 'bg "#2d1414")
    (list 'diff-add-word 'bg "#1f4f2b")
    (list 'diff-del-word 'bg "#5c2020")
    (list 'code-scope 'bg "#161616")
    (list 'chat 'family "var(--font-mono)")))

(begin
;; one form, so a hot reload that changes the CSS also installs it
(define symbolics-theme-skin "
/* UI controls and lists draw in mono; titles keep Spectral serif */
:root:root {
  --sans-family: var(--mono-family);
  --font-sans: var(--font-mono);
}

/* panes touch along crisp solid black dividers, with no shadows or corners */
.windows {
  padding: 0;
  background: var(--window-bg);
  border: 2px solid var(--border-bg);
}
.split { gap: 0; }
.split.h > .split-child + .split-child { border-left: 2px solid var(--border-bg); }
.split.v > .split-child + .split-child { border-top: 2px solid var(--border-bg); }
.window, .window.inactive, .window.active,
.window.active:has(> .dash-top .dash-state-focus),
.window.active:has(> .dash-top .dash-state-editing) {
  border: 0; border-radius: 0; box-shadow: none; outline: 0;
  --surface-pane: var(--window-bg);
  --surface-chrome: var(--window-bg);
  --surface-sunken: var(--window-bg);
  --surface-raised: var(--window-bg);
  --surface-select: var(--hl-line-bg);
  --edge: var(--border-bg);
  --edge-soft: var(--border-soft-bg);
  background: var(--window-bg);
}
/* inactive panes stay crisp black ink on white, never washed out */
.window.inactive {
  --text-strong: var(--default-fg);
  --text-body: var(--default-fg);
  --text-soft: var(--dim-fg);
  --accent: var(--accent-fg);
}

/* frame bar: white strip with a heavy bottom rule and boxed tabs */
.echo-bar {
  background: var(--window-bg);
  color: var(--default-fg);
  border-bottom: 2px solid var(--border-bg);
  --text-faint: var(--default-fg);
  --text-dim: var(--dim-fg);
}
.ml-tabs { gap: 4px; }
.ml-tab {
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
  padding: 2px 9px;
  text-transform: none;
  letter-spacing: 0;
  font-weight: 500;
}
.ml-tab:hover { background: var(--hl-line-bg); color: var(--default-fg); }
.ml-tab-on, .ml-tab-on:hover {
  background: var(--default-fg);
  color: var(--window-bg);
  border-color: var(--default-fg);
  font-weight: 600;
}

/* pane headers: serif italic titles over a crisp rule; thick rule on active */
c-headerline, .dash-persistent, .window.active c-headerline.dash-persistent,
.buffer-header, .dash-top {
  background: var(--window-bg);
  color: var(--default-fg);
  border-top: 0; border-bottom: 0; box-shadow: none;
  --dash-ink: var(--default-fg);
}
c-headerline, c-headerline.dash-persistent {
  border-bottom: 1px solid var(--border-bg);
}
.window.inactive c-headerline, .window.inactive c-headerline.dash-persistent {
  color: var(--dim-fg);
  --dash-ink: var(--dim-fg);
}
.window.active c-headerline, .window.active c-headerline.dash-persistent {
  border-top: 3px solid var(--border-bg);
  border-bottom: 2px solid var(--border-bg);
  color: var(--default-fg);
  --dash-ink: var(--default-fg);
}
.dash-persistent .dseg-chat-title .dseg-v {
  font-family: var(--font-serif);
  font-style: italic;
  font-weight: 600;
  text-transform: none;
  letter-spacing: 0;
}
.dash-persistent .dseg-chat-title.dseg-title-mono .dseg-v {
  font-family: var(--font-mono);
  font-style: normal;
  font-weight: 700;
}
.dash-persistent .dseg-chat-title::after {
  border-radius: 0;
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
}
.buffer-header {
  border-bottom: 1px solid var(--border-bg);
  font-weight: 700;
  letter-spacing: 0;
}

/* view tabs: white boxes with 1px black frame; active tab inverts to black */
.c-tabs { gap: 4px; border-bottom: 1px solid var(--border-bg); }
.c-tab {
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
  padding: 2px 9px;
  border-radius: 0;
  font-weight: 500;
}
.c-tab:hover { background: var(--hl-line-bg); color: var(--default-fg); }
.c-tab-on, .c-tab-on:hover {
  background: var(--default-fg);
  color: var(--window-bg);
  border-color: var(--default-fg);
  font-weight: 600;
}
.c-tab-on .c-tab-key { color: var(--window-bg); }
.c-tab .c-badge {
  border-radius: 0;
  border: 1px solid currentColor;
  background: transparent;
  color: inherit;
}
.dseg-tabs .c-tab {
  border: 1px solid var(--border-bg);
  padding: 1px 7px;
}

/* mode line: white bar ruled off the pane, with boxed status fields */
.modeline, .window.active .modeline {
  padding: 3px 8px;
  gap: 8px;
  background: var(--window-bg);
  color: var(--default-fg);
  border-top: 1px solid var(--border-bg);
  letter-spacing: 0;
}
.window.inactive .modeline { color: var(--dim-fg); }
.window.active .modeline {
  border-top: 2px solid var(--border-bg);
  color: var(--default-fg);
}
.modeline *, .window.active .modeline * { color: inherit; opacity: 1; }
.modeline .ml-dot { background: currentColor; }
.modeline .ml-dot.modified { background: var(--warn-fg); }
.modeline .ml-pos, .modeline .ml-mode, .modeline .ml-fact {
  border: 1px solid currentColor;
  padding: 0 5px;
  line-height: 1.4;
}
.window.active .modeline .ml-mode {
  background: var(--default-fg);
  color: var(--window-bg);
  border-color: var(--default-fg);
  font-weight: 600;
}

/* echo area: the Genera inverted command-processor bar */
.echo-area {
  background: var(--default-fg);
  color: var(--window-bg);
  border-top: 2px solid var(--border-bg);
  border-bottom: 1px solid var(--border-bg);
  --text-strong: var(--window-bg);
  --text-body: var(--window-bg);
  --text-faint: color-mix(in srgb, var(--window-bg) 82%, var(--default-fg));
  --text-dim: color-mix(in srgb, var(--window-bg) 82%, var(--default-fg));
  --accent: var(--window-bg);
  --surface-sunken: var(--default-fg);
}
.echo-area .echo { background: var(--default-fg); color: var(--window-bg); }
.echo-area c-action-key { color: var(--window-bg); font-weight: 700; }
.echo-area .ml-do, .echo-area .echo-hint { color: color-mix(in srgb, var(--window-bg) 82%, var(--default-fg)); }

/* buffer footer and lists */
.buffer-footer {
  background: var(--window-bg);
  border-top: 1px solid var(--border-bg);
  color: var(--default-fg);
}
.blocks-scroll:has(> .semantic-list, > .semantic-list-header, > .c-list-view, > .block-list-root > .semantic-list) {
  padding: 0 0 4px;
}
c-list.semantic-list { padding: 0 4px; }
.semantic-list-header {
  padding: 2px 7px;
  border-bottom: 1px solid var(--border-bg);
  font-weight: 700;
  color: var(--default-fg);
}
.semantic-item.selected {
  background: var(--hl-line-bg);
  border-left-color: var(--border-bg);
}
.semantic-item > [field='tags'] > * {
  border-radius: 0;
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
}

/* chat transcript: clean rules, square buttons, inverted primary actions */
.ag-user {
  background: var(--window-bg);
  border: 1px solid var(--border-bg);
  border-left: 3px solid var(--border-bg);
  border-radius: 0;
}
.ag-tool, .ag-thought, .ag-perm, .ag-question {
  background: var(--window-bg);
  border: 1px solid var(--border-bg) !important;
  border-radius: 0;
}
.ag-dot { border-radius: 50%; }
.ag-kind {
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
  border-radius: 0;
  font-weight: 600;
}
.ag-btn, .c-action {
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
  border-radius: 0;
}
.ag-btn:hover, .c-action:hover, .ag-btn.allow {
  background: var(--default-fg);
  color: var(--window-bg);
  border-color: var(--default-fg);
}
.ag-inputrow {
  background: var(--window-bg);
  border-top: 1px solid var(--border-bg);
}
.ag-prose code, .ag-prose pre {
  border: 1px solid var(--border-bg);
  background: var(--agent-code-bg);
  border-radius: 0;
}
.ag-prose th, .ag-prose td { border-color: var(--border-bg); }
.ag-prose img { border-radius: 0; border: 1px solid var(--border-bg); }

/* prompts, menus, and transients: flat framed panels with inverted selection */
.mb-panel, .app-menu, .app-submenu {
  background: var(--window-bg);
  border: 2px solid var(--border-bg);
  border-radius: 0;
  box-shadow: none;
}
.mb-panel.mb-geom-minibuffer,
.mb-panel.mb-geom-panel,
.mb-panel.mb-geom-window {
  border: none;
  border-top: 2px solid var(--border-bg);
  border-radius: 0;
  box-shadow: none;
}
.mb-head, .mb-sep, .transient-head, .transient-group-title {
  border-color: var(--border-bg);
}
.mb-preview { border-left: 2px solid var(--border-bg); }
.mb-label-row .mb-tabs .c-tab, .mb-head .mb-tabs .c-tab {
  color: var(--default-fg);
}
.mb-label-row .mb-tabs .c-tab-on, .mb-head .mb-tabs .c-tab-on {
  background: var(--default-fg);
  color: var(--window-bg);
  border-color: var(--default-fg);
  box-shadow: none;
  font-weight: 600;
}
.mb-panel:not(.palette) .mb-input-row,
.mb-panel:not(.palette) .mb-input-row.selected {
  background: var(--default-fg);
  color: var(--window-bg);
  border-top: 1px solid var(--border-bg);
}
.mb-panel:not(.palette) .prompt {
  color: var(--window-bg);
}
.mb-panel:not(.palette) .mb-input-row .mb-input .cursor {
  background: var(--window-bg);
  color: var(--default-fg);
}
.mb-panel.palette .mb-input-row.selected {
  background: var(--hl-line-bg);
  color: var(--default-fg);
}
.mb-panel .mb-cand.selected,
.mb-panel .mb-preview.mb-rail.focused .mb-rail-row.selected,
.mb-panel .transient-item.selected {
  background: var(--default-fg);
  color: var(--window-bg);
  border-left-color: var(--default-fg);
}
/* beat editor.css's :not([class*='f-group-color-']) and face classes on inverted rows */
.mb-panel .mb-cand.selected .mb-label,
.mb-panel .mb-cand.selected .mb-label:not([class*='f-group-color-']),
.mb-panel .mb-cand.selected .mb-label[class*='f-'],
.mb-panel .mb-preview.mb-rail.focused .mb-rail-row.selected .mb-rail-name,
.mb-panel .transient-item.selected .transient-description,
.mb-panel .transient-item.selected .transient-value {
  color: var(--window-bg);
}
.mb-panel .mb-cand.selected .mb-hint,
.mb-panel .mb-cand.selected .mb-hint *,
.mb-panel .mb-preview.mb-rail.focused .mb-rail-row.selected .mb-rail-hint {
  color: color-mix(in srgb, var(--window-bg) 82%, var(--default-fg));
}
/* unfocused column keeps a non-inverted highlight with readable ink */
.mb-panel .mb-body.rail-focus .mb-cand.selected,
.mb-panel .mb-rail:not(.focused) .mb-rail-row.selected {
  background: var(--hl-line-bg);
  color: var(--default-fg);
  border-left-color: var(--border-bg);
}
.mb-panel .mb-body.rail-focus .mb-cand.selected .mb-label,
.mb-panel .mb-body.rail-focus .mb-cand.selected .mb-label:not([class*='f-group-color-']),
.mb-panel .mb-body.rail-focus .mb-cand.selected .mb-label[class*='f-'],
.mb-panel .mb-rail:not(.focused) .mb-rail-row.selected .mb-rail-name {
  color: var(--default-fg);
}
.mb-panel .mb-body.rail-focus .mb-cand.selected .mb-hint,
.mb-panel .mb-body.rail-focus .mb-cand.selected .mb-hint *,
.mb-panel .mb-rail:not(.focused) .mb-rail-row.selected .mb-rail-hint {
  color: var(--dim-fg);
}
.transient-key, .transient-legend-key, .transient-chip {
  border: 1px solid var(--border-bg);
  background: var(--window-bg);
  color: var(--default-fg);
  border-radius: 0;
  font-weight: 700;
}
.transient-item.selected .transient-key {
  background: var(--window-bg);
  color: var(--default-fg);
  border-color: var(--window-bg);
}
")
(define-theme-skin! "symbolics" symbolics-theme-skin)
(define-theme-skin! "symbolics-dark" symbolics-theme-skin))

(define (define-theme-pair! light dark)
  (set! *theme-pairs*
        (cons (cons light dark)
              (filter (lambda (p) (not (or (member (car p) (list light dark))
                                           (member (cdr p) (list light dark)))))
                      *theme-pairs*))))

(define-theme-pair! "paper" "paper-night")
(define-theme-pair! "compos" "compos-dark")
(define-theme-pair! "dos" "dos-dark")
(define-theme-pair! "emacs" "emacs-dark")
(define-theme-pair! "symbolics" "symbolics-dark")

;; the canonical light (DARK? #f) or dark (DARK? #t) theme of NAME: its
;; pair, else NAME itself when it already is that, else paper or paper-night
(define (theme-variant name dark?)
  (let ((pair (find (lambda (p) (or (equal? (car p) name) (equal? (cdr p) name))) *theme-pairs*)))
    (cond (pair (if dark? (cdr pair) (car pair)))
          ((and name (assoc name *themes*) (eq? (theme--dark? name) dark?)) name)
          (dark? "paper-night")
          (else "paper"))))

;; (TO . FROM): the last brightness switch. Switching back from TO goes to
;; FROM, so a theme with no pair is not lost on a round trip.
(define *theme-return* #f)

(define (theme-for-brightness dark?)
  (let ((current (theme-current)))
    (if (and (pair? *theme-return*)
             (equal? (car *theme-return*) current)
             (assoc (cdr *theme-return*) *themes*)
             (eq? (theme--dark? (cdr *theme-return*)) dark?))
        (cdr *theme-return*)
        (theme-variant current dark?))))

(define (theme--switch-brightness! dark? &optional quiet)
  (let ((current (theme-current))
        (name (theme-for-brightness dark?)))
    (if (equal? name current)
        (unless quiet (message (string-append "Already on " name)))
        (begin
          (set! *theme-return* (cons name current))
          (history-push! 'theme name)
          (load-theme name)))))

;; the theme goes to its light or dark variant, with no message when it
;; already is one: what theme-follow-system calls
(define (theme-brightness! dark?) (theme--switch-brightness! (and dark? #t) #t))

(define-command "light-theme" "Switch to this theme's canonical light variant"
  (lambda () (theme--switch-brightness! #f)))

(define-command "dark-theme" "Switch to this theme's canonical dark variant"
  (lambda () (theme--switch-brightness! #t)))

(catalog-meta! 'command "light-theme" 'domain 'faces 'effects '(write) 'aliases "light mode day mode bright theme")
(catalog-meta! 'command "dark-theme" 'domain 'faces 'effects '(write) 'aliases "dark mode night mode")

(define-command "load-theme" "Choose a color theme, previewing each as you move; RET keeps it"
  (lambda ()
    (let* ((frame (selected-frame))
           (own? (and (frame-local-in frame 'isolated) #t))
           (before (if own? (frame-theme frame) *current-theme*))
           (now (lambda () (if own? (frame-theme frame) *current-theme*))))
      (minibuffer-read-preview "Load theme: " (history-order 'theme (theme-names))
        (lambda (name)
          (debounce! "theme-preview" theme-preview-ms theme--preview! (list name frame)))
        (lambda (name)
          (let ((n (string-trim name)))
            (history-push! 'theme n)
            (load-theme n)))
        (lambda ()
          (when (and (or own? before) (not (equal? before (now))))
            (theme--put! before frame))
          (message (string-append "Kept theme " (or before *current-theme* ""))))))))

;;; boot: reapply the persisted theme choice (written by load-theme).
;;; A home with no choice yet boots into the design's warm dark.
(if (file-exists? (theme-file))
    (load (theme-file))
    (theme-apply! "paper-night"))

(category! 'faces)
(public! 'load-theme "(load-theme NAME) — switch color theme (persists)")
(public! 'theme-apply! "(theme-apply! NAME) — low level: put NAME's faces on every frame, ignoring frame isolation, without persisting; #t, or #f for no such theme. To switch theme, call load-theme")
(public! 'frame-theme-apply! "(frame-theme-apply! NAME [FRAME]) — FRAME wears NAME on its own; NAME #f gives it the global theme again")
(public! 'frame-theme "(frame-theme [FRAME]) -> the theme FRAME wears on its own, or #f")
(public! 'theme-current "(theme-current) -> the theme on screen in this frame")
(catalog-meta! 'function 'theme-current 'effects '(read))
(public! 'defface! "(defface! FACE ATTR VALUE ...) — a package's default face, attribute by attribute; an attribute the theme names wins. 'inherit names a face or a list of faces; 'priority orders overlapping overlays")
(public! 'face-clear! "(face-clear! FACE) — forget every attribute of FACE")
(public! 'theme-faces "(theme-faces NAME) -> the theme's face specs")
(public! 'define-theme-skin! "(define-theme-skin! NAME CSS) — the stylesheet NAME wears beside its faces; a theme load installs exactly one")
(public! 'theme-skin "(theme-skin NAME) -> the CSS NAME wears, or \"\" for a theme with no skin")
(public! 'theme-dark? "(theme-dark?) -> #t when the current theme has a dark default background")
(public! 'face-color "(face-color FACE ATTR) -> the value FACE wears now, theme first and the package default after; #f when neither names ATTR")
(public! '*themes* "The theme registry: ((name . spec) ...)")

(catalog-meta! 'function "theme-dark?" 'domain 'faces 'effects '(read))
(catalog-meta! 'function "face-color" 'domain 'faces 'effects '(read))
(public! 'set-face-attribute! "(set-face-attribute! FACE KEY VALUE ...) — set the face's attributes from key-value pairs")
(public! 'face-batch! "(face-batch! OPS) — apply a list of face changes as one change: (clear FACE) forgets a face, (set FACE KEY VALUE ...) merges attributes. The page renders once, after the last one")
(public! 'frame-ui-zoom "(frame-ui-zoom [FRAME]) — the 'ui zoom FRAME keeps on its own, or #f when it follows ui-scale")
(public! 'frame-faces-set! "(frame-faces-set! OPS SKIN [FRAME]) — lay face-batch! OPS and a SKIN stylesheet over the global faces for FRAME alone; OPS #f gives the frame the global faces again")
(public! 'face-attribute "(face-attribute FACE ATTR) -> the value FACE sets for ATTR, or #f. Inheritance is resolved by the display, not here")
(public! 'face-list "(face-list) -> the names of every face the editor holds")
(public! 'define-style! "(define-style! NAME CSS) — register a stylesheet the page renders; modes ship their own CSS with this")
(public! 'style-css "(style-css NAME) -> the stylesheet NAME wears now, or \"\" when nothing registered one")
(for-each (lambda (name) (catalog-meta! 'function name 'domain 'faces 'effects '(write)))
          '("set-face-attribute!" "face-clear!" "face-batch!" "frame-faces-set!" "define-style!"))
(for-each (lambda (name) (catalog-meta! 'function name 'domain 'faces 'effects '(read)))
          '("face-attribute" "face-list" "style-css"))
(public! 'theme-names "(theme-names) -> the names of every defined theme, in registry order")
(public! 'define-theme-pair! "(define-theme-pair! LIGHT DARK) — the canonical light and dark themes of one family")
(public! 'theme-variant "(theme-variant NAME DARK?) -> NAME's canonical dark (DARK? #t) or light theme: its pair, else NAME when it already is that, else paper or paper-night")
(public! 'theme-brightness! "(theme-brightness! DARK?) — load the current theme's canonical dark or light variant, quietly when it already is one")
(catalog-meta! 'function "define-theme-pair!" 'domain 'faces 'effects '(write))
(catalog-meta! 'function "theme-variant" 'domain 'faces 'effects '(read))
(catalog-meta! 'function "theme-brightness!" 'domain 'faces 'effects '(write display))
(catalog-meta! 'function "theme-names" 'domain 'faces 'effects '(read))

;; effects stamps for the names declared above without one, so
;; eval-scheme-read takes or refuses them by what they do
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(read)))
  '(theme-faces theme-skin frame-theme))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write display)))
  '(frame-theme-apply! load-theme theme-apply!))
(for-each (lambda (n) (catalog-meta! 'function (symbol->string n) 'effects '(write)))
  '(defface! define-theme-skin!))

;;; Catalog stamps for the names the docs and skills teach (the effects audit of 2026-11-26).
(domain! 'faces)
(effects! '(write))
(public! 'define-theme "(define-theme NAME FACES) — define a color theme")
