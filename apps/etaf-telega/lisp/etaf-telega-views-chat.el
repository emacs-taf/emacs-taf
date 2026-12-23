;;; etaf-telega-views-chat.el --- Chat screen, message rows & composer views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view components for the chat header, pinned/topic/mode/filter banners,
;; message rows (bubble and compact layouts), composer, send options, upload
;; strip, completion popovers and empty chat placeholder.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)
(require 'etaf-telega-format)
(require 'etaf-telega-rich)

;;;; Composer strips & popovers

(defun etaf-telega--send-options-strip (model actions)
  "Return the pending send options as clickable chips, or nil."
  (let* ((options (etaf-telega-model-send-options model))
         (chips (delq nil
                      (list (when (plist-get options :silent)
                              (etaf-telega--send-chip
                               "静默" (etaf-telega--cb actions :toggle-silent)))
                            (when (plist-get options :no-preview)
                              (etaf-telega--send-chip
                               "不预览链接"
                               (etaf-telega--cb actions :toggle-link-preview)))
                            (when (plist-get options :at)
                              (etaf-telega--send-chip
                               (format "定时 %s"
                                       (format-time-string "%m-%d %H:%M"
                                                           (plist-get options :at)))
                               (etaf-telega--cb actions :clear-schedule)))
                            (when (plist-get options :markdown)
                              (etaf-telega--send-chip
                               "Markdown"
                               (etaf-telega--cb actions :toggle-markdown)))))))
    (when chips
      (etaf-node 'flex (list :flex-direction 'row :align-items 'center
                             :column-gap '(ch 1) :width 'stretch
                             :padding-bottom '(lh 1))
                 chips))))

(defun etaf-telega--upload-strip (model)
  "Return the pending upload's progress line, or nil."
  (when-let* ((upload (etaf-value (plist-get model :upload))))
    (etaf-node 'flex (list :flex-direction 'row :align-items 'center
                           :column-gap '(ch 1) :width 'stretch
                           :padding-bottom '(lh 1))
               (list (etaf-node 'text (list :color (etaf-telega-color :accent))
                                (list (format "正在上传 %s：%d%%"
                                              (or (plist-get upload :name) "文件")
                                              (round (* 100
                                                        (or (plist-get upload :progress)
                                                            0))))))
                     (etaf-node 'text (list :color (etaf-telega-color :muted))
                                (list "C-c C-u 取消"))))))

(defun etaf-telega--popover-item-row (entry i index actions)
  "Return one completion popover row for ENTRY at index I."
  (let ((item entry)
        (sel (= i index)))
    (etaf-node
     'flex (list :flex-direction 'row :align-items 'center
                 :column-gap '(ch 1) :width 'stretch
                 :background-color (when sel (etaf-telega-color :selected))
                 :role 'button :tab-index 0
                 :aria-label (plist-get item :label)
                 :hover-style (unless sel
                                (list :background-color (etaf-telega-color :selected)))
                 :on-press (lambda ()
                             (etaf-telega--dispatch actions :popover-choose item)))
     (list (etaf-node 'text nil (list (plist-get item :label)))))))

(defun etaf-telega--popover-panel (model actions)
  "Return the composer's open completion popover, or nil."
  (when-let* ((popover (etaf-value (plist-get model :popover))))
    (let ((index (or (plist-get popover :index) 0)))
      (etaf-node
       'flex (list :flex-direction 'column :width 'stretch
                   :background-color (etaf-telega-color :surface-2)
                   :border (list '(px 1) 'solid (etaf-telega-color :border))
                   :padding '((lh 0) (ch 1)) :margin-bottom '(lh 1)
                   :max-height '(lh 9) :overflow 'hidden)
       (cons (etaf-node 'text (list :color (etaf-telega-color :muted)
                                    :font-weight 'bold)
                        (list (format "%s · C-n/C-p 选择 · RET/C-c C-j 插入"
                                      (or (plist-get popover :title) ""))))
             (cl-loop for item in (plist-get popover :items) for i from 0
                      collect (etaf-telega--popover-item-row item i index actions)))))))

;;;; Chat bar

(defconst etaf-telega--chat-menu-items
  '((:key details :label "对话信息 (C-c i)" :icon info)
    (:key search :label "搜索消息 (/)" :icon search)
    (:key filter :label "按类型筛选 (C-c /)" :icon filter)
    (:key scheduled :label "定时消息 (C-c S)" :icon clock)
    (:key topics :label "论坛话题 (C-c T)" :icon list)
    (:key poll :label "发起投票" :icon check)
    (:key newest :label "跳到最新消息 (>)" :icon chevron-down)
    (:key reload :label "重新载入 (g)" :icon refresh)
    (:key help :label "键盘快捷键" :icon info)
    (:key back :label "关闭对话 (q)" :icon close))
  "Items of the chat header's more menu.")

(etaf-define-component etaf-telega-chat-bar (&key model back actions)
  "Render the open chat's header; BACK adds the return-to-list button."
  :render
  (let* ((chat (etaf-value (plist-get model :chat)))
         (chat-id (plist-get chat :id))
         (title (or (plist-get chat :title) "?"))
         (action (or (and chat-id (etaf-telega-model-chat-action model chat-id))
                     (plist-get chat :action)))
         (topic (etaf-telega-model-topic model))
         (subtitle (if topic
                       (format "话题：%s" (etaf-telega--plain-text (plist-get topic :title)))
                     (etaf-telega--chat-meta chat action)))
         (query (etaf-value (plist-get model :chat-search)))
         (back-btn (and back (etaf-telega--bar-button
                              'chevron-left "返回会话列表 (q)"
                              (etaf-telega--cb actions :back)))))
    (if query
        (etaf-telega--bar
         (list (etaf-telega--bar-button 'chevron-left "关闭搜索 (ESC)"
                                        (etaf-telega--cb actions :chat-search-exit))
               (etaf-view
                (etaf-ui-search-field :ref 'telega-chat-search
                                   :value (plist-get model :chat-search)
                                   :placeholder "搜索消息" :icon t
                                   :on-change (etaf-telega--cb actions :chat-search-changed)
                                   :on-cancel (etaf-telega--cb actions :chat-search-cancelled))))
         t)
      (etaf-telega--bar
       (list back-btn
             (etaf-node 'box (list :flex-shrink 1 :flex-grow 1 :flex-basis '(ch 0)
                                   :min-width '(ch 0) :padding-inline '(ch 1))
                        (list (etaf-telega--bar-title
                               (concat (etaf-telega--plain-text title)
                                       (if (plist-get chat :verified) " ✓" "")
                                       (if (plist-get chat :is-bot) " [Bot]" ""))
                               subtitle)))
             (etaf-telega--bar-button 'search "搜索消息 (/)"
                                      (etaf-telega--cb actions :chat-search))
             (etaf-telega--bar-button 'sidebar "对话信息 (C-c i / r)"
                                      (etaf-telega--cb actions :toggle-details))
             (etaf-telega--bar-button 'info "键盘快捷键 (?)"
                                      (etaf-telega--cb actions :show-help))
             (etaf-telega--bar-menu 'more-vertical "更多" etaf-telega--chat-menu-items
                                    (etaf-telega--cb actions :chat-menu-select)
                                    'bottom-end))))))

;;;; Message rendering helpers

(defun etaf-telega--media-grid (media kind)
  "Return (COLUMNS . ROWS) showing MEDIA of KIND at its aspect ratio."
  (let* ((cell (etaf-telega--cell))
         (cw (car cell))
         (lh (cdr cell))
         (width (max 1 (or (plist-get media :width) 4)))
         (height (max 1 (or (plist-get media :height) 3)))
         (limit (if (eq kind 'sticker) '(160 . 160) '(432 . 432)))
         (scale (min (/ (float (car limit)) width)
                     (/ (float (cdr limit)) height))))
    (cons (max 2 (round (/ (* width scale) cw)))
          (max 1 (round (/ (* height scale) lh))))))

(defun etaf-telega--media-columns (message)
  "Return the width in columns of MESSAGE's thumbnail, or nil without one."
  (when-let* ((media (plist-get message :media))
              ((plist-get media :src))
              ((display-images-p)))
    (car (etaf-telega--media-grid media (plist-get message :kind)))))

(defun etaf-telega--media-view (message inset actions)
  "Return the clickable thumbnail View of MESSAGE, or nil without one."
  (when-let* ((media (plist-get message :media))
              (src (plist-get media :src))
              ((display-images-p)))
    (let ((grid (etaf-telega--media-grid media (plist-get message :kind)))
          (id (plist-get message :id)))
      (etaf-node 'box (list :overflow 'hidden :flex-shrink 0
                            :pointer 'hand :help-echo "预览 (RET)" :role 'button :tab-index 0
                            :on-press (lambda ()
                                        (etaf-telega--dispatch actions :open-media id)))
                 (list (etaf-node 'image
                                  (list :src src :columns (car grid)
                                        :rows (cdr grid) :inset inset)
                                  nil))))))

(defun etaf-telega--media-duration (message)
  "Return the play prompt shown under MESSAGE's video thumbnail, or nil."
  (when (and (memq (plist-get message :kind) '(video animation))
             (etaf-telega--media-columns message))
    (etaf-node 'flex (list :flex-direction 'row :column-gap '(ch 1)
                           :color (etaf-telega-color :accent))
               (list (etaf-ui-icon 'play :color (etaf-telega-color :accent))
                     (etaf-node 'text nil
                                (list (etaf-telega--duration-label
                                       (plist-get message :duration))))))))

(defun etaf-telega--message-quote (reply &optional jump)
  "Return the quote of REPLY: its sender over one line behind a colored bar."
  (let ((color (etaf-telega-sender-color (plist-get reply :sender))))
    (etaf-node 'flex (append
                      (list :flex-direction 'column :min-width '(ch 0)
                            :align-self 'stretch :padding-inline '(ch 1)
                            :border-left (list '(px 3) 'solid color))
                      (when jump
                        (list :role 'button :tab-index 0
                              :help-echo "跳到被引消息"
                              :aria-label "跳到被引消息"
                              :hover-style
                              (list :background-color (etaf-telega-color :surface-2))
                              :on-press jump)))
               (list (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                                (list (etaf-node 'text (list :font-weight 'bold :color color)
                                                 (list (etaf-telega--plain-text
                                                        (or (plist-get reply :sender) "?"))))))
                     (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                                (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                 (list (etaf-telega--reply-text reply)))))))))

(defun etaf-telega--message-meta (message)
  "Return MESSAGE's muted meta: signature, views, pinned, edited, time and tick."
  (let* ((views (plist-get message :views))
         (sig (plist-get message :signature))
         (muted (etaf-telega-color :muted))
         (tick (cond ((not (plist-get message :outgoing)) "")
                     ((plist-get message :sending) " ⏳")
                     ((plist-get message :read) " ✓✓")
                     (t " ✓"))))
    (etaf-node
     'flex (list :flex-direction 'row :flex-shrink 0 :column-gap '(ch 1)
                 :color muted)
     (delq nil
           (list (when (and (stringp sig) (not (string-empty-p sig)))
                   (etaf-node 'text nil (list (etaf-telega--plain-text sig))))
                 (when views (etaf-ui-icon 'eye :color muted))
                 (when views
                   (etaf-node 'text nil (list (etaf-telega--count-label views))))
                 (etaf-node 'text nil
                            (list (concat (if (plist-get message :pinned) "置顶 " "")
                                          (if (plist-get message :edited) "已编辑 " "")
                                          (or (plist-get message :time) "")
                                          tick))))))))

(defun etaf-telega--message-body (message reactions revealed-p actions)
  "Return MESSAGE's text and meta rows, with the REACTIONS View or nil."
  (let* ((text-view (etaf-telega--rich-text-view message revealed-p actions))
         (row (lambda (lead)
                (etaf-node 'flex (list :flex-direction 'row :align-items 'flex-end
                                       :justify-content 'flex-end :flex-wrap 'wrap
                                       :column-gap '(ch 2) :width 'stretch)
                           (delq nil (list lead (etaf-telega--message-meta message)))))))
    (if reactions
        (delq nil (list text-view
                        (funcall row (etaf-node 'box (list :flex-grow 1 :flex-shrink 1
                                                           :min-width '(ch 0))
                                                (list reactions)))))
      (list (funcall row text-view)))))

(defun etaf-telega--message-parts
    (message head bubble revealed-p translation in-thread actions)
  "Return the content Views of MESSAGE; HEAD adds the sender name."
  (let* ((sender (or (plist-get message :sender) "?"))
         (reply (plist-get message :reply))
         (reactions (plist-get message :reactions))
         (id (plist-get message :id))
         (pad (lambda (view)
                (if bubble
                    (etaf-node 'flex (list :flex-direction 'column :width 'stretch
                                           :min-width '(ch 0) :padding-inline '(ch 2))
                               (list view))
                  view))))
    (append
     (when head
       (list (funcall
              pad (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                             (list (etaf-node 'text
                                              (list :font-weight 'bold
                                                    :color (if (plist-get message :outgoing)
                                                               (etaf-telega-color :accent)
                                                             (etaf-telega-sender-color sender)))
                                              (list (etaf-telega--plain-text sender))))))))
     (when-let* ((fwd (etaf-telega--forward-header message)))
       (list (funcall pad fwd)))
     (when reply
       (list (funcall pad
                      (etaf-telega--message-quote
                       reply
                       (lambda ()
                         (etaf-telega--dispatch
                          actions :show-message (plist-get reply :id)))))))
     (delq nil (list (etaf-telega--media-view
                      message (cons (if (or head reply) 6 0) 6) actions)))
     (mapcar pad (delq nil (list (etaf-telega--media-duration message))))
     (mapcar pad (etaf-telega--special-content-view message actions))
     (when-let* ((poll-view (etaf-telega--poll-view message actions)))
       (list (funcall pad poll-view)))
     (mapcar (lambda (line)
               (funcall pad (etaf-node 'text (list :color (etaf-telega-color :accent))
                                       (list line))))
             (etaf-telega--message-extras message))
     (mapcar pad
             (etaf-telega--message-body
              message
              (when reactions
                (etaf-view
                 (etaf-ui-reactions
                  :items reactions
                  :choices etaf-telega-reaction-choices
                  :add-label "添加表情"
                  :on-toggle (lambda (key)
                               (etaf-telega--dispatch actions :react id key)))))
              revealed-p actions))
     (when-let* ((trans-view (etaf-telega--translation-view id translation actions)))
       (list (funcall pad trans-view)))
     (when-let* ((kbd-view (etaf-telega--inline-keyboard-view message actions)))
       (list (funcall pad kbd-view)))
     (when-let* ((thread-chip (etaf-telega--thread-chip message in-thread actions)))
       (list (funcall pad thread-chip))))))

(defun etaf-telega--message-gutter (message head)
  "Return the four-cell gutter of MESSAGE: the avatar when HEAD, else blank."
  (let ((sender (or (plist-get message :sender) "?")))
    (if head
        (etaf-node 'etaf-ui-avatar
                   (list :name sender :initials (etaf-telega--initial sender)
                         :src (plist-get message :avatar)
                         :size '(ch 4) :lines 2
                         :background (etaf-telega-sender-color sender))
                   nil)
      (etaf-node 'box (list :width '(ch 4) :flex-shrink 0) (list "")))))

(defconst etaf-telega--bubble-inner-padding '(lh 0.875)
  "Bubble block padding between messages of one sender group.")

(defconst etaf-telega--bubble-group-padding '(lh 0.625)
  "Bubble block padding at a sender group's edge, spacing groups apart.")

(defun etaf-telega--message-item-actions (message max-items actions)
  "Return Layer 3 `:item-actions' entries for MESSAGE bounded by MAX-ITEMS."
  (let ((outgoing (plist-get message :outgoing))
        (has-thread (> (or (plist-get message :reply-count) 0) 0))
        (is-actionable (or (plist-get message :poll)
                           (memq (plist-get message :kind)
                                 '(photo video video-note animation sticker voice audio file)))))
    (seq-take
     (delq nil
           (list (list "回复" (etaf-telega--cb actions :reply))
                 (when outgoing (list "编辑" (etaf-telega--cb actions :edit)))
                 (when is-actionable (list "打开" (etaf-telega--cb actions :activate)))
                 (list "复制" (etaf-telega--cb actions :copy-message))
                 (list "转发" (etaf-telega--cb actions :forward-interactive))
                 (list "翻译" (etaf-telega--cb actions :translate-message))
                 (list "表情" (etaf-telega--cb actions :react-interactive))
                 (if has-thread
                     (list "评论" (etaf-telega--cb actions :open-thread))
                   (list "标记" (etaf-telega--cb actions :toggle-mark)))
                 (list "删除" (etaf-telega--cb actions :delete-interactive))))
     (or max-items 5))))

(defun etaf-telega--message-row-pill (text color)
  "Return a centered pill banner (day separator or unread divider)."
  (etaf-node 'flex (list :flex-direction 'row :justify-content 'center
                         :width 'stretch :padding-bottom '(lh 1))
             (list (etaf-node 'box (list :padding-inline '(ch 2)
                                         :background-color (etaf-telega-color :surface-2)
                                         :color color)
                              (list text)))))

(defun etaf-telega--message-row-bubble (message head tail marked posts rule parts)
  "Return MESSAGE laid out as a Telegram bubble."
  (let ((outgoing (plist-get message :outgoing))
        (media (etaf-telega--media-columns message)))
    (etaf-node
     'flex (list :flex-direction 'row :align-items 'flex-start :width 'stretch
                 :padding-inline '(ch 2) :column-gap '(ch 1)
                 :border-left (list '(px 2) 'solid rule))
     (delq nil
           (list (when marked
                   (etaf-node 'text (list :color (etaf-telega-color :ok) :font-weight 'bold)
                              (list "✓")))
                 (unless posts (etaf-telega--message-gutter message head))
                 (etaf-node 'flex
                            (append
                             (list :flex-direction 'column :flex-shrink 1
                                   :min-width '(ch 0)
                                   :padding-top (if head etaf-telega--bubble-group-padding
                                                  etaf-telega--bubble-inner-padding)
                                   :padding-bottom (if tail etaf-telega--bubble-group-padding
                                                     etaf-telega--bubble-inner-padding)
                                   :border-radius '(px 12)
                                   :background-color
                                   (etaf-telega-color (if outgoing :bubble-out :bubble-in)))
                             (if media (list :width (list 'ch media))
                               (list :max-width '(ch 72))))
                            parts))))))

(defun etaf-telega--message-row-compact (message head marked rule parts)
  "Return MESSAGE laid out in compact single-column line style."
  (etaf-node
   'flex (list :flex-direction 'row :align-items 'flex-start :width 'stretch
               :padding-inline '(ch 1) :column-gap '(ch 1))
   (delq nil
         (list (when marked
                 (etaf-node 'text (list :color (etaf-telega-color :ok) :font-weight 'bold)
                            (list "✓")))
               (etaf-telega--message-gutter message head)
               (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                      :flex-basis '(ch 0) :min-width '(ch 0)
                                      :padding-left '(ch 1)
                                      :border-left (list '(px 2) 'solid rule))
                          parts)))))

(etaf-define-component etaf-telega-message-row
    (&key message head tail gap separator unread-sep selected marked
          revealed translation in-thread bubble posts max-actions actions)
  "Render MESSAGE as compact lines, a Telegram bubble, or a service pill."
  :render
  (let* ((id (plist-get message :id))
         (msg-ref (etaf-telega--ref 'message id)))
    (if (eq (plist-get message :kind) 'service)
        (etaf-telega--service-message-view msg-ref message separator)
      (let* ((is-sel (funcall selected id))
             (rule (cond (marked (etaf-telega-color :ok))
                         (is-sel (etaf-telega-color :accent))
                         (t (etaf-telega-color :canvas))))
             (parts (etaf-telega--message-parts
                     message head bubble revealed translation in-thread actions)))
        (etaf-node
         'flex (list :ref msg-ref
                     :tab-index -1
                     :item-actions (etaf-telega--message-item-actions
                                    message max-actions actions)
                     :flex-direction 'column :width 'stretch
                     :padding-top (if (or separator unread-sep (and gap (not bubble)))
                                      '(lh 1) '(lh 0))
                     :background-color (etaf-telega-color :chat-bg))
         (delq nil
               (list (when separator
                       (etaf-telega--message-row-pill separator (etaf-telega-color :muted)))
                     (when unread-sep
                       (etaf-telega--message-row-pill
                        "── 以下为未读消息 ──" (etaf-telega-color :accent)))
                     (if bubble
                         (etaf-telega--message-row-bubble
                          message head tail marked posts rule parts)
                       (etaf-telega--message-row-compact
                        message head marked rule parts)))))))))

(defun etaf-telega--message-rows
    (messages selected posts bubble model in-thread max-actions actions)
  "Return keyed row Views for MESSAGES with SELECTED as their selector."
  (let* ((chat (and model (etaf-value (plist-get model :chat))))
         (last-read (or (and chat (plist-get chat :last-read)) 0))
         (unread-id (and (> last-read 0)
                         (not in-thread)
                         (let ((first (cl-find-if
                                       (lambda (m)
                                         (and (not (plist-get m :outgoing))
                                              (not (eq (plist-get m :kind) 'service))
                                              (numberp (plist-get m :id))
                                              (> (plist-get m :id) last-read)))
                                       messages)))
                           (and first (plist-get first :id)))))
         (marks (and model (etaf-telega-model-marks model)))
         (revealed-ids (and model (etaf-value (plist-get model :revealed-spoilers))))
         (translations (and model (etaf-value (plist-get model :translations))))
         entries last-date last-sender)
    (dolist (message messages)
      (let* ((date (plist-get message :date))
             (separator (and date (not (equal date last-date))
                             (etaf-telega--day-label date)))
             (sender (plist-get message :sender))
             (is-service (eq (plist-get message :kind) 'service))
             (head (or posts is-service separator (not (equal sender last-sender)))))
        (setq last-date (or date last-date)
              last-sender (if is-service nil sender))
        (push (list message separator (and head t)) entries)))
    (let (rows (next-head t))
      (dolist (entry entries)
        (pcase-let ((`(,message ,separator ,head) entry))
          (let ((mid (plist-get message :id)))
            (push (etaf-view (etaf-telega-message-row
                              :key mid :message message
                              :head head :tail next-head :gap head
                              :separator separator
                              :unread-sep (and unread-id (equal mid unread-id))
                              :selected selected
                              :marked (and (member mid marks) t)
                              :revealed (and (member mid revealed-ids) t)
                              :translation (cdr (assoc mid translations))
                              :in-thread in-thread
                              :bubble bubble :posts posts
                              :max-actions max-actions
                              :actions actions))
                  rows))
          (setq next-head head)))
      rows)))

;;;; Banners, composer & chat screen

(defun etaf-telega--composer-attach (actions)
  "Return the composer's attach control: a paperclip menu of send kinds."
  (etaf-node 'box
             (list :flex-shrink 0 :padding-inline '(ch 0.5)
                   :color (etaf-telega-color :muted))
             (list (etaf-node 'etaf-ui-dropdown-menu
                              (list :icon 'paperclip
                                    :label "发送图片或文件"
                                    :width '(ch 26)
                                    :placement 'top-start
                                    :items '((:key photo :label "图片" :icon image)
                                             (:key video :label "视频" :icon video)
                                             (:key voice :label "语音" :icon mic)
                                             (:key document :label "文件" :icon file)
                                             (:key clipboard :label "剪贴板图片 (C-c C-v)" :icon image)
                                             (:key poll :label "发起投票" :icon check))
                                    :on-select (etaf-telega--cb actions :attach-as))
                              nil))))

(defun etaf-telega--pinned-banner (model actions)
  "Return the clickable pinned message banner for MODEL's open chat, or nil."
  (when-let* ((pinned (etaf-telega-model-pinned-messages model)))
    (let* ((total (length pinned))
           (idx (mod (etaf-telega-model-pinned-index model) total))
           (msg (nth idx pinned))
           (snippet (etaf-telega--one-line
                     (or (plist-get msg :text)
                         (etaf-telega--media-label (plist-get msg :kind))
                         "置顶消息")
                     56))
           (tag (if (> total 1) (format "置顶 %d/%d" (1+ idx) total) "置顶消息")))
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                   :background-color (etaf-telega-color :surface)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-node 'text (list :color (etaf-telega-color :accent) :font-weight 'bold)
                        (list tag))
             (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                   :overflow 'hidden :wrap-mode 'none
                                   :pointer 'hand :role 'button :tab-index 0
                                   :aria-label (format "跳到%s：%s" tag snippet)
                                   :help-echo "点击或按 C-c g p 跳到置顶消息"
                                   :hover-style (list :background-color
                                                      (etaf-telega-color :surface-2))
                                   :on-press (etaf-telega--cb actions :cycle-pinned))
                        (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                                         (list snippet)))))))))

(defun etaf-telega--topic-chip (label sel on-press &optional muted-unselected)
  "Return one forum topic filter chip."
  (etaf-node 'box (list :padding-inline '(ch 1)
                        :color (cond (sel "#FFFFFF")
                                     (muted-unselected (etaf-telega-color :muted))
                                     (t (etaf-telega-color :ink)))
                        :background-color (if sel (etaf-telega-color :accent)
                                            (etaf-telega-color :surface-2))
                        :pointer (unless sel 'hand)
                        :role 'button :tab-index 0
                        :aria-label label :aria-selected (and sel t)
                        :hover-style (unless sel
                                       (list :background-color (etaf-telega-color :selected)))
                        :on-press on-press)
             (list label)))

(defun etaf-telega--topics-bar (model actions)
  "Return forum topics chip strip for MODEL's open forum chat, or nil."
  (when-let* ((topics (etaf-telega-model-topics model)))
    (let* ((active (etaf-telega-model-topic model))
           (active-id (and active (plist-get active :id))))
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :flex-wrap 'wrap :width 'stretch
                   :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                   :background-color (etaf-telega-color :surface)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (cons
        (etaf-telega--topic-chip
         "全部话题" (null active-id)
         (lambda () (etaf-telega--dispatch actions :select-topic nil)) t)
        (mapcar
         (lambda (tp)
           (let* ((tid (plist-get tp :id))
                  (unread (or (plist-get tp :unread) 0))
                  (label (format "%s%s"
                                 (etaf-telega--plain-text (or (plist-get tp :title) "?"))
                                 (if (> unread 0) (format " (%d)" unread) ""))))
             (etaf-telega--topic-chip
              label (equal tid active-id)
              (lambda () (etaf-telega--dispatch actions :select-topic tid)))))
         (seq-take topics 12)))))))

(defun etaf-telega--mode-banner (model actions)
  "Return subview banner when viewing a comment thread or scheduled messages."
  (let ((thread (etaf-telega-model-thread model))
        (scheduled (etaf-telega-model-scheduled model)))
    (cond
     (thread
      (let ((root (plist-get thread :root)))
        (etaf-node
         'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                     :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                     :background-color (etaf-telega-color :surface-2)
                     :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
         (list (etaf-node 'box (list :color (etaf-telega-color :accent)
                                     :pointer 'hand :role 'button :tab-index 0
                                     :aria-label "退出评论串"
                                     :on-press (etaf-telega--cb actions :close-thread))
                          (list "← 返回消息"))
               (etaf-node 'text (list :color (etaf-telega-color :ink) :font-weight 'bold)
                          (list (format "评论串：%s（%d 条回复）"
                                        (etaf-telega--one-line
                                         (or (plist-get root :text) "消息") 36)
                                        (length (plist-get thread :messages)))))))))
     (scheduled
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                   :background-color (etaf-telega-color :surface-2)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-node 'box (list :color (etaf-telega-color :accent)
                                   :pointer 'hand :role 'button :tab-index 0
                                   :aria-label "退出定时消息"
                                   :on-press (etaf-telega--cb actions :toggle-scheduled))
                        (list "← 返回消息"))
             (etaf-node 'text (list :color (etaf-telega-color :ink) :font-weight 'bold)
                        (list (format "定时消息（%d 条）"
                                      (length (plist-get scheduled :messages)))))))))))

(defun etaf-telega--chat-filter-bar (model actions)
  "Return media filter chip bar while in-chat search is open, or nil."
  (when (etaf-value (plist-get model :chat-search))
    (let ((active (etaf-telega-model-chat-filter model)))
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :flex-wrap 'wrap :width 'stretch
                   :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                   :background-color (etaf-telega-color :surface)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (mapcar (lambda (entry)
                 (let ((k (car entry)))
                   (etaf-telega--topic-chip
                    (cdr entry) (eq k active)
                    (lambda () (etaf-telega--dispatch actions :chat-filter k))
                    t)))
               etaf-telega--chat-filter-choices)))))

(defun etaf-telega--marks-bar (model actions)
  "Return multi-select action toolbar when MODEL has marked messages, or nil."
  (when-let* ((marks (etaf-telega-model-marks model)))
    (etaf-node
     'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                 :width 'stretch :padding-bottom '(lh 1) :column-gap '(ch 1))
     (list (etaf-node 'text (list :color (etaf-telega-color :ok) :font-weight 'bold)
                      (list (format "已选 %d 条" (length marks))))
           (etaf-telega--send-chip "转发 (f)"
                                   (etaf-telega--cb actions :forward-interactive))
           (etaf-telega--send-chip "删除 (d)"
                                   (etaf-telega--cb actions :delete-interactive))
           (etaf-telega--send-chip "复制 (c)"
                                   (etaf-telega--cb actions :copy-message))
           (etaf-telega--spacer)
           (etaf-telega--send-chip "清除 (U)"
                                   (etaf-telega--cb actions :clear-marks))))))

(defun etaf-telega--compose-banner (model)
  "Return the reply/edit banner row above the composer, or nil."
  (when-let* ((label (etaf-telega--compose-label
                      (etaf-value (plist-get model :compose)))))
    (etaf-view
     (flex :flex-direction 'row :column-gap '(ch 1) :width 'stretch
       (text :color (etaf-telega-color :accent) "▎")
       (text :color (etaf-telega-color :accent) (expr label))
       (expr (etaf-telega--spacer))
       (text :color (etaf-telega-color :muted) "C-c C-k 取消")))))

(defun etaf-telega--composer-input-row (model chat can-post thread actions)
  "Return the composer input row or read-only channel notice."
  (if can-post
      (etaf-view
       (flex :flex-direction 'row :align-items 'center :width 'stretch
             :column-gap '(ch 1)
         (expr (etaf-telega--composer-attach actions))
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
           (etaf-text-input
            :ref 'telega-composer :value (plist-get model :draft)
            :label "消息" :hide-label t :rows 1 :width 'stretch :variant 'plain
            :placeholder (if thread
                             "回复评论串… (RET 发送)"
                           "写消息… (i 输入 · RET 发送 · S-RET 换行)")
            :submit-on-return t
            :keys (etaf-telega--cb actions :composer-keys)
            :on-change (etaf-telega--cb actions :compose-changed)
            :on-submit (etaf-telega--cb actions :send)
            :on-cancel (etaf-telega--cb actions :keep-draft)))
         (etaf-ui-icon :name 'send :color (etaf-telega-color :accent)
                       :help-echo "发送 (RET)"
                       :on-press (lambda ()
                                   (etaf-telega--dispatch
                                    actions :send
                                    (etaf-value (plist-get model :draft)))))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :justify-content 'center :width 'stretch
           :padding-top '(lh 0.5)
       (text :color (etaf-telega-color :muted)
             (expr (etaf-telega--no-post-text chat)))))))

(defun etaf-telega--composer-box (model chat can-post thread loaded actions)
  "Return the fixed composer panel with fine-grained reactive slots."
  (let ((input-region (if can-post
                          '(:id telega-input :label "输入框" :key ?b :direct t
                            :auto-edit t :enter telega-composer
                            :neighbors (:up telega-chat))
                        '(:id telega-input :label "输入框" :key ?b :direct t
                          :neighbors (:up telega-chat)))))
    (etaf-view
     (flex :flex-shrink 0 :flex-direction 'column :width 'stretch
           :region input-region
           :padding '((lh 1) (ch 2))
           :background-color (etaf-telega-color :surface)
           :border-top (list '(px 1) 'solid (etaf-telega-color :border))
       (expr (etaf-telega--marks-bar model actions))
       (expr (when can-post (etaf-telega--reply-keyboard-strip loaded actions)))
       (expr (etaf-telega--compose-banner model))
       (expr (etaf-telega--popover-panel model actions))
       (expr (etaf-telega--upload-strip model))
       (expr (etaf-telega--send-options-strip model actions))
       (expr (etaf-telega--composer-input-row model chat can-post thread actions))))))

(defun etaf-telega--chat-history-children
    (active-msgs selected chat layout model thread loaded query max-actions actions)
  "Return the list of message row Views or empty placeholder for the chat."
  (if active-msgs
      (etaf-telega--message-rows
       active-msgs selected
       (eq (plist-get chat :kind) 'channel)
       (not (eq layout 'compact))
       model (and thread t) max-actions actions)
    (list (etaf-telega--muted-line
           (cond ((etaf-telega-model-scheduled model) "当前没有定时消息")
                 (thread "暂无评论回复")
                 (loaded (format "没有匹配“%s”的消息" (string-trim (or query ""))))
                 (t "正在载入消息…"))))))

(etaf-define-component etaf-telega-chat-screen (&key model layout details columns actions)
  "Render MODEL's chat pane: header, banners, scrolling history and composer."
  :bindings ((selected (etaf-selector (plist-get model :selected))))
  :render
  (let* ((chat (etaf-value (plist-get model :chat)))
         (can-post (etaf-telega--can-post-p chat))
         (thread (etaf-telega-model-thread model))
         (scheduled (etaf-telega-model-scheduled model))
         (query (etaf-value (plist-get model :chat-search)))
         (loaded (etaf-value (plist-get model :messages)))
         (active-msgs (cond (query (etaf-telega--chat-search-results model))
                            (thread (etaf-telega--active-messages model))
                            (scheduled (plist-get scheduled :messages))
                            (t loaded)))
         (max-actions (etaf-telega--strip-capacity columns))
         (keys (etaf-telega--dispatch actions :chat-keys details (eq layout 'compact))))
    (etaf-node
     'flex (etaf-telega--pane-style 'telega-chat-pane nil keys)
     (delq
      nil
      (list
       (etaf-view (etaf-telega-chat-bar :model model :back (eq layout 'compact)
                                        :actions actions))
       (etaf-telega--chat-filter-bar model actions)
       (etaf-telega--mode-banner model actions)
       (unless (or query thread scheduled) (etaf-telega--pinned-banner model actions))
       (unless (or query thread scheduled) (etaf-telega--topics-bar model actions))
       (etaf-node
        'box (etaf-telega--scroll-body
              'telega-history
              :scroll-anchor 'end
              :on-direction (etaf-telega--cb actions :history-direction)
              :region '(:id telega-chat :label "消息区" :key ?t :direct t
                        :number-mode select-actions
                        :neighbors (:left telega-list :right telega-details
                                    :down telega-input))
              :background-color (etaf-telega-color :chat-bg)
              :on-scroll (etaf-telega--cb actions :history-scrolled))
        (list
         (etaf-view
          (flex :flex-direction 'column :width 'stretch :padding-bottom '(lh 1)
                :background-color (etaf-telega-color :chat-bg)
            (expr (etaf-telega--chat-history-children
                   active-msgs selected chat layout model thread loaded
                   query max-actions actions))))))
       (etaf-telega--composer-box model chat can-post thread loaded actions))))))

(defun etaf-telega--empty-chat-pane ()
  "Return the chat pane shown beside the list before a chat is opened."
  (etaf-node
   'flex (append (etaf-telega--pane-style 'telega-chat-pane)
                 (list :justify-content 'center :align-items 'center
                       :background-color (etaf-telega-color :chat-bg)))
   (list (etaf-node
          'flex (list :flex-direction 'column :align-items 'center :row-gap '(lh 1))
          (list (etaf-node 'box (list :padding-inline '(ch 2)
                                      :background-color (etaf-telega-color :surface-2)
                                      :color (etaf-telega-color :muted))
                           (list "选择一个对话开始聊天"))
                (etaf-node 'box (list :color (etaf-telega-color :muted))
                           (list "按 ? 查看全部键盘快捷键 · w 切会话 · 1~9 直达")))))))

(provide 'etaf-telega-views-chat)
;;; etaf-telega-views-chat.el ends here
