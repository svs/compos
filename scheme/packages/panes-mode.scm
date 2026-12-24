;;; panes-mode.scm --- the window model (panes.scm) on the frame.
;;;
;;; One layout per (frame, group). The applier lays the frame out as the
;;; model says: one window on screen per pane, in a row, with the pane's
;;; share of the width; every other window waits behind its pane with its
;;; stack, its point and its history. Every door asks the one policy:
;;; a visit, a display, a quit, a kill, a rename, a group switch.
;;;
;;;   M-x panes-adopt    read the frame as it stands into the model
;;;
;;; The model is the only window system: it is always on.

(require 'panes)
(require 'groups)
(require 'window-log)
(require 'window)
(require 'components)
;; make-list draws the layout previews. An autoload at the first draw
;; registers its file after the boot and starts a second apropos build.
(require 'emacs-names)

(domain! 'windows)
(effects! '(write display))

;; a new model window's key is a fresh frame window id
(set! panes-key-source window-id-new!)
(define panes--applying #f)

;;; --- the store: one layout per (frame, group) -----------------------------------

(define (panes--store)
  "The layouts of this frame, ((GROUP LAYOUT) ...), from its frame-local
   panes-layouts."
  (or (frame-local 'panes-layouts) '()))
(define (panes--group-key)
  "The group of this frame, or none when it has none: the key of its
   layout in the store."
  (or (frame-group) 'none))

(define (panes-layout)
  "The layout of this frame's group, or #f."
  (panes-layout-of (panes--group-key)))

(define (panes-layout-of g)
  "The layout of group G on this frame, or #f. A #f G is the key none.
   A frame whose store has no entry for G, as after a restart, reads
   G's record (group-layout)."
  (let ((e (assoc (or g 'none) (panes--store))))
    (cond (e (cadr e))
          ((and (string? g) (group-resolve-id g)) (group-layout g))
          (else #f))))

(define (panes--sealed layout g)
  "Groups are sealed: a buffer another group holds never enters the
   model of G, whatever window showed it when the layout changed. A
   buffer of no group stays. Only a string G seals; another key keeps
   LAYOUT as it is. meta.db answers for every buffer in one query; a
   buffer it does not place in G asks the buffer itself, so the answer
   is the buffer's own while big stacks stay cheap."
  (if (string? g)
      (let* ((bs (panes--uniq (append (panes-buffers layout) (panes-hidden-buffers layout))))
             (rows (cadr (meta-query (list 'names bs 'fields '(group) 'limit (+ 10 (length bs)))))))
        (panes-validate layout
                        (lambda (b)
                          (let ((r (assoc b rows)))
                            (or (and r (or (not (cadr r)) (equal? (cadr r) g)))
                                (not (buffer-group b))
                                (buffer-in-group? b g))))))
      layout))

(define (panes--layout-store! g layout)
  "The raw write: LAYOUT, sealed to G, becomes the layout of G on this
   frame, and, when G is a group, the layout in G's record (group-layout). A change records in the layout
   history only through panes-layout-set!. Every stack entry is stored
   as a buffer id, and a layout that names no layout takes its group's. It draws nothing. Answers the sealed layout."
  (let* ((layout (panes--with-ids (panes--sealed layout g)))
         ;; a model saved before layouts were data takes its group's old setting
         (layout (if (panes-layout-name layout)
                     layout
                     (panes--put layout 'layout
                       (or (and (string? g) (group-setting g 'layout)) window-layout-default)))))
    (set-frame-local! 'panes-layouts (alist-put (panes--store) (or g 'none) layout))
    (when (and (string? g) (boundp 'group-preview-layout-cache-clear!))
      (group-preview-layout-cache-clear! g))
    ;; the newest layout of a group, whichever frame made it, is its record's;
    ;; a frame that keeps its own layout leaves the record alone
    (when (and (string? g) (group-resolve-id g) (not (panes-frame-layout)))
      (group-layout-set! g layout))
    layout))

(define (panes-frame-layout)
  "The layout this frame keeps whatever its group's is, or #f. A side
   panel keeps single: it shows one window."
  (frame-local 'panes-frame-layout))

(define (panes--frame-kept layout)
  "LAYOUT in this frame's own layout, when the frame keeps one."
  (let ((name (panes-frame-layout)))
    (if (and name (not (equal? (panes-layout-name layout) name)))
        (panes-set-layout layout name)
        layout)))

(define (panes-frame-layout-set! name)
  "This frame keeps layout NAME whatever its group's is; #f gives it its
   group's again. The group's record does not change. Answers NAME."
  (set-frame-local! 'panes-frame-layout name)
  (panes-apply! (panes--ensure-layout!))
  name)

(define (panes--seed g)
  "The layout group G takes on a frame that has none: G's layout
   (group-layout), else the one of G on the first frame that has one;
   #f when there is none."
  (or (and g (group-layout g))
      (let loop ((fs (frame-list)))
        (if (null? fs)
            #f
            (let ((e (and g (assoc g (or (frame-local-in (car fs) 'panes-layouts) '())))))
              (if e (cadr e) (loop (cdr fs))))))))

(define (panes--seed! g)
  "The seed of group G, without the buffers that are no longer known,
   goes through panes-apply!. Answers the applied layout, or #f when G
   has no seed."
  (let ((seed (panes--seed g)))
    (and seed (panes-apply! (panes-validate seed buffer-known?)))))

(define (panes-layout-set! layout)
  "LAYOUT becomes the model of this frame's group. First each buffer
   goes to one window (panes-unique-buffers); then the layout is stored
   sealed (panes--layout-store!) and checked (panes--check-model!), and
   the layout history records it (panes-history-note!). It does not draw
   the frame: panes-apply! does that. Answers the stored layout."
  (let* ((unique (panes-unique-buffers layout))
         (stored (panes--layout-store! (panes--group-key) unique)))
    (panes--check-model! unique)
    (when (boundp 'panes-history-note!) (panes-history-note! layout))
    stored))

(define (panes-model-faults model)
  "What MODEL breaks of its own rules, as a list of text; () is none.
   Pure. The rule: one model window to each key, and a key is a frame
   window id, so one frame window to one model window."
  (let* ((keys (panes-window-keys model))
         (count (lambda (x xs) (length (filter (lambda (y) (equal? x y)) xs)))))
    (map (lambda (k) (format "model window ~a is in ~a places" k (count k keys)))
         (panes--uniq (filter (lambda (k) (> (count k keys) 1)) keys)))))

(define panes--last-faults '())

(define (panes--check-model! layout)
  "A broken LAYOUT is noted in the window log, and the echo area shows
   its first fault. The same faults are noted once, until they change.
   A #f LAYOUT has no faults. It does not repair the layout."
  ;; a model that breaks its rules is noted in the window log with the
  ;; command that broke it, once, so the break can be found
  (let ((faults (if layout (panes-model-faults layout) '())))
    (unless (or (null? faults) (equal? faults panes--last-faults))
      (window-log-note! "panes model broken" (string-join faults "; "))
      (message (string-append "panes: the window model broke: " (car faults))))
    (set! panes--last-faults faults)))

(define (panes-layout-forget!)
  "This frame's group loses its layout on this frame. Other frames and
   the group record keep theirs."
  (set-frame-local! 'panes-layouts (alist-delete (panes--store) (panes--group-key))))

;; --- across restarts -------------------------------------------------------
(define (panes-layouts-state)
  "Every frame's layouts as the desktop saves them: ((FRAME STORE) ...).
   A window id survives a restart (the desktop names it), and a model
   window whose frame window did not come back gets a frame window with
   its id when the frame next draws the layout."
  (map (lambda (frame) (list frame (or (frame-local-in frame 'panes-layouts) '())))
       (frame-list)))

(define (panes-layouts-restore! saved)
  "SAVED comes back: each frame that still exists takes its store, its
   windows keyed by frame window id (panes-rekey-legacy). An entry of
   another frame, or a malformed one, is ignored."
  (for-each (lambda (entry)
              (when (and (pair? entry) (pair? (cdr entry)) (member (car entry) (frame-list)))
                (set-frame-local-in! (car entry) 'panes-layouts
                  (map (lambda (e) (if (and (pair? e) (pair? (cdr e))) (list (car e) (panes-rekey-legacy (cadr e))) e))
                       (cadr entry)))))
            (or saved '())))

(persist-global! 'panes-layouts panes-layouts-state panes-layouts-restore!)
;; a restart brings new frame ids; the group records carry each group's
;; layout across

;;; --- the frame as a layout ---------------------------------------------------------

(define (panes--buffer-mode b)
  "The mode of buffer B (preferring its detail-family so app detail kinds
   share one window), fundamental-mode when it names none; #f when B
   is not the name of a known buffer. A file read but not yet shown has
   no mode until its visit sets one: it takes the mode auto-mode will give
   it, so a .chat file opens in the chat window, not a new fundamental one."
  (and (string? b) (buffer-known? b)
       (or (buffer-local-value 'detail-family b)
           (let ((m (buffer-local-value 'mode-name b)))
             (if (and (string? m) (derived-mode? m "chat-mode")) "chat-mode" m))
           (let ((path (buffer-file-name b)))
             (and (string? path)
                  ;; a sleeping file buffer has no process to ask: its name
                  ;; still says the mode it opens in
                  (or (ignore-errors (lambda () (auto-mode-for-buffer b path)))
                      (auto-mode-for path))))
           "fundamental-mode")))

(define (panes--live-handle? h)
  "#t when H is a frame window on screen, else #f. A window off the
   screen is the model's alone: it has no frame window."
  (and h (window-exists? h) #t))

(define (panes--frame-row)
  "The work windows on screen, left to right by their left edge:
   (WIN BUF WIDTH) rows. Hidden windows do not count."
  (let* ((work (display--work-windows))
         (rects (filter (lambda (r) (member (car r) work)) (window-rects))))
    (let sort-x ((rows rects) (out '()))
      (if (null? rows)
          (map (lambda (r) (list (car r) (cadr r) (list-ref r 4))) out)
          (let ((r (car rows)))
            (sort-x (cdr rows)
                    (let ins ((os out))
                      (cond ((null? os) (list r))
                            ((< (list-ref r 2) (list-ref (car os) 2)) (cons r os))
                            (else (cons (car os) (ins (cdr os))))))))))))

(define (panes--window-stack win buf)
  "A window's stack as the model keeps it: what it shows, BUF, then its
   history. The history keeps only known buffers that fill-candidate?
   accepts; repeats go."
  (panes--uniq (cons buf (filter (lambda (b) (and (buffer-known? b) (fill-candidate? b)))
                                 (window-prev-buffers win)))))

(define (panes-waiting-windows)
  "The windows of this frame's layout that wait off the screen, pane by
   pane, as (KEY BUFFER) rows. A window off the screen has no frame
   window: the model alone keeps it."
  (let ((l (panes-layout)))
    (if (not l)
        '()
        (filter (lambda (r) (cadr r))
                (map (lambda (k) (list k (panes-window-buffer l k)))
                     (filter (lambda (k) (not (window-exists? k))) (panes-window-keys l)))))))

(define (panes-adopt)
  "The frame as it stands: one pane per window on screen, left to right,
   each holding that window, with the window's width as its share. It
   reads the frame and stores nothing: panes-adopt! stores."
  (panes-layout-from-rows (panes--frame-row) panes--buffer-mode panes--window-stack))

(define (panes-adopt!)
  "The frame as it stands (panes-adopt), folded to the capacity, becomes
   this group's model through panes-layout-set!. It does not draw."
  (panes-layout-set! (panes-fit-capacity (panes-adopt))))

;;; --- apply: the frame becomes the model -----------------------------------------------

;; an empty pane holds no window of the model; the frame shows it as a window
;; on the blank buffer. The pane keeps that window's id in 'blank
(define panes-empty-buffer " *pane*")

;; the blank window says what it is and shows its keymap: the text muted, the keys not
(defface! 'pane-empty-text 'fg "var(--dim-fg)")
(defface! 'pane-empty-key 'inherit 'mono 'fg "var(--default-fg)" 'weight "600" 'priority 10)

(define (panes--empty-keys)
  "The keymap of pane-empty-mode as ((COMMAND (KEY ...)) ...), in the
   order the keys were bound. pane-restore is in it only when a pane is
   hidden and it can bring one back."
  (let loop ((bs (reverse (keymap-bindings (mode-keymap "pane-empty-mode")))) (rows '()))
    (if (null? bs)
        (if (pane-home--hidden-pane?)
            (reverse rows)
            (filter (lambda (r) (not (equal? (car r) "pane-restore"))) (reverse rows)))
        (let* ((k (car (car bs))) (c (cadr (car bs))))
          (loop (cdr bs)
                (if (assoc c rows)
                    (map (lambda (r) (if (equal? (car r) c) (list c (append (cadr r) (list k))) r)) rows)
                    (cons (list c (list k)) rows)))))))

(define (panes--empty-blocks)
  "The blank buffer as blocks: the empty pane's page of the pane home
   (pane-home--empty-blocks)."
  (pane-home--empty-blocks))

(define (panes--empty-render!)
  "Writes the blank buffer: blocks for the page (panes--empty-blocks),
   and under them a text of a title and one line for each command of
   pane-empty-mode, its keys and its doc, for a client that draws text.
   The keys take the face pane-empty-key, all the text pane-empty-text."
  (let loop ((rows (panes--empty-keys)) (text "\n   Empty pane\n\n") (spans '()))
    (if (null? rows)
        (begin
          (buffer-set-text! panes-empty-buffer text #t)
          (overlay-set! panes-empty-buffer 'pane-empty
                        (cons (list 0 (string-length text) "pane-empty-text") spans))
          (buffer-set-local! panes-empty-buffer 'render-blocks (panes--empty-blocks))
          (buffer-set-local! panes-empty-buffer 'render-mode "blocks"))
        (let* ((keys (string-join (cadr (car rows)) " "))
               (start (+ (string-length text) 3))
               (doc (or (command-doc (car (car rows))) (car (car rows)))))
          (loop (cdr rows)
                (string-append text "   " (string-pad-right keys (max 8 (+ 2 (string-length keys)))) doc "\n")
                (cons (list start (+ start (string-length keys)) "pane-empty-key") spans))))))

(define-mode "pane-empty-mode"
  (lambda () (panes--empty-render!)))
(mode-doc! "pane-empty-mode" "An empty pane. Move a window in with b or RET, open a file with f, go to the todos with t, start a new chat with c, restore with r, or remove the pane with k.")

(define-command "pane-take-window" "Move a window of this group into this pane"
  (lambda ()
    (let* ((l (panes--ensure-layout!))
           (pid (panes--current-pane l))
           (rows (filter (lambda (r) (car r))
                         (map (lambda (k) (list (panes-window-buffer l k) k))
                              (filter (lambda (k) (not (equal? (panes-pane-of l k) pid))) (panes-window-keys l))))))
      (if (or (not pid) (null? rows))
          (message "No window to move here")
          (completing-read "Move window here: " (map car rows)
            (lambda (choice)
              (let ((row (assoc choice rows)))
                (when row
                  (let ((l (panes-layout)))
                    (panes-apply! (panes-focus-window (panes-move-window l (cadr row) pid) (cadr row)))))))
            'require-match #t))))
  'modes '(pane-empty-mode))

(define-command "pane-remove" "Hide this pane with its windows; an empty pane goes. pane-restore brings it back"
  (lambda ()
    (let* ((l (panes--ensure-layout!))
           (pid (panes--current-pane l))
           (keys (if pid (panes-pane-keys l pid) '()))
           (front (and (pair? keys) (panes-handle l (car keys)))))
      (cond ((not pid) (message "Not in a pane"))
            ((<= (panes-pane-count l) 1) (message "The last pane stays"))
            (else
             ;; the front window leaves the screen: its point stays in the model
             (panes-apply! (panes-hide-pane (if (and front (window-exists? front)) (panes--park-points! l (list front)) l) pid))
             (when (pair? keys) (message "Pane hidden; pane-restore brings it back"))))))
  'modes '(pane-empty-mode))

(define-command "pane-restore" "Bring back the pane hidden last, with its windows; you stay where you are"
  (lambda ()
    (let ((r (panes-restore-pane (panes--ensure-layout!))))
      (if (cadr r) (panes-apply! (car r)) (message "No hidden pane"))))
  'modes '(pane-empty-mode))

(mode-keys! "pane-empty-mode"
  '(("b" "pane-take-window") ("RET" "pane-take-window")
    ("f" "find-file") ("t" "todo") ("c" "chat-new")
    ("k" "pane-remove") ("r" "pane-restore")))

(define (panes--empty-buffer!)
  "Makes the blank buffer in pane-empty-mode, unless it is there in that
   mode already."
  (unless (and (buffer-exists? panes-empty-buffer)
               (equal? (buffer-local-value 'mode-name panes-empty-buffer) "pane-empty-mode"))
    (buffer-create panes-empty-buffer)
    (with-current-buffer panes-empty-buffer (lambda () (set-mode! "pane-empty-mode")))))

(define (panes--blank l pid)
  "The blank window pane PID of L keeps, or #f."
  (let ((pane (panes-pane l pid))) (and pane (plist-get pane 'blank))))

(define (panes--empty-handle pid)
  "The blank window of pane PID in this frame's model, or #f when it has
   none or the window is gone."
  (let* ((l (panes-layout)) (h (and l (panes--blank l pid))))
    (and h (panes--live-handle? h) h)))

(define (panes--empty-pane-of win)
  "The pane of this frame's model that frame window WIN stands for while
   the pane is empty, or #f."
  (let* ((l (panes-layout))
         (p (and l win (find (lambda (p) (and (equal? (plist-get p 'blank) win) (null? (panes-keys p))))
                             (panes-panes l)))))
    (and p (plist-get p 'id))))

(define (panes--blanks layout)
  "LAYOUT with a blank window id on every empty pane: the one it keeps,
   else a new one. The draw makes the frame window on the blank buffer."
  (fold (lambda (l p)
          (let ((pid (plist-get p 'id)) (h (plist-get p 'blank)))
            (cond ((pair? (panes-keys p)) l)
                  (else
                    (panes--empty-buffer!)
                    (if h l (panes--update-pane l pid (lambda (p) (panes--put p 'blank (window-id-new!)))))))))
        layout (panes-panes layout)))

(define (panes--claim-empty-windows layout)
  "A pane that took a window gives its blank window to that window, so
   the frame window stays: the front window takes the blank id as its key
   when it has no live frame window. A pane with a window keeps no
   blank; a blank window nothing took leaves the screen with the draw."
  (fold (lambda (l p)
          (let* ((ks (panes-keys p)) (pid (plist-get p 'id)) (h (plist-get p 'blank)))
            (cond ((or (not h) (null? ks)) l)
                  ((and (panes--live-handle? h) (not (panes--live-handle? (car ks))))
                   (panes--update-pane (panes-set-handle l (car ks) h) pid (lambda (p) (panes--put p 'blank #f))))
                  (else (panes--update-pane l pid (lambda (p) (panes--put p 'blank #f)))))))
        layout (panes-panes layout)))

(define (panes--pane-handles layout)
  "A line item for every pane, left to right: the frame window of its
   front window, else of its blank one (panes--blanks gave the id). A
   window off the screen gives (ID BUFFER), so the arrange makes it. A
   front window whose buffer is not known gives #f."
  (map (lambda (p)
         (let* ((ks (panes-keys p))
                (h (if (pair? ks) (panes-handle layout (car ks)) (plist-get p 'blank)))
                ;; a front window saved with no buffer is blank, as an empty pane is
                (buf (if (and (pair? ks) (pair? (panes-window-buffers layout (car ks))))
                         (panes-window-buffer layout (car ks))
                         (begin (panes--empty-buffer!) panes-empty-buffer))))
           (cond ((not h) #f)
                 ((window-exists? h) h)
                 ((and buf (buffer-known? buf)) (list h buf))
                 (else #f))))
       (panes-panes layout)))

(define (panes--focus-follows! win)
  "A selection is a focus change in the model: the pane of WIN, an
   empty pane's blank window included, takes the focus, and WIN comes
   to the front of that pane. The select-window! door calls it before
   the frame selects WIN. It writes with panes--layout-store!, so the
   layout history does not record it."
  (let* ((l (panes-layout))
         (k (and l (panes-key-of-handle l win)))
         (p (and l (if k (panes-pane-of l k) (panes--empty-pane-of win)))))
    (when p
      (let ((after (if k (panes-focus-window l k) (panes-set-focus l p))))
        (unless (equal? after l)
          (panes--layout-store! (panes--group-key) after))))))

(define (panes--focus-handle layout handles)
  "The frame window of the focused pane: its front window, or its blank
   window when it is empty. The first of HANDLES when that is not among
   them."
  (let* ((p (panes-focus layout))
         (ks (and p (panes-pane-keys layout p)))
         (h (and p (if (pair? ks) (panes-handle layout (car ks)) (panes--blank layout p)))))
    (if (and h (member h handles)) h (car handles))))

(define (panes--park-points! layout leaving)
  "Every window in LEAVING that a layout of this frame holds keeps its
   point there, as LAYOUT does: the window leaves the screen and only
   the model remembers it. Answers LAYOUT with the points."
  (let ((park (lambda (l)
                (fold (lambda (l h)
                        (if (panes-window l h) (panes-set-window-point l h (window-buffer h) (window-point h)) l))
                      l leaving))))
    (for-each (lambda (e)
                (let ((after (park (cadr e))))
                  (unless (equal? after (cadr e)) (panes--layout-store! (car e) after))))
              (panes--store))
    (park layout)))

(define (panes--column-items layout items)
  "ITEMS, one line item for each pane in pane order, as one arrange spec
   for each column: a column of one pane is its item, a stacked column
   is a line, top to bottom, of its items at their heights."
  (let loop ((cols (panes-columns layout)) (items items) (acc '()))
    (if (null? cols)
        (reverse acc)
        (let* ((n (length (car cols))) (mine (list-head items n)))
          (loop (cdr cols) (list-tail items n)
                (cons (if (= n 1) (car mine) (list 'v (panes-vshares (car cols)) mine)) acc))))))

(define (panes--draw! layout)
  "The frame drawn as LAYOUT: every top window on screen with its
   pane's share, showing the front of its stack, the rest waiting
   behind; an empty pane shows its blank window. First the panes take
   their blank windows. A window that leaves the screen keeps its point
   in the model (panes--park-points!) and its frame window goes; one
   that comes back is made with its id and takes that point again. It
   arranges the frame only when every pane has a line item; else the
   screen stays as it was. The focused pane's window is selected
   (panes--focus-handle), whatever was selected before. Answers the
   layout with the handles the draw took or made. Nothing is recorded:
   panes-apply! stores the model anyway, also when the draw did not
   arrange."
  (let* ((layout (panes--blanks (panes--claim-empty-windows (panes--frame-kept layout))))
         (tops (panes-top-windows layout))
         (items (panes--pane-handles layout))
         (handles (map (lambda (i) (if (pair? i) (car i) i)) items))
         (drawn layout))
    (set! panes--applying #t)
    (unwind-protect
      (lambda ()
        (when (and (pair? items) (null? (filter (lambda (i) (not i)) items)))
            (let* ((float (and (boundp 'float-window) (float-window)))
                   (side (cond ((boundp 'sidebar-arrange-item) (sidebar-arrange-item))
                               ((boundp 'sidebar-window) (sidebar-window))
                               (else #f)))
                   (side-id (if (pair? side) (car side) side))
                   (side (and side (not (member side-id handles)) (not (equal? side-id float)) side))
                   (side-id (and side side-id))
                   (leaving (filter (lambda (w) (not (or (member w handles) (equal? w float) (equal? w side-id))))
                                    (map car (window-list))))
                   (layout (panes--park-points! layout leaving))
                   (made (filter (lambda (h) (not (window-exists? h))) handles)))
              ;; the floating preview is no pane: it stays on screen, first in the
              ;; line, where its split takes no room and it floats over the frame
              ;; the sidebar (sidebar.scm) is no pane either: it keeps its edge and
              ;; its width, and the columns share the rest
              (let* ((shares (panes-layout-shares layout #t)) (cols (panes--column-items layout items))
                     (line (if side (sidebar-line side shares cols) (list shares cols)))
                     (shares (car line)) (cols (cadr line)))
                (if (and float (not (member float handles)))
                    (window-arrange! (list 'h (cons 0.001 shares) (cons float cols)))
                    (window-arrange! (list 'h shares cols))))
              (for-each
                (lambda (k)
                  (let ((h (panes-handle layout k)) (bufs (panes-window-buffers layout k)))
                    ;; an id no buffer has is no name: showing it would make a buffer of it
                    (when (and h (pair? bufs) (window-exists? h) (buffer-known? (car bufs)))
                      (unless (equal? (window-buffer h) (car bufs))
                        (window-set-buffer! h (car bufs)))
                      (set-window-prev-buffers! h (cdr bufs))
                      (let ((pos (and (member h made) (panes-window-point layout k))))
                        (when pos (window-set-point! h pos))))))
                tops)
              ;; the screen is a projection of the model: whatever the arrange
              ;; selected, the draw ends on the focused pane's window
              (let ((target (panes--focus-handle layout handles)))
                (unless (or (not target) (not (window-exists? target)) (equal? (active-window) target))
                  (select-window! target)))
              (set! drawn layout))))
      (lambda () (set! panes--applying #f)))
    drawn))

(define (panes--group-buffers &optional held)
  "The open buffers of this frame's group, each to be in a window. The
   read model answers the group's names; only the ones not in HELD are
   checked further: no leading space, fill-candidate?, and not
   context-only."
  (let* ((group (or (frame-group) (and (boundp 'group-cycle-group) (group-cycle-group))))
         (names (if group (group-buffers group #t) '())))
    (filter (lambda (b) (or (and held (member b held))
                            (and (not (string-prefix? " " b))
                                 (fill-candidate? b)
                                 (not (buffer-context-only? b)))))
            names)))

(define (panes--own-keys layout)
  "LAYOUT with a new key for every window whose key is a window of
   another frame, and no blank an empty pane took from another frame: a
   layout copied from another frame (panes--seed) keeps that frame's ids,
   and the draw cannot make a window another frame has."
  (let ((foreign (map car (filter (lambda (w) (not (equal? (caddr w) (selected-frame))))
                                   (window-list-all)))))
    (if (or (null? foreign) (not (procedure? panes-key-source)))
        layout
        (fold (lambda (l p)
                (if (member (plist-get p 'blank) foreign)
                    (panes--update-pane l (plist-get p 'id) (lambda (p) (panes--put p 'blank #f)))
                    l))
              (fold (lambda (l k)
                      (if (member k foreign)
                          (let ((new (panes-key-source)))
                            (panes--update-window l k (lambda (w) (panes--put w 'key new))))
                          l))
                    layout (panes-window-keys layout))
              (panes-panes layout)))))

(define (panes--require-buffer! buf)
  "BUF must name a buffer the editor knows. A chat renames itself to its
   title, so a name kept from earlier is no address: a stale one is an
   error here, never a window of its own."
  (unless (and (string? buf) (buffer-known? buf))
    (error (string-append "panes: no buffer " (value->string buf)
                          "; reach a chat by its ref, not by a name"))))

(define (panes-apply! layout)
  "The frame follows LAYOUT and it becomes this group's model. In
   order: each buffer goes to one window, the frame is drawn
   (panes--draw!), the layout is stored (panes-layout-set!), and
   window-state-changed! runs, and the empty pane, the pane home and
   the pane cards are drawn again (pane-home--redraw!). It stores the
   layout also when the draw did not arrange the frame. Answers the
   drawn layout."
  ;; a buffer is in one window, whatever made this layout. Only the
  ;; layout's own windows are drawn: a member of the group with no window
  ;; stays without one until the user opens it
  (let ((layout (panes--draw! (panes-unique-buffers (panes--own-keys (panes-validate layout buffer-known?))))))
    (panes-layout-set! layout)
    (window-state-changed!)
    (pane-home--redraw!)
    layout))

(define (panes-look! layout &optional g)
  "A look: the frame shows LAYOUT and nothing is recorded as a change.
   The model of group G keeps the handles the look made, so the switch
   into G finds its windows on screen already. Without G nothing is
   stored. It does not run window-state-changed!."
  (let ((layout (panes--draw! layout)))
    (when g (panes--layout-store! g layout))
    layout))

;;; --- the doors ------------------------------------------------------------------------

(define (panes--recent layout)
  "Window keys, the most recently seen first, by the buffer each shows.
   A window whose buffer was never seen counts as the oldest."
  (let ((seen (lambda (k) (let ((b (panes-window-buffer layout k))) (or (and b (buffer-last-seen b)) 0)))))
    (let sort-seen ((ks (panes-window-keys layout)) (out '()))
      (if (null? ks)
          out
          (sort-seen (cdr ks)
                     (let ins ((os out))
                       (cond ((null? os) (list (car ks)))
                             ((> (seen (car ks)) (seen (car os))) (cons (car ks) os))
                             (else (cons (car os) (ins (cdr os)))))))))))

(define (panes--selected-pane layout)
  "The pane the user is in: the pane of the selected window, else the
   empty pane the selection stands in, else #f."
  (let ((key (panes-key-of-handle layout (active-window))))
    (or (and key (panes-pane-of layout key))
        (panes--empty-pane-of (active-window)))))

(define (panes--ensure-layout!)
  "The layout of this frame's group. When it has none, or it has no pane
   while the frame shows a window: the group's seed (panes--seed!), else
   the frame as it stands (panes-adopt!). An empty model over a live
   frame adopts the frame."
  (let ((l (or (panes-layout) (panes--seed! (frame-group)))))
    (if (and l (pair? (panes-panes l)))
        l
        (panes-adopt!))))

(define (panes--fill-empty! buf)
  "When the selection stands in an empty pane, BUF fills that pane: a
   command run from an empty pane works in that pane, wherever its
   mode's window is. The blank window becomes the pane's window and
   keeps its id, as panes--show-follows! does. Answers the window's
   handle, or #f when the selection is not in an empty pane."
  (let* ((win (active-window))
         ;; the blank buffer and hidden buffers are not a pane's work
         (pid (and win (string? buf) (not (string-prefix? " " buf))
                   (panes--empty-pane-of win)))
         (l (and pid (panes-layout))))
    (and l (panes-pane l pid)
         (let* ((mode (panes--buffer-mode buf))
                (home (panes-mode-window l mode))
                ;; a window of BUF's mode waiting behind a pane comes to the
                ;; empty pane with its stack, so the mode keeps one window;
                ;; one on screen stays there and BUF gets a window of its own
                (made (if (and home (not (member home (panes-top-windows l))))
                          (let ((shown (panes-show-buffer l buf mode)))
                            (list (panes-move-window (car shown) (cadr shown) pid) (cadr shown)))
                          (panes-add-window (panes-drop-buffer l buf) pid buf mode)))
                (after (panes--update-pane (panes-set-handle (car made) (cadr made) win) pid
                         (lambda (p) (panes--put p 'blank #f))))
                ;; the window took the blank window's id: WIN is its key now
                (drawn (panes-apply! (panes-focus-window after win))))
           (window-log-note! "panes" "fill empty pane" buf "->" win)
           (or (panes-handle drawn win) win)))))

(define (panes-place! buf kind)
  "BUF shows where panes-show-buffer says: its mode's window, else a
   new window in the pane the user is in. A visit (KIND visit) stays
   in the user's pane (panes-visit-buffer) and gives that window the focus; a display leaves the focus. panes-apply!
   draws and stores the layout, and the window log notes KIND. Answers
   the window's handle, or #f. From an empty pane, BUF fills that pane
   (panes--fill-empty!)."
  (or (panes--fill-empty! buf) (panes--place-by-mode! buf kind)))

(define (panes--place-by-mode! buf kind)
  "panes-place! when the selection is not in an empty pane."
  (let* ((was-win (active-window))
         (in-side (and (boundp 'sidebar-window?) (sidebar-window? was-win)))
         (layout (panes--ensure-layout!))
         (mode (panes--buffer-mode buf))
         (pane (panes--selected-pane layout))
         ;; a visit lands where you are, as switch-to-buffer! says: this
         ;; window when it has BUF's mode, else this pane's window of that
         ;; mode, else a new one at the front of this pane. A display keeps
         ;; one window per mode across the panes.
         (here (panes-key-of-handle layout was-win))
         (shown (if (and (equal? kind 'visit) mode pane)
                    (panes-visit-buffer layout buf mode here pane)
                    (panes-show-buffer layout buf mode pane)))
         ;; a display from a listing opens beside it, never over it
         ;; (WINDOWS-SPEC O14): a row's buffer whose mode window waits in
         ;; the listing's own pane goes to the pane beside instead
         (beside (and (not (equal? kind 'visit)) mode pane here
                      (equal? (panes-pane-of (car shown) (cadr shown)) pane)
                      (not (equal? (cadr shown) here))
                      (let ((cur (window-buffer was-win)))
                        (and (string? cur) (not (equal? cur buf)) (list-mode-of cur)))
                      (panes-pane-beside layout pane)))
         (shown (if beside
                    (panes-visit-buffer (car beside) buf mode #f (cadr beside))
                    shown))
         (after (if (equal? kind 'visit) (panes-focus-window (car shown) (cadr shown)) (car shown)))
         (layout (panes-apply! after)))
    (when (and (not (equal? kind 'visit)) in-side (window-exists? was-win)
               (not (equal? (active-window) was-win)))
      (select-window! was-win))
    (window-log-note! "panes" kind buf mode "->" (cadr shown))
    (panes-handle layout (cadr shown))))

(define (panes--show-in-pane! to buf note &optional stay)
  "TO is (LAYOUT PANE-ID). BUF takes the window of its mode in that pane,
   else its mode's window in another pane, else a new window at the
   front of that pane. With STAY, BUF never leaves that pane: no other
   pane's window takes it. The focus stays. NOTE goes to the window log.
   From an empty pane, BUF fills that pane instead (panes--fill-empty!).
   Answers the window's handle."
  (panes--require-buffer! buf)
  (or (panes--fill-empty! buf) (panes--show-in-pane-by-mode! to buf note stay)))

(define (panes--show-in-pane-by-mode! to buf note &optional stay)
  "panes--show-in-pane! when the selection is not in an empty pane."
  (let* ((was-win (active-window))
         (in-side (and (boundp 'sidebar-window?) (sidebar-window? was-win)))
         (mode (panes--buffer-mode buf))
         (l (car to)) (pid (cadr to))
         (empty? (null? (panes-pane-keys l pid)))
         (hidden-home (and empty? mode
                           (let ((h (panes-mode-window l mode)))
                             (and h (not (member h (panes-top-windows l))) h))))
         (same (and (not empty?)
                    (or (find (lambda (k) (equal? (panes-window-mode l k) mode)) (panes-pane-keys l pid))
                        ;; a mode keeps one window across the panes: a Dired opened
                        ;; from the chat's pane goes to the Dired window beside it
                        (and (not stay)
                             (or (find (lambda (k) (equal? (panes-window-mode l k) mode)) (panes-windows-holding l buf))
                                 (panes-mode-window l mode))))))
         (placed (cond (hidden-home
                        (let ((shown (panes-show-buffer l buf mode)))
                          (list (panes-move-window (car shown) (cadr shown) pid) (cadr shown))))
                       (same
                        (list (if (member buf (panes-window-buffers l same))
                                  (panes-show l same buf)
                                  (panes-show (panes-drop-buffer l buf) same buf))
                              same))
                       (else
                        (panes-add-window (panes-drop-buffer l buf) pid buf mode))))
         ;; the window comes to the front of its pane; the focus stays in
         ;; the pane the frame has selected, not one the model last noted
         (here (panes--selected-pane l))
         (l (panes-raise (car placed) (cadr placed)))
         (l (if (and here (panes-pane l here)) (panes-set-focus l here) l))
         (drawn (panes-apply! l)))
    (when (and in-side (window-exists? was-win) (not (equal? (active-window) was-win)))
      (select-window! was-win))
    (window-log-note! note buf "->" (cadr placed))
    (panes-handle drawn (cadr placed))))

(define (panes--beside-candidates l owner)
  "Existing panes beside OWNER in preference order, never adding a column.
   When OWNER is in a pane, excludes that pane (right panes, then left panes
   nearest first). When OWNER is outside panes (e.g. sidebar), returns all
   panes, nearest the sidebar edge first."
  (let* ((ids (panes-pane-ids l))
         (ok (and owner (panes-find l owner)))
         (from (and ok (panes-pane-of l ok)))
         (i (and from (panes--index-of from ids))))
    (cond (i (append (list-tail ids (+ i 1)) (reverse (take ids i))))
          ((and (boundp 'sidebar-side) (equal? sidebar-side "right")) (reverse ids))
          (else ids))))

(define (panes--pick-beside-pane l candidates mode)
  "Most logical existing pane in CANDIDATES for a buffer of MODE:
   visible pane of MODE, else empty pane, else pane holding a waiting window
   of MODE, else the nearest candidate pane."
  (and (pair? candidates)
       (or (find (lambda (pid)
                   (let ((ks (panes-pane-keys l pid)))
                     (and (pair? ks) (equal? (panes-window-mode l (car ks)) mode))))
                 candidates)
           (find (lambda (pid) (null? (panes-pane-keys l pid))) candidates)
           (let ((home (and mode
                            (find (lambda (k)
                                    (and (equal? (panes-window-mode l k) mode)
                                         (member (panes-pane-of l k) candidates)))
                                  (panes-window-keys l)))))
             (and home (panes-pane-of l home)))
           (car candidates))))

(define (panes-display-beside! buf owner)
  "A display of BUF in an existing pane beside OWNER, never covering OWNER
   when another pane exists and never adding a new column. Picks a visible
   pane of BUF's mode, else an empty pane, else a waiting pane of BUF's
   mode, else the nearest pane beside OWNER. The focus stays. Answers the
   window's handle, or #f."
  (let* ((l (panes--ensure-layout!))
         (mode (panes--buffer-mode buf))
         (cands (panes--beside-candidates l owner))
         (pid (panes--pick-beside-pane l cands mode)))
    (if (not pid)
        (panes-display! buf)
        (panes--show-in-pane! (list l pid) buf (string-append "panes display beside " (or owner "")) #t))))

(define (panes-apart-panes avoid)
  "The panes that are not the selected one and show none of the buffers
   AVOID: the ones to the right of the selected pane, nearest first, then
   the ones to its left, nearest first."
  (let* ((l (panes--ensure-layout!))
         (ids (panes-pane-ids l))
         (here (panes--selected-pane l))
         (i (and here (panes--index-of here ids)))
         (order (if i (append (list-tail ids (+ i 1)) (reverse (take ids i))) ids))
         (taken (cons here
                      (map (lambda (w)
                             (let ((k (panes-key-of-handle l (car w))))
                               (and k (panes-pane-of l k))))
                           (filter (lambda (w) (member (cadr w) avoid)) (window-list))))))
    (filter (lambda (p) (not (member p taken))) order)))

(define (panes-display-in-pane! buf pid)
  "A display of BUF in pane PID: the window of its mode there, else a
   new window at the front. Sidebar buffers go to the sidebar instead.
   The focus stays. Answers the window's handle."
  (if (and (boundp 'sidebar-buffer?) (sidebar-buffer? buf) (boundp 'sidebar-show!))
      (sidebar-show! buf)
      (panes--show-in-pane! (list (panes--ensure-layout!) pid) buf "panes display in pane")))

(define (panes-display-apart! buf avoid)
  "A display of BUF in an existing pane from panes-apart-panes, never
   adding a new column. The focus stays. With no such pane, a plain
   display. Answers the window's handle, or #f."
  (let* ((l (panes--ensure-layout!))
         (free (panes-apart-panes avoid))
         (pid (panes--pick-beside-pane l free (panes--buffer-mode buf))))
    (if (not pid)
        (panes-display! buf)
        (panes--show-in-pane! (list l pid) buf "panes display apart" #t))))

(define (panes-visit! buf)
  "A visit: BUF shows and its window takes the focus. Answers the
   handle, or #f."
  (panes-place! buf 'visit))

(define (panes-display! buf)
  "A display: BUF shows, the selection stays."
  (panes-place! buf 'display))

(define (panes-consolidate!)
  "Consolidate on the model: every open mode gets one window. Loose
   eligible buffers of those open modes join their mode's window; modes
   with no open window and sidebar buffers never enter panes. The
   selected window stays selected when it still exists. Answers that
   window."
  (let* ((me (active-window))
         (g (frame-group))
         (base (panes--ensure-layout!))
         ;; sidebar buffers do not belong in panes
         (clean (if (boundp 'sidebar-buffer?)
                    (fold (lambda (l b) (if (sidebar-buffer? b) (panes-remove-buffer l b) l))
                          base (panes-buffers base))
                    base))
         ;; off-screen windows whose buffers are all asleep do not accumulate across consolidates
         (tops (panes-top-windows clean))
         (clean (fold (lambda (l k)
                        (if (and (not (member k tops))
                                 (not (find buffer-exists? (panes-window-buffers l k))))
                            (panes-remove-window l k)
                            l))
                      clean (panes-window-keys clean)))
         (extra (filter fill-candidate? (group-buffers g #t)))
         (after (panes-consolidate clean panes--buffer-mode #f extra)))
    (window-log-note! "panes consolidate")
    (panes-apply! (let ((k (panes-key-of-handle after me))) (if k (panes-focus-window after k) after)))
    (message (string-append "Consolidated into " (number->string (length (panes-window-keys after))) " windows"))
    me))

(define (panes-quit! win)
  "q in WIN: its shown buffer leaves that window and the next one shows;
   an exhausted window closes. The pane where the buffer stood keeps
   the focus. The buffer is not killed. #t when the
   model knew the window; #f, and nothing changes, when it did not."
  (let* ((layout (panes-layout))
         (k (and layout (panes-key-of-handle layout win))))
    (and k
         (let ((popped (panes-pop layout k)) (pid (panes-pane-of layout k)))
           (window-log-note! "panes quit" k "->" (or (cadr popped) "window closes"))
           ;; quitting leaves you where the buffer stood
           (panes-apply! (if pid (panes-set-focus (car popped) pid) (car popped)))
           #t))))

(define (panes--kill-raise layout name)
  "LAYOUT without NAME. When NAME was what its pane showed, the window of
   that pane seen most recently comes to the front: closing a scratch
   goes back to where you were, not to the next buffer of its window."
  (let* ((k (find (lambda (k) (member name (panes-window-buffers layout k))) (panes-window-keys layout)))
         (pid (and k (panes-pane-of layout k)))
         (front (and pid (equal? k (car (panes-pane-keys layout pid)))
                     (equal? name (panes-window-buffer layout k))))
         (l (panes-drop-buffer layout name)))
    (if (not front)
        l
        (let ((back (find (lambda (j) (member j (panes-pane-keys l pid))) (panes--recent l))))
          (if back (panes-raise l back) l)))))

(define panes--frozen #f)
(define panes--frozen-layout #f)

(define (with-layout-freeze thunk)
  "THUNK runs with the layout frozen: a buffer that dies leaves the model
   held here and nothing is drawn or stored, then the layout is applied
   once when THUNK returns. A batch kill repairs the frame one time, not
   once for each buffer. Nested freezes join the outer one."
  (if panes--frozen
      (thunk)
      (let ((start (panes-layout)))
        (set! panes--frozen #t)
        (set! panes--frozen-layout start)
        (unwind-protect
          thunk
          (lambda ()
            (let ((layout panes--frozen-layout))
              (set! panes--frozen #f)
              (set! panes--frozen-layout #f)
              (unless (eq? layout start)
                (panes-apply! layout))))))))

(define (panes--kill-repair! name)
  "A buffer dies: it leaves every stack before the core looks for a
   stand-in. The keyed hook (buffer-kill-repair KEY) answers a thunk for
   after the kill, or #f when it has nothing to say; the first answer
   wins, so the group repair stands down. #f when the layout does not
   hold NAME. An emptied pane stays, empty. Under with-layout-freeze the
   held layout drops NAME and the draw waits for the thaw."
  (let ((layout (if panes--frozen panes--frozen-layout (panes-layout))))
    (and layout (or (member name (panes-buffers layout))
                    (and (pair? (panes-hidden layout)) (member name (panes-hidden-buffers layout))))
         (begin
           (window-log-note! "panes kill" name)
           (if panes--frozen
               (begin (set! panes--frozen-layout (panes--kill-raise layout name))
                      (lambda () #f))
               (begin (panes-apply! (panes--kill-raise layout name))
                      (lambda () (window-state-changed!))))))))


(define (panes--enter-group!)
  "The frame enters a group: its layout comes back, or the frame is
   read in. The layout target stands down: the model owns the shape
   now. A stored layout is applied without the buffers that are no
   longer known; else the group's seed, else the frame as it stands.
   Then layout-modeline! runs."
  (window-log-note! "panes enter group" (or (frame-group) "none"))
  (let ((layout (panes-layout)))
    (if layout
        (panes-apply! (panes-validate layout buffer-known?))
        (or (panes--seed! (frame-group)) (panes-adopt!))))
  (layout-modeline!))

;;; --- the mode ---------------------------------------------------------------------------

(define (panes--door?)
  "#t when a door goes through the model: buffer-context? is #f and the
   model does not draw."
  (and (not (buffer-context?)) (not panes--applying)))

(define (panes--default-layout bufs)
  "One pane per buffer of BUFS, left to right, equal shares: a group's
   first layout. It does not fold to the capacity."
  (panes-default-layout bufs panes--buffer-mode))

;;; --- the frame primitives are doors ----------------------------------------------
;;; A primitive that changes the frame changes the
;;; model instead, and the draw shows it. Nothing reads the frame back
;;; after a change: no hook writes the model, so no hook can loop.

(define (panes--show-follows! win buf)
  "window-set-buffer!: BUF comes to the front of the model window that
   WIN draws. In an empty pane's blank window, BUF fills that pane with
   a new window on WIN. Another window changes nothing here. Answers
   the handle of the window BUF went to when that is not WIN, else #f:
   the door then shows BUF there, not on WIN."
  (let* ((l (panes-layout))
         (k (and l (panes-key-of-handle l win)))
         (pid (and l (not k) (panes--empty-pane-of win))))
    (cond ((not (and l (fill-candidate? buf))) #f)
          ((and k (equal? (panes-window-buffer l k) buf)) #f)
          ;; a buffer of another mode goes to its own mode's window in this
          ;; pane, not onto this one: a chat in the morg window made the
          ;; window list name morg for what was the chat. An agent's buffer
          ;; stays in the pane it named, so it never lands on the agent's chat
          ((and k (not (equal? (panes-window-mode l k) (panes--buffer-mode buf))))
           (panes--show-in-pane! (list l (panes-pane-of l k)) buf "panes follows"
                                 (and (boundp 'llm-tool-buffer) (llm-tool-buffer) #t)))
          (k (panes-layout-set! (panes-show l k buf)) #f)
          ((and pid (panes-pane l pid))
           ;; the blank window becomes the pane's window: it takes its id
           (let ((made (panes-add-window l pid buf (panes--buffer-mode buf))))
             (panes-layout-set!
               (panes--update-pane (panes-set-handle (car made) (cadr made) win) pid
                 (lambda (p) (panes--put p 'blank #f))))
             #f))
          (else #f))))

(define (panes--show-here! buf)
  "switch-to-buffer-here! calls this first: outside a draw BUF comes to
   the model window the active window draws (panes--show-follows!). When
   BUF goes to another window, the focus moves there, where the user
   meant to look; the switch then shows BUF in it."
  (when (panes--door?)
    (let ((to (panes--show-follows! (active-window) buf)))
      (when (and to (not (equal? to (active-window)))) (select-window! to)))))

(define (panes--delete-window!)
  "C-x 0: the pane of the selected window goes, and its windows wait
   behind the windows of the pane that takes the focus, so no buffer
   leaves the layout. In the sidebar, closes the sidebar. In the last
   pane the window goes behind the others in its pane, when another
   window waits there. An empty pane's blank window takes its pane.
   Answers #f, and nothing changes, for the sole window."
  (if (and (boundp 'sidebar-window?) (sidebar-window? (active-window))
           (boundp 'sidebar-close!))
      (begin (sidebar-close!) #t)
  (let* ((l (panes--ensure-layout!))
         (me (active-window))
         (k (panes-key-of-handle l me))
         (pid (if k (panes-pane-of l k) (panes--empty-pane-of me)))
         (gone (and pid (panes-remove-pane (panes-set-focus l pid) pid)))
         (heir (and gone (not (equal? gone l)) (panes-focus gone)))
         (keys (if pid (panes-pane-keys l pid) '()))
         (after (cond ((not pid) l)
                      (heir
                       (panes-remove-pane
                         (fold (lambda (l key) (panes-move-window l key heir (length (panes-pane-keys l heir))))
                               (panes-set-focus l pid) keys)
                         pid))
                      ;; the last pane: the window goes behind the next one waiting there
                      ((and k (> (length keys) 1)) (panes-move-window l k pid (length keys)))
                      (else l))))
    ;; Emacs deletes the window: its frame window goes, its buffers stay open
    (and (not (equal? after l))
         (begin (panes-apply! after) #t)))))

(define (panes--delete-other-windows!)
  "C-x 1: the focused pane is the one pane. The windows of the other
   panes wait behind its windows, in pane order, so no buffer closes."
  (let* ((l (panes--ensure-layout!))
         (me (active-window))
         (k (panes-key-of-handle l me))
         (pid (or (and k (panes-pane-of l k)) (panes--empty-pane-of me) (panes-focus l)))
         (others (filter (lambda (p) (not (equal? p pid))) (panes-pane-ids l)))
         (moved (fold (lambda (l p)
                        (panes-remove-pane
                          (fold (lambda (l key) (panes-move-window l key pid (length (panes-pane-keys l pid))))
                                l (panes-pane-keys l p))
                          p))
                      l others)))
    (panes-apply! (panes-set-focus moved pid))
    #t))

(define (panes--fill-candidates layout)
  "The frame group's buffers that no pane of LAYOUT shows in front, most
   recent first. With no group there is no candidate: groups never leak."
  (let ((shown (filter (lambda (b) b)
                       (map (lambda (p)
                              (let ((ks (panes-keys p)))
                                (and (pair? ks) (panes-window-buffer layout (car ks)))))
                            (panes-panes layout))))
        (group (frame-group)))
    (if (not group)
        (quote ())
        (filter (lambda (b)
                  (and (not (member b shown))
                       (fill-candidate? b)
                       (not (buffer-context-only? b))))
                (group-buffers-mru group)))))

(define (panes--split-window! &optional dir)
  "C-x 3, and C-x 2 when DIR is v: an empty pane opens right of the
   focused pane, or under it in its column, and takes the group's most
   recent buffer no pane shows; a pane with none stays blank. The
   selection stays. Answers the new pane's frame window, or #f."
  (let* ((l (panes--ensure-layout!))
         (me (active-window))
         (k (panes-key-of-handle l me))
         (pid (or (and k (panes-pane-of l k)) (panes--empty-pane-of me) (panes-focus l)))
         (added (if (equal? dir 'v) (panes-split-below l pid) (panes-add-empty-pane l pid)))
         (buf (let ((cands (panes--fill-candidates (car added))))
                (and (pair? cands) (car cands))))
         (after (if buf
                    (car (panes-add-window (car added) (cadr added) buf (panes--buffer-mode buf)))
                    (car added)))
         (drawn (panes-apply! (panes-set-focus after pid)))
         (ks (panes-pane-keys drawn (cadr added))))
    (if (pair? ks) (panes-handle drawn (car ks)) (panes--empty-handle (cadr added)))))

(define (panes--column-neighbour l pid)
  "the pane after PID in its column, else the one before it, or #f"
  (let* ((col (find (lambda (c) (member pid (map (lambda (p) (plist-get p 'id)) c))) (panes-columns l)))
         (ids (if col (map (lambda (p) (plist-get p 'id)) col) '()))
         (after (member pid ids))
         (before (member pid (reverse ids))))
    (cond ((and after (pair? (cdr after))) (cadr after))
          ((and before (pair? (cdr before))) (cadr before))
          (else #f))))

(define (panes-unsplit l pid)
  "(GONE KEEP): the split above or below pane PID. GONE is the pane
   under PID in its column, else the pane over it. #f when PID is alone
   in its column."
  (let ((next (panes--column-neighbour l pid)))
    (and next (list next pid))))

(define (panes--unsplit!)
  "unsplit: the split above or below the focused pane goes. The windows
   of the pane that goes wait behind the windows of this pane, so no
   buffer closes, and this pane keeps the focus."
  (let* ((l (panes--ensure-layout!))
         (pid (panes--current-pane l))
         (pair (and pid (panes-unsplit l pid))))
    (and pair
         (let* ((gone (car pair))
                (keep (cadr pair))
                (moved (fold (lambda (l key) (panes-move-window l key keep (length (panes-pane-keys l keep))))
                             l (panes-pane-keys l gone))))
           (panes-apply! (panes-set-focus (panes-remove-pane (panes-set-focus moved keep) gone) keep))
           #t))))

(define-command "unsplit" "Remove the split above or below this window; the other pane's windows wait behind this one"
  (lambda () (if (not (panes--unsplit!)) (message "No split to undo here"))))
(catalog-meta! 'command "unsplit" 'domain 'windows 'effects '(write display))
(public! 'panes-unsplit "(panes-unsplit LAYOUT PANE) -> (GONE KEEP): the pane under PANE in its column, else the one over it, and PANE; #f when PANE is alone in its column")
(catalog-meta! 'function "panes-unsplit" 'effects '(pure))

(define (panes--panes-tile! algorithm buffers)
  "C-x l and every caller of panes-tile!: a layout is a capacity and
   an order. The capacity becomes that of ALGORITHM, and BUFFERS, up to
   it, front the panes from the left: a buffer of a window already used
   leaves it for a new window. Panes past the buffers hide, and the first pane takes the focus. Answers the front
   buffers, or #f for an unknown layout or no buffer."
  (let* ((cap (panes-layout-capacity algorithm))
         (bufs (let cut ((bs (panes--uniq (filter (lambda (b) (and (string? b) (buffer-known? b))) buffers)))
                         (n (or cap 0)))
                 (if (or (null? bs) (<= n 0)) '() (cons (car bs) (cut (cdr bs) (- n 1)))))))
    (cond
      ((not cap) (message "Unknown window layout") #f)
      ((null? bufs) (message "No live buffers to arrange") #f)
      (else
        (let* ((l (let place ((l (panes--ensure-layout!)) (i 0) (bs bufs) (used '()))
                    (if (null? bs)
                        l
                        (let* ((l (let grow ((l l))
                                    (if (> (panes-pane-count l) i) l (grow (car (panes-add-pane l))))))
                               (pid (list-ref (panes-pane-ids l) i))
                               (b (car bs))
                               (k (panes-find l b)))
                          (if (and k (not (member k used)))
                              (place (panes-move-window (panes-show l k b) k pid 0) (+ i 1) (cdr bs) (cons k used))
                              (let ((made (panes-add-window (panes-remove-buffer l b) pid b (panes--buffer-mode b))))
                                (place (car made) (+ i 1) (cdr bs) (cons (cadr made) used))))))))
               (l (panes--put (panes-set-capacity (panes-fit-capacity (panes-set-capacity l (length bufs))) cap) 'layout algorithm))
               (drawn (panes-apply! (panes-set-focus (panes-equalize l) (car (panes-pane-ids l))))))
          (map (lambda (k) (panes-window-buffer drawn k)) (panes-top-windows drawn)))))))

;;; --- layouts -------------------------------------------------------------------
;;; The layouts a group can take (define-layout!, panes.scm). The model of
;;; a group names its layout; panes-current-layout reads it and
;;; panes-choose-layout! sets it.

(define (panes--even-but-last n r)
  ;; N shares: the last is R, the others split what is left
  (let loop ((i 1) (acc (list r)))
    (if (>= i n) acc (loop (+ i 1) (cons (/ (- 1 r) (- n 1)) acc)))))

(define-layout! 'single 'capacity 1 'doc "one window")
(define-layout! 'two-pane 'capacity 2 'doc "2/3 + 1/3 side by side"
  'shares (lambda (n)
            (and (= n 2) (number? window-layout-main-ratio)
                 (list window-layout-main-ratio (- 1 window-layout-main-ratio)))))
(define-layout! 'halves 'capacity 2 'doc "two equal panes side by side")
(define-layout! 'columns 'capacity (lambda () window-layout-columns) 'doc "equal columns")
(define-layout! 'two-chat 'capacity 3 'doc "two equal panes and a narrow chat"
  'shares (lambda (n)
            (and (> n 1) (number? window-layout-chat-ratio)
                 (panes--even-but-last n window-layout-chat-ratio))))
(define-layout! 'free 'capacity 8 'doc "as many panes as you open")

(define (panes--layout-default)
  "The layout a model with none takes: the group's old layout setting,
   else window-layout-default."
  (let ((g (frame-group)))
    (or (and g (group-setting g 'layout)) window-layout-default)))

(define (panes-current-layout)
  "The layout of this frame's group, from its model; #f when it is free."
  (let* ((l (panes-layout))
         (n (or (and l (panes-layout-name l)) (panes--layout-default))))
    (if (equal? n 'free) #f n)))

(define (panes-choose-layout! name)
  "NAME, #f for free, becomes the layout of this frame's group, and the
   frame draws it. New panes take the group's most recent buffers that no
   pane shows; a pane with none stays blank. Answers NAME."
  (let* ((named (or name 'free))
         (set (panes-set-layout (panes--ensure-layout!) named))
         (filled (if (equal? named 'free)
                     set
                     (panes-fill-panes set (panes--fill-candidates set) panes--buffer-mode))))
    (panes-apply! filled))
  (layout-modeline!)
  name)

(define (panes-shown-buffers)
  "What the panes show, left to right."
  (let ((l (panes-layout))) (if l (map caddr (panes-visible l)) '())))

(define (panes-tile! algorithm buffers)
  "BUFFERS front the panes of layout ALGORITHM (panes--panes-tile!)."
  (panes--panes-tile! algorithm buffers))

(define (layout-for-count count)
  (cond ((<= count 1) 'single) ((<= count 2) 'two-pane) (else 'columns)))

(define (panes-tile-default! buffers)
  "BUFFERS front the panes of this group's layout, else of the layout that
   holds them."
  (panes-tile! (or (panes-current-layout) (layout-for-count (length buffers))) buffers))

(define (panes-raise-window! win)
  "Frame window WIN comes to the front of its pane and takes the focus;
   #f when the model holds no such window."
  (let* ((l (panes--ensure-layout!)) (k (panes-key-of-handle l win)))
    (and k (panes-apply! (panes-focus-window l k)))))

(public! 'panes-current-layout "(panes-current-layout) -> the layout of this frame's group, or #f when free")
(catalog-meta! 'function "panes-current-layout" 'effects '(read))
(public! 'panes-choose-layout! "(panes-choose-layout! NAME) -> NAME becomes this group's layout and the frame draws it; #f is free")
(public! 'panes-shown-buffers "(panes-shown-buffers) -> the buffers the panes show, left to right")
(catalog-meta! 'function "panes-shown-buffers" 'effects '(read))
(public! 'panes-tile! "(panes-tile! LAYOUT BUFFERS) -> BUFFERS front the panes of LAYOUT")
(public! 'panes-tile-default! "(panes-tile-default! BUFFERS) -> BUFFERS front the panes of this group's layout")
(public! 'panes-raise-window! "(panes-raise-window! WIN) -> WIN comes to the front of its pane and takes the focus")
(public! 'panes-display-apart! "(panes-display-apart! BUF AVOID) -> show BUF in a pane that is not the selected one and shows none of AVOID; the focus stays")
(public! 'panes-apart-panes "(panes-apart-panes AVOID) -> the panes that are not the selected one and show none of AVOID, nearest to the right first")
(catalog-meta! 'function "panes-apart-panes" 'effects '(read))
(public! 'panes-display-in-pane! "(panes-display-in-pane! BUF PANE) -> show BUF at the front of PANE; the focus stays")

;; The panes of a mode layout (window.scm define-mode-layout!).
;; A pane that may not exist yet: (ensure "NAME" "COMMAND") runs COMMAND
;; when NAME is absent, then uses NAME. This is what lets a declared
;; layout be the whole truth — kill a pane's buffer, ask for the layout
;; again, and the command builds it back. A plain "NAME" pane still
;; drops when it is missing, because a document with no scratch yet must
;; fill the frame alone.
(define (layout--ensure name maker)
  (unless (buffer-known? name)
    (when (string? maker) (run-command maker)))
  (and (buffer-known? name) name))

(define (layout--pane anchor pane)
  (cond ((equal? pane 'self) anchor)
        ((string? pane) (and (buffer-known? pane) pane))
        ((and (pair? pane) (equal? (car pane) 'ensure))
         (layout--ensure (car (cdr pane))
                         (and (pair? (cdr (cdr pane))) (car (cdr (cdr pane))))))
        ((symbol? pane)
         (let* ((raw (buffer-local-value pane anchor))
                (v (and (string? raw) (or (car (buffer-ids->names (list raw))) raw))))
           (and (string? v) (buffer-known? v) v)))
        (else #f)))

;; the buffers the spec names, in order, without repeats
(define (layout--panes anchor spec)
  (let loop ((rest (if (pair? spec) (cdr (cdr spec)) (list spec))) (acc '()))
    (if (null? rest)
        (reverse acc)
        (let ((b (layout--pane anchor (car rest))))
          (loop (cdr rest) (if (and b (not (member b acc))) (cons b acc) acc))))))

(define (layout--ratio spec) (if (pair? spec) (cadr spec) 0.5))

(define (apply-layout! anchor spec)
  "The frame as SPEC says (define-mode-layout!): its buffers front the
   panes, left to right, the first at SPEC's ratio and the rest equal;
   the window of ANCHOR takes the focus. The group keeps its layout
   while it has room for them, else it goes free. Answers the buffers."
  (let ((bufs (layout--panes anchor spec)))
    (when (pair? bufs)
      (let* ((name (panes-current-layout))
             (cap (and name (panes-layout-capacity name)))
             (algorithm (if (and cap (>= cap (length bufs))) name 'free)))
        (panes--panes-tile! algorithm bufs)
        (let* ((l (panes-layout))
               (n (length bufs))
               (r (layout--ratio spec))
               (r (if (and (number? r) (> r 0) (< r 1)) r (/ 1 n)))
               (ids (panes-pane-ids l))
               (l (if (> n 1)
                      (let loop ((ids ids) (i 0) (l l))
                        (if (or (null? ids) (>= i n))
                            l
                            (loop (cdr ids) (+ i 1)
                                  (panes-set-share l (car ids) (if (= i 0) r (/ (- 1 r) (- n 1)))))))
                      l))
               (k (panes-find l anchor)))
          (panes-apply! (if k (panes-focus-window l k) l)))))
    bufs))

(define (panes--layout-prompt!)
  "C-x l: a layout for this group. Moving through the list shows each
   one; the choice keeps it, and C-g gives back the layout you had."
  (let ((before (panes--ensure-layout!)))
    (minibuffer-read-preview "Window layout: "
      (map (lambda (n) (list (symbol->string n) (or (plist-get (panes-layout-spec n) 'doc) "")))
           (filter (lambda (n) (not (eq? n 'free))) (panes-layout-names)))
      (lambda (name) (panes-look! (panes-set-layout before (string->symbol name))))
      (lambda (name) (panes-choose-layout! (string->symbol name)) (message (string-append "Layout " name)))
      (lambda () (panes-apply! before))
      #f #f #f #f
      '(("1" "single") ("2" "two-pane") ("=" "halves") ("c" "columns") ("+" "two-chat")))))

(define-command "window-layout" "Choose this group's layout; each one shows as you move to it"
  panes--layout-prompt!)
(define-command "window-layout-single" "One window" (lambda () (panes-choose-layout! 'single)))
(define-command "window-layout-two-pane" "Two panes, the first two thirds" (lambda () (panes-choose-layout! 'two-pane)))
(define-command "window-layout-halves" "Two equal panes" (lambda () (panes-choose-layout! 'halves)))
(define-command "window-layout-columns" "Equal columns" (lambda () (panes-choose-layout! 'columns)))
(define-command "window-layout-two-chat" "Two equal panes and a narrow chat" (lambda () (panes-choose-layout! 'two-chat)))

;; --- the layouts drawn small ----------------------------------------------
;; One tile for each layout: a small drawing, one box for each column as
;; wide as its share, and the key that picks it. The pane card and the
;; window modal draw the same tiles.
(define panes-layout-tiles
  ;; (KEY NAME SHARES CHAT-LAST?). free is no choice: a frame goes free on
  ;; its own when it holds more than its layout, and a pane is added or
  ;; removed by hand
  '(("1" single (1) #f) ("2" halves (1 1) #f) ("3" two-pane (2 1) #f)
    ("4" columns (1 1 1) #f) ("5" two-chat (5 5 3) #t)))

(define (panes--tile-preview shares chat?)
  (let ((shares (if (and (equal? shares '(1 1 1)) (not chat?)
                         (integer? window-layout-columns) (> window-layout-columns 0))
                    (make-list window-layout-columns 1)
                    shares))
        (col (lambda (share cls kids)
               (list 'tag "div" 'class cls
                     'attrs (list (list "style" (string-append "flex:" (number->string share))))
                     'children kids))))
    (list 'tag "div" 'class (if (null? shares) "lt-preview lt-free" "lt-preview")
          'children
          (if (null? shares)
              (list (list 'tag "div" 'class "lt-col lt-plus" 'text "+"))
              (let loop ((s shares) (out '()))
                (if (null? s)
                    (reverse out)
                    (loop (cdr s)
                          (cons (if (and chat? (null? (cdr s)))
                                    (col (car s) "lt-col lt-chat"
                                         (map (lambda (side) (list 'tag "div" 'class (string-append "lt-bubble " side)))
                                              '("l" "r" "l")))
                                    (col (car s) "lt-col" '()))
                                out))))))))

(defcomponent 'panes/layouts
  "The layouts drawn small, one tile each with the key that picks it; the current one is marked. A tile's click is CLICK-PREFIX and the layout's name."
  '((current string optional "the layout on now, as two-pane; free or empty for none")
    (click-prefix string optional "what a tile's click starts with; cmd:window-layout- runs the layout's command")
    (key-prefix string optional "what goes before each tile's key, as M-"))
  '(current "halves" click-prefix "cmd:window-layout-")
  (lambda (p)
    (let ((current (component--get p 'current "free"))
          (prefix (component--get p 'click-prefix "cmd:window-layout-"))
          (kp (component--get p 'key-prefix "")))
      (list 'tag "div" 'class "lt-grid"
            'children
            (map (lambda (t)
                   (let ((name (symbol->string (cadr t))))
                     (list 'tag "div"
                           'class (if (equal? name current) "lt-tile lt-current" "lt-tile")
                           'click (string-append prefix name)
                           'attrs (list (list "title" (or (plist-get (panes-layout-spec (cadr t)) 'doc) name)))
                           'children (list (panes--tile-preview (caddr t) (cadddr t))
                                           (list 'tag "span" 'class "lt-name" 'text name)
                                           (list 'tag "kbd" 'class "lt-cap" 'text (string-append kp (car t)))))))
                 panes-layout-tiles)))))

(define (panes-layout-command name)
  "The command that chooses the layout NAME, as window-layout-halves."
  (string-append "window-layout-" (symbol->string name)))

(define-style! 'panes-layouts "
.lt-grid { display: grid; grid-template-columns: repeat(6, minmax(0, 104px)); justify-content: center; gap: 4px; }
.lt-tile { display: flex; flex-direction: column; align-items: center; gap: 6px; padding: 6px 2px; min-width: 0;
  cursor: pointer; border: 1px solid transparent; }
.lt-tile:hover { border-color: var(--border-bg); background: var(--hl-line-bg); }
.lt-tile.selected { border-color: var(--default-fg); background: var(--hl-line-bg); }
.lt-current { border-color: var(--accent-fg); }
.lt-preview { display: flex; gap: 3px; width: min(88px, 100%); aspect-ratio: 16 / 10; flex: 0 0 auto; overflow: hidden; padding: 3px; box-sizing: border-box;
  border: 1.5px solid var(--dim-fg); opacity: .8; }
.lt-free { border-style: dashed; }
.lt-col { flex: 1; min-height: 0; background: var(--dim-fg); opacity: .35; }
.lt-plus { background: none; opacity: 1; color: var(--dim-fg); display: flex; align-items: center; justify-content: center; line-height: 1; }
.lt-current .lt-preview { border-color: var(--accent-fg); opacity: 1; }
.lt-current .lt-col { background: var(--accent-fg); }
.lt-col.lt-chat { background: none; opacity: 1; border: 1px solid var(--dim-fg); display: flex; flex-direction: column;
  justify-content: flex-end; gap: 2px; padding: 2px; box-sizing: border-box; }
.lt-bubble { height: 4px; width: 70%; background: var(--dim-fg); opacity: .6; }
.lt-bubble.r { align-self: flex-end; background: var(--accent-fg); opacity: 1; }
.lt-current .lt-col.lt-chat { background: none; border-color: var(--accent-fg); }
.lt-name { font-size: .74em; color: var(--dim-fg); white-space: nowrap; text-align: center; max-width: 100%; overflow: hidden; text-overflow: ellipsis; }
.lt-cap { display: inline-flex; align-items: center; justify-content: center; min-width: 1.6em; height: 1.6em;
  padding: 0 4px; box-sizing: border-box; font-family: var(--font-mono); font-weight: 700; font-size: .8em;
  color: var(--default-fg); background: var(--hl-line-bg); border: 1px solid var(--border-bg); border-bottom-width: 3px; }
")

;; the strip scroll walks the stack of this pane
(define-command "layout-forward" "Bring the next window of this pane to the front" (lambda () (panes--cycle-pane-window! 1)))
(define-command "layout-backward" "Bring the previous window of this pane to the front" (lambda () (panes--cycle-pane-window! -1)))
(for-each
  (lambda (name) (catalog-meta! 'command name 'domain 'windows 'effects '(write display)))
  '("window-layout" "window-layout-single" "window-layout-two-pane"
    "window-layout-halves" "window-layout-columns" "window-layout-two-chat"
    "layout-forward" "layout-backward"))

(define panes--joined '())

(define (panes--joined! buf id)
  "group-joined-hook: BUF joined group ID. It goes into a window of ID's
   model when the command ends (panes--place-joined!), when its mode is
   set and the command has shown it or not."
  (set! panes--joined (cons (list buf id) panes--joined)))

(define (panes--place-joined!)
  "post-command-hook: a buffer that joined a group and that no window of
   the group's model holds joins the back of its mode's window, else a
   new window behind the last pane (panes--consolidate-homes). A buffer
   panes--group-buffers leaves out stays out. It does not draw."
  (unless (null? panes--joined)
    (let ((joined (reverse panes--joined)))
      (set! panes--joined '())
      (for-each
        (lambda (e)
          (let* ((buf (car e)) (id (cadr e)) (l (panes-layout-of id)))
            (when (and l (buffer-known? buf)
                       (equal? (group-resolve-id (buffer-group buf)) id)
                       (not (string-prefix? " " buf))
                       (fill-candidate? buf)
                       (not (buffer-context-only? buf))
                       (not (member buf (panes-buffers l))))
              (let ((after (panes--consolidate-homes l panes--buffer-mode
                             (list (panes--buffer-mode buf)) (list buf))))
                (if (equal? id (frame-group))
                    (panes-layout-set! after)
                    (panes--layout-store! id (panes-unique-buffers after)))))))
        joined))))

(define (panes--frame-attached!)
  "A client attached this frame: when the frame's live windows do not match
   its model (for example, a tab reattaching after idle frame expiry made a
   fresh single leaf), draw the group's layout again so panes and sidebar
   come back."
  (let* ((l (or (panes-layout) (and (frame-group) (panes--seed! (frame-group)))))
         (ws (map car (window-list)))
         (missing?
           (and l (pair? (panes-panes l))
                (find (lambda (p)
                        (let ((ks (panes-keys p)))
                          (if (pair? ks)
                              (not (member (car ks) ws))
                              (not (member (plist-get p 'blank) ws)))))
                      (panes-panes l)))))
    (when missing?
      (panes-apply! (panes-validate l buffer-known?)))))

(add-hook! 'frame-attach-hook 'panes--frame-attached!)

(define (panes-mode--install!)
  "The hooks, installed. It draws nothing. The doors are no part of it:
   select-window! and window-set-buffer! (window.scm) and
   switch-to-buffer-here! (editor.scm) call the model themselves, through
   panes--focus-follows!, panes--show-follows! and panes--show-here!.
   Hooks: buffer-kill-repair runs panes--kill-repair!, and group-joined-hook with
   post-command-hook give a buffer that joins a group a window
   (panes--place-joined!). No window hook writes the model."
  (add-hook! 'group-joined-hook 'panes--joined!)
  (add-hook! 'post-command-hook 'panes--place-joined!)
  (add-hook! '(buffer-kill-repair panes) 'panes--kill-repair!)
  (add-hook! 'frame-attach-hook 'panes--frame-attached!)
  ;; an install over an older one drops the hooks that read the frame back,
  ;; and the rename hook: a model of ids needs nothing on a rename; and the
  ;; advice that once made the doors and the layout history
  (advice-remove! 'select-window! 'panes)
  (advice-remove! 'window-set-buffer! 'panes)
  (advice-remove! 'switch-to-buffer-here! 'panes)
  (advice-remove! 'panes-layout-set! 'panes-history)
  (remove-hook! 'buffer-renamed-hook 'panes--rename!)
  (remove-hook! 'window-configuration-change-hook 'panes--reconcile!)
  (remove-hook! 'window-state-change-hook 'panes--note-focus!))

(define (panes--current-pane l)
  "The pane of the selected window, an empty pane's blank window
   included; #f when the selection is in neither."
  (let ((k (panes-key-of-handle l (active-window))))
    (or (and k (panes-pane-of l k)) (panes--empty-pane-of (active-window)))))

(define (panes-add-empty-pane l pid)
  "An empty pane right of PID's column (the end when #f): (LAYOUT ID).
   The capacity grows to hold it."
  (let* ((col (and pid (find (lambda (c) (member pid (map (lambda (p) (plist-get p 'id)) c))) (panes-columns l))))
         (i (and col (panes--index-of (plist-get (car (reverse col)) 'id) (panes-pane-ids l))))
         (added (panes-add-pane l (if i (+ i 1) (panes-pane-count l))))
         (l (car added)))
    (list (if (> (panes-column-count l) (panes-capacity l)) (panes-set-capacity l (panes-column-count l)) l)
          (cadr added))))

(define (panes--move-current-pane! dir)
  "s-S-<arrow>: the windows of the selected pane trade places with those
   of the pane DIR of it (left, right, up or down), and the focus goes
   with them. The panes keep their places and sizes. #t when it moved;
   at the edge, a message and #f."
  (let* ((l (panes--ensure-layout!))
         (pid (panes--current-pane l))
         (to (and pid (panes--pane-toward l dir))))
    (if to
        (begin (panes-apply! (panes-set-focus (panes-swap-panes l pid to) to)) #t)
        (begin (message "No pane that way") #f))))

(defcustom 'pane-shift-merge-same-mode #f
  "When on, S-<arrow> puts the moved window on top of a window of the same mode in the next pane, not as a new window in that pane."
  'group 'windows 'type 'boolean)

(define (panes--shift-window! dir)
  "S-<arrow>: the focused window moves to the front of the pane DIR of
   it (left, right, up or down), and that pane takes the focus. From the
   sidebar, moving inward raises the buffer out of the sidebar (removing
   its sidebar toggle) and places it at the front of the adjacent pane.
   With pane-shift-merge-same-mode on, a window of the same mode in that
   pane takes the moved stack on top of its own instead. A move never
   makes a pane: at the edge, a message and #f. A pane it leaves empty
   stays, and shows the empty pane. #t when it moved."
  (let* ((l (panes--ensure-layout!))
         (side (and (boundp 'sidebar-window) (sidebar-window)))
         (edge (and side (if (equal? sidebar-side "right") 'right 'left))))
    (if (and side (equal? (active-window) side))
        (let ((ids (panes-pane-ids l)))
          (if (and (member dir '(left right)) (not (equal? dir edge)) (pair? ids))
              (let* ((buf (window-buffer side))
                     (to (if (equal? edge 'left) (car ids) (car (reverse ids))))
                     (mode (panes--buffer-mode buf)))
                (when (boundp 'sidebar--raise-buffer!)
                  (sidebar--raise-buffer! buf))
                (let* ((l2 (panes--ensure-layout!))
                       (same (and pane-shift-merge-same-mode
                                  (find (lambda (k) (equal? (panes-window-mode l2 k) mode))
                                        (panes-pane-keys l2 to)))))
                  (if same
                      (panes-apply! (panes-focus-window (panes-show l2 same buf) same))
                      (let ((made (panes-add-window l2 to buf mode)))
                        (panes-apply!
                          (panes-focus-window
                            (panes--update-pane (car made) to (lambda (p) (panes--put p 'blank #f)))
                            (cadr made))))))
                (message (string-append buf " moved out of the sidebar"))
                #t)
              (begin (message "No pane that way") #f)))
        (let* ((key (panes-key-of-handle l (active-window)))
               (to (and key (panes--pane-toward l dir)))
               (mode (and to pane-shift-merge-same-mode (panes-window-mode l key)))
               (same (and mode (find (lambda (k) (equal? (panes-window-mode l k) mode)) (panes-pane-keys l to)))))
          (cond ((not to) (message "No pane that way") #f)
                (same (panes-apply! (panes-focus-window (panes-merge-window l key same) same)) #t)
                (else (panes-apply! (panes-set-focus (panes-move-window l key to) to)) #t))))))

;;; --- motion between panes ------------------------------------------------------
;;; The panes are one row: left and previous are the pane before, right and
;;; next the pane after, and nothing is above or below. Each motion changes
;;; the model and the draw shows it.

(define (panes--pane-toward l dir)
  "The pane DIR of the focused one, or #f at the edge. Left and right
   step to the next column, to the pane level with this one or its
   last; up and down step in the column; previous and next step in
   pane order."
  (let* ((pid (panes--current-pane l))
         (ids (panes-pane-ids l))
         (cols (map (lambda (c) (map (lambda (p) (plist-get p 'id)) c)) (panes-columns l)))
         (ci (and pid (panes--index-of #t (map (lambda (c) (and (member pid c) #t)) cols))))
         (ri (and ci (panes--index-of pid (list-ref cols ci))))
         (at (lambda (lst j) (and j (>= j 0) (< j (length lst)) (list-ref lst j)))))
    (and pid
         (cond ((member dir '(previous next))
                (at ids (+ (panes--index-of pid ids) (if (equal? dir 'next) 1 -1))))
               ((member dir '(left right))
                (let ((c (at cols (+ ci (if (equal? dir 'right) 1 -1)))))
                  (and c (list-ref c (min ri (- (length c) 1))))))
               ((member dir '(up down))
                (at (list-ref cols ci) (+ ri (if (equal? dir 'down) 1 -1))))
               (else #f)))))

(define (panes--focus-only! layout)
  "LAYOUT, which differs from the model only in its focus, becomes the
   model and its focused pane's window is selected. Moving the focus
   changes no stack, so nothing is checked, sealed or arranged: on
   vidura panes-apply! spent ~200 ms of each Cmd-L/R on the group seal
   of 282 buffers. #f when the focused pane's window is not on screen,
   for panes-apply! to draw it."
  (let* ((handles (map (lambda (i) (if (pair? i) (car i) i)) (panes--pane-handles layout)))
         (target (and (pair? handles) (panes--focus-handle layout handles))))
    (and target (window-exists? target)
         (let ((g (panes--group-key)))
           (set-frame-local! 'panes-layouts (alist-put (panes--store) (or g 'none) layout))
           (when (and (string? g) (group-resolve-id g) (not (panes-frame-layout)))
             (group-layout-set! g layout))
           (when (boundp 'panes-history-note!) (panes-history-note! layout))
           (set! panes--applying #t)
           (unwind-protect
             (lambda () (unless (equal? (active-window) target) (select-window! target)))
             (lambda () (set! panes--applying #f)))
           layout))))

(define (panes--focus! layout)
  "The focus moved: the short way when its window is on screen."
  (or (panes--focus-only! layout) (panes-apply! layout)))

(define (focus-move! dir)
  "The focus goes to the pane DIR; at the edge it goes to the sidebar on
   that edge (sidebar.scm), else a message. From the sidebar, the way
   back goes to the adjacent column (returning to sidebar-return when it
   sits there)."
  (let* ((side (and (boundp 'sidebar-window) (sidebar-window)))
         (edge (and side (if (equal? sidebar-side "right") 'right 'left)))
         (side-dir (cond ((equal? dir 'previous) 'left)
                         ((equal? dir 'next) 'right)
                         (else dir))))
    (if (and side (equal? (active-window) side))
        (if (and (member side-dir '(left right)) (not (equal? side-dir edge)))
            (let* ((l (panes--ensure-layout!))
                   (cols (panes-columns l))
                   (adj-col (and (pair? cols)
                                 (map (lambda (p) (plist-get p 'id))
                                      (if (equal? edge 'left) (car cols) (car (reverse cols))))))
                   (back (and (boundp 'sidebar--return-window) (sidebar--return-window)))
                   (back-pane (and back
                                   (let ((k (panes-key-of-handle l back)))
                                     (or (and k (panes-pane-of l k))
                                         (panes--empty-pane-of back)))))
                   (target (cond ((and back-pane adj-col (member back-pane adj-col)) back-pane)
                                 ((pair? adj-col) (car adj-col))
                                 (else #f))))
              (when target
                (panes--focus! (panes-set-focus l target))
                (chat-snap-to-input!)))
            (message (string-append "No window " (symbol->string dir))))
        (let* ((l (panes--ensure-layout!)) (to (panes--pane-toward l dir)))
          (cond (to (panes--focus! (panes-set-focus l to)) (chat-snap-to-input!))
                ((and side (equal? side-dir edge))
                 (set-frame-local! 'sidebar-return (active-window))
                 (select-window! side)
                 (chat-snap-to-input!))
                (else (message (string-append "No window " (symbol->string dir)))))))))

(define (focus-move-safe! dir) (focus-move! dir))

(define (window-swap! dir)
  "This window and the front window of the pane DIR trade places, each
   with its stack; the focus goes along. #t when they moved."
  (let* ((l (panes--ensure-layout!))
         (to (panes--pane-toward l dir))
         (a (panes-key-of-handle l (active-window)))
         (ks (if to (panes-pane-keys l to) '())))
    (if (and a (pair? ks))
        (begin (panes-apply! (panes-focus-window (panes-swap-windows l a (car ks)) a)) #t)
        (begin (message (string-append "No window " (symbol->string dir))) #f))))

(define (buffer-move! dir)
  "This buffer goes to the front window of the pane DIR, which takes the
   focus; in an empty pane it gets a window of its own."
  (let* ((l (panes--ensure-layout!))
         (buf (window-buffer (active-window)))
         (to (panes--pane-toward l dir))
         (ks (if to (panes-pane-keys l to) '())))
    (cond ((not (and buf (panes-find l buf))) (message "Cannot move this buffer"))
          ((pair? ks) (panes-apply! (panes-focus-window (panes-move-buffer l buf (car ks)) (car ks))))
          (to (let ((made (panes-add-window (panes-drop-buffer l buf) to buf (panes--buffer-mode buf))))
                (panes-apply! (panes-focus-window (car made) (cadr made)))))
          (else (message "No neighboring pane")))))

(define (window-eat! &optional dir)
  "The pane DIR (right, else left) goes, and its windows wait behind this
   pane's, so no buffer closes."
  (let* ((l (panes--ensure-layout!))
         (me (panes--current-pane l))
         (nb (if dir (panes--pane-toward l dir) (or (panes--pane-toward l 'right) (panes--pane-toward l 'left)))))
    (if (not (and me nb))
        (message "No neighboring pane")
        (panes-apply!
          (panes-set-focus
            (panes-remove-pane
              (fold (lambda (l k) (panes-move-window l k me (length (panes-pane-keys l me))))
                    l (panes-pane-keys l nb))
              nb)
            me)))))

(define-command "pane-move-left" "Swap this pane's windows with the pane to the left"
  (lambda () (panes--move-current-pane! 'left)))

(define-command "pane-move-right" "Swap this pane's windows with the pane to the right"
  (lambda () (panes--move-current-pane! 'right)))

(define-command "pane-move-up" "Swap this pane's windows with the pane above"
  (lambda () (panes--move-current-pane! 'up)))

(define-command "pane-move-down" "Swap this pane's windows with the pane below"
  (lambda () (panes--move-current-pane! 'down)))

(define (panes--cycle-pane-window! step)
  "The next window of the focused pane comes to its front; the one that
   was there goes to the back, so stepping on walks the whole pane.
   STEP 1 is forward, -1 is back. The pane keeps the focus, and the
   new front window flashes its overlay text (window-flash.scm). A message
   and #f when the pane has fewer than two windows."
  (let* ((l (panes--ensure-layout!))
         (k (panes-key-of-handle l (active-window)))
         (pid (and k (panes-pane-of l k)))
         (ks (if pid (panes-pane-keys l pid) '())))
    (if (< (length ks) 2)
        (begin (message "No other window in this pane") #f)
        (begin
          (let ((front (if (> step 0) (cadr ks) (car (reverse ks)))))
            (panes-apply!
              (if (> step 0)
                  (panes-set-focus (panes-move-window l (car ks) pid (- (length ks) 1)) pid)
                  (panes-focus-window l front)))
            (window-flash! (panes-handle l front) (panes-window-buffer l front)))
          #t))))

(define-command "pane-next-window" "Bring the next window of this pane to the front"
  (lambda () (panes--cycle-pane-window! 1)))

(define-command "pane-previous-window" "Bring the previous window of this pane to the front"
  (lambda () (panes--cycle-pane-window! -1)))

(define (panes--split-sensibly l)
  "How pane-add splits the selected window, as Emacs's
   split-window-sensibly: h, a column beside it, when it is wider than
   tall and a column fits; else v, a pane under it. A text row is about
   twice as tall as a column is wide."
  (if (and (panes-under-capacity? l) (>= (window-cols) (* 2 (window-rows)))) 'h 'v))

(define-command "pane-add" "Add an empty pane beside this one, or under it when it is taller than wide or the row is full; you stay where you are"
  (lambda ()
    (let* ((l (panes--ensure-layout!))
           (pid (or (panes--current-pane l) (panes-focus l)))
           (added (if (equal? (panes--split-sensibly l) 'v) (panes-split-below l pid) (panes-add-empty-pane l pid))))
      ;; the focus stays on this pane: the draw keeps you here
      (panes-apply! (panes-set-focus (car added) pid)))))

(define-command "column-add" "Add an empty column at the right edge; you stay where you are"
  (lambda ()
    (let* ((l (panes--ensure-layout!))
           (pid (or (panes--current-pane l) (panes-focus l)))
           (added (panes-add-empty-pane l #f)))
      (panes-apply! (panes-set-focus (car added) pid)))))

(define-command "column-remove" "Hide the rightmost column with its windows; pane-restore brings each pane back"
  (lambda ()
    (let* ((l (panes--ensure-layout!))
           (cols (panes-columns l))
           (pid (or (panes--current-pane l) (panes-focus l))))
      (if (<= (length cols) 1)
          (message "The last column stays")
          (let* ((gone (map (lambda (p) (plist-get p 'id)) (car (reverse cols))))
                 (l (let loop ((acc l) (ids gone)) (if (null? ids) acc (loop (panes-hide-pane acc (car ids)) (cdr ids))))))
            ;; the capacity shrinks with the row, as column-add grows it
            (let ((l (panes-set-capacity l (panes-column-count l))))
              (panes-apply! (if (member pid gone) l (panes-set-focus l pid)))))))))

(define (panes-split-off! bufs &optional from)
  "BUFS go to a second window of their mode, beside FROM; the new
   window is selected. Without FROM: the window of the first of BUFS
   that a window holds, else the window of the mode of the first.
   Answers the new handle; a message and #f when there is no window to
   split, or FROM would be left empty."
  (let* ((l (panes--ensure-layout!))
         (from (or from
                   (find (lambda (k) k) (map (lambda (b) (panes-find l b)) bufs))
                   (panes-mode-window l (panes--buffer-mode (car bufs)))))
         (split (and from (panes-split-off l bufs from))))
    (cond ((not from) (message "No window of this mode to split") #f)
          ((not split) (message "The window would be left empty") #f)
          (else
            (panes-handle (panes-apply! (panes-focus-window (car split) (cadr split))) (cadr split))))))

(define-command "buffer-pop"
  "Move this buffer to a second window of its mode, beside this one; ibuffer's split action moves the marked buffers"
  (lambda ()
    (let ((buf (window-buffer (active-window))))
      (cond ((not buf) #f)
            (else (panes-split-off! (list buf)
                                    (panes-key-of-handle (panes--ensure-layout!) (active-window))))))))

(define-command "panes-adopt"
  "Read this frame as it stands into the window model, and lay it out from the model"
  panes-adopt
  'show (lambda (model) (panes-apply! (panes-fit-capacity model))))

(public! 'panes-layout "(panes-layout) -> the window model of this frame's group, or #f")
(catalog-meta! 'function "panes-layout" 'effects '(read))
(public! 'panes-layout-of "(panes-layout-of G) -> the layout of group G on this frame, else G's record, or #f")
(catalog-meta! 'function "panes-layout-of" 'effects '(read))
(public! 'panes-apply! "(panes-apply! LAYOUT) -> lay the frame out as LAYOUT and keep it as this group's model")
(public! 'panes-frame-layout "(panes-frame-layout) -> the layout this frame keeps whatever its group's is, or #f")
(public! 'panes-frame-layout-set! "(panes-frame-layout-set! NAME) -> this frame keeps layout NAME, #f its group's; the group's record does not change")
(public! 'panes-waiting-windows "(panes-waiting-windows) -> (KEY BUFFER) for each window of this frame's layout that waits off the screen")
(catalog-meta! 'function "panes-waiting-windows" 'effects '(read))
(public! 'panes-adopt "(panes-adopt) -> this frame as a layout: one pane per window on screen")
(catalog-meta! 'function "panes-adopt" 'effects '(read))
;; panes.scm's layout calls, stamped here: they answer a new layout and touch nothing else
(for-each (lambda (e) (public! (car e) (cadr e) 'windows) (catalog-meta! 'function (symbol->string (car e)) 'effects '(pure)))
  '((panes-show "(panes-show LAYOUT KEY BUF) — LAYOUT with BUF at the front of window KEY and KEY at the front of its pane")
    (panes-pop "(panes-pop LAYOUT KEY) — (LAYOUT NEXT): window KEY's shown buffer leaves it; an emptied window closes")
    (panes-swap-windows "(panes-swap-windows LAYOUT A B) — LAYOUT with windows A and B in each other's places")
    (panes-drop-buffer "(panes-drop-buffer LAYOUT BUF) — LAYOUT with BUF out of every window, as for a kill")
    (panes-consolidate "(panes-consolidate LAYOUT [MODE-OF MODES EXTRA]) — LAYOUT with one window for each mode")
    (panes-validate "(panes-validate LAYOUT LIVE?) — LAYOUT without the buffers LIVE? rejects")))
(public! 'panes-set-layout "(panes-set-layout LAYOUT NAME) — LAYOUT fitted to layout NAME's capacity and shares" 'windows)
(catalog-meta! 'function "panes-set-layout" 'effects '(read))
(public! 'define-layout! "(define-layout! NAME &rest PROPS) — define or replace layout NAME: 'capacity, 'shares, 'doc" 'windows)
(catalog-meta! 'function "define-layout!" 'effects '(write))
(public! 'panes-display-beside! "(panes-display-beside! BUF OWNER) — show BUF in the pane beside OWNER's, never over it; answers the window" 'windows)
(catalog-meta! 'function "panes-display-beside!" 'effects '(write display))

(define (panes--column-head layout pid)
  "The id of the first pane in PID's column, or PID."
  (let ((col (find (lambda (c) (member pid (map (lambda (p) (plist-get p 'id)) c)))
                   (panes-columns layout))))
    (if (pair? col) (plist-get (car col) 'id) pid)))

(define (panes--avoid-plain-snap layout heads)
  "When LAYOUT's named spec sets custom shares and every column holds
   the same share, nudge the first column slightly so panes-layout-shares
   keeps the dragged shares instead of snapping back to the layout default."
  (let* ((spec (panes-layout-spec (panes-layout-name layout)))
         (f (and spec (plist-get spec 'shares)))
         (ps (map car (panes-columns layout)))
         (raw (map (lambda (p) (panes--positive (plist-get p 'share))) ps)))
    (if (and (procedure? f)
             (pair? heads)
             (>= (length raw) 2)
             (let ((first (car raw)))
               (null? (filter (lambda (s) (> (abs (- s first)) 1e-5)) raw))))
        (let* ((hid (car heads))
               (hp (panes-pane layout hid))
               (hs (and hp (panes--positive (plist-get hp 'share)))))
          (if hs (panes-set-share layout hid (+ hs 1e-4)) layout))
        layout)))

(define (panes-resize-columns! pairs &optional left right)
  "Apply dragged column widths from PAIRS, a list of (WIN SHARE) entries.
   LEFT and RIGHT are the adjacent window ids across the dragged divider.
   Updates sidebar-width when the drag touches the sidebar, sets each
   pane column's share, redraws once, and keeps the active window selected."
  (let* ((me (active-window))
         (sw (and (boundp 'sidebar-window) (sidebar-window)))
         (dragged-side? (and sw (or (equal? left sw) (equal? right sw))))
         (side-pair (and sw (assoc sw pairs)))
         (side-changed? #f))
    (when (and dragged-side?
               side-pair
               (pair? (cdr side-pair))
               (number? (cadr side-pair))
               (> (cadr side-pair) 0)
               (boundp 'sidebar-set-width!))
      (sidebar-set-width! (cadr side-pair) #t)
      (set! side-changed? #t))
    (let ((l (panes-layout)))
      (cond
        (l
         (let loop ((xs pairs) (acc l) (heads '()))
           (if (null? xs)
               (if (or (pair? heads) side-changed?)
                   (let ((final (panes--avoid-plain-snap acc (reverse heads))))
                     (panes-apply! final)
                     (when (and me (window-exists? me) (not (equal? me (active-window))))
                       (select-window! me))
                     #t)
                   #f)
               (let* ((item (car xs))
                      (win (and (pair? item) (car item)))
                      (share (and (pair? item) (pair? (cdr item)) (cadr item))))
                 (if (or (equal? win sw) (not (number? share)) (<= share 0))
                     (loop (cdr xs) acc heads)
                     (let* ((k (panes-key-of-handle acc win))
                            (pid (or (and k (panes-pane-of acc k))
                                     (panes--empty-pane-of win)))
                            (hid (and pid (panes--column-head acc pid))))
                       (if (and hid (not (member hid heads)))
                           (loop (cdr xs) (panes-set-share acc hid share) (cons hid heads))
                           (loop (cdr xs) acc heads))))))))
        (side-changed?
         (when (and (boundp 'sidebar--redraw!) (sidebar-window)) (sidebar--redraw!))
         #t)
        (else #f)))))

(public! 'panes-resize-columns! "(panes-resize-columns! PAIRS [LEFT RIGHT]) - set column widths from (WIN SHARE) pairs after a mouse drag" 'windows)
(catalog-meta! 'function "panes-resize-columns!" 'effects '(write display))

;;; --- the pane home and the pane card -------------------------------------
;;
;; M-x pane-menu shows a page in the pane you are in: what you can do with
;; the pane (the empty pane's actions), the layouts with a small preview of
;; each, a few next steps picked from what is going on, and the tutorial's
;; lessons. Every row is a click and most have a key; q goes back.

(domain! 'windows)
(effects! '(write display))

(define pane-home-buffer "*pane home*")
(define pane-card-buffer "*pane card*")

;; (KEY LABEL COMMAND)
(define pane-home--actions
  '(("b" "Switch buffer" "pane-switch-buffer")
    ("f" "Open a file" "find-file")
    ("t" "Go to todos" "todo")
    ("c" "New chat" "pane-home-new-chat")
    ("a" "Add a pane beside" "pane-add")
    ("r" "Bring back a hidden pane" "pane-restore")
    ("k" "Remove this pane" "pane-remove")))

(define (pane-home--hidden-pane?)
  "#t when a pane is hidden and pane-restore can bring it back."
  (let ((l (panes-layout))) (and l (cadr (panes-restore-pane l)) #t)))

(define (pane-home--shown-actions)
  "The actions that can do something now: no restore without a hidden pane."
  (let ((n (pane-home--review-count)))
    (map (lambda (a)
           ;; the todos row counts the tasks that wait for your review
           (if (and (equal? (caddr a) "todo") (> n 0))
               (list (car a) (string-append (cadr a) " (" (number->string n) ")") (caddr a))
               a))
         (if (pane-home--hidden-pane?)
             pane-home--actions
             (filter (lambda (a) (not (equal? (caddr a) "pane-restore"))) pane-home--actions)))))

(define (pane-home--review-count)
  "The tasks of the group you are in that wait for your review: the ones
   the todo list opens on. 0 until the todo files are found: a page drawn
   when its buffer wakes must not walk the folders for a count."
  (if (not (and (boundp 'todo-ready?) (todo-ready?)))
      0
      (let ((g (frame-group)))
        (length (filter (lambda (t) (or (not g) (equal? (plist-get t 'group) g)))
                        (todo-list '(state "review")))))))

(define (pane-home--current-layout)
  (or (and (boundp 'panes-current-layout) (panes-current-layout)) 'free))

(define (pane-home--tutorial-lesson)
  "The lesson the reader is on, or the first."
  (let* ((ls (tutorial-lessons))
         (cur (and (boundp '*tutorial-current*) *tutorial-current*))
         (l (and cur (find (lambda (l) (equal? (plist-get l 'slug) cur)) ls))))
    (or l (and (pair? ls) (car ls)))))

(define (pane-home--inference-ready?)
  "#t when new chats have a model that can answer: one is chosen and its
   connector is ready."
  (and (or (not (boundp 'setup-chosen-connector)) (setup-chosen-connector))
       (or (not (boundp 'llm-connectors-state))
           (equal? (llm-connectors-state *default-connector*) "ready"))))

(define-command "pane-card-chat-new" "Start a new chat in this card's pane, even when a chat window is open elsewhere"
  (lambda ()
    ;; the usual placement joins a chat window elsewhere; the card's pane wins
    (let* ((l (panes--ensure-layout!))
           (pid (and l (panes--current-pane l)))
           (g (or (frame-group) (group-ensure! (current-buffer))))
           (id (and g (group-resolve-id g))))
      (if (not id)
          (message "No group for a chat")
          (let ((buf (group-chat-new-name id)) (record (group-record-by-id id)))
            (buffer-create buf)
            (group-chat-init! buf id)
            (when (boundp 'llm-default-bundle-apply!) (llm-default-bundle-apply! buf id))
            (chat-set-group! buf id)
            (unless (and record (group-record-primary-chat-id record))
              (group-record-update! id 'primary-chat-id (chat-stable-id! buf)))
            (when (boundp 'workspace-chat-inherit!) (workspace-chat-inherit! buf (group-name id)))
            ;; panes-display-in-pane! takes a chat window in another pane
            ;; first; the card's chat stays in the card's pane
            (if pid
                (let* ((l (panes--ensure-layout!))
                       (mode (panes--buffer-mode buf))
                       (same (find (lambda (k) (equal? (panes-window-mode l k) mode))
                                   (panes-pane-keys l pid)))
                       (placed (if same
                                   (list (panes-show (panes-drop-buffer l buf) same buf) same)
                                   (panes-add-window (panes-drop-buffer l buf) pid buf mode)))
                       (l (panes-set-focus (panes-raise (car placed) (cadr placed)) pid)))
                  (panes-apply! l)
                  (window-log-note! "pane card chat" buf "->" (cadr placed)))
                (switch-to-buffer-here! buf))
            (with-current-buffer buf (lambda () (end-of-buffer!)))
            buf))))
  'modes '(pane-card-mode))

(define-command "pane-home-new-chat" "Start a new chat, or set up a model first when none can answer; from an empty pane or its card the chat opens in that pane"
  (lambda ()
    (run-command (cond ((not (pane-home--inference-ready?)) "setup-inference")
                       ((or (pane-card? (current-buffer))
                            (equal? (current-buffer) panes-empty-buffer))
                        "pane-card-chat-new")
                       (else "chat-new")))))

(define (pane-home--next-steps)
  "At most four steps, each (KEY LABEL CLICK); with no model set up, setting
   one up comes first."
  (let* ((setup (if (pane-home--inference-ready?) '()
                    (list (list "S" "Set up a model so chats can answer" "cmd:setup-inference"))))
         (steps (append
                  setup
                  (list (list "p" "Find any command by what it does" "cmd:command-palette")
                        (list "g" "Start a group for a new task" "cmd:group-new")
                        (list "?" "Help about what is here" "cmd:contextual-help")))))
    (list-head steps (min 4 (length steps)))))

(define (pane-home--section title children)
  (list 'tag "div" 'class "ph-section"
        'children (cons (list 'tag "div" 'class "ph-heading" 'text title) children)))

(define (pane-home--blocks . empty?)
  "The page as blocks; for the empty pane (EMPTY? #t) it is titled so and has no foot."
  (let ((current (pane-home--current-layout)) (empty? (and (pair? empty?) (car empty?))))
    (list
      (list 'tag "div" 'class "ph"
            'children
            (list
              (list 'tag "div" 'class "ph-title" 'text (if empty? "Empty pane" "This pane"))
              (list 'tag "div" 'class "ph-sub" 'text "Pick what goes here, how the panes are laid out, or what to learn next.")
              (component 'ui/actions
                (list 'class "ph-actions"
                      'actions (map (lambda (a) (append (list (string-append "cmd:" (caddr a)) (cadr a) (car a))
                                                        (if (equal? (car a) "k") '("quiet") '())))
                                    (pane-home--shown-actions))))
              (pane-home--section "Layout"
                (list (component 'panes/layouts (list 'current (symbol->string current)))))
              (list 'tag "div" 'class "ph-foot" 'text (if empty? "" "q goes back to what this pane showed")))))))

(define (pane-home--text)
  "The page as text, for a client that draws text."
  (let* ((line (lambda (k label) (string-append "   " (string-pad-right k 4) label "\n")))
         (rows (lambda (title items) (apply string-append (string-append "\n   " title "\n") items))))
    (string-append
      "\n   This pane\n"
      (rows "" (map (lambda (a) (line (car a) (cadr a))) (pane-home--shown-actions)))
      (rows "Layout" (map (lambda (t) (line (car t) (symbol->string (cadr t)))) panes-layout-tiles))
      "\n   q goes back\n")))

(define (pane-home--render!)
  (buffer-set-text! pane-home-buffer (pane-home--text) #t)
  (buffer-set-local! pane-home-buffer 'render-blocks (pane-home--blocks))
  (buffer-set-local! pane-home-buffer 'render-mode "blocks"))

(define (pane-home--open-lesson! slug)
  (let ((l (find (lambda (l) (equal? (plist-get l 'slug) slug)) (tutorial-lessons))))
    (when (and l (boundp 'tutorial--go!)) (tutorial--go! l))
    (tutorial-open!)))

(add-hook! (list 'block-click 'pane-home)
  (lambda (buf id)
    (and (or (member buf (list pane-home-buffer panes-empty-buffer)) (pane-card? buf))
         (cond ((string-prefix? "cmd:" id) (run-command (substring id 4 (string-length id))) #t)
               ((string-prefix? "lesson:" id) (pane-home--open-lesson! (substring id 7 (string-length id))) #t)
               (else #f)))))

(define-style! 'pane-home "
.ph { display: flex; flex-direction: column; gap: 6px; max-width: 560px;
  margin: 0 auto; padding: 8vh 24px 24px; }
.ph-title { font-size: 1.15em; font-weight: 600; color: var(--default-fg); }
.ph-sub { color: var(--dim-fg); font-size: 0.92em; margin-bottom: 10px; }
.ph-section { margin-top: 16px; display: flex; flex-direction: column; gap: 6px; }
.ph-heading { color: var(--dim-fg); font-size: 0.8em; letter-spacing: 0.06em; text-transform: uppercase; }
.ph-actions { display: flex; flex-wrap: wrap; gap: 4px; }
.ph-actions .c-action.quiet { opacity: 0.7; }
.ph-foot { margin-top: 18px; color: var(--dim-fg); font-size: 0.85em; }
")

(define-mode "pane-home-mode" (lambda () (pane-home--render!)))
(mode-doc! "pane-home-mode" "A home page for this pane. b moves a window here, f opens a file, t goes to the todos, c starts a chat, a adds a pane, r brings back a hidden one and k removes this one. 1 to 6 choose a layout, each drawn small. The next steps change with what waits for you: S sets up a model when none can answer (c does too), R reviews tasks, T goes on with the tutorial, p finds a command, g starts a group, ? helps. A lesson opens on a click, L lists them all, G draws the page again and q goes back.")

(define-command "pane-home-back" "Go back to what this pane showed before its home page"
  (lambda () (run-command "previous-buffer"))
  'modes '(pane-home-mode))

(define-command "pane-home-refresh" "Draw the home page again"
  (lambda () (pane-home--render!))
  'modes '(pane-home-mode))

(mode-keys! "pane-home-mode"
  (append (map (lambda (a) (list (car a) (caddr a))) pane-home--actions)
          (map (lambda (t) (list (car t) (panes-layout-command (cadr t)))) panes-layout-tiles)
          '(("S" "setup-inference") ("R" "todo") ("T" "tutorial") ("p" "command-palette") ("g" "group-new")
            ("?" "contextual-help") ("L" "tutorial-index")
            ("G" "pane-home-refresh") ("q" "pane-home-back"))))

(define-command "pane-menu" "A home page for this pane: actions, layouts with previews, next steps and tutorials"
  (lambda ()
    (unless (and (buffer-exists? pane-home-buffer)
                 (equal? (buffer-local-value 'mode-name pane-home-buffer) "pane-home-mode"))
      (buffer-create pane-home-buffer)
      (with-current-buffer pane-home-buffer (lambda () (set-mode! "pane-home-mode"))))
    (pane-home--render!)
    (switch-to-buffer! pane-home-buffer)))

;; the empty pane's commands work in every pane, so M-x offers them everywhere
(for-each (lambda (c) (command-modes! c '()))
          '("pane-take-window" "pane-remove" "pane-restore"))

;; hiding or restoring a pane redraws the empty pane and the home page
(define (pane-home--redraw!)
  "Draw again each visible page of a pane whose content changed: the empty
   pane, the pane home and each pane card. panes-apply! calls it."
  ;; only a visible page whose content changed is drawn again: hidden cards
  ;; catch up when their group is entered and panes-apply! shows them
  (when (and (buffer-exists? panes-empty-buffer)
             (window-showing panes-empty-buffer)
             (not (equal? (pane-home--empty-blocks) (buffer-local-value 'render-blocks panes-empty-buffer))))
    (panes--empty-render!))
  (when (and (buffer-exists? pane-home-buffer)
             (window-showing pane-home-buffer)
             (not (equal? (pane-home--blocks) (buffer-local-value 'render-blocks pane-home-buffer))))
    (pane-home--render!))
  ;; a card's text holds the count of tasks; its blocks do not
  (let ((cards (filter window-showing (pane-card--buffers))))
    (when (pair? cards)
      (let ((card (pane-home--empty-blocks "Pane")) (text (pane-home--text)))
        (for-each (lambda (b)
                    (unless (and (equal? card (buffer-local-value 'render-blocks b))
                                 (equal? text (buffer-text b)))
                      (pane-card--render! b)))
                  cards)))))

;; the pages drew a count of 0 when they woke before the todo files were found
(define (pane-home--todos-found!)
  (report-errors "pane-home-todos" (lambda () (pane-home--redraw!))))
(add-hook! 'todo-files-hook 'pane-home--todos-found!)

;; the empty pane is the home page too: its layouts, next steps and lessons
(define (pane-home--key k)
  "A keycap: lower-case letters stay so (they are what you press), RET is a return arrow."
  (list 'tag "kbd" 'class "pc-cap" 'text (if (equal? k "RET") "↵" k)))

(define (pane-home--other-windows?)
  "#t when a window outside this pane could move into it."
  (let ((r (ignore-errors
             (lambda ()
               (let* ((l (panes-layout)) (pid (and l (panes--current-pane l))))
                 (and pid (pair? (filter (lambda (k) (not (equal? (panes-pane-of l k) pid))) (panes-window-keys l)))))))))
    (if (eq? r #f) #f #t)))

(define (pane-home--quest)
  "The one step that matters now, as (LABEL CLICK)."
  (let ()
    (cond ((not (pane-home--inference-ready?)) (list "Set up inference" "cmd:setup-inference"))
          ((let ((l (pane-home--tutorial-lesson))) (and l (not (tutorial-lesson-done? l))))
           (list "Tutorial" "cmd:tutorial"))
          (else (list "Command palette" "cmd:command-palette")))))

(define-command "pane-home-next" "Do the next step the pane card shows"
  (lambda ()
    (let ((click (cadr (pane-home--quest))))
      (run-command (substring click 4 (string-length click))))))

(define (pane-home--tile key label cmd)
  (list 'tag "div" 'class "pc-tile" 'click (string-append "cmd:" cmd)
        'children (list (pane-home--key key) (list 'tag "span" 'class "pc-label" 'text label))))

(define-command "pane-switch-buffer" "Switch buffer in this pane, the C-x b prompt opened on this group's tab"
  (lambda ()
    ;; the prompt reads the tab it opens on when it opens; C-x b keeps its own choice
    (let ((was switch-buffer-initial-tab))
      (set! switch-buffer-initial-tab 'group)
      (run-command "ibuffer-prompt")
      (set! switch-buffer-initial-tab was))))

(define (pane-home--empty-blocks . title)
  "The card: one row per key in groups split by a thin line, then the
   layouts drawn small at the bottom. TITLE heads it (the pane card)."
  (let* ((current (or (and (boundp 'pane-card--layout-tried) pane-card--layout-tried)
                      (pane-home--current-layout)))
         (row (lambda (key label cmd)
                (list 'tag "div" 'class "pc-row" 'click (string-append "cmd:" cmd)
                      'children (list (pane-home--key key)
                                      (list 'tag "span" 'class "pc-label" 'text label)))))
         (sep (list 'tag "div" 'class "pc-sep"))
         (groups
           (list
             (list (row "b" "Switch buffer" "pane-switch-buffer")
                   (row "f" "Find file" "find-file")
                   (row "c" "New chat" "pane-home-new-chat")
                   (row "g" "New group" "group-new")
                   (row "t" "Todos" "todo"))
             (list (row "|" "Split right" "split-window-right")
                   (row "-" "Split below" "split-window-below")
                   (row "u" "Unsplit" "unsplit"))
             (append (if (pane-home--hidden-pane?) (list (row "r" "Restore pane" "pane-restore")) '())
                     ;; the card over a pane with windows offers to clear it
                     (if (pair? title) (list (row "x" "Clear pane" "pane-clear")) '())
                     (list (row "k" "Remove pane" "pane-remove"))))))
    (list
      (list 'tag "div" 'class "pc"
            'children
            (append
              (list (list 'tag "div" 'class "pc-title" 'text (if (pair? title) (car title) "Empty pane")))
              (let loop ((gs groups) (out '()))
                (if (null? gs)
                    (reverse out)
                    (loop (cdr gs) (append (reverse (car gs)) (if (null? out) out (cons sep out))))))
              (list sep
                    (component 'panes/layouts (list 'current (symbol->string current)))
                    (list 'tag "div" 'class "pc-hint" 'text "← → try a layout · RET keeps · ESC goes back")))))))

(define-style! 'pane-card "
.pc { display: flex; flex-direction: column; align-items: stretch; gap: 2px;
  width: min(360px, 100%); margin: 0 auto; padding: 24px 20px;
  min-height: 100%; box-sizing: border-box; justify-content: center;
  font-family: var(--font-sans); }
.pc-title { font-size: 0.72em; font-weight: 700; letter-spacing: .12em; text-transform: uppercase;
  color: var(--dim-fg); margin-bottom: 8px; }
.pc-cap { display: inline-flex; align-items: center; justify-content: center;
  min-width: 1.7em; height: 1.7em; padding: 0 5px; box-sizing: border-box;
  font-family: var(--font-mono); font-weight: 700; font-size: 0.85em; line-height: 1;
  color: var(--default-fg); background: var(--hl-line-bg);
  border: 1px solid var(--border-bg); }
.pc-row { display: flex; align-items: center; gap: 12px; padding: 4px 6px; cursor: pointer; }
.pc-row:hover { background: var(--hl-line-bg); }
.pc-label { color: var(--default-fg); }
.pc-sep { height: 1px; margin: 6px 0; background: var(--border-bg); }
.pc .lt-grid { margin-top: 6px; }
.pc-hint { margin-top: 6px; text-align: center; font-size: 0.78em; color: var(--dim-fg); }
")

(mode-keys! "pane-empty-mode"
  (append (map (lambda (t) (list (car t) (panes-layout-command (cadr t)))) panes-layout-tiles)
          '(("RET" "pane-home-next") ("|" "split-window-right") ("-" "split-window-below") ("u" "unsplit") ("b" "pane-switch-buffer") ("a" "pane-add") ("c" "pane-home-new-chat") ("S" "setup-inference") ("R" "todo") ("T" "tutorial")
            ("p" "command-palette") ("g" "group-new") ("?" "contextual-help") ("L" "tutorial-index"))))

;;; the pane card: the empty pane's card, called up over any pane

(define (pane-card? buf)
  (and (buffer-exists? buf) (equal? (buffer-local-value 'mode-name buf) "pane-card-mode")))
(public! 'pane-card? "(pane-card? BUF) -> #t when BUF is a live pane card")
(catalog-meta! 'function "pane-card?" 'effects '(read))

(define (pane-card--buffers)
  "Every pane's card: each pane has its own, so a card shows in the pane it was called from."
  (buffer-find '(modes ("pane-card-mode") awake #t)))

(define (pane-card--render! buf)
  (buffer-set-text! buf (pane-home--text) #t)
  (buffer-set-local! buf 'render-blocks (pane-home--empty-blocks "Pane"))
  (buffer-set-local! buf 'render-mode "blocks"))

(define-mode "pane-card-mode" (lambda () (pane-card--render! (current-buffer))))
(mode-doc! "pane-card-mode" "The empty pane's card over this pane: its actions, the layouts drawn small and the one next step that matters. The keys are the empty pane's; q goes back to what the pane showed.")

(define-command "pane-card-back" "Close the card: the pane shows what it showed before"
  (lambda ()
    ;; the card goes for good, so the pane never keeps an old one behind
    ;; leaving while a layout is on show draws the frame as it was
    (when (and (boundp 'pane-card--layout-before) pane-card--layout-before)
      (let ((was pane-card--layout-before)) (pane-card--layout-end!) (panes-apply! was)))
    (let ((card (current-buffer)))
      (run-command "previous-buffer")
      (buffer-kill! card)))
  'modes '(pane-card-mode))

(mode-keys! "pane-card-mode"
  (append (keymap-bindings (mode-keymap "pane-empty-mode"))
          '(("q" "pane-card-back") ("x" "pane-clear")
            ("<right>" "pane-card-layout-next") ("<left>" "pane-card-layout-previous")
            ("RET" "pane-card-ret") ("ESC" "pane-card-layout-revert"))))

;; the side arrows try the layouts the way Cmd-j does: each is a look,
;; drawn without recording a change. The card's window comes to the front
;; of its pane and keeps the focus, so the next arrow still reaches it.
;; RET makes the layout on show the frame's; ESC draws the frame as it was.
;; BEFORE is the frame before the first arrow, TRIED the layout on show,
;; KEY the card's window; all #f when none is tried.
(define pane-card--layout-before #f)
(define pane-card--layout-tried #f)
(define pane-card--layout-key #f)
(define pane-card--layout-shown #f)
(define pane-card--card #f)

(define (pane-card--focus! . _)
  "Select the window that shows the card"
  (let loop ((ws (window-list)))
    (cond ((null? ws) #f)
          ((equal? (window-buffer (car ws)) pane-card--card) (select-window! (car ws)))
          (else (loop (cdr ws))))))

(define (pane-card--keep-card-shown layout name)
  "LAYOUT drawn as NAME with the card on screen and focused: a card's pane
   past NAME's capacity first moves to its last shown place"
  (let* ((key pane-card--layout-key)
         (pid (panes-pane-of layout key))
         (ids (panes-pane-ids layout))
         (cap (or (plist-get (panes-layout-spec name) 'capacity) (length ids)))
         (at (let loop ((xs ids) (i 0)) (cond ((null? xs) 0) ((equal? (car xs) pid) i) (else (loop (cdr xs) (+ i 1))))))
         (moved (if (and pid (>= at cap)) (panes-move-pane layout pid (- cap 1)) layout))
         (shown (panes-raise (panes-set-layout moved name) key)))
    shown))

(define (pane-card--layout-end!)
  (set! pane-card--layout-before #f)
  (set! pane-card--layout-tried #f))

(define (pane-card--layout-step! step)
  "Show the layout STEP tiles away from the one on show, as a look"
  (let* ((names (map cadr panes-layout-tiles))
         (now (or pane-card--layout-tried (pane-home--current-layout)))
         (i (let loop ((ns names) (i 0)) (cond ((null? ns) 0) ((eq? (car ns) now) i) (else (loop (cdr ns) (+ i 1))))))
         (n (length names))
         (next (list-ref names (modulo (+ i step n) n))))
    (unless pane-card--layout-before
      (set! pane-card--layout-before (panes--ensure-layout!))
      (set! pane-card--card (current-buffer))
      (set! pane-card--layout-key (panes-key-of-handle pane-card--layout-before (active-window))))
    (set! pane-card--layout-tried next)
    (set! pane-card--layout-shown
          (pane-card--keep-card-shown pane-card--layout-before next))
    (panes-look! pane-card--layout-shown)
    (pane-card--render! pane-card--card)
    (message (string-append "layout " (symbol->string next) " -- RET keeps it, ESC goes back"))))

(define-command "pane-card-layout-next" "Show the next layout; RET keeps it, ESC goes back"
  (lambda () (pane-card--layout-step! 1))
  'modes '(pane-card-mode))

(define-command "pane-card-layout-previous" "Show the previous layout; RET keeps it, ESC goes back"
  (lambda () (pane-card--layout-step! -1))
  'modes '(pane-card-mode))

(define-command "pane-card-layout-revert" "Draw the frame as it was before the side arrows, else close the card"
  (lambda ()
    (if pane-card--layout-before
        (let ((was pane-card--layout-before))
          (pane-card--layout-end!)
          (panes-apply! was)
          (pane-card--render! (current-buffer))
          (message "layout back as it was"))
        (run-command "pane-card-back")))
  'modes '(pane-card-mode))

(define-command "pane-card-ret" "Keep the layout on show, else do the card's next step"
  (lambda ()
    (if pane-card--layout-tried
        (let ((name pane-card--layout-tried) (shown pane-card--layout-shown))
          (pane-card--layout-end!)
          ;; the layout as it showed, its empty panes filled as a chosen one is
          (panes-apply! (if (eq? name 'free) shown
                            (panes-fill-panes shown (panes--fill-candidates shown) panes--buffer-mode)))
          (layout-modeline!)
          (pane-card--focus!)
          (message (string-append "Layout " (symbol->string name))))
        (run-command "pane-home-next")))
  'modes '(pane-card-mode))

(define-command "pane-card" "Bring up the empty pane's card over this pane: actions, layouts and the next step"
  (lambda ()
    ;; one card for each pane: a buffer shows in one window only, so a shared
    ;; card would pull the focus to the pane that already shows it
    (let* ((l (panes--ensure-layout!))
           (pid (and l (panes--current-pane l)))
           (buf (if pid (string-append "*pane card " pid "*") pane-card-buffer))
           (shown (get-visible-buffers)))
      ;; one card at most for each pane: a card off screen is a leftover
      (for-each (lambda (c) (unless (or (equal? c buf) (member c shown)) (buffer-kill! c)))
                (pane-card--buffers))
      (unless (pane-card? buf)
        (buffer-create buf)
        (with-current-buffer buf (lambda () (set-mode! "pane-card-mode"))))
      (pane-card--render! buf)
      (switch-to-buffer-here! buf))))

;;; pane-clear: the pane empties, its windows wait behind the pane beside it

(define (pane-clear--neighbour l pid)
  "The pane beside PID that takes its windows: the one before it, else the one after."
  (let* ((ids (panes-pane-ids l))
         (rest (let loop ((xs ids) (prev #f))
                 (cond ((null? xs) #f)
                       ((equal? (car xs) pid) (or prev (and (pair? (cdr xs)) (cadr xs))))
                       (else (loop (cdr xs) (car xs)))))))
    rest))

(define-command "pane-clear" "Empty this pane: its windows wait behind the pane beside it, and Take window (b) brings one back"
  (lambda ()
    ;; called from the card, the card leaves first so it does not travel with the windows
    (when (pane-card? (current-buffer)) (run-command "previous-buffer"))
    (let* ((l (panes--ensure-layout!))
           (pid (panes--current-pane l))
           (keys (if pid (panes-pane-keys l pid) '()))
           (to (and pid (pane-clear--neighbour l pid))))
      (cond ((not pid) (message "Not in a pane"))
            ((null? keys) (message "This pane is empty already"))
            ((not to) (message "No pane beside this one to take its windows"))
            (else
              (let* ((front (panes-handle l (car keys)))
                     (l (if (and front (window-exists? front)) (panes--park-points! l (list front)) l))
                     (moved (fold (lambda (l k) (panes-move-window l k to (length (panes-pane-keys l to)))) l keys)))
                (panes-apply! (panes-set-focus moved pid))
                (message (string-append (number->string (length keys))
                                        (if (= (length keys) 1) " window waits" " windows wait")
                                        " behind the pane beside; b switches one back here"))))))))

;; the model is the editor's window management; a reload installs the
;; doors again, so a changed door reaches it
(panes-mode--install!)
