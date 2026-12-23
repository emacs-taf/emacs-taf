;;; etaf-telega-actions.el --- First-class Telegram actions for etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; First-class Telegram commands that run through the backend capability
;; contract so they work identically against live Telega and the offline fake
;; backend: chat actions, sorting, folders, Saved Messages, fast navigation,
;; message copy/link/forward/delete/pin/save/translate, multi-select marks,
;; spoilers, jump-back, polls, inline keyboards, comment threads, forum topics,
;; scheduled messages, media-filtered search, `t.me/' links, details tabs and
;; context-sensitive activation.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-telega-model)
(require 'etaf-telega-backend)
(require 'etaf-telega-format)
(require 'etaf-telega-runtime)
(require 'etaf-telega-compose)
(require 'etaf-telega-nav)

;;;; Chat list actions, sorting, folders & fastnav

(defun etaf-telega-refresh ()
  "Refresh the conversation list and request additional chats from backend."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (etaf-telega-model-set-status model "正在刷新会话列表…")
    (etaf-telega-backend-load-chats (etaf-telega-session-backend session) 50)
    (etaf-telega-model-set-status model "就绪")))

(defun etaf-telega-load-more-chats (&optional limit)
  "Load LIMIT more conversations from the backend (M-> on the list)."
  (interactive "P")
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (count (if (numberp limit) limit 50)))
    (etaf-telega-model-set-status model "正在加载更多会话…")
    (etaf-telega-backend-load-chats (etaf-telega-session-backend session) count)
    (etaf-telega-model-set-status model "就绪")))

(defun etaf-telega-sort (key &optional invert)
  "Sort the conversation list by KEY (`default', `unread', `title', `members').
With prefix INVERT, reverse the sort order."
  (interactive
   (let* ((labels (mapcar (lambda (e) (format "%s (%s)" (cdr e) (car e)))
                          etaf-telega--sort-choices))
          (choice (completing-read "排序方式：" labels nil t))
          (idx (cl-position choice labels :test #'equal)))
     (list (car (nth idx etaf-telega--sort-choices)) current-prefix-arg)))
  (let ((model (etaf-telega--model)))
    (etaf-telega-model-set-sort model key invert)
    (message "会话排序：%s%s"
             (or (alist-get key etaf-telega--sort-choices) key)
             (if invert "（倒序）" ""))))

(defun etaf-telega-select-folder (key)
  "Switch the conversation list to built-in filter or Telegram folder KEY."
  (interactive
   (let* ((model (etaf-telega--model))
          (folders (etaf-telega-model-folders model))
          (entries
           (append
            (mapcar (lambda (e) (cons (cdr e) (car e))) etaf-telega-filters)
            (mapcar (lambda (f)
                      (cons (format "文件夹：%s" (plist-get f :title))
                            (cons 'folder (plist-get f :id))))
                    folders)))
          (choice (completing-read "分组 / 文件夹：" (mapcar #'car entries) nil t)))
     (list (cdr (assoc choice entries)))))
  (etaf-telega-select-filter key))

(defun etaf-telega-open-saved-messages ()
  "Open Saved Messages (C-c g s)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (id (or (etaf-telega-backend-saved-chat-id
                  (etaf-telega-session-backend session))
                 (plist-get (cl-find-if (lambda (c) (plist-get c :is-saved))
                                        (etaf-telega-model-chats model))
                            :id))))
    (unless id (user-error "未找到收藏夹（Saved Messages）"))
    (etaf-telega-open-chat id)))

(defun etaf-telega-next-important-chat ()
  "Move to the next unmuted unread or mention chat (C-c g i)."
  (interactive)
  (etaf-telega--jump-next-chat-matching
   (lambda (chat)
     (and (not (plist-get chat :muted))
          (etaf-telega--chat-has-unread-p chat)))
   "没有重要未读会话"))

(defun etaf-telega-next-mention-chat ()
  "Move to the next chat with unread mentions (C-c g m / C-c g @)."
  (interactive)
  (etaf-telega--jump-next-chat-matching
   (lambda (chat) (> (or (plist-get chat :mention) 0) 0))
   "没有未读提及的会话"))

(defun etaf-telega-next-reaction-chat ()
  "Move to the next chat with unread reactions (C-c g !)."
  (interactive)
  (etaf-telega--jump-next-chat-matching
   (lambda (chat) (> (or (plist-get chat :unread-reactions) 0) 0))
   "没有未读表情回应的会话"))

(defun etaf-telega-chat-toggle-pin (&optional chat-id)
  "Toggle pinned state on CHAT-ID or the chat under point (P / ^)."
  (interactive)
  (etaf-telega-backend-chat-action
   (etaf-telega--backend) (etaf-telega--target-chat-id chat-id) 'toggle-pin))

(defun etaf-telega-chat-toggle-muted (&optional chat-id)
  "Toggle muted notification state on CHAT-ID or the chat under point (M)."
  (interactive)
  (etaf-telega-backend-chat-action
   (etaf-telega--backend) (etaf-telega--target-chat-id chat-id) 'toggle-muted))

(defun etaf-telega-chat-toggle-archive (&optional chat-id)
  "Toggle archived state on CHAT-ID or the chat under point (A)."
  (interactive)
  (etaf-telega-backend-chat-action
   (etaf-telega--backend) (etaf-telega--target-chat-id chat-id) 'toggle-archive))

(defun etaf-telega-chat-toggle-read (&optional chat-id)
  "Toggle read/unread mark on CHAT-ID or the chat under point (M-r)."
  (interactive)
  (etaf-telega-backend-chat-action
   (etaf-telega--backend) (etaf-telega--target-chat-id chat-id) 'toggle-read))

(defun etaf-telega-chat-actions ()
  "Open Layer 3 inline action strip for the chat or message row under point."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (runtime (etaf-telega--runtime (etaf-telega-session-buffer session)))
         (ref (if (eq (etaf-telega-model-screen model) 'chat)
                  (when-let* ((id (or (etaf-telega--row-at 'message)
                                      (etaf-telega-model-selected-id model))))
                    (etaf-telega--ref 'message id))
                (when-let* ((id (or (etaf-telega--row-at 'chat)
                                    (etaf-telega-model-cursor model))))
                  (etaf-telega--ref 'chat id)))))
    (unless (and runtime ref)
      (user-error "当前位置没有可展开的快捷操作"))
    (etaf-item-actions-open ref runtime)))

;;;; First-class message operations

(defun etaf-telega-copy-message (&optional message-id)
  "Copy MESSAGE-ID, all marked messages, or the message under point (c)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (ids (etaf-telega--target-message-ids model message-id))
         (texts (delq nil
                      (mapcar (lambda (id)
                                (let ((msg (etaf-telega--message-by-id-anywhere model id)))
                                  (and msg (plist-get msg :text))))
                              ids)))
         (joined (string-join (cl-remove-if #'string-empty-p texts) "\n\n")))
    (when (string-empty-p joined)
      (user-error "选中的消息没有可复制的文本"))
    (kill-new joined)
    (message "已复制 %d 条消息" (length texts))
    joined))

(defun etaf-telega-copy-link (&optional message-id)
  "Copy shareable link of MESSAGE-ID or the message under point (l)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (id (or message-id (plist-get (etaf-telega--message-at-point) :id))))
    (etaf-telega-backend-message-link
     (etaf-telega-session-backend session) (plist-get chat :id) id
     (lambda (link)
       (when (etaf-telega--session-live-p session)
         (if (and (stringp link) (not (string-empty-p link)))
             (progn
               (kill-new link)
               (etaf-telega-model-set-status model (format "已复制链接：%s" link))
               (message "已复制链接：%s" link))
           (etaf-telega-model-set-status model "此消息没有公开链接")))))))

(defun etaf-telega-forward (&optional to-chat-id send-copy)
  "Forward marked messages or the message under point to TO-CHAT-ID (f).
With prefix SEND-COPY, forward without sender attribution."
  (interactive (list (etaf-telega--read-chat-id "转发到会话：") current-prefix-arg))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (ids (etaf-telega--target-message-ids model))
         (target (or to-chat-id (etaf-telega--read-chat-id "转发到会话："))))
    (etaf-telega-backend-forward (etaf-telega-session-backend session)
                                 (plist-get chat :id)
                                 ids target send-copy)
    (etaf-telega-model-set-marks model nil)
    (etaf-telega-model-set-status model (format "已转发 %d 条消息" (length ids)))))

(defun etaf-telega-delete-message (&optional revoke no-confirm)
  "Delete marked messages or the message under point (d / DEL).
REVOKE non-nil removes for everyone.  NO-CONFIRM skips confirmation."
  (interactive (list current-prefix-arg nil))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (ids (etaf-telega--target-message-ids model))
         (prompt (format "删除 %d 条消息%s？" (length ids)
                         (if revoke "（双方同时删除）" ""))))
    (when (or no-confirm (not (called-interactively-p 'interactive))
              (yes-or-no-p prompt))
      (etaf-telega-backend-delete (etaf-telega-session-backend session)
                                  (plist-get chat :id)
                                  ids (if (null revoke) t revoke))
      (etaf-telega-model-set-marks model nil)
      (etaf-telega-model-set-status model (format "已删除 %d 条消息" (length ids))))))

(defun etaf-telega-pin-message (&optional message-id silent)
  "Toggle pin state on MESSAGE-ID or the message under point (^)."
  (interactive (list nil current-prefix-arg))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id))
         (unpin-p (and (plist-get msg :pinned) t)))
    (etaf-telega-backend-pin (etaf-telega-session-backend session)
                             (plist-get chat :id) id unpin-p silent)
    (etaf-telega-model-set-status model (if unpin-p "已取消置顶" "已置顶消息"))
    (etaf-telega--refresh-pinned model (plist-get chat :id))))

(defun etaf-telega-save-media (&optional message-id dest)
  "Save media file of MESSAGE-ID or message under point to DEST (s)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id))
         (file-info (plist-get msg :file)))
    (etaf-telega-model-set-status model "正在准备媒体文件…")
    (etaf-telega-backend-media
     (etaf-telega-session-backend session) id
     (lambda (_progress source)
       (when (and (etaf-telega--session-live-p session)
                  (stringp source) (file-exists-p source))
         (let* ((default-name (or (plist-get file-info :name)
                                  (file-name-nondirectory source)))
                (target (or dest
                            (read-file-name
                             "保存到："
                             (if (file-directory-p "~/Downloads")
                                 "~/Downloads/"
                               default-directory)
                             nil nil default-name))))
           (copy-file source target t)
           (etaf-telega-model-set-status model (format "已保存到 %s" target))
           (message "已保存到 %s" target)))))))

(defun etaf-telega-translate-message (&optional message-id language)
  "Toggle inline translation for MESSAGE-ID or the message under point (M-t).
LANGUAGE defaults to `etaf-telega-translate-language'."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (buffer (etaf-telega-session-buffer session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id))
         (lang (or language etaf-telega-translate-language "zh"))
         (existing (etaf-telega-model-translation model id)))
    (if (and existing (null language))
        (progn
          (etaf-telega-model-toggle-translation model id)
          (etaf-telega--focus-ref buffer (etaf-telega--ref 'message id)))
      (etaf-telega-model-set-status model "正在翻译消息…")
      (etaf-telega-backend-translate
       (etaf-telega-session-backend session) (plist-get chat :id) id lang
       (lambda (translated)
         (when (etaf-telega--session-live-p session)
           (etaf-batch
             (etaf-telega-model-set-status model "就绪")
             (if (and (stringp translated) (not (string-empty-p translated)))
                 (etaf-telega-model-set-translation model id translated t)
               (etaf-telega-model-set-status model "无法翻译该消息")))
           (etaf-telega--focus-ref (etaf-telega-session-buffer session)
                                   (etaf-telega--ref 'message id))))))))

;;;; Marks, spoilers, jump history & pinned cycling

(defun etaf-telega-toggle-mark (&optional message-id)
  "Toggle multi-select mark on MESSAGE-ID or the message under point (m)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (id (or message-id (plist-get (etaf-telega--message-at-point) :id))))
    (etaf-telega-model-toggle-mark model id)))

(defun etaf-telega-clear-marks ()
  "Clear all marked messages in the open conversation (U)."
  (interactive)
  (etaf-telega-model-set-marks (etaf-telega--model) nil))

(defun etaf-telega-toggle-spoiler (&optional message-id)
  "Reveal or hide spoiler spans in MESSAGE-ID or the message under point (S)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (id (or message-id (plist-get (etaf-telega--message-at-point) :id))))
    (etaf-telega-model-toggle-spoiler model id)))

(defun etaf-telega-jump-back ()
  "Return to the previous message location before the last jump (C-c g x)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (prev (etaf-telega-model-pop-jump model)))
    (unless prev (user-error "没有可返回的跳转位置"))
    (etaf-telega-show-message prev)))

(defun etaf-telega-cycle-pinned ()
  "Jump to the current pinned message and cycle to the next pinned one."
  (interactive)
  (let* ((model (etaf-telega--model))
         (pinned (etaf-telega-model-pinned-messages model)))
    (if (null pinned)
        (user-error "这个对话没有置顶消息")
      (let* ((idx (mod (etaf-telega-model-pinned-index model) (length pinned)))
             (msg (nth idx pinned))
             (cur (or (etaf-telega--row-at 'message)
                      (etaf-telega-model-selected-id model))))
        (when cur (etaf-telega-model-push-jump model cur))
        (etaf-telega-model-set-pinned-index model (mod (1+ idx) (length pinned)))
        (etaf-telega-show-message (plist-get msg :id))))))

(defun etaf-telega-jump-pinned ()
  "Jump to the open conversation's pinned message (C-c g p)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (etaf-telega-model-chat model)))
    (unless chat (user-error "先打开一个对话"))
    (let ((cur (or (etaf-telega--row-at 'message)
                   (etaf-telega-model-selected-id model)))
          (chat-id (plist-get chat :id)))
      (etaf-telega-model-set-status model "正在查找置顶消息…")
      (etaf-telega-backend-pinned-messages
       (etaf-telega-session-backend session) chat-id
       (lambda (msgs)
         (when (etaf-telega--session-live-p session)
           (etaf-telega--with-session session
             (condition-case error
                 (let* ((prev (etaf-telega-model-pinned-messages model))
                        (prev-ids (mapcar (lambda (m) (plist-get m :id)) prev))
                        (new-ids (mapcar (lambda (m) (plist-get m :id)) msgs)))
                   (cond
                    ((null msgs)
                     (etaf-batch
                       (etaf-telega-model-set-pinned-messages model nil)
                       (etaf-telega-model-set-status model "就绪"))
                     (message "这个对话没有置顶消息"))
                    ((equal prev-ids new-ids)
                     (etaf-telega-model-set-status model "就绪")
                     (etaf-telega-cycle-pinned))
                    (t
                     (etaf-batch
                       (etaf-telega-model-set-pinned-messages model msgs)
                       (etaf-telega-model-set-pinned-index
                        model (if (> (length msgs) 1) 1 0))
                       (etaf-telega-model-set-status model "就绪"))
                     (when cur (etaf-telega-model-push-jump model cur))
                     (etaf-telega-show-message (plist-get (car msgs) :id)))))
               ((error quit)
                (etaf-telega--report-callback-failure error session))))))))))

;;;; Polls, markup, threads, topics, scheduled, links & details

(defun etaf-telega-vote-poll (message-id option-ids)
  "Vote OPTION-IDS (0-based list, or nil to retract) on poll MESSAGE-ID."
  (interactive
   (let* ((msg (etaf-telega--message-at-point))
          (poll (or (plist-get msg :poll) (user-error "这条消息不是投票")))
          (opts (plist-get poll :options))
          (labels (cl-loop for o in opts for i from 0
                           collect (format "%d. %s" (1+ i) (plist-get o :text))))
          (choice (completing-read "投票选项：" labels nil t)))
     (list (plist-get msg :id)
           (list (cl-position choice labels :test #'equal)))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话"))))
    (etaf-telega-backend-vote-poll (etaf-telega-session-backend session)
                                   (plist-get chat :id)
                                   message-id option-ids)))

(defun etaf-telega-stop-poll (&optional message-id)
  "Close the open poll on MESSAGE-ID or the message under point."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point))))
    (unless (plist-get msg :poll)
      (user-error "这条消息不是投票"))
    (etaf-telega-backend-stop-poll (etaf-telega-session-backend session)
                                   (plist-get chat :id)
                                   (plist-get msg :id))))

(defun etaf-telega-open-link (url)
  "Open URL; Telegram `t.me/' and `tg://' links navigate inside `etaf-telega'."
  (interactive (list (read-string "打开链接：")))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (if (and (stringp url)
             (string-match-p "\\`\\(https?://\\)?\\(t\\.me/\\|telegram\\.me/\\|tg://\\)" url))
        (etaf-telega-backend-open-link
         (etaf-telega-session-backend session) url
         (lambda (res)
           (when (etaf-telega--session-live-p session)
             (etaf-telega--with-session session
               (let ((cid (plist-get res :chat-id))
                     (mid (plist-get res :message-id))
                     (status (plist-get res :status)))
                 (when cid
                   (etaf-telega-open-chat cid)
                   (when mid (etaf-telega-show-message mid)))
                 (when status
                   (etaf-telega-model-set-status model status)))))))
      (browse-url url))))

(defun etaf-telega-press-markup (message-id button)
  "Activate inline or reply keyboard BUTTON on MESSAGE-ID."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (kind (plist-get button :kind))
         (data (plist-get button :data)))
    (pcase kind
      ('url (etaf-telega-open-link (plist-get button :url)))
      ('callback
       (etaf-telega-model-set-status model "正在响应按钮…")
       (etaf-telega-backend-callback-query
        (etaf-telega-session-backend session) (plist-get chat :id) message-id data
        (lambda (answer)
          (when (etaf-telega--session-live-p session)
            (let ((text (if (and (stringp answer) (not (string-empty-p answer)))
                            answer "已完成")))
              (etaf-telega-model-set-status model text)
              (message "%s" text))))))
      ('switch (etaf-telega--set-composer (or data "")))
      ('text (etaf-telega-send (or (plist-get button :text) "")))
      (_ (message "%s" (or (plist-get button :text) ""))))))

(defun etaf-telega-open-thread (&optional message-id)
  "Open the comment thread of MESSAGE-ID or the message under point (C)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id)))
    (etaf-telega-model-set-status model "正在加载评论串…")
    (etaf-telega-backend-thread
     (etaf-telega-session-backend session) (plist-get chat :id) id
     (lambda (replies)
       (when (etaf-telega--session-live-p session)
         (etaf-batch
           (etaf-telega-model-set-scheduled model nil)
           (etaf-telega-model-set-thread
            model (list :root msg :messages (reverse replies)))
           (etaf-telega-model-set-status model "就绪")))))))

(defun etaf-telega-select-topic (topic-id)
  "Switch the open forum chat to TOPIC-ID, or nil for all topics (C-c T)."
  (interactive
   (let* ((model (etaf-telega--model))
          (topics (etaf-telega-model-topics model)))
     (unless topics (user-error "当前会话没有话题列表"))
     (let* ((entries (cons (cons "全部话题" nil)
                           (mapcar (lambda (tp)
                                     (cons (format "%s%s"
                                                   (or (plist-get tp :title) "?")
                                                   (if (> (or (plist-get tp :unread) 0) 0)
                                                       (format " (%d)" (plist-get tp :unread))
                                                     ""))
                                           (plist-get tp :id)))
                                   topics)))
            (choice (completing-read "选择话题：" (mapcar #'car entries) nil t)))
       (list (cdr (assoc choice entries))))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (topic (and topic-id
                     (cl-find topic-id (etaf-telega-model-topics model)
                              :key (lambda (tp) (plist-get tp :id)) :test #'equal))))
    (etaf-batch
      (etaf-telega-model-set-thread model nil)
      (etaf-telega-model-set-scheduled model nil)
      (etaf-telega-model-set-topic model topic))
    (if topic
        (progn
          (etaf-telega-model-set-status model (format "正在加载话题 %s…" (plist-get topic :title)))
          (etaf-telega-backend-topic-history
           (etaf-telega-session-backend session) (plist-get chat :id) topic-id
           :limit 30
           :callback (lambda (msgs)
                       (when (etaf-telega--session-live-p session)
                         (etaf-batch
                           (etaf-telega-model-reset-messages model (reverse msgs))
                           (etaf-telega-model-set-status model "就绪"))))))
      (etaf-telega-reload-chat))))

(defun etaf-telega-toggle-scheduled ()
  "Toggle scheduled messages view for the open conversation (C-c S)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话"))))
    (if (etaf-telega-model-scheduled model)
        (etaf-telega-model-set-scheduled model nil)
      (etaf-telega-model-set-status model "正在加载定时消息…")
      (etaf-telega-backend-scheduled
       (etaf-telega-session-backend session) (plist-get chat :id)
       (lambda (msgs)
         (when (etaf-telega--session-live-p session)
           (etaf-batch
             (etaf-telega-model-set-thread model nil)
             (etaf-telega-model-set-scheduled
              model (list :active t :messages (reverse msgs)))
             (etaf-telega-model-set-status model "就绪"))))))))

(defun etaf-telega-chat-filter (filter)
  "Filter the open conversation by media type FILTER (C-c /)."
  (interactive
   (let* ((labels (mapcar (lambda (e) (format "%s (%s)" (cdr e) (car e)))
                          etaf-telega--chat-filter-choices))
          (choice (completing-read "按类型筛选消息：" labels nil t))
          (idx (cl-position choice labels :test #'equal)))
     (list (car (nth idx etaf-telega--chat-filter-choices)))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (query (or (etaf-telega-model-chat-search model) "")))
    (ignore chat)
    (etaf-batch
      (etaf-telega-model-set-chat-filter model filter)
      (when (and (not (eq filter 'all)) (null (etaf-telega-model-chat-search model)))
        (etaf-telega-model-set-chat-search model "")))
    (if (eq filter 'all)
        (when (string-empty-p (string-trim query))
          (etaf-telega-model-set-chat-search-results model nil))
      (etaf-telega-backend-search-messages-filtered
       (etaf-telega-session-backend session) query filter
       (lambda (msgs)
         (when (and (etaf-telega--session-live-p session)
                    (eq (etaf-telega-model-chat-filter model) filter))
           (etaf-telega-model-set-chat-search-results model msgs)))))))

(defun etaf-telega-open-details ()
  "Ensure the chat details pane is open and focus it (`r' when closed)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (unless (etaf-telega-model-chat model)
      (user-error "先打开一个对话"))
    (unless (etaf-telega-model-details model)
      (etaf-telega-model-set-details model t))
    (etaf-next-tick
     (lambda ()
       (when (etaf-telega--session-live-p session)
         (etaf-telega--focus-ref (etaf-telega-session-buffer session)
                                 'telega-details-pane))))))

(defun etaf-telega-select-details-tab (tab)
  "Select details pane TAB (`overview', `media', `files', `links', `members')."
  (interactive
   (let* ((labels (mapcar (lambda (e) (format "%s (%s)" (cdr e) (car e)))
                          etaf-telega--details-tabs))
          (choice (completing-read "对话信息标签：" labels nil t))
          (idx (cl-position choice labels :test #'equal)))
     (list (car (nth idx etaf-telega--details-tabs)))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (backend (etaf-telega-session-backend session))
         (chat (etaf-telega-model-chat model))
         (chat-id (and chat (plist-get chat :id))))
    (etaf-telega-model-set-details-tab model tab)
    (when chat-id
      (pcase tab
        ('members
         (if (and (eq (plist-get chat :kind) 'channel)
                  (not (plist-get chat :can-post)))
             (etaf-telega-model-set-details-members model nil)
           (etaf-telega-backend-search-members
            backend chat-id ""
            (lambda (members)
              (when (and (etaf-telega--session-live-p session)
                         (equal (plist-get (etaf-telega-model-chat model) :id) chat-id))
                (etaf-telega-model-set-details-members model members))))))
        ((or 'media 'files 'links)
         (let ((filter (pcase tab ('media 'photo) ('files 'file) ('links 'link))))
           (etaf-telega-backend-search-messages-filtered
            backend "" filter
            (lambda (msgs)
              (when (and (etaf-telega--session-live-p session)
                         (equal (plist-get (etaf-telega-model-chat model) :id) chat-id))
                (etaf-telega-model-set-details-items model msgs))))))))))

(defun etaf-telega--step-details-tab (delta)
  "Move DELTA steps across details tabs."
  (let* ((model (etaf-telega--model))
         (keys (mapcar #'car etaf-telega--details-tabs))
         (idx (or (cl-position (etaf-telega-model-details-tab model) keys) 0))
         (next (+ idx delta)))
    (when (< -1 next (length keys))
      (etaf-telega-select-details-tab (nth next keys)))))

(defun etaf-telega-next-details-tab ()
  "Switch to the next tab in the details pane (])."
  (interactive)
  (etaf-telega--step-details-tab 1))

(defun etaf-telega-previous-details-tab ()
  "Switch to the previous tab in the details pane ([)."
  (interactive)
  (etaf-telega--step-details-tab -1))

(defun etaf-telega--message-first-url (message)
  "Return the first clickable URL in MESSAGE's link preview or entities, or nil."
  (or (plist-get (plist-get message :link) :url)
      (cl-loop for ent in (plist-get message :entities)
               for tp = (plist-get ent :type)
               when (memq tp '(url text-url))
               return (or (plist-get ent :url)
                          (let ((txt (or (plist-get message :text) ""))
                                (off (plist-get ent :offset))
                                (len (plist-get ent :length)))
                            (and (numberp off) (numberp len)
                                 (<= (+ off len) (length txt))
                                 (substring txt off (+ off len))))))))

(defun etaf-telega-activate ()
  "Run the primary action of the message under point, or start typing (RET)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (id (etaf-telega--row-at 'message))
         (message (and id (etaf-telega--message-by-id-anywhere model id))))
    (cond
     ((and id (etaf-telega-model-chat-search model)
           (cl-find id (etaf-telega--chat-search-results model)
                    :key (lambda (item) (plist-get item :id))
                    :test #'equal))
      (when-let* ((cur (etaf-telega-model-selected-id model)))
        (etaf-telega-model-push-jump model cur))
      (etaf-telega-chat-search-exit)
      (etaf-telega-show-message id))
     ((and message (plist-get message :poll)
           (not (plist-get (plist-get message :poll) :closed)))
      (call-interactively #'etaf-telega-vote-poll))
     ((and message
           (cl-some (lambda (e) (eq (plist-get e :type) 'spoiler))
                    (plist-get message :entities))
           (not (etaf-telega-model-spoiler-revealed-p model id)))
      (etaf-telega-toggle-spoiler id))
     ((and message
           (memq (plist-get message :kind)
                 '(photo video video-note animation sticker voice audio file)))
      (etaf-telega-open-media id))
     ((and message (etaf-telega--message-first-url message))
      (etaf-telega-open-link (etaf-telega--message-first-url message)))
     (t (etaf-telega-compose)))))

(provide 'etaf-telega-actions)
;;; etaf-telega-actions.el ends here
