;;; acp-registry.scm --- agents installed from the ACP Registry.
;;;
;;; The ACP Registry (agentclientprotocol.com) lists each agent's current
;;; version, and for some a standalone program for each platform with its
;;; checksum. compos keeps such a program in its own directory and starts it by
;;; its full path, so PATH, npm and the project's Node version do not matter.
;;;
;;; A connector takes part with 'registry ID in its config. connector-config
;;; then answers the installed program as its 'cmd. 'registry-signin names the
;;; program in the same directory that signs in.
;;;
;;; On disk: STATE/agents/ID/VERSION/ holds the files, STATE/agents/ID/current.scm
;;; names the version in use. An update adds a version and moves current.scm, so
;;; a running chat keeps the files it started from.

(domain! 'setup)
(effects! '(read))

(defcustom 'acp-registry-url "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"
  "The ACP Registry that lists the agents compos can install and update."
  'group 'setup 'type 'string)

(define acp-registry-max-age 86400)
(define acp-registry-retry-after 300)

(define (acp-registry--dir id) (string-append (compos-state-dir) "/agents/" id))
(define (acp-registry--cache-file) (string-append (compos-cache-dir) "/acp-registry.scm"))

(define (acp-registry--read path)
  ;; the first form of the file at PATH, or #f
  (let* ((text (and (file-exists? path) (read-file path)))
         (forms (and text (scheme-read text))))
    (and (pair? forms) (car forms))))

;;; --- what is installed -----------------------------------------------------

(define (acp-registry--scan)
  ;; ((ID (version V cmd PROGRAM)) ...), each with its program in place
  (let ((root (string-append (compos-state-dir) "/agents")))
    (if (not (file-directory? root))
        '()
        (filter
          (lambda (e)
            (let ((p (cadr e)))
              (and (pair? p) (string? (plist-get p 'version)) (string? (plist-get p 'cmd))
                   (file-exists? (string-append (acp-registry--dir (car e)) "/" (plist-get p 'version)
                                                "/" (plist-get p 'cmd))))))
          (map (lambda (e)
                 (let ((id (car (string-split (plist-get e 'name) "/"))))
                   (list id (acp-registry--read (string-append (acp-registry--dir id) "/current.scm")))))
               (filter (lambda (e) (equal? (plist-get e 'type) "directory")) (ls root)))))))

;; connector-config reads this on every call, so it is kept in memory
(define *acp-installed* (acp-registry--scan))

(define (acp-registry-installed id)
  "(acp-registry-installed ID) -- the installed version of registry agent ID, or #f"
  (let ((e (assoc id *acp-installed*)))
    (and e (plist-get (cadr e) 'version))))

(define (acp-registry--program id version program)
  (string-append (acp-registry--dir id) "/" version "/" program))

(define (acp-registry-config config)
  "(acp-registry-config CONFIG) -- connector CONFIG with the installed registry program as its command"
  (let* ((id (plist-get config 'registry))
         (e (and id (assoc id *acp-installed*))))
    (if (not e)
        config
        (let ((version (plist-get (cadr e) 'version))
              (signin (plist-get config 'registry-signin)))
          (append (list 'cmd (acp-registry--program id version (plist-get (cadr e) 'cmd)))
                  (if signin (list 'signin (acp-registry--program id version signin)) '())
                  config)))))

;;; --- what the registry offers ----------------------------------------------

;; (fetched SECONDS agents ((ID ENTRY) ...)), as the last answer said
(define *acp-registry* (or (acp-registry--read (acp-registry--cache-file)) '(fetched 0 agents ())))
(define *acp-registry-tried* 0)

(define (acp-registry-stale?)
  "(acp-registry-stale?) -- #t when the registry is due to be asked again"
  (and (> (- (current-time) (or (plist-get *acp-registry* 'fetched) 0)) acp-registry-max-age)
       (> (- (current-time) *acp-registry-tried*) acp-registry-retry-after)))

(define *acp-registry--platform* #f)
(define (acp-registry-platform)
  "(acp-registry-platform) -- this machine as the registry names it, such as darwin-aarch64"
  (unless *acp-registry--platform*
    (set! *acp-registry--platform*
          (string-trim
            (shell-command->string
              (string-append
                "o=$(uname -s | tr A-Z a-z); m=$(uname -m); [ \"$m\" = arm64 ] && m=aarch64; "
                "[ \"$m\" = amd64 ] && m=x86_64; l=; "
                "[ \"$o\" = linux ] && ls /lib/ld-musl-* >/dev/null 2>&1 && l=-musl; echo \"$o-$m$l\"")))))
  *acp-registry--platform*)

(define (acp-registry--plain? s)
  ;; one path part: the registry's words become a directory and a program
  (and (string? s) (not (equal? s "")) (not (string-prefix? "." s))
       (not (string-contains? s "/")) (not (string-contains? s " "))))

(define (acp-registry-offer id)
  "(acp-registry-offer ID) -- the program the registry has for this machine when it is not the installed one: (version url sha256 cmd), or #f"
  (let* ((entry (let ((e (assoc id (or (plist-get *acp-registry* 'agents) '())))) (and e (cadr e))))
         (version (and entry (plist-get entry 'version)))
         (binary (and entry (plist-get (or (plist-get entry 'distribution) '()) 'binary)))
         (b (and (pair? binary) (plist-get binary (string->symbol (acp-registry-platform)))))
         (url (and (pair? b) (plist-get b 'archive)))
         (sum (and (pair? b) (plist-get b 'sha256)))
         (cmd (and (pair? b) (plist-get b 'cmd)))
         (cmd (if (and (string? cmd) (string-prefix? "./" cmd)) (substring cmd 2 (string-length cmd)) cmd)))
    ;; no checksum, no install
    (and (acp-registry--plain? version) (acp-registry--plain? cmd)
         (string? url) (string-prefix? "https://" url)
         (string? sum) (= (string-length sum) 64)
         (not (equal? version (acp-registry-installed id)))
         (list 'version version 'url url 'sha256 (string-downcase sum) 'cmd cmd))))

;;; --- install ---------------------------------------------------------------

;; BASE VERSION URL SHA256 CMD CURRENT PREVIOUS. Nothing changes before the
;; download has the right checksum and the program starts. The version before
;; this one stays, and so does one that a chat still runs.
(define acp-registry--script
  (string-append
    "set -eu; base=$1 ver=$2 url=$3 sum=$4 cmd=$5 cur=$6 prev=$7\n"
    "fail() { echo \"$1 Nothing is changed.\" >&2; exit 1; }\n"
    "tmp=\"$base/.new-$$\"; trap 'rm -rf \"$tmp\"' EXIT; trap 'exit 1' INT TERM HUP\n"
    "mkdir -p \"$tmp/files\"; cd \"$tmp\"\n"
    "curl -fL --retry 2 --progress-bar -o archive \"$url\" || fail 'The download failed.'\n"
    "got=$( (shasum -a 256 archive 2>/dev/null || sha256sum archive) | cut -d' ' -f1)\n"
    "[ \"$got\" = \"$sum\" ] || fail 'The checksum of the download is wrong.'\n"
    "case \"$url\" in\n"
    "  *.zip) unzip -q archive -d files ;;\n"
    "  *.tar.gz|*.tgz) tar -xzf archive -C files ;;\n"
    "  *) fail 'The archive is of an unknown kind.' ;;\n"
    "esac\n"
    "[ -f \"files/$cmd\" ] || fail \"The archive has no $cmd.\"\n"
    "chmod +x \"files/$cmd\"\n"
    "\"files/$cmd\" --version </dev/null >/dev/null 2>&1 || fail \"$cmd does not start on this machine.\"\n"
    "rm -rf \"$base/$ver\"; mv files \"$base/$ver\"\n"
    "printf '%s\\n' \"$cur\" > current; mv current \"$base/current.scm\"\n"
    "for d in \"$base\"/*/; do n=$(basename \"$d\")\n"
    "  [ \"$n\" = \"$ver\" ] || [ \"$n\" = \"$prev\" ] || pgrep -f \"$base/$n/\" >/dev/null 2>&1 || rm -rf \"$d\"\n"
    "done\n"))

(define (acp-registry-install-command id offer)
  "(acp-registry-install-command ID OFFER) -- the shell command that installs OFFER of agent ID"
  (string-append
    "/bin/sh -c " (sh-quote acp-registry--script) " acp-install "
    (string-join
      (map sh-quote
           (list (acp-registry--dir id) (plist-get offer 'version) (plist-get offer 'url)
                 (plist-get offer 'sha256) (plist-get offer 'cmd)
                 (value->string (list 'version (plist-get offer 'version) 'cmd (plist-get offer 'cmd)))
                 (or (acp-registry-installed id) "")))
      " ")))

(define (acp-registry-step config)
  "(acp-registry-step CONFIG) -- the install step (PROGRAM COMMAND SUMMARY SIGNIN) of what the registry offers connector CONFIG, or #f"
  (let* ((id (plist-get config 'registry))
         (offer (and id (acp-registry-offer id)))
         (note (plist-get config 'registry-note))
         (signin (plist-get config 'registry-signin)))
    (and offer
         (list (plist-get offer 'cmd)
               (acp-registry-install-command id offer)
               (string-append (if (acp-registry-installed id) "updates to " "installs the standalone ")
                              (plist-get offer 'version)
                              (if note (string-append ", " note) ""))
               (and signin (acp-registry--program id (plist-get offer 'version) signin))))))

(effects! '(write))

(define (acp-registry-rescan!)
  "(acp-registry-rescan!) -- read again what is installed; answer the ids whose version changed"
  (let ((before *acp-installed*))
    (set! *acp-installed* (acp-registry--scan))
    (map car (filter (lambda (e) (not (equal? e (assoc (car e) before)))) *acp-installed*))))

(effects! '(write external))

(define (acp-registry--take! doc ids)
  ;; keep the entries of IDS from the registry's answer DOC; #t when it has any
  (let* ((agents (and (pair? doc) (plist-get doc 'agents)))
         (mine (if (pair? agents)
                   (filter (lambda (a) (member (plist-get a 'id) ids)) agents)
                   '())))
    (and (pair? mine)
         (begin
           (set! *acp-registry* (list 'fetched (current-time)
                                      'agents (map (lambda (a) (list (plist-get a 'id) a)) mine)))
           (write-file! (acp-registry--cache-file) (value->string *acp-registry*))
           #t))))

(define (acp-registry-refresh! ids &optional k)
  "(acp-registry-refresh! IDS [K]) -- ask the registry what it has for agents IDS, off the lane; K gets #t, or #f when it did not answer"
  (set! *acp-registry-tried* (current-time))
  (http-get-json acp-registry-url '()
    (lambda (doc)
      (let ((ok (acp-registry--take! doc ids)))
        (when k (k ok))))))

(domain! 'setup)
(effects! '(read))
(public! 'acp-registry-installed "(acp-registry-installed ID) -- the installed version of ACP Registry agent ID, or #f")
(effects! '(read execute))
(public! 'acp-registry-offer "(acp-registry-offer ID) -- what the ACP Registry has for this machine when it is not the installed version: a plist of version, url, sha256 and cmd, or #f")
(effects! '(write))
(public! 'acp-registry-rescan! "(acp-registry-rescan!) -- read again which ACP Registry agents are installed; answer the ids whose version changed")
(effects! '(write external))
(public! 'acp-registry-refresh! "(acp-registry-refresh! IDS [K]) -- ask the ACP Registry what it has for agents IDS; K gets #t, or #f when it did not answer")

(provide 'acp-registry)
