;;; etaf-web-live-project.el --- Tier 3 Web IR to ETAF node projector -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Recursive Web IR -> ETAF/Ebox node projector and input ref cache for Tier 3
;; live interactive pages in `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-views)

(defconst etaf-web-live--wide-breakpoint 104
  "Viewport width in columns at or above which live sidebars dock left.")

(defconst etaf-web-live--default-sidebar-cols 28
  "Default docked sidebar width in columns for Tier 3 live views.")

(defconst etaf-web-live--min-sidebar-cols 18
  "Minimum docked sidebar width in columns for Tier 3 live views.")

;;; ---------------------------------------------------------------------------
;;; Input ref cache & helpers
;;; ---------------------------------------------------------------------------

(defun etaf-web-live--ensure-input-refs (st ir &optional sync-existing)
  "Pre-allocate writable `etaf-ref' cells for all input nodes in IR.
When SYNC-EXISTING is non-nil (e.g. after a submitted action refreshed the live
DOM), also reconcile existing refs with the live DOM's returned `:value'."
  (let ((tbl (plist-get st :input-refs))
        (regions (and (listp ir) (plist-get ir :regions))))
    (cl-labels
        ((walk (node)
           (when (listp node)
             (when (equal (plist-get node :type) "input")
               (let* ((wid (plist-get node :wid))
                      (val (or (plist-get node :value) ""))
                      (existing (and wid (gethash wid tbl))))
                 (cond
                  ((and wid (not existing))
                   (puthash wid
                            (etaf-ref val
                                      :name (intern (format "live-input-%S" wid)))
                            tbl))
                  ((and existing sync-existing
                        (not (equal (etaf-value existing) val)))
                   (etaf-set-value existing val)))))
             (dolist (child (plist-get node :children))
               (walk child)))))
      (dolist (key '(:topbar :sidebar :main :modal))
        (walk (plist-get regions key))))))

(defun etaf-web-live--input-ref (st wid)
  "Return pre-allocated writable `etaf-ref' for live input WID, or nil."
  (and wid (gethash wid (plist-get st :input-refs))))

(defun etaf-web-live--border (key fallback &optional px)
  "Build solid Theme border token of PX pixels for KEY."
  (let ((w (or px 1)))
    (etaf-theme-token key fallback (lambda (c) (list (list 'px w) 'solid c)))))

;;; ---------------------------------------------------------------------------
;;; Recursive Web IR -> ETAF/Ebox projector
;;; ---------------------------------------------------------------------------

(defun etaf-web-live--project-table-cell (cell cidx on-act fg-tok muted-tok accent-tok)
  "Render one Web IR table CELL at column CIDX."
  (let ((kind (plist-get cell :kind))
        (txt (or (plist-get cell :text) ""))
        (wid (plist-get cell :wid)))
    (cond
     ((and (equal kind "link") wid)
      (etaf-view
       (etaf-ui-button :label txt :variant 'ghost :color accent-tok
                    :padding '((lh 0) (ch 0))
                    :on-press (lambda () (funcall on-act "click" :wid wid)))))
     ((and (equal kind "button") wid)
      (etaf-view
       (etaf-ui-button :label txt :variant 'secondary
                    :padding '((lh 0) (ch 1))
                    :on-press (lambda () (funcall on-act "click" :wid wid)))))
     (t
      (etaf-node 'text (list :color (if (= cidx 0) fg-tok muted-tok))
                 (list txt))))))

(defun etaf-web-live--table-col-props (col-count idx)
  "Return flex box layout props for column IDX in a COL-COUNT table."
  (if (or (= col-count 1) (= idx 1))
      (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 12))
    (list :width '(ch 14) :flex-shrink 0)))

(defun etaf-web-live--project-table-row (row ridx col-count narrow on-act
                                             fg-tok muted-tok accent-tok border)
  "Project one Web IR table ROW at index RIDX."
  (if narrow
      (etaf-node
       'column (list :key (format "ltbl-r-%d" ridx)
                     :width 'stretch :padding '((lh 0) (ch 1))
                     :border-bottom border)
       (cl-loop for cell in row
                for cidx from 0
                for txt = (or (plist-get cell :text) "")
                unless (string-empty-p txt)
                collect (etaf-web-live--project-table-cell
                         cell cidx on-act fg-tok muted-tok accent-tok)))
    (etaf-node
     'flex (list :key (format "ltbl-r-%d" ridx)
                 :width 'stretch :align-items 'center :column-gap '(ch 2)
                 :padding '((lh 0) (ch 1)) :border-bottom border)
     (cl-loop for cell in row
              for cidx from 0
              collect
              (etaf-node
               'box (etaf-web-live--table-col-props col-count cidx)
               (list (etaf-web-live--project-table-cell
                      cell cidx on-act fg-tok muted-tok accent-tok)))))))

(defun etaf-web-live--project-table (node st narrow)
  "Project Web IR table NODE into a bordered ETAF column table."
  (let* ((headers (plist-get node :headers))
         (rows (plist-get node :rows))
         (on-act (plist-get st :on-act))
         (fg-tok (etaf-theme-token :ui-fg "#dcdfe4"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
         (accent-tok (etaf-theme-token :ui-accent "#61afef"))
         (border (etaf-web-live--border :ui-border "#36444c" 1))
         (col-count (max 1 (length (or headers (car rows)))))
         (hdr-view
          (when (and headers (not narrow))
            (etaf-node
             'flex (list :width 'stretch :column-gap '(ch 2)
                         :padding '((lh 0) (ch 1)) :border-bottom border)
             (cl-loop for h in headers
                      for idx from 0
                      collect (etaf-node
                               'box (etaf-web-live--table-col-props col-count idx)
                               (list (etaf-node 'text (list :font-weight 'bold :color muted-tok)
                                                (list (or h "")))))))))
         (row-views
          (cl-loop for row in rows
                   for ridx from 0
                   collect (etaf-web-live--project-table-row
                            row ridx col-count narrow on-act
                            fg-tok muted-tok accent-tok border))))
    (etaf-node 'column (list :width 'stretch :border border)
               (delq nil (cons hdr-view row-views)))))

(defun etaf-web-live--project-input (node st narrow on-act)
  "Project Web IR input NODE into a plain search or text field view."
  (let* ((wid (plist-get node :wid))
         (kind (or (plist-get node :kind) "text"))
         (lbl (or (plist-get node :label) ""))
         (ph (or (plist-get node :placeholder) lbl "输入内容，RET 提交"))
         (val (or (plist-get node :value) ""))
         (disabled (plist-get node :disabled))
         (ref-cell (etaf-web-live--input-ref st wid)))
    (if (equal kind "search")
        (etaf-web--plain-input-view
         :bind ref-cell
         :value (unless ref-cell val)
         :key (format "live-search-%S" wid)
         :label (if (string-empty-p lbl) "搜索" lbl)
         :width (if narrow 'stretch '(ch 34))
         :placeholder (if (string-empty-p ph) "搜索…" ph)
         :icon 'search
         :disabled (and disabled t)
         :on-submit (lambda (text)
                      (funcall on-act "fill" :wid wid :value text :submit t))
         :on-clear (lambda ()
                     (funcall on-act "fill" :wid wid :value "" :submit nil)))
      (etaf-web--plain-input-view
       :bind ref-cell
       :value (unless ref-cell val)
       :key (format "live-field-%S" wid)
       :label (if (string-empty-p lbl) "输入" lbl)
       :placeholder ph
       :rows (if (equal kind "textarea") 3 1)
       :width (if narrow 'stretch '(ch 36))
       :disabled (and disabled t)
       :on-submit (lambda (text)
                    (funcall on-act "fill" :wid wid :value text :submit t))))))

(defun etaf-web-live--project-select (node on-act)
  "Project Web IR select NODE into an `etaf-ui-select' view."
  (let* ((wid (plist-get node :wid))
         (lbl (or (plist-get node :label) "选择"))
         (cur (or (plist-get node :value) ""))
         (seen-lbl (make-hash-table :test #'equal))
         (opts (delq nil
                     (mapcar (lambda (o)
                               (let ((v (or (plist-get o :value) ""))
                                     (l (or (plist-get o :label) "")))
                                 (when (and (not (string-empty-p l))
                                            (not (gethash l seen-lbl)))
                                   (puthash l t seen-lbl)
                                   (cons v l))))
                             (plist-get node :options))))
         (eff-val (if (assoc cur opts) cur (caar opts))))
    (when opts
      (etaf-view
       (etaf-ui-select :label lbl :value eff-val :options opts
                    :disabled (and (plist-get node :disabled) t)
                    :on-change (lambda (chosen)
                                 (funcall on-act "select" :wid wid :value chosen)))))))

(defun etaf-web-live--project-tabs (node on-act)
  "Project Web IR tabs NODE into an `etaf-ui-tabs' view."
  (let* ((raw-items (plist-get node :items))
         (seen-lbl (make-hash-table :test #'equal))
         (items (delq nil
                      (mapcar (lambda (it)
                                (let ((w (plist-get it :wid))
                                      (l (or (plist-get it :label) "")))
                                  (when (and w (not (string-empty-p l))
                                             (not (gethash l seen-lbl)))
                                    (puthash l t seen-lbl)
                                    (list :key w :label l))))
                              raw-items)))
         (active-it (cl-find-if (lambda (it) (plist-get it :active)) raw-items))
         (active-key (or (and active-it (plist-get active-it :wid))
                         (and items (plist-get (car items) :key)))))
    (when (and (>= (length items) 2) active-key)
      (etaf-view
       (etaf-ui-tabs :framed nil :items items :active active-key
                  :on-change (lambda (chosen-wid)
                               (funcall on-act "click" :wid chosen-wid)))))))

(defun etaf-web-live--project-toggle (node type on-act)
  "Project Web IR checkbox or switch NODE of TYPE."
  (let ((wid (plist-get node :wid))
        (lbl (or (plist-get node :label) "选项"))
        (checked (and (plist-get node :checked) t))
        (disabled (and (plist-get node :disabled) t)))
    (if (equal type "switch")
        (etaf-view
         (etaf-ui-switch :checked checked :label lbl :disabled disabled
                      :on-change (lambda (_next)
                                   (funcall on-act "toggle" :wid wid))))
      (etaf-view
       (etaf-ui-checkbox :checked checked :label lbl :disabled disabled
                      :on-change (lambda (_next)
                                   (funcall on-act "toggle" :wid wid)))))))

(defun etaf-web-live--project-container (node type st narrow depth in-topbar border)
  "Project Web IR row or column container NODE."
  (let ((kids (delq nil
                    (mapcar (lambda (c)
                              (etaf-web-live--project-node
                               c st narrow (1+ depth) in-topbar))
                            (plist-get node :children)))))
    (when kids
      (if (equal type "row")
          (etaf-node
           'flex
           (append (list :width 'stretch :align-items 'center
                         :column-gap '(ch 2) :row-gap '(lh 0) :flex-wrap 'wrap)
                   (when (plist-get node :bordered)
                     (list :border border :padding '((lh 0) (ch 1)))))
           kids)
        (etaf-node
         'column
         (append (list :width 'stretch :item-gap '(lh 1))
                 (when (plist-get node :bordered)
                   (list :border border :padding '((lh 0) (ch 1)))))
         kids)))))

(defun etaf-web-live--project-text-like (node type on-act fg-tok muted-tok accent-tok
                                              cyan-tok panel-bg border quote-bar in-topbar)
  "Project leaf text/link/button/heading/code/quote/image Web IR NODE."
  (let ((txt (or (plist-get node :text) ""))
        (wid (plist-get node :wid)))
    (pcase type
      ("heading"
       (unless (string-empty-p txt)
         (if wid
             (etaf-view
              (etaf-ui-button :label txt :variant 'ghost :font-weight 'bold
                           :color accent-tok :padding '((lh 0) (ch 0))
                           :on-press (lambda () (funcall on-act "click" :wid wid))))
           (etaf-node 'text (list :font-weight 'bold :color fg-tok) (list txt)))))
      ("text"
       (unless (string-empty-p txt)
         (etaf-node 'text (list :color fg-tok) (list txt))))
      ("quote"
       (unless (string-empty-p txt)
         (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 2))
                               :border-left quote-bar)
                    (list (etaf-node 'text (list :color muted-tok) (list txt))))))
      ("code"
       (unless (string-empty-p txt)
         (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 1))
                               :background-color panel-bg :border border)
                    (list (etaf-node 'text (list :color cyan-tok) (list txt))))))
      ("link"
       (let ((active (plist-get node :active)))
         (unless (string-empty-p txt)
           (etaf-view
            (etaf-ui-button :label txt :variant 'ghost
                         :font-weight (if active 'bold 'normal)
                         :color (if active accent-tok fg-tok)
                         :padding '((lh 0) (ch 0))
                         :on-press (lambda ()
                                     (when wid (funcall on-act "click" :wid wid))))))))
      ("button"
       (let ((lbl (if (string-empty-p txt) "按钮" txt))
             (disabled (plist-get node :disabled))
             (primary (plist-get node :primary)))
         (etaf-view
          (etaf-ui-button :label lbl
                       :variant (cond (in-topbar 'ghost)
                                      (primary 'primary)
                                      (t 'secondary))
                       :color (when in-topbar muted-tok)
                       :disabled (and disabled t)
                       :padding (if in-topbar '((lh 0) (ch 0)) '((lh 0) (ch 1)))
                       :on-press (lambda ()
                                   (when wid (funcall on-act "click" :wid wid)))))))
      ("image"
       (let ((alt (or (plist-get node :alt) "图片")))
         (etaf-node 'text (list :color muted-tok) (list (format "[图: %s]" alt))))))))

(defun etaf-web-live--project-node (node st narrow depth &optional in-topbar)
  "Recursively project a single Web IR NODE into an ETAF View node."
  (when (and (listp node) (< depth 16))
    (let* ((type (plist-get node :type))
           (on-act (plist-get st :on-act))
           (fg-tok (etaf-theme-token :ui-fg "#dcdfe4"))
           (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
           (accent-tok (etaf-theme-token :ui-accent "#61afef"))
           (cyan-tok (etaf-theme-token :ui-info-fg "#56b6c2"))
           (panel-bg (etaf-theme-token :ui-panel-bg "#1a2227"))
           (border (etaf-web-live--border :ui-border "#36444c" 1))
           (quote-bar (etaf-web-live--border :ui-info-border "#56b6c2" 2)))
      (pcase type
        ((or "heading" "text" "quote" "code" "link" "button" "image")
         (etaf-web-live--project-text-like
          node type on-act fg-tok muted-tok accent-tok
          cyan-tok panel-bg border quote-bar in-topbar))
        ("input" (etaf-web-live--project-input node st narrow on-act))
        ((or "checkbox" "switch") (etaf-web-live--project-toggle node type on-act))
        ("select" (etaf-web-live--project-select node on-act))
        ("tabs" (etaf-web-live--project-tabs node on-act))
        ("table" (etaf-web-live--project-table node st narrow))
        ((or "row" "column")
         (etaf-web-live--project-container
          node type st narrow depth in-topbar border))
        (_ nil)))))

(provide 'etaf-web-live-project)
;;; etaf-web-live-project.el ends here
