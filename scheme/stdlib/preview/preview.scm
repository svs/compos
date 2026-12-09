;;; preview.scm — a buffer rendered instead of shown as source.
;;;
;;; `C-c C-v` toggles the rendered page. The renderer comes from the file
;;; extension, or from a buffer-local a generated buffer sets. `C-c C-a`
;;; runs an HTML buffer as an app instead: its own scripts, its own
;;; storage, and the files beside it.
;;;
;;; The frontend draws the page and reports the source byte a click landed
;;; on. This file decides what that means for point. Row motion is not
;;; here: the client measures where the rows begin (the wrap map), and the
;;; line commands in editor.scm read it.

(domain! 'interaction)
(effects! '(write))

(domain! 'ui)
(effects! '(write))

;;; --- rendered page typography -----------------------------------------------

;; The theme's own stacks, so a theme's fonts and theme-monospace reach
;; rendered pages too.
(define *preview-serif* "var(--font-serif)")
(define *preview-mono* "var(--font-mono)")

;; An HTML page renders in a frame of its own, where the theme's CSS
;; variables do not reach, so the 'preview face carries real names: the
;; theme's own serif or mono family, else the built-in stack. With
;; theme-monospace on, every page takes the mono one.
(define (preview--face-family v)
  (let* ((all-mono? (and (boundp 'theme-monospace) theme-monospace))
         (var? (string-prefix? "var(" v)))
    (if (not (or var? all-mono?))
        v
        (let* ((mono? (or all-mono? (string-contains? (string-downcase v) "mono")))
               (theme (face-attribute (if mono? 'mono 'serif) 'family)))
          (if (and (string? theme) (> (string-length theme) 0))
              theme
              (if mono? "'IBM Plex Mono',ui-monospace,Menlo,monospace" "Spectral,Georgia,serif"))))))

(define (preview--refresh-family! . _)
  (set-face-attribute! 'preview 'family (preview--face-family preview-font-family)))

(add-hook! 'theme-monospace-hook 'preview--refresh-family!)

;; Rows draw on the text surface, so they read the settings themselves.
(define (preview--repaint-buffer! buf)
  (when (buffer-local-value 'preview-rows buf)
    (preview--rows-look! buf)))

(define (preview--repaint-rows!)
  (buffer-invalidate-all! 'preview-rows preview--repaint-buffer!))

(defcustom 'preview-font-family *preview-serif*
  "Font family for rendered preview pages."
  'group 'preview
  'set (lambda (v) (set-face-attribute! 'preview 'family (preview--face-family v))))

(defcustom 'preview-font-size ""
  "Font size for rendered preview pages. Empty means the default face's size."
  'group 'preview
  'set (lambda (v)
         (set-face-attribute! 'preview 'size v)
         (preview--repaint-rows!)))

(defcustom 'preview-measure "33em"
  "Maximum line length for rendered preview pages."
  'group 'preview
  'set (lambda (v) (set-face-attribute! 'preview 'measure v)))

(set-face-attribute! 'preview
  'family (preview--face-family preview-font-family)
  'size preview-font-size
  'measure preview-measure)

;; The type of a rendered page is one choice, "mono" or "serif", and every
;; rendered page takes it: the renderer bakes the preview face into the page,
;; so a buffer cannot hold a type of its own. Each choice carries its own
;; measure, because a monospace character is wider and the same character
;; count needs more em. Both read at the default face's size.
(define (preview-typography)
  (if (string-contains? (string-downcase preview-font-family) "mono") "mono" "serif"))

(define (preview-typography! view)
  (let ((mono? (equal? view "mono")))
    (customize-set! 'preview-font-family (if mono? *preview-mono* *preview-serif*))
    (customize-set! 'preview-measure (if mono? "42em" "33em"))
    (preview--repaint-rows!)
    view))

(define-command "preview-font-toggle"
  "Switch rendered preview pages between serif and monospace"
  (lambda ()
    (let ((view (if (equal? (preview-typography) "mono") "serif" "mono")))
      (preview-typography! view)
      (message (string-append "rendered pages: "
                             (if (equal? view "mono") "monospace" "serif"))))))

(public! 'preview-font-toggle
  "(run-command \"preview-font-toggle\") — flip rendered pages between serif and monospace")

(define-command "preview-monospace"
  "Toggle monospace in rendered preview pages, for morg and every other preview"
  (lambda () (run-command "preview-font-toggle")))
(public! 'preview-typography
  "(preview-typography) — the type rendered pages use now: \"mono\" or \"serif\"")
(public! 'preview-typography!
  "(preview-typography! VIEW) — set the type of every rendered page: \"mono\" or \"serif\"")

;; preview-mode: render the buffer instead of showing its source.
;; Renderer picked by *preview-renderers* (extension -> renderer); the
;; frontend knows "html" and "markdown". Add your own:
;;   (set! *preview-renderers* (cons '(".rst" "markdown") *preview-renderers*))
(define *preview-renderers*
  '((".html" "html") (".htm" "html") (".svg" "html")
    (".md" "rows") (".markdown" "rows") (".org" "markdown")
    (".txt" "markdown")))

;; "rows": Markdown drawn in place on the editable surface. The page is the
;; buffer's own rows with the markup stepped back, the preview typography,
;; inline pictures and cards, and the browser's caret. "markdown" is the
;; older page in an iframe, which cannot hold a native caret; a saved
;; buffer that still names it gets the rows.
(define (preview--markdown-file? name)
  (or (string-suffix? ".md" name) (string-suffix? ".markdown" name)))

(define (preview--rows-on! buf)
  ;; runtime state of the rows: never saved with the desktop. The mode
  ;; list is what persists, and setup rebuilds the paint from it. The saved
  ;; source look must persist because face-remap contains the drawn look.
  (desktop-skip! buf 'preview-rows)
  (desktop-skip! buf 'markdown-paint)
  ;; Migrate buffers that marked the source look as runtime state.
  (buffer-set-local! buf 'desktop-skip-locals
    (remove (lambda (key) (equal? key 'preview-rows-saved))
            (or (buffer-local-value 'desktop-skip-locals buf) '())))
  (buffer-set-local! buf 'render-mode #f)
  ;; the look the rows replace comes back exactly when they go
  (unless (buffer-local-value 'preview-rows-saved buf)
    (buffer-set-local! buf 'preview-rows-saved
      (list (or (buffer-local-value 'face-remap buf) '())
            (or (buffer-local-value 'style buf) #f))))
  (buffer-set-local! buf 'preview-rows #t)
  (buffer-set-local! buf 'plain-source #f)
  (markdown-paint-on! buf)
  (preview--rows-look! buf))

;; the page's typography on the rows. writing-mode calls this too after its
;; own setup, so the page's look wins while the rows are on.
(define (preview--rows-look! buf)
  ;; the type is the page's; the width stays writing-mode's
  (face-remap-in! buf 'default
    (list 'family preview-font-family 'size preview-font-size 'line-height "1.7")))

;; Old desktops did not save preview-rows-saved. Restore then captured the
;; rendered font as the source font. That exact remap belongs to preview, so
;; teardown removes it and lets the source font below it show again.
(define (preview--own-default? entry)
  (and (equal? (car entry) 'default)
       (let ((attrs (cadr entry)))
         (and (equal? (plist-get attrs 'family) preview-font-family)
              (equal? (plist-get attrs 'size) preview-font-size)
              (equal? (plist-get attrs 'line-height) "1.7")))))

(define (preview--source-remap saved)
  (filter (lambda (entry) (not (preview--own-default? entry))) saved))

(define (preview--rows-off! buf)
  (buffer-set-local! buf 'preview-rows #f)
  (buffer-set-local! buf 'plain-source #t)
  (markdown-paint-off! buf)
  ;; the plain faces come back: morg skipped its paint while the rows drew
  (when (buffer-derived-mode? buf "morg-mode")
    (morg-refontify! buf))
  (let ((saved (buffer-local-value 'preview-rows-saved buf)))
    (when saved
      (let ((source (preview--source-remap (car saved))))
        (buffer-set-local! buf 'face-remap source)
        (buffer-set-local! buf 'style (face-remap--css source)))
      (buffer-set-local! buf 'preview-rows-saved #f)
      ;; the saved remap predates a scale set while the rows were on
      (text-scale-sync! buf))))

;; One renderer draws a Markdown page: the tree-sitter engine. It draws
;; from the grammar's own tree, so it knows where every byte was drawn:
;; the caret lands on the byte it belongs to, and a click maps back to the
;; source. The Markdown grammars are built into the tree-sitter NIF, so
;; every Markdown page draws through this one engine.
(defgroup 'preview "Rendered pages.")

;; A generated buffer has no extension to read a renderer from, so it says
;; which renderer it wants in a buffer-local. Help docs are the case: the
;; text is markdown, the buffer is "*Help*", and C-c C-v must still toggle
;; between the source and the rendered page.
(define (preview-renderer-for name)
  (let ((r (or (buffer-local-value 'preview-renderer name)
               (let loop ((rs *preview-renderers*))
                 (if (null? rs)
                     #f
                     (if (string-suffix? (car (car rs)) name)
                         (cadr (car rs))
                         (loop (cdr rs))))))))
    (cond ((and (equal? r "markdown") (preview--markdown-file? name)) "rows")
          (r r)
          ;; the mode is the truth, not the name: a scratch or any other
          ;; unnamed morg buffer previews as rows like a .md file does
          ((or (buffer-derived-mode? name "morg-mode")
               (buffer-derived-mode? name "markdown-mode")) "rows")
          (else #f))))

;; A buffer whose rows disagree with its mode list heals: rows without the
;; mode go, the mode without rows draws. A restored desktop from before
;; the rows were runtime-only is the case.
(define (preview-heal! buf)
  ;; "rows" is a renderer, never a render mode
  (when (equal? (buffer-local-value 'render-mode buf) "rows")
    (buffer-set-local! buf 'render-mode #f))
  (when (buffer-derived-mode? buf "morg-mode")
    (buffer-set-local! buf 'plain-source (not (minor-mode-on? buf "preview-mode"))))
  (let ((on (minor-mode-on? buf "preview-mode"))
        (rows (equal? (buffer-local-value 'preview-rows buf) #t)))
    (cond ((and rows (not on)) (preview--rows-off! buf))
          ((and on (not rows) (equal? (preview-renderer-for buf) "rows"))
           (preview--rows-on! buf))
          ((and (not rows) (equal? (buffer-local-value 'markdown-paint buf) #t))
           (markdown-paint-off! buf)
           (when (buffer-derived-mode? buf "morg-mode")
             (morg-refontify! buf)))
          (else #f))))
(public! 'preview-heal! "(preview-heal! BUF) — make BUF's drawn rows agree with its preview-mode")

;; The csv files a rendered Markdown page reads: the :tangle target of each
;; csv fence, as a full path. The client stats them in its preview key, so a
;; changed file draws again. A change to the text keeps the list, not a draw.
(define (preview--fence-tangle info)
  (let loop ((ws (filter (lambda (w) (not (equal? w "")))
                         (string-split (string-replace info "\t" " ") " "))))
    (cond ((or (null? ws) (null? (cdr ws))) #f)
          ((equal? (car ws) ":tangle") (cadr ws))
          (else (loop (cdr ws))))))

(define (preview--csv-file buf target)
  (cond ((or (string-prefix? "/" target) (string-prefix? "~" target))
         (expand-path target))
        ((buffer-path buf)
         (expand-path (string-append (car (path-split (buffer-path buf))) target)))
        (else
         (expand-path (string-append (or (buffer-local-value 'default-directory buf) ".")
                                     "/" target)))))

(define (preview-csv-files buf)
  (if (not (string-contains? (buffer-text buf) "csv"))
      '()
      (filter (lambda (path) path)
       (map
        (lambda (block)
          (let* ((info (caddr block))
                 (words (string-split (string-trim info) " ")))
            (and (pair? words)
                 (equal? (string-downcase (car (string-split (car words) "\t"))) "csv")
                 (let ((target (preview--fence-tangle info)))
                   (and target (preview--csv-file buf target))))))
        (block-list buf)))))

(defvar '*preview-csv-hooks* '())

(define (preview--csv-sync! buf)
  (buffer-set-local! buf 'preview-csv-files (preview-csv-files buf)))

(define (preview--csv-on! buf)
  (preview--csv-off! buf)
  (preview--csv-sync! buf)
  (set! *preview-csv-hooks*
    (alist-put *preview-csv-hooks* buf
      (on-change! buf
        (lambda (pos inserted deleted source)
          (unless (equal? source "locals") (preview--csv-sync! buf)))
        'eager))))

(define (preview--csv-off! buf)
  (let ((old (assoc buf *preview-csv-hooks*)))
    (when old
      (remove-on-change! (cadr old))
      (set! *preview-csv-hooks*
        (alist-delete *preview-csv-hooks* buf)))))

(define (preview-mode--apply! buf)
  (let ((renderer (preview-renderer-for buf)))
    (if renderer
        (begin
          (if (equal? renderer "rows")
              (preview--rows-on! buf)
              (begin
                (when (buffer-local-value 'preview-rows buf) (preview--rows-off! buf))
                ;; a browse tab showing the page itself keeps the page
                (unless (equal? (buffer-local-value 'render-mode buf) "web")
                  (buffer-set-local! buf 'render-mode renderer))))
          (if (equal? renderer "markdown") (preview--csv-on! buf) (preview--csv-off! buf))
          (preview-tabs-sync! buf #t))
        ;; A renamed or restored buffer can lose its renderer. Remove the
        ;; stale mode entry instead of leaving an enabled mode that draws
        ;; nothing.
        (begin
          (buffer-set-local! buf 'minor-modes
            (remove (lambda (name) (equal? name "preview-mode"))
                    (or (buffer-local-value 'minor-modes buf) '())))
          (buffer-set-local! buf 'render-mode #f)))))

(define (preview-mode--teardown! buf)
  (when (buffer-local-value 'preview-rows buf) (preview--rows-off! buf))
  (preview--csv-off! buf)
  (buffer-set-local! buf 'preview-csv-files #f)
  (buffer-set-local! buf 'render-mode #f)
  (preview-tabs-sync! buf #f))

(register-minor-mode! "preview-mode" preview-mode--apply! preview-mode--teardown!)

(define-command "preview-mode" "Toggle rendered preview of the current buffer"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (equal? (buffer-local-value 'mode-name buf) "chat-mode")
          ;; A chat's rendered view is the rich transcript. Its own command
          ;; owns that view and its durable state.
          (run-command "chat-toggle-view")
          (if (minor-mode-on? buf "preview-mode")
              (begin
                (disable-minor-mode! buf "preview-mode")
                (preview-tabs-sync! buf #f)
                (message "Preview off"))
              (let ((renderer (preview-renderer-for buf)))
                (if renderer
                    (begin
                      (enable-minor-mode! buf "preview-mode")
                      (preview-heal! buf)
                      (preview-tabs-sync! buf #t)
                      (message
                        (string-append "Preview on (" renderer ") — C-c C-v toggles")))
                    (message "No preview renderer for this buffer"))))))))

;;; --- RET in a rendered page --------------------------------------------------
;;; RET edits source text. One press inserts one newline. The renderer decides
;;; whether Markdown shows that byte as a soft break or a block gap. Lists keep
;;; their editor behavior: a non-empty item continues, and an empty item ends.

;; A Morg page wears its two views as tabs in the window's header line:
;; raw, the source, and preview, the rendered page, the one shown lit.
;; C-c C-v toggles them. In the movement state the left and right arrows
;; take the raw and the preview tab; editing, they move point as ever.
(define (preview-tab-blocks on)
  (list (component 'ui/tabs
          (list 'class "preview-tabs"
                'tabs (list (list "preview-tab-raw" "raw" (not on))
                            (list "preview-tab-preview" "preview" on))))))

(define (preview-tabs-sync! buf on)
  (when (buffer-derived-mode? buf "morg-mode")
    (unless (buffer-local-value 'arrow-keys buf) (buffer-set-local! buf 'arrow-keys #t))
    (desktop-skip! buf 'header-line-blocks)
    (let ((blocks (preview-tab-blocks on)))
      (unless (equal? blocks (buffer-local-value 'header-line-blocks buf))
        (buffer-set-local! buf 'header-line-blocks blocks)
        (dashboard--sync! buf)))))

(define (preview-view! buf on)
  (unless (equal? on (minor-mode-on? buf "preview-mode"))
    (run-command "preview-mode")))

(define (preview-tab-step! on)
  (preview-view! (current-buffer) on)
  (editing-quit!))

;; a click on a tab reaches the page as a block click, not as a command
(add-hook! (list 'block-click 'preview-tabs)
  (lambda (buf id)
    (and (member id '("preview-tab-raw" "preview-tab-preview"))
         (buffer-exists? buf)
         (begin (with-current-buffer buf
                  (lambda () (preview-view! buf (equal? id "preview-tab-preview"))))
                #t))))

(define-command "preview-tab-raw" "Show the page's source"
  (lambda () (preview-view! (current-buffer) #f) (editing-quit!)))
(define-command "preview-tab-preview" "Show the rendered page"
  (lambda () (preview-view! (current-buffer) #t) (editing-quit!)))
(define-command "preview-tab-prev" "Show the raw tab; the client sends the arrow only in the movement state"
  (lambda () (preview-tab-step! #f))
  'modes '(morg-mode))
(define-command "preview-tab-next" "Show the preview tab; the client sends the arrow only in the movement state"
  (lambda () (preview-tab-step! #t))
  'modes '(morg-mode))
(define-key "morg-mode-map" "<left>" "preview-tab-prev")
(define-key "morg-mode-map" "<right>" "preview-tab-next")

(define (preview--morg-tabs!)
  (let ((buf (current-buffer)))
    (preview-tabs-sync! buf (minor-mode-on? buf "preview-mode"))))
(add-hook! 'morg-mode-hook 'preview--morg-tabs!)
(for-each (lambda (buf) (preview-tabs-sync! buf (minor-mode-on? buf "preview-mode")))
          (buffer-list))

(public! 'preview-tabs-sync! "(preview-tabs-sync! BUF ON) — a Morg BUF's raw and preview tabs in its header line, preview lit when ON")

;; A list item continues the list. An ordered item counts on; a bullet
;; repeats. The third value is the length of the marker, which says where
;; the item's own text starts.
(define (preview--next-marker line)
  (let ((bullet (re-match "^([ \t]*)([-*+])[ \t]+" line)))
    (if bullet
        (list (cadr bullet) (caddr bullet) (string-length (car bullet)))
        (let ((ordered (re-match "^([ \t]*)([0-9]+)([.)])[ \t]+" line)))
          (if ordered
              (list (cadr ordered)
                    (string-append
                      (number->string (+ 1 (string->number (caddr ordered))))
                      (list-ref ordered 3))
                    (string-length (car ordered)))
              #f)))))

;; RET on an item that has no text ends the list, the way every list editor
;; does: the marker goes, and the empty line becomes a block of its own.
(define (preview--list-newline! line item)
  (let* ((buf (current-buffer))
         (ls (line-start-position (line-number-at-pos (point))))
         (width (caddr item)))
    (if (equal? (string-trim (substring line width (string-length line))) "")
        (begin
          (buffer-replace-range! buf ls width "")
          (goto-char! ls))
        (insert! (string-append "\n" (car item) (cadr item) " ")))))

;; Every character inside a fence is literal, and a table row means nothing
;; once it is split, so RET keeps its plain meaning on those lines. The
;; fence is what morg-scan says it is, the one fence-aware scanner: a #
;; inside a fence and a fence inside a list agree with every other view.
(define (preview--literal-line? ls line)
  (or (re-match "^[ \t]*[|]" line)
      (let ((e (morg-entry-at (morg-scan (current-buffer)) ls)))
        (and e (member (morg-kind e) '(open close code)) #t))))

;; A rendered page the reader can type into. A read-only page — help, a
;; diff, a bookmark note — keeps the plain newline, and so does every
;; renderer that is not Markdown.
(define (preview--markdown-edit?)
  (let ((buf (current-buffer)))
    (and (equal? (buffer-local-value 'render-mode buf) "markdown")
         (not (buffer-read-only? buf)))))

(define (preview-newline!)
  (let* ((p (point))
         (ls (line-start-position (line-number-at-pos p)))
         (line (line-text)))
    (if (preview--literal-line? ls line)
        (insert! "\n")
        (let ((item (preview--next-marker line)))
          (if item
              (preview--list-newline! line item)
              (insert! "\n"))))))
(public! 'preview-newline!
  "(preview-newline!) — insert one newline in a rendered Markdown page"
  'interaction)

(define-command "preview-newline"
  "Insert one newline in a rendered page"
  (lambda ()
    (if (preview--markdown-edit?)
        (preview-newline!)
        (run-command "newline-or-send"))))

;; preview.scm loads after editor.scm, so this takes RET from the plain
;; newline and hands back to it for every buffer that is not a Markdown
;; preview. S-RET stays the soft line break.
(global-set-key "RET" "preview-newline")
(global-set-key "S-RET" "newline")

;; The page names the source byte of what the reader clicked or dragged:
;; every run of drawn text carries the byte it began at.
(define (preview-goto-pos! win pos extend)
  (mouse-select-window! win)
  (when extend (unless (mark) (set-mark! (point))))
  (unless extend (set-mark! #f))
  (goto-char! (max 0 (min pos (buffer-size (current-buffer))))))
(public! 'preview-goto-pos!
  "(preview-goto-pos! WIN POS EXTEND) — move to an exact preview source position"
  'interaction)

;; A click on a link in a rendered page. The client never follows the link
;; itself — it sends the href here, and Scheme says what the link means.
;; A link the editor owns reads "compos:VERB/ARGUMENT": a package claims a
;; verb with (add-hook! (list 'preview-link VERB) FN), the way it claims a
;; display rule; FN gets the argument. help.scm claims "def", which opens
;; the source of a name. An ordinary URL opens in the reader.

;; "compos:def/find-file" -> ("def" "find-file"). The argument keeps its own
;; slashes, so a qualified name survives the split.
(define (preview--link-parts href)
  (let* ((body (string-join (cdr (string-split href ":")) ":"))
         (parts (string-split body "/")))
    (list (car parts) (url-decode (string-join (cdr parts) "/")))))

;; A Markdown file link is a URL, so remove its query and fragment before
;; decoding it. Resolve a relative target beside the source buffer's file.
(define (preview--file-href href)
  (let* ((without-fragment (car (string-split href "#")))
         (without-query (car (string-split without-fragment "?")))
         (decoded (url-decode without-query)))
    (cond ((string-prefix? "file://localhost/" decoded)
           (substring decoded 16 (string-length decoded)))
          ((string-prefix? "file://" decoded)
           (substring decoded 7 (string-length decoded)))
          (else decoded))))

(define (preview--file-target source href)
  (let ((target (preview--file-href href)))
    (cond ((or (string-prefix? "/" target)
               (string-prefix? "~" target))
           (expand-path target))
          ((and (string? source) (buffer-path source))
           (let ((joined (string-append (car (path-split (buffer-path source)))
                                        target)))
             (if (remote-path? joined) joined (expand-path joined))))
          (else (expand-path target)))))

;;; --- insert document links --------------------------------------------------

(domain! 'documents)
(effects! '(write display))

(define (document-link--encode-target target)
  (re-replace-all "%2F" (url-encode target) "/"))

;; a Markdown document writes [LABEL](PATH), the path percent-encoded
;; with its separators kept. insert-file-link (goto-address.scm) asks
;; the mode for this.
(define (markdown-link-text path label)
  (string-append "[" label "](" (document-link--encode-target path) ")"))

(mode-link-syntax! "morg-mode" markdown-link-text)

;; the older name
(define-command "insert-document-link"
  "Choose a file and insert a link to it at point (the older name of insert-file-link)"
  (lambda () (run-command "insert-file-link")))

(domain! 'interaction)
(effects! '(write))

;; "path?line=12" -> 12; a link with no line -> #f
(define (preview--line-param href)
  (let ((g (or (re-groups "[?&]line=([0-9]+)" href 0)
               (re-groups "#L([0-9]+)(?:-L?[0-9]+)?$" href 0))))
    (and g
         (let ((n (string->number (substring-bytes href (car (nth 1 g)) (cadr (nth 1 g))))))
           (and (number? n) (> n 0) n)))))

;; A document follows the receiving frame by default. The explicit form
;; enters its chosen group first, then gives the document that membership.
;; A ?line= query lands point on that line, as a buffer link does.
(define (preview--follow-document! source href group)
  (let* ((target (preview--file-target source href))
         (fresh (not (buffer-known? target)))
         (buf (visit target group))
         (line (preview--line-param href)))
    ;; A reader who follows a link from the source keeps reading source:
    ;; the first-visit preview default gives way to the page they came from.
    (when (and fresh (buffer-exists? buf)
               (not (minor-mode-on? source "preview-mode"))
               (minor-mode-on? buf "preview-mode"))
      (disable-minor-mode! buf "preview-mode")
      (preview-tabs-sync! buf #f))
    ;; A reader who follows a link from a rendered page keeps reading
    ;; rendered pages.
    (when (and (buffer-exists? buf)
               (minor-mode-on? source "preview-mode")
               (not (minor-mode-on? buf "preview-mode"))
               (preview-renderer-for buf))
      (enable-minor-mode! buf "preview-mode")
      (preview-heal! buf))
    (when (and line (buffer-exists? buf))
      (with-current-buffer buf
        (lambda ()
          (goto-char! (line-start-position line))
          (recenter!))))
    buf))

(define (link-follow-to-group win href)
  (mouse-select-window! win)
  (let ((source (current-buffer)))
    (if (and (re-match "^[A-Za-z][A-Za-z0-9+.-]*:" href)
             (not (string-prefix? "file://" href)))
        (message "Only document links can follow to a group")
        (if (not (boundp 'group-read-or-create!))
            (message "Groups are not available")
            (group-read-or-create! "Follow document to group: "
              (lambda (group)
                (switch-to-group! group)
                (preview--follow-document! source href group)))))))

(define (preview-follow-link! win href)
  (mouse-select-window! win)
  (let ((source (current-buffer)))
    (cond
      ((string-prefix? "compos:" href)
       (let* ((parts (preview--link-parts href))
              (hook (list 'preview-link (car parts))))
         (if (pair? (hook-functions hook))
             (run-hook-with-args-until-success hook (cadr parts))
             (message (string-append "No handler for " href)))))
      ;; A rendered browse page keeps web navigation in its own tab.
      ;; Relative targets resolve against the current page, not local files.
      ((and (equal? (buffer-local-value 'mode-name source) "browse-mode")
            (boundp 'browse)
            (boundp 'url-resolve)
            (buffer-local-value 'browse-url source)
            (or (string-prefix? "http://" href)
                (string-prefix? "https://" href)
                (not (re-match "^[A-Za-z][A-Za-z0-9+.-]*:" href))))
       (let ((url (url-resolve href (buffer-local-value 'browse-url source))))
         ;; an index keeps its place: the link opens beside it, as its child
         (cond ((and (boundp 'browse-goto-fragment!) (browse-goto-fragment! source url)) #t)
               ((and (minor-mode-on? source "index-mode") (boundp 'browse-beside!))
                (browse-beside! url source))
               (else (browse url)))))
      ;; a page that asks for it (mail: its buttons need the reader's
      ;; login) opens web links in the group's own browser window
      ((and (or (string-prefix? "http://" href)
                (string-prefix? "https://" href))
            (eq? (buffer-local-value 'preview-web-links source) 'browser)
            (boundp 'tab-open))
       (tab-open href)
       (message (string-append "opened in the browser: " href)))
      ((and (or (string-prefix? "http://" href)
                (string-prefix? "https://" href))
            (boundp 'browse))
       (browse href))
      ((string-prefix? "file://" href)
       (preview--follow-document! source href (frame-group)))
      ((re-match "^[A-Za-z][A-Za-z0-9+.-]*:" href)
       (message (string-append "No handler for " href)))
      (else
        (preview--follow-document! source href (frame-group))))))

(public! 'preview-follow-link!
  "(preview-follow-link! WIN HREF) — follow a link a reader clicked in a rendered page"
  'interaction)
(public! 'link-follow-to-group
  "(link-follow-to-group WIN HREF) — choose or name a group, then follow the document link there"
  'interaction)
(catalog-meta! 'function "preview-follow-link!" 'domain 'interaction 'effects '(write))
(catalog-meta! 'function "link-follow-to-group" 'domain 'interaction 'effects '(write display))

;;; --- apps --------------------------------------------------------------
;;; preview-mode renders a page the way eww does: themed, and inert. An app
;;; needs the opposite. It keeps the colours the author wrote, it runs its
;;; own JavaScript, it keeps its own storage, and it loads the files beside
;;; it. So an app window draws a frame on the app origin — a different port,
;;; which the browser reads as a different origin — and that origin serves
;;; this buffer's live text plus the directory its file lives in.
;;;
;;; The two are separate commands on purpose. A downloaded .html that you
;;; open to read must not run anything; `C-c C-v` reads it, `C-c C-a` runs
;;; it, and the difference is a key you press.

(define (app-buffer? buf) (equal? (buffer-local-value 'render-mode buf) "app"))

;; the client reloads an app when this number changes, and at no other time:
;; a keystroke must not restart the app you are typing at
(define (app-reload! buf)
  (buffer-set-local! buf 'app-generation
                     (+ 1 (or (buffer-local-value 'app-generation buf) 0))))

;; DATA goes into the running app with no reload: the page gets a message
;; event whose data is (compos "message" data DATA). A page that loads
;; later reads the buffer as it is then, so it is not sent the message.
(define (app-post! buf data)
  (let ((n (+ 1 (or (buffer-local-value 'app-message-count buf) 0))))
    (buffer-set-local! buf 'app-message-count n)
    (buffer-set-local! buf 'app-message (json-encode (list 'n n 'data data)))))

(define (preview-app-buffers)
  (let loop ((bs (buffer-list)) (acc '()))
    (cond ((null? bs) (reverse acc))
          ((app-buffer? (car bs)) (loop (cdr bs) (cons (car bs) acc)))
          (else (loop (cdr bs) acc)))))

;; An app talks back to the package that made it through one door. The
;; app server hands GET, PUT and POST on the page's relative URL
;; _compos/app to this function as data. A package keys one handler on
;; 'app-request, (add-hook! '(app-request NAME) FN); FN answers (STATUS
;; BODY) for a buffer of its own and #f for any other. The first answer
;; wins; no answer is a 404.
(define (app-request buf method body)
  (or (run-hook-with-args-until-success 'app-request buf method body)
      (list 404 (json-encode (list 'error "No package answers for this app.")))))

(define-command "app-preview" "Run the current buffer as an HTML app"
  (lambda ()
    (let ((buf (current-buffer)))
      (if (app-buffer? buf)
          (begin
            (buffer-set-local! buf 'render-mode #f)
            (message "App off"))
          (begin
            (app-reload! buf)
            (buffer-set-local! buf 'render-mode "app")
            (message "App on — C-g gives the keyboard back, C-c C-a stops it"))))))

(define-command "app-reload" "Reload every running app"
  (lambda ()
    (let ((bs (preview-app-buffers)))
      (for-each app-reload! bs)
      (message (string-append "Reloaded " (number->string (length bs)) " app(s)")))))

;; a save is the reload signal: you save the buffer, the app runs the new
;; code. The app server reads buffers, not files, so an unsaved edit in a
;; sibling file shows on the next reload too. An app that writes its own
;; source (html-edit) keeps its page.
(define (preview--after-save-hook!)
  (for-each (lambda (b) (unless (buffer-local-value 'app-keep-on-save b) (app-reload! b)))
            (preview-app-buffers)))

(add-hook! 'after-save-hook 'preview--after-save-hook!)

;;; --- the preview is the default view of a Markdown file -----------------------
;;; The first visit of a .md file opens the rendered page; C-c C-v shows the
;;; source. The mode belongs to the user: the default is applied once per
;;; buffer, so a buffer the user switched to source stays source on the next
;;; visit, and a restored buffer keeps the modes it was saved with. The
;;; 'preview-defaulted local is saved with the desktop and records the once.
;;; An agent's visit is context, not a view, and decides nothing.
(define (preview--visit-default! buf)
  (when (and (string? buf)
             (preview--markdown-file? buf)
             (not (buffer-local-value 'preview-defaulted buf))
             (not (agent-edit-author? (current-edit-author))))
    (buffer-set-local! buf 'preview-defaulted #t)
    (when (and (not (minor-mode-on? buf "preview-mode"))
               (preview-renderer-for buf))
      (enable-minor-mode! buf "preview-mode")
      (preview-heal! buf)
      (preview-tabs-sync! buf #t))))

(define (preview--find-file-hook!) (preview--visit-default! (current-buffer)))
(add-hook! 'find-file-hook 'preview--find-file-hook!)

;; a restored buffer carries the user's choice; it takes no default
(define (preview--restore-hook! buf)
  (when (and (string? buf) (preview--markdown-file? buf))
    (buffer-set-local! buf 'preview-defaulted #t)))
(add-hook! 'buffer-restore-hook 'preview--restore-hook!)
;; buffers open before this loads were already visited
(for-each preview--restore-hook! (buffer-list))

;;; --- whitespace-mode ---------------------------------------------------------
;;; A rendered page hides the newline the author typed, so a reader cannot
;;; see where a line ends, and a caret that moves across one looks like it
;;; jumped. Draw the newline, muted, where it is. Emacs answers the same
;;; question with the same mode name.

(define (whitespace--apply! buf)
  (buffer-set-local! buf 'whitespace-mode #t))

(define (whitespace--teardown! buf)
  (buffer-set-local! buf 'whitespace-mode #f))

(register-minor-mode! "whitespace-mode" whitespace--apply! whitespace--teardown!)

(define-command "whitespace-mode" "Toggle the newline and space marks"
  (lambda ()
    (if (toggle-minor-mode! "whitespace-mode")
        (message "whitespace-mode enabled")
        (message "whitespace-mode disabled"))))

(define-key "mode-specific-map" "C-v" "preview-mode")
(define-key "mode-specific-map" "C-a" "app-preview")
(define-key "mode-specific-map" "C-r" "app-reload")
