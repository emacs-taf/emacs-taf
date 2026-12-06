;;; etaf-ui-cues.el --- Zero-jitter dynamic visual key cues and Layer 3 strip -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Theme-derived visual key cues for ETAF's progressive keyboard model:
;;   - `etaf-key-cue'        : fixed-width keycap badge with Calm/Active/Flash/Hidden tones
;;   - `etaf-region-badge'   : reactive region corner badge `[g] 导航'
;;   - `etaf-number-gutter'  : constant 2ch list/item number gutter (`1 '..`9 ' / `▸ ' / `  ')
;;   - `etaf-action-strip'   : Layer 3 inline item-actions strip reusing `1'..`9'
;;
;; All colours derive from Theme tokens with invariant geometry and zero
;; `:font-size' overrides, so switching focus or flashing never shifts layout.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-style)

(defun etaf-ui-cue-state (&optional runtime)
  "Return the live reactive key-cue snapshot for RUNTIME, or nil.
Reading inside a Component render subscribes automatically to cue transitions
(region switches, viewport-relative 1-9 scroll rebinding, Layer 3 open/close
and flash pulse decay)."
  (let ((rt (or runtime
                (etaf-current-runtime)
                (etaf-runtime-for-buffer (current-buffer)))))
    (when (and rt (etaf-runtime-mounted-p rt))
      (let ((ref (etaf-key-cues-ref rt)))
        (when ref
          (etaf-value ref))))))

(defun etaf-ui--cue-tone-tokens (tone)
  "Return (:fg :bg :border :weight) Theme colors for key-cue TONE."
  (let ((tokens (etaf-ui--style-tokens
                 :ui-cue-inactive-bg :ui-cue-inactive-fg :ui-cue-inactive-border
                 :ui-cue-calm-bg :ui-cue-calm-fg :ui-cue-calm-border
                 :ui-cue-active-bg :ui-cue-active-fg :ui-cue-active-border
                 :ui-cue-flash-bg :ui-cue-flash-fg :ui-cue-flash-border
                 :ui-muted-fg :ui-border :ui-accent :ui-accent-fg :ui-accent-soft-bg)))
    (pcase tone
      ('flash
       (list :bg (or (plist-get tokens :ui-cue-flash-bg)
                     (plist-get tokens :ui-accent))
             :fg (or (plist-get tokens :ui-cue-flash-fg)
                     (plist-get tokens :ui-accent-fg) "#FFFFFF")
             :border (or (plist-get tokens :ui-cue-flash-border)
                         (plist-get tokens :ui-accent))
             :weight 'bold))
      ('active
       (list :bg (or (plist-get tokens :ui-cue-active-bg)
                     (plist-get tokens :ui-accent-soft-bg))
             :fg (or (plist-get tokens :ui-cue-active-fg)
                     (plist-get tokens :ui-accent))
             :border (or (plist-get tokens :ui-cue-active-border)
                         (plist-get tokens :ui-accent))
             :weight 'bold))
      ('calm
       (list :bg (plist-get tokens :ui-cue-calm-bg)
             :fg (or (plist-get tokens :ui-cue-calm-fg)
                     (plist-get tokens :ui-muted-fg))
             :border (or (plist-get tokens :ui-cue-calm-border)
                         (plist-get tokens :ui-border))
             :weight 'normal))
      ('hidden
       (list :bg nil :fg (plist-get tokens :ui-muted-fg) :border nil :weight 'normal))
      (_
       (list :bg (plist-get tokens :ui-cue-inactive-bg)
             :fg (or (plist-get tokens :ui-cue-inactive-fg)
                     (plist-get tokens :ui-muted-fg))
             :border (or (plist-get tokens :ui-cue-inactive-border)
                         (plist-get tokens :ui-border))
             :weight 'normal)))))

(defun etaf-ui--cue-string (value)
  "Resolve reactive VALUE to a display string."
  (let ((v (if (or (etaf-ref-p value) (etaf-computed-p value))
               (etaf-value value)
             value)))
    (cond ((null v) "")
          ((stringp v) v)
          (t (format "%s" v)))))

(defun etaf-ui--cue-pad-text (text cols)
  "Center or right-pad TEXT cleanly to exact visual width COLS."
  (let* ((s (or text ""))
         (w (string-width s)))
    (cond
     ((>= w cols) s)
     ((= (- cols w) 1) (concat s " "))
     (t (let* ((left (/ (- cols w) 2))
               (right (- cols w left)))
          (concat (make-string left ?\s) s (make-string right ?\s)))))))

;;;###autoload
(defun etaf-ui-region-border-color (region-id &optional default-border)
  "Return the reactive border color for REGION-ID (`flash', `active' or rest).
Falls back to DEFAULT-BORDER or `:ui-panel-border' when inactive."
  (let* ((snap (etaf-ui-cue-state))
         (selecting-p (and snap (not (plist-get snap :modal-p))
                           (plist-get snap :selecting-region-p)))
         (active-p (and snap
                        (not (plist-get snap :modal-p))
                        (eq (plist-get snap :active-region) region-id)))
         (flash-p (or selecting-p (and active-p (plist-get snap :flashing-p))))
         (tokens (etaf-ui--style-tokens
                  :ui-panel-border :ui-region-active-border
                  :ui-region-flash-border :ui-accent)))
    (cond
     (flash-p (or (plist-get tokens :ui-region-flash-border)
                  (plist-get tokens :ui-accent)
                  default-border))
     (active-p (or (plist-get tokens :ui-region-active-border)
                   (plist-get tokens :ui-accent)
                   default-border))
     (t (or default-border (plist-get tokens :ui-panel-border))))))

(etaf-define-component etaf-key-cue
    (&key shortcut (tone 'calm) width fallback (visible-p t))
  "Render a constant-width visual keycap badge without shifting layout.
SHORTCUT is the displayed key string (for example \"g\", \"1\", \"/\").
TONE is `inactive', `calm', `active', `flash', or `hidden'.
When VISIBLE-P is nil or TONE is `hidden', FALLBACK (or equal-width blanks)
occupies the exact same cell width so surrounding text never shifts."
  :render
  (let* ((kstr (etaf-ui--cue-string shortcut))
         (fstr (if fallback (etaf-ui--cue-string fallback) ""))
         (cols (cond
                ((integerp width) width)
                (t (max 3 (+ 2 (max (string-width kstr) (string-width fstr)))))))
         (shown (and visible-p (not (eq tone 'hidden))
                     (not (string-empty-p kstr))))
         (colors (etaf-ui--cue-tone-tokens (if shown tone 'hidden)))
         (display (if shown
                      (etaf-ui--cue-pad-text kstr cols)
                    (etaf-ui--cue-pad-text fstr cols))))
    (etaf-node
     'box
     (list :class (format "etaf-key-cue %s" (symbol-name (if shown tone 'hidden)))
           :width (list 'ch cols)
           :flex-shrink 0
           :background-color (plist-get colors :bg)
           :color (plist-get colors :fg)
           :font-weight (plist-get colors :weight))
     (list (etaf-node 'text nil (list display))))))

(etaf-define-component etaf-region-badge (&key region-id shortcut label)
  "Render a reactive region corner key badge (and optional LABEL) for REGION-ID.
Automatically switches tone among `inactive', `active', `flash' and dimmed
modal states using `etaf-ui-cue-state' without changing geometry."
  :render
  (let* ((snap (etaf-ui-cue-state))
         (regions (and snap (plist-get snap :regions)))
         (entry (and regions
                     (cl-find region-id regions
                              :key (lambda (r) (plist-get r :id)))))
         (kstr (or (and shortcut (etaf-ui--cue-string shortcut))
                   (and entry (plist-get entry :key))
                   ""))
         (lstr (when label (etaf-ui--cue-string label)))
         (selecting-p (and snap (not (plist-get snap :modal-p))
                           (plist-get snap :selecting-region-p)))
         (visible-p (or selecting-p
                        (if snap
                            (if (plist-member snap :regions-visible-p)
                                (plist-get snap :regions-visible-p)
                              (plist-get snap :visible-p))
                          t)))
         (modal-p (and snap (plist-get snap :modal-p)))
         (hold-p (and snap (eq (plist-get snap :mode) 'hold)))
         (active-p (and snap (not modal-p)
                        (eq (plist-get snap :active-region) region-id)))
         (flash-p (or selecting-p (and active-p (plist-get snap :flashing-p))))
         (tone (cond
                ((or (not visible-p) (string-empty-p kstr)) 'hidden)
                (modal-p 'inactive)
                ((and flash-p hold-p) 'active)
                (flash-p 'flash)
                ((and active-p hold-p) 'calm)
                (active-p 'active)
                (t 'inactive)))
         (tokens (etaf-ui--style-tokens :ui-fg :ui-muted-fg)))
    (etaf-node
     'flex
     (list :class "etaf-region-badge"
           :align-items 'center
           :flex-shrink 0
           :gap '((lh 0) (ch 1)))
     (delq
      nil
      (list
       (unless (string-empty-p kstr)
         (etaf-node 'etaf-key-cue
                    (list :shortcut kstr :tone tone :width 3 :visible-p visible-p)
                    nil))
       (when (and lstr (not (string-empty-p lstr)))
         (etaf-node 'text
                    (list :color (if active-p
                                     (plist-get tokens :ui-fg)
                                   (plist-get tokens :ui-muted-fg))
                          :font-weight (if active-p 'bold 'normal))
                    (list lstr))))))))

(etaf-define-component etaf-number-gutter (&key ref fallback (width 2))
  "Render a constant-width number gutter for list or menu item REF.
Shows live viewport-relative digit `1'..`9' when REF is numbered in the active
scope, `▸' when REF owns an open Layer 3 action strip, and equal-width blanks
(or FALLBACK) otherwise so row titles never shift horizontally."
  :render
  (let* ((snap (etaf-ui-cue-state))
         (visible-p (and snap (plist-get snap :visible-p)))
         (overlay-p (and snap (plist-get snap :overlay-p)))
         (modal-p (and snap (plist-get snap :modal-p)))
         (flash-p (and snap (plist-get snap :flashing-p)))
         (layer3-target (and snap (plist-get snap :layer3-target)))
         (is-l3 (and layer3-target (equal ref layer3-target))))
    (if (and overlay-p (not modal-p) (not is-l3) (null fallback))
        (etaf-node 'fragment nil nil)
      (let* ((num-entry (and visible-p (not layer3-target)
                             (not (and overlay-p (not modal-p)))
                             (cl-find ref (plist-get snap :numbers)
                                      :key (lambda (it) (plist-get it :ref))
                                      :test #'equal)))
             (digit (and num-entry (plist-get num-entry :digit)))
             (cols (max 2 (or width 2)))
             (tokens (etaf-ui--style-tokens
                      :ui-accent :ui-cue-calm-fg :ui-cue-active-fg :ui-cue-active-bg
                      :ui-cue-flash-bg :ui-cue-flash-fg :ui-muted-fg))
             (cell-text
              (cond
               (is-l3 (concat "▸" (make-string (max 0 (1- cols)) ?\s)))
               (digit (let ((s (number-to-string digit)))
                        (concat s (make-string (max 0 (- cols (length s))) ?\s))))
               (fallback (let ((s (etaf-ui--cue-string fallback)))
                           (if (>= (string-width s) cols)
                               s
                             (concat s (make-string (- cols (string-width s)) ?\s)))))
               (t (make-string cols ?\s))))
             (fg (cond
                  (is-l3 (plist-get tokens :ui-accent))
                  ((and digit flash-p) (or (plist-get tokens :ui-cue-flash-fg) "#FFFFFF"))
                  ((and digit modal-p) (or (plist-get tokens :ui-cue-active-fg)
                                           (plist-get tokens :ui-accent)))
                  (digit (or (plist-get tokens :ui-cue-calm-fg)
                             (plist-get tokens :ui-muted-fg)))
                  (t (plist-get tokens :ui-muted-fg))))
             (bg (cond
                  ((and digit flash-p)
                   (or (plist-get tokens :ui-cue-flash-bg)
                       (plist-get tokens :ui-accent)))
                  ((and digit modal-p)
                   (plist-get tokens :ui-cue-active-bg)))))
        (etaf-node
         'box
         (list :class "etaf-number-gutter"
               :width (list 'ch cols)
               :flex-shrink 0
               :color fg
               :background-color bg
               :font-weight (if (or is-l3 (and digit (or flash-p modal-p))) 'bold 'normal))
         (list (etaf-node 'text nil (list cell-text))))))))

(etaf-define-component etaf-action-strip (&key ref)
  "Render the Layer 3 inline action strip directly below REF when active.
When REF is nil, renders for whichever target currently owns Layer 3.
Reuses digits `1'..`9' exclusively while open, supports pointer activation of
every action pill, and shows an `ESC 返回' cue at the trailing edge."
  :render
  (let* ((snap (etaf-ui-cue-state))
         (target (and snap (plist-get snap :layer3-target)))
         (actions (and target (or (null ref) (equal ref target))
                       (plist-get snap :layer3-actions))))
    (when actions
      (let ((tokens (etaf-ui--style-tokens
                     :ui-fg :ui-muted-fg :ui-panel-hover-bg :ui-accent
                     :ui-danger-fg :ui-region-active-border)))
        (etaf-node
         'flex
         (list :class "etaf-action-strip"
               :width 'stretch
               :align-items 'center
               :background-color (plist-get tokens :ui-panel-hover-bg)
               :border (etaf-ui--style-border
                        (or (plist-get tokens :ui-region-active-border)
                            (plist-get tokens :ui-accent)))
               :padding '((lh 0) (ch 1))
               :gap '((lh 0) (ch 2)))
         (append
          (list (etaf-node 'text
                           (list :color (plist-get tokens :ui-accent)
                                 :font-weight 'bold)
                           (list "▎")))
          (mapcar
           (lambda (act)
             (let* ((digit (plist-get act :digit))
                    (label (plist-get act :label))
                    (danger (plist-get act :danger))
                    (tone (if (= digit 1) 'flash 'active)))
               (etaf-node
                'flex
                (list :class "etaf-action-strip-item"
                      :role 'button
                      :tab-index -1
                      :pointer 'arrow
                      :align-items 'center
                      :gap '((lh 0) (ch 1))
                      :on-press (let ((d digit))
                                  (lambda () (etaf-item-actions-trigger d))))
                (list
                 (etaf-node 'etaf-key-cue
                            (list :shortcut (number-to-string digit)
                                  :tone tone :width 3 :visible-p t)
                            nil)
                 (etaf-node 'text
                            (list :color (if danger
                                             (plist-get tokens :ui-danger-fg)
                                           (plist-get tokens :ui-fg))
                                  :font-weight 'bold)
                            (list label))))))
           actions)
          (list
           (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1) nil)
           (etaf-node 'text (list :color (plist-get tokens :ui-muted-fg))
                      (list "ESC 返回")))))))))

(defun etaf-ui--hint-bar-item (key label muted &optional active-p accent)
  "Build one compact `[KEY] LABEL' pair for `etaf-key-hint-bar'."
  (let ((cap (if (and (> (length key) 1)
                      (string-prefix-p "[" key)
                      (string-suffix-p "]" key))
                 key
               (format "[%s]" key))))
    (etaf-node
     'flex (list :align-items 'center :flex-shrink 0 :gap '((lh 0) (ch 1)))
     (list
      (etaf-node 'text
                 (list :color (if active-p (or accent muted) muted)
                       :font-weight (if active-p 'bold 'normal))
                 (list cap))
      (etaf-node 'text
                 (list :color (if active-p (or accent muted) muted)
                       :font-weight (if active-p 'bold 'normal))
                 (list label))))))

(etaf-define-component etaf-key-hint-bar
    (&key items (show-regions t) (show-numbers t) (show-core t))
  "Render a single-line reactive bottom keyboard hint bar from `etaf-ui-cue-state'.
Automatically adapts between Layer 3 action mode, modal scopes, and normal
navigation (showing live region direct keys, active `1~N' count, optional
application ITEMS, and compact core hints)."
  :render
  (let* ((snap (etaf-ui-cue-state))
         (mode (and snap (plist-get snap :mode)))
         (layer3 (and snap (plist-get snap :layer3-target)))
         (modal-p (and snap (plist-get snap :modal-p)))
         (selecting-p (and snap (plist-get snap :selecting-region-p)))
         (hide-bar (and snap (not layer3) (not modal-p) (not selecting-p)
                        (memq mode '(hold flash off)))))
    (if hide-bar
        (etaf-node 'fragment nil nil)
      (let* ((tokens (etaf-ui--style-tokens :ui-fg :ui-muted-fg :ui-accent
                                            :ui-panel-bg :ui-border))
             (muted (or (plist-get tokens :ui-muted-fg) "#687386"))
             (accent (or (plist-get tokens :ui-accent) "#2563EB"))
             (active-reg (and snap (plist-get snap :active-region)))
             (regions (and snap (plist-get snap :regions)))
             (numbers (and snap (plist-get snap :numbers)))
             (parts nil))
        (cond
         (layer3
          (let ((count (length (or (plist-get snap :layer3-actions) nil))))
            (push (etaf-ui--hint-bar-item (format "1~%d" (max 1 count))
                                          "执行动作" muted t accent)
                  parts)
            (push (etaf-ui--hint-bar-item "ESC" "返回列表" muted) parts)))
         (modal-p
          (when (and show-numbers numbers)
            (push (etaf-ui--hint-bar-item (format "1~%d" (length numbers))
                                          "直达" muted t accent)
                  parts))
          (push (etaf-ui--hint-bar-item "ESC" "关闭浮层" muted) parts)
          (when show-core
            (push (etaf-ui--hint-bar-item "?" "帮助" muted) parts)))
         (t
          (when (and show-regions regions)
            (dolist (reg regions)
              (when-let* ((k (plist-get reg :key)))
                (let* ((id (plist-get reg :id))
                       (lbl (or (plist-get reg :label) (symbol-name id))))
                  (push (etaf-ui--hint-bar-item
                         k lbl muted (eq id active-reg) accent)
                        parts)))))
          (when (and show-numbers numbers)
            (push (etaf-ui--hint-bar-item (format "1~%d" (length numbers))
                                          "直达" muted t accent)
                  parts))
          (dolist (it items)
            (let ((k (if (consp it)
                         (if (keywordp (car it)) (plist-get it :key) (car it))
                       nil))
                  (l (if (consp it)
                         (if (keywordp (car it)) (plist-get it :label) (cdr it))
                       nil)))
              (when (and (stringp k) (stringp l))
                (push (etaf-ui--hint-bar-item k l muted) parts))))
          (when show-core
            (push (etaf-ui--hint-bar-item
                   (or (and (boundp 'etaf-key-quick-jump)
                            (stringp etaf-key-quick-jump)
                            etaf-key-quick-jump)
                       "M-f")
                   "跳转" muted)
                  parts)
            (push (etaf-ui--hint-bar-item
                   (or (and (boundp 'etaf-key-palette-open)
                            (stringp etaf-key-palette-open)
                            etaf-key-palette-open)
                       ":")
                   "命令" muted)
                  parts)
            (push (etaf-ui--hint-bar-item
                   (or (and (boundp 'etaf-key-help-open)
                            (stringp etaf-key-help-open)
                            etaf-key-help-open)
                       "?")
                   "帮助" muted)
                  parts))))
        (etaf-node
         'flex
         (list :class "etaf-key-hint-bar"
               :width 'stretch
               :align-items 'center
               :flex-wrap 'nowrap
               :overflow 'hidden
               :gap '((lh 0) (ch 2))
               :color muted)
         (nreverse parts))))))

(provide 'etaf-ui-cues)
;;; etaf-ui-cues.el ends here
