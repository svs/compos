;;; window-flash.scm --- a chat says where it stands as it comes to the
;;; front. Cycling a pane (pane-next-window, pane-previous-window) to a chat
;;; flashes a card over its window while you cycle: the chat's title, its last
;;; summary and its state. The card goes once you land on the chat. Other
;;; buffers flash nothing.

(require 'panes-mode)

(domain! 'windows)
(effects! '(read))

(define (window-flash--state buf)
  (let* ((st (and (boundp 'chat-state) (chat-state buf)))
         (turn (and (pair? st) (plist-get st 'state)))
         (kind (and (pair? st) (plist-get st 'kind)))
         (g (buffer-local-value 'chat-goal-status buf))
         (gs (cond ((symbol? g) (symbol->string g)) ((string? g) g) (else #f))))
    (cond ((and (eq? turn 'blocked) (eq? kind 'permission)) "needs-you · permission")
          ((eq? turn 'blocked) "needs-you")
          ((or (eq? turn 'working) (buffer-local-value 'chat-turn-active buf))
           (if (and gs (not (member gs '("working" "idle"))))
               (string-append gs " · working")
               "working"))
          (gs gs)
          ((symbol? turn) (symbol->string turn))
          (else "idle"))))

(define (window-flash-card buf)
  "(TITLE SUMMARY STATE) a window flashes for the chat BUF, or #f for any other buffer."
  (and (equal? (buffer-local-value 'mode-name buf) "chat-mode")
       (let ((s (buffer-local-value 'chat-summary buf)))
         (list (or (chat-title-of buf) buf)
               (if (string? s) s "")
               (window-flash--state buf)))))

(effects! '(write))

;; A pause this long after the last step of a cycle means you landed.
(define window-flash-ms 1200)
(define window-flash--nonce 0)
(define window-flash--buf #f)

(define (window-flash--clear! buf)
  (when (and buf (buffer-known? buf)) (buffer-set-locals! buf '(window-flash #f))))

(define (window-flash! win buf)
  "Flash the chat BUF's card over window WIN, which shows it; #f for a
   buffer that is not a chat. The card stays for window-flash-ms after
   the last step, the pause that means you landed, and fades at its end; the next flash replaces it."
  (unless (equal? window-flash--buf buf) (window-flash--clear! window-flash--buf))
  (set! window-flash--buf #f)
  (let ((card (window-flash-card buf)))
    (and card
         (begin
           (set! window-flash--nonce (+ window-flash--nonce 1))
           (set! window-flash--buf buf)
           (buffer-set-locals! buf (list 'window-flash (cons win (cons window-flash--nonce card))))
           (debounce! 'window-flash window-flash-ms
             (lambda (b) (window-flash--clear! b) (set! window-flash--buf #f)) buf)
           #t))))

;; The card says where a chat stands while you cycle to it. Once you stay,
;; the first other command takes it away: a key typed in the chat, C-g, or
;; the end of a walk. Only another step of the cycle keeps it. Letting go
;; of the modifier also ends it: the client sends window-flash-end.
(define window-flash--cycle-commands
  '("pane-next-window" "pane-previous-window"
    "window-next-mode-buffer" "window-previous-mode-buffer"
    "window-next-buffer" "window-previous-buffer"))

(define (window-flash--settled!)
  (when (and window-flash--buf (not (member (this-command) window-flash--cycle-commands)))
    (window-flash--clear! window-flash--buf)
    (set! window-flash--buf #f)))

(add-hook! 'post-command-hook 'window-flash--settled!)

(define-command "window-flash-end" "Take the chat card off the window: the modifier of the cycle came up"
  (lambda () (window-flash--clear! window-flash--buf) (set! window-flash--buf #f)))
(catalog-meta! 'command "window-flash-end" 'domain 'windows 'effects '(write display))

(public! 'window-flash-card "(window-flash-card BUF) -> (TITLE SUMMARY STATE) a window flashes for the chat BUF, or #f")
(catalog-meta! 'function "window-flash-card" 'effects '(read))
(public! 'window-flash! "(window-flash! WIN BUF) -> flash the chat BUF's title, last summary and state over window WIN for a moment; #f for other buffers")
(catalog-meta! 'function "window-flash!" 'effects '(write display))

(define-style! 'window-flash "
.window-flash { position: absolute; inset: 0; z-index: 6; display: grid; place-items: center;
  pointer-events: none; container-type: size; animation: window-flash .12s ease-out, window-flash-out .25s ease-in .95s forwards; }
.window-flash-card { display: flex; flex-direction: column; align-items: center; gap: .5em;
  max-width: 82%; max-height: 80%; overflow: hidden; padding: .9em 1.3em; border-radius: 12px;
  background: color-mix(in srgb, var(--window-bg, #fdfcf8) 88%, transparent);
  box-shadow: 0 6px 30px rgba(0,0,0,.18); backdrop-filter: blur(3px); text-align: center; }
.window-flash-title { font-size: clamp(20px, 5.5cqi, 64px); font-weight: 650; line-height: 1.1;
  color: var(--accent-fg, #26356b); overflow-wrap: anywhere; }
.window-flash-summary { font-size: clamp(13px, 2.4cqi, 26px); line-height: 1.3; color: inherit;
  overflow: hidden; display: -webkit-box; -webkit-line-clamp: 4; -webkit-box-orient: vertical; }
.window-flash-state { font: 600 clamp(11px, 1.6cqi, 18px) var(--font-mono); text-transform: uppercase;
  letter-spacing: .06em; padding: .2em .7em; border-radius: 999px; color: var(--dim-fg, #8a857a);
  border: 1px solid currentColor; }
.window-flash-state.working { color: var(--accent-fg, #26356b); }
.window-flash-state.success { color: var(--ok-fg, #2e6b45); }
.window-flash-state.blocked { color: var(--error-fg, #9b2c2c); }
.window-flash-state.needs-you { color: var(--warn-fg, #7a5a1a); }
@keyframes window-flash { from { opacity: 0; transform: scale(.96); } to { opacity: 1; transform: none; } }
@keyframes window-flash-out { to { opacity: 0; } }
")

(provide 'window-flash)
