;;; etaf-org-views-inline.el --- Shared view atoms, inline markup and table image rendering -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view rendering module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-theme)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-model)
(require 'etaf-org-env)

(declare-function etaf-ui-color-legible "etaf-ui" (color background &optional ratio))
(declare-function etaf-ui-color-contrast "etaf-ui" (first second))
(declare-function etaf-org--mix-color "etaf-org-theme" (first second ratio))

(defconst etaf-org--measure-gutter 2
  "Character cells kept blank on each side of the reading measure.")

(defconst etaf-org--day-names
  '(("Mon" . "周一") ("Tue" . "周二") ("Wed" . "周三") ("Thu" . "周四")
    ("Fri" . "周五") ("Sat" . "周六") ("Sun" . "周日"))
  "English day abbreviations mapped to the Chinese label the preview shows.")

(defconst etaf-org--icon-glyphs
  '(("check" . "✓") ("cross" . "✕") ("warn" . "⚠") ("info" . "ℹ")
    ("star" . "★") ("spark" . "✦") ("bolt" . "⚡") ("clock" . "◷")
    ("book" . "▤") ("file" . "▪") ("folder" . "▸") ("link" . "↗")
    ("lock" . "⛨") ("tag" . "#") ("play" . "▶") ("code" . "<>"))
  "Built-in inline icon tokens for `[[icon:...]]' micro-widgets.")

;;; ---------------------------------------------------------------------------
;;; Shared helpers
;;; ---------------------------------------------------------------------------

(defun etaf-org--color (env key)
  "Return ENV's palette color for semantic KEY."
  (etaf-org--env-color env key))

(defun etaf-org--scaled (factor)
  "Return heading scale FACTOR clamped to a sensible range."
  (max 1.0 (min 4.0 factor)))

(defun etaf-org--mono ()
  "Return the theme's optional `:font-mono' family, or nil for unified body font."
  (etaf-org--mono-family))

(defun etaf-org--spacer (&optional lines)
  "Return an empty spacer Box LINES lines tall."
  (etaf-node 'box (list :height (list 'lh (or lines 1))) nil))

(defun etaf-org--rule (_env &optional spacing)
  "Return a hairline divider, separated from its neighbours by SPACING lines."
  (etaf-node 'etaf-divider
             (list :orientation 'horizontal
                   :margin-top (list 'lh (or spacing 1))
                   :margin-bottom (list 'lh (or spacing 1)))
             nil))

(defun etaf-org--chip (env text ink background &optional bold)
  "Return a standard-height semantic chip for TEXT in ENV."
  (etaf-node 'box
             (list :background-color (etaf-org--color env background)
                   :color (etaf-org--color env ink)
                   :width 'max-content
                   :flex-shrink 0
                   :padding-left '(ch 1)
                   :padding-right '(ch 1))
             (list (etaf-node 'text (list :font-weight (if bold 'bold 'normal))
                              (list text)))))

(defun etaf-org--heading-size (level &optional env)
  "Return the heading scale ratio for LEVEL (1..4 scaled, 5+ body size).
When ENV has `:line-grid' non-nil, keeps `1.0' body metrics."
  (if (and env (plist-get env :line-grid))
      1.0
    (etaf-org--scaled (pcase level
                        (1 2.00)
                        (2 1.50)
                        (3 1.25)
                        (4 1.10)
                        (_ 1.00)))))

(defun etaf-org--heading-ink (level)
  "Return the palette key a LEVEL heading is written in."
  (if (<= level 4) :heading :muted))

(defun etaf-org--heading-gap (_env _level)
  "Return one body line above a heading."
  (list 'lh 1.0))

(defun etaf-org--act (env key &rest args)
  "Call ENV's action KEY with ARGS, when present."
  (when-let* ((actions (plist-get env :actions))
              (fn (plist-get actions key)))
    (apply fn args)))

(defun etaf-org--make-node-env (node block env &optional state-ref section)
  "Build an `etaf-org-env' struct for NODE/BLOCK inside legacy ENV."
  (etaf-org-env-create
   :session (plist-get env :session)
   :node node
   :width (or (plist-get env :width) 88)
   :state (or state-ref (plist-get env :block-state))
   :state-scope (plist-get env :state-scope)
   :palette (plist-get env :palette)
   :theme (plist-get env :theme)
   :block block
   :slot (plist-get env :slot)
   :section (or section
                (plist-get env :section)
                (plist-get (plist-get env :slot) :section))
   :legacy-env env))

(defun etaf-org--copy-to-kill-ring (text &optional label)
  "Save TEXT to `kill-ring' and report LABEL."
  (kill-new (or text ""))
  (message "已复制%s" (if label (concat "：" label) "")))

;;; ---------------------------------------------------------------------------
;;; Inline rendering
;;; ---------------------------------------------------------------------------

(defun etaf-org--format-stamp-part (part)
  "Format one timestamp PART plist."
  (when part
    (let* ((day-raw (plist-get part :day))
           (day (or (and day-raw (cdr (assoc day-raw etaf-org--day-names)))
                    (and day-raw (not (string-empty-p day-raw)) day-raw)))
           (hh (plist-get part :hh))
           (mm (plist-get part :mm))
           (end-hh (plist-get part :end-hh))
           (end-mm (plist-get part :end-mm))
           (time (if hh
                     (format " %02d:%02d%s" hh (or mm 0)
                             (if end-hh (format "-%02d:%02d" end-hh (or end-mm 0)) ""))
                   "")))
      (format "%04d-%02d-%02d%s%s"
              (plist-get part :y) (plist-get part :m) (plist-get part :d)
              (if day (concat " " day) "") time))))

(defun etaf-org--timestamp-text (stamp)
  "Return STAMP formatted for reading (including date ranges, delays, diary)."
  (if (plist-get stamp :diary)
      (or (plist-get stamp :expr) (plist-get stamp :raw) "")
    (let* ((start (etaf-org--format-stamp-part (plist-get stamp :start)))
           (end-stamp (plist-get stamp :end))
           (end (and end-stamp (etaf-org--format-stamp-part (plist-get end-stamp :start))))
           (repeater (or (plist-get stamp :repeater) ""))
           (warning (or (plist-get stamp :warning) "")))
      (concat (or start "")
              (if end (concat " → " end) "")
              (if (string-empty-p repeater) "" (concat " " repeater))
              (if (string-empty-p warning) "" (concat " " warning))))))

(defun etaf-org--emphasis-props (marker)
  "Return the style props of an emphasis MARKER."
  (pcase marker
    ("*" (list :font-weight 'bold))
    ("/" (list :font-style 'italic))
    ("_" (list :text-decoration-line '(underline)))
    ("+" (list :text-decoration-line '(line-through)))
    (_ nil)))

(defun etaf-org--format-citation-entry (key bib style &optional prefix suffix)
  "Format a single citation KEY from BIB according to STYLE with affixes."
  (let* ((entry (and (hash-table-p bib) (gethash key bib)))
         (au (when entry (or (plist-get entry :author) key)))
         (short (when au (string-trim (car (split-string au " and \\|,\\|;" t)))))
         (yr (when entry (plist-get entry :year)))
         (has-yr (and yr (not (string-empty-p yr))))
         (core (cond
                ((null entry) (concat "@" key))
                ((member style '("t" "text"))
                 (if has-yr (format "%s (%s)" short yr) short))
                ((member style '("n" "noauthor" "na"))
                 (if has-yr yr short))
                ((member style '("a" "author")) short)
                (t (if has-yr (format "%s, %s" short yr) short)))))
    (concat (if (and prefix (not (string-empty-p prefix))) (concat prefix " ") "")
            core
            (if (and suffix (not (string-empty-p suffix))) (concat ", " suffix) ""))))

(defun etaf-org--format-citation-label (node env)
  "Format citation NODE using ENV's `:bibliography', honoring style and affixes."
  (let* ((keys (plist-get node :keys))
         (items (plist-get node :items))
         (style-raw (plist-get node :style))
         (style (and (stringp style-raw)
                     (downcase (car (split-string style-raw "/" t)))))
         (g-pre (plist-get node :prefix))
         (g-suf (plist-get node :suffix))
         (bib (plist-get env :bibliography))
         (has-bib (and (hash-table-p bib) (> (hash-table-count bib) 0))))
    (if has-bib
        (let* ((parts
                (if items
                    (mapcar (lambda (it)
                              (etaf-org--format-citation-entry
                               (plist-get it :key) bib style
                               (plist-get it :prefix) (plist-get it :suffix)))
                            items)
                  (mapcar (lambda (k) (etaf-org--format-citation-entry k bib style))
                          keys)))
               (inner (concat
                       (if (and g-pre (not (string-empty-p g-pre))) (concat g-pre " ") "")
                       (string-join parts "; ")
                       (if (and g-suf (not (string-empty-p g-suf))) (concat ", " g-suf) ""))))
          (if (member style '("t" "text" "b" "bare" "a" "author"))
              inner
            (format "(%s)" inner)))
      (mapconcat (lambda (key) (concat "@" key)) keys " "))))

(defun etaf-org--inline-widget-entry (node env inherited)
  "Render an `inline-widget' AST NODE into an inline entry for ENV."
  (let* ((scheme (plist-get node :scheme))
         (payload (or (plist-get node :payload) ""))
         (label (plist-get node :label))
         (shown (or label payload))
         (session (plist-get env :session))
         (hover (etaf-org--hover-fill env)))
    (pcase scheme
      ('kbd
       (list :text (format " %s " shown)
             :props (append (list :background-color (etaf-org--color env :panel2)
                                  :color (etaf-org--color env :ink)
                                  :font-family (etaf-org--mono)
                                  :font-weight 'bold)
                            inherited)))
      ('badge
       (let* ((parts (split-string payload ":" t))
              (tone (intern (downcase (or (car parts) "primary"))))
              (txt (or label (string-join (cdr parts) ":") payload))
              (fg (pcase tone
                    ('success (etaf-org--color env :ok))
                    ('warning (etaf-org--color env :warn))
                    ('danger (etaf-org--color env :danger))
                    ('important (etaf-org--color env :important))
                    ('neutral (etaf-org--color env :muted))
                    (_ (etaf-org--color env :accent))))
              (bg (pcase tone
                    ('success (etaf-org--color env :ok-soft))
                    ('warning (etaf-org--color env :warn-soft))
                    ('danger (etaf-org--color env :danger-soft))
                    ('important (etaf-org--color env :important-soft))
                    ('neutral (etaf-org--color env :panel2))
                    (_ (etaf-org--color env :accent-soft)))))
         (list :text (format " %s " txt)
               :props (append (list :color fg :background-color bg :font-weight 'bold)
                              inherited))))
      ('sym
       (list :text shown
             :props (append (list :color (etaf-org--color env :accent)
                                  :background-color (etaf-org--color env :panel2)
                                  :font-family (etaf-org--mono))
                            inherited)
             :press (lambda ()
                      (when (and session (fboundp 'etaf-org--peek-symbol))
                        (etaf-org--peek-symbol session payload)))
             :hover hover
             :data-target (concat "sym:" payload)
             :help (format "查看符号：%s（点击或 K 速览）" payload)))
      ('color
       (let ((hex (if (string-prefix-p "#" payload) payload (concat "#" payload))))
         (list :text (format "■ %s" shown)
               :props (append (list :color (if (string-match-p "\\`#[0-9a-fA-F]\\{3,8\\}\\'" hex)
                                               hex
                                             (etaf-org--color env :accent))
                                    :font-family (etaf-org--mono))
                              inherited))))
      ('spoiler
       (let* ((skey (format "spw-%d" (sxhash shown)))
              (revealed (or (plist-get env :spoilers-revealed)
                            (member skey (plist-get env :revealed-spoilers))))
              (txt (if revealed shown (make-string (max 4 (min 16 (string-width shown))) ?▓))))
         (list :text txt
               :props (append (list :background-color (etaf-org--color env :panel2)
                                    :color (if revealed
                                               (etaf-org--color env :ink)
                                             (etaf-org--color env :muted)))
                              inherited)
               :press (lambda () (etaf-org--act env :toggle-spoiler skey))
               :hover hover
               :help (if revealed "隐藏剧透内容" "点击显示剧透内容（S 键全局切换）"))))
      ('icon
       (list :text (or (cdr (assoc (downcase payload) etaf-org--icon-glyphs))
                       (format "[%s]" payload))
             :props (append (list :color (etaf-org--color env :accent)) inherited)))
      ('abbr
       (let ((exp (or (cdr (assoc payload (plist-get env :abbreviations)))
                      label payload)))
         (list :text (or label payload)
               :props (append (list :text-decoration-line '(underline)
                                    :color (etaf-org--color env :ink))
                              inherited)
               :help (format "%s：%s" payload exp))))
      ((or 'roam 'denote)
       (list :text (format "◇ %s" shown)
             :props (append (list :color (etaf-org--color env :link)
                                  :text-decoration-line '(underline))
                            inherited)
             :press (lambda ()
                      (etaf-org--act env :open (format "%s:%s" scheme payload)))
             :hover hover
             :help (format "%s 笔记：%s" scheme payload)))
      (_
       (list :text shown :props inherited)))))

(defun etaf-org--inline-spoiler-entry (node env inherited hover spoilers-revealed)
  "Build one styled entry for spoiler NODE in ENV."
  (let* ((plain (etaf-org-inline-plain-text (plist-get node :children)))
         (skey (format "sp-%d" (sxhash plain)))
         (open (or spoilers-revealed
                   (member skey (plist-get env :revealed-spoilers))))
         (shown (if open
                    plain
                  (make-string (max 4 (min 18 (string-width plain))) ?▓))))
    (list :text shown
          :props (append (list :background-color (etaf-org--color env :panel2)
                               :color (if open
                                          (etaf-org--color env :ink)
                                        (etaf-org--color env :muted)))
                         inherited)
          :press (lambda () (etaf-org--act env :toggle-spoiler skey))
          :hover hover
          :help (if open "点击隐藏剧透" "点击展开剧透（S 键全局切换）"))))

(defun etaf-org--inline-link-entry (node env inherited hover)
  "Build one styled entry for link NODE in ENV."
  (let* ((media (plist-get node :media))
         (in-table (plist-get env :table-cell))
         (target (plist-get node :target))
         (desc (plist-get node :desc))
         (text (if desc (etaf-org-inline-plain-text desc) target))
         (session (plist-get env :session))
         (img-ok (and media (eq (plist-get media :kind) 'image)
                      (plist-get media :exists) (plist-get media :path))))
    (cond
     ((and in-table img-ok)
      (list :view (etaf-org--table-image-view media env)))
     (img-ok
      (let ((mpath (plist-get media :path))
            (malt (or (and desc text) (file-name-nondirectory (plist-get media :path)))))
        (list :text (format "🖼 %s" malt)
              :props (append (list :color (etaf-org--color env :accent)
                                   :background-color (etaf-org--color env :panel2))
                             inherited)
              :press (lambda ()
                       (if (and session (fboundp 'etaf-org--activate-media))
                           (etaf-org--activate-media session 'image mpath malt nil)
                         (etaf-org--act env :open target)))
              :hover hover
              :data-target target
              :help (format "%s（点击放大查看）" malt))))
     (t
      (list :text text
            :props (append (list :color (etaf-org--color env :link)
                                 :text-decoration-line '(underline))
                           inherited)
            :press (lambda () (etaf-org--act env :open target))
            :hover hover
            :data-target target
            :help (format "%s（RET 打开 / K 速览）" target))))))

(defun etaf-org--inline-citation-entry (node env inherited hover)
  "Build one styled entry for citation NODE in ENV."
  (let* ((keys (plist-get node :keys))
         (first-key (car keys))
         (label (etaf-org--format-citation-label node env))
         (session (plist-get env :session)))
    (list :text label
          :props (append (list :color (etaf-org--color env :accent)
                               :background-color (etaf-org--color env :panel))
                         inherited)
          :press (when first-key
                   (lambda ()
                     (when (and session (fboundp 'etaf-org--peek-citation))
                       (etaf-org--peek-citation session first-key))))
          :hover hover
          :data-target (when first-key (concat "cite:" first-key))
          :help (format "查看参考文献 %s" (string-join keys ", ")))))

(defun etaf-org--inline-leaf-entry (node env inherited hover spoilers-revealed)
  "Build a single non-recursive styled entry for inline NODE in ENV."
  (pcase (plist-get node :type)
    ('text (list :text (or (plist-get node :text) "") :props inherited))
    ('spoiler
     (etaf-org--inline-spoiler-entry node env inherited hover spoilers-revealed))
    ('code
     (let* ((fs (plist-get inherited :font-size))
            (scaled-p (and (numberp fs) (> fs 1.05)))
            (code-props
             (if scaled-p
                 (list :color (etaf-org--color env :accent)
                       :font-family (etaf-org--mono))
               (list :background-color (etaf-org--color env :panel2)
                     :font-family (etaf-org--mono)))))
       (list :text (or (plist-get node :text) "")
             :props (append code-props inherited))))
    ('inline-widget (etaf-org--inline-widget-entry node env inherited))
    ('link (etaf-org--inline-link-entry node env inherited hover))
    ('timestamp
     (list :text (etaf-org--timestamp-text node)
           :props (append (list :color (etaf-org--color
                                        env (if (plist-get node :active) :date :muted))
                                :font-family (etaf-org--mono))
                          inherited)))
    ('footnote-ref
     (let ((label (plist-get node :label)))
       (list :text (format "[%d]" (plist-get node :number))
             :props (append (list :color (etaf-org--color env :link)
                                  :font-weight 'bold)
                            inherited)
             :press (lambda () (etaf-org--act env :footnote label))
             :hover hover
             :data-target (concat "fn:" label)
             :help (format "跳到脚注 %s（K 速览）" label))))
    ((or 'entity 'subsup)
     (list :text (or (plist-get node :text) "") :props inherited))
    ('statistics-cookie
     (list :text (plist-get node :text)
           :props (append (list :color (etaf-org--color env :muted)
                                :font-family (etaf-org--mono))
                          inherited)))
    ('citation (etaf-org--inline-citation-entry node env inherited hover))
    ('latex-fragment
     (let ((math-ink (or (etaf-org--mix-color
                          (etaf-org--color env :ink)
                          (etaf-org--color env :accent) 0.22)
                         (etaf-org--color env :ink))))
       (list :text (plist-get node :text)
             :props (append (list :color math-ink :font-style 'italic :translate 'no)
                            inherited))))
    ((or 'inline-src 'export-snippet)
     (list :text (or (plist-get node :text) "")
           :props (append (list :background-color (etaf-org--color env :panel2)
                                :font-family (etaf-org--mono))
                          inherited)))
    ('break (list :text "\n" :props inherited))
    ('target
     (let ((name (or (plist-get node :name) "")))
       (if (plist-get node :radio)
           (list :text (concat "◆ " name)
                 :props (append (list :color (etaf-org--color env :faint)
                                      :font-family (etaf-org--mono))
                                inherited))
         (list :text name
               :press (lambda () (etaf-org--act env :target name))
               :hover hover
               :data-target (concat "target:" name)
               :help (format "跳到目标：%s" name)
               :props (append (list :color (etaf-org--color env :link)
                                    :text-decoration-line '(underline))
                              inherited)))))
    (_ (when-let* ((text (plist-get node :text)))
         (list :text text :props inherited)))))

(defun etaf-org--inline-entries (inlines env &optional inherited)
  "Flatten INLINES into styled entries for ENV."
  (let ((result nil)
        (hover (etaf-org--hover-fill env))
        (spoilers-revealed (plist-get env :spoilers-revealed)))
    (dolist (node inlines)
      (pcase (plist-get node :type)
        ('emphasis
         (setq result
               (append
                (nreverse
                 (etaf-org--inline-entries
                  (plist-get node :children) env
                  (append (etaf-org--emphasis-props (plist-get node :marker))
                          inherited)))
                result)))
        ('mark
         (setq result
               (append
                (nreverse
                 (etaf-org--inline-entries
                  (plist-get node :children) env
                  (append (list :background-color (etaf-org--color env :warn-soft)
                                :color (etaf-org--color env :ink))
                          inherited)))
                result)))
        (_
         (when-let* ((entry (etaf-org--inline-leaf-entry
                             node env inherited hover spoilers-revealed)))
           (push entry result)))))
    (nreverse result)))

(defun etaf-org--merge-entries (entries)
  "Merge adjacent non-interactive text ENTRIES sharing identical style."
  (let ((result nil))
    (dolist (entry entries)
      (let ((previous (car result)))
        (if (and previous
                 (not (plist-get previous :view))
                 (not (plist-get entry :view))
                 (null (plist-get previous :press))
                 (null (plist-get entry :press))
                 (null (plist-get previous :help))
                 (null (plist-get entry :help))
                 (equal (plist-get previous :props) (plist-get entry :props)))
            (setcar result (plist-put previous :text
                                      (concat (plist-get previous :text)
                                              (plist-get entry :text))))
          (push entry result))))
    (nreverse result)))

(defun etaf-org--dedup-props (props)
  "Return plist PROPS with duplicate keys removed, keeping the first value."
  (let ((seen nil)
        (out nil)
        (rest props))
    (while rest
      (let ((k (pop rest))
            (v (pop rest)))
        (unless (memq k seen)
          (push k seen)
          (push k out)
          (push v out))))
    (nreverse out)))

(defun etaf-org--entries-nodes (entries)
  "Turn merged ENTRIES into ETAF text nodes."
  (mapcar
   (lambda (entry)
     (if (plist-get entry :view)
         (plist-get entry :view)
       (etaf-node 'text
                  (etaf-org--dedup-props
                   (append (plist-get entry :props)
                           (when (plist-get entry :help)
                             (list :help-echo (plist-get entry :help)))
                           (when (plist-get entry :data-target)
                             (list :attributes (list (cons 'target (plist-get entry :data-target)))))
                           (when (plist-get entry :press)
                             (append
                              (list :on-press (plist-get entry :press)
                                    :role 'button :tab-index 0 :pointer 'hand)
                              (when (plist-get entry :hover)
                                (list :hover-style
                                      (list :background-color (plist-get entry :hover))))))))
                  (list (plist-get entry :text)))))
   entries))

(defun etaf-org--inline-nodes (inlines env &optional inherited)
  "Return INLINES as ETAF text nodes for ENV."
  (etaf-org--entries-nodes
   (etaf-org--merge-entries
    (etaf-org--inline-entries inlines env inherited))))

(defun etaf-org--runs-box (inlines env &optional props)
  "Return a wrapping paragraph Box of INLINES in ENV with PROPS."
  (let ((align (plist-get env :text-align)))
    (etaf-node 'box
               (append (list :width 'stretch :wrap-mode 'word)
                       (when align (list :text-align align))
                       props)
               (etaf-org--inline-nodes inlines env))))

;;; ---------------------------------------------------------------------------
;;; Images & Videos (metric-safe via `etaf-org--cell-metrics')
;;; ---------------------------------------------------------------------------

(defun etaf-org--attr-columns (value env)
  "Return VALUE as a column count in ENV, or nil."
  (when-let* ((text (cond ((numberp value) (number-to-string value))
                          ((stringp value) value)))
              ((string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)?%?\\'" text)))
    (let* ((number (string-to-number text))
           (percent (string-suffix-p "%" text))
           (cw (car (etaf-org--cell-metrics))))
      (max 4 (round (if percent
                        (* (or (plist-get env :width) 92) (/ number 100.0))
                      (/ number (float (max 1 cw)))))))))

(defun etaf-org--attr-rows (value)
  "Return VALUE as a row count, or nil."
  (when-let* ((text (cond ((numberp value) (number-to-string value))
                          ((stringp value) value)))
              ((string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'" text)))
    (let ((ch (cdr (etaf-org--cell-metrics))))
      (max 1 (round (/ (string-to-number text) (float (max 1 ch))))))))

(defconst etaf-org--table-image-max-rows 16
  "Maximum character-row height for an image rendered inside an Org table cell.")

(defun etaf-org--table-image-view (media env)
  "Return the fitted image View for table cell MEDIA in ENV."
  (let* ((path (plist-get media :path))
         (kind (or (plist-get media :kind) 'image))
         (alt (plist-get media :alt))
         (cell-w (max 4 (or (plist-get env :table-cell-width) 20)))
         (pixels (and (plist-get media :width) (plist-get media :height)
                      (cons (plist-get media :width) (plist-get media :height))))
         (cell (etaf-org--cell-metrics))
         (grid (if pixels
                   (etaf-media-fit-grid pixels cell-w etaf-org--table-image-max-rows
                                        :cell-width (car cell)
                                        :cell-height (cdr cell))
                 (cons (min cell-w 20) 8)))
         (cross (pcase (plist-get env :table-cell-align)
                  ('center 'center)
                  ('right 'end)
                  (_ 'start)))
         (session (plist-get env :session)))
    (etaf-node 'column
               (list :width 'stretch
                     :cross-align cross
                     :margin '((lh 1) (ch 0))
                     :item-gap '(lh 0))
               (list
                (etaf-node 'image
                           (list :src path
                                 :columns (car grid) :rows (cdr grid)
                                 :adapter 'auto
                                 :role 'button :tab-index 0 :pointer 'hand
                                 :on-press (lambda ()
                                             (if (and session (fboundp 'etaf-org--activate-media))
                                                 (etaf-org--activate-media
                                                  session kind path alt (eq kind 'animation))
                                               (etaf-org--act env :open-file path)))
                                 :help-echo (format "%s（点击或按 RET 放大查看）"
                                                    (or alt (file-name-nondirectory path))))
                           nil)))))

(defun etaf-org--render-block (block env)
  "Render BLOCK in ENV via `etaf-org--block-view-fn'."
  (when (functionp etaf-org--block-view-fn)
    (funcall etaf-org--block-view-fn block env)))

(defun etaf-org--render-blocks (blocks env)
  "Return rendered Views for BLOCKS in ENV via `etaf-org--block-view-fn'."
  (let (views)
    (dolist (block blocks)
      (when-let* ((view (etaf-org--render-block block env)))
        (push view views)))
    (nreverse views)))

(setq etaf-org--act-fn #'etaf-org--act)

(provide 'etaf-org-views-inline)
;;; etaf-org-views-inline.el ends here
