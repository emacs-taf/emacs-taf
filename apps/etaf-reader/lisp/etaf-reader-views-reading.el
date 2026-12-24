;;; etaf-reader-views-reading.el --- Line segment, toolbar and reading Views -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure renderers for reading lines, annotation/selection toolbars, the
;; chapter TOC sidebar, and the reading surface of `etaf-reader'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-reader-theme)
(require 'etaf-reader-model)
(require 'etaf-reader-navigation)

(defun etaf-reader--action (session key)
  "Return the action callback KEY injected into SESSION by the application."
  (plist-get (plist-get session :actions) key))

(defconst etaf-reader--valid-color-keys
  '(:red :orange :yellow :green :blue :purple)
  "Valid palette keywords for annotation colors.")

(defun etaf-reader--color-key (color)
  "Return COLOR (a string like \"red\") as a valid palette keyword."
  (let ((key (and (stringp color) (not (string-empty-p color))
                  (intern (format ":%s" color)))))
    (if (memq key etaf-reader--valid-color-keys) key :yellow)))

(defun etaf-reader--fill-key (color)
  "Return the soft fill keyword of annotation COLOR."
  (let ((key (etaf-reader--color-key color)))
    (intern (format "%s-soft" (symbol-name key)))))

(defun etaf-reader--clip (string cells)
  "Return STRING clipped to CELLS character cells, ending in an ellipsis."
  (truncate-string-to-width (or string "") (max 1 cells) nil nil "…"))

(defun etaf-reader--line (theme key)
  "Return a one pixel border line in THEME's KEY color."
  (list '(px 1) 'solid (etaf-reader-color key theme)))

;;; ---------------------------------------------------------------------------
;;; Line segments
;;; ---------------------------------------------------------------------------

(defun etaf-reader--segment-style (styles from to)
  "Return the run styles covering STYLES interval FROM..TO."
  (let ((result ""))
    (dolist (style styles)
      (when (and (< (or (nth 0 style) 0) to) (> (or (nth 1 style) 0) from))
        (setq result (concat result " " (or (nth 2 style) "")))))
    (string-trim result)))

(defun etaf-reader--build-segment (line text styles spans from to)
  "Build one display segment plist for LINE over TEXT[FROM..TO) using SPANS."
  (let* ((middle (/ (+ from to) 2.0))
         (covering (cl-remove-if-not
                    (lambda (span)
                      (and (<= (plist-get span :from) middle)
                           (< middle (plist-get span :to))))
                    spans))
         (annotation (seq-some (lambda (span) (plist-get span :annotation))
                               covering))
         (kind (and annotation (or (plist-get annotation :kind) "highlight")))
         (color (and annotation (or (plist-get annotation :color) "yellow")))
         (has-note (and annotation
                        (not (string-empty-p
                              (string-trim (or (plist-get annotation :note)
                                               ""))))))
         (style (etaf-reader--segment-style styles from to))
         (caret (seq-some (lambda (span) (plist-get span :caret)) covering))
         (selection-p (seq-some (lambda (span) (plist-get span :selection))
                                covering))
         (fill (cond (caret :accent)
                     (selection-p :sel)
                     ((equal kind "highlight")
                      (etaf-reader--fill-key color))))
         (decoration (cond ((member kind '("underline" "wavy" "note"))
                            (etaf-reader--color-key color))
                           ((and has-note (equal kind "highlight"))
                            (etaf-reader--color-key color))))
         (dec-style (cond ((equal kind "wavy") 'wavy)
                          ((or (equal kind "note")
                               (and has-note (equal kind "highlight")))
                           'dotted))))
    (list :text (substring text from to)
          :bold (string-match-p "bold" style)
          :italic (string-match-p "italic" style)
          :caret caret
          :fill fill
          :decoration decoration
          :decoration-style dec-style
          :color (when (eq (plist-get line :kind) 'quote) :quote)
          :annotation annotation)))

(defun etaf-reader--line-segments (session line _theme)
  "Return the render segments of LINE in SESSION."
  (let* ((text (or (plist-get line :text) ""))
         (length (length text))
         (start (or (plist-get line :start) 0))
         (end (or (plist-get line :end) 0))
         (shift (- length (max 0 (- end start))))
         (selection (etaf-reader-selection session))
         (cursor (etaf-reader--read session :cursor))
         (annotations (etaf-reader--read session :annotations))
         (styles (plist-get line :styles))
         (boundaries (list 0 length))
         (spans nil))
    (cl-labels ((add (from to &rest props)
                  (when (< from to)
                    (push from boundaries)
                    (push to boundaries)
                    (push (append (list :from from :to to) props) spans))))
      (dolist (style styles)
        (push (max 0 (min length (nth 0 style))) boundaries)
        (push (max 0 (min length (nth 1 style))) boundaries))
      (dolist (annotation annotations)
        (let* ((a-start (max start (or (plist-get annotation :start) 0)))
               (a-end (min end (or (plist-get annotation :end) 0))))
          (when (< a-start a-end)
            (add (+ shift (- a-start start)) (+ shift (- a-end start))
                 :annotation annotation))))
      (when selection
        (let* ((s-start (max start (car selection)))
               (s-end (min end (cdr selection))))
          (when (< s-start s-end)
            (add (+ shift (- s-start start)) (+ shift (- s-end start))
                 :selection t))))
      (when (and cursor (equal (plist-get cursor :line) (plist-get line :key)))
        (let* ((caret-pos (+ shift (or (plist-get cursor :char) 0)))
               (position (max 0 (min (1- (max 1 length)) caret-pos))))
          (add position (min length (1+ position)) :caret t)))
      (let* ((sorted (sort (delete-dups (copy-sequence boundaries)) #'<))
             (segments nil)
             (items sorted))
        (while (cdr items)
          (push (etaf-reader--build-segment
                 line text styles spans (car items) (cadr items))
                segments)
          (setq items (cdr items)))
        (etaf-reader--merge-segments (nreverse segments))))))

(defun etaf-reader--merge-segments (segments)
  "Merge adjacent SEGMENTS with identical rendering."
  (let ((result nil))
    (dolist (segment segments)
      (let ((previous (car result)))
        (if (and previous
                 (equal (plist-get previous :fill) (plist-get segment :fill))
                 (equal (plist-get previous :caret) (plist-get segment :caret))
                 (equal (plist-get previous :decoration)
                        (plist-get segment :decoration))
                 (equal (plist-get previous :decoration-style)
                        (plist-get segment :decoration-style))
                 (equal (plist-get previous :bold) (plist-get segment :bold))
                 (equal (plist-get previous :italic) (plist-get segment :italic))
                 (equal (plist-get previous :color) (plist-get segment :color))
                 (equal (plist-get previous :annotation)
                        (plist-get segment :annotation)))
            (plist-put previous :text
                       (concat (plist-get previous :text)
                               (plist-get segment :text)))
          (push segment result))))
    (nreverse result)))

(defun etaf-reader--line-content (session line theme)
  "Return LINE's styled text and source coordinates for SESSION."
  (let ((kind (plist-get line :kind)) pieces)
    (dolist (segment (etaf-reader--line-segments session line theme))
      (let ((text (subst-char-in-string
                   ?\u3000 ?\s (copy-sequence (plist-get segment :text))))
            face)
        (when (or (eq kind 'heading) (plist-get segment :bold))
          (setq face (plist-put face :weight 'bold)))
        (when (plist-get segment :italic)
          (setq face (plist-put face :slant 'italic)))
        (when-let* ((fill (plist-get segment :fill)))
          (setq face (plist-put face :background (etaf-reader-color fill theme))))
        (cond
         ((plist-get segment :caret)
          (setq face (plist-put face :foreground "#FFFFFF")))
         ((or (plist-get segment :color) (eq kind 'hr))
          (setq face (plist-put
                      face :foreground
                      (etaf-reader-color
                       (or (plist-get segment :color) :dim) theme)))))
        (when-let* ((decoration (plist-get segment :decoration)))
          (setq face
                (plist-put face :underline
                           (list :color (etaf-reader-color decoration theme)
                                 :style (pcase (plist-get segment :decoration-style)
                                          ('wavy 'wave) ('dotted 'dots) (_ 'line))))))
        (when face (put-text-property 0 (length text) 'face face text))
        (when-let* ((annotation (plist-get segment :annotation)))
          (let* ((note (string-trim (or (plist-get annotation :note) "")))
                 (tip (if (string-empty-p note)
                          "点击查看或编辑标注"
                        (format "想法：%s（点击编辑）"
                                (etaf-reader--clip
                                 (etaf-reader--single-line note) 48)))))
            (add-text-properties 0 (length text)
                                 (list 'reader-annotation
                                       (plist-get annotation :id)
                                       'help-echo tip)
                                 text)))
        (push text pieces)))
    (let ((text (apply #'concat (nreverse pieces))))
      (when (string-empty-p text) (setq text " "))
      (when (plist-get line :key)
        (put-text-property 0 (length text) 'reader-line (plist-get line :key) text))
      text)))

(defun etaf-reader--view-line (session line theme)
  "Return one fixed, retained line slot for LINE."
  (let* ((slot (or (plist-get line :slot) 0))
         (id (format "reader-text-%d" slot))
         (image (and (eq (plist-get line :kind) 'img)
                     (etaf-reader--line-image session line))))
    (if image
        (etaf-node
         'box
         (list :key slot :id (format "reader-line-%d" slot)
               :width 'stretch :height (list 'lh (plist-get image :rows))
               :overflow 'hidden :wrap-mode 'none)
         (list (etaf-node 'image (list :src (plist-get image :src)
                                       :columns (plist-get image :columns)
                                       :rows (plist-get image :rows))
                          nil)))
      (etaf-node
       'box
       (list :key slot :id (format "reader-line-%d" slot)
             :width 'stretch :height '(lh 1) :overflow 'hidden :wrap-mode 'none)
       (list (etaf-node 'text (list :ref (intern id) :id id)
                        (list (etaf-reader--line-content session line theme))))))))

(defun etaf-reader--sidebar-bar-text (theme percent &optional columns)
  "Return a single-line propertized progress bar for THEME at PERCENT."
  (let* ((width (max 4 (or columns 22)))
         (clamped (max 0.0 (min 100.0 (float (or percent 0)))))
         (filled (round (* clamped width 0.01)))
         (rest (- width filled))
         (left (make-string filled ?━))
         (right (make-string rest ?─)))
    (when (> filled 0)
      (put-text-property 0 filled 'face
                         (list :foreground (etaf-reader-color :accent theme))
                         left))
    (when (> rest 0)
      (put-text-property 0 rest 'face
                         (list :foreground (etaf-reader-color :line theme))
                         right))
    (concat left right)))

;;; ---------------------------------------------------------------------------
;;; Selection toolbar
;;; ---------------------------------------------------------------------------

(defun etaf-reader--toolbar-button (label color help on-press
                                          &optional selected aria-label)
  "Return one compact button of the annotation toolbar."
  (etaf-view
   (etaf-ui-button :label label :variant 'ghost :pointer 'hand
                   :padding '((lh 0) (ch 0))
                   :color color :aria-label (or aria-label label)
                   :aria-selected (and selected t)
                   :help-echo help :on-press on-press)))

(defun etaf-reader--toolbar-callbacks (session annotation)
  "Build action callbacks plist for SESSION's toolbar over ANNOTATION."
  (let* ((closing (lambda () (etaf-reader-clear-selection session)))
         (apply-mark
          (lambda (kind color)
            (etaf-reader-guard
             session
             (lambda ()
               (if annotation
                   (etaf-reader-mark-annotation
                    session (plist-get annotation :id) kind color)
                 (let ((id (etaf-reader-annotate session kind color)))
                   (when id
                     (etaf-reader-show-annotation-toolbar session id))))))))
         (choose-color
          (lambda (color)
            (funcall apply-mark
                     (if annotation
                         (or (plist-get annotation :kind) "highlight")
                       (or (etaf-reader--read session :last-kind) "highlight"))
                     color)))
         (copy
          (lambda ()
            (etaf-reader-guard
             session
             (lambda ()
               (kill-new (if annotation
                             (or (plist-get annotation :quote) "")
                           (etaf-reader-selection-text session)))
               (etaf-reader-message session "已复制")
               (funcall closing)))))
         (search
          (lambda ()
            (etaf-reader-guard
             session
             (lambda ()
               (let ((query (if annotation
                                (or (plist-get annotation :quote) "")
                              (etaf-reader-selection-text session))))
                 (when (and query (not (string-empty-p query)))
                   (funcall closing)
                   (etaf-reader-search-book
                    session (substring query 0 (min 40 (length query))))))))))
         (note
          (lambda ()
            (etaf-reader-write-note
             session (and annotation (plist-get annotation :id)))))
         (remove
          (lambda ()
            (etaf-reader-guard
             session
             (lambda ()
               (when annotation
                 (etaf-reader-annotation-delete
                  session (plist-get annotation :id))))))))
    (list :closing closing :apply-mark apply-mark :choose-color choose-color
          :copy copy :search search :note note :remove remove)))

(defun etaf-reader--view-toolbar-content (theme annotation active-color
                                                active-kind actions)
  "Render the two-row popover content for the selection/annotation toolbar."
  (let ((apply-mark (plist-get actions :apply-mark))
        (choose-color (plist-get actions :choose-color))
        (closing (plist-get actions :closing)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :width 'stretch :height '(lh 1) :align-items 'center
             :gap '((lh 0) (ch 1))
         (flex :align-items 'center :gap '((lh 0) (ch 1))
           (expr (mapcar
                  (lambda (color-sym)
                    (let* ((color (symbol-name color-sym))
                           (selected (equal color active-color)))
                      (etaf-reader--toolbar-button
                       (if selected "◉" "●")
                       (etaf-reader-color (etaf-reader--color-key color) theme)
                       (format "用 %s 色标注" color)
                       (lambda () (funcall choose-color color))
                       selected
                       (format "用 %s 色标注" color))))
                  (etaf-reader-annotation-color-keys))))
         (box :flex-grow 1)
         (expr (etaf-reader--toolbar-button
                "高亮"
                (if (and annotation (equal active-kind "highlight"))
                    (etaf-reader-color :accent-text theme)
                  (etaf-reader-color :ink theme))
                "高亮显示"
                (lambda () (funcall apply-mark "highlight" active-color))
                (and annotation (equal active-kind "highlight"))))
         (expr (etaf-reader--toolbar-button
                "直线"
                (if (and annotation (equal active-kind "underline"))
                    (etaf-reader-color :accent-text theme)
                  (etaf-reader-color :ink theme))
                "直线下划线"
                (lambda () (funcall apply-mark "underline" active-color))
                (and annotation (equal active-kind "underline"))))
         (expr (etaf-reader--toolbar-button
                "波浪"
                (if (and annotation (equal active-kind "wavy"))
                    (etaf-reader-color :accent-text theme)
                  (etaf-reader-color :ink theme))
                "波浪下划线"
                (lambda () (funcall apply-mark "wavy" active-color))
                (and annotation (equal active-kind "wavy")))))
       (box :width 'stretch :height '(lh 1)
            :border-bottom (etaf-reader--line theme :line))
       (flex :width 'stretch :height '(lh 1) :align-items 'center
             :gap '((lh 0) (ch 2))
         (expr (etaf-reader--toolbar-button
                "复制" (etaf-reader-color :ink theme) "复制选中文字"
                (plist-get actions :copy)))
         (expr (etaf-reader--toolbar-button
                "写想法" (etaf-reader-color :ink theme) "为这段写想法"
                (plist-get actions :note)))
         (expr (etaf-reader--toolbar-button
                "搜索" (etaf-reader-color :ink theme) "在本书中搜索"
                (plist-get actions :search)))
         (expr (etaf-reader--toolbar-button
                "取消" (etaf-reader-color :muted theme) "关闭标注工具条"
                closing))
         (box :flex-grow 1)
         (expr (when annotation
                 (etaf-reader--toolbar-button
                  "删除" (etaf-reader-color :red theme) "删除这条标注"
                  (plist-get actions :remove)))))))))

(defun etaf-reader--view-toolbar (session)
  "Return the compact floating selection/annotation toolbar popover, or nil."
  (let* ((toolbar (etaf-reader--read session :toolbar))
         (theme (etaf-reader--read session :theme)))
    (when toolbar
      (let* ((start-line (plist-get toolbar :line))
             (end-line (max start-line
                            (or (plist-get toolbar :end-line) start-line)))
             (top (etaf-reader--read session :line))
             (metrics (etaf-reader--read session :metrics))
             (rows (max 1 (or (plist-get metrics :rows) 20)))
             (visible-count (max 1 (etaf-reader--visible-line-count session top)))
             (annotation (plist-get toolbar :annotation))
             (active-color (or (and annotation (plist-get annotation :color))
                               (etaf-reader--read session :last-color)
                               "yellow"))
             (active-kind (or (and annotation (plist-get annotation :kind))
                              (etaf-reader--read session :last-kind)
                              "highlight"))
             (actions (etaf-reader--toolbar-callbacks session annotation)))
        (when (and (>= start-line top) (< (- start-line top) visible-count))
          (let* ((start-slot (- start-line top))
                 (end-slot (min (1- visible-count)
                                (max start-slot (- end-line top))))
                 (end-row (% end-slot rows))
                 (below-p (< (+ end-row 6) rows))
                 (anchor-slot (if below-p end-slot start-slot))
                 (placement (if below-p 'bottom-start 'top-start))
                 (win-cols (or (etaf-reader--read session :window-columns) 80))
                 (pop-width (min 38 (max 30 (- win-cols 4)))))
            (etaf-view
             (etaf-ui-popover
                 :open t
                 :anchor (format "reader-line-%d" anchor-slot)
                 :placement placement
                 :width (list 'ch pop-width)
                 :on-close (plist-get actions :closing)
               (expr (etaf-reader--view-toolbar-content
                      theme annotation active-color active-kind actions))))))))))

;;; ---------------------------------------------------------------------------
;;; Reader
;;; ---------------------------------------------------------------------------

(defun etaf-reader--view-reader-chapter (session theme row offset current)
  "Return SESSION's sidebar entry for chapter ROW at OFFSET, CURRENT or not."
  (let* ((title (etaf-reader--single-line (or (plist-get row :title) "未命名")))
         (label (format "第 %d 章 %s" (1+ offset) title))
         (ch-ref (if current 'reader-toc-current
                   (intern (format "reader-toc-%d" offset)))))
    (etaf-view
     (etaf-ui-button :key offset
                     :ref ch-ref
                     :variant 'ghost :width 'stretch :height '(lh 1)
                     :padding '((lh 0) (ch 0))
                     :label label
                     :aria-label label
                     :aria-selected (and current t)
                     :on-press (lambda ()
                                 (etaf-reader-open-chapter session offset 0))
       (flex :width 'stretch :height '(lh 1) :align-items 'center
             :gap '((lh 0) (ch 1))
         (box :width '(px 2) :height '(lh 1) :flex-shrink 0
              :background-color (if current
                                    (etaf-reader-color :accent theme)
                                  (etaf-reader-color :sidebar theme)))
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
              :overflow 'hidden :wrap-mode 'none
           (text :font-weight (if current 'bold 'normal)
                 :color (if current (etaf-reader-color :accent-text theme)
                          (etaf-reader-color :muted theme))
                 (expr (etaf-reader--clip title 19)))))))))

(defun etaf-reader--view-reader-sidebar (session theme chapter)
  "Return SESSION's full-height scrollable reading sidebar for CHAPTER."
  (let* ((book (etaf-reader--read session :book))
         (chapters (etaf-reader--read session :chapters))
         (title (or (plist-get book :title) "未命名"))
         (author (etaf-reader--book-author book))
         (total (length chapters))
         (index (or (plist-get chapter :index) 0))
         (suffix (format " · 共 %d 章" total))
         (author-line (concat (etaf-reader--clip
                               author (max 4 (- 22 (string-width suffix))))
                              suffix))
         (percent (etaf-reader-percent session))
         (percent-str (etaf-reader-percent-text session)))
    (etaf-view
     (flex :flex-direction 'column :width '(ch 26) :height 'stretch
           :flex-shrink 0 :overflow 'hidden
           :region '(:id reader-sidebar :label "目录侧栏" :key ?w :direct t
                     :number-mode activate :neighbors (:right reader-main))
           :background-color (etaf-reader-color :sidebar theme)
           :border-right (etaf-reader--line theme :line)
           :padding '((lh 1) (ch 1) (lh 1) (ch 1)) :gap '((lh 0) (ch 0))
       (flex :flex-direction 'column :width 'stretch :height '(lh 2)
             :flex-shrink 0 :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 0))
             :border-bottom (etaf-reader--line theme :line)
         (box :height '(lh 1) :overflow 'hidden :wrap-mode 'none
           (text :font-weight 'bold (expr (etaf-reader--clip title 22))))
         (box :height '(lh 1) :overflow 'hidden :wrap-mode 'none
           (text :color (etaf-reader-color :muted theme) (expr author-line))))
       (box :height '(lh 1) :flex-shrink 0)
       (flex :width 'stretch :height '(lh 1) :flex-shrink 0
             :align-items 'center :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
         (text :font-weight 'bold :color (etaf-reader-color :dim theme) "目录")
         (box :flex-grow 1)
         (text :color (etaf-reader-color :dim theme)
               (expr (format "%d/%d" (1+ index) total))))
       (flex :flex-direction 'column :ref 'reader-toc-scroll
             :id "reader-toc-scroll"
             :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
             :min-height '(lh 0) :overflow 'scroll :gap '((lh 0) (ch 0))
             :aria-label "章节目录"
         (column :width 'stretch :flex-shrink 0 :item-gap '(lh 0)
           (expr (cl-loop for row in chapters
                          for offset from 0
                          collect (etaf-reader--view-reader-chapter
                                   session theme row offset
                                   (= offset index))))))
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
             :gap '((lh 0) (ch 0))
         (box :width 'stretch :height '(lh 1)
              :border-bottom (etaf-reader--line theme :line))
         (flex :width 'stretch :height '(lh 1) :align-items 'center
               :padding '((lh 0) (ch 1))
           (text :font-weight 'bold :color (etaf-reader-color :dim theme)
                 "全书进度")
           (box :flex-grow 1)
           (text :ref 'reader-sidebar-pct :id "reader-sidebar-pct"
                 :color (etaf-reader-color :muted theme)
                 (expr percent-str)))
         (box :width 'stretch :height '(lh 1) :overflow 'hidden :wrap-mode 'none
              :padding '((lh 0) (ch 1))
           (text :ref 'reader-sidebar-bar :id "reader-sidebar-bar"
                 (expr (etaf-reader--sidebar-bar-text theme percent 22))))
         (etaf-ui-button :label "全部目录" :variant 'secondary :width 'stretch
                         :on-press (lambda ()
                                     (etaf-reader-show-pane session 'toc))
           (box :width 'stretch :text-align 'center (text "全部目录"))))))))

(defun etaf-reader--view-reader-header (session theme layout available
                                                sidebar-shown)
  "Render the running header bar of SESSION's reading view."
  (let* ((book (etaf-reader--read session :book))
         (chapter (etaf-reader--read session :chapter))
         (chapter-title (etaf-reader--single-line
                         (or (plist-get chapter :title) "")))
         (chapter-index (1+ (or (plist-get chapter :index) 0)))
         (chapter-count (length (etaf-reader--read session :chapters))))
    (etaf-view
     (flex :width 'stretch :height '(lh 3) :flex-shrink 0
           :padding '((lh 1) (ch 2) (lh 0) (ch 2))
           :align-items 'flex-start :gap '((lh 0) (ch 1))
           :border-bottom (etaf-reader--line theme :line)
       (etaf-ui-button :label "书库" :variant 'ghost
                       :on-press (lambda () (etaf-reader-show-shelf session)))
       (flex :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0)
             :min-width '(ch 0) :justify-content 'center :gap '((lh 0) (ch 0))
         (box :height '(lh 1) :overflow 'hidden :wrap-mode 'none
              :font-weight 'bold
           (text (expr (or (plist-get book :title) ""))))
         (flex :width 'stretch :height '(lh 1) :align-items 'center
               :gap '((lh 0) (ch 0))
           (box :flex-shrink 1 :min-width '(ch 0) :overflow 'hidden
                :wrap-mode 'none
             (text :color (etaf-reader-color :muted theme)
                   (expr chapter-title)))
           (box :flex-shrink 0
             (text :color (etaf-reader-color :dim theme)
                   (expr (format "%s第 %d/%d 章"
                                 (if (string-empty-p chapter-title) "" " · ")
                                 chapter-index chapter-count))))))
       (etaf-ui-button :if (and (not (eq layout 'narrow)) (>= available 76))
                       :label "侧栏" :variant 'ghost
                       :aria-selected (and sidebar-shown t)
                       :on-press (lambda ()
                                   (etaf-reader--toggle-sidebar session)))
       (etaf-ui-button :label "目录" :variant 'ghost
                       :on-press (lambda ()
                                   (etaf-reader-show-pane session 'toc)))
       (etaf-ui-button :if (and (not (eq layout 'narrow)) (>= available 76))
                       :label "笔记" :variant 'ghost
                       :on-press (lambda ()
                                   (etaf-reader-show-pane session 'notes)))
       (etaf-ui-button :if (and (eq layout 'wide) (>= available 96))
                       :label "搜索" :variant 'ghost
                       :on-press
                       (lambda ()
                         (let ((q (etaf-call-with-input
                                   (lambda () (read-string "搜索全书：")))))
                           (unless (string-empty-p (string-trim q))
                             (etaf-reader--remember-position session)
                             (etaf-reader-search-book session (string-trim q))
                             (etaf-reader-show-pane session 'search)))))
       (etaf-ui-menu :label "更多"
                     :items '((:key settings :label "阅读设置")
                              (:key notes :label "笔记与划线")
                              (:key bookmarks :label "书签列表")
                              (:key add-bookmark :label "收藏这一页")
                              (:key search :label "搜索结果")
                              (:key back :label "返回跳转前")
                              (:key sidebar :label "切换侧栏")
                              (:key help :label "快捷键"))
                     :on-select (lambda (key)
                                  (pcase key
                                    ('add-bookmark
                                     (etaf-reader-add-bookmark session))
                                    ('back (etaf-reader-jump-back session))
                                    ('sidebar
                                     (etaf-reader--toggle-sidebar session))
                                    (_ (etaf-reader-show-pane session key)))))))))

(defun etaf-reader--view-reader-column (session theme slice col-index columns
                                                rows toolbar-open)
  "Render one reading column SLICE at COL-INDEX."
  (etaf-node
   'column
   (list :key (or (plist-get (car slice) :slot) col-index)
         :width (list 'ch (+ columns 5)) :flex-shrink 0
         :item-gap '(lh 0) :padding '((lh 1) (ch 2)))
   (if (or toolbar-open
           (cl-some (lambda (line) (eq (plist-get line :kind) 'img)) slice))
       (mapcar (lambda (line)
                 (etaf-reader--view-line session line theme))
               slice)
     (let ((id (format "reader-column-%d" col-index)))
       (list
        (etaf-node
         'box (list :width 'stretch :height (list 'lh rows)
                    :overflow 'hidden :wrap-mode 'none)
         (list (etaf-node
                'text (list :ref (intern id) :id id)
                (list (mapconcat
                       (lambda (line)
                         (etaf-reader--line-content session line theme))
                       slice "\n"))))))))))

(defun etaf-reader--view-reader (session)
  "Return the reading View of SESSION."
  (let* ((theme (etaf-reader--read session :theme))
         (metrics (etaf-reader--read session :metrics))
         (layout (plist-get metrics :layout))
         (spread (max 1 (or (plist-get metrics :spread) 1)))
         (rows (max 1 (or (plist-get metrics :rows) 20)))
         (columns (max 16 (or (plist-get metrics :columns) 40)))
         (lines (etaf-reader--read session :lines))
         (top (min (etaf-reader--read session :line) (max 0 (length lines))))
         (packed (etaf-reader--pack-columns session lines top rows spread))
         (slices (plist-get packed :slices))
         (sidebar-shown (and (etaf-reader--read session :sidebar)
                             (not (eq layout 'narrow))))
         (available (- (or (etaf-reader--read session :window-columns) 160)
                       (if sidebar-shown 26 0) 2))
         (body-columns (+ (* spread (+ columns 5)) (* (1- spread) 2)))
         (body-margin (max 0 (/ (- available body-columns) 2)))
         (chapter (etaf-reader--read session :chapter))
         (toolbar-open (not (null (etaf-reader--read session :toolbar)))))
    (etaf-view
     (flex :flex-direction 'row :width 'stretch :height 'stretch
           :on-direction (etaf-reader--action session :direction)
           :background-color (etaf-reader-color :bg theme)
           :color (etaf-reader-color :ink theme) :gap '((lh 0) (ch 0))
       (expr (when sidebar-shown
               (etaf-reader--view-reader-sidebar session theme chapter)))
       (flex :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0)
             :min-width '(ch 0) :height 'stretch :gap '((lh 0) (ch 0))
             :region '(:id reader-main :label "正文" :key ?t :direct t
                       :neighbors (:left reader-sidebar))
             :keys (etaf-reader--action session :wheel-keys)
         (expr (etaf-reader--view-reader-header
                session theme layout available sidebar-shown))
         (flex :ref 'reader-body :id "reader-body"
               :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
               :min-height '(lh 0) :align-items 'stretch
               :pointer 'text :on-drag (plist-get session :drag-handler)
               :gap (list '(lh 0) (list 'ch (if (> spread 1) 2 0)))
           (box :width (list 'ch body-margin) :flex-shrink 0)
           (expr (cl-loop for slice in slices
                          for col-index from 0
                          collect (etaf-reader--view-reader-column
                                   session theme slice col-index
                                   columns rows toolbar-open)))
           (box :width (list 'ch body-margin) :flex-shrink 0))
         (flex :width 'stretch :height '(lh 2) :flex-shrink 0
               :padding '((lh 0) (ch 2))
               :align-items 'center :gap '((lh 0) (ch 2))
               :border-top (list '(px 1) 'solid (etaf-reader-color :line theme))
           (box :height '(lh 1) :flex-shrink 0
                :color (etaf-reader-color :muted theme)
             (text :ref 'reader-page :id "reader-page"
                   (expr (concat (etaf-reader--page-label session) " · "
                                 (etaf-reader-percent-text session)))))
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                :height '(lh 1) :overflow 'hidden :wrap-mode 'none
                :text-align 'center :color (etaf-reader-color :dim theme)
             (text (expr (or (etaf-reader--read session :message)
                             (if (eq layout 'wide)
                                 "空格 翻页 · 拖拽 / v 选择 · s 搜索 · c 目录 · a 笔记 · o 设置 · d 侧栏"
                               "空格 翻页 · v 选择 · o 设置")))))))))))

(provide 'etaf-reader-views-reading)
;;; etaf-reader-views-reading.el ends here
