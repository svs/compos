;;; pair.scm --- pair the compos mobile app with a QR code -*- scheme -*-

(require 'components)

(domain! 'interaction)
(effects! '(write display))

(define *pair-buffer* "*pair*")

(define (pair--draw!)
  (let* ((info (pair-create))
         (uri (plist-get info 'uri))
         (urls (or (plist-get info 'urls) '()))
         (svg (plist-get info 'svg-data-uri))
         (count (pair-tokens-count))
         (buf *pair-buffer*))
    (buffer-create buf)
    (buffer-set-local! buf 'mode-name "pair-mode")
    (buffer-set-local! buf 'render-mode "blocks")
    (buffer-set-local! buf 'read-only #t)
    (buffer-set-local! buf 'render-blocks
      (list
        (component 'ui/page
          (list 'body
                (list
                  (component 'ui/title (list 'text "Pair mobile app"))
                  (component 'ui/meta
                    (list 'segs (list (list "" "Open Compos on your phone and tap Scan QR to pair. Works over Tailscale or local Wi-Fi."))))
                  (list 'tag "div" 'class "pair-qr-box"
                        'children (list (list 'tag "img" 'class "pair-qr-img"
                                              'attrs (list (list "src" svg) (list "alt" "Compos pairing QR code")))))
                  (component 'ui/actions
                    (list 'actions (list (list "pair:refresh" "New QR" "g")
                                         (list "pair:revoke" (string-append "Revoke all (" (number->string count) ")") "R" "bad"))))
                  (component 'ui/section (list 'title "Reachable addresses"))
                  (list 'tag "div" 'class "pair-urls"
                        'children (map (lambda (u) (component 'ui/bullet (list 'text u))) urls))
                  (component 'ui/section (list 'title "Pairing URI"))
                  (list 'tag "pre" 'text uri))))))
    (buffer-set-local! buf 'block-click-handler
      (lambda (id)
        (cond ((equal? id "pair:refresh") (pair--draw!) (message "New pairing QR generated"))
              ((equal? id "pair:revoke") (pair-revoke-all!) (pair--draw!) (message "All paired devices revoked")))))
    (buffer-set-text! buf (string-append "Pair mobile app\n\n" uri "\n") #f)
    (buffer-set-read-only! buf #t)
    buf))

(define-style! 'pair "
.pair-qr-box { display: flex; justify-content: flex-start; padding: 14px 0; }
.pair-qr-img { width: 240px; height: 240px; border-radius: 10px; border: 1px solid var(--border-bg); background: #ffffff; padding: 8px; }
")

(define-mode "pair-mode"
  (lambda ()
    (buffer-set-read-only! (current-buffer) #t)))

(mode-keys! "pair-mode" '(("g" "pair") ("R" "pair-revoke") ("q" "quit-window")))

;;;###autoload
(define-command "pair" "Show a QR code to pair the compos mobile app"
  (lambda ()
    (let ((buf (pair--draw!)))
      (display-buffer-other-window! buf))))

;;;###autoload
(define-command "pair-revoke" "Revoke every paired mobile device token"
  (lambda ()
    (pair-revoke-all!)
    (when (buffer-known? *pair-buffer*) (pair--draw!))
    (message "All paired mobile devices revoked")))

(provide 'pair)
