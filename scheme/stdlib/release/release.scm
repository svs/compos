;;; release.scm --- build the release executable and put it in service.
;;;
;;; M-x release-build-and-install builds the executable from the compos
;;; checkout, installs it where the stable compos runs from, and restarts the
;;; stable compos. M-x release-install does the last two steps for a build
;;; already made. Either runs from the stable compos or from the dev one: the
;;; stable compos restarts itself, or the dev one asks it to over its socket.
;;; Each build unpacks into its own directory (the release version carries the
;;; commit), and an install prunes the other builds' directories.
;;;
;;; M-x compos-update takes the newest GitHub release of release-repo for
;;; this machine instead of a build, and installs it the same way.

(domain! 'system)
(effects! '(write execute))

(defcustom 'release-checkout "~/src/compos"
  "The compos checkout release-build builds from."
  'group 'release 'type 'string)

(defcustom 'release-target ""
  "The Burrito target release-build builds and compos-update downloads: macos_arm,
   linux (x86_64) or linux_arm (aarch64). Empty is this machine's."
  'group 'release 'type 'string)

(defcustom 'release-bin-path "~/.local/bin/compos-stable"
  "The stable compos's executable; a restart starts it again, logging to daemon.log."
  'group 'release 'type 'string)

(defcustom 'release-stable-socket "~/.local/state/compos/sock"
  "The stable compos's socket, asked to restart after an install from another compos."
  'group 'release 'type 'string)

(define *release--machine-target* #f)

(define (release-target-name)
  "release-target, or when it is empty this machine's target, from uname -m once"
  (if (and (string? release-target) (not (equal? release-target "")))
      release-target
      (or *release--machine-target*
          (let* ((arch (string-trim (shell-command->string "uname -m")))
                 (arm? (or (equal? arch "arm64") (equal? arch "aarch64")))
                 (t (cond ((equal? (system-type) "darwin") "macos_arm")
                          (arm? "linux_arm")
                          (else "linux"))))
            (set! *release--machine-target* t)
            t))))

(define (release-build-path)
  "the executable release-build makes, in the checkout's burrito_out"
  (string-append (expand-file-name release-checkout) "/burrito_out/compos_" (release-target-name)))

(effects! '(read execute))
(public! 'release-target-name
  "(release-target-name) — the Burrito target to build: release-target, else this machine's, from uname -m once")
(public! 'release-build-path
  "(release-build-path) — the executable release-build makes, in the checkout's burrito_out")
(effects! '(write execute))

(define (release-stable-self?)
  "#t when this compos is the stable one: a release started from release-bin-path. A checkout started from a stable shell inherits the variable, so it must be a release too"
  (and (not (compos-project-dir))
       (equal? (getenv "__BURRITO_BIN_PATH") (expand-file-name release-bin-path))))

(define (release-restart-stable!)
  "restart the stable compos: this one, or the one at release-stable-socket"
  (if (release-stable-self?)
      (daemon-restart!)
      (peer-eval (expand-file-name release-stable-socket) "(daemon-restart!)")))

(define (release-install! &optional src)
  "install SRC, by default the last build, as the stable compos and restart it; answers the installed path"
  (let ((bin (release-install-binary! (or src (release-build-path)) release-bin-path)))
    ;; a full install carries all the Scheme: the overlay of hot patches goes
    (ignore-errors (lambda () (release-overlay-clear! (release-overlay-dir))))
    (message (string-append "installed " bin "; restarting the stable compos"))
    (release-restart-stable!)
    bin))

(define (release-build! k)
  "build the release executable from release-checkout in a task; K gets (OK? TEXT): the build's result line and its errors"
  (shell-command->string
   (string-append
    "rm -rf _build/prod/rel && s=$(date +%s) && "
    ;; zig cannot link against the Xcode 27 SDK; the Command Line Tools SDK links
    "if [ -d /Library/Developer/CommandLineTools ]; then export DEVELOPER_DIR=/Library/Developer/CommandLineTools; fi; "
    "MIX_ENV=prod BURRITO_TARGET=" (release-target-name)
    " mix release --overwrite > /tmp/compos-release-build.log 2>&1; rc=$?; "
    "echo \"rc=$rc $(( $(date +%s)-s ))s\"; "
    "grep -m3 -B2 -A8 -E '^\\*\\* \\(|^error' /tmp/compos-release-build.log | head -40")
   (expand-file-name release-checkout)
   (lambda (out) (k (string-prefix? "rc=0 " out) out))))

(define-command "release-install" "Install the last release build as the stable compos and restart it"
  (lambda () (release-install!)))

(define-command "release-build-and-install" "Build the release from the checkout, install it as the stable compos, and restart it"
  (lambda ()
    (message "building the release…")
    (release-build!
     (lambda (ok? out)
       (if ok?
           (release-install!)
           (message (string-append "release build failed: " out)))))))

;;; Updates from GitHub releases. The release workflow attaches one
;;; executable per target, named compos-VERSION-TARGET, to the tag vVERSION.

(defcustom 'release-repo "svs/compos"
  "The GitHub repository compos-update takes releases from, as OWNER/NAME."
  'group 'release 'type 'string)

(effects! '(pure))

(define (release--bare-version v)
  "V without a leading v or a +COMMIT tail: v0.9.2 and 0.9.2+abc are 0.9.2"
  (car (string-split (if (string-prefix? "v" v) (substring v 1 (string-length v)) v) "+")))

(define (release-version<? a b)
  "#t when version A is older than version B"
  (let loop ((x (map (lambda (p) (or (string->number p) 0)) (string-split (release--bare-version a) ".")))
             (y (map (lambda (p) (or (string->number p) 0)) (string-split (release--bare-version b) "."))))
    (cond ((null? y) #f)
          ((null? x) (and (find (lambda (n) (> n 0)) y) #t))
          ((< (car x) (car y)) #t)
          ((> (car x) (car y)) #f)
          (else (loop (cdr x) (cdr y))))))

(effects! '(read))

(effects! '(read external))

(define (release-latest k)
  "K gets the newest release of release-repo as (VERSION URL SIZE BUNDLE), URL being its executable for this machine's target and BUNDLE its Scheme bundle as (URL BASE) or #f, or #f when there is none. CI attaches compos-VERSION-scheme-BASE.tar.gz when only Scheme changed since commit BASE"
  (http-get-json (string-append "https://api.github.com/repos/" release-repo "/releases/latest")
    '(timeout 15000)
    (lambda (j)
      (k (and j (string? (plist-get j 'tag_name))
              (let* ((as (let ((as (plist-get j 'assets))) (if (vector? as) (vector->list as) (or as '()))))
                     (a (find (lambda (a) (string-suffix? (string-append "-" (release-target-name))
                                                          (or (plist-get a 'name) "")))
                              as))
                     (b (find (lambda (a) (let ((n (or (plist-get a 'name) "")))
                                            (and (string-contains? n "-scheme-") (string-suffix? ".tar.gz" n))))
                              as))
                     (base (and b (let* ((n (plist-get b 'name)) (i (string-search "-scheme-" n)))
                                    (substring n (+ i 8) (- (string-length n) 7))))))
                (and a (list (release--bare-version (plist-get j 'tag_name))
                             (plist-get a 'browser_download_url)
                             (plist-get a 'size)
                             (and b (list (plist-get b 'browser_download_url) base))))))))))

(effects! '(write execute external))

(define (release-update! version url size)
  "download the executable of release VERSION from URL, check it is SIZE bytes, install it as the stable compos and restart it. The download goes straight to disk and is deleted once installed"
  (let ((path (string-append (compos-cache-dir) "/compos-" version "-" (release-target-name))))
    (message (string-append "downloading compos " version "…"))
    (shell-command->string
      (string-append "curl -fsSL --retry 2 -o " (sh-quote path) " " (sh-quote url) " 2>&1 | tail -3")
      (compos-cache-dir)
      (lambda (out)
        (cond ((not (and (file-exists? path) (equal? (file-size path) size)))
               (when (file-exists? path) (delete-file! path))
               (message (string-append "compos " version " did not download: " (string-trim out))))
              (else
               (set-file-mode! path 755)
               (release-install! path)
               (when (file-exists? path) (delete-file! path))))))))

(define-command "compos-update" "Update the stable compos to the newest release: its Scheme alone when only Scheme changed, else the executable and a restart. Its first boot moves the packages to the commits the release vouches for"
  (lambda ()
    (message "looking for a newer compos…")
    (release-latest
      (lambda (latest)
        (let ((now (release-running-version)))
          (cond ((not latest)
                 (message (string-append "no compos release for " release-target " in " release-repo)))
                ((and now (not (release-version<? now (car latest))))
                 (message (string-append "compos " now " is the newest release")))
                (else
                 (y-or-n (string-append (if now (string-append "Update compos " now " to " (car latest))
                                            (string-append "Install compos " (car latest) " as the stable compos"))
                                        " and restart it? ")
                         (lambda ()
                           ;; only Scheme changed since the commit the stable runs: take the
                           ;; bundle into its overlay, no restart; else the whole executable
                           (let* ((bundle (list-ref latest 3))
                                  (commit (and bundle (release-stable-commit))))
                             (if (and bundle (release--same-commit? commit (cadr bundle)))
                                 (release-update-scheme! (car latest) (car bundle) commit)
                                 (release-update! (car latest) (cadr latest) (caddr latest)))))))))))))

(effects! '(write))

(defcustom 'release-check-updates #t
  "Look for a newer compos release at start and every few hours, and show a notice when there is one. The notice runs compos-update."
  'group 'release 'type 'boolean)

(define *release--notified* #f)

(effects! '(read external display))

(define (release-check! &optional _event)
  "ask GitHub for the newest release; when it is newer than the running compos, show a notice that runs compos-update, once per version. A checkout runs no release, so it is never told"
  (let ((now (release-running-version)))
    (when (and release-check-updates now)
      (release-latest
        (lambda (latest)
          (when (and latest
                     (release-version<? now (car latest))
                     (not (equal? *release--notified* (car latest))))
            (set! *release--notified* (car latest))
            (notify! "compos" (string-append "compos " (car latest) " is out")
                     (string-append "You run " now ". Click to update and restart.")
                     (list 'command "compos-update" 'sticky #t))))))))

(define-command "compos-check-update" "Look for a newer compos release now"
  (lambda ()
    (if (release-running-version)
        (begin (set! *release--notified* #f) (release-check!))
        (message "this compos runs from a checkout, not a release"))))

;;; Ship just Scheme. A Scheme change needs no new executable: the stable
;;; compos keeps an overlay folder in its state directory whose .scm files
;;; boot loads ahead of priv's. M-x release-hot-patch puts the files changed
;;; since the stable compos's commit there and loads them into it over its
;;; socket; compos-update does the same with a release's Scheme bundle when
;;; only Scheme changed. The overlay names the commit it patches, so a full
;;; install, a new commit, leaves it behind and boot clears it.

(effects! '(pure))

(define (release-overlay-target rel)
  "(release-overlay-target REL) -- where checkout file REL goes in the overlay, as load-path finds it: scheme/stdlib/DIR/F is F, scheme/packages/R and scheme/apps/R are R, priv/R is R; #f for a file the overlay cannot carry (tests, editor.scm and the boot manifests, which Elixir loads by path)"
  (let ((after (lambda (pre) (and (string-prefix? pre rel) (substring rel (string-length pre) (string-length rel))))))
    (and (or (string-suffix? ".scm" rel) (equal? rel "apps/compos_core/priv/standard.lock"))
         (not (string-suffix? "-test.scm" rel))
         (let ((std (after "scheme/stdlib/")) (priv (after "apps/compos_core/priv/")))
           (cond ((equal? std "stdlib.scm") #f)
                ;; stdlib.scm is the boot manifest: an overlay copy loads in the
                ;; middle of the boot's own and fails as a recursive require
                (std (let ((parts (string-split std "/")))
                        (if (pair? (cdr parts)) (string-join (cdr parts) "/") std)))
                 ((after "scheme/packages/") (after "scheme/packages/"))
                 ((after "scheme/apps/") (after "scheme/apps/"))
                 (priv (and (not (member priv '("catalog.scm" "runtime.scm" "keymap.scm" "modes.scm" "workbench.scm" "editor.scm" "primitives.scm" "init.scm" "core.scm")))
                            (not (string-prefix? "tests/" priv))
                            priv))
                 (else #f))))))

(define (release--same-commit? a b)
  (and (string? a) (string? b) (> (string-length a) 6) (> (string-length b) 6)
       (or (string-prefix? a b) (string-prefix? b a))))

(effects! '(read))

(define (release-stable-state-dir)
  "(release-stable-state-dir) -- the stable compos's state folder, the one its socket is in"
  (if (release-stable-self?)
      (compos-state-dir)
      (let* ((s (expand-file-name release-stable-socket)) (i (string-rindex s "/")))
        (if i (substring s 0 i) s))))

(define (release-overlay-dir . self)
  "(release-overlay-dir [SELF]) -- the overlay folder of the stable compos, or of this one with SELF #t"
  (string-append (if (and (pair? self) (car self)) (compos-state-dir) (release-stable-state-dir)) "/overlay"))

(define (release-overlay-manifest dir)
  "(release-overlay-manifest DIR) -- the overlay at DIR as a plist: base (the commit it patches), version and files; #f when there is none"
  (let ((p (string-append dir "/overlay.scm")))
    (and (file-exists? p)
         (let ((forms (scheme-read (read-file p))))
           (and (pair? forms) (pair? (car forms)) (eq? (car (car forms)) 'overlay) (cdr (car forms)))))))

(define (release-running-version)
  "the version of the compos that runs, such as 0.9.2, counting a Scheme bundle its overlay took; #f in a checkout"
  (let* ((info (build-info)) (v (and info (plist-get info 'version)))
         (m (and info (release-overlay-manifest (release-overlay-dir #t))))
         (ov (and m (release--same-commit? (plist-get m 'base) (plist-get info 'commit)) (plist-get m 'version))))
    (and (string? v) (release--bare-version (if (string? ov) ov v)))))

(effects! '(write execute))

(define (release-overlay-clear! dir)
  "(release-overlay-clear! DIR) -- delete the overlay at DIR: its files and its manifest; answers how many files went"
  (let ((m (release-overlay-manifest dir)))
    (if (not m)
        0
        (let ((files (or (plist-get m 'files) '())))
          (for-each (lambda (f) (let ((p (string-append dir "/" f))) (when (file-exists? p) (delete-file! p)))) files)
          (delete-file! (string-append dir "/overlay.scm"))
          (length files)))))

(define (release--stable-eval code)
  ;; CODE's value in the stable compos: this one, or the one at release-stable-socket
  (if (release-stable-self?)
      (eval (car (scheme-read code)))
      (let ((out (peer-eval (expand-file-name release-stable-socket) code)))
        (let ((forms (and (string? out) (scheme-read out)))) (and (pair? forms) (car forms))))))

(define (release-stable-commit)
  "(release-stable-commit) -- the commit the stable compos was built from, asked over its socket; #f when it does not answer"
  (ignore-errors (lambda () (release--stable-eval "(let ((i (build-info))) (and i (plist-get i 'commit)))"))))

(define (release-overlay-apply! root rels base version)
  "(release-overlay-apply! ROOT RELS BASE VERSION) -- copy each checkout file REL under ROOT into the stable compos's overlay, note the overlay patches commit BASE (as VERSION), and load each file into the stable compos; answers ((REL ok) or (REL failed) ...). Blocks on the socket: run it in a task"
  (let* ((dir (release-overlay-dir))
         (old (release-overlay-manifest dir))
         (keep (if (and old (release--same-commit? (plist-get old 'base) base)) (or (plist-get old 'files) '()) '()))
         (pairs (filter cadr (map (lambda (r) (list r (release-overlay-target r))) rels)))
         (files (let loop ((fs (append keep (map cadr pairs))) (acc '()))
                  (cond ((null? fs) (reverse acc))
                        ((member (car fs) acc) (loop (cdr fs) acc))
                        (else (loop (cdr fs) (cons (car fs) acc)))))))
    (when (and old (not (release--same-commit? (plist-get old 'base) base))) (release-overlay-clear! dir))
    (for-each (lambda (pr)
                (let ((dest (string-append dir "/" (cadr pr))))
                  (make-directory! (path-directory dest))
                  (write-file! dest (read-file (string-append root "/" (car pr))))))
              pairs)
    (let* ((load! (lambda (pr)
                    (let* ((dest (string-append dir "/" (cadr pr)))
                           (ok (ignore-errors (lambda () (release--stable-eval (string-append "(begin (load \"" dest "\") #t)"))))))
                      (list (car pr) (if (eq? ok #t) 'ok 'failed)))))
           (pass1 (map load! pairs))
           ;; a file that needs a newer file loaded after it fails the first
           ;; pass: load it again once the rest are in
           (again (map (lambda (r) (if (eq? (cadr r) 'ok) r (load! (assoc (car r) pairs)))) pass1))
           ;; the boot loads the overlay in its manifest's order: a file that
           ;; loaded only the second time goes after the rest
           (late (map (lambda (r) (cadr (assoc (car r) pairs)))
                      (filter (lambda (r) (and (eq? (cadr r) 'ok) (not (eq? (cadr (assoc (car r) pass1)) 'ok)))) again)))
           (ordered (append (filter (lambda (f) (not (member f late))) files) late)))
      (write-file! (string-append dir "/overlay.scm")
                   (string-append ";; overlay.scm --- the Scheme files this compos loads ahead of priv while it runs commit base\n"
                                  (pp-to-string (list 'overlay 'base base 'version version 'files ordered)) "\n"))
      again)))

(define (release--hot-patch-report rs)
  (let ((bad (filter (lambda (r) (eq? (cadr r) 'failed)) rs)))
    (string-append "hot-patched the stable compos: " (number->string (- (length rs) (length bad))) " files loaded"
                   (if (pair? bad) (string-append ", failed: " (string-join (map car bad) ", ")) ""))))

(define (release-hot-patch! . k)
  "(release-hot-patch! [K]) -- in a task, load the .scm files of release-checkout changed since the stable compos's commit into the stable compos over release-stable-socket, and keep them in its overlay so its next boot loads them too; K gets ((REL ok|failed) ...), or #f when the stable compos does not answer; publishes release hot-patched"
  (task-spawn
    (lambda ()
      (let* ((done (lambda (r) (when (pair? k) ((car k) r)) r))
             (commit (release-stable-commit))
             (root (expand-file-name release-checkout)))
        (if (not (string? commit))
            (begin (message "the stable compos does not answer, or runs no release") (done #f))
            (let* ((out (shell-command->string
                          (string-append "git -C " (sh-quote root) " diff --name-only " (sh-quote commit)
                                         " -- scheme apps/compos_core/priv; git -C " (sh-quote root)
                                         " ls-files --others --exclude-standard -- scheme apps/compos_core/priv")
                          root))
                   (rels (filter (lambda (r) (and (release-overlay-target r) (file-exists? (string-append root "/" r))))
                                 (map string-trim (string-split (string-trim out) "\n")))))
              (if (null? rels)
                  (begin (message (string-append "no Scheme changed since the stable compos's " commit)) (done '()))
                  (let ((rs (release-overlay-apply! root rels commit (or (release--stable-eval "(release-running-version)") ""))))
                    (message (release--hot-patch-report rs))
                    (event-publish! "release" 'hot-patched (map car rs))
                    (done rs)))))))))

(define-command "release-hot-patch" "Load the Scheme changed since the stable compos's commit into it, and keep it in its overlay for its next boot"
  (lambda () (message "hot-patching the stable compos…") (release-hot-patch!))
  'public #t)

(effects! '(write execute external))

(define (release-update-scheme! version url base . k)
  "(release-update-scheme! VERSION URL BASE [K]) -- take release VERSION's Scheme bundle from URL, made for stable commit BASE: download and unpack it, put its files in the stable compos's overlay and load them, no restart; K gets the results or #f"
  (let* ((dir (string-append (compos-cache-dir) "/compos-" version "-scheme"))
         (tgz (string-append dir ".tar.gz")))
    (message (string-append "downloading the Scheme of compos " version "…"))
    (shell-command->string
      (string-append "mkdir -p " (sh-quote dir) " && curl -fsSL --retry 2 -o " (sh-quote tgz) " " (sh-quote url)
                     " && tar -xzf " (sh-quote tgz) " -C " (sh-quote dir) " && echo @@ok")
      (compos-cache-dir)
      (lambda (out)
        (let ((m (and (string-contains? out "@@ok")
                      (let ((forms (scheme-read (read-file (string-append dir "/scheme-bundle.scm")))))
                        (and (pair? forms) (pair? (car forms)) (cdr (car forms)))))))
          (if (not (pair? m))
              (begin (message (string-append "the Scheme of compos " version " did not download: " (string-trim out)))
                     (when (pair? k) ((car k) #f)))
              (task-spawn
                (lambda ()
                  (let ((rs (release-overlay-apply! dir (or (plist-get m 'files) '()) base version)))
                    (message (string-append "compos " version ": " (release--hot-patch-report rs) "; no restart needed"))
                    (event-publish! "release" 'scheme-updated (list version (map car rs)))
                    ;; the bundle carries the release's standard.lock: the packages follow it
                    (ignore-errors (lambda () (release--stable-eval "(begin (package-follow-release!) #t)")))
                    (when (pair? k) ((car k) rs)))))))))))

(effects! '(write))

;;; ----------------------------------------------------------- hot deploy
;; A release rebuilds compos for every target. A hot deploy ships only the
;; files that changed since the commit the host runs, each the fast way:
;; Scheme into its overlay, live; Elixir compiled on the host against its
;; release's own libraries, the beams put in the release; priv files (the
;; page's script and styles among them) copied in. A change only a build
;; can carry (mix.exs, mix.lock, config, native code) refuses the deploy.
;; What ships is the committed tree (HEAD), never a chat's unsaved work.

(defcustom 'release-hot-deploy-host "vidura"
  "The machine M-x compos-hot-deploy ships to: its peer name, which is also its ssh host."
  'group 'release 'type 'string)

(effects! '(pure))
(define (release-hot-kind rel)
  "(release-hot-kind REL) -- how a hot deploy ships checkout file REL: scheme, elixir, priv, skip, or release when only a release can carry it"
  (let ((parts (string-split rel "/")))
    (cond ((or (string-suffix? "-test.scm" rel) (string-contains? rel "/test/")
               (string-prefix? "test/" rel))
           'skip)
          ((release-overlay-target rel) 'scheme)
          ((and (>= (length parts) 4) (equal? (car parts) "apps") (equal? (caddr parts) "lib")
                (string-suffix? ".ex" rel))
           'elixir)
          ((and (>= (length parts) 4) (equal? (car parts) "apps") (member (caddr parts) '("native" "c_src")))
           'release)
          ((and (>= (length parts) 4) (equal? (car parts) "apps") (equal? (caddr parts) "priv")
                (not (string-prefix? "native" (cadddr parts))))
           'priv)
          ((or (member rel '("mix.exs" "mix.lock"))
               (and (= (length parts) 3) (equal? (car parts) "apps") (equal? (caddr parts) "mix.exs"))
               (string-prefix? "config/" rel))
           'release)
          (else 'skip))))

(define (release--hot-app rel) (cadr (string-split rel "/")))

;; on the host: "BASE HEAD", the commit its release was built from and
;; the commit the last hot deploy brought it to
(define release--hot-marker "~/.local/state/compos/hot-deploy-last")
(define release--scheme-hot-marker "~/.local/state/compos/hot-scheme-last")

(define (release--words xs) (string-join (map sh-quote xs) " "))

;; the host's part, run there over ssh: find the release by its commit,
;; compile each app's changed modules with the release's own bundled ERTS
;; and Elixir (in dependency order, so a later app sees the new beams),
;; and copy the priv files in
(define (release--hot-host-script stage base elixir priv)
  (let ((order '("compos_scheme" "compos_core" "compos_rpc" "compos_ui")))
    (string-append
      "set -e\n"
      "R=$(ls -d \"$HOME\"/.local/share/.burrito/compos_erts-*+" base ".* 2>/dev/null | tail -1)\n"
      "[ -n \"$R\" ] || { echo \"ERR no installed release built from " base "\"; exit 1; }\n"
      "E=$(ls -d \"$R\"/erts-* | head -1)\n"
      "B=$(ls \"$R\"/releases/*/start_clean.boot | head -1 | sed 's/\\.boot$//')\n"
      "PA=''; for e in \"$R\"/lib/*/ebin; do PA=\"$PA -pa $e\"; done\n"
      "hot_compile() {\n"
      "  out=\"$1\"; shift\n"
      "  ROOTDIR=\"$R\" BINDIR=\"$E/bin\" \"$E/bin/erlexec\" -noshell +fnu -boot \"$B\" -boot_var RELEASE_LIB \"$R/lib\" $PA -eval 'application:ensure_all_started(elixir), application:ensure_all_started(logger), [Out | Files] = [list_to_binary(A) || A <- init:get_plain_arguments()], case '\''Elixir.Kernel.ParallelCompiler'\'':compile_to_path(Files, Out) of {ok, _, _} -> halt(0); _ -> halt(1) end.' -extra \"$out\" \"$@\"\n"
      "}\n"
      "cd " (sh-quote stage) "\n"
      (apply string-append
        (map (lambda (app)
               (let ((files (filter (lambda (r) (equal? (release--hot-app r) app)) elixir)))
                 (if (null? files) ""
                     (string-append
                       "mkdir -p beams/" app "\n"
                       "hot_compile beams/" app " " (release--words files) "\n"
                       "D=$(ls -d \"$R\"/lib/" app "-*/ebin | head -1); cp beams/" app "/*.beam \"$D\"/\n"
                       "echo \"compiled " app ": $(ls beams/" app " | wc -l) modules\"\n"))))
             order))
      (apply string-append
        (map (lambda (r)
               (let* ((app (release--hot-app r))
                      (tail (substring r (string-length (string-append "apps/" app "/priv/")) (string-length r))))
                 (string-append "P=$(ls -d \"$R\"/lib/" app "-*/priv | head -1); mkdir -p \"$P/$(dirname " (sh-quote tail) ")\"; cp " (sh-quote r) " \"$P\"/" (sh-quote tail) "\n")))
             priv))
      "echo OK\n")))


(effects! '(write execute external))
(define (release--peer host code)
  "CODE's value on HOST, read back; #f when HOST does not answer"
  (let ((s (ignore-errors (lambda () (peer-eval-on host code)))))
    (and (string? s) (let ((forms (scheme-read s))) (and (pair? forms) (car forms))))))

(define (release--sh cmd)
  ;; runs inside release-hot-deploy!'s task; 180s timeout avoids cutting off
  ;; long host compiles such as editor_live.ex
  (or (app-await
        (lambda (k) (shell-command->string cmd (expand-file-name release-checkout) k))
        180)
      ""))

(define (release--lit x)
  "X as Scheme source: a string, or a list of strings"
  (if (string? x) (json-encode x) (string-append "(list " (string-join (map json-encode x) " ") ")")))

(define (release-hot-deploy! host . k)
  "(release-hot-deploy! HOST [K]) -- in a task, ship to HOST the committed files changed since the commit HOST runs: Scheme into its overlay, live; Elixir compiled there into its release; priv files copied in; a restart when Elixir or boot files changed. K gets the report; publishes release hot-deployed"
  (task-spawn
    (lambda ()
      (let* ((done (lambda (r) (message r) (event-publish! "release" 'hot-deployed r) (when (pair? k) ((car k) r)) r))
             (base (release--peer host "(release-stable-commit)"))
             (version (release--peer host "(release-running-version)")))
        (if (not (and (string? base) (string? version)))
            (done (string-append host " does not answer, or runs no release"))
            (let* ((head (string-trim (release--sh "git rev-parse --short HEAD")))
                   (status (release--sh (string-append "git fetch -q origin 2>/dev/null; git diff --name-status " (sh-quote base) " HEAD")))
                   (rows (filter (lambda (l) (> (string-length l) 2)) (string-split (string-trim status) "\n")))
                   ;; a deleted file has nothing to ship; a renamed one ships under its new name
                   (rels (map (lambda (l) (car (reverse (string-split l "\t"))))
                              (filter (lambda (l) (not (string-prefix? "D" l))) rows)))
                   (kinds (map (lambda (r) (list r (release-hot-kind r))) rels))
                   (of (lambda (k) (map car (filter (lambda (x) (eq? (cadr x) k)) kinds))))
                   ;; a mix.exs whose diff only moves the version ships nothing
                   (version-only? (lambda (r)
                                    (and (string-suffix? "mix.exs" r)
                                         (equal? "" (string-trim (release--sh (string-append
                                           "git diff " (sh-quote base) " HEAD -- " (sh-quote r)
                                           " | grep -E '^[-+][^-+]' | grep -v -E 'version' || true")))))))
                   (blocked (filter (lambda (r) (not (version-only? r))) (of 'release)))
                   (scheme (of 'scheme))
                   ;; Elixir and priv files ship once: what the last hot deploy
                   ;; to this release already put in it does not compile, copy
                   ;; or restart again. Scheme ships whole each time: the
                   ;; overlay is rebuilt from it.
                   (last (let ((s (release--peer host (string-append
                                    "(let ((p (expand-file-name " (release--lit release--hot-marker) "))) (and (file-exists? p) (read-file p)))"))))
                           (and (string? s)
                                (let ((ws (string-split (string-trim s) " ")))
                                  (and (= (length ws) 2) (equal? (car ws) base) (cadr ws))))))
                   (since (and last (map string-trim (string-split (string-trim (release--sh (string-append
                                                      "git diff --name-only " (sh-quote last) " HEAD"))) "\n"))))
                   (fresh (lambda (rs) (if since (filter (lambda (r) (member r since)) rs) rs)))
                   (elixir (fresh (of 'elixir))) (priv (fresh (of 'priv))))
              (cond
                ((pair? blocked) (done (string-append "only a release can ship " (string-join blocked ", "))))
                ((and (null? scheme) (null? elixir) (null? priv)) (done (string-append host " already runs everything up to " head)))
                (else
                 (let* ((stage (string-append "/tmp/compos-hot-" head))
                        (copy (string-trim (release--sh (string-append
                                "git archive HEAD -- " (release--words (append scheme elixir priv))
                                " | ssh " (sh-quote host) " " (sh-quote (string-append "rm -rf " stage " && mkdir -p " stage " && tar -x -C " stage))
                                " 2>&1")))))
                   (if (not (equal? copy ""))
                       (done (string-append "the copy to " host " failed: " copy))
                       (let ((there (if (and (null? elixir) (null? priv)) "OK"
                                        (release--sh (string-append "ssh " (sh-quote host) " bash -s <<'COMPOS_HOT'\n"
                                                                    (release--hot-host-script stage base elixir priv) "COMPOS_HOT\n")))))
                         (if (not (string-contains? there "OK"))
                             (done (string-append host " refused: " (string-trim there)))
                             (let* ((loaded
                                     (if (null? scheme) '()
                                         (begin
                                           (release--peer host (string-append
                                             "(begin (define *compos-hot* 'running) (task-spawn (lambda () (set! *compos-hot* (release-overlay-apply! "
                                             (release--lit stage) " " (release--lit scheme) " " (release--lit base) " " (release--lit version)
                                             ")))) 'started)"))
                                           ;; the overlay loads on the host and says nothing back: look
                                           (let wait ((n 0))
                                             (let ((r (release--peer host "*compos-hot*")))
                                               (cond ((pair? r) r)
                                                     ((> n 90) '())
                                                     (else (app-pause 1000) (wait (+ n 1)))))))))
                                    (failed (filter (lambda (r) (not (eq? (cadr r) 'ok))) loaded))
                                    (restart? (or (pair? elixir)
                                                  (pair? (filter (lambda (r) (not (string-contains? r "/priv/static/"))) priv)))))
                               ;; what this release now holds, for the next deploy
                               (when (null? failed)
                                 ;; the modeline names the commit the release now runs
                                 (release--peer host (string-append
                                   "(begin (write-file! (expand-file-name " (release--lit release--hot-marker) ") "
                                   (release--lit (string-append base " " head)) ")"
                                   " (write-file! (expand-file-name " (release--lit release--scheme-hot-marker) ") "
                                   (release--lit (string-append base " " head)) ")"
                                   " (when (boundp 'build-identity-publish!) (set! *build-identity* #f) (build-identity-publish!)))")))
                               (when restart?
                                 (release--sh (string-append "ssh " (sh-quote host) " 'systemctl --user restart compos.service'")))
                               (done (string-append host " now runs " head ": "
                                                    (number->string (length scheme)) " Scheme live, "
                                                    (number->string (length elixir)) " Elixir compiled, "
                                                    (number->string (length priv)) " files copied"
                                                    (if (pair? failed) (string-append "; did not load: " (string-join (map car failed) ", ")) "")
                                                    (if restart? "; compos restarts" (if (pair? priv) "; reload its page" "")))))))))))))))))

(define (release--read-peer-marker host path base)
  (let ((s (release--peer host (string-append
             "(let ((p (expand-file-name " (release--lit path) "))) (and (file-exists? p) (read-file p)))"))))
    (and (string? s)
         (let ((ws (string-split (string-trim s) " ")))
           (and (= (length ws) 2) (equal? (car ws) base) (cadr ws))))))

(define (release-hot-patch-peer! &optional host k)
  "(release-hot-patch-peer! [HOST [K]]) -- in a task, ship newly committed Scheme files since HOST's last Scheme hot-patch into HOST's live overlay with no restart; skips quietly when no Scheme files changed"
  (let ((host (or host release-hot-deploy-host)))
    (task-spawn
      (lambda ()
        (let* ((finish (lambda (r quiet?)
                         (unless quiet? (message r))
                         (event-publish! "release" 'hot-patched-peer r)
                         (when (procedure? k) (k r))
                         r))
               (base (release--peer host "(release-stable-commit)"))
               (version (release--peer host "(release-running-version)")))
          (if (not (and (string? base) (string? version)))
              (finish (string-append host " does not answer, or runs no release") #t)
              (let* ((head (string-trim (release--sh "git rev-parse --short HEAD")))
                     (last (or (release--read-peer-marker host release--scheme-hot-marker base)
                               (release--read-peer-marker host release--hot-marker base)
                               base)))
                (if (equal? last head)
                    (finish (string-append host " Scheme already at " head) #t)
                    (let* ((since-raw (release--sh (string-append "git diff --name-status " (sh-quote last) " HEAD")))
                           (since-rows (filter (lambda (l) (> (string-length l) 2)) (string-split (string-trim since-raw) "\n")))
                           (since-rels (map (lambda (l) (car (reverse (string-split l "\t"))))
                                            (filter (lambda (l) (not (string-prefix? "D" l))) since-rows)))
                           (fresh-scheme (filter (lambda (r) (eq? (release-hot-kind r) 'scheme)) since-rels)))
                      (if (null? fresh-scheme)
                          (finish (string-append host ": no new Scheme since " last) #t)
                          (let* ((all-raw (release--sh (string-append "git diff --name-status " (sh-quote base) " HEAD")))
                                 (all-rows (filter (lambda (l) (> (string-length l) 2)) (string-split (string-trim all-raw) "\n")))
                                 (all-rels (map (lambda (l) (car (reverse (string-split l "\t"))))
                                                (filter (lambda (l) (not (string-prefix? "D" l))) all-rows)))
                                 (scheme (filter (lambda (r) (eq? (release-hot-kind r) 'scheme)) all-rels))
                                 (stage (string-append "/tmp/compos-hot-scheme-" head))
                                 (copy (string-trim (release--sh (string-append
                                         "git archive HEAD -- " (release--words scheme)
                                         " | ssh " (sh-quote host) " " (sh-quote (string-append "rm -rf " stage " && mkdir -p " stage " && tar -x -C " stage))
                                         " 2>&1")))))
                            (if (not (equal? copy ""))
                                (finish (string-append "Scheme copy to " host " failed: " copy) #f)
                                (begin
                                  (release--peer host (string-append
                                    "(begin (define *compos-hot* 'running) (task-spawn (lambda () (set! *compos-hot* (release-overlay-apply! "
                                    (release--lit stage) " " (release--lit scheme) " " (release--lit base) " " (release--lit version)
                                    ")))) 'started)"))
                                  (let* ((loaded (let wait ((n 0))
                                                   (let ((r (release--peer host "*compos-hot*")))
                                                     (cond ((pair? r) r)
                                                           ((> n 90) '())
                                                           (else (app-pause 1000) (wait (+ n 1)))))))
                                         (failed (filter (lambda (r) (not (eq? (cadr r) 'ok))) loaded)))
                                    (when (null? failed)
                                      (release--peer host (string-append
                                        "(write-file! (expand-file-name " (release--lit release--scheme-hot-marker) ") "
                                        (release--lit (string-append base " " head)) ")")))
                                    (finish (string-append host " Scheme hot-patched to " head ": "
                                                           (number->string (length fresh-scheme)) " new ("
                                                           (number->string (length scheme)) " in overlay)"
                                                           (if (pair? failed)
                                                               (string-append "; did not load: " (string-join (map car failed) ", "))
                                                               ""))
                                            #f)))))))))))))))

(define-command "compos-hot-patch-peer" "Ship newly committed Scheme changes to release-hot-deploy-host without restarting it"
  (lambda ()
    (message (string-append "hot-patching Scheme on " release-hot-deploy-host "…"))
    (release-hot-patch-peer! release-hot-deploy-host)))

(define-command "compos-hot-deploy" "Ship the committed changes to release-hot-deploy-host without a release: Scheme live, Elixir compiled there, page files copied"
  (lambda ()
    (message (string-append "hot deploy to " release-hot-deploy-host "…"))
    (release-hot-deploy! release-hot-deploy-host)))

(effects! '(pure))
(public! 'release-hot-kind "(release-hot-kind REL) -- how a hot deploy ships checkout file REL: scheme, elixir, priv, skip or release")
(effects! '(write execute external))
(public! 'release-hot-deploy! "(release-hot-deploy! HOST [K]) -- ship the committed changes since HOST's commit to HOST without a release; K gets the report")
(public! 'release-hot-patch-peer! "(release-hot-patch-peer! [HOST [K]]) -- ship newly committed Scheme files since HOST's last Scheme hot-patch into HOST's live overlay with no restart; skips quietly when no Scheme files changed")

(effects! '(write))
(defvar 'release--overlay-booted #f "#t once this session loaded its overlay; the overlay's own release.scm must not load it again")

(define (release-overlay-boot!)
  "(release-overlay-boot!) -- at boot of a release: put a live overlay first on load-path and load its files over priv's; an overlay made for another commit (a full install since) is cleared. Once a session; answers the files loaded"
  (let* ((info (build-info)) (dir (release-overlay-dir #t)) (m (and info (release-overlay-manifest dir))))
    (cond (release--overlay-booted '())
          ((not m) '())
          ((not (release--same-commit? (plist-get m 'base) (plist-get info 'commit)))
           (release-overlay-clear! dir)
           '())
          (else
           (set! release--overlay-booted #t)
           (unless (member dir load-path) (set! load-path (cons dir load-path)))
           (filter (lambda (f) (ignore-errors (lambda () (load (string-append dir "/" f)) #t)))
                   (or (plist-get m 'files) '()))))))

(effects! '(pure))
(public! 'release-overlay-target "(release-overlay-target REL) -- where checkout file REL goes in the overlay, or #f for a file it cannot carry")
(effects! '(read))
(public! 'release-stable-state-dir "(release-stable-state-dir) -- the stable compos's state folder")
(public! 'release-overlay-dir "(release-overlay-dir [SELF]) -- the overlay folder of the stable compos, or of this one")
(public! 'release-overlay-manifest "(release-overlay-manifest DIR) -- the overlay at DIR as a plist: base, version, files; #f when none")
(public! 'release-running-version "(release-running-version) -- the version that runs, counting a Scheme bundle its overlay took; #f in a checkout")
(effects! '(write execute))
(public! 'release-overlay-clear! "(release-overlay-clear! DIR) -- delete the overlay at DIR; answers how many files went")
(public! 'release-stable-commit "(release-stable-commit) -- the commit the stable compos was built from, or #f")
(public! 'release-overlay-apply! "(release-overlay-apply! ROOT RELS BASE VERSION) -- copy the files RELS under ROOT into the stable overlay for commit BASE and load them into the stable compos; blocks, run it in a task")
(public! 'release-hot-patch! "(release-hot-patch! [K]) -- in a task, load the Scheme changed since the stable compos's commit into it and keep it in its overlay; K gets ((REL ok|failed) ...)")
(effects! '(write execute external))
(public! 'release-update-scheme! "(release-update-scheme! VERSION URL BASE [K]) -- take a release's Scheme bundle into the stable overlay and load it, no restart")
(effects! '(write))
(public! 'release-overlay-boot! "(release-overlay-boot!) -- at boot, load a live overlay over priv, or clear one a full install left behind")

(effects! '(write))

(require 'cron)
(cron-define! "compos-update-check" "0 */6 * * *" 'call 'release-check! 'save #f)
;; boot only: a reload of this file (a hot patch loads it too) must not
;; load the overlay again
;; the overlay loads once the stdlib has: its own stdlib.scm requires
;; release, which is still loading here, and a new package it names is
;; found only once the overlay is on load-path
(unless (featurep 'release)
  (with-eval-after-load 'stdlib (lambda () (release-overlay-boot!))))
(release-check!)

