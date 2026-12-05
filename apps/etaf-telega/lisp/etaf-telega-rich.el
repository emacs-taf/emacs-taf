;;; etaf-telega-rich.el --- Rich message & interactive card views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Rich Telegram message content views for `etaf-telega': formatted text
;; entities (bold, italic, underline, strikethrough, inline code, pre blocks,
;; blockquotes, spoilers, clickable URLs, mentions and hashtags), forward and
;; via-bot headers, interactive polls, inline and reply keyboards, special
;; message cards (video-note, location, contact, call, dice, scheduled),
;; inline translation boxes, comment thread chips and service message pills.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)

(declare-function etaf-telega--plain-text "etaf-telega-views" (text))
(declare-function etaf-telega--one-line "etaf-telega-views" (text &optional limit))
(declare-function etaf-telega--duration-label "etaf-telega-views" (seconds))
(declare-function etaf-telega-open-link "etaf-telega-actions" (url))
(declare-function etaf-telega-toggle-spoiler "etaf-telega-actions" (&optional message-id))
(declare-function etaf-telega-vote-poll "etaf-telega-actions" (message-id option-ids))
(declare-function etaf-telega-stop-poll "etaf-telega-actions" (&optional message-id))
(declare-function etaf-telega-press-markup "etaf-telega-actions" (message-id button))
(declare-function etaf-telega-open-thread "etaf-telega-actions" (&optional message-id))
(declare-function etaf-telega-translate-message "etaf-telega-actions"
                  (&optional message-id language))
(declare-function etaf-telega-open-media "etaf-telega-app" (id))
(declare-function etaf-telega--chat-search-changed "etaf-telega-app" (query))

;;;; Forward & via-bot headers

(defun etaf-telega--forward-header (message)
  "Return forward/via-bot attribution row for MESSAGE, or nil."
  (let* ((fwd (plist-get message :forward))
         (via (plist-get message :via-bot))
         (from (and fwd (plist-get fwd :from)))
         (parts (delq nil
                      (list (when (and (stringp from) (not (string-empty-p from)))
                              (format "↪ 转发自 %s" (etaf-telega--plain-text from)))
                            (when (and (stringp via) (not (string-empty-p via)))
                              (format "via @%s" via))))))
    (when parts
      (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                 (list (etaf-node 'text (list :color (etaf-telega-color :accent)
                                              :font-style 'italic)
                                  (list (string-join parts " · "))))))))

;;;; Rich formatted text entities

(defun etaf-telega--split-entity-segments (text entities)
  "Split TEXT into flat `(START END TYPES URL LANG)' segments for ENTITIES."
  (let* ((len (length text))
         (points (list 0 len)))
    (dolist (ent entities)
      (let* ((off (max 0 (min len (or (plist-get ent :offset) 0))))
             (end (max off (min len (+ off (or (plist-get ent :length) 0))))))
        (when (< off end)
          (push off points)
          (push end points))))
    (setq points (sort (delete-dups points) #'<))
    (let (segments)
      (while (cdr points)
        (let* ((s (car points))
               (e (cadr points))
               (types nil)
               (url nil)
               (lang nil))
          (dolist (ent entities)
            (let* ((off (or (plist-get ent :offset) 0))
                   (end (+ off (or (plist-get ent :length) 0))))
              (when (and (<= off s) (>= end e))
                (push (plist-get ent :type) types)
                (when (plist-get ent :url) (setq url (plist-get ent :url)))
                (when (plist-get ent :lang) (setq lang (plist-get ent :lang))))))
          (push (list s e (nreverse types) url lang) segments))
        (setq points (cdr points)))
      (nreverse segments))))

(defun etaf-telega--entity-node (message-id slice types url lang revealed-p)
  "Return an ETAF node for text SLICE styled by entity TYPES."
  (let* ((ink (etaf-telega-color :ink))
         (accent (etaf-telega-color :accent))
         (muted (etaf-telega-color :muted))
         (surface2 (etaf-telega-color :surface-2))
         (border (etaf-telega-color :border)))
    (cond
     ((and (memq 'spoiler types) (not revealed-p))
      (etaf-node 'text (list :background-color surface2 :color muted
                             :pointer 'hand :role 'button :tab-index 0
                             :aria-label "显示剧透内容"
                             :help-echo "点击或按 S 查看剧透内容"
                             :on-press (lambda ()
                                         (etaf-telega-toggle-spoiler message-id)))
                 (list " ▓▓▓ 剧透内容 ")))
     ((memq 'pre types)
      (etaf-node 'flex (list :flex-direction 'column :width 'stretch
                             :margin '((lh 0) (ch 0))
                             :padding '((lh 0) (ch 1))
                             :background-color surface2
                             :border-left (list '(px 2) 'solid accent))
                 (delq nil
                       (list (when (and (stringp lang) (not (string-empty-p lang)))
                               (etaf-node 'text (list :color muted :font-weight 'bold)
                                          (list lang)))
                             (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                        (list (etaf-node 'text (list :color ink)
                                                         (list slice))))))))
     ((memq 'blockquote types)
      (etaf-node 'box (list :width 'stretch :wrap-mode 'word
                            :padding-inline '(ch 1)
                            :border-left (list '(px 3) 'solid border)
                            :color muted :font-style 'italic)
                 (list (etaf-node 'text (list :color muted :font-style 'italic)
                                  (list slice)))))
     ((or (memq 'url types) (memq 'text-url types))
      (let* ((target (or url slice))
             (decos (delq nil (list 'underline
                                    (when (memq 'strikethrough types) 'line-through))))
             (props (list :color accent
                          :text-decoration-line (if (= (length decos) 1) (car decos) decos)
                          :pointer 'hand :role 'link :tab-index 0
                          :aria-label (format "打开链接 %s" target)
                          :help-echo target
                          :on-press (lambda () (etaf-telega-open-link target)))))
        (when (memq 'bold types) (setq props (append props '(:font-weight bold))))
        (when (memq 'italic types) (setq props (append props '(:font-style italic))))
        (etaf-node 'text props (list slice))))
     ((memq 'hashtag types)
      (etaf-node 'text (list :color accent
                             :pointer 'hand :role 'button :tab-index 0
                             :aria-label (format "搜索标签 %s" slice)
                             :help-echo (format "在当前对话搜索 %s" slice)
                             :on-press (lambda () (etaf-telega--chat-search-changed slice)))
                 (list slice)))
     (t
      (let ((props (list :color (cond ((or (memq 'code types)
                                           (memq 'mention types)
                                           (memq 'bot-command types))
                                       accent)
                                      (t ink)))))
        (when (memq 'bold types) (setq props (append props '(:font-weight bold))))
        (when (memq 'italic types) (setq props (append props '(:font-style italic))))
        (let ((decos (delq nil (list (when (memq 'underline types) 'underline)
                                     (when (memq 'strikethrough types) 'line-through)))))
          (when decos
            (setq props (append props (list :text-decoration-line
                                            (if (= (length decos) 1) (car decos) decos))))))
        (when (or (memq 'code types) (and (memq 'spoiler types) revealed-p))
          (setq props (append props (list :background-color surface2))))
        (etaf-node 'text props (list slice)))))))

(defun etaf-telega--segment-lines (text segments)
  "Group entity SEGMENTS over TEXT into line paragraphs and block segments.
Returns a list of items, each either `(:block SEG-NODE-ARGS)' for `pre' /
`blockquote' or `(:line LIST-OF-INLINE-ARGS)' for one visual paragraph line."
  (let (items cur-line)
    (cl-labels ((flush-line ()
                  (when cur-line
                    (push (list :line (nreverse cur-line)) items)
                    (setq cur-line nil))))
      (dolist (seg segments)
        (pcase-let ((`(,s ,e ,types ,url ,lang) seg))
          (let ((slice (substring text s e)))
            (if (or (memq 'pre types) (memq 'blockquote types))
                (progn
                  (flush-line)
                  (push (list :block (list slice types url lang)) items))
              (let ((parts (split-string slice "\n" nil)))
                (while parts
                  (let ((piece (car parts)))
                    (unless (string-empty-p piece)
                      (push (list piece types url lang) cur-line)))
                  (when (cdr parts)
                    (flush-line)
                    ;; Preserve intentional blank lines inside a message.
                    (when (and (string-empty-p (car parts))
                               (or (null (cadr parts))
                                   (string-empty-p (cadr parts))))
                      (push (list :line (list (list " " nil nil nil))) items)))
                  (setq parts (cdr parts))))))))
      (flush-line))
    (nreverse items)))

(defun etaf-telega--rich-text-view (message revealed-p)
  "Return MESSAGE's body View with rich entity formatting when present."
  (let ((text (or (plist-get message :text) ""))
        (entities (plist-get message :entities))
        (id (plist-get message :id)))
    (unless (string-empty-p text)
      (if (null entities)
          (etaf-node 'box (list :flex-grow 1 :flex-basis 'auto
                                :flex-shrink 1 :min-width '(ch 0)
                                :wrap-mode 'word)
                     (list (etaf-node 'text (list :color (etaf-telega-color :ink))
                                      (list text))))
        (let* ((segments (etaf-telega--split-entity-segments text entities))
               (grouped (etaf-telega--segment-lines text segments))
               (render-part (lambda (part)
                              (pcase-let ((`(,slice ,types ,url ,lang) part))
                                (etaf-telega--entity-node
                                 id slice types url lang revealed-p)))))
          (if (and (= (length grouped) 1)
                   (eq (car (car grouped)) :line))
              (etaf-node 'box (list :flex-grow 1 :flex-basis 'auto
                                    :flex-shrink 1 :min-width '(ch 0)
                                    :wrap-mode 'word)
                         (mapcar render-part (cadr (car grouped))))
            (etaf-node 'flex (list :flex-direction 'column :width 'stretch
                                   :flex-grow 1 :flex-shrink 1 :min-width '(ch 0))
                       (mapcar
                        (lambda (item)
                          (if (eq (car item) :block)
                              (funcall render-part (cadr item))
                            (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                       (mapcar render-part (cadr item)))))
                        grouped))))))))

;;;; Interactive poll card

(defun etaf-telega--poll-bar (percent)
  "Return a compact ASCII/Unicode progress bar for PERCENT (0..100)."
  (let* ((width 12)
         (filled (round (* width (/ (max 0 (min 100 (or percent 0))) 100.0))))
         (empty (max 0 (- width filled))))
    (concat (make-string filled ?█) (make-string empty ?░))))

(defun etaf-telega--poll-view (message)
  "Return interactive poll card View for MESSAGE, or nil."
  (when-let* ((poll (plist-get message :poll)))
    (let* ((id (plist-get message :id))
           (question (etaf-telega--plain-text (or (plist-get poll :question) "")))
           (options (plist-get poll :options))
           (total (or (plist-get poll :total) 0))
           (closed (plist-get poll :closed))
           (anonymous (plist-get poll :anonymous))
           (multiple (plist-get poll :multiple))
           (quiz (eq (plist-get poll :type) 'quiz))
           (chosen-indices
            (cl-loop for o in options for i from 0
                     when (plist-get o :chosen) collect i))
           (voted-p (or closed (not (null chosen-indices))))
           (kind-label (string-join
                        (delq nil (list (if quiz "测验" "投票")
                                        (when anonymous "匿名")
                                        (when multiple "多选")
                                        (when closed "已结束")))
                        " · "))
           (accent (etaf-telega-color :accent))
           (muted (etaf-telega-color :muted))
           (ink (etaf-telega-color :ink))
           (surface2 (etaf-telega-color :surface-2))
           (border (etaf-telega-color :border)))
      (etaf-node
       'flex (list :flex-direction 'column :width 'stretch
                   :padding '((lh 0) (ch 1))
                   :border (list '(px 1) 'solid border)
                   :background-color surface2)
       (append
        (list (etaf-node 'text (list :color muted) (list kind-label))
              (etaf-node 'text (list :font-weight 'bold :color ink) (list question)))
        (cl-loop
         for opt in options
         for idx from 0
         collect
         (let* ((opt-idx idx)
                (chosen (plist-get opt :chosen))
                (pct (or (plist-get opt :percent) 0))
                (votes (or (plist-get opt :voters) (plist-get opt :votes) 0))
                (opt-text (etaf-telega--plain-text (or (plist-get opt :text) "")))
                (mark (cond (chosen "●") (closed "○") (t "○")))
                (next-ids
                 (cond
                  (multiple
                   (if chosen (remove opt-idx chosen-indices)
                     (append chosen-indices (list opt-idx))))
                  (chosen nil)
                  (t (list opt-idx))))
                (row-props
                 (append
                  (list :flex-direction 'row :align-items 'center
                        :column-gap '(ch 1) :width 'stretch
                        :padding-inline '(ch 1))
                  (when chosen
                    (list :border-left (list '(px 2) 'solid accent)))
                  (unless closed
                    (list :pointer 'hand :role 'button :tab-index 0
                          :aria-label (format "投票：%s" opt-text)
                          :hover-style
                          (unless chosen
                            (list :background-color (etaf-telega-color :selected)))
                          :on-press (lambda () (etaf-telega-vote-poll id next-ids)))))))
           (etaf-node
            'flex row-props
            (delq nil
                  (list (etaf-node 'text (list :color (if chosen accent muted))
                                   (list mark))
                        (etaf-node 'text (list :color ink
                                               :font-weight (if chosen 'bold 'normal))
                                   (list opt-text))
                        (when voted-p
                          (etaf-node 'text (list :color (if chosen accent muted))
                                     (list (format "%s %d%% (%d)"
                                                   (etaf-telega--poll-bar pct)
                                                   pct votes)))))))))
        (list
         (etaf-node
          'flex (list :flex-direction 'row :align-items 'center
                      :column-gap '(ch 2) :width 'stretch)
          (delq nil
                (list (etaf-node 'text (list :color muted)
                                 (list (format "共 %d 人投票" total)))
                      (when (and (not closed) (plist-get message :outgoing))
                        (etaf-node 'box (list :color accent :pointer 'hand
                                              :role 'button :tab-index 0
                                              :aria-label "结束投票"
                                              :on-press (lambda () (etaf-telega-stop-poll id)))
                                   (list "结束投票"))))))))))))

;;;; Inline & reply keyboards

(defun etaf-telega--inline-keyboard-view (message)
  "Return inline keyboard button rows for MESSAGE, or nil."
  (let ((markup (plist-get message :markup))
        (id (plist-get message :id)))
    (when (and markup (eq (plist-get markup :kind) 'inline)
               (plist-get markup :rows))
      (etaf-node
       'flex (list :flex-direction 'column :width 'stretch :row-gap '(lh 0))
       (mapcar
        (lambda (row)
          (etaf-node
           'flex (list :flex-direction 'row :width 'stretch :column-gap '(ch 1))
           (mapcar
            (lambda (btn)
              (let* ((button btn)
                     (label (concat (etaf-telega--plain-text (or (plist-get button :text) ""))
                                    (if (eq (plist-get button :kind) 'url) " ↗" ""))))
                (etaf-node
                 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                            :text-align 'center :padding-inline '(ch 1)
                            :color (etaf-telega-color :accent)
                            :background-color (etaf-telega-color :surface-2)
                            :border (list '(px 1) 'solid (etaf-telega-color :border))
                            :pointer 'hand :role 'button :tab-index 0
                            :aria-label label
                            :hover-style (list :background-color (etaf-telega-color :selected))
                            :on-press (lambda () (etaf-telega-press-markup id button)))
                 (list label))))
            row)))
        (plist-get markup :rows))))))

(defun etaf-telega--reply-keyboard-strip (messages)
  "Return a reply keyboard strip from the latest message carrying one, or nil."
  (let* ((holder (cl-find-if
                  (lambda (m)
                    (let ((mk (plist-get m :markup)))
                      (and mk (eq (plist-get mk :kind) 'reply)
                           (plist-get mk :rows))))
                  (reverse messages)))
         (id (and holder (plist-get holder :id)))
         (rows (and holder (plist-get (plist-get holder :markup) :rows))))
    (when rows
      (etaf-node
       'flex (list :flex-direction 'column :width 'stretch
                   :padding-bottom '(lh 1) :row-gap '(lh 0))
       (mapcar
        (lambda (row)
          (etaf-node
           'flex (list :flex-direction 'row :width 'stretch :column-gap '(ch 1))
           (mapcar
            (lambda (btn)
              (let* ((button btn)
                     (label (etaf-telega--plain-text (or (plist-get button :text) ""))))
                (etaf-node
                 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                            :text-align 'center :padding-inline '(ch 1)
                            :color (etaf-telega-color :ink)
                            :background-color (etaf-telega-color :surface-2)
                            :border (list '(px 1) 'solid (etaf-telega-color :border))
                            :pointer 'hand :role 'button :tab-index 0
                            :aria-label label
                            :hover-style (list :background-color (etaf-telega-color :selected))
                            :on-press (lambda () (etaf-telega-press-markup id button)))
                 (list label))))
            row)))
        (seq-take rows 3))))))

;;;; Special message cards, translation, thread chip, service pill

(defun etaf-telega--special-content-view (message)
  "Return special card Views (video-note, location, contact, call, dice) or nil."
  (let ((id (plist-get message :id))
        (kind (plist-get message :kind))
        (accent (etaf-telega-color :accent))
        (muted (etaf-telega-color :muted))
        (surface2 (etaf-telega-color :surface-2))
        cards)
    (when (eq kind 'video-note)
      (push (etaf-node
             'box (list :padding-inline '(ch 1) :background-color surface2
                        :color accent :pointer 'hand :role 'button :tab-index 0
                        :aria-label "播放圆形视频消息"
                        :on-press (lambda () (etaf-telega-open-media id)))
             (list (format "◉ 视频消息 (%s)"
                           (etaf-telega--duration-label (plist-get message :duration)))))
            cards))
    (when-let* ((loc (plist-get message :location)))
      (let ((title (or (plist-get loc :title) "位置"))
            (addr (or (plist-get loc :address) ""))
            (lat (plist-get loc :lat))
            (lon (plist-get loc :lon)))
        (push (etaf-node
               'text (list :color accent)
               (list (format "位置：%s%s (%.4f, %.4f)"
                             (etaf-telega--plain-text title)
                             (if (string-empty-p addr) "" (concat " · " addr))
                             (or lat 0) (or lon 0))))
              cards)))
    (when-let* ((c (plist-get message :contact)))
      (push (etaf-node
             'text (list :color accent)
             (list (format "联系人：%s%s"
                           (etaf-telega--plain-text (or (plist-get c :name) "?"))
                           (if (and (plist-get c :phone)
                                    (not (string-empty-p (plist-get c :phone))))
                               (format " · %s" (plist-get c :phone))
                             ""))))
            cards))
    (when-let* ((call (plist-get message :call)))
      (push (etaf-node
             'text (list :color muted)
             (list (format "%s通话（%s%s）"
                           (if (plist-get call :video) "视频" "语音")
                           (or (plist-get call :status) "结束")
                           (if (> (or (plist-get call :duration) 0) 0)
                               (format " · %s"
                                       (etaf-telega--duration-label
                                        (plist-get call :duration)))
                             ""))))
            cards))
    (when-let* ((dice (plist-get message :dice)))
      (push (etaf-node
             'text (list :color accent :font-weight 'bold)
             (list (format "%s 点数：%s"
                           (or (plist-get dice :emoji) "🎲")
                           (or (plist-get dice :value) "?"))))
            cards))
    (when (plist-get message :scheduled)
      (push (etaf-node 'text (list :color muted)
                       (list (format "定时发送：%s" (or (plist-get message :time) ""))))
            cards))
    (nreverse cards)))

(defun etaf-telega--translation-view (message-id translation)
  "Return inline TRANSLATION box for MESSAGE-ID when shown, else nil."
  (when (and translation (plist-get translation :shown)
             (stringp (plist-get translation :text)))
    (etaf-node
     'flex (list :flex-direction 'row :align-items 'flex-start
                 :column-gap '(ch 1) :width 'stretch
                 :padding-inline '(ch 1)
                 :border-left (list '(px 2) 'solid (etaf-telega-color :accent))
                 :background-color (etaf-telega-color :surface-2))
     (list (etaf-node 'box (list :flex-grow 1 :flex-basis 'auto
                                 :flex-shrink 1 :min-width '(ch 0))
                      (list (etaf-node 'text (list :color (etaf-telega-color :ink))
                                       (list (format "译文：%s"
                                                     (plist-get translation :text))))))
           (etaf-node 'box (list :flex-shrink 0 :color (etaf-telega-color :muted)
                                 :pointer 'hand :role 'button :tab-index 0
                                 :aria-label "收起译文"
                                 :on-press (lambda ()
                                             (etaf-telega-translate-message message-id)))
                      (list "收起"))))))

(defun etaf-telega--thread-chip (message in-thread)
  "Return clickable comments chip for MESSAGE when it has replies."
  (let ((count (or (plist-get message :reply-count) 0))
        (id (plist-get message :id)))
    (when (and (not in-thread) (> count 0))
      (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1)
                            :color (etaf-telega-color :accent)
                            :background-color (etaf-telega-color :surface-2)
                            :pointer 'hand :role 'button :tab-index 0
                            :aria-label (format "打开 %d 条评论" count)
                            :help-echo "查看评论串 (C)"
                            :hover-style (list :background-color (etaf-telega-color :selected))
                            :on-press (lambda () (etaf-telega-open-thread id)))
                 (list (format "%d 条评论 →" count))))))

(defun etaf-telega--service-message-view (msg-ref message separator)
  "Return centered muted pill View for a service MESSAGE."
  (etaf-node
   'flex (list :ref msg-ref :tab-index -1
               :flex-direction 'column :align-items 'center :width 'stretch
               :padding '((lh 1) (ch 2))
               :background-color (etaf-telega-color :chat-bg))
   (delq nil
         (list (when separator
                 (etaf-node 'box (list :padding-inline '(ch 2) :margin-bottom '(lh 1)
                                       :background-color (etaf-telega-color :surface-2)
                                       :color (etaf-telega-color :muted))
                            (list separator)))
               (etaf-node 'box (list :padding-inline '(ch 2)
                                     :background-color (etaf-telega-color :surface-2)
                                     :color (etaf-telega-color :muted))
                          (list (etaf-telega--plain-text
                                 (or (plist-get message :text)
                                     (plist-get message :service)
                                     "系统消息"))))))))

(provide 'etaf-telega-rich)
;;; etaf-telega-rich.el ends here
