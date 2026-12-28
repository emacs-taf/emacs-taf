;;; etaf-doc-markdown-inline-view.el --- Inline Markdown rendering & media helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Inline Markdown rendering, environment color helpers, HTML media parsing,
;; inline interactive widgets, width estimation, and `:source-span' text
;; property stamping for `etaf-doc'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-theme)
(require 'etaf-doc-components)
(require 'etaf-doc-markdown-parse)
(require 'etaf-doc-span)

;;; ---------------------------------------------------------------------------
;;; Environment & style helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--env-color (env key)
  "Return ENV's color for semantic KEY, signaling on missing palette/key."
  (let ((palette (plist-get env :palette)))
    (unless palette
      (signal 'etaf-doc-markdown-error
              (list "Markdown rendering requires a :palette")))
    (or (etaf-doc-theme-color palette key)
        (signal 'etaf-doc-markdown-error
                (list (format "Unknown markdown color: %S" key))))))

(defun etaf-doc-markdown--env-color-or (env key fallback-key)
  "Return ENV's color for KEY, or FALLBACK-KEY when KEY is absent."
  (let ((palette (plist-get env :palette)))
    (or (and palette (etaf-doc-theme-color palette key))
        (etaf-doc-markdown--env-color env fallback-key))))

(defun etaf-doc-markdown--mono-family (&optional env)
  "Return the family code spans paint with, or nil for the body family."
  (let* ((pal (and (consp env) (plist-get env :palette)))
         (family (or (and (consp env) (plist-get env :font-mono))
                     (and pal (etaf-doc-theme--raw-get pal :font-mono))
                     (etaf-theme-value :font-mono nil))))
    (and (stringp family) (not (string-empty-p family)) family)))

(defun etaf-doc-markdown--heading-ratio (level)
  "Return the heading size for LEVEL as a multiple of the body size."
  (pcase level
    (1 2.0)
    (2 1.5)
    (3 1.25)
    (4 1.1)
    (_ 1.0)))

(defun etaf-doc-markdown--divider (&optional label env)
  "Return a horizontal divider View, optionally labeled."
  (etaf-doc-components-divider label env))

(defun etaf-doc-markdown--spacer (&optional lines)
  "Return an empty spacer Box LINES lines tall."
  (etaf-node 'box (list :height (list 'lh (or lines 1))) nil))

(defun etaf-doc-markdown--dark-page-p (env)
  "Return non-nil when ENV paints a dark page."
  (let ((background (or (plist-get env :background)
                        (etaf-doc-theme-color (plist-get env :palette) :bg))))
    (if (and background (stringp background))
        (<= (etaf-color-contrast background "#000000") 1.5)
      (eq (etaf-appearance) 'dark))))

(defun etaf-doc-markdown--code-color (env)
  "Return ENV's background for code surfaces."
  (etaf-doc-markdown--env-color-or env :code-bg :panel))

(defun etaf-doc-markdown--heading-underline-p (env)
  "Return non-nil when headings in ENV draw rules and link underlines."
  (if (plist-member env :heading-underline)
      (plist-get env :heading-underline)
    t))

(defun etaf-doc-markdown--palette-value (palette key)
  "Return KEY's colour from PALETTE, in alist or plist form."
  (etaf-doc-theme-color palette key))

(defun etaf-doc-markdown--run-soft-fill (env variant)
  "Return the page palette's soft fill for VARIANT in ENV."
  (let ((palette (plist-get env :palette)))
    (pcase variant
      ('warning (or (etaf-doc-markdown--palette-value palette :warn-soft)
                    (etaf-doc-markdown--palette-value palette :panel)))
      ('danger (or (etaf-doc-markdown--palette-value palette :danger-soft)
                   (etaf-doc-markdown--palette-value palette :panel)))
      ('success (or (etaf-doc-markdown--palette-value palette :ok-soft)
                    (etaf-doc-markdown--palette-value palette :panel)))
      ('info (or (etaf-doc-markdown--palette-value palette :accent-soft)
                 (etaf-doc-markdown--palette-value palette :panel)))
      (_ (or (etaf-doc-markdown--palette-value palette :panel)
             (etaf-doc-markdown--palette-value palette :panel2))))))

(defun etaf-doc-markdown--run-ink (env)
  "Return the page ink a filled run writes with."
  (let ((palette (plist-get env :palette)))
    (or (etaf-doc-markdown--palette-value palette :ink)
        (etaf-doc-markdown--palette-value palette :fg))))

(defun etaf-doc-markdown--badge-variant (class)
  "Return the badge variant named by CLASS."
  (pcase (and class (downcase class))
    ((or "warning" "warn" "caution") 'warning)
    ((or "danger" "error" "important") 'danger)
    ((or "success" "tip") 'success)
    ((or "info" "note") 'info)
    (_ 'neutral)))

(defun etaf-doc-markdown--run-props (run env)
  "Return the ETAF style props of inline RUN in ENV."
  (let ((props nil))
    (when (plist-get run :bold)
      (setq props (plist-put props :font-weight 'bold)))
    (when (plist-get run :italic)
      (setq props (plist-put props :font-style 'italic)))
    (when (plist-get run :strike)
      (setq props (plist-put props :text-decoration-line '(line-through))))
    (when (plist-get run :code)
      (setq props (plist-put props :background-color
                             (etaf-doc-markdown--code-color env)))
      (let ((mono (etaf-doc-markdown--mono-family env)))
        (when mono (setq props (plist-put props :font-family mono)))))
    (when (plist-get run :link)
      (setq props (plist-put props :color (etaf-doc-markdown--env-color env :accent)))
      (unless (plist-get run :no-underline)
        (setq props (plist-put props :text-decoration-line '(underline)))))
    (when (plist-get run :muted)
      (setq props (plist-put props :color (etaf-doc-markdown--env-color env :muted))))
    (when (plist-get run :math)
      (setq props (plist-put props :font-style 'italic)))
    (when-let* ((title (plist-get run :abbreviation)))
      (unless (plist-get run :no-underline)
        (setq props (plist-put props :text-decoration-line '(underline))))
      (setq props (plist-put props :help-echo title)))
    (when (plist-member run :mark)
      (let* ((class (plist-get run :mark))
             (variant (pcase (and class (downcase class))
                       ((or "warning" "warn" "caution") 'warning)
                       ((or "danger" "error" "important") 'danger)
                       ((or "success" "tip") 'success)
                       ((or "info" "note") 'info)
                       (_ 'warning))))
        (setq props (plist-put props :color (etaf-doc-markdown--run-ink env)))
        (setq props (plist-put props :background-color
                               (etaf-doc-markdown--run-soft-fill env variant)))))
    (when (plist-get run :kbd)
      (let* ((palette (plist-get env :palette))
             (fill (or (etaf-doc-markdown--palette-value palette :panel2)
                       (etaf-doc-markdown--palette-value palette :panel))))
        (when fill (setq props (plist-put props :background-color fill)))
        (when-let* ((ink (etaf-doc-markdown--run-ink env)))
          (setq props (plist-put props :color ink))))
      (setq props (plist-put props :font-weight 'bold)))
    (when-let* ((variant (plist-get run :badge)))
      (let ((v (etaf-doc-markdown--badge-variant variant)))
        (setq props (plist-put props :color (etaf-doc-markdown--run-ink env)))
        (setq props (plist-put props :background-color
                               (etaf-doc-markdown--run-soft-fill env v)))
        (setq props (plist-put props :font-weight 'bold))))
    props))

(defun etaf-doc-markdown--block-state (env key &optional default)
  "Read KEY from ENV's per-block interactive state, or return DEFAULT."
  (if-let* ((getter (plist-get env :block-state)))
      (funcall getter key default)
    default))

(defun etaf-doc-markdown--set-block-state (env key value)
  "Store VALUE under KEY in ENV's per-block interactive state."
  (when-let* ((setter (plist-get env :set-block-state)))
    (funcall setter key value))
  value)

(defun etaf-doc-markdown--hover-p (env)
  "Return non-nil when ENV enables pointer hover highlights on controls."
  (if (plist-member env :link-hover)
      (plist-get env :link-hover)
    t))

(defun etaf-doc-markdown--hover-fill (env &optional variant)
  "Return a theme-derived hover background fill for ENV, or nil."
  (when (etaf-doc-markdown--hover-p env)
    (pcase variant
      ('soft (etaf-doc-markdown--env-color-or env :panel2 :panel))
      (_ (etaf-doc-markdown--env-color-or env :accent-soft :panel2)))))

(defun etaf-doc-markdown--narrow-env (env inset)
  "Return ENV with numeric `:width' reduced by INSET character cells."
  (let ((w (plist-get env :width)))
    (if (and (integerp w) (> w 0))
        (plist-put (copy-sequence env) :width (max 8 (- w inset)))
      env)))

;;; ---------------------------------------------------------------------------
;;; Inline interactive widgets
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--plot-view (node env)
  "Return interactive spoiler/cloze View for plot NODE in ENV."
  (let* ((plain (etaf-doc-markdown--plain-text (plist-get node :children)))
         (span (plist-get node :source-span))
         (key (cons 'plot (plist-get node :text)))
         (revealed (or (plist-get env :reveal-spoilers)
                       (etaf-doc-markdown--block-state env key nil)))
         (mask-width (max 2 (string-width plain)))
         (panel (etaf-doc-markdown--env-color-or env :panel2 :panel))
         (muted (etaf-doc-markdown--env-color env :muted))
         (ink (etaf-doc-markdown--env-color env :ink))
         (hover (etaf-doc-markdown--hover-fill env))
         (toggle (lambda ()
                   (etaf-doc-markdown--set-block-state env key (not revealed)))))
    (if revealed
        (etaf-node 'text
                   (append
                    (list :color ink
                          :background-color (etaf-doc-markdown--env-color-or env :panel :panel2)
                          :role 'button :tab-index 0 :pointer 'hand
                          :help-echo "点击重新隐藏"
                          :on-press toggle)
                    (when hover (list :hover-style (list :background-color hover))))
                   (list (etaf-doc-span-propertize (format " %s " plain) span)))
      (etaf-node 'text
                 (append
                  (list :color muted
                        :background-color panel
                        :role 'button :tab-index 0 :pointer 'hand
                        :help-echo "点击显示隐秘内容"
                        :on-press toggle)
                  (when hover (list :hover-style (list :background-color hover))))
                 (list (etaf-doc-span-propertize
                        (concat " " (make-string mask-width ?░) " ") span))))))

(defun etaf-doc-markdown--annotation-ref-view (node env)
  "Return clickable inline annotation trigger View for NODE in ENV."
  (let* ((label (plist-get node :label))
         (span (plist-get node :source-span))
         (key (cons 'annotation label))
         (open (etaf-doc-markdown--block-state env key nil))
         (accent (etaf-doc-markdown--env-color env :accent))
         (soft (etaf-doc-markdown--env-color-or env :accent-soft :panel))
         (hover (unless open (etaf-doc-markdown--hover-fill env))))
    (etaf-node 'text
               (append
                (list :color accent
                      :background-color (when open soft)
                      :font-weight 'bold
                      :role 'button :tab-index 0 :pointer 'hand
                      :aria-expanded (if open t 'false)
                      :help-echo (format "注释 %s（按 RET 展开/收起）" label)
                      :on-press (lambda ()
                                  (etaf-doc-markdown--set-block-state env key (not open))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (etaf-doc-span-propertize (format "[+%s]" label) span)))))

(defun etaf-doc-markdown--abbreviation-view (node env)
  "Return interactive abbreviation View for NODE in ENV."
  (let* ((word (or (plist-get node :text) ""))
         (span (plist-get node :source-span))
         (title (or (plist-get node :title) ""))
         (interactive-p (functionp (plist-get env :set-block-state)))
         (key (cons 'abbr word))
         (open (and interactive-p (etaf-doc-markdown--block-state env key nil)))
         (soft (etaf-doc-markdown--env-color-or env :accent-soft :panel))
         (hover (and interactive-p (not open) (etaf-doc-markdown--hover-fill env))))
    (etaf-node 'text
               (append
                (list :text-decoration-line '(underline)
                      :help-echo (if interactive-p
                                     (format "%s（按 RET 展开说明）" title)
                                   title))
                (when open (list :background-color soft))
                (when interactive-p
                  (list :role 'button :tab-index 0 :pointer 'hand
                        :on-press (lambda ()
                                    (etaf-doc-markdown--set-block-state
                                     env key (not open)))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (etaf-doc-span-propertize word span)))))

(defun etaf-doc-markdown--wiki-link-view (node env)
  "Return clickable wiki-link View for NODE in ENV."
  (let* ((target (plist-get node :target))
         (anchor (plist-get node :anchor))
         (span (plist-get node :source-span))
         (label (or (plist-get node :label) target ""))
         (open-wiki (plist-get env :open-wiki-link))
         (open-link (plist-get env :open-link))
         (dest (if (and anchor (not (string-empty-p anchor)))
                   (format "%s#%s" (or target "") anchor)
                 (or target "")))
         (hover (etaf-doc-markdown--hover-fill env)))
    (etaf-node 'text
               (append
                (list :color (etaf-doc-markdown--env-color env :accent)
                      :text-decoration-line '(underline)
                      :role 'link :tab-index 0 :pointer 'hand
                      :help-echo (format "[[%s]]" dest)
                      :on-press (lambda ()
                                  (cond
                                   ((functionp open-wiki)
                                    (funcall open-wiki target anchor label))
                                   ((functionp open-link)
                                    (funcall open-link dest)))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (etaf-doc-span-propertize label span)))))

(defun etaf-doc-markdown--symbol-view (node env)
  "Return clickable Emacs symbol chip View for NODE in ENV."
  (let* ((name (or (plist-get node :name) ""))
         (span (plist-get node :source-span))
         (mono (etaf-doc-markdown--mono-family env))
         (accent (etaf-doc-markdown--env-color env :accent))
         (panel (etaf-doc-markdown--env-color-or env :panel2 :panel))
         (hover (etaf-doc-markdown--hover-fill env))
         (on-symbol (plist-get env :open-symbol)))
    (etaf-node 'text
               (append
                (list :color accent
                      :background-color panel
                      :role 'link :tab-index 0 :pointer 'hand
                      :help-echo (format "Emacs 符号：%s（按 RET 查看/跳转）" name)
                      :on-press (lambda ()
                                  (when (functionp on-symbol)
                                    (funcall on-symbol name))))
                (when mono (list :font-family mono))
                (when hover (list :hover-style (list :background-color hover))))
               (list (etaf-doc-span-propertize (format " ƒ %s " name) span)))))

(defun etaf-doc-markdown--footnote-view (node env)
  "Return the superscript reference View of footnote NODE in ENV."
  (let ((number (or (plist-get node :number) (plist-get node :label)))
        (label (plist-get node :label))
        (span (plist-get node :source-span))
        (hover (etaf-doc-markdown--hover-fill env)))
    (etaf-node 'text
               (append
                (list :color (etaf-doc-markdown--env-color env :accent))
                (unless (plist-get env :line-grid)
                  (list :font-size 0.8))
                (list :role 'link :tab-index 0 :pointer 'hand
                      :help-echo (format "Footnote %s" label)
                      :on-press (lambda ()
                                  (when-let* ((jump (plist-get env :footnote-jump)))
                                    (funcall jump label))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (etaf-doc-span-propertize (format "[%s]" number) span)))))

;;; ---------------------------------------------------------------------------
;;; HTML media parsing & dispatch
;;; ---------------------------------------------------------------------------

(defconst etaf-doc-markdown--html-media-regexp
  "<\\(video\\|audio\\|img\\)\\b[^>]*>"
  "Opening tags whose source is rendered as a media card.")

(defun etaf-doc-markdown--html-attribute (tag name)
  "Return NAME's attribute value from TAG, or nil."
  (let ((case-fold-search t))
    (cond
     ((string-match (format "\\b%s[ \t]*=[ \t]*[\"']\\([^\"']*\\)[\"']" name) tag)
      (match-string 1 tag))
     ((string-match (format "\\b%s[ \t]*=[ \t]*\\([^ \t\n\r\"'=<>`/]+\\)" name) tag)
      (match-string 1 tag)))))

(defun etaf-doc-markdown--html-px (value)
  "Return positive pixel number parsed from HTML size VALUE, or nil."
  (when (and (stringp value)
             (string-match "\\`[ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:px\\)?[ \t]*\\'"
                           (downcase value)))
    (let ((num (string-to-number (match-string 1 value))))
      (when (> num 0) num))))

(defun etaf-doc-markdown--html-flag (tag name)
  "Return non-nil when HTML boolean attribute NAME is enabled on TAG."
  (let ((val (etaf-doc-markdown--html-attribute tag name)))
    (if val
        (not (member (downcase (string-trim val)) '("false" "0" "no")))
      (let* ((rest (replace-regexp-in-string "\\`<[a-zA-Z0-9:-]+" "" tag))
             (unquoted (replace-regexp-in-string "\"[^\"]*\"\\|'[^']*'" "" rest))
             (case-fold-search t))
        (and (string-match-p
              (format "\\(?:^\\|[ \t\n\r]\\)%s\\(?:[ \t\n\r/>]\\|\\'\\)"
                      (regexp-quote name))
              unquoted)
             t)))))

(defun etaf-doc-markdown--html-source-src (text start)
  "Return the first non-empty `src' from `<source>' tags in TEXT from START."
  (let ((pos start)
        (found nil)
        (case-fold-search t))
    (while (and (not found)
                (string-match "<source\\b[^>]*>" text pos))
      (let ((src (etaf-doc-markdown--html-attribute (match-string 0 text) "src")))
        (setq pos (match-end 0))
        (when (and (stringp src) (not (string-empty-p (string-trim src))))
          (setq found (string-trim src)))))
    found))

(defun etaf-doc-markdown--html-comment-p (text)
  "Return non-nil when TEXT is an HTML comment block."
  (string-prefix-p "<!--" (string-trim text)))

(defun etaf-doc-markdown--html-inner-caption (text start close-tag)
  "Return plain fallback caption inside HTML tag from START before CLOSE-TAG."
  (let ((case-fold-search t))
    (when (string-match (format "</%s[ \t\n\r]*>" close-tag) text start)
      (let* ((body (substring text start (match-beginning 0)))
             (plain (string-trim
                     (replace-regexp-in-string
                      "[ \t\n\r]+" " "
                      (replace-regexp-in-string "<[^>]*>" "" body)))))
        (unless (string-empty-p plain) plain)))))

(defun etaf-doc-markdown--html-media (text)
  "Return a media descriptor for raw HTML TEXT, or nil."
  (let ((case-fold-search t))
    (when (string-match etaf-doc-markdown--html-media-regexp text)
      (let* ((tag (match-string 0 text))
             (tag-end (match-end 0))
             (video-p (string-match-p "\\`<video\\b" tag))
             (audio-p (string-match-p "\\`<audio\\b" tag))
             (playable-p (or video-p audio-p))
             (direct-src (etaf-doc-markdown--html-attribute tag "src"))
             (src (or (and (stringp direct-src)
                           (not (string-empty-p (string-trim direct-src)))
                           (string-trim direct-src))
                      (and playable-p
                           (etaf-doc-markdown--html-source-src text tag-end))))
             (width (etaf-doc-markdown--html-px
                     (etaf-doc-markdown--html-attribute tag "width")))
             (height (etaf-doc-markdown--html-px
                      (etaf-doc-markdown--html-attribute tag "height")))
             (poster (and video-p (etaf-doc-markdown--html-attribute tag "poster")))
             (alt (or (etaf-doc-markdown--html-attribute tag "alt")
                      (etaf-doc-markdown--html-attribute tag "title")
                      (and video-p
                           (etaf-doc-markdown--html-inner-caption text tag-end "video"))
                      (and audio-p
                           (etaf-doc-markdown--html-inner-caption text tag-end "audio")))))
        (when src
          (append (list :type 'html-media
                        :url src
                        :kind (cond (video-p 'video) (audio-p 'audio) (t 'image))
                        :alt alt)
                  (when width (list :width width))
                  (when height (list :height height))
                  (when (and poster (not (string-empty-p (string-trim poster))))
                    (list :poster (string-trim poster)))
                  (when (and playable-p (etaf-doc-markdown--html-flag tag "autoplay"))
                    (list :autoplay t))
                  (when (and playable-p (etaf-doc-markdown--html-flag tag "loop"))
                    (list :loop t))
                  (when (and playable-p (etaf-doc-markdown--html-flag tag "muted"))
                    (list :muted t))
                  (when (and playable-p (etaf-doc-markdown--html-flag tag "controls"))
                    (list :controls t))))))))

(defun etaf-doc-markdown--inline-html-image (node)
  "Return an image media descriptor when inline html NODE is an `<img>' tag."
  (when (eq (plist-get node :type) 'html)
    (let ((media (etaf-doc-markdown--html-media (or (plist-get node :text) ""))))
      (when (and media (eq (plist-get media :kind) 'image))
        media))))

(defun etaf-doc-markdown--render-media (kind node env)
  "Render media NODE of KIND through ENV's `:render-media', or a placeholder."
  (if-let* ((renderer (plist-get env :render-media)))
      (funcall renderer kind node env)
    (etaf-node 'text
               (list :color (etaf-doc-markdown--env-color env :muted))
               (list (format "[%s]" (or (plist-get node :alt)
                                         (plist-get node :url)
                                         "media"))))))

;;; ---------------------------------------------------------------------------
;;; Inline run flattening, stamping & View emission
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--stamp-text (text node)
  "Return TEXT stamped with NODE's `:source-span' when present."
  (etaf-doc-span-propertize (or text "") (plist-get node :source-span)))

(defun etaf-doc-markdown--flatten-one-inline (node inherited env)
  "Return list of run entries for one inline NODE in ENV."
  (pcase (plist-get node :type)
    ('text
     (list (list :text (etaf-doc-markdown--stamp-text (plist-get node :text) node)
                 :props inherited)))
    ('break
     (list (list :text (etaf-doc-markdown--stamp-text
                        (if (plist-get node :hard) "\n" " ") node)
                 :props inherited)))
    ('code
     (list (list :text (etaf-doc-markdown--stamp-text (plist-get node :text) node)
                 :props (plist-put (copy-sequence inherited) :code t))))
    ((or 'subscript 'superscript)
     (list (list :text (etaf-doc-markdown--stamp-text
                        (or (plist-get node :rendered) (plist-get node :text) "")
                        node)
                 :props inherited)))
    ('abbreviation
     (if (functionp (plist-get env :set-block-state))
         (list (list :view (etaf-doc-markdown--abbreviation-view node env)))
       (list (list :text (etaf-doc-markdown--stamp-text (plist-get node :text) node)
                   :props (plist-put (copy-sequence inherited)
                                     :abbreviation (plist-get node :title))))))
    ('plot (list (list :view (etaf-doc-markdown--plot-view node env))))
    ('annotation-ref (list (list :view (etaf-doc-markdown--annotation-ref-view node env))))
    ('wiki-link (list (list :view (etaf-doc-markdown--wiki-link-view node env))))
    ('comment nil)
    ('color-chip
     (let* ((hex (plist-get node :color))
            (mono (etaf-doc-markdown--mono-family env))
            (panel (etaf-doc-markdown--code-color env))
            (p (plist-put (copy-sequence inherited) :code t)))
       (when mono (setq p (plist-put p :font-family mono)))
       (when panel (setq p (plist-put p :background-color panel)))
       (list (list :view (etaf-node 'text (list :color hex) (list "■")))
             (list :text (etaf-doc-markdown--stamp-text (concat " " hex) node)
                   :props p))))
    ('symbol (list (list :view (etaf-doc-markdown--symbol-view node env))))
    ('emoji
     (list (list :text (etaf-doc-markdown--stamp-text
                        (or (plist-get node :char) (plist-get node :text) "")
                        node)
                 :props inherited)))
    ('math
     (list (list :text (etaf-doc-markdown--stamp-text
                        (etaf-doc-markdown-math-text (or (plist-get node :text) ""))
                        node)
                 :props (plist-put (copy-sequence inherited) :math t))))
    ('mark
     (etaf-doc-markdown--flatten-inlines
      (plist-get node :children)
      (plist-put (copy-sequence inherited) :mark (plist-get node :class))
      env))
    ('icon
     (list (list :text (etaf-doc-markdown--stamp-text
                        (etaf-doc-components-icon-text (plist-get node :name) env)
                        node)
                 :props inherited)))
    ('kbd
     (list (list :text (etaf-doc-markdown--stamp-text
                        (concat " " (mapconcat #'identity (plist-get node :keys) "+") " ")
                        node)
                 :props (plist-put (copy-sequence inherited) :kbd t))))
    ('badge
     (list (list :text (etaf-doc-markdown--stamp-text
                        (concat " " (or (plist-get node :content) "") " ")
                        node)
                 :props (plist-put (copy-sequence inherited)
                                   :badge (plist-get node :variant)))))
    ((or 'emph 'strong 'strike)
     (let ((child (copy-sequence inherited)))
       (when (eq (plist-get node :type) 'emph) (setq child (plist-put child :italic t)))
       (when (eq (plist-get node :type) 'strong) (setq child (plist-put child :bold t)))
       (when (eq (plist-get node :type) 'strike) (setq child (plist-put child :strike t)))
       (etaf-doc-markdown--flatten-inlines (plist-get node :children) child env)))
    ((or 'link 'autolink)
     (etaf-doc-markdown--flatten-inlines
      (plist-get node :children)
      (plist-put (copy-sequence inherited) :link (plist-get node :url))
      env))
    ('footnote-ref (list (list :view (etaf-doc-markdown--footnote-view node env))))
    ('image
     (let* ((in-table (plist-get env :table-cell))
            (href (plist-get inherited :link))
            (payload (if href (plist-put (copy-sequence node) :link href) node)))
       (list (list :view (etaf-doc-markdown--render-media
                          (if in-table 'table-image 'inline-image)
                          payload env)))))
    ('html
     (let ((media (and (plist-get env :table-cell)
                       (etaf-doc-markdown--inline-html-image node))))
       (if media
           (let* ((href (plist-get inherited :link))
                  (payload (if href (plist-put (copy-sequence media) :link href) media)))
             (list (list :view (etaf-doc-markdown--render-media 'table-image payload env))))
         (list (list :text (etaf-doc-markdown--stamp-text (plist-get node :text) node)
                     :props (plist-put (copy-sequence inherited) :muted t))))))
    (_ nil)))

(defun etaf-doc-markdown--flatten-inlines (nodes inherited env)
  "Return styled run entries for inline NODES in ENV.
INHERITED is the style attribute plist of the enclosing inline element."
  (cl-mapcan (lambda (node)
               (etaf-doc-markdown--flatten-one-inline node inherited env))
             nodes))

(defun etaf-doc-markdown--inline-runs (inlines env base)
  "Flatten INLINES into styled runs for ENV, merging equal adjacent runs."
  (let ((runs nil))
    (dolist (run (etaf-doc-markdown--flatten-inlines inlines base env))
      (let* ((previous (car runs))
             (text (plist-get run :text))
             (props (plist-get run :props))
             (merge (and previous
                         (not (plist-get previous :view))
                         (not (plist-get run :view))
                         (plist-get previous :text)
                         (equal (plist-get previous :props) props)
                         (not (string-suffix-p "\n" (plist-get previous :text)))
                         (not (string-prefix-p "\n" text)))))
        (if merge
            (setcar runs (plist-put previous :text
                                    (concat (plist-get previous :text) text)))
          (push run runs))))
    (nreverse runs)))

(defun etaf-doc-markdown--code-link (run env)
  "Return (URL . HELP) when code RUN links through ENV, or nil."
  (when-let* ((callback (plist-get env :code-link))
              (text (plist-get run :text))
              ((plist-get (plist-get run :props) :code)))
    (let ((link (funcall callback (substring-no-properties text))))
      (cond ((stringp link) (cons link link))
            ((and (consp link) (stringp (car link))) link)
            (t nil)))))

(defun etaf-doc-markdown--runs-view (inlines env base &optional extra)
  "Return ETAF children for INLINES in ENV with BASE attributes and EXTRA props."
  (let ((nodes nil))
    (dolist (run (etaf-doc-markdown--inline-runs inlines env base))
      (if-let* ((view (plist-get run :view)))
          (push view nodes)
        (let* ((attributes (plist-get run :props))
               (text (plist-get run :text))
               (code-link (etaf-doc-markdown--code-link run env))
               (props (let ((merged (copy-sequence extra))
                            (inline (etaf-doc-markdown--run-props attributes env)))
                        (while inline
                          (setq merged (plist-put merged (pop inline) (pop inline))))
                        merged))
               (url (or (plist-get attributes :link) (car code-link)))
               (help (or (cdr code-link) url))
               (open (plist-get env :open-link))
               (props (if url
                          (let* ((hover-p (etaf-doc-markdown--hover-p env))
                                 (result (append props
                                                 (list :role 'link :tab-index 0
                                                       :pointer 'hand :help-echo help)
                                                 (when hover-p
                                                   (list :hover-style
                                                         (list :background-color
                                                               (etaf-doc-markdown--env-color
                                                                env :accent-soft)))))))
                            (when (and code-link
                                       (not (plist-get attributes :no-underline)))
                              (setq result (plist-put
                                            result :text-decoration-line '(underline))))
                            (append result
                                    (list :on-press (when open
                                                      (lambda () (funcall open url))))))
                        props)))
          (push (etaf-node 'text props (list text)) nodes))))
    (nreverse nodes)))

;;; ---------------------------------------------------------------------------
;;; Inline plain-text width & segment estimation
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--inline-plain-text (node)
  "Return the rendered plain text contributed directly by inline NODE."
  (pcase (plist-get node :type)
    ('badge (concat " " (or (plist-get node :content) "") " "))
    ('kbd (concat " " (mapconcat #'identity (plist-get node :keys) "+") " "))
    ('emoji (or (plist-get node :char) (plist-get node :text) ""))
    ((or 'subscript 'superscript)
     (or (plist-get node :rendered) (plist-get node :text) ""))
    ('icon (etaf-doc-components-icon-text (plist-get node :name)))
    ('math (etaf-doc-markdown-math-text (or (plist-get node :text) "")))
    ('footnote-ref (format "[%s]" (or (plist-get node :number)
                                      (plist-get node :label)
                                      "")))
    ((or 'mark 'emph 'strong 'strike 'link 'autolink) "")
    ('image (or (plist-get node :alt) (plist-get node :url) ""))
    (_ (or (plist-get node :text) ""))))

(defun etaf-doc-markdown--inline-width (inlines)
  "Return the display width of the rendered text of INLINES and their children."
  (let ((width 0))
    (dolist (node inlines)
      (setq width (+ width
                     (string-width (etaf-doc-markdown--inline-plain-text node))
                     (etaf-doc-markdown--inline-width
                      (plist-get node :children)))))
    width))

(defconst etaf-doc-markdown--cell-min-width 12
  "Cap, in character cells, of a wide-character token's table floor.")

(defconst etaf-doc-markdown--cell-max-floor 32
  "Cap, in character cells, of one table column's unbreakable floor.")

(defun etaf-doc-markdown--token-width (token)
  "Return the floor TOKEN asks of its table column."
  (let ((width (string-width token))
        (wide (cl-some (lambda (char) (>= (char-width char) 2))
                       (string-to-list token))))
    (if wide (min etaf-doc-markdown--cell-min-width width) width)))

(defun etaf-doc-markdown--inline-segments (inlines)
  "Return unbreakable widths of rendered text for INLINES and their children."
  (let ((widths nil))
    (dolist (node inlines)
      (dolist (token (split-string (etaf-doc-markdown--inline-plain-text node)
                                   "[ \t\n]+" t))
        (push (etaf-doc-markdown--token-width token) widths))
      (setq widths (append (etaf-doc-markdown--inline-segments
                            (plist-get node :children))
                           widths)))
    widths))

(defun etaf-doc-markdown--cell-has-image-p (inlines)
  "Return non-nil when inline list INLINES contains an image or `<img>' tag."
  (cl-some (lambda (node)
             (or (eq (plist-get node :type) 'image)
                 (etaf-doc-markdown--inline-html-image node)
                 (etaf-doc-markdown--cell-has-image-p (plist-get node :children))))
           inlines))

(provide 'etaf-doc-markdown-inline-view)
;;; etaf-doc-markdown-inline-view.el ends here
