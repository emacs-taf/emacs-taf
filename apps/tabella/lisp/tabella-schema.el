;;; tabella-schema.el --- Dynamic property schema, visibility, and type conversion -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Defines Tabella's 9 Phase-1 property types, 7 semantic tones, 3-group status
;; model, AppFlowy-inspired 3-state field visibility, and AFFiNE-inspired
;; lossless column type conversions.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defconst tabella-property-types
  '(("title"        . (:label "标题"   :icon "Aa" :default ""))
    ("text"         . (:label "文本"   :icon "≡"  :default nil))
    ("number"       . (:label "数字"   :icon "#"  :default nil))
    ("select"       . (:label "单选"   :icon "▾"  :default nil))
    ("multi_select" . (:label "多选"   :icon "#"  :default nil))
    ("status"       . (:label "状态"   :icon "◉"  :default "Todo"))
    ("date"         . (:label "日期"   :icon "◷"  :default nil))
    ("checkbox"     . (:label "勾选"   :icon "☑"  :default :false))
    ("url"          . (:label "链接"   :icon "↗"  :default nil)))
  "Phase 1 dynamic property type catalog.")

(defconst tabella-semantic-tones
  '("muted" "info" "accent" "ok" "warn" "danger" "important")
  "Semantic option colour role names mapped via `tabella-tone-colors'.")

(defconst tabella-status-groups
  '("todo" "in_progress" "done")
  "Ordered status group names.")

(defconst tabella-visibility-states
  '("always_shown" "hide_when_empty" "always_hidden")
  "Three-state per-view field visibility.")

(defun tabella-schema-type-info (type)
  "Return metadata plist for property TYPE string."
  (or (cdr (assoc type tabella-property-types))
      (cdr (assoc "text" tabella-property-types))))

(defun tabella-schema-type-icon (type)
  "Return compact glyph icon for property TYPE."
  (plist-get (tabella-schema-type-info type) :icon))

(defun tabella-schema-valid-key-p (key)
  "Return non-nil if KEY is a valid user Base property key."
  (and (stringp key)
       (not (string-prefix-p "tabella." key))
       (string-match-p "\\`[a-z][a-z0-9_-]\\{0,39\\}\\'" key)))

(defun tabella-schema-properties (base)
  "Return ordered list of property alists from BASE."
  (or (alist-get 'properties base) nil))

(defun tabella-schema-find-property (base key)
  "Find property alist matching KEY (key or name) in BASE."
  (let ((kstr (cond ((stringp key) key)
                    ((symbolp key) (string-remove-prefix ":" (symbol-name key)))
                    (t (format "%s" key)))))
    (or (seq-find (lambda (prop) (equal (alist-get 'key prop) kstr))
                  (tabella-schema-properties base))
        (seq-find (lambda (prop)
                    (and (stringp (alist-get 'name prop))
                         (string-equal-ignore-case (alist-get 'name prop) kstr)))
                  (tabella-schema-properties base)))))

(defun tabella-schema-find-option (prop name)
  "Find option alist matching NAME in PROP's options."
  (seq-find (lambda (opt) (equal (alist-get 'name opt) name))
            (alist-get 'options prop)))

(defun tabella-schema-option-tone (prop name)
  "Return semantic tone string for option NAME in PROP."
  (or (alist-get 'tone (tabella-schema-find-option prop name))
      "muted"))

(defun tabella-schema-status-group (prop name)
  "Return status group string (todo/in_progress/done) for NAME in PROP."
  (or (alist-get 'group (tabella-schema-find-option prop name))
      "todo"))

(defun tabella-schema-default-value (prop)
  "Return default value for property definition PROP."
  (let ((type (alist-get 'type prop)))
    (pcase type
      ("title" "")
      ("checkbox" :false)
      ("status"
       (or (alist-get 'name (car (alist-get 'options prop))) "Todo"))
      (_ nil))))

(defun tabella-schema-normalize-value (prop val)
  "Coerce VAL into canonical internal representation for PROP."
  (let ((type (alist-get 'type prop)))
    (pcase type
      ("title"
       (if (stringp val) (string-trim val) (if val (format "%s" val) "")))
      ("text"
       (cond
        ((null val) nil)
        ((stringp val) (let ((s (string-trim val))) (unless (string-empty-p s) s)))
        (t (format "%s" val))))
      ("url"
       (cond
        ((null val) nil)
        ((stringp val) (let ((s (string-trim val))) (unless (string-empty-p s) s)))
        (t (format "%s" val))))
      ("number"
       (cond
        ((numberp val) val)
        ((and (stringp val)
              (string-match-p "\\`-?[0-9]+\\(\\.[0-9]+\\)?\\'" (string-trim val)))
         (string-to-number (string-trim val)))
        (t nil)))
      ("checkbox"
       (if (or (eq val t) (equal val "true") (equal val 1)) t :false))
      ("select"
       (cond
        ((null val) nil)
        ((stringp val) (let ((s (string-trim val))) (unless (string-empty-p s) s)))
        ((listp val) (and (car val) (format "%s" (car val))))
        (t (format "%s" val))))
      ("status"
       (let ((s (cond
                 ((stringp val) (string-trim val))
                 ((and val (not (eq val :false))) (format "%s" val))
                 (t ""))))
         (if (string-empty-p s)
             (tabella-schema-default-value prop)
           s)))
      ("multi_select"
       (cond
        ((null val) nil)
        ((listp val)
         (seq-uniq (delq nil
                         (mapcar (lambda (x)
                                   (let ((s (string-trim (format "%s" x))))
                                     (unless (string-empty-p s) s)))
                                 val))
                   #'equal))
        ((stringp val)
         (let ((s (string-trim val)))
           (unless (string-empty-p s)
             (seq-uniq (split-string s "," t "[ \t]+") #'equal))))
        (t (list (format "%s" val)))))
      ("date"
       (cond
        ((null val) nil)
        ((and (stringp val)
              (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'"
                              (string-trim val)))
         (string-trim val))
        (t nil)))
      (_ val))))

(defun tabella-schema-empty-value-p (prop val)
  "Return non-nil when VAL is considered empty for PROP."
  (let ((type (alist-get 'type prop)))
    (pcase type
      ("checkbox" nil)
      ("multi_select" (null val))
      (_ (or (null val)
             (and (stringp val) (string-empty-p (string-trim val))))))))

(defun tabella-schema-convert-value (from-type to-type val &optional target-prop)
  "Losslessly convert cell VAL from FROM-TYPE to TO-TYPE when possible."
  (let ((prop (or target-prop (list (cons 'type to-type)))))
    (cond
     ((equal from-type to-type) (tabella-schema-normalize-value prop val))
     ((equal to-type "text")
      (cond
       ((null val) nil)
       ((eq val t) "true")
       ((eq val :false) "false")
       ((listp val) (mapconcat (lambda (x) (format "%s" x)) val ", "))
       (t (format "%s" val))))
     ((equal to-type "number")
      (tabella-schema-normalize-value prop val))
     ((equal to-type "multi_select")
      (tabella-schema-normalize-value prop val))
     ((member to-type '("select" "status"))
      (tabella-schema-normalize-value
       prop
       (if (listp val) (car val) val)))
     ((equal to-type "checkbox")
      (if (or (eq val t) (equal val "true") (equal val "yes") (equal val "1")
              (and (numberp val) (not (zerop val))))
          t
        :false))
     ((equal to-type "date")
      (tabella-schema-normalize-value prop val))
     ((equal to-type "url")
      (tabella-schema-normalize-value prop val))
     (t nil))))

(defun tabella-schema-next-status (prop current)
  "Return next status option name after CURRENT in PROP's ordered options."
  (let* ((opts (mapcar (lambda (o) (alist-get 'name o))
                       (alist-get 'options prop)))
         (idx (and opts (cl-position current opts :test #'equal))))
    (cond
     ((null opts) (or current "Todo"))
     ((null idx) (car opts))
     (t (nth (mod (1+ idx) (length opts)) opts)))))

(defun tabella-schema-field-setting (view key &optional default-vis)
  "Return field setting alist for KEY in VIEW, synthesizing defaults if absent."
  (or (seq-find (lambda (fs) (equal (alist-get 'key fs) key))
                (alist-get 'field_settings view))
      (list (cons 'key key)
            (cons 'visibility (or default-vis "always_shown"))
            (cons 'width (if (equal key "title") 30 14))
            (cons 'wrap :false))))

(defun tabella-schema-visible-fields (base view &optional default-vis)
  "Return ordered list of (PROP . FIELD-SETTING) pairs visible in VIEW of BASE."
  (let* ((props (tabella-schema-properties base))
         (fs-list (alist-get 'field_settings view))
         (ordered-keys (or (mapcar (lambda (fs) (alist-get 'key fs)) fs-list)
                           (mapcar (lambda (p) (alist-get 'key p)) props)))
         (all-keys (seq-uniq (append ordered-keys
                                     (mapcar (lambda (p) (alist-get 'key p)) props))
                             #'equal))
         (res nil))
    (dolist (key all-keys)
      (when-let* ((prop (tabella-schema-find-property base key)))
        (let* ((fs (tabella-schema-field-setting view key default-vis))
               (vis (alist-get 'visibility fs)))
          (unless (equal vis "always_hidden")
            (push (cons prop fs) res)))))
    (nreverse res)))

(defun tabella-schema-default-projects-base ()
  "Return the default starter `Projects' Base definition alist."
  `((schema_version . 1)
    (id . "base_projects")
    (slug . "projects")
    (title . "Projects")
    (description . "产品规划、双轨存储与研发任务总表（支持按需物化为 Markdown 页面）")
    (source . "local")
    (item_format . "markdown")
    (parent_id . nil)
    (icon . "▤")
    (order . 100)
    (archived . :false)
    (open_pages_in . "side_peek")
    (active_view_id . "view_table")
    (properties
     . (((id . "title") (key . "title") (name . "名称") (type . "title"))
        ((id . "prop_status") (key . "status") (name . "状态") (type . "status")
         (options . (((id . "opt_todo") (name . "Todo") (group . "todo") (tone . "muted"))
                     ((id . "opt_doing") (name . "In Progress") (group . "in_progress") (tone . "info"))
                     ((id . "opt_review") (name . "Review") (group . "in_progress") (tone . "warn"))
                     ((id . "opt_done") (name . "Done") (group . "done") (tone . "ok")))))
        ((id . "prop_priority") (key . "priority") (name . "优先级") (type . "select")
         (options . (((id . "opt_p0") (name . "P0") (tone . "danger"))
                     ((id . "opt_p1") (name . "P1") (tone . "warn"))
                     ((id . "opt_p2") (name . "P2") (tone . "muted")))))
        ((id . "prop_tags") (key . "tags") (name . "标签") (type . "multi_select")
         (options . (((id . "t_emacs") (name . "emacs") (tone . "accent"))
                     ((id . "t_etaf") (name . "etaf") (tone . "ok"))
                     ((id . "t_sqlite") (name . "sqlite") (tone . "important"))
                     ((id . "t_ui") (name . "ui") (tone . "accent"))
                     ((id . "t_a11y") (name . "a11y") (tone . "ok"))
                     ((id . "t_research") (name . "research") (tone . "info"))
                     ((id . "t_git") (name . "git") (tone . "muted")))))
        ((id . "prop_due") (key . "due") (name . "截止日期") (type . "date"))
        ((id . "prop_done") (key . "done") (name . "完成") (type . "checkbox"))
        ((id . "prop_hours") (key . "hours") (name . "工时") (type . "number"))))
    (views
     . (((id . "view_table")
         (name . "全部项目")
         (type . "table")
         (open_pages_in . "side_peek")
         (field_settings
          . (((key . "title") (visibility . "always_shown") (width . 22) (wrap . :false))
             ((key . "status") (visibility . "always_shown") (width . 17) (wrap . :false))
             ((key . "priority") (visibility . "always_shown") (width . 10) (wrap . :false))
             ((key . "tags") (visibility . "always_shown") (width . 16) (wrap . :false))
             ((key . "due") (visibility . "always_shown") (width . 13) (wrap . :false))
             ((key . "done") (visibility . "always_shown") (width . 11) (wrap . :false))
             ((key . "hours") (visibility . "always_shown") (width . 12) (wrap . :false))))
         (calculations . ((title . "count_all")
                          (due . "count_empty")
                          (done . "percent_checked")
                          (hours . "sum")))
         (filters . ((op . "and") (rules . nil)))
         (sorts . (((key . "due") (dir . "asc")))))
        ((id . "view_board")
         (name . "进度看板")
         (type . "board")
         (open_pages_in . "side_peek")
         (group_by . "status")
         (board_settings . ((hide_ungrouped_column . t)
                            (collapse_hidden_groups . t)
                            (hidden_group_ids . ("opt_review"))))
         (field_settings
          . (((key . "priority") (visibility . "hide_when_empty"))
             ((key . "due") (visibility . "hide_when_empty"))
             ((key . "tags") (visibility . "hide_when_empty"))
             ((key . "status") (visibility . "always_hidden"))
             ((key . "done") (visibility . "always_hidden"))
             ((key . "hours") (visibility . "always_hidden"))))
         (filters . ((op . "and") (rules . nil)))
         (sorts . (((key . "priority") (dir . "asc")))))))))

(provide 'tabella-schema)
;;; tabella-schema.el ends here
