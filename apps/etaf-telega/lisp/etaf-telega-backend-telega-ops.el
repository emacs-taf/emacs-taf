;;; etaf-telega-backend-telega-ops.el --- Core Telega backend operations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Core `cl-defmethod' implementations on `etaf-telega-backend-telega':
;; history, search, drafts, message sending/editing, media downloads,
;; reactions, files, stickers and native command dispatch.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-telega-backend-proto)
(require 'etaf-telega-backend-extract)
(require 'etaf-telega-backend-telega)

(declare-function telega-chat-get "telega-chat" (chat-id &optional offline-p))
(declare-function telega-chat-title "telega-chat" (chat &optional fmt-type no-badges))
(declare-function telega-msg-sender-title "telega-msg" (msg-sender &rest args))
(declare-function telega-sort-chats "telega-sort" (criteria chats))
(declare-function telega-filter-chats "telega-filter" (chat-list &optional chat-temex))
(declare-function telega-user-get "telega-user" (user-id &optional locally-p))
(declare-function telega-user-chat "telega-user" (user))
(declare-function telega--createPrivateChat "telega-tdlib" (user &optional callback))
(declare-function telega--setChatDraftMessage "telega-tdlib" (chat &optional draft-msg))
(declare-function telega--searchChatsOnServer "telega-tdlib" (query &optional limit callback))
(declare-function telega--searchChatMessages "telega-tdlib"
                  (chat tdlib-msg-filter from-msg-id offset &rest args))
(declare-function telega--getChatHistory "telega-tdlib"
                  (chat from-msg-id offset &optional limit only-local callback))
(declare-function telega--viewMessages "telega-tdlib" (chat messages &rest args))
(declare-function telega--getChatMessageByDate "telega-tdlib" (chat date &optional callback))
(declare-function telega--sendMessage "telega-tdlib" (chat imc &rest args))
(declare-function telega--editMessageText "telega-tdlib" (msg imc &rest args))
(declare-function telega--editMessageCaption "telega-tdlib" (msg caption &rest args))
(declare-function telega--addMessageReaction "telega-tdlib"
                  (msg tl-reaction-type &optional big-p update-recent-reactions-p))
(declare-function telega--removeMessageReaction "telega-tdlib"
                  (msg tl-reaction-type &optional callback))
(declare-function telega--deleteMessages "telega-tdlib" (messages &optional revoke))
(declare-function telega--searchChatMembers "telega-tdlib"
                  (chat query &optional members-filter &rest args))
(declare-function telega--searchStickers "telega-tdlib" (emojis &rest args))
(declare-function telega--getRecentStickers "telega-tdlib" (&optional attached-p callback))
(declare-function telega--getFavoriteStickers "telega-tdlib" (&optional callback))
(declare-function telega-markup-markdown2-fmt "telega-util" (str-or-fmt-txt))
(declare-function telega-file--download "telega-media" (file &rest args))
(declare-function telega-file--downloaded-p "telega-core" (file))
(declare-function telega-file--downloading-progress "telega-core" (file))

(cl-defmethod etaf-telega-backend-chat-candidates ((_backend etaf-telega-backend-telega))
  "Return Telega's known chats and contacts in its completion order."
  (let* ((chats-tbl (etaf-telega-backend--telega-var 'telega--chats))
         (info (etaf-telega-backend--telega-var 'telega--info))
         (user-tbl (and info (alist-get 'user info)))
         (chats (when (hash-table-p chats-tbl)
                  (telega-sort-chats
                   (etaf-telega-backend--telega-var 'telega-chat-completing-sort-criteria)
                   (telega-filter-chats (hash-table-values chats-tbl) 'is-known))))
         (users (when (hash-table-p user-tbl)
                  (cl-remove-if-not
                   (lambda (user)
                     (and (plist-get user :is_contact)
                          (not (memq (telega-user-chat user) chats))))
                   (hash-table-values user-tbl)))))
    (append (mapcar (lambda (chat)
                      (list :id (plist-get chat :id)
                            :title (telega-chat-title chat)))
                    chats)
            (mapcar (lambda (user)
                      (list :id (plist-get user :id)
                            :title (telega-msg-sender-title user)))
                    users))))

(cl-defmethod etaf-telega-backend-ensure-chat ((_backend etaf-telega-backend-telega)
                                               id)
  "Return conversation ID, creating a contact's private chat when needed."
  (or (etaf-telega-backend--chat-get id 'offline)
      (when-let* ((user (telega-user-get id)))
        (telega--createPrivateChat user))))

(cl-defmethod etaf-telega-backend-save-draft ((_backend etaf-telega-backend-telega)
                                              chat-id text)
  "Store TEXT as CHAT-ID's draft through Telega; empty TEXT clears it."
  (when-let* ((chat (telega-chat-get chat-id)))
    (if (string-empty-p text)
        (telega--setChatDraftMessage chat)
      (telega--setChatDraftMessage
       chat (list :@type "draftMessage"
                  :content (list :@type "draftMessageContentText"
                                 :text (list :@type "formattedText" :text text)))))))

(cl-defmethod etaf-telega-backend-search-chats ((backend etaf-telega-backend-telega)
                                                query callback)
  "Report Telega's server-side matches for QUERY."
  (when (and query (not (string-empty-p (string-trim query))))
    (telega--searchChatsOnServer
     query 30
     (lambda (chats)
       (etaf-telega-backend-telega--guard
        backend "搜索会话"
        (lambda ()
          (funcall callback
                   (mapcar (lambda (chat)
                             (etaf-telega-backend-telega--project-chat chat))
                           (delq nil (append chats nil))))))))))

(cl-defmethod etaf-telega-backend-search-messages ((backend etaf-telega-backend-telega)
                                                   query callback)
  "Report Telega's matches for QUERY in the selected chat's history."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (chat (and chat-id (telega-chat-get chat-id))))
    (when (and chat query (not (string-empty-p (string-trim query))))
      (telega--searchChatMessages
       chat (list :@type "searchMessagesFilterEmpty") 0 0
       :query query :limit 50
       :callback
       (lambda (reply)
         (etaf-telega-backend-telega--guard
          backend "搜索消息"
          (lambda ()
            (funcall callback
                     (mapcar (lambda (message)
                               (etaf-telega-backend-telega--project-message
                                backend message))
                             (append (plist-get reply :messages) nil))))))))))

(cl-defmethod etaf-telega-backend-pinned-message ((backend etaf-telega-backend-telega)
                                                  chat-id callback)
  "Report CHAT-ID's newest pinned message id from Telega's server data."
  (if-let* ((chat (telega-chat-get chat-id)))
      (telega--searchChatMessages
       chat (list :@type "searchMessagesFilterPinned") 0 0
       :query nil :limit 1
       :callback
       (lambda (reply)
         (etaf-telega-backend-telega--guard
          backend "置顶消息"
          (lambda ()
            (funcall callback
                     (plist-get (car (append (plist-get reply :messages) nil)) :id))))))
    (funcall callback nil)))

(cl-defmethod etaf-telega-backend-select ((backend etaf-telega-backend-telega)
                                          chat-id)
  "Load CHAT-ID's newest history page through Telega and read it."
  (setf (etaf-telega-backend-telega-chat-id backend) chat-id)
  (clrhash (etaf-telega-backend-telega-raws backend))
  (let ((callbacks (etaf-telega-backend-telega-callbacks backend)))
    (condition-case err
        (when-let* ((chat (telega-chat-get chat-id)))
          (telega--getChatHistory
           chat 0 0 50 nil
           (lambda (event)
             (etaf-telega-backend-telega--guard
              backend "加载会话历史"
              (lambda ()
                (let ((messages (append (plist-get event :messages) nil)))
                  (when-let* ((report (plist-get callbacks :messages)))
                    (funcall report
                             (mapcar (lambda (message)
                                       (etaf-telega-backend-telega--project-message
                                        backend message))
                                     messages)))
                  (when (and messages (fboundp 'telega--viewMessages))
                    (condition-case view-err
                        (telega--viewMessages
                         chat messages :source '(:@type "messageSourceChatHistory"))
                      (error (message "etaf-telega: viewMessages failed: %s"
                                      (error-message-string view-err)))))))))))
      (error (when-let* ((report (plist-get callbacks :error)))
               (funcall report (error-message-string err)))))))

(cl-defmethod etaf-telega-backend-history ((backend etaf-telega-backend-telega)
                                           &key before limit)
  "Load a page older than BEFORE in the selected Telega chat."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (callbacks (etaf-telega-backend-telega-callbacks backend))
         (chat (and chat-id (telega-chat-get chat-id))))
    (condition-case err
        (when chat
          (telega--getChatHistory
           chat (or before 0) 0 (or limit 50) nil
           (lambda (event)
             (etaf-telega-backend-telega--guard
              backend "加载更早历史"
              (lambda ()
                (when-let* ((report (plist-get callbacks :older)))
                  (funcall report
                           (mapcar (lambda (message)
                                     (etaf-telega-backend-telega--project-message
                                      backend message))
                                   (append (plist-get event :messages) nil)))))))))
      (error (etaf-telega-backend-telega--report
              backend :error (error-message-string err))))))

(cl-defmethod etaf-telega-backend-around ((backend etaf-telega-backend-telega)
                                          message-id &key limit)
  "Load MESSAGE-ID's page through Telega, newest first."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (callbacks (etaf-telega-backend-telega-callbacks backend))
         (chat (and chat-id (telega-chat-get chat-id))))
    (condition-case err
        (when chat
          (telega--getChatHistory
           chat message-id 0 (or limit 50) nil
           (lambda (event)
             (etaf-telega-backend-telega--guard
              backend "跳转消息"
              (lambda ()
                (when-let* ((report (plist-get callbacks :jump)))
                  (funcall report
                           (mapcar (lambda (message)
                                     (etaf-telega-backend-telega--project-message
                                      backend message))
                                   (append (plist-get event :messages) nil)))))))))
      (error (etaf-telega-backend-telega--report
              backend :error (error-message-string err))))))

(cl-defmethod etaf-telega-backend-date-message ((backend etaf-telega-backend-telega)
                                                date)
  "Load the message at DATE through Telega, newest first."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (callbacks (etaf-telega-backend-telega-callbacks backend))
         (chat (and chat-id (telega-chat-get chat-id))))
    (condition-case err
        (when chat
          (telega--getChatMessageByDate
           chat (round date)
           (lambda (message)
             (etaf-telega-backend-telega--guard
              backend "跳到日期"
              (lambda ()
                (when-let* ((report (plist-get callbacks :jump)))
                  (funcall report
                           (delq nil
                                 (list (when message
                                         (etaf-telega-backend-telega--project-message
                                          backend message)))))))))))
      (error (etaf-telega-backend-telega--report
              backend :error (error-message-string err))))))

(cl-defmethod etaf-telega-backend-read ((backend etaf-telega-backend-telega)
                                        message-ids)
  "Accept MESSAGE-IDS as read through Telega."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (callbacks (etaf-telega-backend-telega-callbacks backend))
         (chat (and chat-id (telega-chat-get chat-id))))
    (when (and chat message-ids)
      (condition-case err
          (progn
            (telega--viewMessages
             chat (mapcar (lambda (id) (list :chat_id chat-id :id id)) message-ids)
             :source '(:@type "messageSourceChatHistory"))
            (when-let* ((report (plist-get callbacks :read)))
              (funcall report (copy-sequence message-ids))))
        (error (etaf-telega-backend-telega--report
                backend :error (error-message-string err)))))))

(defun etaf-telega-backend-telega--send-options (options)
  "Build TDLib `messageSendOptions' plist from OPTIONS, or nil."
  (let ((flags (append (when (plist-get options :silent)
                         (list :disable_notification t))
                       (when (plist-get options :at)
                         (list :scheduling_state
                               (list :@type "messageSchedulingStateSendAtDate"
                                     :send_date (round (plist-get options :at))))))))
    (when flags
      (cons :@type (cons "messageSendOptions" flags)))))

(cl-defmethod etaf-telega-backend-send ((backend etaf-telega-backend-telega)
                                        text &optional reply-to options)
  "Send TEXT to the selected Telega chat, replying to REPLY-TO."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (chat (and chat-id (telega-chat-get chat-id)))
         (imc (list :@type "inputMessageText"
                    :text (if (plist-get options :markdown)
                              (telega-markup-markdown2-fmt text)
                            (list :@type "formattedText" :text text))
                    :link_preview_options
                    (when (plist-get options :no-preview)
                      (list :@type "linkPreviewOptions" :is_disabled t))))
         (send-options (etaf-telega-backend-telega--send-options options))
         (topic-id (plist-get options :topic-id))
         (thread-id (plist-get options :thread-id)))
    (unless chat (error "没有选中的对话"))
    (unless (etaf-telega-backend-telega--can-post-p chat)
      (error "当前对话不能发言"))
    (push (list :text text :reply reply-to)
          (etaf-telega-backend-telega-pending backend))
    (condition-case err
        (apply #'telega--sendMessage
               chat imc
               (when reply-to
                 (list :@type "inputMessageReplyToMessage"
                       :message_id (plist-get reply-to :id) :quote nil))
               send-options
               :sync-p t
               (append
                (when (and topic-id (not thread-id))
                  (list :topic (list :@type "messageTopicForum"
                                     :forum_topic_id topic-id)))
                (when thread-id
                  (list :topic (list :@type "messageTopicThread"
                                     :message_thread_id thread-id)))))
      (error
       (setf (etaf-telega-backend-telega-pending backend)
             (cl-remove text (etaf-telega-backend-telega-pending backend)
                        :key (lambda (item) (plist-get item :text)) :test #'equal))
       (etaf-telega-backend-telega--report
        backend :error (error-message-string err))))
    text))

(cl-defmethod etaf-telega-backend-edit ((backend etaf-telega-backend-telega)
                                        message text)
  "Replace MESSAGE's text or media caption with TEXT through Telega."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (callbacks (etaf-telega-backend-telega-callbacks backend))
         (target (list :chat_id chat-id :id (plist-get message :id)))
         (media-p (memq (plist-get message :kind)
                        '(photo video animation voice audio file)))
         (fmt (list :@type "formattedText" :text text))
         (on-reply
          (lambda (result)
            (etaf-telega-backend-telega--guard
             backend "编辑消息"
             (lambda ()
               (if (etaf-telega-backend-telega--error-p result)
                   (etaf-telega-backend-telega--report
                    backend :error
                    (format "编辑失败：%s" (plist-get result :message)))
                 (when-let* ((report (plist-get callbacks :edited)))
                   (funcall report
                            (etaf-telega-backend-telega--project-message
                             backend result)))))))))
    (condition-case err
        (if media-p
            (telega--editMessageCaption target fmt :callback on-reply)
          (telega--editMessageText
           target (list :@type "inputMessageText" :text fmt)
           :callback on-reply))
      (error (etaf-telega-backend-telega--report
              backend :error (error-message-string err))))
    text))

(cl-defmethod etaf-telega-backend-react ((backend etaf-telega-backend-telega)
                                         message-id key)
  "Toggle reaction KEY on MESSAGE-ID through Telega."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (raw (etaf-telega-backend-telega--raw backend chat-id message-id))
         (prefix etaf-telega-backend-telega--custom-reaction-prefix)
         (custom-p (and (stringp key) (string-prefix-p prefix key)))
         (type (cond (custom-p
                      (list :@type "reactionTypeCustomEmoji"
                            :custom_emoji_id (substring key (length prefix))))
                     ((stringp key)
                      (list :@type "reactionTypeEmoji" :emoji key))))
         (chosen (cl-find key (etaf-telega-backend-telega--reactions raw)
                          :key (lambda (item) (plist-get item :key)) :test #'equal)))
    (etaf-telega-backend-telega--guard
     backend "表情回应"
     (lambda ()
       (unless (and raw type)
         (error "无法回应这条消息"))
       (if (plist-get chosen :chosen)
           (telega--removeMessageReaction raw type)
         (telega--addMessageReaction raw type))))
    key))

(cl-defmethod etaf-telega-backend-media ((backend etaf-telega-backend-telega)
                                         message-id callback)
  "Download MESSAGE-ID's full media through Telega, reporting progress."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (raw (etaf-telega-backend-telega--raw backend chat-id message-id))
         (where (and raw (etaf-telega-backend-telega--full-file raw)))
         (file (and where (etaf-telega-backend--file-renew (car where) (cdr where))))
         (report (lambda (file)
                   (etaf-telega-backend-telega--guard
                    backend "加载媒体"
                    (lambda ()
                      (if (telega-file--downloaded-p file)
                          (funcall callback 1.0
                                   (etaf-telega-backend--plist-path file :local :path))
                        (funcall callback
                                 (telega-file--downloading-progress file) nil)))))))
    (cond ((null file)
           (etaf-telega-backend-telega--report backend :error "这条消息没有媒体文件"))
          ((telega-file--downloaded-p file) (funcall report file))
          (t (funcall report file)
             (telega-file--download file :priority 32 :update-callback report)))))

(cl-defmethod etaf-telega-backend-native ((backend etaf-telega-backend-telega)
                                          command chat-id &optional message-id)
  "Run Telega's interactive COMMAND with CHAT-ID or MESSAGE-ID at point."
  (let* ((chat (or (etaf-telega-backend--chat-get chat-id 'offline)
                   (user-error "没有这个对话：%s" chat-id)))
         (message (and message-id
                       (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                           (user-error "这条消息尚未载入")))))
    (setq etaf-telega-backend-telega--target (cons chat message))
    (if (commandp command)
        (call-interactively command)
      (funcall command))))

(cl-defmethod etaf-telega-backend-send-file ((backend etaf-telega-backend-telega)
                                             chat-id kind path caption options)
  "Send the file at PATH as KIND through Telega, with CAPTION and OPTIONS."
  (let* ((chat (and chat-id (telega-chat-get chat-id)))
         (name (file-name-nondirectory path))
         (callbacks (etaf-telega-backend-telega-callbacks backend))
         (send-options (etaf-telega-backend-telega--send-options options)))
    (unless chat (error "没有选中的对话"))
    (unless (etaf-telega-backend-telega--can-post-p chat)
      (error "当前对话不能发言"))
    (let ((record (list :path path :name name :message nil)))
      (push record (etaf-telega-backend-telega-uploads backend))
      (condition-case err
          (progn
            (setf (plist-get record :message)
                  (telega--sendMessage
                   chat (etaf-telega-backend-telega--file-imc kind path caption)
                   nil send-options :sync-p t))
            (when-let* ((report (plist-get callbacks :upload)))
              (funcall report (list :name name :progress 0))))
        (error
         (setf (etaf-telega-backend-telega-uploads backend)
               (delq record (etaf-telega-backend-telega-uploads backend)))
         (etaf-telega-backend-telega--report
          backend :error (error-message-string err)))))
    path))

(cl-defmethod etaf-telega-backend-cancel-upload ((backend etaf-telega-backend-telega)
                                                 path)
  "Cancel BACKEND's pending upload of PATH by deleting its message."
  (when-let* ((upload (cl-find path (etaf-telega-backend-telega-uploads backend)
                               :key (lambda (item) (plist-get item :path))
                               :test #'equal))
              (message (plist-get upload :message)))
    (setf (etaf-telega-backend-telega-uploads backend)
          (delq upload (etaf-telega-backend-telega-uploads backend)))
    (etaf-telega-backend-telega--guard
     backend "取消上传"
     (lambda () (telega--deleteMessages (list message) nil))))
  path)

(cl-defmethod etaf-telega-backend-search-members ((backend etaf-telega-backend-telega)
                                                  chat-id query callback)
  "Report Telega's members of CHAT-ID matching QUERY."
  (let ((chat (and chat-id (telega-chat-get chat-id))))
    (when chat
      (telega--searchChatMembers
       chat (or query "") nil
       :limit 20
       :callback
       (lambda (members)
         (etaf-telega-backend-telega--guard
          backend "搜索成员"
          (lambda ()
            (funcall callback
                     (mapcar #'etaf-telega-backend-telega--member
                             (delq nil (append members nil)))))))))))

(cl-defmethod etaf-telega-backend-search-stickers ((backend etaf-telega-backend-telega)
                                                   query callback)
  "Report Telega's stickers matching QUERY, or recent/favorite when empty."
  (let ((q (string-trim (or query "")))
        (deliver (lambda (stickers)
                   (etaf-telega-backend-telega--guard
                    backend "搜索贴纸"
                    (lambda ()
                      (funcall callback
                               (mapcar #'etaf-telega-backend-telega--sticker
                                       (delq nil (append stickers nil)))))))))
    (if (string-empty-p q)
        (telega--getRecentStickers
         nil
         (lambda (recent)
           (let ((items (if (and (consp recent) (keywordp (car recent)))
                            (append (plist-get recent :stickers) nil)
                          (append recent nil))))
             (if items
                 (funcall deliver items)
               (telega--getFavoriteStickers
                (lambda (favs)
                  (let ((fitems (if (and (consp favs) (keywordp (car favs)))
                                    (append (plist-get favs :stickers) nil)
                                  (append favs nil))))
                    (funcall deliver fitems))))))))
      (telega--searchStickers q :limit 20 :callback deliver))))

(cl-defmethod etaf-telega-backend-send-sticker ((backend etaf-telega-backend-telega)
                                                chat-id sticker)
  "Send STICKER to CHAT-ID through Telega."
  (let ((chat (and chat-id (telega-chat-get chat-id)))
        (callbacks (etaf-telega-backend-telega-callbacks backend)))
    (unless chat (error "没有选中的对话"))
    (unless (etaf-telega-backend-telega--can-post-p chat)
      (error "当前对话不能发言"))
    (condition-case err
        (let* ((thumb (when (plist-get sticker :thumb-id)
                        (list :thumbnail
                              (list :@type "inputThumbnail"
                                    :width (or (plist-get sticker :thumb-width) 0)
                                    :height (or (plist-get sticker :thumb-height) 0)
                                    :thumbnail (list :@type "inputFileId"
                                                     :id (plist-get sticker :thumb-id))))))
               (imc (list :@type "inputMessageSticker"
                          :sticker (append
                                    (list :@type "inputSticker"
                                          :sticker (list :@type "inputFileId"
                                                         :id (plist-get sticker :file-id))
                                          :width (or (plist-get sticker :width) 0)
                                          :height (or (plist-get sticker :height) 0))
                                    thumb)
                          :emoji (or (plist-get sticker :emoji) "")))
               (message (telega--sendMessage chat imc nil nil :sync-p t)))
          (when-let* ((report (plist-get callbacks :sent)))
            (etaf-telega-backend-telega--guard
             backend "发送贴纸"
             (lambda ()
               (funcall report
                        (etaf-telega-backend-telega--project-message backend message))))))
      (error (etaf-telega-backend-telega--report
              backend :error (error-message-string err))))
    (plist-get sticker :id)))

(provide 'etaf-telega-backend-telega-ops)
;;; etaf-telega-backend-telega-ops.el ends here
