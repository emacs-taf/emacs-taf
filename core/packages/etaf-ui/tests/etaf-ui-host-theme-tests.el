;;; -*- lexical-binding: t; -*-
;;; etaf-ui-host-theme-tests.el --- Host-adaptive theme engine acceptance tests

(require 'ert)
(require 'cl-lib)
(require 'ecss)
(require 'etaf-ui)

(ert-deftest etaf-ui-host-theme-wcag-and-oklch-calming ()
  "Dark and light palettes enforce WCAG AA legibility and calm neon accents."
  (let ((dark (etaf-ui-host-theme-palette
               :mode 'dark :bg "#191A1C" :fg "#E6EDF3" :accent "#00FFFF"
               :ok "#00FF00" :warn "#FFFF00" :danger "#FF0044"))
        (light (etaf-ui-host-theme-palette
                :mode 'light :bg "#FFFFFF" :fg "#1F2328" :accent "#88DDFF"
                :ok "#99EEAA" :warn "#FFEE66" :danger "#FFAABB")))
    (should (eq (plist-get dark :mode) 'dark))
    (should (plist-get dark :dark-p))
    (should (eq (plist-get light :mode) 'light))
    (should-not (plist-get light :dark-p))
    ;; Neon cyan on dark must be calmed below pure #00FFFF while staying legible.
    (should-not (string-equal-ignore-case (plist-get dark :accent) "#00FFFF"))
    (should-not (string-equal-ignore-case (plist-get dark :warn) "#FFFF00"))
    ;; Every text/semantic role passes WCAG AA >= 4.5 on surface-0 and surface-1.
    (dolist (p (list dark light))
      (let ((s0 (plist-get p :surface-0))
            (s1 (plist-get p :surface-1)))
        (should-not (string-equal-ignore-case s0 s1))
        (dolist (role '(:ink-1 :ink-2 :accent :ok :warn :danger :info :important))
          (let ((c (plist-get p role)))
            (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" c))
            (should (>= (etaf-ui-color-contrast c s0) 4.5))
            (should (>= (etaf-ui-color-contrast c s1) 4.5))))
        ;; accent-fg has strong contrast against accent fill.
        (should (>= (etaf-ui-color-contrast
                     (plist-get p :accent-fg) (plist-get p :accent))
                    4.5))))))

(ert-deftest etaf-ui-host-theme-curated-seeds-and-css-vars ()
  "Curated palettes preserve brand seeds, project UI tokens and ECSS `--etaf-*' vars."
  (let* ((pal (etaf-ui-host-theme-palette
               :mode 'dark :curated t
               :bg "#0B0E14" :fg "#ECF0F6" :surface-1 "#131720"
               :accent "#FB7299" :extras '(:brand-pink "#FB7299")))
         (tokens (etaf-ui-host-theme-tokens
                  :palette pal :overrides '(:ui-button-padding ((lh 0) (ch 2)))))
         (vars (etaf-ui-host-theme-css-vars :palette pal)))
    (should (equal (plist-get pal :surface-0) "#0B0E14"))
    (should (equal (plist-get pal :surface-1) "#131720"))
    (should (equal (plist-get pal :accent) "#FB7299"))
    (should (equal (plist-get pal :brand-pink) "#FB7299"))
    (should (equal (plist-get tokens :ui-bg) "#0B0E14"))
    (should (equal (plist-get tokens :ui-panel-bg) "#131720"))
    (should (equal (plist-get tokens :ui-accent) "#FB7299"))
    (should (equal (plist-get tokens :ui-button-padding) '((lh 0) (ch 2))))
    ;; Verify `--etaf-*' custom properties resolve cleanly via ECSS var().
    (should (equal (plist-get vars '--etaf-surface-0) "#0B0E14"))
    (should (equal (plist-get vars '--etaf-accent) "#FB7299"))
    (let* ((pkg (ecss-schema-package-create
                 'demo (list (list :id 'demo/color :initial "#000000"
                                   :impacts '(paint) :validator #'stringp))))
           (schemas (ecss-schema-set-compose pkg))
           (style (ecss-compute-style
                   schemas (ecss-subject-create :type 'box)
                   :declarations (append vars
                                         (list 'demo/color
                                               (ecss-var '--etaf-accent))))))
      (should (equal (ecss-computed-style-value style 'demo/color)
                     "#FB7299")))))

(ert-deftest etaf-ui-host-theme-ref-reacts-to-mode-and-theme-switch ()
  "Reactive host theme ref recomputes on `:mode-ref' writes and Emacs theme hooks."
  (let* ((mode-ref (etaf-ref 'light :name 'test-mode))
         (theme-ref (etaf-ui-host-theme-ref
                     :mode-ref mode-ref
                     :transform (lambda (p tokens)
                                  (append (list :custom-surface (plist-get p :surface-1))
                                          tokens))))
         (light-tokens (etaf-value theme-ref)))
    (should (equal (plist-get light-tokens :ui-bg) "#FFFFFF"))
    (should (stringp (plist-get light-tokens :custom-surface)))
    (setf (etaf-value mode-ref) 'dark)
    (let ((dark-tokens (etaf-value theme-ref)))
      (should (equal (plist-get dark-tokens :ui-bg) "#191A1C"))
      (should-not (equal (plist-get dark-tokens :custom-surface)
                         (plist-get light-tokens :custom-surface))))
    ;; Invalid options and non-function transform signal wrong-type-argument.
    (should-error (etaf-ui-host-theme-palette :bogus "#111111")
                  :type 'wrong-type-argument)
    (should-error (etaf-ui-host-theme-palette :mode 'invalid)
                  :type 'wrong-type-argument)
    (should-error (etaf-ui-host-theme-ref :transform 42)
                  :type 'wrong-type-argument)))

(ert-deftest etaf-ui-dual-theme-exhaustive-builtin-and-custom-contract ()
  "All 10 built-in Light/Dark families and 3-seed custom themes enforce WCAG AA."
  (let ((orig-fam etaf-ui-theme-family)
        (orig-app etaf-ui-theme-appearance)
        (orig-cus (copy-tree etaf-ui-custom-themes)))
    (unwind-protect
        (progn
          ;; 1. Exhaustively verify all 18 built-in families x (light, dark) = 36 palettes
          (let ((fams (etaf-ui-theme-families)))
            (dolist (id '(linear paper github catppuccin rose-pine
                          everforest nord tokyo-night gruvbox solarized
                          document bookshop amber bili ncm youtube
                          cinema telegram))
              (should (assq id fams))
              (dolist (mode '(light dark))
                (let* ((p (etaf-ui-dual-theme-palette :family id :appearance mode))
                       (bg (plist-get p :bg))
                       (sb (plist-get p :sidebar))
                       (s1 (plist-get p :surface-1)))
                  (should (eq (plist-get p :family) id))
                  (should (eq (plist-get p :effective-mode) mode))
                  (should-not (string-equal-ignore-case bg sb))
                  (should-not (string-equal-ignore-case bg s1))
                  (should (>= (etaf-ui-color-contrast (plist-get p :ink) bg) 10.0))
                  (should (>= (etaf-ui-color-contrast (plist-get p :muted) bg) 5.2))
                  (should (>= (etaf-ui-color-contrast (plist-get p :dim) bg) 4.5))
                  (dolist (role '(:accent :ok :warning :danger :info :violet))
                    (should (>= (etaf-ui-color-contrast (plist-get p role) bg) 4.5)))
                  (should (>= (etaf-ui-color-contrast
                               (plist-get p :accent-fg) (plist-get p :accent))
                              4.5))))))
          ;; 2. Automatic <app>-theme provisioning via `etaf-app-register' + two-tier `:derive'
          (unwind-protect
              (progn
                (etaf-app-register 'etaf-test-auto-theme-app
                                   :title "Auto Theme App"
                                   :theme 'bili
                                   :hosts '(buffer))
                (should (custom-variable-p 'etaf-test-auto-theme-app-theme))
                (should (eq (symbol-value 'etaf-test-auto-theme-app-theme) 'bili))
                (etaf-ui-register-app-theme
                 'etaf-test-auto-theme-app
                 :derive (lambda (p)
                           (list :custom-pill (plist-get p :accent-soft)
                                 :gold (plist-get p :warn))))
                (etaf-ui-dual-theme-set :family 'catppuccin :appearance 'dark)
                ;; Defaults to its declared brand family (`bili') until set to `inherit'
                (let ((p1 (etaf-ui-dual-theme-palette :app 'etaf-test-auto-theme-app)))
                  (should (eq (plist-get p1 :family) 'bili))
                  (should (equal (plist-get p1 :accent) "#FB7299"))
                  (should (equal (plist-get p1 :custom-pill) "#341C28")))
                ;; Switching `<app>-theme' to `inherit' immediately follows global `catppuccin'
                (etaf-ui-set-app-theme 'etaf-test-auto-theme-app 'inherit)
                (let ((p2 (etaf-ui-dual-theme-palette :app 'etaf-test-auto-theme-app)))
                  (should (eq (plist-get p2 :family) 'catppuccin))
                  (should (equal (plist-get p2 :bg) "#1E1E2E"))
                  (should (equal (plist-get p2 :custom-pill) "#243252")))
                ;; Explicit seed keys in a custom theme win over `:derive' fallbacks
                (etaf-ui-register-theme
                 'seed-priority-test
                 :label "Seed Priority"
                 :light '(:bg "#FAF9F5" :fg "#222222" :accent "#2255CC" :gold "#AA1122")
                 :dark  '(:bg "#18191E" :fg "#ECEFF4" :accent "#77AAFF" :gold "#FFEE55"))
                (etaf-ui-set-app-theme 'etaf-test-auto-theme-app 'seed-priority-test)
                (let ((p3 (etaf-ui-dual-theme-palette :app 'etaf-test-auto-theme-app)))
                  (should (equal (plist-get p3 :gold) "#FFEE55"))))
            (ignore-errors (etaf-app-unregister 'etaf-test-auto-theme-app)))
          ;; 2. User 3-seed custom theme auto-derives all 35+ roles & repaints reactively
          (etaf-ui-register-theme
           'monokai-zen
           :label "Monokai Zen"
           :light '(:bg "#FAF9F5" :fg "#272822" :accent "#C25200")
           :dark  '(:bg "#22231E" :fg "#F8F8F2" :accent "#A6E22E"
                    :sidebar "#191A16" :brand-tag "#FD971F"))
          (should (plist-get (cdr (assq 'monokai-zen (etaf-ui-theme-families)))
                             :custom-p))
          (let ((tref (etaf-ui-dual-theme-ref)))
            (etaf-ui-dual-theme-set :family 'monokai-zen :appearance 'dark)
            (let ((p (etaf-ui-dual-theme-palette))
                  (tok (etaf-value tref)))
              (should (equal (plist-get p :bg) "#22231E"))
              (should (equal (plist-get p :sidebar) "#191A16"))
              (should (equal (plist-get p :brand-tag) "#FD971F"))
              (should (equal (plist-get tok :ui-bg) "#22231E"))
              (should (>= (etaf-ui-color-contrast (plist-get p :dim) "#22231E") 4.5)))
            (etaf-ui-dual-theme-set :appearance 'light)
            (let ((p (etaf-ui-dual-theme-palette))
                  (tok (etaf-value tref)))
              (should (equal (plist-get p :bg) "#FAF9F5"))
              (should (equal (plist-get tok :ui-bg) "#FAF9F5"))
              (should (>= (etaf-ui-color-contrast (plist-get p :dim) "#FAF9F5") 4.5))))
          ;; Invalid hex color seed signals error cleanly
          (should-error (etaf-ui-register-theme 'bad-seed :light '(:bg "not-a-color"))))
      (customize-set-variable 'etaf-ui-custom-themes orig-cus)
      (etaf-ui-dual-theme-set :family orig-fam :appearance orig-app))))

;;; etaf-ui-host-theme-tests.el ends here
