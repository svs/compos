;;; window-settings-test.scm --- the window gap and border settings.

(require 'window-settings)

(domain! 'testing)
(effects! '(read))

;; 'theme leaves the theme's gap and rule; a number and a boolean override them
(deftest 'window-gap-and-border-override-the-theme
  "window-gap in pixels overrides the theme's gap, and window-border #f turns the theme's border off"
  (lambda ()
    (let ((gap window-gap) (border window-border))
      (customize-set! 'window-gap 'theme)
      (customize-set! 'window-border #t)
      (check-equal! (style-css 'window-chrome) "" "'theme and #t keep the theme's look")
      (customize-set! 'window-gap 9)
      (check-true! (string-search "--chrome-gap: 9px" (style-css 'window-chrome)) "a number sets the gap in pixels")
      (customize-set! 'window-border #f)
      (check-true! (string-search "border: 0 !important" (style-css 'window-chrome)) "#f removes the rule")
      (customize-set! 'window-border #t)
      (check-false! (string-search "border" (style-css 'window-chrome)) "#t leaves the theme's border")
      (customize-set! 'window-gap gap)
      (customize-set! 'window-border border))))
