;;; etaf-ext-highlight.el --- Built-in highlighter & notes extension -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Built-in universal highlighter and persistent companion notes extension for
;; `etaf-ext'.  Paints non-destructive character span highlights via
;; `etaf-ext-decorate', renders optional `etaf-ext-companion' note cards below
;; highlighted paragraphs, persists entries by page URI inside isolated SQLite
;; storage, auto-restores highlights on remount or navigation, and coexists
;; cleanly with sibling extensions.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ext-core)
(require 'etaf-ext-runtime)

(defconst etaf-ext-highlight--colors '(yellow green blue pink)
  "Supported semantic highlight marker colors.")

(defconst etaf-ext-highlight--color-labels
  '((yellow . "暖黄")
    (green  . "翠绿")
    (blue   . "晴蓝")
    (pink   . "浅绯"))
  "Human-readable Chinese labels for highlight colors.")

(defvar etaf-ext-highlight--applied-hosts
  (make-hash-table :test #'eq :weakness 'key)
  "Weak map from `etaf-ext-context' to list of Host IDs currently decorated.")

(defun etaf-ext-highlight--page-key (ctx)
  "Return stable persistence key for CTX's current Runtime page."
  (let* ((meta (etaf-ext-ctx-meta ctx))
         (uri (plist-get meta :uri))
         (buf (etaf-runtime-buffer (etaf-ext-ctx-runtime ctx))))
    (cond
     ((and (stringp uri) (not (string-empty-p uri))) (concat "page:" uri))
     ((buffer-live-p buf) (concat "buf:" (buffer-name buf)))
     (t "page:default"))))

(defun etaf-ext-highlight--face (color &optional theme)
  "Return a theme-adapted face plist for highlight COLOR using THEME."
  (let* ((th (or theme (etaf-ext-theme)))
         (dark (eq (plist-get th :ext-mode) 'dark))
         (bg-base (plist-get th :ext-bg))
         (fg-base (plist-get th :ext-fg))
         (tint-hex
          (pcase color
            ('green (if dark "#22C55E" "#86EFAC"))
            ('blue  (if dark "#3B82F6" "#93C5FD"))
            ('pink  (if dark "#EC4899" "#F9A8D4"))
            (_      (if dark "#EAB308" "#FDE047"))))
         (hl-bg (etaf-color-mix bg-base tint-hex (if dark 0.30 0.45)))
         (hl-fg (etaf-color-legible fg-base hl-bg 5.0))
         (ul-color (etaf-color-legible tint-hex hl-bg 3.2)))
    (list :background hl-bg
          :foreground hl-fg
          :underline (list :color ul-color :style 'line))))

(defun etaf-ext-highlight--accent-hex (color &optional theme)
  "Return legible border/accent hex color for highlight COLOR in THEME."
  (let* ((th (or theme (etaf-ext-theme)))
         (dark (eq (plist-get th :ext-mode) 'dark))
         (panel (plist-get th :ext-panel))
         (raw (pcase color
                ('green (if dark "#4ADE80" "#15803D"))
                ('blue  (if dark "#60A5FA" "#1D4ED8"))
                ('pink  (if dark "#F472B6" "#BE185D"))
                (_      (if dark "#FACC15" "#B45309")))))
    (etaf-color-legible raw panel 4.5)))

(defun etaf-ext-highlight--collect-texts (tree)
  "Collect `(HOST-ID . TEXT)' alist for all text Hosts in TREE."
  (let ((acc nil))
    (cl-labels ((walk (node)
                  (when (listp node)
                    (when (and (eq (plist-get node :tag) 'text)
                               (stringp (plist-get node :text)))
                      (push (cons (plist-get node :id) (plist-get node :text))
                            acc))
                    (dolist (child (plist-get node :children))
                      (walk child)))))
      (dolist (root tree) (walk root)))
    (nreverse acc)))

(defun etaf-ext-highlight--resolve-entry (entry texts)
  "Resolve persisted highlight ENTRY against TEXTS alist.
Return `(HOST-ID BEG END)' or nil when no matching text Host exists."
  (let* ((saved-hid (plist-get entry :host-id))
         (anchor (plist-get entry :anchor))
         (beg (or (plist-get entry :beg) 0))
         (end (or (plist-get entry :end) 0))
         (direct (and (integerp saved-hid) (assq saved-hid texts))))
    (cond
     ((and direct
           (stringp (cdr direct))
           (<= 0 beg) (<= beg end) (<= end (length (cdr direct)))
           (or (null anchor)
               (string= (substring (cdr direct) beg end) anchor)))
      (list saved-hid beg end))
     ((and (stringp anchor) (not (string-empty-p anchor)))
      (cl-loop for (hid . txt) in texts
               for pos = (string-search anchor txt)
               when pos
               return (list hid pos (+ pos (length anchor)))))
     (t nil))))

(defun etaf-ext-highlight--load-entries (ctx)
  "Read persisted highlight list for CTX's current page."
  (let ((raw (etaf-ext-storage-get ctx (etaf-ext-highlight--page-key ctx) nil)))
    (if (proper-list-p raw) raw nil)))

(defun etaf-ext-highlight--save-entries (ctx entries)
  "Persist ENTRIES list for CTX's current page."
  (let ((key (etaf-ext-highlight--page-key ctx)))
    (if entries
        (etaf-ext-storage-set ctx key entries)
      (etaf-ext-storage-delete ctx key))
    (etaf-ext-ctx-set-state ctx entries)
    entries))

(defun etaf-ext-highlight--delete-by-id (ctx hl-id)
  "Remove highlight HL-ID from CTX's current page and re-apply."
  (let* ((entries (etaf-ext-highlight--load-entries ctx))
         (next (cl-remove-if (lambda (e) (equal (plist-get e :id) hl-id))
                             entries)))
    (etaf-ext-highlight--save-entries ctx next)
    (etaf-ext-highlight--apply-all ctx next)
    (length next)))

(defun etaf-ext-highlight--note-row (ctx entry accent fg muted)
  "Build one companion note row View for ENTRY on CTX."
  (let ((hl-id (plist-get entry :id))
        (note (plist-get entry :note))
        (col-lbl (or (cdr (assq (plist-get entry :color)
                                etaf-ext-highlight--color-labels))
                     "批注")))
    (etaf-node
     'flex (list :width 'stretch :justify-content 'space-between
                 :align-items 'center :gap '((lh 0) (ch 1)))
     (list
      (etaf-node
       'flex (list :flex-grow 1 :align-items 'center :gap '((lh 0) (ch 1)))
       (list
        (etaf-node 'box '(:flex-shrink 0)
                   (list (etaf-node 'text (list :color accent :font-weight 'bold)
                                    (list (format "✎ %s" col-lbl)))))
        (etaf-node 'text (list :color fg) (list note))))
      (etaf-view
       (etaf-ui-button
        :label "[删除]" :variant 'ghost :pointer 'hand
        :color muted :padding '((lh 0) (ch 0))
        :on-press (lambda ()
                    (etaf-ext-highlight--delete-by-id ctx hl-id))))))))

(defun etaf-ext-highlight--note-card (ctx note-entries theme)
  "Build compact companion note card View for NOTE-ENTRIES on CTX."
  (let* ((panel (plist-get theme :ext-panel))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (first-color (plist-get (car note-entries) :color))
         (accent (etaf-ext-highlight--accent-hex first-color theme))
         (card-bg (etaf-color-mix panel accent 0.08)))
    (etaf-node
     'column
     (list :width 'stretch
           :background-color card-bg
           :border-left (list '(px 2) 'solid accent)
           :padding '((lh 0) (ch 1))
           :item-gap '(lh 0))
     (mapcar (lambda (entry)
               (etaf-ext-highlight--note-row ctx entry accent fg muted))
             note-entries))))

(defun etaf-ext-highlight--apply-all (ctx &optional entries)
  "Reconcile all persisted highlights for CTX atomically onto the live page."
  (let* ((list-entries (or entries (etaf-ext-highlight--load-entries ctx)))
         (theme (etaf-ext-theme))
         (tree (etaf-ext-tree ctx))
         (texts (etaf-ext-highlight--collect-texts tree))
         (span-map (make-hash-table :test #'eql))
         (note-map (make-hash-table :test #'eql))
         (prev-hids (gethash ctx etaf-ext-highlight--applied-hosts))
         (new-hids nil)
         (updates nil))
    (etaf-ext-ctx-set-state ctx list-entries)
    (dolist (entry list-entries)
      (when-let* ((resolved (etaf-ext-highlight--resolve-entry entry texts)))
        (let* ((hid (nth 0 resolved))
               (beg (nth 1 resolved))
               (end (nth 2 resolved))
               (col (or (plist-get entry :color) 'yellow))
               (note (plist-get entry :note))
               (face (etaf-ext-highlight--face col theme)))
          (push (cons (cons beg end) face) (gethash hid span-map))
          (unless (memq hid new-hids) (push hid new-hids))
          (when (and (stringp note) (not (string-empty-p note)))
            (push entry (gethash hid note-map))))))
    (dolist (hid prev-hids)
      (push (cons hid nil) updates))
    (maphash (lambda (hid spans)
               (push (cons hid (list :mode 'decorate :spans (nreverse spans)))
                     updates))
             span-map)
    (maphash (lambda (hid notes)
               (push (cons hid
                           (list :mode 'companion-after
                                 :view (etaf-ext-highlight--note-card
                                        ctx (nreverse notes) theme)))
                     updates))
             note-map)
    (if new-hids
        (puthash ctx new-hids etaf-ext-highlight--applied-hosts)
      (remhash ctx etaf-ext-highlight--applied-hosts))
    (when updates
      (etaf-batch
       (etaf-ext-present ctx (nreverse updates))))
    (length list-entries)))

(defun etaf-ext-highlight--add-record (ctx host-id beg end color note)
  "Insert and persist a highlight record on CTX, returning the created plist."
  (let* ((texts (etaf-ext-highlight--collect-texts (etaf-ext-tree ctx)))
         (txt (cdr (assq host-id texts))))
    (unless (stringp txt)
      (signal 'etaf-ext-error (list "Text Host not found for highlight" host-id)))
    (let* ((len (length txt))
           (s (max 0 (min beg len)))
           (e (max s (min end len)))
           (e (if (= s e) len e))
           (anchor (substring-no-properties txt s e))
           (col (if (memq color etaf-ext-highlight--colors) color 'yellow))
           (id (format "hl-%d-%d" (truncate (* 1000 (float-time))) (random 10000)))
           (record (list :id id
                         :host-id host-id
                         :anchor anchor
                         :beg s
                         :end e
                         :color col
                         :note (and (stringp note) (not (string-empty-p note))
                                    (substring-no-properties note))
                         :created (format-time-string "%Y-%m-%d %H:%M")))
           (entries (append (etaf-ext-highlight--load-entries ctx) (list record))))
      (etaf-ext-highlight--save-entries ctx entries)
      (etaf-ext-highlight--apply-all ctx entries)
      record)))

(defun etaf-ext-highlight--cmd-add (ctx &optional color note)
  "Highlight active region or text Host at point on CTX."
  (let* ((info (etaf-ext-host-text-at-point ctx))
         (hid (plist-get info :host-id))
         (txt (plist-get info :text))
         (rbeg (plist-get info :region-start))
         (rend (plist-get info :region-end)))
    (unless (and hid (stringp txt) (> (length txt) 0))
      (let ((first-txt (car (etaf-ext-highlight--collect-texts
                             (etaf-ext-tree ctx)))))
        (when first-txt
          (setq hid (car first-txt)
                txt (cdr first-txt)))))
    (if (not (and hid (stringp txt)))
        (progn
          (etaf-ext-notify ctx "划词高亮"
                           :detail "当前光标位置未找到可高亮的文本段落")
          nil)
      (let ((beg (or rbeg 0))
            (end (or rend (length txt))))
        (prog1 (etaf-ext-highlight--add-record
                ctx hid beg end (or color 'yellow) note)
          (etaf-ext-notify ctx "已添加高亮"
                           :detail (truncate-string-to-width
                                    (substring txt beg end) 32 nil nil "…")))))))

(defun etaf-ext-highlight--cmd-note (ctx)
  "Prompt for a note and highlight the current selection or paragraph on CTX."
  (let ((note (if noninteractive
                  "快速批注"
                (read-string "批注内容: "))))
    (etaf-ext-highlight--cmd-add ctx 'yellow note)))

(defun etaf-ext-highlight--live-host-id (entry texts)
  "Return live re-anchored Host ID for ENTRY in TEXTS, falling back to saved ID."
  (or (car (etaf-ext-highlight--resolve-entry entry texts))
      (plist-get entry :host-id)))

(defun etaf-ext-highlight--cmd-remove (ctx)
  "Remove highlights attached to the text Host at point on CTX."
  (let* ((info (etaf-ext-host-text-at-point ctx))
         (hid (plist-get info :host-id))
         (entries (etaf-ext-highlight--load-entries ctx))
         (texts (and hid (etaf-ext-highlight--collect-texts (etaf-ext-tree ctx))))
         (next (if hid
                   (cl-remove-if
                    (lambda (e)
                      (eql (etaf-ext-highlight--live-host-id e texts) hid))
                    entries)
                 (butlast entries))))
    (etaf-ext-highlight--save-entries ctx next)
    (etaf-ext-highlight--apply-all ctx next)
    (etaf-ext-notify ctx "划词高亮"
                     :detail (format "剩余 %d 条高亮" (length next)))
    next))

(defun etaf-ext-highlight--scroll-to-entry (ctx entry)
  "Scroll CTX's Runtime to ENTRY's live re-anchored Host, notifying if gone."
  (let* ((texts (etaf-ext-highlight--collect-texts (etaf-ext-tree ctx)))
         (hid (etaf-ext-highlight--live-host-id entry texts)))
    (if (not (integerp hid))
        (etaf-ext-notify ctx "划词高亮"
                         :detail "未在当前页面找到对应段落"
                         :variant 'warning)
      (condition-case err
          (etaf-ext-scroll-to ctx hid 'center)
        (etaf-ext-error
         (etaf-ext-notify ctx "划词高亮"
                          :detail (error-message-string err)
                          :variant 'warning))))))

(defun etaf-ext-highlight--popup-item (ctx entry theme)
  "Build one highlight item card View for ENTRY inside the list popup."
  (let* ((fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (panel (plist-get theme :ext-panel))
         (border (plist-get theme :ext-border))
         (hl-id (plist-get entry :id))
         (col (or (plist-get entry :color) 'yellow))
         (accent (etaf-ext-highlight--accent-hex col theme))
         (anchor (truncate-string-to-width
                  (or (plist-get entry :anchor) "") 44 nil nil "…"))
         (note (plist-get entry :note))
         (loc-btn (etaf-view
                   (etaf-ui-button
                    :label "定位" :variant 'ghost :pointer 'hand
                    :padding '((lh 0) (ch 0))
                    :on-press (lambda ()
                                (etaf-ext-highlight--scroll-to-entry ctx entry)))))
         (del-btn (etaf-view
                   (etaf-ui-button
                    :label "删除" :variant 'ghost :pointer 'hand
                    :padding '((lh 0) (ch 0)) :color muted
                    :on-press (lambda ()
                                (etaf-ext-highlight--delete-by-id ctx hl-id)
                                (etaf-ext-highlight--cmd-list ctx)))))
         (head-row
          (etaf-node
           'flex (list :width 'stretch :justify-content 'space-between
                       :align-items 'center :gap '((lh 0) (ch 1)))
           (list
            (etaf-node 'text (list :color fg) (list anchor))
            (etaf-node 'flex (list :flex-shrink 0 :gap '((lh 0) (ch 1)))
                       (list loc-btn del-btn))))))
    (etaf-node
     'column
     (list :key hl-id :width 'stretch :background-color panel
           :border-left (list '(px 2) 'solid accent)
           :border-bottom (list '(px 1) 'solid border)
           :padding '((lh 0) (ch 1)) :item-gap '(lh 0))
     (delq nil
           (list head-row
                 (when (and (stringp note) (not (string-empty-p note)))
                   (etaf-node 'text (list :color muted)
                              (list (format "批注: %s" note)))))))))

(defun etaf-ext-highlight--popup-view (ctx)
  "Build floating highlights list View for CTX."
  (let* ((entries (etaf-ext-highlight--load-entries ctx))
         (theme (etaf-ext-theme))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (body
          (if (null entries)
              (etaf-view
               (etaf-ui-empty
                :title "暂无高亮"
                :description "运行 M-x etaf-ext-highlight-add，或通过扩展分发器 / 命令面板高亮当前选区或段落。"))
            (etaf-node
             'column (list :width 'stretch :item-gap '(lh 1))
             (mapcar (lambda (e)
                       (etaf-ext-highlight--popup-item ctx e theme))
                     entries)))))
    (etaf-node
     'column
     (list :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 1))
     (list
      (etaf-node
       'flex (list :width 'stretch :justify-content 'space-between
                   :align-items 'center)
       (list
        (etaf-node 'text (list :font-weight 'bold :color fg)
                   (list (format "本页高亮与批注 (%d)" (length entries))))
        (etaf-view
         (etaf-ui-button :label "[×]" :variant 'ghost :pointer 'hand
                      :padding '((lh 0) (ch 0)) :color muted
                      :on-press (lambda () (etaf-ext-hide-popup ctx))))))
      (etaf-view (etaf-ui-divider :orientation 'horizontal))
      body))))

(defun etaf-ext-highlight--cmd-list (ctx)
  "Open the highlights list floating popup on CTX."
  (etaf-ext-show-popup ctx (etaf-ext-highlight--popup-view ctx)
                       :title "本页高亮与批注" :width 56 :height 18))

(defun etaf-ext-highlight--badge (ctx)
  "Return compact mode-line badge when CTX's page has saved highlights."
  (let* ((st (etaf-ext-ctx-state ctx))
         (n (if (proper-list-p st) (length st) 0)))
    (when (> n 0)
      (list :text (format "标%d" n) :variant 'info))))

;;;; Public API

(defun etaf-ext-highlight-add (&optional color note runtime)
  "Highlight active region or text paragraph at point on RUNTIME.
Optional COLOR (`yellow', `green', `blue', `pink') and NOTE attach metadata."
  (interactive)
  (let* ((rt (or runtime (etaf-current-runtime)
                 (etaf-runtime-for-buffer (current-buffer))))
         (ctx (etaf-ext-attach 'etaf-ext-highlight rt)))
    (when ctx
      (etaf-ext-highlight--cmd-add ctx color note))))

(cl-defun etaf-ext-highlight-apply (runtime host-id beg end
                                    &key (color 'yellow) note)
  "Programmatically apply a persisted highlight to HOST-ID on RUNTIME.
Span [BEG, END) is highlighted with COLOR and optional NOTE."
  (let ((ctx (etaf-ext-attach 'etaf-ext-highlight runtime)))
    (when ctx
      (etaf-ext-highlight--add-record ctx host-id beg end color note))))

(defun etaf-ext-highlight-remove (&optional highlight-id runtime)
  "Remove HIGHLIGHT-ID (or highlights at point) on RUNTIME."
  (interactive)
  (let* ((rt (or runtime (etaf-current-runtime)
                 (etaf-runtime-for-buffer (current-buffer))))
         (ctx (etaf-ext-attach 'etaf-ext-highlight rt)))
    (when ctx
      (if highlight-id
          (etaf-ext-highlight--delete-by-id ctx highlight-id)
        (etaf-ext-highlight--cmd-remove ctx)))))

(defun etaf-ext-highlight-list (&optional runtime)
  "Open the highlights list popup for RUNTIME."
  (interactive)
  (etaf-ext-run-command 'etaf-ext-highlight 'list runtime))

(defun etaf-ext-highlight-entries (&optional runtime)
  "Return persisted highlight entry plists for RUNTIME."
  (let* ((rt (or runtime (etaf-current-runtime)
                 (etaf-runtime-for-buffer (current-buffer))))
         (ctx (and rt (etaf-ext-attach 'etaf-ext-highlight rt))))
    (when ctx
      (etaf-ext-highlight--load-entries ctx))))

(defun etaf-ext-highlight-register ()
  "Register the built-in `etaf-ext-highlight' extension inside `etaf-ext'."
  (etaf-ext-define etaf-ext-highlight
    :name "划词高亮与批注"
    :version "0.1.5"
    :icon "标"
    :tone 'success
    :prefix-hint "h"
    :description "对任意 ETAF 页面的文本片段着色高亮并附加批注卡片，独立持久化并自动还原，与沉浸式翻译无缝共存。"
    :activation 'on-match
    :matches (list :apps t
                   :predicate (lambda (_rt meta _buf)
                                (not (memq (plist-get meta :app)
                                           '(etaf-ext-manager
                                             etaf-ext-export-preview)))))
    :priority 60
    :debounce 0.1
    :permissions '(read-tree decorate companion interact storage keys popup notify)
    :commands '((highlight :subkey "h" :label "高亮当前选区或段落"
                           :fn etaf-ext-highlight--cmd-add)
                (note      :subkey "n" :label "添加带批注高亮"
                           :fn etaf-ext-highlight--cmd-note)
                (remove    :subkey "d" :label "清除当前段落高亮"
                           :fn etaf-ext-highlight--cmd-remove)
                (list      :subkey "l" :label "查看本页高亮列表"
                           :fn etaf-ext-highlight--cmd-list))
    :popup #'etaf-ext-highlight--popup-view
    :badge #'etaf-ext-highlight--badge
    :on-attach (lambda (ctx) (etaf-ext-highlight--apply-all ctx) nil)
    :on-commit #'etaf-ext-highlight--apply-all
    :on-meta (lambda (ctx _meta) (etaf-ext-highlight--apply-all ctx))
    :on-theme #'etaf-ext-highlight--apply-all
    :on-detach (lambda (ctx) (remhash ctx etaf-ext-highlight--applied-hosts))))

(etaf-ext-highlight-register)

(provide 'etaf-ext-highlight)
;;; etaf-ext-highlight.el ends here
