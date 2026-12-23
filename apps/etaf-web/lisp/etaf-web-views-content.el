;;; etaf-web-views-content.el --- Theme palettes, plain input & embedded Markdown views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Theme palette derivation, shared flat text input view, embedded Markdown
;; container normalization/rendering, and cell metric helpers for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'image)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md)
(require 'etaf-web-cache)

(declare-function image-size "image.c" (spec &optional pixels frame))

;;; ---------------------------------------------------------------------------
;;; Theme palette (derives from active Emacs theme in `auto' mode)
;;; ---------------------------------------------------------------------------

(defun etaf-web--blend-color (fg bg ratio)
  "Return hex color blending FG toward BG by RATIO (0.0 = BG, 1.0 = FG)."
  (let ((c1 (and (stringp fg) (color-name-to-rgb fg)))
        (c2 (and (stringp bg) (color-name-to-rgb bg))))
    (if (and c1 c2)
        (apply #'color-rgb-to-hex
               (append (cl-mapcar (lambda (a b) (+ (* ratio a) (* (- 1.0 ratio) b)))
                                  c1 c2)
                       '(2)))
      fg)))

(defun etaf-web--hex-color (color)
  "Convert COLOR (hex or Emacs named color) to `#RRGGBB', or return COLOR."
  (if (and (stringp color)
           (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" color))
      color
    (let ((rgb (and (stringp color) (color-name-to-rgb color))))
      (if rgb
          (apply #'color-rgb-to-hex (append rgb '(2)))
        color))))

(defun etaf-web--face-color (face attr fallback)
  "Return valid `#RRGGBB' color for FACE ATTR on the selected frame, or FALLBACK."
  (let ((val (ignore-errors (face-attribute face attr nil 'default))))
    (if (and (stringp val)
             (not (string-empty-p val))
             (not (string-prefix-p "unspecified" val)))
        (etaf-web--hex-color val)
      fallback)))

(etaf-ui-define-app-theme etaf-web
  :default 'auto
  :group 'etaf-web
  :title "网页阅读")

(defun etaf-web--dual-to-web-palette (p)
  "Convert `etaf-ui-dual-theme-palette' P into `etaf-web' role plist."
  (list :bg (plist-get p :surface-0)
        :fg (plist-get p :ink-1)
        :panel (plist-get p :surface-0)
        :track (plist-get p :surface-2)
        :border (plist-get p :border)
        :muted (plist-get p :ink-2)
        :dim (plist-get p :ink-3)
        :accent (plist-get p :accent)
        :accent-fg (plist-get p :accent-fg)
        :accent-soft (plist-get p :accent-soft)
        :success (plist-get p :ok)
        :success-bg (plist-get p :ok-soft)
        :success-border (plist-get p :ok-border)
        :warning (plist-get p :warn)
        :warning-bg (plist-get p :warn-soft)
        :warning-border (plist-get p :warn-border)
        :danger (plist-get p :danger)
        :danger-bg (plist-get p :danger-soft)
        :danger-border (plist-get p :danger-border)
        :info (plist-get p :info)
        :info-bg (plist-get p :info-soft)
        :info-border (plist-get p :info-border)))

(defun etaf-web--palette (mode)
  "Return semantic color plist for theme MODE (`auto', `dark', `light', `sepia')."
  (let* ((dark-p (eq (etaf-appearance) 'dark))
         (app-val (and (boundp 'etaf-web-theme) etaf-web-theme))
         (custom-fam-p (and app-val
                            (not (memq app-val '(auto dark light sepia native))))))
    (pcase mode
      ((and (or 'light 'dark) (guard custom-fam-p))
       (etaf-web--dual-to-web-palette
        (etaf-ui-dual-theme-palette :app 'etaf-web :appearance mode)))
      ('light
       (etaf-web--dual-to-web-palette
        (etaf-ui-dual-theme-palette :family 'document :appearance 'light)))
      ('sepia
       '(:bg "#f5ecd9" :fg "#3b3024" :panel "#f5ecd9" :track "#e9dcc2"
         :border "#d8c9ab" :muted "#7a6a53" :dim "#9a8a72"
         :accent "#b3541e" :accent-fg "#ffffff" :accent-soft "#efddc4"
         :success "#3f6212" :success-bg "#e2ecd0" :success-border "#a3be7c"
         :warning "#92400e" :warning-bg "#f7e6c4" :warning-border "#c99a5b"
         :danger "#9f1239" :danger-bg "#f5d6cf" :danger-border "#9f1239"
         :info "#b3541e" :info-bg "#efddc4" :info-border "#d49c74"))
      ('dark
       (etaf-web--dual-to-web-palette
        (etaf-ui-dual-theme-palette :family 'document :appearance 'dark)))
      ((guard custom-fam-p)
       (etaf-web--dual-to-web-palette
        (etaf-ui-dual-theme-palette :app 'etaf-web)))
      (_
       (let* ((bg (etaf-web--face-color 'default :background
                                        (if dark-p "#232b30" "#ffffff")))
              (fg (etaf-web--face-color 'default :foreground
                                        (if dark-p "#dcdfe4" "#1f2328")))
              (muted (etaf-web--face-color 'shadow :foreground
                                           (if dark-p "#8b99a4" "#59636e")))
              (border (etaf-web--blend-color fg bg 0.22))
              (raw-accent (etaf-web--face-color 'link :foreground
                                                (if dark-p "#61afef" "#0969da")))
              (accent (if (equal (downcase raw-accent) (downcase fg))
                          (etaf-web--face-color 'font-lock-function-name-face :foreground
                                                (if dark-p "#61afef" "#0969da"))
                        raw-accent))
              (danger (etaf-web--face-color 'error :foreground
                                            (if dark-p "#e06c75" "#d1242f")))
              (success (etaf-web--face-color 'success :foreground
                                             (if dark-p "#98c379" "#1a7f37")))
              (warning (etaf-web--face-color 'warning :foreground
                                             (if dark-p "#e5c07b" "#9a6700")))
              (track (etaf-web--face-color 'hl-line :background
                                           (if dark-p "#313b42" "#eef1f4")))
              (soft (etaf-web--face-color 'region :background
                                          (if dark-p "#2b3842" "#ddf4ff")))
              (dim (etaf-web--blend-color fg bg 0.40)))
         (list :bg bg :fg fg :panel bg :track track
               :border border :muted muted :dim dim
               :accent accent :accent-fg "#ffffff"
               :accent-soft soft
               :success success :success-bg bg :success-border success
               :warning warning :warning-bg bg :warning-border warning
               :danger danger :danger-bg bg :danger-border danger
               :info accent :info-bg bg :info-border accent))))))

(defun etaf-web--theme-tokens (mode)
  "Return `etaf-ui-theme-tokens' plist for browser MODE.
Explicitly derives input, search, hover, selection, soft-border, divider and
sidebar surface tokens from the active palette so controls stay legible and
harmonious in both light and dark themes."
  (let* ((pal (etaf-web--palette mode))
         (bg (plist-get pal :bg))
         (fg (plist-get pal :fg))
         (accent (plist-get pal :accent))
         (border (plist-get pal :border))
         (dark-p (pcase mode
                   ('dark t)
                   ((or 'light 'sepia) nil)
                   (_ (eq (etaf-appearance) 'dark))))
         (sidebar-bg (if dark-p
                         (etaf-web--blend-color "#000000" bg 0.16)
                       (etaf-web--blend-color fg bg 0.03)))
         (code-bg (if dark-p
                      (etaf-web--blend-color "#000000" bg 0.16)
                    (etaf-web--blend-color fg bg 0.04)))
         (hover-bg (if dark-p
                       (etaf-web--blend-color "#ffffff" bg 0.055)
                     (etaf-web--blend-color fg bg 0.045)))
         (selected-bg (if dark-p
                          (etaf-web--blend-color accent bg 0.18)
                        (etaf-web--blend-color accent bg 0.10)))
         (op-bg (if dark-p
                    (etaf-web--blend-color "#000000" bg 0.15)
                  (etaf-web--blend-color accent bg 0.045)))
         (border-soft (if dark-p
                          (etaf-web--blend-color fg bg 0.11)
                        (etaf-web--blend-color fg bg 0.09)))
         (dot-purple (if dark-p "#b48ead" "#8250df"))
         (dot-teal (if dark-p "#56b6c2" "#1b7c83")))
    (append
     (list :ui-input-bg bg
           :ui-input-border border
           :ui-search-bg bg
           :ui-search-fg fg
           :ui-divider-bg border
           :ui-accent-soft-bg selected-bg
           :web-sidebar-bg sidebar-bg
           :web-code-bg code-bg
           :web-hover-bg hover-bg
           :web-selected-bg selected-bg
           :web-op-bg op-bg
           :web-border-soft border-soft
           :web-dot-purple dot-purple
           :web-dot-teal dot-teal)
     (etaf-ui-theme-tokens pal))))

;;; ---------------------------------------------------------------------------
;;; Shared ordinary flat input & embedded Markdown block renderer
;;; ---------------------------------------------------------------------------

(cl-defun etaf-web--plain-input-view
    (&key bind value on-change ref key (label "输入") (placeholder "")
          (width 'stretch) (rows 1) disabled on-submit on-clear on-cancel
          keys icon)
  "Render an ordinary flat outlined text input aligned with frame theme.
When ICON (an `etaf-ui-icon' symbol such as `search') is given for a single-line
field, wraps a quiet leading icon, plain input and optional inline clear icon
inside one crisp 1px outlined box matching the active frame canvas."
  (let* ((cur (or (if bind (etaf-value bind) value) ""))
         (non-empty (and (stringp cur) (not (string-empty-p cur))))
         (can-clear (and (eql rows 1) non-empty (not disabled)
                         (or on-clear bind on-change)))
         (use-shell (and icon (eql rows 1)))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#6e7681"))
         (border-tok (etaf-theme-token :ui-border "#36444c"
                                       (lambda (c) (list '(px 1) 'solid c))))
         (do-clear (lambda ()
                     (cond
                      (bind (etaf-set-value bind ""))
                      ((functionp on-change) (funcall on-change "")))
                     (when (functionp on-clear)
                       (funcall on-clear))))
         (field-props
          (append
           (list :label label
                 :hide-label t
                 :placeholder placeholder
                 :rows rows
                 :width 'stretch
                 :variant (if use-shell 'plain 'outlined)
                 :submit-on-return (eql rows 1))
           (when disabled (list :disabled t))
           (if bind
               (list :bind bind)
             (append (list :value cur)
                     (when on-change (list :on-change on-change))))
           (when ref (list :ref ref))
           (when on-submit (list :on-submit on-submit))
           (when on-cancel (list :on-cancel on-cancel))
           (when keys (list :keys keys))))
         (input-node (etaf-node 'etaf-text-input field-props nil))
         (key-prop (when key (list :key key))))
    (cond
     (use-shell
      (etaf-node
       'flex (append key-prop
                     (list :width width
                           :align-items 'center
                           :column-gap '(ch 1)
                           :padding '((lh 0) (ch 1))
                           :border border-tok))
       (delq
        nil
        (list
         (etaf-node 'box (list :key 'icon :flex-shrink 0)
                    (list (etaf-ui-icon icon :set 'svg :min-width 1
                                        :color dim-tok)))
         (etaf-node 'box (list :key 'field :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 6))
                    (list input-node))
         (when can-clear
           (etaf-node 'box (list :key 'clear :flex-shrink 0)
                      (list (etaf-ui-icon 'close :set 'svg :min-width 1
                                          :color muted-tok
                                          :aria-label "清空"
                                          :help-echo "清空输入"
                                          :on-press do-clear))))))))
     ((eql rows 1)
      ;; Keep a stable flex wrapper whether empty or non-empty so toggling the
      ;; trailing clear button never unmounts `etaf-text-input' mid-edit.
      (etaf-node
       'flex (append key-prop
                     (list :width width :align-items 'center :column-gap '(ch 1)))
       (delq
        nil
        (list
         (etaf-node 'box (list :key 'field :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 6))
                    (list input-node))
         (when can-clear
           (etaf-node
            'box (list :key 'clear :flex-shrink 0)
            (list
             (etaf-view
              (etaf-button
               :label "×"
               :variant 'ghost
               :color muted-tok
               :padding '((lh 0) (ch 0))
               :aria-label "清空"
               :help-echo "清空输入"
               :on-press do-clear)))))))))
     ((and (eq width 'stretch) (null key))
      input-node)
     (t
      (etaf-node 'box (append key-prop (list :width width)) (list input-node))))))

(defun etaf-web--markdown-palette (mode)
  "Build `etaf-doc-markdown' semantic color alist derived from browser MODE."
  (let* ((pal (etaf-web--palette mode))
         (bg (plist-get pal :bg))
         (fg (plist-get pal :fg))
         (dark-p (pcase mode
                   ('dark t)
                   ((or 'light 'sepia) nil)
                   (_ (eq (etaf-appearance) 'dark))))
         (panel (if dark-p
                    (etaf-ui-color-mix bg "#000000" 0.14)
                  (etaf-ui-color-mix bg fg 0.04)))
         (panel2 (if dark-p
                     (etaf-ui-color-mix bg fg 0.07)
                   (etaf-ui-color-mix bg fg 0.07)))
         (quote-bg (if dark-p
                       (etaf-ui-color-mix bg "#000000" 0.08)
                     (etaf-ui-color-mix bg fg 0.02)))
         (accent (plist-get pal :accent))
         (accent-soft (if dark-p
                          (etaf-ui-color-mix bg accent 0.18)
                        (plist-get pal :accent-soft)))
         (border (plist-get pal :border))
         (ok (plist-get pal :success))
         (warn (plist-get pal :warning))
         (danger (plist-get pal :danger))
         (important (if dark-p "#a371f7" "#8250df")))
    (list (cons :bg bg)
          (cons :ink fg)
          (cons :muted (plist-get pal :muted))
          (cons :faint (plist-get pal :dim))
          (cons :heading (if dark-p (etaf-ui-color-mix fg "#ffffff" 0.18) fg))
          (cons :accent accent)
          (cons :accent-soft accent-soft)
          (cons :panel panel)
          (cons :panel2 panel2)
          (cons :code-bg panel)
          (cons :border border)
          (cons :quote-bg quote-bg)
          (cons :quote-bar (etaf-ui-color-mix border accent 0.45))
          (cons :table-header panel)
          (cons :table-stripe quote-bg)
          (cons :heading-rule border)
          (cons :ok ok)
          (cons :ok-soft (etaf-ui-color-mix bg ok 0.14))
          (cons :warn warn)
          (cons :warn-soft (etaf-ui-color-mix bg warn 0.14))
          (cons :danger danger)
          (cons :danger-soft (etaf-ui-color-mix bg danger 0.14))
          (cons :important important)
          (cons :important-soft (etaf-ui-color-mix bg important 0.14)))))

(defun etaf-web--inline-plain-text (inlines)
  "Extract plain text from parsed `etaf-doc-markdown-parse' INLINES."
  (mapconcat
   (lambda (n)
     (cond
      ((stringp n) n)
      ((listp n)
       (or (and (stringp (plist-get n :text)) (plist-get n :text))
           (and (listp (plist-get n :children))
                (etaf-web--inline-plain-text (plist-get n :children)))
           ""))
      (t "")))
   inlines ""))

(defun etaf-web--markdown-outline (doc)
  "Return outline list of `(LEVEL TEXT ID)' entries from parsed DOC."
  (let ((out nil))
    (dolist (blk (plist-get doc :children))
      (when (eq (plist-get blk :type) 'heading)
        (let ((lvl (or (plist-get blk :level) 1))
              (txt (string-trim (etaf-web--inline-plain-text (plist-get blk :children))))
              (id (plist-get blk :id)))
          (unless (string-empty-p txt)
            (push (list lvl txt id) out)))))
    (nreverse out)))

(defun etaf-web--embedded-media-view (kind node dir open-link max-cols)
  "Render embedded media NODE of KIND inside a sub-pane capped at MAX-COLS.
Resolves both relative paths under DIR and cached remote URLs inside
DIR/assets/, preserving natural or declared aspect ratios without distortion."
  (let* ((raw-url (or (plist-get node :url) ""))
         (raw-alt (string-trim (or (plist-get node :alt) "")))
         (alt (if (string-empty-p raw-alt) "图片" raw-alt))
         (decl-w (and (numberp (plist-get node :width))
                      (> (plist-get node :width) 0)
                      (plist-get node :width)))
         (decl-h (and (numberp (plist-get node :height))
                      (> (plist-get node :height) 0)
                      (plist-get node :height)))
         (remote (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" raw-url))
         (local-path
          (cond
           ((and (not remote) dir (not (string-empty-p raw-url)))
            (expand-file-name raw-url dir))
           ((and (string-prefix-p "file://" raw-url))
            (expand-file-name (substring raw-url 7)))
           ((and remote dir (etaf-web--http-url-p raw-url))
            (when-let* ((rel (etaf-web--existing-asset-for-url
                              raw-url (expand-file-name "assets" dir))))
              (expand-file-name rel dir)))
           (t nil)))
         (accent-tok (etaf-theme-token :ui-accent "#61afef"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
         (border-tok (etaf-theme-token :web-border-soft "#eaeef2"
                                       (lambda (c) (list '(px 1) 'solid c)))))
    (cond
     ((and (not (eq kind 'inline-image))
           local-path (file-readable-p local-path)
           (plist-get (etaf-display-capabilities) :pixels))
      (let* ((natural (or (and (plist-get (etaf-display-capabilities) :graphic)
                               (ignore-errors (image-size (create-image local-path) t)))
                          (and (fboundp 'etaf-doc-typeset-image-pixels)
                               (etaf-doc-typeset-image-pixels local-path))))
             (nat-w (and natural (numberp (car natural)) (> (car natural) 0)
                         (float (car natural))))
             (nat-h (and natural (numberp (cdr natural)) (> (cdr natural) 0)
                         (float (cdr natural))))
             (tgt-w (cond
                     ((and decl-w nat-w) (min (float decl-w) nat-w))
                     (decl-w (float decl-w))
                     (nat-w nat-w)
                     (t 360.0)))
             (tgt-h (cond
                     ((and decl-h nat-h) (min (float decl-h) nat-h))
                     ((and decl-w nat-w nat-h) (* tgt-w (/ nat-h nat-w)))
                     (decl-h (float decl-h))
                     (nat-h nat-h)
                     (t 200.0)))
             (cell (etaf-web--cell-metrics))
             (cw (max 1.0 (float (car cell))))
             (ch (max 1.0 (float (cdr cell))))
             (cap-cols (max 16 (- (or max-cols 76) 2)))
             (cap-rows 26)
             (cols (max 8 (min cap-cols (round (/ tgt-w cw)))))
             (rows (max 2 (round (/ (* cols cw tgt-h) (max 1.0 (* tgt-w ch)))))))
        (when (> rows cap-rows)
          (setq rows cap-rows
                cols (max 8 (min cap-cols
                                 (round (/ (* rows ch tgt-w)
                                           (max 1.0 (* tgt-h cw))))))))
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (delq nil
               (list
                (etaf-node
                 'box (append
                       (list :border border-tok)
                       (when (and open-link (not (string-empty-p raw-url)))
                         (list :role 'button :tab-index 0 :pointer 'hand
                               :help-echo (format "%s（按 RET 打开原图）" alt)
                               :on-press (lambda () (funcall open-link raw-url)))))
                 (list
                  (etaf-node 'image
                             (list :src local-path
                                   :columns cols
                                   :rows rows
                                   :adapter 'auto)
                             nil)))
                (unless (or (string-empty-p alt) (equal alt "图片"))
                  (etaf-node 'text (list :color muted-tok) (list alt))))))))
     (t
      (etaf-node
       'text
       (append (list :color accent-tok)
               (when (and open-link (not (string-empty-p raw-url)))
                 (list :role 'link :tab-index 0 :pointer 'hand
                       :help-echo raw-url
                       :on-press (lambda () (funcall open-link raw-url)))))
       (list (format "[图: %s]" alt)))))))

(defun etaf-web--container-attr (attrs key)
  "Extract double-quoted KEY attribute value from container ATTRS string."
  (when (and (stringp attrs)
             (string-match
              (format "\\(?:\\`\\|[ \t]\\)%s=\"\\(\\(?:\\\\.\\|[^\"\\\\]\\)*\\)\""
                      (regexp-quote key))
              attrs))
    (replace-regexp-in-string
     "\\\\\\(.\\)" "\\1" (match-string 1 attrs) t)))

(defun etaf-web--open-embedded-container (kind attrs stack out)
  "Handle opening `:::' container KIND with ATTRS on STACK and OUT.
Return `(NEW-STACK . NEW-OUT)'."
  (let* ((title (etaf-web--container-attr attrs "title"))
         (href (etaf-web--container-attr attrs "href"))
         (date (etaf-web--container-attr attrs "date"))
         (quoted (cl-some (lambda (f) (plist-get f :quote)) stack)))
    (pcase kind
      ((or "note" "tip" "important" "warning" "caution")
       (push (list :kind 'alert :quote t) stack)
       (push (format "> [!%s]" (upcase kind)) out)
       (when (and title (not (string-empty-p title)))
         (push (format "> **%s**" title) out)
         (push ">" out)))
      ("details"
       (push (list :kind 'details :quote t) stack)
       (push (format "> **▸ %s**"
                     (if (and title (not (string-empty-p title))) title "详情"))
             out)
       (push ">" out))
      ((or "columns" "col" "timeline" "tabs")
       (push (list :kind (intern kind) :quote nil) stack))
      ("steps"
       (push (list :kind 'steps :quote nil :step-n 0) stack))
      ("step"
       (let* ((parent (cl-find-if (lambda (f) (eq (plist-get f :kind) 'steps))
                                  stack))
              (n (if parent
                     (let ((next (1+ (or (plist-get parent :step-n) 0))))
                       (plist-put parent :step-n next)
                       next)
                   1))
              (hdr (if (and title (not (string-empty-p title)))
                       (format "#### %d. %s" n title)
                     (format "#### Step %d" n))))
         (push (list :kind 'step :quote nil) stack)
         (push "" out)
         (push (if quoted (concat "> " hdr) hdr) out)
         (push "" out)))
      ("card"
       (push (list :kind 'card :quote t) stack)
       (when (and title (not (string-empty-p title)))
         (push (if (and href (not (string-empty-p href)))
                   (format "> **[%s](%s)**" title href)
                 (format "> **%s**" title))
               out)
         (push ">" out)))
      ("event"
       (push (list :kind 'event :quote t) stack)
       (let ((hdr (cond
                   ((and date (not (string-empty-p date))
                         title (not (string-empty-p title)))
                    (format "%s · %s" date title))
                   ((and title (not (string-empty-p title))) title)
                   ((and date (not (string-empty-p date))) date)
                   (t nil))))
         (when hdr
           (push (format "> **%s**" hdr) out)
           (push ">" out))))
      (_
       (push (list :kind 'other :quote nil) stack)))
    (cons stack out)))

(defun etaf-web--normalize-embedded-containers (markdown)
  "Convert `:::' container blocks in MARKDOWN for `etaf-doc-markdown-parse'.
Normalizes callouts (`:::note|tip|important|warning|caution'), `:::details',
`:::columns'/`:::col'/`:::card', `:::tabs' (`@tab'), `:::steps'/`:::step', and
`:::timeline'/`:::event' into native GFM alerts, blockquotes, and headings so
raw `:::' fences never leak inside Tier 2 Docs or Discourse split panes."
  (let ((lines (split-string (or markdown "") "\n"))
        (out nil)
        (in-code nil)
        (stack nil))
    (cl-flet ((emit-line (s)
                (if (cl-some (lambda (f) (plist-get f :quote)) stack)
                    (push (if (string-empty-p s) ">" (concat "> " s)) out)
                  (push s out))))
      (dolist (line lines)
        (cond
         ((string-match-p "^[ \t]*\\(?:```\\|~~~\\)" line)
          (setq in-code (not in-code))
          (emit-line line))
         ((and (not in-code)
               (string-match "^:::\\([a-z]+\\)\\(?:[ \t]+{\\(.*\\)}\\)?[ \t]*$" line))
          (let ((res (etaf-web--open-embedded-container
                      (downcase (match-string 1 line))
                      (match-string 2 line)
                      stack out)))
            (setq stack (car res) out (cdr res))))
         ((and (not in-code)
               (eq (plist-get (car stack) :kind) 'tabs)
               (string-match "^@tab[ \t]+\\(.+\\)$" line))
          (push "" out)
          (emit-line (format "#### %s" (string-trim (match-string 1 line))))
          (push "" out))
         ((and (not in-code) stack (string-match-p "^:::[ \t]*$" line))
          (let ((popped (pop stack)))
            (when (plist-get popped :quote)
              (push "" out))))
         (t
          (emit-line line)))))
    (mapconcat #'identity (nreverse out) "\n")))

(defun etaf-web--parse-embedded-markdown (markdown)
  "Parse MARKDOWN for embedded Docs/Discourse views using the `etaf' dialect."
  (etaf-doc-markdown-parse (etaf-web--normalize-embedded-containers markdown) 'etaf))

(cl-defun etaf-web--render-markdown-blocks
    (doc &key theme-mode dir open-link (line-grid t) (max-cols 80) show-title)
  "Render parsed `etaf-doc-markdown-parse' DOC into an embedded column View.
Unlike `etaf-md-view', carries zero `:width (vw 100)' assumption so it fits
cleanly inside split panes and cards with exact parent-column symmetry."
  (let* ((mode (or theme-mode 'auto))
         (pal (etaf-web--markdown-palette mode))
         (bg (unless (eq mode 'auto) (cdr (assq :bg pal))))
         (env (list :palette pal
                    :background bg
                    :width max-cols
                    :line-grid (and line-grid t)
                    :link-hover nil
                    :heading-underline nil
                    :open-link (or open-link #'ignore)
                    :render-media (lambda (kind node _e)
                                    (etaf-web--embedded-media-view
                                     kind node dir open-link max-cols))
                    :alert-labels '((note . "笔记") (tip . "提示")
                                    (important . "重要") (warning . "警告")
                                    (caution . "小心"))
                    :features (plist-get doc :features)))
         (meta (plist-get doc :meta))
         (meta-title (cdr (assoc "title" meta)))
         (blocks (plist-get doc :children))
         (footnotes (plist-get doc :footnotes))
         (first-is-h1 (and blocks
                           (eq (plist-get (car blocks) :type) 'heading)
                           (eql (plist-get (car blocks) :level) 1)))
         (accent-tok (cdr (assq :accent pal)))
         (border-line (list '(px 1) 'solid (cdr (assq :border pal))))
         (rendered-blocks
          (delq nil
                (mapcar
                 (lambda (blk)
                   (when-let* ((v (etaf-doc-markdown-view-block blk env)))
                     (let ((id (and (eq (plist-get blk :type) 'heading)
                                    (plist-get blk :id))))
                       (if (and (stringp id) (not (string-empty-p id)))
                           (etaf-node 'box
                                      (list :ref (intern (format "etaf-md-heading-%s" id))
                                            :width 'stretch)
                                      (list v))
                         v))))
                 blocks)))
         (footnote-views
          (when footnotes
            (append
             (list (etaf-node 'etaf-divider (list :orientation 'horizontal :label "脚注") nil))
             (etaf-doc-markdown-view-blocks footnotes env t)))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1) :color (cdr (assq :ink pal)))
     (append
      (when (and show-title meta-title (not (string-empty-p meta-title))
                 (not first-is-h1))
        (list (etaf-node 'box
                         (list :width 'stretch
                               :border-bottom border-line
                               :padding '((lh 0) (ch 0)))
                         (list (etaf-node 'text
                                          (list :font-weight 'bold :color accent-tok)
                                          (list meta-title))))))
      rendered-blocks
      footnote-views))))

(defun etaf-web--cell-metrics ()
  "Return `(CHAR-WIDTH . LINE-HEIGHT)' of the active ETAF canvas."
  (let ((caps (etaf-display-capabilities)))
    (cons (max 1 (or (plist-get caps :cell-width) 8))
          (max 1 (or (plist-get caps :cell-height) 16)))))

(defun etaf-web--border-token (key fallback &optional px)
  "Return a solid border token of width PX (default 1) from Theme KEY."
  (let ((w (or px 1)))
    (etaf-theme-token key fallback (lambda (c) (list (list 'px w) 'solid c)))))


(provide 'etaf-web-views-content)
;;; etaf-web-views-content.el ends here
