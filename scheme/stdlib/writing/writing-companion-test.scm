;;; writing-companion-test.scm --- tests for the gptel-style writing companion.

(domain! 'testing)
(effects! '(read))

(define (wc-test-buf name text)
  (when (buffer-exists? name) (buffer-kill! name))
  (buffer-create name)
  (buffer-append! name text)
  (with-current-buffer name (lambda () (goto-char! 0) (set-mark! #f)))
  name)

(define (wc-with-stub runner thunk)
  (let ((saved *write-llm-runner*)
        (saved-bag *writing-context-bag*))
    (set! *write-llm-runner* runner)
    (set! *writing-context-bag* '())
    (unwind-protect
      thunk
      (lambda ()
        (set! *write-llm-runner* saved)
        (set! *writing-context-bag* saved-bag)))))

(deftest 'writing-clean-reply-strips-fences-and-blank-edges
  "writing-clean-reply strips wrapping fences and outer blank lines"
  (lambda ()
    (check-equal! (writing-clean-reply "\n\n```markdown\n  Indented line.\nSecond line.\n```\n\n")
                  "  Indented line.\nSecond line."
                  "strips wrapping code fence and outer blank lines while keeping indent")
    (check-equal! (writing-clean-reply "\nPlain answer.\n")
                  "Plain answer."
                  "trims edge blank lines")))

(deftest 'writing-find-and-fill-notes-utf8-safe
  "writing-find-notes and writing-fill-notes handle UTF-8 byte offsets"
  (lambda ()
    (let* ((passage "A — [vivid verb] [[WikiLink]] [md](https://x) <punchy ending> <br>.")
           (notes (writing-find-notes passage)))
      (check-equal! (length notes) 2 "finds only real square and angle notes")
      (check-equal! (caddr (car notes)) "vivid verb" "extracts square note body")
      (check-equal! (caddr (cadr notes)) "punchy ending" "extracts angle note body")
      (check-equal! (writing-fill-notes passage notes "1: leaped\n2: into dawn")
                    "A — leaped [[WikiLink]] [md](https://x) into dawn <br>."
                    "replaces notes by byte offset without disturbing surrounding UTF-8 text")
      (check-equal! (writing-fill-notes passage notes "1: leaped")
                    #f
                    "returns #f when any note replacement is missing"))))

(deftest 'writing-word-diff-and-render-utf8
  "writing-word-diff and writing-render-word-diff align UTF-8 byte ranges"
  (lambda ()
    (check-equal! (writing-word-diff "same text" "same text")
                  '((eq "same text"))
                  "identical text produces single eq span")
    (check-equal! (writing-word-diff "the quick brown fox" "the very fast brown fox")
                  '((eq "the ") (del "quick") (add "very fast") (eq " brown fox"))
                  "detects minimal changed span")
    (let* ((res (writing-render-word-diff "a — old end" "a — new end"))
           (txt (car res))
           (ovs (cadr res)))
      (check-equal! txt "a — oldnew end" "renders deleted then added tokens")
      (check-equal! (length ovs) 2 "emits del and add face ranges")
      (check-equal! (caddr (car ovs)) 'write-diff-del "first overlay is deletion")
      (check-equal! (caddr (cadr ovs)) 'write-diff-add "second overlay is addition")
      (check-equal! (substring-bytes txt (car (car ovs)) (cadr (car ovs))) "old"
                    "del byte range slices exact word past UTF-8 em-dash")
      (check-equal! (substring-bytes txt (car (cadr ovs)) (cadr (cadr ovs))) "new"
                    "add byte range slices exact word past UTF-8 em-dash"))))

(deftest 'writing-extract-input-scopes
  "writing-extract-input handles auto, region, sentence, paragraph, section, and before-point"
  (lambda ()
    (let ((buf (wc-test-buf "*wc-extract*"
                 "# Intro\nFirst sentence. Second sentence.\n\nSecond paragraph here.\n\n# Next\nOther section.")))
      (unwind-protect
        (lambda ()
          ;; auto falls back to paragraph when no mark
          (with-current-buffer buf (lambda () (goto-char! 12)))
          (let ((auto-p (writing-extract-input buf 'auto)))
            (check-equal! (plist-get auto-p 'kind) 'paragraph "auto picks paragraph without region")
            (check-equal! (plist-get auto-p 'text) "# Intro\nFirst sentence. Second sentence."
                          "extracts paragraph around point"))
          ;; sentence extractor
          (with-current-buffer buf (lambda () (goto-char! 28)))
          (let ((sent (writing-extract-input buf 'sentence)))
            (check-equal! (plist-get sent 'text) "Second sentence." "extracts sentence at point"))
          ;; section extractor stops before # Next
          (let ((sec (writing-extract-input buf 'section)))
            (check-equal! (plist-get sec 'text)
                          "# Intro\nFirst sentence. Second sentence.\n\nSecond paragraph here.\n"
                          "extracts markdown section without next heading"))
          ;; before-point stays bounded inside current section (never dumps whole doc)
          (with-current-buffer buf (lambda () (goto-char! 78)))
          (let ((bp (writing-extract-input buf 'before-point)))
            (check-equal! (plist-get bp 'text) "# Next\nOther" "before-point stays within current section"))
          ;; region extractor requires active mark
          (check-equal! (writing-extract-input buf 'region) #f "region is #f without active mark")
          (with-current-buffer buf (lambda () (set-mark! 8) (goto-char! 23)))
          (let ((reg (writing-extract-input buf 'auto)))
            (check-equal! (plist-get reg 'kind) 'region "auto prefers active region")
            (check-equal! (plist-get reg 'text) "First sentence." "extracts exact region text")))
        (lambda () (when (buffer-exists? buf) (buffer-kill! buf)))))))

(deftest 'writing-prompt-preserves-cache-and-uses-references
  "writing-build-prompt avoids dumping the document and passes buffer references"
  (lambda ()
    (let ((buf (wc-test-buf "*wc-cache*" "Opening paragraph.\n\nTarget paragraph.\n\nClosing paragraph.")))
      (unwind-protect
        (lambda ()
          (writing-context-clear!)
          (writing-context-add-item! (list 'kind 'buffer 'buffer "*notes*"))
          (writing-context-add-item! (list 'kind 'region 'buffer "*ref*" 'text "pinned quote"))
          (let* ((built (writing-build-prompt buf 20 37 "Target paragraph." "Tighten" 'rewrite #f (writing-context-bag)))
                 (prompt (plist-get built 'prompt)))
            (check-true! (string-contains? prompt "Target buffer: *wc-cache*")
                         "prompt names target buffer")
            (check-true! (string-contains? prompt "read only the sections you need")
                         "prompt tells companion agent to read sections on demand")
            (check-true! (not (string-contains? prompt "Opening paragraph."))
                         "default prompt does not dump surrounding prose")
            (check-true! (string-contains? prompt "Reference buffer: *notes*")
                         "buffer context item passes reference rather than full dump")
            (check-true! (string-contains? prompt "pinned quote")
                         "explicitly pinned region excerpt is included"))
          (let* ((built-surr (writing-build-prompt buf 20 37 "Target paragraph." "Tighten" 'rewrite #t '()))
                 (prompt-surr (plist-get built-surr 'prompt)))
            (check-true! (string-contains? prompt-surr "Opening paragraph.")
                         "explicit include-surrounding #t includes nearby context")))
        (lambda ()
          (writing-context-clear!)
          (when (buffer-exists? buf) (buffer-kill! buf)))))))

(deftest 'writing-companion-agent-events-multi-round-and-queue
  "companion event routing resets pre-tool chatter and drains queued turns"
  (lambda ()
    (let ((slug "wc-test-slug")
          (events-log '())
          (resets 0)
          (done-val #f)
          (err-val #f)
          (queued-ran #f))
      (unwind-protect
        (lambda ()
          (writing--set-active-turn! slug
            (list 'token "t1" 'slug slug 'acc "" 'error #f
                  'on-chunk (lambda (c _a) (set! events-log (append events-log (list (list 'chunk c)))))
                  'on-activity (lambda (s) (set! events-log (append events-log (list (list 'act s)))))
                  'on-reset (lambda () (set! resets (+ resets 1)))
                  'on-done (lambda (full) (set! done-val full))
                  'on-error (lambda (e) (set! err-val e))))
          ;; Enqueue a follow-up turn on the same slug
          (set! *writing-queued-turns*
            (alist-put *writing-queued-turns* slug
              (list (cons "t2" (lambda () (set! queued-ran #t))))))
          ;; Round 1 chatter -> tool call -> tool complete -> Round 2 real answer -> turn-end
          (writing--on-agent-events! slug
            (list (list 'type 'chunk 'text "Let me check section 2...")
                  (list 'type 'tool-call 'id "tc1" 'name "eval-scheme-read")
                  (list 'type 'tool-update 'id "tc1" 'status "completed")
                  (list 'type 'chunk 'text "Clean ")
                  (list 'type 'chunk 'text "prose.")
                  (list 'type 'turn-end 'stop-reason "end_turn")))
          (check-equal! resets 1 "tool-call resets pre-tool chatter")
          (check-equal! done-val "Clean prose." "only final round chunks become candidate text")
          (check-equal! err-val #f "no error on normal completion")
          (check-true! queued-ran "queued turn dispatches after turn-end")
          ;; A freshly started companion emits 'ready (not turn-end) when it becomes idle.
          (let ((ready-ran #f))
            (set! *writing-queued-turns*
              (alist-put *writing-queued-turns* slug
                (list (cons "t3" (lambda () (set! ready-ran #t))))))
            (writing--on-agent-events! slug (list (list 'type 'ready)))
            (check-true! ready-ran "queued turn dispatches on companion ready event"))
          ;; Turn error path
          (writing--set-active-turn! slug
            (list 'token "t3" 'slug slug 'acc "" 'error #f
                  'on-chunk #f 'on-activity #f 'on-reset #f
                  'on-done (lambda (_f) #f)
                  'on-error (lambda (e) (set! err-val e))))
          (writing--on-agent-events! slug
            (list (list 'type 'error 'text "rate limited")
                  (list 'type 'turn-end 'stop-reason "error")))
          (check-equal! err-val "rate limited" "error event routes to on-error"))
        (lambda ()
          (writing--set-active-turn! slug #f)
          (set! *writing-queued-turns* (alist-delete *writing-queued-turns* slug)))))))

(deftest 'writing-inline-rewrite-lifecycle-diff-accept-reject-and-save-guard
  "inline candidate rewrite supports diff toggle, original toggle, durable markers, parallel rewrites, and before-save snap"
  (lambda ()
    (let ((buf (wc-test-buf "*wc-inline*" "Top line.\n\nThe quick brown fox.\n\nBottom line.")))
      (unwind-protect
        (lambda ()
          (wc-with-stub
            (lambda (_req _on-chunk on-done _on-error)
              (on-done "The fast red fox.")
              (lambda () #f))
            (lambda ()
              (with-current-buffer buf (lambda () (goto-char! 15)))
              (write-run! (list 'buffer buf 'input 'paragraph 'preset 'clearer 'sink 'rewrite))
              ;; Inline candidate is shown directly without diff fences
              (check-equal! (buffer-text buf) "Top line.\n\nThe fast red fox.\n\nBottom line."
                            "inline candidate replaces passage cleanly without markdown fences")
              (check-true! (not (string-contains? (buffer-text buf) "```diff"))
                           "never inserts diff fences")
              ;; Point inside rewrite activates writing-rewrite-map
              (with-current-buffer buf
                (lambda ()
                  (goto-char! 14)
                  (writing--sync-point-map! buf)
                  (check-equal! (buffer-at-point-map buf) "writing-rewrite-map"
                                "point inside pending rewrite activates review keymap")
                  ;; Toggle diff
                  (run-command "writing-rewrite-toggle-diff")
                  (check-true! (string-contains? (buffer-text buf) "quick")
                               "diff view shows deleted words")
                  (check-true! (string-contains? (buffer-text buf) "fast")
                               "diff view shows added words")
                  ;; before-save-hook snaps diff back to clean candidate
                  (writing--before-save!)
                  (check-equal! (buffer-text buf) "Top line.\n\nThe fast red fox.\n\nBottom line."
                                "before-save-hook snaps diff back to candidate")
                  ;; Toggle original and back
                  (run-command "writing-rewrite-toggle-original")
                  (check-equal! (buffer-text buf) "Top line.\n\nThe quick brown fox.\n\nBottom line."
                                "o toggles to original text")
                  (run-command "writing-rewrite-toggle-original")
                  (check-equal! (buffer-text buf) "Top line.\n\nThe fast red fox.\n\nBottom line."
                                "o toggles back to candidate")
                  ;; Editing above shifts markers durably
                  (buffer-insert! buf 0 "Prefix!\n")
                  ;; Reject restores exact original at the shifted span
                  (goto-char! 22)
                  (run-command "writing-rewrite-reject")
                  (check-equal! (buffer-text buf) "Prefix!\nTop line.\n\nThe quick brown fox.\n\nBottom line."
                                "reject restores original cleanly even after edits above")
                  (check-equal! (writing--rewrites buf) '() "reject clears pending rewrite")
                  (check-equal! (buffer-at-point-map buf) #f "reject clears at-point map")))))
          ;; Now test accept + multi-draft cycling + parallel rewrites
          (let ((reply-n 0))
            (wc-with-stub
              (lambda (_req _on-chunk on-done _on-error)
                (set! reply-n (+ reply-n 1))
                (on-done (if (= reply-n 1) "First revised." "Second revised."))
                (lambda () #f))
              (lambda ()
                (with-current-buffer buf (lambda () (goto-char! 22)))
                (let ((id1 (write-run! (list 'buffer buf 'input 'paragraph 'preset 'clearer 'sink 'rewrite))))
                  (with-current-buffer buf (lambda () (goto-char! (- (buffer-size buf) 2))))
                  (let ((id2 (write-run! (list 'buffer buf 'input 'paragraph 'preset 'clearer 'sink 'rewrite))))
                    (check-equal! (length (writing--rewrites buf)) 2 "two parallel rewrites coexist")
                    ;; Add a second draft to id1 and cycle n/p
                    (let ((rw1 (writing--rw-find buf id1)))
                      (writing--rw-put! buf (plist-put (plist-put rw1 'drafts '("First revised." "Alt draft.")) 'draft-idx 0)))
                    (with-current-buffer buf
                      (lambda ()
                        (goto-char! 22)
                        (run-command "writing-rewrite-next-draft")
                        (check-true! (string-contains? (buffer-text buf) "Alt draft.") "next-draft switches draft")
                        (run-command "writing-rewrite-prev-draft")
                        (check-true! (string-contains? (buffer-text buf) "First revised.") "prev-draft cycles back")
                        (run-command "writing-rewrite-accept")
                        (check-equal! (length (writing--rewrites buf)) 1 "accepting one keeps the other pending")
                        ;; Accept the second rewrite
                        (goto-char! (- (buffer-size buf) 2))
                        (run-command "writing-rewrite-accept")
                        (check-equal! (writing--rewrites buf) '() "accepting second clears all pending rewrites")
                        (check-true! (string-contains? (buffer-text buf) "Second revised.")
                                     "second accepted prose remains in buffer")))))))))
        (lambda () (when (buffer-exists? buf) (buffer-kill! buf)))))))

(deftest 'writing-cancel-streaming-rewrite-restores-state
  "rejecting a streaming rewrite invokes cancel and keeps original prose"
  (lambda ()
    (let ((buf (wc-test-buf "*wc-cancel*" "Keep me untouched."))
          (cancelled #f))
      (unwind-protect
        (lambda ()
          (wc-with-stub
            (lambda (_req _on-chunk _on-done _on-error)
              (lambda () (set! cancelled #t)))
            (lambda ()
              (with-current-buffer buf
                (lambda ()
                  (goto-char! 3)
                  (write-run! (list 'buffer buf 'input 'paragraph 'preset 'clearer 'sink 'rewrite))
                  (check-equal! (plist-get (car (writing--rewrites buf)) 'view) 'streaming "starts in streaming view")
                  (run-command "writing-rewrite-reject")
                  (check-true! cancelled "reject while streaming calls cancel thunk")
                  (check-equal! (buffer-text buf) "Keep me untouched." "original stays untouched")
                  (check-equal! (writing--rewrites buf) '() "pending rewrite removed"))))))
        (lambda () (when (buffer-exists? buf) (buffer-kill! buf)))))))

(deftest 'writing-other-sinks-replace-below-side-kill-ring
  "write-run! redirects cleanly to replace, below, side, and kill-ring sinks"
  (lambda ()
    (let ((buf (wc-test-buf "*wc-sinks*" "Alpha paragraph.\n\nBeta paragraph."))
          (side writing-companion-side-buffer))
      (when (buffer-exists? side) (buffer-kill! side))
      (unwind-protect
        (lambda ()
          ;; replace sink with multi-round reset
          (wc-with-stub
            (lambda (_req on-chunk on-done _on-error _on-act on-reset)
              (on-chunk "chatter" "chatter")
              (on-reset)
              (on-chunk "Gamma " "Gamma ")
              (on-chunk "done." "Gamma done.")
              (on-done "Gamma done.")
              (lambda () #f))
            (lambda ()
              (with-current-buffer buf (lambda () (goto-char! 2)))
              (write-run! (list 'buffer buf 'input 'paragraph 'preset 'clearer 'sink 'replace))
              (check-equal! (buffer-text buf) "Gamma done.\n\nBeta paragraph."
                            "replace sink resets pre-tool chatter and streams replacement")))
          ;; below sink
          (wc-with-stub
            (lambda (_req on-chunk on-done _on-error)
              (on-chunk "Continued line." "Continued line.")
              (on-done "Continued line.")
              (lambda () #f))
            (lambda ()
              (with-current-buffer buf (lambda () (goto-char! 2)))
              (write-run! (list 'buffer buf 'input 'paragraph 'preset 'continue 'sink 'below))
              (check-equal! (buffer-text buf) "Gamma done.\n\nContinued line.\n\nBeta paragraph."
                            "below sink inserts blank line and streams below target")))
          ;; side sink
          (wc-with-stub
            (lambda (_req on-chunk on-done _on-error)
              (on-chunk "- Tighter opening" "- Tighter opening")
              (on-done "- Tighter opening")
              (lambda () #f))
            (lambda ()
              (with-current-buffer buf (lambda () (goto-char! 2)))
              (write-run! (list 'buffer buf 'input 'paragraph 'preset 'critique 'sink 'side))
              (check-true! (buffer-exists? side) "side sink creates *writing* buffer")
              (check-true! (string-contains? (buffer-text side) "- Tighter opening")
                           "side sink streams critique into *writing*")))
          ;; kill-ring sink
          (wc-with-stub
            (lambda (_req _on-chunk on-done _on-error)
              (on-done "```\nCopied prose.\n```")
              (lambda () #f))
            (lambda ()
              (let ((before (buffer-text buf)))
                (with-current-buffer buf (lambda () (goto-char! 2)))
                (write-run! (list 'buffer buf 'input 'paragraph 'preset 'clearer 'sink 'kill-ring))
                (check-equal! (buffer-text buf) before "kill-ring sink does not modify buffer")
                (check-equal! (kill-top) "Copied prose." "kill-ring sink pushes cleaned reply")))))
        (lambda ()
          (when (buffer-exists? buf) (buffer-kill! buf))
          (when (buffer-exists? side) (buffer-kill! side)))))))

(deftest 'writing-menu-infixes-and-groups
  "writing-menu infixes select input and sink via minibuffer and toggle surrounding context"
  (lambda ()
    (let ((saved-in *writing-menu-input*)
          (saved-sk *writing-menu-sink*)
          (saved-sr *writing-menu-surrounding*))
      (unwind-protect
        (lambda ()
          (set! *writing-menu-input* 'auto)
          (set! *writing-menu-sink* 'rewrite)
          (set! *writing-menu-surrounding* #f)
          (run-command "writing-menu-pick-input")
          (minibuffer-input! "region")
          (minibuffer-confirm!)
          (check-equal! *writing-menu-input* 'region "picks input scope via minibuffer")
          (run-command "writing-menu-pick-sink")
          (minibuffer-input! "replace")
          (minibuffer-confirm!)
          (check-equal! *writing-menu-sink* 'replace "picks output sink via minibuffer")
          (run-command "writing-menu-toggle-surrounding")
          (check-equal! *writing-menu-surrounding* #t "toggles surrounding prose")
          (check-equal! (length (writing-menu--groups (current-buffer))) 3
                        "menu defines 3 action/infix groups")
          (check-true! (string-contains? (writing-menu--subtitle (current-buffer)) "out: replace")
                       "subtitle reflects current sink"))
        (lambda ()
          (set! *writing-menu-input* saved-in)
          (set! *writing-menu-sink* saved-sk)
          (set! *writing-menu-surrounding* saved-sr))))))

(deftest 'writing-menu-opens-transient-with-groups-and-keys
  "writing-menu opens a valid Transient menu with working infix and suffix keys"
  (lambda ()
    (let ((buf (wc-test-buf "zz-wc-menu" "Alpha paragraph.\n")))
      (with-current-buffer buf
        (lambda ()
          (run-command "writing-menu")
          (check-true! (and (transient-scope) #t) "writing-menu opened transient")
          (check-equal! (transient-scope) buf "transient scope is target buffer")
          (check-equal! (transient-dispatch-key '("-")) '("prefix") "- is a prefix for infixes")
          (check-equal! (car (transient-dispatch-key '("-" "i"))) "command" "- i dispatches input infix")
          (check-equal! (car (transient-dispatch-key '("+" "a"))) "command" "+ a dispatches context add")
          (check-equal! (car (transient-dispatch-key '("w"))) "command" "w dispatches custom instruction")
          (let ((saved-in *writing-menu-input*)
                (saved-sk *writing-menu-sink*))
            (run-command "writing-menu-pick-input")
            (check-true! (minibuffer-active?) "input infix opens minibuffer")
            (minibuffer-input! "section")
            (minibuffer-confirm!)
            (check-equal! *writing-menu-input* 'section "minibuffer pick sets input scope")
            (check-equal! (transient-scope) buf "transient stays open after pick")
            (run-command "writing-menu-pick-sink")
            (check-true! (minibuffer-active?) "output infix opens minibuffer")
            (minibuffer-input! "side")
            (minibuffer-confirm!)
            (check-equal! *writing-menu-sink* 'side "minibuffer pick sets output sink")
            (set! *writing-menu-input* saved-in)
            (set! *writing-menu-sink* saved-sk))
          (run-command "transient-quit-all")
          (check-false! (transient-scope) "transient closed cleanly")))
      (buffer-kill! buf))))

(deftest 'writing-insert-at-point-creates-reviewable-candidate
  "writing-insert / 'input 'prompt inserts at point with accept and discard lifecycle"
  (lambda ()
    (let ((buf (wc-test-buf "zz-wc-insert" "Before.\n\nAfter.\n")))
      (unwind-protect
        (lambda ()
          (with-current-buffer buf (lambda () (goto-char! 8)))
          ;; C-c e on a blank line opens the insert-at-point minibuffer
          (with-current-buffer buf (lambda () (run-command "writing-rewrite")))
          (check-true! (minibuffer-active?) "writing-rewrite on blank line opens insert prompt")
          (minibuffer-cancel!)
          ;; Insert via 'input 'prompt + 'sink 'rewrite and reject back to empty
          (wc-with-stub
            (lambda (_req _on-chunk on-done _on-error)
              (on-done "![sunset](https://example.com/sunset.jpg)")
              (lambda () #f))
            (lambda ()
              (write-run! (list 'buffer buf 'input 'prompt
                                'directive "find an image of a sunset and put it here"
                                'sink 'rewrite))
              (check-equal! (buffer-text buf)
                            "Before.\n![sunset](https://example.com/sunset.jpg)\nAfter.\n"
                            "inserted candidate lands at cursor")
              (with-current-buffer buf (lambda () (run-command "writing-rewrite-reject")))
              (check-equal! (buffer-text buf) "Before.\n\nAfter.\n"
                            "rejecting an insertion cleanly removes it")
              ;; Insert again and accept
              (write-run! (list 'buffer buf 'input 'prompt
                                'directive "three lines on shivaji"
                                'sink 'rewrite))
              (with-current-buffer buf (lambda () (run-command "writing-rewrite-accept")))
              (check-equal! (buffer-text buf)
                            "Before.\n![sunset](https://example.com/sunset.jpg)\nAfter.\n"
                            "accepting keeps inserted text")
              (check-equal! (writing-rewrite-at buf 8) #f "accepted insertion clears pending record"))))
        (lambda ()
          (when (buffer-exists? buf) (buffer-kill! buf)))))))

(deftest 'writing-clean-reply-discards-llm-chatter
  "writing-clean-reply extracts <insert> payload and strips fallback preamble/sign-off"
  (lambda ()
    (check-equal!
      (writing-clean-reply
        "I found a great sunset photo for you:\n\n<insert>\n![Sunset](https://example.com/sunset.jpg)\n</insert>\n\nLet me know if you want another one!")
      "![Sunset](https://example.com/sunset.jpg)"
      "extracts <insert> payload and discards surrounding chatter")
    (check-equal!
      (writing-clean-reply
        "First thought <insert>old</insert> actually better:\n<insert>Line 1\nLine 2\nLine 3</insert>\nHope this helps!")
      "Line 1\nLine 2\nLine 3"
      "uses the last <insert> block when multiple exist")
    (check-equal!
      (writing-clean-reply
        "Sure! Here are three lines on Shivaji:\n\nChhatrapati Shivaji Maharaj founded the Maratha Empire.\nHe mastered guerrilla warfare across the Sahyadri hills.\nHis administration prized justice and naval strength.\n\nLet me know if you'd like them shorter!")
      "Chhatrapati Shivaji Maharaj founded the Maratha Empire.\nHe mastered guerrilla warfare across the Sahyadri hills.\nHis administration prized justice and naval strength."
      "fallback strips conversational preamble and sign-off without tags")
    (check-equal!
      (writing-clean-reply
        "I found an image:\n![Sunset](https://example.com/s.jpg)")
      "![Sunset](https://example.com/s.jpg)"
      "fallback strips single-line colon preamble")
    (check-equal!
      (writing-clean-reply "Just clean prose without any chatter.")
      "Just clean prose without any chatter."
      "preserves plain prose intact")))
