;;; etaf-dual-theme.el --- Unified Light/Dark dual-theme & per-app theme engine -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Unified two-axis Light/Dark dual-theme architecture for ETAF applications:
;;   1. Theme Family (`etaf-theme-family'): paired `(:light ... :dark ...)'
;;      design systems (14 curated built-in families covering general UI and
;;      editorial reading palettes, `native' Emacs face sampling, plus
;;      app-registered and user-defined families in `etaf-custom-themes').
;;   2. Appearance (`etaf-theme-appearance'): `auto' (match host surface or
;;      Emacs frame light/dark background), `light', or `dark'.
;;   3. Automatic Per-App Theme Provisioning (`etaf-define-app-theme',
;;      `etaf-register-app-theme', hooked to `etaf-app-register-functions'):
;;      every registered ETAF application `<app>' automatically receives a
;;      standardized `<app>-theme' user option (`inherit' global theme, pin any
;;      family, pin `light'/`dark'/`auto'/`sepia', or `(:family F :appearance A)')
;;      plus reactive two-tier `:derive' domain token derivation and unified
;;      interactive switching via `M-x etaf-select-theme'.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-color)
(require 'etaf-host-theme)
(require 'etaf-app)
(require 'etaf-dual-theme-specs)

(defvar etaf-dual-theme--family-ref
  (etaf-ref 'paper :name 'etaf-theme-family)
  "Reactive ref mirroring `etaf-theme-family'.")

(defvar etaf-dual-theme--appearance-ref
  (etaf-ref 'auto :name 'etaf-theme-appearance)
  "Reactive ref mirroring `etaf-theme-appearance'.")

(defvar etaf-dual-theme--custom-epoch
  (etaf-ref 0 :name 'etaf-custom-themes-epoch)
  "Reactive counter bumped when custom or app theme metadata changes.")

(defvar etaf-dual-theme--custom-counter 0
  "Monotonic integer backing `etaf-dual-theme--custom-epoch'.")

(defvar etaf-dual-theme--cache (make-hash-table :test #'equal)
  "Cache mapping `(FAMILY MODE EPOCH DERIVE-FN)' to resolved palette plists.")

(defvar etaf-dual-theme--mode-cache (make-hash-table :test #'equal)
  "Cache mapping `(FAMILY MODE EPOCH)' to `(EXTRA-SEEDS . BASE-PALETTE)'.")

(defvar etaf-dual-theme--native-cache nil
  "Cached `(HOST-PALETTE . ENRICHED-PALETTE)' pair for `native' family.")

(defvar etaf-dual-theme--app-registry (make-hash-table :test #'eq)
  "Registry mapping application ID symbols to per-app theme metadata plists.")

(defvar etaf-dual-theme--var-to-app (make-hash-table :test #'eq)
  "Reverse map from `<app>-theme' variable symbol to application ID symbol.")

(defvar etaf-dual-theme--watched-vars (make-hash-table :test #'eq)
  "Set of theme variable symbols with an active variable watcher.")

(defvar etaf-dual-theme--in-setter nil
  "Non-nil while synchronizing a theme variable and its reactive ref.")

(defun etaf-dual-theme--emit-ref (ref value)
  "Update reactive REF to VALUE safely from custom setters or watchers."
  (when (and (etaf-ref-p ref) (not (equal (etaf-value ref) value)))
    (condition-case err
        (etaf-set-value ref value)
      (error
       (etaf--warn-error 'dual-theme-emit err)
       (run-at-time 0 nil
                    (lambda ()
                      (condition-case err2
                          (etaf-set-value ref value)
                        (error (etaf--warn-error 'dual-theme-emit err2)))))))))

(defun etaf-dual-theme--invalidate ()
  "Clear cached dual-theme palettes and notify reactive subscribers."
  (clrhash etaf-dual-theme--cache)
  (clrhash etaf-dual-theme--mode-cache)
  (setq etaf-dual-theme--native-cache nil)
  (when (etaf-ref-p etaf-dual-theme--custom-epoch)
    (let ((next (cl-incf etaf-dual-theme--custom-counter)))
      (etaf-dual-theme--emit-ref etaf-dual-theme--custom-epoch next))))

(defun etaf-dual-theme--normalize-family (value)
  "Normalize theme family VALUE into a symbol."
  (cond ((symbolp value) (or value 'paper))
        ((stringp value) (intern (downcase (string-trim value))))
        (t 'paper)))

(defun etaf-dual-theme--set-family-custom (symbol value)
  "Custom `:set' handler for SYMBOL (`etaf-theme-family') and VALUE."
  (let ((sym (etaf-dual-theme--normalize-family value))
        (etaf-dual-theme--in-setter t))
    (set-default symbol sym)
    (etaf-dual-theme--emit-ref etaf-dual-theme--family-ref sym)))

(defun etaf-dual-theme--set-appearance-custom (symbol value)
  "Custom `:set' handler for SYMBOL (`etaf-theme-appearance') and VALUE."
  (let ((mode (if (memq value '(auto light dark)) value 'auto))
        (etaf-dual-theme--in-setter t))
    (set-default symbol mode)
    (etaf-dual-theme--emit-ref etaf-dual-theme--appearance-ref mode)))

(defun etaf-dual-theme--set-custom-themes (symbol value)
  "Custom `:set' handler for SYMBOL (`etaf-custom-themes') and VALUE."
  (let ((etaf-dual-theme--in-setter t))
    (set-default symbol value)
    (etaf-dual-theme--invalidate)))

(defun etaf-dual-theme--watch-var (symbol newval operation where)
  "Synchronize reactive theme refs when SYMBOL is mutated via `setq'."
  (when (and (not etaf-dual-theme--in-setter)
             (eq operation 'set)
             (null where))
    ;; Emacs `add-variable-watcher' runs BEFORE SYMBOL holds NEWVAL; commit
    ;; NEWVAL under `etaf-dual-theme--in-setter' first so synchronous
    ;; reactive effects reading `(symbol-value SYMBOL)' see NEWVAL immediately.
    (let ((etaf-dual-theme--in-setter t))
      (set-default symbol newval))
    (cond
     ((eq symbol 'etaf-theme-family)
      (etaf-dual-theme--emit-ref
       etaf-dual-theme--family-ref
       (etaf-dual-theme--normalize-family newval)))
     ((eq symbol 'etaf-theme-appearance)
      (etaf-dual-theme--emit-ref
       etaf-dual-theme--appearance-ref
       (if (memq newval '(auto light dark)) newval 'auto)))
     ((eq symbol 'etaf-custom-themes)
      (etaf-dual-theme--invalidate))
     (t
      (when-let* ((app (gethash symbol etaf-dual-theme--var-to-app))
                  (entry (gethash app etaf-dual-theme--app-registry))
                  (ref (plist-get entry :ref)))
        (etaf-dual-theme--emit-ref ref newval))))))

(defun etaf-dual-theme--ensure-watcher (symbol)
  "Install `etaf-dual-theme--watch-var' on SYMBOL once."
  (when (and (fboundp 'add-variable-watcher)
             (not (gethash symbol etaf-dual-theme--watched-vars)))
    (puthash symbol t etaf-dual-theme--watched-vars)
    (add-variable-watcher symbol #'etaf-dual-theme--watch-var)))

(defcustom etaf-theme-family 'paper
  "Default dual-theme family used across ETAF applications.
Each family pairs a curated `:light' palette and `:dark' palette (selected
automatically or pinned according to `etaf-theme-appearance').  Defaults to
`paper' (Warm Paper / Espresso) for calm, glare-free contrast in both light
and dark environments.  Set to `native' to sample raw Emacs faces, or to any
user-defined family symbol registered in `etaf-custom-themes'."
  :type '(choice (const :tag "Linear (Porcelain / Graphite)" linear)
                 (const :tag "Paper (Warm Paper / Espresso)" paper)
                 (const :tag "GitHub Primer (Daylight / Dimmed)" github)
                 (const :tag "Catppuccin (Latte / Mocha)" catppuccin)
                 (const :tag "Rosé Pine (Dawn / Moon)" rose-pine)
                 (const :tag "Everforest (Meadow / Forest)" everforest)
                 (const :tag "Nord (Snow Storm / Polar Night)" nord)
                 (const :tag "Tokyo Night (Day / Storm)" tokyo-night)
                 (const :tag "Gruvbox Soft (Light / Dark)" gruvbox)
                 (const :tag "Solarized Refined (Light / Dark)" solarized)
                 (const :tag "Editorial Document (Page / Slate)" document)
                 (const :tag "Bookshop Sand (Ivory / Onyx)" bookshop)
                 (const :tag "Editorial Amber (Day / Night)" amber)
                 (const :tag "Cinema Obsidian (Alabaster / Obsidian)" cinema)
                 (const :tag "Emacs Native Theme" native)
                 (symbol :tag "Registered / custom theme family symbol"))
  :set #'etaf-dual-theme--set-family-custom
  :group 'etaf)

(defcustom etaf-theme-appearance 'auto
  "Light/dark appearance policy for `etaf-theme-family'.
`auto' matches whether the active surface or Emacs frame is light or dark;
`light' and `dark' pin the active family's light or dark sub-palette."
  :type '(choice (const :tag "Auto (match host or Emacs light/dark)" auto)
                 (const :tag "Always Light" light)
                 (const :tag "Always Dark" dark))
  :set #'etaf-dual-theme--set-appearance-custom
  :group 'etaf)

(defcustom etaf-custom-themes nil
  "Alist of user-defined (or overridden) Light/Dark dual-theme families.
Each element has the form:
  `(FAMILY-SYMBOL
    :label \"Display Name\"
    :light (:bg \"#RRGGBB\" :fg \"#RRGGBB\" :accent \"#RRGGBB\" ...)
    :dark  (:bg \"#RRGGBB\" :fg \"#RRGGBB\" :accent \"#RRGGBB\" ...))'

Only `:bg', `:fg' and `:accent' are needed per mode; omitted surfaces, text
tiers, borders, status colors, jewel roles and heatmap steps are derived
automatically with WCAG AA contrast guarantees."
  :type '(alist :key-type symbol :value-type plist)
  :set #'etaf-dual-theme--set-custom-themes
  :group 'etaf)

(put 'etaf-theme-family 'custom-set #'etaf-dual-theme--set-family-custom)
(put 'etaf-theme-appearance 'custom-set #'etaf-dual-theme--set-appearance-custom)
(put 'etaf-custom-themes 'custom-set #'etaf-dual-theme--set-custom-themes)
(etaf-dual-theme--emit-ref
 etaf-dual-theme--family-ref
 (etaf-dual-theme--normalize-family etaf-theme-family))
(etaf-dual-theme--emit-ref
 etaf-dual-theme--appearance-ref
 (if (memq etaf-theme-appearance '(auto light dark))
     etaf-theme-appearance
   'auto))
(etaf-dual-theme--ensure-watcher 'etaf-theme-family)
(etaf-dual-theme--ensure-watcher 'etaf-theme-appearance)
(etaf-dual-theme--ensure-watcher 'etaf-custom-themes)

(defun etaf-dual-theme--known-family-p (sym)
  "Return non-nil when SYM names `native' or a registered theme family."
  (and (symbolp sym)
       (or (eq sym 'native)
           (assq sym etaf-custom-themes)
           (assq sym etaf-dual-theme--builtin-specs))))

;;;###autoload
(defun etaf-theme-families ()
  "Return ordered alist of all available dual-theme families and metadata.
Each item is `(FAMILY . (:label S :light-label L :dark-label D :custom-p B))'.
User entries in `etaf-custom-themes' override built-in families of the
same symbol while appending new custom families before `native'."
  (etaf-value etaf-dual-theme--custom-epoch)
  (let ((out nil)
        (seen (make-hash-table :test #'eq)))
    (dolist (spec etaf-dual-theme--builtin-specs)
      (let* ((sym (car spec))
             (custom (cdr (assq sym etaf-custom-themes)))
             (merged (append custom (cdr spec))))
        (puthash sym t seen)
        (push (cons sym
                    (list :label (or (plist-get merged :label) (symbol-name sym))
                          :light-label (or (plist-get merged :light-label) "Light")
                          :dark-label (or (plist-get merged :dark-label) "Dark")
                          :custom-p (not (null custom))))
              out)))
    (dolist (entry etaf-custom-themes)
      (let ((sym (car-safe entry))
            (pl (cdr-safe entry)))
        (when (and (symbolp sym) (not (eq sym 'native)) (not (gethash sym seen)))
          (puthash sym t seen)
          (push (cons sym
                      (list :label (or (plist-get pl :label) (symbol-name sym))
                            :light-label (or (plist-get pl :light-label) "Light")
                            :dark-label (or (plist-get pl :dark-label) "Dark")
                            :custom-p t))
                out))))
    (push (cons 'native
                (list :label "Emacs Native Theme"
                      :light-label "Native"
                      :dark-label "Native"
                      :custom-p nil))
          out)
    (nreverse out)))

(defun etaf-dual-theme--validate-mode-seeds (family mode seeds)
  "Validate SEEDS plist for FAMILY's MODE (`:light' or `:dark')."
  (when seeds
    (unless (and (listp seeds) (zerop (% (length seeds) 2)))
      (signal 'wrong-type-argument (list 'plistp seeds)))
    (let ((tail seeds))
      (while tail
        (let ((k (pop tail))
              (v (pop tail)))
          (unless (keywordp k)
            (signal 'wrong-type-argument (list 'keywordp k)))
          (cond
           ((memq k '(:bg :fg :accent :sidebar :violet :violet-soft
                      :surface-1 :surface-2 :surface-3 :sunken
                      :ink-2 :ink-3 :border :border-subtle :border-strong
                      :select :hover :track :accent-fg :accent-soft
                      :ok :ok-soft :warn :warn-soft :danger :danger-soft
                      :info :info-soft :important :important-soft))
            (unless (and (stringp v) (etaf-host-theme--hex v))
              (error "Invalid color %S for %s in theme `%s' (%s)"
                     v k family mode)))
           ((stringp v)
            (unless (etaf-host-theme--hex v)
              (error "Invalid domain color %S for %s in theme `%s' (%s)"
                     v k family mode)))))))))

;;;###autoload
(defun etaf-register-theme (family &rest spec)
  "Register or update dual-theme FAMILY with plist SPEC.
SPEC accepts `:label', `:light' and `:dark'.  Returns FAMILY and triggers
live reactive repaint across open ETAF views."
  (unless (and (symbolp family) (not (null family)) (not (eq family 'native)))
    (signal 'wrong-type-argument (list 'symbolp family)))
  (etaf-dual-theme--validate-mode-seeds family :light (plist-get spec :light))
  (etaf-dual-theme--validate-mode-seeds family :dark (plist-get spec :dark))
  (let ((etaf-dual-theme--in-setter t)
        (existing (assq family etaf-custom-themes)))
    (if existing
        (setcdr existing spec)
      (setq etaf-custom-themes
            (append etaf-custom-themes (list (cons family spec))))))
  (etaf-dual-theme--invalidate)
  family)

;;;###autoload
(defun etaf-dual-theme-set (&rest args)
  "Update `:family' and/or `:appearance' in a single reactive batch.
Returns `(FAMILY . APPEARANCE)'."
  (let ((has-fam (plist-member args :family))
        (fam (plist-get args :family))
        (has-app (plist-member args :appearance))
        (app (plist-get args :appearance)))
    (when (and has-app (not (memq app '(auto light dark))))
      (signal 'wrong-type-argument (list '(member auto light dark) app)))
    (when (and has-fam (not (symbolp fam)))
      (signal 'wrong-type-argument (list 'symbolp fam)))
    (etaf-batch
     (when has-fam
       (etaf-dual-theme--set-family-custom 'etaf-theme-family fam))
     (when has-app
       (etaf-dual-theme--set-appearance-custom 'etaf-theme-appearance app)))
    (cons etaf-theme-family etaf-theme-appearance)))

;;;; Automatic per-application theme provisioning

(defconst etaf-dual-theme--app-custom-type
  '(choice (const :tag "Inherit global etaf-theme-family" inherit)
           (const :tag "Auto (match host or Emacs light/dark)" auto)
           (const :tag "Always Light" light)
           (const :tag "Always Dark" dark)
           (const :tag "Sepia (Warm Paper Light)" sepia)
           (const :tag "Linear (Porcelain / Graphite)" linear)
           (const :tag "Paper (Warm Paper / Espresso)" paper)
           (const :tag "GitHub Primer (Daylight / Dimmed)" github)
           (const :tag "Catppuccin (Latte / Mocha)" catppuccin)
           (const :tag "Rosé Pine (Dawn / Moon)" rose-pine)
           (const :tag "Everforest (Meadow / Forest)" everforest)
           (const :tag "Nord (Snow Storm / Polar Night)" nord)
           (const :tag "Tokyo Night (Day / Storm)" tokyo-night)
           (const :tag "Gruvbox Soft (Light / Dark)" gruvbox)
           (const :tag "Solarized Refined (Light / Dark)" solarized)
           (const :tag "Editorial Document (Page / Slate)" document)
           (const :tag "Bookshop Sand (Ivory / Onyx)" bookshop)
           (const :tag "Editorial Amber (Day / Night)" amber)
           (const :tag "Cinema Obsidian (Alabaster / Obsidian)" cinema)
           (const :tag "Emacs Native Theme" native)
           (symbol :tag "Registered / custom theme family symbol")
           (plist :tag "Explicit (:family FAMILY :appearance APPEARANCE)"
                  :options ((:family symbol)
                            (:appearance (choice (const auto)
                                                 (const light)
                                                 (const dark))))))
  "Unified Custom `:type' shared by every auto-generated `<app>-theme'.")

(defun etaf-dual-theme--set-app-var (symbol value)
  "Custom `:set' handler for per-application theme variable SYMBOL."
  (let ((etaf-dual-theme--in-setter t))
    (set-default symbol value)
    (when-let* ((app (gethash symbol etaf-dual-theme--var-to-app))
                (entry (gethash app etaf-dual-theme--app-registry))
                (ref (plist-get entry :ref)))
      (etaf-dual-theme--emit-ref ref value))))

(defun etaf-dual-theme--initialize-app-var (symbol exp)
  "Initialize per-app theme SYMBOL preserving pre-bound or saved values."
  (let ((val (cond
              ((get symbol 'saved-value)
               (eval (car (get symbol 'saved-value)) t))
              ((default-boundp symbol)
               (default-value symbol))
              (t
               (eval exp t)))))
    (etaf-dual-theme--set-app-var symbol val)))

;;;###autoload
(defun etaf-register-app-theme (app &rest props)
  "Provision or update unified per-app theme configuration for APP.
PROPS accepts `:default' (initial theme spec, default `inherit'), `:group'
(Custom group symbol, default APP), `:title' (display name), `:derive'
(`(lambda (palette) ...)' returning domain role plist) and `:variable'
(Custom variable symbol, default `<app>-theme').  Returns the variable."
  (unless (and (symbolp app) app (not (keywordp app)))
    (signal 'wrong-type-argument (list 'symbolp app)))
  (let* ((prev (gethash app etaf-dual-theme--app-registry))
         (var (or (plist-get props :variable)
                  (plist-get prev :variable)
                  (intern (format "%s-theme" app))))
         (has-def (plist-member props :default))
         (def-val (cond (has-def (plist-get props :default))
                        (prev (plist-get prev :default))
                        (t 'inherit)))
         (group (or (plist-get props :group)
                    (plist-get prev :group)
                    app))
         (title (or (plist-get props :title)
                    (plist-get prev :title)
                    (symbol-name app)))
         (derive (if (plist-member props :derive)
                     (plist-get props :derive)
                   (plist-get prev :derive)))
         (had-bound (default-boundp var))
         (user-prebound (if prev
                            (plist-get prev :user-prebound)
                          had-bound))
         (ref (or (plist-get prev :ref)
                  (etaf-ref (if had-bound (default-value var) def-val)
                            :name var)))
         (doc (or (plist-get props :doc)
                  (format "Theme configuration for `%s' (%s).
Set to `inherit' to follow `etaf-theme-family' and
`etaf-theme-appearance', a paired Light/Dark family symbol (`linear',
`paper', `github', `catppuccin', `rose-pine', `everforest', `nord',
`tokyo-night', `gruvbox', `solarized', `amber', `cinema', `document',
`bookshop', `native', or a registered/custom family in
`etaf-custom-themes'), `auto'/`light'/`dark'/`sepia', or a plist
`(:family FAMILY :appearance APPEARANCE)'."
                          app title))))
    (when (and derive (not (functionp derive)))
      (signal 'wrong-type-argument (list 'functionp derive)))
    (puthash var app etaf-dual-theme--var-to-app)
    (puthash app (list :app app
                       :variable var
                       :default def-val
                       :group group
                       :title title
                       :derive derive
                       :user-prebound user-prebound
                       :ref ref)
             etaf-dual-theme--app-registry)
    (unless (custom-variable-p var)
      (custom-declare-variable
       var (list 'quote def-val) doc
       :type etaf-dual-theme--app-custom-type
       :initialize #'etaf-dual-theme--initialize-app-var
       :set #'etaf-dual-theme--set-app-var
       :group group))
    ;; If a more specific `:default' arrived after an implicit `inherit'
    ;; registration and the user had not customized or set the variable,
    ;; upgrade its default value cleanly.
    (when (and has-def
               prev
               (eq (plist-get prev :default) 'inherit)
               (not (eq def-val 'inherit))
               (not user-prebound)
               (not (get var 'saved-value))
               (eq (default-value var) 'inherit))
      (put var 'standard-value (list (list 'quote def-val)))
      (etaf-dual-theme--set-app-var var def-val))
    (etaf-dual-theme--ensure-watcher var)
    (when (and prev (not (eq derive (plist-get prev :derive))))
      (etaf-dual-theme--invalidate))
    var))

(defun etaf-dual-theme--unquote-sym (form)
  "Extract bare symbol from quoted or unquoted FORM."
  (cond
   ((and (consp form) (eq (car form) 'quote) (symbolp (cadr form)))
    (cadr form))
   ((stringp form) (intern form))
   ((symbolp form) form)
   (t nil)))

(defun etaf-dual-theme--parse-define-args (raw-args)
  "Normalize positional and keyword RAW-ARGS of `etaf-define-app-theme'."
  (let ((args raw-args)
        (pos-default nil)
        (has-pos-default nil)
        (pos-doc nil))
    (when (and args (not (keywordp (car args))))
      (setq pos-default (pop args)
            has-pos-default t)
      (when (and args (stringp (car args)))
        (setq pos-doc (pop args))))
    (let ((reg-props nil)
          (extras nil))
      (while args
        (let ((k (pop args))
              (v (pop args)))
          (if (memq k '(:generate-helpers :prefix :family-spec
                        :token-overrides :error-symbol :mode-var))
              (setq extras (plist-put extras k v))
            (push k reg-props)
            (push v reg-props))))
      (setq reg-props (nreverse reg-props))
      (when (and has-pos-default (not (plist-member reg-props :default)))
        (setq reg-props (append (list :default pos-default) reg-props)))
      (when (and pos-doc (not (plist-member reg-props :doc)))
        (setq reg-props (append (list :doc pos-doc) reg-props)))
      (cons reg-props extras))))

(defun etaf-dual-theme--register-family-spec (app default-val spec)
  "Register custom dual-theme SPEC for APP / DEFAULT-VAL unless already present."
  (when (and (listp spec) spec)
    (let* ((explicit-id (or (plist-get spec :id) (plist-get spec :family)))
           (fam (cond
                 ((and explicit-id (symbolp explicit-id)) explicit-id)
                 ((and (symbolp default-val)
                       default-val
                       (not (memq default-val
                                  '(inherit auto light dark sepia native))))
                  default-val)
                 (t app)))
           (clean (let (out (tail spec))
                    (while tail
                      (let ((k (pop tail)) (v (pop tail)))
                        (unless (memq k '(:id :family))
                          (push k out)
                          (push v out))))
                    (nreverse out))))
      (unless (assq fam etaf-custom-themes)
        (apply #'etaf-register-theme fam clean)))))

(defun etaf-dual-theme--resolve-helper-mode (mode mode-var theme-var)
  "Resolve effective appearance symbol from MODE, MODE-VAR and THEME-VAR."
  (let* ((mv (and mode-var (boundp mode-var)
                  (let ((v (symbol-value mode-var)))
                    (if (or (etaf-ref-p v) (etaf-computed-p v))
                        (etaf-value v)
                      v))))
         (tv (and theme-var (boundp theme-var) (symbol-value theme-var)))
         (req (or mode
                  (and (memq mv '(dark light auto)) mv)
                  (and (memq tv '(dark light)) tv))))
    (and (memq req '(dark light)) req)))

(defun etaf-dual-theme--build-helper-forms (sym var extras)
  "Generate optional `<prefix>-palette/color/theme-defaults/theme' forms."
  (let* ((raw-pfx (plist-get extras :prefix))
         (gen (or (plist-get extras :generate-helpers) raw-pfx))
         (pfx (or (etaf-dual-theme--unquote-sym raw-pfx) sym))
         (ov-form (plist-get extras :token-overrides))
         (err-sym (etaf-dual-theme--unquote-sym
                   (plist-get extras :error-symbol)))
         (mode-var (etaf-dual-theme--unquote-sym
                    (plist-get extras :mode-var))))
    (when (and gen pfx)
      (let ((pal-fn (intern (format "%s-palette" pfx)))
            (col-fn (intern (format "%s-color" pfx)))
            (def-fn (intern (format "%s-theme-defaults" pfx)))
            (thm-fn (intern (format "%s-theme" pfx)))
            (tok-name (intern (format "%s-theme-tokens" pfx))))
        `((defun ,pal-fn (&optional mode frame)
            ,(format "Return resolved dual-theme palette for `%s'." sym)
            (etaf-dual-theme-palette
             :app ',sym
             :appearance (etaf-dual-theme--resolve-helper-mode
                          mode ',mode-var ',var)
             :frame frame))
          (defun ,col-fn (key &optional mode)
            ,(format "Return `#RRGGBB' color KEY from `%s'." pal-fn)
            (let* ((kw (if (keywordp key)
                           key
                         (and (symbolp key)
                              (intern (concat ":" (symbol-name key))))))
                   (val (and kw (plist-get (,pal-fn mode) kw))))
              (or val
                  ,(if err-sym
                       `(signal ',err-sym
                                (list (format "Unknown %s color: %S" ',pfx key)))
                     `(error "Unknown %s color: %S" ',pfx key)))))
          (defun ,def-fn (&optional mode frame)
            ,(format "Return complete ETAF Theme token plist for `%s'." sym)
            (let* ((p (,pal-fn mode frame))
                   (ov ,ov-form)
                   (resolved-ov (if (functionp ov) (funcall ov p) ov)))
              (etaf-host-theme-tokens :palette p :overrides resolved-ov)))
          (defun ,thm-fn (&optional mode-ref)
            ,(format "Return reactive `etaf-computed' Theme tokens for `%s'." sym)
            (let ((eff-ref
                   (or mode-ref
                       (and ',mode-var (boundp ',mode-var)
                            (let ((v (symbol-value ',mode-var)))
                              (and (or (etaf-ref-p v) (etaf-computed-p v))
                                   v))))))
              (etaf-dual-theme-ref
               :app ',sym
               :appearance-ref eff-ref
               :overrides ,ov-form
               :name ',tok-name))))))))

;;;###autoload
(defmacro etaf-define-app-theme (app &rest props)
  "Declare and register unified per-application `<app>-theme' for APP.
Supports both `(etaf-define-app-theme APP :default FAMILY ...)' and positional
`(etaf-define-app-theme APP DEFAULT-FAMILY &optional DOCSTRING &rest PROPS)'.
Optional helper-generation keywords:
  `:family-spec'      Theme family plist registered via `etaf-register-theme'.
  `:generate-helpers' Non-nil to define `<prefix>-palette', `<prefix>-color',
                      `<prefix>-theme-defaults', and `<prefix>-theme'.
  `:prefix'           Symbol prefix for generated helpers (implies generation).
  `:token-overrides'  Plist or `(lambda (palette) ...)' for `-theme-defaults'.
  `:error-symbol'     Condition symbol signaled by `<prefix>-color' on miss.
  `:mode-var'         Optional variable or ref supplying default appearance."
  (declare (indent 1))
  (pcase-let* ((sym (etaf-dual-theme--unquote-sym app))
               (`(,reg-props . ,extras)
                (etaf-dual-theme--parse-define-args props))
               (var (or (etaf-dual-theme--unquote-sym
                         (plist-get reg-props :variable))
                        (intern (format "%s-theme" sym))))
               (fam-spec (plist-get extras :family-spec))
               (def-form (plist-get reg-props :default))
               (helpers (etaf-dual-theme--build-helper-forms sym var extras)))
    `(progn
       (defvar ,var)
       (etaf-register-app-theme ',sym ,@reg-props)
       ,@(when fam-spec
           `((let ((spec ,fam-spec)
                   (def-val ,def-form))
               (when (and (listp spec) spec)
                 (let* ((explicit-id (or (plist-get spec :id)
                                         (plist-get spec :family)))
                        (fam (cond
                              ((and explicit-id (symbolp explicit-id))
                               explicit-id)
                              ((and (symbolp def-val)
                                    def-val
                                    (not (memq def-val
                                               '(inherit auto light dark
                                                 sepia native))))
                               def-val)
                              (t ',sym)))
                        (clean (let (out (tail spec))
                                 (while tail
                                   (let ((k (pop tail)) (v (pop tail)))
                                     (unless (memq k '(:id :family))
                                       (push k out)
                                       (push v out))))
                                 (nreverse out))))
                   (unless (memq fam (etaf-theme-families))
                     (apply #'etaf-register-theme fam clean)))))))
       ,@helpers)))

;;;###autoload
(defun etaf-app-theme-variable (app)
  "Return the Custom theme variable symbol for APP, registering it if needed."
  (let ((entry (gethash app etaf-dual-theme--app-registry)))
    (if entry
        (plist-get entry :variable)
      (etaf-register-app-theme app))))

(defun etaf-dual-theme--apply-spec (spec base-fam base-app)
  "Overlay theme SPEC onto `(BASE-FAM . BASE-APP)'."
  (cond
   ((or (null spec) (eq spec 'inherit))
    (cons 'inherit 'inherit))
   ((eq spec 'sepia)
    (cons 'paper 'light))
   ((memq spec '(auto light dark))
    (cons base-fam spec))
   ((memq spec '(warm-light))
    (cons 'paper 'light))
   ((memq spec '(warm-dark))
    (cons 'paper 'dark))
   ((symbolp spec)
    (cons spec base-app))
   ((and (listp spec) (zerop (% (length spec) 2)))
    (let ((f (plist-get spec :family))
          (a (plist-get spec :appearance)))
      (cons (or f base-fam) (or a base-app))))
   (t
    (cons base-fam base-app))))

;;;###autoload
(defun etaf-app-theme-spec (app &optional override)
  "Resolve `(FAMILY . APPEARANCE)' for APP and optional runtime OVERRIDE."
  (etaf-value etaf-dual-theme--family-ref)
  (etaf-value etaf-dual-theme--appearance-ref)
  (let* ((entry (and app (or (gethash app etaf-dual-theme--app-registry)
                             (progn
                               (etaf-register-app-theme app)
                               (gethash app etaf-dual-theme--app-registry)))))
         (ref (and entry (plist-get entry :ref)))
         (var (and entry (plist-get entry :variable)))
         (def-spec (if entry (plist-get entry :default) 'inherit)))
    (when ref (etaf-value ref))
    (pcase-let* ((`(,def-fam . ,def-app)
                  (etaf-dual-theme--apply-spec def-spec 'inherit 'inherit))
                 (val (if (and var (boundp var)) (symbol-value var) def-spec))
                 (`(,var-fam . ,var-app)
                  (if (or (null val) (eq val 'inherit))
                      (cons 'inherit 'inherit)
                    (etaf-dual-theme--apply-spec val def-fam 'inherit)))
                 (`(,ov-fam . ,ov-app)
                  (if (or (null override) (eq override 'inherit))
                      (cons var-fam var-app)
                    (etaf-dual-theme--apply-spec
                     override
                     (if (eq var-fam 'inherit) def-fam var-fam)
                     (if (eq var-app 'inherit) def-app var-app))))
                 (final-fam (if (or (null ov-fam) (eq ov-fam 'inherit))
                                etaf-theme-family
                              ov-fam))
                 (final-app (if (or (null ov-app) (eq ov-app 'inherit))
                                etaf-theme-appearance
                              ov-app)))
      (cons final-fam final-app))))

;;;###autoload
(defun etaf-set-app-theme (app value)
  "Set APP's `<app>-theme' option to VALUE and repaint live views."
  (let ((var (etaf-app-theme-variable app)))
    (etaf-dual-theme--set-app-var var value)
    value))

(defun etaf-dual-theme--on-app-register (id manifest)
  "Hook function provisioning `<id>-theme' when MANIFEST declares `:theme'."
  (when-let* ((th (plist-get manifest :theme)))
    (let ((title (plist-get manifest :title)))
      (cond
       ((and (listp th) (keywordp (car th)))
        (if (or (plist-member th :family) (plist-member th :appearance))
            (etaf-register-app-theme id :title title :default th)
          (apply #'etaf-register-app-theme id :title title th)))
       ((symbolp th)
        (etaf-register-app-theme id :title title :default th))))))

(add-hook 'etaf-app-register-functions #'etaf-dual-theme--on-app-register)
(when (and (fboundp 'etaf-app-list) (not (autoloadp (symbol-function 'etaf-app-list))))
  (dolist (manifest (etaf-app-list))
    (when-let* ((id (plist-get manifest :id)))
      (etaf-dual-theme--on-app-register id manifest))))

;;;; Palette construction and two-tier derivation

(defun etaf-dual-theme--enrich (p family appearance &optional sidebar violet violet-soft)
  "Enrich host palette P with `:sidebar', `:violet' and heatmap steps."
  (let* ((bg (plist-get p :surface-0))
         (ink (plist-get p :ink-1))
         (ok (plist-get p :ok))
         (dark-p (plist-get p :dark-p))
         (sb (or sidebar
                 (plist-get p :sunken)
                 (if dark-p
                     (etaf-color-mix bg "#000000" 0.22)
                   (etaf-color-mix bg ink 0.04))))
         (raw-vio (or violet (plist-get p :important) (plist-get p :accent)))
         (vio (etaf-color-legible raw-vio bg 4.5))
         (vsoft (or violet-soft
                    (etaf-color-mix bg vio (if dark-p 0.22 0.12))))
         (ink2 (etaf-color-legible (plist-get p :ink-2) bg 5.2))
         (ink3 (etaf-color-legible (plist-get p :ink-3) bg 4.5)))
    (append
     (list :family family
           :appearance appearance
           :effective-mode (if dark-p 'dark 'light)
           :sidebar sb
           :violet vio
           :violet-soft vsoft
           :ink-2 ink2
           :muted ink2
           :ink-3 ink3
           :dim ink3
           :faint ink3
           :bar-track (etaf-color-mix bg ink (if dark-p 0.16 0.13))
           :heat-empty (etaf-color-mix bg ink (if dark-p 0.06 0.05))
           :heat0 (etaf-color-mix bg ink (if dark-p 0.16 0.12))
           :heat0-sel (etaf-color-mix (plist-get p :select) ink (if dark-p 0.24 0.20))
           :heat1 (etaf-color-mix bg ok (if dark-p 0.34 0.28))
           :heat2 (etaf-color-mix bg ok (if dark-p 0.64 0.56))
           :heat3 ok)
     p)))

(defun etaf-dual-theme--build-mode (family mode seeds)
  "Build `(EXTRA-KVS . ENRICHED-PALETTE)' for FAMILY and MODE from SEEDS."
  (let ((host-opts nil)
        (extra-kvs nil)
        (sidebar nil)
        (violet nil)
        (violet-soft nil)
        (tail seeds))
    (while tail
      (let ((k (pop tail))
            (v (pop tail)))
        (cond
         ((eq k :sidebar) (setq sidebar (etaf-host-theme--hex v)))
         ((eq k :violet) (setq violet (etaf-host-theme--hex v)))
         ((eq k :violet-soft) (setq violet-soft (etaf-host-theme--hex v)))
         ((memq k etaf-host-theme--palette-options)
          (push k host-opts)
          (push v host-opts))
         (t
          (push k extra-kvs)
          (push v extra-kvs)))))
    (let* ((full-curated-p (and (plist-get seeds :surface-1)
                                (plist-get seeds :ink-2)
                                (plist-get seeds :ink-3)))
           (p (apply #'etaf-host-theme-palette
                     :mode mode
                     :curated full-curated-p
                     :aliases t
                     (nreverse host-opts))))
      (cons (nreverse extra-kvs)
            (etaf-dual-theme--enrich
             p family mode sidebar violet violet-soft)))))

(defun etaf-dual-theme--family-spec (family)
  "Return merged `(:light ... :dark ...)' plist for FAMILY."
  (let* ((custom (cdr (assq family etaf-custom-themes)))
         (builtin (cdr (assq family etaf-dual-theme--builtin-specs)))
         (fallback (cdr (assq 'paper etaf-dual-theme--builtin-specs))))
    (cond
     ((and custom builtin)
      (list :label (or (plist-get custom :label) (plist-get builtin :label))
            :light (or (plist-get custom :light) (plist-get builtin :light))
            :dark (or (plist-get custom :dark) (plist-get builtin :dark))))
     (custom
      (list :label (or (plist-get custom :label) (symbol-name family))
            :light (or (plist-get custom :light) (plist-get fallback :light))
            :dark (or (plist-get custom :dark) (plist-get fallback :dark))))
     (builtin builtin)
     (t fallback))))

(defun etaf-dual-theme--auto-mode (&optional frame)
  "Resolve `auto' appearance from host `etaf-appearance-provide' or FRAME."
  (let ((injected (etaf-inject 'appearance nil)))
    (cond
     ((or (etaf-ref-p injected) (etaf-computed-p injected))
      (let ((resolved (etaf-value injected)))
        (if (memq resolved '(light dark))
            resolved
          (if (plist-get (etaf-host-theme-palette :mode 'auto :frame frame)
                         :dark-p)
              'dark
            'light))))
     ((memq injected '(light dark))
      injected)
     (t
      (if (plist-get (etaf-host-theme-palette :mode 'auto :frame frame)
                     :dark-p)
          'dark
        'light)))))

;;;###autoload
(defun etaf-dual-theme-palette (&rest options)
  "Return the resolved dual-theme semantic palette plist.
OPTIONS accepts `:app' (registered app symbol resolving `<app>-theme' and
registered `:derive'), `:family' (symbol or `inherit'), `:appearance'
(`auto', `light', `dark', `sepia' or `inherit'), `:derive'
(`(lambda (palette) ...)' returning domain role plist), `:frame' and `:extras'."
  (etaf-value etaf-dual-theme--family-ref)
  (etaf-value etaf-dual-theme--appearance-ref)
  (etaf-value etaf-dual-theme--custom-epoch)
  (let* ((app (plist-get options :app))
         (raw-fam (plist-get options :family))
         (raw-app (plist-get options :appearance))
         (override (cond
                    ((and raw-fam (not (eq raw-fam 'inherit))
                          raw-app (not (eq raw-app 'inherit)))
                     (list :family raw-fam :appearance raw-app))
                    ((and raw-fam (not (eq raw-fam 'inherit))) raw-fam)
                    ((and raw-app (not (eq raw-app 'inherit))) raw-app)
                    (t nil)))
         (pair (if app
                   (etaf-app-theme-spec app override)
                 (etaf-dual-theme--apply-spec
                  override etaf-theme-family etaf-theme-appearance)))
         (family (let ((f (car pair)))
                   (if (or (null f) (eq f 'inherit)) etaf-theme-family f)))
         (appearance (let ((a (cdr pair)))
                       (if (or (null a) (eq a 'inherit))
                           etaf-theme-appearance
                         a)))
         (derive-fn (or (plist-get options :derive)
                        (and app
                             (plist-get (gethash app etaf-dual-theme--app-registry)
                                        :derive))))
         (frame (plist-get options :frame))
         (extras (plist-get options :extras))
         (mode (pcase appearance
                 ('light 'light)
                 ('dark 'dark)
                 ('sepia 'light)
                 (_ (etaf-dual-theme--auto-mode frame)))))
    (let ((resolved
           (if (eq family 'native)
               (let* ((p (etaf-host-theme-palette
                          :mode (if (eq appearance 'auto) mode appearance)
                          :frame frame :aliases t))
                      (enriched
                       (if (eq p (car-safe etaf-dual-theme--native-cache))
                           (cdr etaf-dual-theme--native-cache)
                         (let ((e (etaf-dual-theme--enrich p 'native appearance)))
                           (setq etaf-dual-theme--native-cache (cons p e))
                           e))))
                 (if derive-fn
                     (append (funcall derive-fn enriched) enriched)
                   enriched))
             (let* ((eff-fam (if (etaf-dual-theme--known-family-p family)
                                 family
                               'paper))
                    (full-key (list eff-fam mode
                                    etaf-dual-theme--custom-counter
                                    derive-fn)))
               (or (gethash full-key etaf-dual-theme--cache)
                   (let* ((mkey (list eff-fam mode
                                      etaf-dual-theme--custom-counter))
                          (pair-cell
                           (or (gethash mkey etaf-dual-theme--mode-cache)
                               (let* ((spec (etaf-dual-theme--family-spec eff-fam))
                                      (seeds (plist-get spec
                                                        (if (eq mode 'dark)
                                                            :dark
                                                          :light))))
                                 (puthash mkey
                                          (etaf-dual-theme--build-mode
                                           eff-fam mode seeds)
                                          etaf-dual-theme--mode-cache))))
                          (seed-extras (car pair-cell))
                          (core-pal (cdr pair-cell))
                          (seed-pal (if seed-extras
                                        (append seed-extras core-pal)
                                      core-pal))
                          (out (if derive-fn
                                   (append seed-extras
                                           (funcall derive-fn seed-pal)
                                           core-pal)
                                 seed-pal)))
                     (puthash full-key out etaf-dual-theme--cache)))))))
      (if extras (append extras resolved) resolved))))

;;;###autoload
(defun etaf-dual-theme-ref (&rest options)
  "Return a reactive `etaf-computed' of tokens from `etaf-dual-theme-palette'.
Accepts `:app', `:derive', `:family-ref', `:appearance-ref', `:family',
`:appearance', `:frame', `:overrides', `:transform' and `:name'."
  (let* ((app-id (plist-get options :app))
         (derive (plist-get options :derive))
         (fam-ref (plist-get options :family-ref))
         (app-ref (plist-get options :appearance-ref))
         (fam-const (plist-get options :family))
         (app-const (plist-get options :appearance))
         (frame (plist-get options :frame))
         (overrides (plist-get options :overrides))
         (transform (plist-get options :transform))
         (name (or (plist-get options :name)
                   (and app-id (intern (format "%s-theme-tokens" app-id)))
                   'etaf-ui-dual-theme)))
    (when (and transform (not (functionp transform)))
      (signal 'wrong-type-argument (list 'functionp transform)))
    (etaf-computed
     (lambda ()
       (let* ((fam (if fam-ref (etaf-value fam-ref) fam-const))
              (app (if app-ref (etaf-value app-ref) app-const))
              (pal (etaf-dual-theme-palette
                    :app app-id :derive derive
                    :family fam :appearance app :frame frame))
              (ov (if (functionp overrides) (funcall overrides pal) overrides))
              (tokens (etaf-host-theme-tokens :palette pal :overrides ov)))
         (if transform
             (funcall transform pal tokens)
           tokens)))
     :test #'equal
     :name name)))

;;;###autoload
(defun etaf-select-theme (&optional app)
  "Interactively switch global or per-application paired Light/Dark theme.
Inside an open ETAF application buffer, detects APP via `etaf-app-id' so
you can switch either `<app>-theme' (including `inherit') or global
`etaf-theme-family' and `etaf-theme-appearance'."
  (interactive)
  (let* ((target-app (or app
                         (and (fboundp 'etaf-app-id) (etaf-app-id))
                         (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                           (plist-get (etaf-runtime-meta rt) :app))))
         (fams (etaf-theme-families))
         (choices nil))
    (when target-app
      (let* ((var (etaf-app-theme-variable target-app))
             (cur (and (boundp var) (symbol-value var))))
        (push (cons (format "App (%s): Inherit Global Theme%s"
                            target-app (if (eq cur 'inherit) " *" ""))
                    (list :scope 'app :app target-app :value 'inherit))
              choices)
        (dolist (entry fams)
          (let* ((sym (car entry))
                 (lbl (plist-get (cdr entry) :label))
                 (mark (if (or (eq cur sym)
                               (and (listp cur) (eq (plist-get cur :family) sym)))
                           " *" "")))
            (push (cons (format "App (%s): %s%s" target-app lbl mark)
                        (list :scope 'app :app target-app :value sym))
                  choices)))
        (dolist (ap '((auto . "Auto (match host/frame)")
                      (light . "Always Light")
                      (dark . "Always Dark")))
          (push (cons (format "App (%s) Appearance: %s" target-app (cdr ap))
                      (list :scope 'app-appearance :app target-app :value (car ap)))
                choices))))
    (dolist (entry fams)
      (let* ((sym (car entry))
             (lbl (plist-get (cdr entry) :label))
             (tag (if (plist-get (cdr entry) :custom-p) " [custom]" ""))
             (mark (if (eq sym etaf-theme-family) " *" "")))
        (push (cons (format "Global Theme: %s%s%s" lbl tag mark)
                    (list :scope 'global-family :value sym))
              choices)))
    (dolist (ap '((auto . "Auto (match Emacs light/dark)")
                  (light . "Always Light")
                  (dark . "Always Dark")))
      (let ((mark (if (eq (car ap) etaf-theme-appearance) " *" "")))
        (push (cons (format "Global Appearance: %s%s" (cdr ap) mark)
                    (list :scope 'global-appearance :value (car ap)))
              choices)))
    (setq choices (nreverse choices))
    (let* ((prompt (if target-app
                       (pcase-let ((`(,f . ,a) (etaf-app-theme-spec target-app)))
                         (format "Theme [%s: %s/%s | global: %s/%s]: "
                                 target-app f a
                                 etaf-theme-family etaf-theme-appearance))
                     (format "Global Theme [%s/%s]: "
                             etaf-theme-family etaf-theme-appearance)))
           (picked (completing-read prompt (mapcar #'car choices) nil t))
           (action (cdr (assoc picked choices))))
      (pcase (plist-get action :scope)
        ('app
         (etaf-set-app-theme (plist-get action :app) (plist-get action :value)))
        ('app-appearance
         (let* ((a (plist-get action :app))
                (cur-fam (car (etaf-app-theme-spec a))))
           (etaf-set-app-theme
            a (list :family cur-fam :appearance (plist-get action :value)))))
        ('global-family
         (etaf-dual-theme-set :family (plist-get action :value)))
        ('global-appearance
         (etaf-dual-theme-set :appearance (plist-get action :value)))))))

(provide 'etaf-dual-theme)
;;; etaf-dual-theme.el ends here
