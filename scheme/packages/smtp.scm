;;; smtp.scm --- built-in SMTP server, local mail store, and outbound queue.
;;;
;;; Elixir supplies the RFC 5321 wire mechanism (smtp-server-start!,
;;; smtp-server-stop!, smtp-send-raw!). This package owns addresses, peer
;;; rules, local Maildir storage, recipient handlers, events, and the
;;; durable outbound retry queue for offline peers.

(domain! 'mail)
(effects! '(write))

(defcustom 'smtp-enabled #f
  "Start the built-in SMTP server when this package loads."
  'group 'smtp 'type 'boolean)

(defcustom 'smtp-host "127.0.0.1"
  "Address the built-in SMTP server binds: an IP address, localhost, or any."
  'group 'smtp 'type 'string)

(defcustom 'smtp-port 2525
  "TCP port the built-in SMTP server listens on."
  'group 'smtp 'type 'integer)

(defcustom 'smtp-domain #f
  "Domain name for EHLO, default From addresses, and Message-IDs. #f uses the daemon name."
  'group 'smtp 'type 'string)

(defcustom 'smtp-peers '("127.0.0.1" "::1")
  "Remote IP addresses allowed to deliver mail. An empty list allows any peer."
  'group 'smtp 'type 'list)

(defcustom 'smtp-store-dir #f
  "Directory holding the local SMTP mail store (new, cur, sent, queue, failed). #f uses <compos-home>/smtp-mail."
  'group 'smtp 'type 'string)

(defcustom 'smtp-peer-port 2525
  "Default SMTP port when sending directly to another compos peer host."
  'group 'smtp 'type 'integer)

(defcustom 'smtp-routes '()
  "Per-domain delivery overrides as ((DOMAIN . SPEC-PLIST) ...). Empty domain matches all."
  'group 'smtp 'type 'list)

(defcustom 'smtp-retry-seconds 60
  "Seconds between retry sweeps of queued outbound messages."
  'group 'smtp 'type 'integer)

(defcustom 'smtp-max-retries 720
  "Maximum delivery attempts before a queued message moves to failed/."
  'group 'smtp 'type 'integer)

(defcustom 'smtp-max-body 10485760
  "Maximum incoming message size in bytes."
  'group 'smtp 'type 'integer)

(define *smtp-server-name* "smtp")
(define *smtp-handlers* '())
(define *smtp-seq* 0)

;;; --- pure RFC 5322 & address helpers ---------------------------------------

(domain! 'mail)
(effects! '(pure))

(define (smtp--local-domain)
  (let ((d (or smtp-domain (and (boundp 'daemon-name) (daemon-name)) "compos.local")))
    (if (and (string? d) (not (string=? (string-trim d) "")))
        (string-trim d)
        "compos.local")))

(define (smtp-address-bare addr)
  "(smtp-address-bare ADDR) — extract bare user@host from ADDR, stripping display name and angle brackets."
  (let ((s (string-trim (if (string? addr) addr ""))))
    (let ((lt (string-index s #\<))
          (gt (string-index s #\>)))
      (if (and lt gt (< lt gt))
          (string-trim (substring s (+ lt 1) gt))
          s))))

(define (smtp-address-local addr)
  "(smtp-address-local ADDR) — lowercased local-part before @, or the bare string."
  (let* ((bare (smtp-address-bare addr))
         (at (string-index bare #\@)))
    (string-downcase (if at (substring bare 0 at) bare))))

(define (smtp-address-domain addr)
  "(smtp-address-domain ADDR) — lowercased domain after @, or #f."
  (let* ((bare (smtp-address-bare addr))
         (at (string-index bare #\@)))
    (and at (< (+ at 1) (string-length bare))
         (string-downcase (substring bare (+ at 1) (string-length bare))))))

(define (smtp--normalize-newlines s)
  (string-replace (string-replace s "\r\n" "\n") "\r" "\n"))

(define (smtp--split-header-body raw)
  (let* ((norm (smtp--normalize-newlines (or raw "")))
         (n (string-length norm)))
    (let loop ((i 0))
      (cond
        ((>= (+ i 1) n) (cons norm ""))
        ((and (char=? (string-ref norm i) #\newline)
              (char=? (string-ref norm (+ i 1)) #\newline))
         (cons (substring norm 0 i) (substring norm (+ i 2) n)))
        (else (loop (+ i 1)))))))

(define (smtp--unfold-lines lines)
  (let loop ((rest lines) (acc '()))
    (cond
      ((null? rest) (reverse acc))
      ((and (not (null? acc))
            (> (string-length (car rest)) 0)
            (or (char=? (string-ref (car rest) 0) #\space)
                (char=? (string-ref (car rest) 0) #\tab)))
       (loop (cdr rest)
             (cons (string-append (car acc) " " (string-trim (car rest)))
                   (cdr acc))))
      (else (loop (cdr rest) (cons (car rest) acc))))))

(define (smtp--parse-headers header-text)
  (let* ((raw-lines (if (string=? header-text "") '() (string-split header-text "\n")))
         (lines (smtp--unfold-lines raw-lines)))
    (let loop ((rest lines) (acc '()))
      (if (null? rest)
          (reverse acc)
          (let* ((line (car rest))
                 (colon (string-index line #\:)))
            (if (and colon (> colon 0))
                (let ((k (string-downcase (string-trim (substring line 0 colon))))
                      (v (string-trim (substring line (+ colon 1) (string-length line)))))
                  (loop (cdr rest) (cons (cons k v) acc)))
                (loop (cdr rest) acc)))))))

(define (smtp--hdr headers name)
  (let ((hit (assoc (string-downcase name) headers)))
    (and hit (cdr hit))))

(define (smtp-header msg name)
  "(smtp-header MSG NAME) — case-insensitive header lookup on a parsed message plist."
  (smtp--hdr (or (plist-get msg 'headers) '()) name))

(define (smtp-parse-message raw)
  "(smtp-parse-message RAW) — parse an RFC 5322 message string into a plist of headers and body."
  (let* ((parts (smtp--split-header-body raw))
         (headers (smtp--parse-headers (car parts)))
         (body (cdr parts)))
    (list
      'headers headers
      'from (or (smtp--hdr headers "from") "")
      'to (or (smtp--hdr headers "to") "")
      'cc (or (smtp--hdr headers "cc") "")
      'reply-to (smtp--hdr headers "reply-to")
      'subject (or (smtp--hdr headers "subject") "")
      'message-id (smtp--hdr headers "message-id")
      'in-reply-to (smtp--hdr headers "in-reply-to")
      'references (smtp--hdr headers "references")
      'date (or (smtp--hdr headers "date") "")
      'body body
      'raw (or raw ""))))

(define (smtp--clean-header-val v)
  (string-trim (string-replace (string-replace (or v "") "\r" " ") "\n" " ")))

(define (smtp--join-addrs v)
  (cond
    ((list? v) (string-join v ", "))
    ((string? v) v)
    (else "")))

(define (smtp--to-list v)
  (cond
    ((list? v) (map smtp-address-bare v))
    ((and (string? v) (not (string=? (string-trim v) "")))
     (map smtp-address-bare (string-split v ",")))
    (else '())))

(define (smtp--ensure-crlf s)
  (let ((norm (smtp--normalize-newlines (or s ""))))
    (string-replace norm "\n" "\r\n")))

(define (smtp-format-message headers body &optional id)
  "(smtp-format-message HEADERS BODY [ID]) — build an RFC 5322 message with CRLF line endings."
  (let* ((from (or (plist-get headers 'from)
                   (string-append (or (and (boundp 'daemon-name) (daemon-name)) "compos")
                                  "@" (smtp--local-domain))))
         (to (smtp--join-addrs (plist-get headers 'to)))
         (cc (smtp--join-addrs (plist-get headers 'cc)))
         (reply-to (plist-get headers 'reply-to))
         (subject (or (plist-get headers 'subject) ""))
         (in-reply-to (plist-get headers 'in-reply-to))
         (references (plist-get headers 'references))
         (date (or (plist-get headers 'date)
                   (format-time (current-time) "%a, %d %b %Y %H:%M:%S +0000")))
         (msg-id (or (plist-get headers 'message-id)
                     (string-append "<" (or id (number->string (current-time)))
                                    "@" (smtp--local-domain) ">")))
         (extra (or (plist-get headers 'extra) '()))
         (lines (append
                  (list (string-append "From: " (smtp--clean-header-val from))
                        (string-append "To: " (smtp--clean-header-val to)))
                  (if (not (string=? cc ""))
                      (list (string-append "Cc: " (smtp--clean-header-val cc)))
                      '())
                  (if (and reply-to (not (string=? reply-to "")))
                      (list (string-append "Reply-To: " (smtp--clean-header-val reply-to)))
                      '())
                  (list (string-append "Subject: " (smtp--clean-header-val subject))
                        (string-append "Date: " (smtp--clean-header-val date))
                        (string-append "Message-ID: " (smtp--clean-header-val msg-id)))
                  (if (and in-reply-to (not (string=? in-reply-to "")))
                      (list (string-append "In-Reply-To: " (smtp--clean-header-val in-reply-to)))
                      '())
                  (if (and references (not (string=? references "")))
                      (list (string-append "References: " (smtp--clean-header-val references)))
                      '())
                  (list "MIME-Version: 1.0"
                        "Content-Type: text/plain; charset=utf-8")
                  (map (lambda (pair)
                         (string-append (car pair) ": " (smtp--clean-header-val (cdr pair))))
                       extra))))
    (string-append (string-join lines "\r\n") "\r\n\r\n" (smtp--ensure-crlf body) "\r\n")))

(define (smtp--plist-merge base override)
  (let loop ((rest (or override '())) (acc (or base '())))
    (if (or (null? rest) (null? (cdr rest)))
        acc
        (loop (cddr rest) (plist-put acc (car rest) (cadr rest))))))

(define (smtp-route-for addr &optional opts)
  "(smtp-route-for ADDR [OPTS]) — resolve the SMTP delivery spec plist for recipient ADDR."
  (let* ((dom (or (smtp-address-domain addr) ""))
         (route (or (assoc dom smtp-routes)
                    (assoc "" smtp-routes)))
         (base (if route
                   (cdr route)
                   (if (= smtp-peer-port 25)
                       (list 'port 25 'tls "if_available" 'auth "never")
                       (list 'relay dom 'port smtp-peer-port 'no-mx-lookups #t 'tls "if_available" 'auth "never")))))
    (smtp--plist-merge base opts)))

(define (smtp--permanent-error? reason)
  (let ((s (or reason "")))
    (or (string-contains? s "permanent_failure")
        (string-contains? s "550 ")
        (string-contains? s "551 ")
        (string-contains? s "552 ")
        (string-contains? s "553 ")
        (string-contains? s "554 "))))

(define (smtp--reply-subject subj)
  (let ((s (string-trim (or subj ""))))
    (cond
      ((string=? s "") "Re:")
      ((string-prefix? "re:" (string-downcase s)) s)
      (else (string-append "Re: " s)))))

;;; --- local mail store ------------------------------------------------------

(domain! 'mail)
(effects! '(read))

(define (smtp-store-path &optional sub)
  "(smtp-store-path [SUB]) — absolute path to the local SMTP store or one of its subdirectories."
  (let ((root (or smtp-store-dir (string-append (compos-home) "/smtp-mail"))))
    (if sub (string-append root "/" sub) root)))

(define (smtp-store-list &optional box)
  "(smtp-store-list [BOX]) — list message ids in BOX (new, cur, sent, queue, failed), newest first."
  (let ((dir (smtp-store-path (or box "new"))))
    (if (not (file-exists? dir))
        '()
        (let* ((paths (file-glob (string-append dir "/*.eml")))
               (prefix-len (+ (string-length dir) 1))
               (ids (map (lambda (p)
                           (let ((base (substring p prefix-len (string-length p))))
                             (substring base 0 (- (string-length base) 4))))
                         paths)))
          (reverse (sort ids))))))

(define (smtp-store-read id &optional box)
  "(smtp-store-read ID [BOX]) — read and parse stored message ID, or #f when missing."
  (let ((boxes (if box (list box) '("new" "cur" "sent" "queue" "failed"))))
    (let loop ((rest boxes))
      (if (null? rest)
          #f
          (let ((path (string-append (smtp-store-path (car rest)) "/" id ".eml")))
            (if (file-exists? path)
                (let ((parsed (smtp-parse-message (read-file path))))
                  (append (list 'id id 'box (car rest) 'file path) parsed))
                (loop (cdr rest))))))))

(domain! 'mail)
(effects! '(write))

(define (smtp--ensure-store!)
  (for-each
    (lambda (sub)
      (let ((dir (smtp-store-path sub)))
        (unless (file-exists? dir) (make-directory! dir))))
    '("new" "cur" "sent" "queue" "failed")))

(define (smtp--next-id!)
  (set! *smtp-seq* (+ *smtp-seq* 1))
  (string-append (format-time (current-time) "%Y%m%d-%H%M%S")
                 "-" (number->string *smtp-seq*)))

(define (smtp-store-archive! id)
  "(smtp-store-archive! ID) — move message ID from new/ to cur/; #t when moved."
  (smtp--ensure-store!)
  (let ((src (string-append (smtp-store-path "new") "/" id ".eml"))
        (dst (string-append (smtp-store-path "cur") "/" id ".eml")))
    (if (file-exists? src)
        (begin (rename-file! src dst) #t)
        #f)))

(define (smtp-handle! local-part handler)
  "(smtp-handle! LOCAL-PART HANDLER) — register HANDLER for incoming mail to LOCAL-PART@* (or \"*\" for catch-all)."
  (set! *smtp-handlers* (alist-put *smtp-handlers* (string-downcase local-part) handler))
  #t)

(define (smtp-unhandle! local-part)
  "(smtp-unhandle! LOCAL-PART) — remove the incoming handler for LOCAL-PART."
  (set! *smtp-handlers* (alist-delete *smtp-handlers* (string-downcase local-part)))
  #t)

;;; --- server lifecycle & inbound dispatch -----------------------------------

(domain! 'mail)
(effects! '(read))

(define (smtp-detail)
  "(smtp-detail) — status plist of the running SMTP server, or #f."
  (and (boundp 'conn-detail) (conn-detail "smtp-server" *smtp-server-name*)))

(define (smtp-running?)
  "(smtp-running?) — #t while the built-in SMTP server listens."
  (and (smtp-detail) #t))

(domain! 'mail)
(effects! '(write external))

(define (smtp--peer-allowed? peer)
  (or (null? smtp-peers)
      (and (member peer smtp-peers) #t)))

(define (smtp--reject-response? val)
  (cond
    ((and (list? val) (not (null? val)) (eq? (car val) 'error)) #t)
    ((and (list? val) (plist-get val 'status) (>= (plist-get val 'status) 400)) #t)
    (else #f)))

(define (smtp--run-handlers to-list msg)
  (let ((seen '())
        (receipt #f))
    (let loop ((rest to-list))
      (if (null? rest)
          receipt
          (let* ((local (smtp-address-local (car rest)))
                 (entry (or (assoc local *smtp-handlers*)
                            (assoc "*" *smtp-handlers*))))
            (if (or (not entry) (member (car entry) seen))
                (loop (cdr rest))
                (begin
                  (set! seen (cons (car entry) seen))
                  (let ((res ((cadr entry) msg)))
                    (cond
                      ((smtp--reject-response? res) res)
                      ((and (list? res) (not (null? res)) (eq? (car res) 'ok))
                       (set! receipt res)
                       (loop (cdr rest)))
                      (else (loop (cdr rest))))))))))))

(define (smtp--receive raw-msg)
  (let ((peer (plist-get raw-msg 'peer)))
    (if (not (smtp--peer-allowed? peer))
        (list 'status 550 'body "peer not allowed")
        (begin
          (smtp--ensure-store!)
          (let* ((id (smtp--next-id!))
                 (raw (or (plist-get raw-msg 'raw) ""))
                 (file (string-append (smtp-store-path "new") "/" id ".eml"))
                 (env-from (or (plist-get raw-msg 'from) ""))
                 (env-to (or (plist-get raw-msg 'to) '()))
                 (helo (or (plist-get raw-msg 'helo) ""))
                 (parsed (smtp-parse-message raw))
                 (msg (append (list 'id id
                                    'file file
                                    'envelope-from env-from
                                    'envelope-to env-to
                                    'peer peer
                                    'helo helo)
                              parsed))
                 (summary (list 'id id
                                'file file
                                'from (if (string=? env-from "") (plist-get parsed 'from) env-from)
                                'to env-to
                                'peer peer
                                'subject (plist-get parsed 'subject)
                                'message-id (plist-get parsed 'message-id)
                                'in-reply-to (plist-get parsed 'in-reply-to)
                                'body (plist-get parsed 'body))))
            (write-file! file raw)
            (let ((res (smtp--run-handlers env-to msg)))
              (if (smtp--reject-response? res)
                  (begin
                    (when (file-exists? file) (delete-file! file))
                    res)
                  (begin
                    (when (boundp 'event-publish!)
                      (event-publish! "smtp:received" 'received summary)
                      (for-each
                        (lambda (addr)
                          (let ((local (smtp-address-local addr)))
                            (unless (string=? local "")
                              (event-publish! (string-append "smtp:" local) 'received summary))))
                        env-to))
                    (or res (list 'ok id))))))))))

(define (smtp-start! &optional opts)
  "(smtp-start! [OPTS]) — start the built-in SMTP server; answers its status plist."
  (smtp--ensure-store!)
  (let* ((host (or (and opts (plist-get opts 'host)) smtp-host))
         (port (let ((p (and opts (plist-get opts 'port)))) (if p p smtp-port)))
         (dom (or (and opts (plist-get opts 'domain)) (smtp--local-domain)))
         (max-b (or (and opts (plist-get opts 'max-body)) smtp-max-body))
         (detail (smtp-server-start!
                   *smtp-server-name*
                   (list 'host host 'port port 'domain dom 'max-body max-b)
                   smtp--receive)))
    (when (not (null? (smtp-store-list "queue")))
      (smtp--schedule-retry!))
    detail))

(define (smtp-stop!)
  "(smtp-stop!) — stop the built-in SMTP server."
  (when (boundp 'debounce-cancel!)
    (debounce-cancel! 'smtp-retry-queue))
  (smtp-server-stop! *smtp-server-name*)
  #t)

;;; --- outbound delivery & durable retry queue -------------------------------

(define (smtp--queue-save! id from to-list spec raw attempts last-error)
  (smtp--ensure-store!)
  (let ((eml (string-append (smtp-store-path "queue") "/" id ".eml"))
        (meta (string-append (smtp-store-path "queue") "/" id ".json")))
    (write-file! eml raw)
    (write-file! meta
      (json-encode
        (list 'id id
              'from from
              'to to-list
              'spec spec
              'attempts attempts
              'last-error last-error
              'updated-at (current-time))))))

(define (smtp--queue-delete! id)
  (let ((eml (string-append (smtp-store-path "queue") "/" id ".eml"))
        (meta (string-append (smtp-store-path "queue") "/" id ".json")))
    (when (file-exists? eml) (delete-file! eml))
    (when (file-exists? meta) (delete-file! meta))))

(define (smtp--schedule-retry!)
  (when (and (> smtp-retry-seconds 0) (boundp 'debounce!))
    (debounce! 'smtp-retry-queue (* 1000 smtp-retry-seconds)
               (lambda (_) (smtp-flush-queue!)) #f)))

(define (smtp--deliver-now id from to-list spec raw queue-on-fail?)
  (let ((res (smtp-send-raw! spec from to-list raw)))
    (if (and (list? res) (eq? (car res) 'ok))
        (let ((receipt (cadr res))
              (sent-file (string-append (smtp-store-path "sent") "/" id ".eml")))
          (smtp--ensure-store!)
          (write-file! sent-file raw)
          (when (boundp 'event-publish!)
            (event-publish! "smtp:sent" 'sent
                            (list 'id id 'from from 'to to-list 'receipt receipt)))
          (list 'ok id receipt))
        (let ((reason (if (and (list? res) (not (null? (cdr res)))) (cadr res) "send failed")))
          (cond
            ((or (not queue-on-fail?) (smtp--permanent-error? reason))
             (smtp--ensure-store!)
             (write-file! (string-append (smtp-store-path "failed") "/" id ".eml") raw)
             (when (boundp 'event-publish!)
               (event-publish! "smtp:failed" 'failed
                               (list 'id id 'from from 'to to-list 'error reason)))
             (list 'error reason))
            (else
             (smtp--queue-save! id from to-list spec raw 1 reason)
             (smtp--schedule-retry!)
             (when (boundp 'event-publish!)
               (event-publish! "smtp:queued" 'queued
                               (list 'id id 'from from 'to to-list 'error reason)))
             (list 'queued id reason)))))))

(define (smtp-send! headers body &optional opts k)
  "(smtp-send! HEADERS BODY [OPTS K]) — send an RFC 5322 email via SMTP; queues on transient failure. Runs in a task unless OPTS has 'sync #t; K gets (ok ID RECEIPT), (queued ID REASON), or (error REASON)."
  (smtp--ensure-store!)
  (let* ((id (smtp--next-id!))
         (from (smtp-address-bare
                 (or (plist-get headers 'from)
                     (string-append (or (and (boundp 'daemon-name) (daemon-name)) "compos")
                                    "@" (smtp--local-domain)))))
         (to-list (smtp--to-list (plist-get headers 'to)))
         (cc-list (smtp--to-list (plist-get headers 'cc)))
         (all-rcpts (append to-list cc-list)))
    (if (null? all-rcpts)
        (let ((err (list 'error "at least one recipient is required")))
          (when k (k err))
          err)
        (let* ((raw (smtp-format-message (plist-put headers 'from from) body id))
               (route-opts (let ((o (or opts '())))
                             (let loop ((rest o) (acc '()))
                               (cond
                                 ((or (null? rest) (null? (cdr rest))) acc)
                                 ((member (car rest) '(sync queue)) (loop (cddr rest) acc))
                                 (else (loop (cddr rest) (append acc (list (car rest) (cadr rest)))))))))
               (spec (smtp-route-for (car all-rcpts) route-opts))
               (queue? (not (and opts (member 'queue opts) (eq? (plist-get opts 'queue) #f))))
               (sync? (eq? (and opts (plist-get opts 'sync)) #t)))
          (if sync?
              (let ((res (smtp--deliver-now id from all-rcpts spec raw queue?)))
                (when k (k res))
                res)
              (begin
                (task-run!
                  (lambda () (smtp-send-raw! spec from all-rcpts raw))
                  (lambda (res)
                    (let ((outcome
                            (if (and (list? res) (eq? (car res) 'ok))
                                (let ((receipt (cadr res)))
                                  (smtp--ensure-store!)
                                  (write-file! (string-append (smtp-store-path "sent") "/" id ".eml") raw)
                                  (when (boundp 'event-publish!)
                                    (event-publish! "smtp:sent" 'sent
                                                    (list 'id id 'from from 'to all-rcpts 'receipt receipt)))
                                  (list 'ok id receipt))
                                (let ((reason (if (and (list? res) (not (null? (cdr res))))
                                                  (cadr res)
                                                  (format "~a" res))))
                                  (if (or (not queue?) (smtp--permanent-error? reason))
                                      (begin
                                        (smtp--ensure-store!)
                                        (write-file! (string-append (smtp-store-path "failed") "/" id ".eml") raw)
                                        (when (boundp 'event-publish!)
                                          (event-publish! "smtp:failed" 'failed
                                                          (list 'id id 'from from 'to all-rcpts 'error reason)))
                                        (list 'error reason))
                                      (begin
                                        (smtp--queue-save! id from all-rcpts spec raw 1 reason)
                                        (smtp--schedule-retry!)
                                        (when (boundp 'event-publish!)
                                          (event-publish! "smtp:queued" 'queued
                                                          (list 'id id 'from from 'to all-rcpts 'error reason)))
                                        (list 'queued id reason)))))))
                      (when k (k outcome)))))
                id))))))

(define (smtp-reply! msg body &optional opts k)
  "(smtp-reply! MSG BODY [OPTS K]) — reply in thread to parsed message MSG via smtp-send!."
  (let* ((to (or (plist-get msg 'reply-to)
                 (plist-get msg 'envelope-from)
                 (plist-get msg 'from)))
         (subj (smtp--reply-subject (plist-get msg 'subject)))
         (mid (plist-get msg 'message-id))
         (prev-refs (plist-get msg 'references))
         (refs (cond
                 ((and prev-refs mid) (string-append prev-refs " " mid))
                 (mid mid)
                 (else prev-refs)))
         (headers (append (list 'to to 'subject subj)
                          (if mid (list 'in-reply-to mid) '())
                          (if refs (list 'references refs) '()))))
    (smtp-send! headers body opts k)))

(define (smtp--flush-one! id)
  (let ((eml (string-append (smtp-store-path "queue") "/" id ".eml"))
        (meta-file (string-append (smtp-store-path "queue") "/" id ".json")))
    (if (not (and (file-exists? eml) (file-exists? meta-file)))
        'skipped
        (let* ((meta (json-parse (read-file meta-file)))
               (raw (read-file eml))
               (from (plist-get meta 'from))
               (to (plist-get meta 'to))
               (spec (or (plist-get meta 'spec) '()))
               (attempts (+ 1 (or (plist-get meta 'attempts) 0)))
               (res (smtp-send-raw! spec from to raw)))
          (cond
            ((and (list? res) (eq? (car res) 'ok))
             (rename-file! eml (string-append (smtp-store-path "sent") "/" id ".eml"))
             (when (file-exists? meta-file) (delete-file! meta-file))
             (when (boundp 'event-publish!)
               (event-publish! "smtp:sent" 'sent
                               (list 'id id 'from from 'to to 'receipt (cadr res))))
             'sent)
            (else
             (let ((reason (if (and (list? res) (not (null? (cdr res)))) (cadr res) "send failed")))
               (if (or (smtp--permanent-error? reason) (>= attempts smtp-max-retries))
                   (begin
                     (rename-file! eml (string-append (smtp-store-path "failed") "/" id ".eml"))
                     (when (file-exists? meta-file) (delete-file! meta-file))
                     (when (boundp 'event-publish!)
                       (event-publish! "smtp:failed" 'failed
                                       (list 'id id 'from from 'to to 'error reason)))
                     'failed)
                   (begin
                     (smtp--queue-save! id from to spec raw attempts reason)
                     'queued)))))))))

(define (smtp-flush-queue! &optional opts k)
  "(smtp-flush-queue! [OPTS K]) — retry every queued outbound message. Runs in a task unless OPTS has 'sync #t."
  (let ((ids (smtp-store-list "queue"))
        (sync? (eq? (and opts (plist-get opts 'sync)) #t)))
    (if (null? ids)
        (begin (when k (k '())) '())
        (if sync?
            (let ((results (map (lambda (id) (cons id (smtp--flush-one! id))) ids)))
              (when (not (null? (smtp-store-list "queue")))
                (smtp--schedule-retry!))
              (when k (k results))
              results)
            (begin
              (task-run!
                (lambda ()
                  (map (lambda (id) (cons id (smtp--flush-one! id))) ids))
                (lambda (results)
                  (when (not (null? (smtp-store-list "queue")))
                    (smtp--schedule-retry!))
                  (when k (k results))))
              ids)))))

;;; --- commands --------------------------------------------------------------

(domain! 'mail)
(effects! '(write external))

(define-command "smtp-start" "Start the built-in SMTP server"
  (lambda ()
    (let ((d (smtp-start!)))
      (message (string-append "SMTP listening on "
                              (plist-get d 'host) ":"
                              (number->string (plist-get d 'port))
                              " (" (plist-get d 'domain) ")"))))
  'public #t)

(define-command "smtp-stop" "Stop the built-in SMTP server"
  (lambda ()
    (smtp-stop!)
    (message "SMTP server stopped"))
  'public #t)

(define-command "smtp-flush-queue" "Retry all queued outbound SMTP messages now"
  (lambda ()
    (let ((ids (smtp-store-list "queue")))
      (if (null? ids)
          (message "SMTP queue is empty")
          (begin
            (smtp-flush-queue!)
            (message (string-append "Flushing " (number->string (length ids)) " queued message(s)"))))))
  'public #t)

(domain! 'mail)
(effects! '(read))

(define-command "smtp-status" "Show the status of the built-in SMTP server and queue"
  (lambda ()
    (let ((d (smtp-detail))
          (q (length (smtp-store-list "queue")))
          (n (length (smtp-store-list "new"))))
      (if d
          (message (string-append "SMTP listening on "
                                  (plist-get d 'host) ":"
                                  (number->string (plist-get d 'port))
                                  " (" (plist-get d 'domain) ") · "
                                  (number->string n) " new · "
                                  (number->string q) " queued"))
          (message (string-append "SMTP stopped · "
                                  (number->string n) " new · "
                                  (number->string q) " queued")))))
  'public #t)

;;; --- public API exports ----------------------------------------------------

(domain! 'mail)
(effects! '(pure))
(public! 'smtp-address-bare "(smtp-address-bare ADDR) — bare user@host from ADDR")
(public! 'smtp-address-local "(smtp-address-local ADDR) — lowercased local-part before @")
(public! 'smtp-address-domain "(smtp-address-domain ADDR) — lowercased domain after @, or #f")
(public! 'smtp-parse-message "(smtp-parse-message RAW) — parse an RFC 5322 message into a plist")
(public! 'smtp-header "(smtp-header MSG NAME) — case-insensitive header lookup on a parsed message")
(public! 'smtp-format-message "(smtp-format-message HEADERS BODY [ID]) — format an RFC 5322 message with CRLF")
(public! 'smtp-route-for "(smtp-route-for ADDR [OPTS]) — resolve the SMTP delivery spec for ADDR")

(effects! '(read))
(public! 'smtp-store-path "(smtp-store-path [SUB]) — path to the local SMTP store or subdirectory")
(public! 'smtp-store-list "(smtp-store-list [BOX]) — list message ids in BOX, newest first")
(public! 'smtp-store-read "(smtp-store-read ID [BOX]) — read and parse stored message ID")
(public! 'smtp-detail "(smtp-detail) — status plist of the running SMTP server, or #f")
(public! 'smtp-running? "(smtp-running?) — #t while the built-in SMTP server listens")

(effects! '(write))
(public! 'smtp-store-archive! "(smtp-store-archive! ID) — move message ID from new/ to cur/")
(public! 'smtp-handle! "(smtp-handle! LOCAL-PART HANDLER) — register incoming mail handler for LOCAL-PART@*")
(public! 'smtp-unhandle! "(smtp-unhandle! LOCAL-PART) — remove incoming mail handler for LOCAL-PART")

(effects! '(write external))
(public! 'smtp-start! "(smtp-start! [OPTS]) — start the built-in SMTP server")
(public! 'smtp-stop! "(smtp-stop!) — stop the built-in SMTP server")
(public! 'smtp-send! "(smtp-send! HEADERS BODY [OPTS K]) — send an RFC 5322 email via SMTP with retry queue")
(public! 'smtp-reply! "(smtp-reply! MSG BODY [OPTS K]) — reply in thread to a parsed message")
(public! 'smtp-flush-queue! "(smtp-flush-queue! [OPTS K]) — retry all queued outbound messages")

(when (and smtp-enabled (boundp 'smtp-server-start!) (not (smtp-running?)))
  (smtp-start!))
