;;; editing-state-test.scm --- the movement state and the editing state of a buffer.
;;;
;;; A landing starts in the movement state. A command enters the editing
;;; state; keyboard-quit and the directional commands do not. A read-only buffer never
;;; enters it. The tests call the hook functions with a command name and
;;; read the state; no test names a key.

(domain! 'testing)
(effects! '(write))

(define t--es-a "*zz-es-a*")
(define t--es-b "*zz-es-b*")

(define (t--es-setup!)
  ;; a frame group another test left behind sends a switch to a popup, and
  ;; the active window then never lands anywhere new
  (set-frame-local! 'current-group #f)
  (set-frame-local! 'pinned-group #f)
  (delete-other-windows!)
  (for-each (lambda (b)
              (unless (buffer-exists? b) (buffer-create b))
              (buffer-set-read-only! b #f)
              (editing-state-off! b))
            (list t--es-a t--es-b))
  (switch-to-buffer-here! t--es-a)
  (editing--check-landing!))

(deftest 'a-command-enters-the-editing-state-and-keyboard-quit-leaves-it
  "after a command the buffer is in the editing state; after keyboard-quit it is not"
  (lambda ()
    (t--es-setup!)
    (check-equal! (editing-state? t--es-a) #f "a landing starts in the movement state")
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #t "a command enters the editing state")
    (check-equal! (if (member "editing-state-map" (buffer-minor-maps t--es-a)) #t #f) #t
                  "editing-state-map is in force")
    (editing--after-command! "keyboard-quit")
    (check-equal! (editing-state? t--es-a) #f "keyboard-quit returns to the movement state")
    (check-equal! (if (member "editing-state-map" (buffer-minor-maps t--es-a)) #t #f) #f
                  "editing-state-map is gone")))

(deftest 'focus-keeps-the-movement-state
  "directional focus and window commands keep the movement state so repeated focus motion crosses editable buffers"
  (lambda ()
    (t--es-setup!)
    (for-each (lambda (cmd)
                (check-equal! (editing--window-command? cmd) #t
                              (string-append cmd " is a window command"))
                (editing--after-command! cmd)
                (check-equal! (editing-state? t--es-a) #f
                              (string-append cmd " keeps the movement state")))
              '("focus-left" "focus-right" "focus-up" "focus-down"
                "previous-pane" "next-pane"
                "window-pane-above" "window-pane-below"))))

;; C-x 3 then a Cmd-arrow must move the focus: a window command is a
;; landing. The catalog domain says which commands are window commands.
(deftest 'a-window-command-returns-to-the-movement-state
  "after a command in the windows domain the buffer is in the movement state"
  (lambda ()
    (t--es-setup!)
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #t "a command enters the editing state")
    (check-equal! (editing--window-command? "split-window-right") #t
                  "split-window-right is a window command by its catalog domain")
    (check-equal! (editing--window-command? "forward-char") #f
                  "forward-char is not a window command")
    (editing--after-command! "split-window-right")
    (check-equal! (editing-state? t--es-a) #f "a window command returns to the movement state")
    (editing--after-command! "forward-char")
    (editing--after-command! "delete-other-windows")
    (check-equal! (editing-state? t--es-a) #f "the cached answer gives the same result")))

(deftest 'a-new-landing-starts-in-the-movement-state
  "the editing state ends when the window shows another buffer"
  (lambda ()
    (t--es-setup!)
    (editing--after-command! "forward-char")
    (switch-to-buffer-here! t--es-b)
    (editing--check-landing!)
    (check-equal! (editing-state? t--es-b) #f "the new buffer lands in the movement state")
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-b) #t "a command in the new buffer enters the editing state")
    (switch-to-buffer-here! t--es-a)
    (editing--check-landing!)
    (check-equal! (editing-state? t--es-a) #f "coming back is a new landing")))

(deftest 'a-landing-in-another-frame-leaves-this-one-armed
  "each frame keeps its own landing: another frame's window change is not one here"
  (lambda ()
    (t--es-setup!)
    (editing--after-command! "forward-char")
    (set! *editing-landing* (cons (list "zz-other-frame" 1 t--es-b) *editing-landing*))
    (editing--check-landing!)
    (check-equal! (editing-state? t--es-a) #t "still armed after the other frame landed")))

(deftest 'a-read-only-buffer-stays-in-the-movement-state
  "a command in a read-only buffer does not enter the editing state"
  (lambda ()
    (t--es-setup!)
    (buffer-set-read-only! t--es-a #t)
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #f "read-only: no editing state")
    (buffer-set-read-only! t--es-a #f)))

;; chat-abort with no reply in flight runs keyboard-quit inside itself.
;; The hook then sees the outer command's name, so the quit travels as a
;; flag that keyboard-quit sets.
(define-command "t--es-quit-by-proxy" "Run keyboard-quit from inside another command"
  (lambda () (run-command "keyboard-quit")))

(deftest 'a-command-that-runs-keyboard-quit-is-a-quit
  "after a command that runs keyboard-quit inside itself the buffer is in the movement state"
  (lambda ()
    (t--es-setup!)
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #t "a command enters the editing state")
    (run-command "t--es-quit-by-proxy")
    (editing--after-command! "t--es-quit-by-proxy")
    (check-equal! (editing-state? t--es-a) #f "the proxy quit returns to the movement state")
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #t "the quit flag does not outlive its command")))

(deftest 'editing-quit-marks-any-command-as-a-quit
  "a command that calls editing-quit! returns the buffer to the movement state"
  (lambda ()
    (t--es-setup!)
    (editing--after-command! "forward-char")
    (editing-quit!)
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #f "editing-quit! makes the command a quit")))

;; A mode may refuse one of the state's maps. chat-mode refuses the caret
;; map: a chat is typed in without pause, so a buffer that held the
;; Cmd-arrows while armed would never answer the window motion again.
(deftest 'a-chat-keeps-the-cmd-arrows-for-the-window-motion
  "the caret and cua maps are in force in a plain buffer and not in a chat"
  (lambda ()
    (t--es-setup!)
    (editing--after-command! "forward-char")
    (check-equal! (if (member "editing-caret-map" (buffer-minor-maps t--es-a)) #t #f) #t
                  "a plain buffer hands the Cmd-arrows to the caret")
    (editing-state-off! t--es-a)
    (buffer-set-local! t--es-a 'mode-name "chat-mode")
    (editing--after-command! "forward-char")
    (check-equal! (editing-state? t--es-a) #t "a chat still enters the editing state")
    (check-equal! (if (member "editing-caret-map" (buffer-minor-maps t--es-a)) #t #f) #f
                  "and keeps the Cmd-arrows on the window motion")
    (check-equal! (if (member "cua-mode-map" (buffer-minor-maps t--es-a)) #t #f) #f
                  "and the Shift chords on the pane walk")
    (editing-state-off! t--es-a)
    (buffer-kill! t--es-a)))

(deftest 'typed-text-without-a-key-enters-the-editing-state
  "an input intent (an autocorrect, a word from an input method) arms the editing state as a key does"
  (lambda ()
    (let ((buf "*zz-es-intent*"))
      (test-buffer! buf "")
      (editing-state-off! buf)
      (with-current-buffer buf (lambda () (input-intent! "insertReplacementText" 0 0 "hello")))
      (check-equal! (buffer-text buf) "hello" "the text went in")
      (check-true! (editing-state? buf) "and the buffer is in the editing state, where SPC types")
      (buffer-kill! buf))))
