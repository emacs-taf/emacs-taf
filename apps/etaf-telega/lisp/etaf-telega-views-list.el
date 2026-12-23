;;; etaf-telega-views-list.el --- Conversation list & search views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view components for the conversation list header, filter/folder tabs,
;; chat rows, frequent contacts, global search results and virtualized list.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)
(require 'etaf-telega-format)

;;;; List bar

(defun etaf-telega--list-menu-items (me)
  "Return the list menu items, headed by account name ME."
  (list (list :key 'account :label (if (string-empty-p me) "未登录" me)
              :icon 'account :disabled t)
        (list :key 'saved :label "收藏夹 (C-c g s)" :icon 'bookmark)
        (list :key 'folders :label "分组与文件夹 (F)" :icon 'folder)
        (list :key 'sort :label "会话排序 (\\)" :icon 'filter)
        (list :key 'create :label "新建对话 (N)" :icon 'plus)
        (list :key 'join :label "通过链接加入 (J)" :icon 'users)
        (list :key 'help :label "键盘快捷键" :icon 'info)
        (list :key 'theme :label "切换主题 (T)" :icon 'settings)
        (list :key 'close :label "关闭 (Q)" :icon 'close)))

(etaf-define-component etaf-telega-list-bar (&key model actions)
  "Render the list header: menu or search back button plus search field."
  :render
  (let* ((status (or (etaf-value (plist-get model :status)) ""))
         (ready (equal status "就绪"))
         (me-obj (etaf-value (plist-get model :me)))
         (me (etaf-telega--plain-text (or (plist-get me-obj :name) "")))
         (placeholder (cond ((or ready me-obj) "搜索")
                            ((string-empty-p status) "搜索")
                            (t (etaf-telega--one-line status 18)))))
    (etaf-telega--bar
     (list (if (etaf-value (plist-get model :searching))
               (etaf-telega--bar-button 'chevron-left "退出搜索 (ESC)"
                                        (etaf-telega--cb actions :search-exit))
             (etaf-telega--bar-menu 'menu "菜单" (etaf-telega--list-menu-items me)
                                    (etaf-telega--cb actions :list-menu-select)
                                    'bottom-start))
           (etaf-view
            (etaf-ui-search-field :ref 'telega-search :value (plist-get model :search)
                               :placeholder placeholder :icon t
                               :on-change (etaf-telega--cb actions :search-changed)
                               :on-focus (etaf-telega--cb actions :search-focused)
                               :on-submit (etaf-telega--cb actions :search-submit)
                               :on-cancel (etaf-telega--cb actions :search-cancelled))))
     t)))

;;;; Chat rows

(defun etaf-telega--unread-badge (unread muted)
  "Return the pill counting UNREAD messages, gray when MUTED."
  (etaf-node 'box (list :padding-inline '(ch 1) :font-weight 'bold
                        :color (if muted (etaf-telega-color :ink) "#FFFFFF")
                        :background-color (if muted (etaf-telega-color :border)
                                            (etaf-telega-color :accent)))
             (list (etaf-telega--count-label unread))))

(defun etaf-telega--chat-item-actions (chat max-items actions)
  "Return Layer 3 `:item-actions' for CHAT bounded by MAX-ITEMS."
  (let ((id (plist-get chat :id))
        (muted (plist-get chat :muted))
        (unread (or (plist-get chat :unread) 0))
        (marked-unread (plist-get chat :marked-unread)))
    (seq-take
     (list (list "打开" (lambda () (etaf-telega--dispatch actions :open-chat id)))
           (list (if (plist-get chat :pinned) "撤顶" "置顶")
                 (lambda () (etaf-telega--dispatch actions :chat-toggle-pin id)))
           (list (if muted "开声" "静音")
                 (lambda () (etaf-telega--dispatch actions :chat-toggle-muted id)))
           (list (if (or (> unread 0) marked-unread) "已读" "未读")
                 (lambda () (etaf-telega--dispatch actions :chat-toggle-read id)))
           (list (if (plist-get chat :archived) "撤档" "归档")
                 (lambda () (etaf-telega--dispatch actions :chat-toggle-archive id))))
     (or max-items 4))))

(defun etaf-telega--chat-row-header (chat title-display muted muted-color)
  "Return the top line of a conversation row."
  (etaf-node
   'flex (list :flex-direction 'row :align-items 'center
               :width 'stretch :column-gap '(ch 1))
   (delq nil
         (list (etaf-telega--clip title-display (etaf-telega-color :ink)
                                  :font-weight 'bold)
               (and (plist-get chat :online)
                    (etaf-node 'text (list :color (etaf-telega-color :ok))
                               (list "●")))
               (and muted (etaf-ui-icon 'bell-off :min-width 1 :color muted-color))
               (etaf-node 'text (list :color muted-color)
                          (list (or (plist-get chat :time) "")))))))

(defun etaf-telega--chat-row-preview (live-action draft author preview muted-color)
  "Return the preview cell of a conversation row."
  (cond
   ((and (stringp live-action) (not (string-empty-p live-action)))
    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                          :height '(lh 2) :overflow 'hidden)
               (list (etaf-node 'text (list :color (etaf-telega-color :accent)
                                            :font-style 'italic)
                                (list live-action)))))
   (draft
    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                          :height '(lh 2) :overflow 'hidden)
               (list (etaf-node 'text (list :color (etaf-telega-color :danger))
                                (list (format "草稿：%s"
                                              (etaf-telega--one-line draft 48)))))))
   ((and author (not (string-empty-p author)))
    (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                           :flex-basis '(ch 0) :min-width '(ch 0))
               (list (etaf-telega--clip (etaf-telega--plain-text author)
                                        (etaf-telega-color :ink))
                     (etaf-telega--clip (etaf-telega--one-line preview)
                                        muted-color))))
   (t
    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                          :height '(lh 2) :overflow 'hidden)
               (list (etaf-node 'text (list :color muted-color)
                                (list (replace-regexp-in-string
                                       "[\n\t ]+" " " preview))))))))

(defun etaf-telega--chat-row-footer (chat live-action draft author preview muted muted-color)
  "Return the preview + badges bottom line of a conversation row."
  (let ((unread (or (plist-get chat :unread) 0))
        (marked-unread (plist-get chat :marked-unread))
        (mention (or (plist-get chat :mention) 0))
        (unread-react (or (plist-get chat :unread-reactions) 0)))
    (etaf-node
     'flex (list :flex-direction 'row :align-items 'flex-end :width 'stretch
                 :column-gap '(ch 1))
     (delq nil
           (list (etaf-telega--chat-row-preview live-action draft author preview muted-color)
                 (and (> unread-react 0)
                      (etaf-node 'text (list :color (etaf-telega-color :accent))
                                 (list "♥")))
                 (and (> mention 0)
                      (etaf-ui-icon 'at :min-width 1 :color (etaf-telega-color :accent)))
                 (cond ((> unread 0) (etaf-telega--unread-badge unread muted))
                       (marked-unread
                        (etaf-node 'box (list :padding-inline '(ch 1)
                                              :color "#FFFFFF"
                                              :background-color (etaf-telega-color :accent))
                                   (list "●")))
                       ((plist-get chat :pinned)
                        (etaf-ui-icon 'pin :min-width 1 :color muted-color))))))))

(etaf-define-component etaf-telega-chat-row (&key chat selected action max-actions actions)
  "Render CHAT as a four-line row; SELECTED is the cursor selector."
  :render
  (let* ((id (plist-get chat :id))
         (row-ref (etaf-telega--ref 'chat id))
         (title (or (plist-get chat :title) "?"))
         (title-display (concat (etaf-telega--plain-text title)
                                (if (plist-get chat :verified) " ✓" "")
                                (if (plist-get chat :is-bot) " [Bot]" "")
                                (if (plist-get chat :is-forum) " [话题]" "")))
         (muted (plist-get chat :muted))
         (author (plist-get chat :author))
         (draft (let ((d (plist-get chat :draft)))
                  (and (stringp d) (not (string-empty-p (string-trim d))) d)))
         (live-action (or action (plist-get chat :action)))
         (preview (etaf-telega--plain-text (or (plist-get chat :preview) "")))
         (current (funcall selected id))
         (muted-color (if current (etaf-telega-color :ink) (etaf-telega-color :muted))))
    (etaf-node
     'flex (list :ref row-ref
                 :item-actions (etaf-telega--chat-item-actions chat max-actions actions)
                 :flex-direction 'column :width 'stretch
                 :background-color (if current (etaf-telega-color :selected)
                                     (etaf-telega-color :bg))
                 :hover-style (unless current
                                (list :background-color (etaf-telega-color :surface-2)))
                 :role 'button :tab-index 0 :aria-selected (and current t)
                 :on-press (lambda () (etaf-telega--dispatch actions :open-chat id)))
     (list
      (etaf-node
       'flex (list :flex-direction 'row :align-items 'flex-start :width 'stretch
                   :padding-inline '(ch 1) :column-gap '(ch 1))
       (list
        (etaf-node 'etaf-ui-avatar
                   (list :name title :initials (etaf-telega--initial title)
                         :src (plist-get chat :photo) :size '(ch 6) :lines 4
                         :background (etaf-telega-sender-color title))
                   nil)
        (etaf-node
         'flex (list :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0)
                     :min-width '(ch 0) :padding-top '(lh 1)
                     :border-bottom (list '(px 1) 'solid
                                          (if current (etaf-telega-color :selected)
                                            (etaf-telega-color :hairline))))
         (list (etaf-telega--chat-row-header chat title-display muted muted-color)
               (etaf-telega--chat-row-footer chat live-action draft author
                                             preview muted muted-color)))))))))

;;;; Search results & list pane

(defun etaf-telega--frequent-contact (chat actions)
  "Return CHAT as a frequent contact: its avatar over its clipped name."
  (let* ((id (plist-get chat :id))
         (title (or (plist-get chat :title) "?")))
    (etaf-node 'flex (list :flex-direction 'column :align-items 'center
                           :width '(ch 8) :flex-shrink 0
                           :pointer 'hand :role 'button :tab-index 0 :help-echo title
                           :hover-style (list :background-color
                                              (etaf-telega-color :surface-2))
                           :on-press (lambda ()
                                       (etaf-telega--dispatch actions :open-chat id)))
               (list (etaf-node 'etaf-ui-avatar
                                (list :name title :initials (etaf-telega--initial title)
                                      :src (plist-get chat :photo) :size '(ch 6) :lines 4
                                      :background (etaf-telega-sender-color title))
                                nil)
                     (etaf-node 'box (list :width 'stretch :overflow 'hidden
                                           :wrap-mode 'none :text-align 'center)
                                (list (etaf-node 'text (list :color (etaf-telega-color :ink))
                                                 (list (etaf-telega--plain-text title)))))))))

(etaf-define-component etaf-telega-search-row (&key chat selected actions)
  "Render CHAT as a two-line search result; SELECTED is the cursor selector."
  :render
  (let* ((id (plist-get chat :id))
         (row-ref (etaf-telega--ref 'chat id))
         (title (or (plist-get chat :title) "?"))
         (current (funcall selected id)))
    (etaf-node
     'flex (list :ref row-ref
                 :flex-direction 'row :align-items 'center :width 'stretch
                 :padding-inline '(ch 2) :column-gap '(ch 2)
                 :background-color (if current (etaf-telega-color :selected)
                                     (etaf-telega-color :bg))
                 :hover-style (unless current
                                (list :background-color (etaf-telega-color :surface-2)))
                 :role 'button :tab-index 0 :aria-selected (and current t)
                 :on-press (lambda () (etaf-telega--dispatch actions :open-chat id)))
     (list (etaf-node 'etaf-ui-avatar
                      (list :name title :initials (etaf-telega--initial title)
                            :src (plist-get chat :photo) :size '(ch 4) :lines 2
                            :background (etaf-telega-sender-color title))
                      nil)
           (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                  :flex-basis '(ch 0) :min-width '(ch 0))
                      (list (etaf-telega--clip (etaf-telega--plain-text title)
                                               (etaf-telega-color :ink)
                                               :font-weight 'bold)
                            (etaf-telega--clip (etaf-telega--chat-meta chat)
                                               (if current (etaf-telega-color :ink)
                                                 (etaf-telega-color :muted)))))))))

(defun etaf-telega--global-message-row (item idx actions)
  "Render one global message search result ITEM at index IDX."
  (let* ((cid (plist-get item :chat-id))
         (ctitle (etaf-telega--plain-text (or (plist-get item :chat-title) "?")))
         (msg (plist-get item :message))
         (mid (plist-get msg :id))
         (sender (etaf-telega--plain-text (or (plist-get msg :sender) "")))
         (snippet (etaf-telega--one-line (or (plist-get msg :text) "") 48))
         (row-ref (etaf-telega--ref 'gmsg (format "%s:%s:%d" cid mid idx)))
         (header (etaf-node 'flex (list :flex-direction 'row :width 'stretch :column-gap '(ch 1))
                            (list (etaf-telega--clip ctitle (etaf-telega-color :ink)
                                                     :font-weight 'bold)
                                  (etaf-node 'text (list :color (etaf-telega-color :muted))
                                             (list (or (plist-get msg :time) ""))))))
         (line (if (string-empty-p sender) snippet (format "%s：%s" sender snippet))))
    (etaf-node
     'flex (list :ref row-ref
                 :flex-direction 'row :align-items 'flex-start :width 'stretch
                 :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                 :border-bottom (list '(px 1) 'solid (etaf-telega-color :hairline))
                 :pointer 'hand :role 'button :tab-index 0
                 :aria-label (format "%s：%s" ctitle snippet)
                 :hover-style (list :background-color (etaf-telega-color :surface-2))
                 :on-press (lambda ()
                             (etaf-telega--dispatch actions :open-chat cid)
                             (when mid (etaf-telega--dispatch actions :show-message mid))))
     (list (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                  :flex-basis '(ch 0) :min-width '(ch 0))
                      (list header
                            (etaf-telega--clip line (etaf-telega-color :muted))))))))

(defun etaf-telega--search-empty-items (kind chats columns results rows actions)
  "Return search body nodes when the query string is empty."
  (if (memq kind '(public messages))
      (list (etaf-telega--muted-line
             (if (eq kind 'public)
                 "输入公开群组、频道名或 @username 进行全局搜索"
               "输入关键词搜索全部对话中的消息")))
    (let ((frequent (etaf-telega--frequent-chats chats (max 1 (/ (- columns 2) 10)))))
      (append
       (when frequent
         (list (etaf-telega--section-title "常用联系人")
               (etaf-node 'flex (list :flex-direction 'row :width 'stretch
                                      :padding '((lh 1) (ch 1))
                                      :column-gap '(ch 2)
                                      :focus-group 'horizontal)
                          (mapcar (lambda (c) (etaf-telega--frequent-contact c actions))
                                  frequent))))
       (list (etaf-telega--section-title
              "最近"
              (and results (etaf-telega--cb actions :search-clear-recent))
              "清除"))
       (or rows (list (etaf-telega--muted-line "打开的搜索结果会列在这里")))))))

(etaf-define-component etaf-telega-search-results (&key model selected columns actions)
  "Render the list search below the header in a pane COLUMNS wide."
  :render
  (let* ((query (string-trim (or (etaf-value (plist-get model :search)) "")))
         (kind (etaf-value (plist-get model :search-kind)))
         (chats (etaf-value (plist-get model :chats)))
         (msg-results (and (eq kind 'messages) (etaf-telega-model-search-messages model)))
         (results (unless (eq kind 'messages) (etaf-telega--list-chats model)))
         (rows (cond
                ((eq kind 'messages)
                 (when msg-results
                   (list (etaf-node
                          'flex (list :flex-direction 'column :width 'stretch
                                      :focus-group 'vertical)
                          (cl-loop for item in msg-results for i from 0
                                   collect (etaf-telega--global-message-row
                                            item i actions))))))
                (results
                 (list (etaf-node
                        'flex (list :flex-direction 'column :width 'stretch
                                    :focus-group 'vertical)
                        (mapcar (lambda (chat)
                                  (etaf-view (etaf-telega-search-row
                                              :key (plist-get chat :id)
                                              :chat chat :selected selected
                                              :actions actions)))
                                results))))))
         (body-items (if (string-empty-p query)
                         (etaf-telega--search-empty-items
                          kind chats columns results rows actions)
                       (or rows (list (etaf-telega--muted-line
                                       (format "没有找到“%s”" query)))))))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :flex-grow 1
                 :flex-basis '(lh 0) :min-height '(lh 0))
     (list
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :width 'stretch
                   :padding-inline '(ch 1)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-view
              (etaf-ui-tabs :items (mapcar (lambda (entry)
                                          (list :key (car entry) :label (cdr entry)))
                                        etaf-telega--search-kinds)
                         :active kind
                         :on-change (etaf-telega--cb actions :search-kind-select)))))
      (etaf-node 'box (etaf-telega--scroll-body 'telega-list)
                 (list (etaf-node 'flex (list :flex-direction 'column :width 'stretch)
                                  body-items)))))))

(defun etaf-telega--chat-list-sort-bar (sort-key sort-inv actions)
  "Return the active sort indicator strip, or nil on default sort."
  (when (or (not (eq sort-key 'default)) sort-inv)
    (etaf-node
     'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                 :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                 :background-color (etaf-telega-color :surface-2)
                 :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
     (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                      (list (format "排序：%s%s"
                                    (or (alist-get sort-key etaf-telega--sort-choices)
                                        sort-key)
                                    (if sort-inv "（倒序）" ""))))
           (etaf-telega--spacer)
           (etaf-node 'box (list :color (etaf-telega-color :accent)
                                 :pointer 'hand :role 'button :tab-index 0
                                 :aria-label "恢复默认排序"
                                 :on-press (lambda ()
                                             (etaf-telega--dispatch actions :sort 'default nil)))
                      (list "重置"))))))

(defun etaf-telega--chat-list-body (model selected columns actions)
  "Return the virtualized conversation list body for MODEL."
  (let ((chats (etaf-telega--list-chats model))
        (cursor-ref (plist-get model :cursor))
        (has-any (etaf-value (plist-get model :chats)))
        (live-actions (etaf-value (plist-get model :actions))))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :flex-grow 1
                 :flex-basis '(lh 0) :min-height '(lh 0)
                 :on-direction (etaf-telega--cb actions :list-direction))
     (list
      (etaf-view
       (etaf-ui-virtual-list
        :ref 'telega-list
        :items chats
        :item-key (lambda (chat) (plist-get chat :id))
        :estimate-height 4
        :height 'stretch
        :width 'stretch
        :overscan 6
        :selected-key cursor-ref
        :focus-group 'vertical
        :label "会话列表"
        :empty-view (etaf-telega--muted-line
                     (if has-any "这个分组没有对话" "正在载入对话…"))
        :render-item (lambda (chat _idx _sel)
                       (let ((act (cdr (assoc (plist-get chat :id) live-actions))))
                         (etaf-view
                          (etaf-telega-chat-row
                           :chat chat
                           :selected selected
                           :action act
                           :max-actions (etaf-telega--strip-capacity columns)
                           :actions actions))))))))))

(etaf-define-component etaf-telega-chat-list
    (&key model width columns compact has-chat actions)
  "Render MODEL's list pane: header, filter/folder tabs and conversations."
  :bindings ((selected (etaf-selector (plist-get model :cursor))))
  :render
  (let* ((sort-key (etaf-telega-model-sort model))
         (sort-inv (etaf-telega-model-sort-invert model))
         (folders (etaf-telega-model-folders model))
         (keys (etaf-telega--dispatch actions :list-keys compact has-chat)))
    (etaf-node
     'flex (etaf-telega--pane-style 'telega-list-pane width keys)
     (list
      (etaf-view (etaf-telega-list-bar :model model :actions actions))
      (if (etaf-value (plist-get model :searching))
          (etaf-view (etaf-telega-search-results :model model :selected selected
                                                 :columns columns :actions actions))
        (etaf-node
         'flex (list :flex-direction 'column :width 'stretch :flex-grow 1
                     :flex-basis '(lh 0) :min-height '(lh 0))
         (delq
          nil
          (list
           (etaf-node
            'flex (list :flex-shrink 0 :flex-direction 'row :width 'stretch
                        :padding-inline '(ch 1)
                        :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
            (list (etaf-view
                   (etaf-ui-tabs :items (etaf-telega--filter-items
                                      (etaf-value (plist-get model :chats))
                                      folders)
                              :active (etaf-value (plist-get model :filter))
                              :on-change (etaf-telega--cb actions :select-filter)))))
           (etaf-telega--chat-list-sort-bar sort-key sort-inv actions)
           (etaf-telega--chat-list-body model selected columns actions)))))))))

(provide 'etaf-telega-views-list)
;;; etaf-telega-views-list.el ends here
