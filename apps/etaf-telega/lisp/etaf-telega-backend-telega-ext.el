;;; etaf-telega-backend-telega-ext.el --- Extended Telega backend operations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Extended `cl-defmethod' implementations on `etaf-telega-backend-telega':
;; chat actions, public/global/filtered search, forward/delete/pin/link,
;; translate, polls, inline callbacks, threads, topics, scheduled messages,
;; saved animations, bot commands and `t.me/' link handling.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-telega-backend-proto)
(require 'etaf-telega-backend-extract)
(require 'etaf-telega-backend-telega)

(declare-function telega-chat-get "telega-chat" (chat-id &optional offline-p))
(declare-function telega-chat-me "telega-chat" (&optional can-create-p))
(declare-function telega-chat-toggle-pin "telega-chat" (chat))
(declare-function telega-chat-toggle-muted "telega-chat" (chat &optional muted-for))
(declare-function telega-chat-toggle-archive "telega-chat" (chat))
(declare-function telega-chat-toggle-read "telega-chat" (chat))
(declare-function telega-chat-leave "telega-chat" (chat))
(declare-function telega-chat-delete "telega-chat" (chat))
(declare-function telega-tme-open "telega-tme" (url &optional just-convert))
(declare-function telega--loadChats "telega-tdlib" (chat-list &optional callback))
(declare-function telega--sendChatAction "telega-tdlib" (chat action))
(declare-function telega--searchPublicChats "telega-tdlib" (query &optional callback))
(declare-function telega--searchMessages "telega-tdlib" (query &rest args))
(declare-function telega--searchChatMessages "telega-tdlib"
                  (chat tdlib-msg-filter from-msg-id offset &rest args))
(declare-function telega--forwardMessages "telega-tdlib"
                  (chat from-chat messages &rest args))
(declare-function telega--deleteMessages "telega-tdlib" (messages &optional revoke))
(declare-function telega--pinChatMessage "telega-tdlib"
                  (msg &optional disable-notifications only-for-self))
(declare-function telega--unpinChatMessage "telega-tdlib" (msg))
(declare-function telega--getMessageLink "telega-tdlib" (msg &rest args))
(declare-function telega--translateMessageText "telega-tdlib"
                  (msg to-language-code &rest args))
(declare-function telega--translateText "telega-tdlib"
                  (text to-language-code &rest args))
(declare-function telega--setPollAnswer "telega-tdlib" (msg &rest option-ids))
(declare-function telega--stopPoll "telega-tdlib" (msg))
(declare-function telega--sendMessage "telega-tdlib" (chat imc &rest args))
(declare-function telega--getCallbackQueryAnswer "telega-inline" (msg payload &rest args))
(declare-function telega--getMessageThread "telega-tdlib" (chat msg-id &optional callback))
(declare-function telega--getMessageThreadHistory "telega-tdlib"
                  (chat thread-msg from-msg-id offset &optional limit callback))
(declare-function telega-chat--forum-topics-fetch "telega-topic" (chat &optional callback))
(declare-function telega--getForumTopicHistory "telega-tdlib"
                  (chat forum-topic from-msg-id offset &optional limit callback))
(declare-function telega--getChatScheduledMessages "telega-tdlib" (chat &optional callback))
(declare-function telega--getSavedAnimations "telega-tdlib" ())
(declare-function telega-server--call "telega-server" (sexp &optional callback))

(cl-defmethod etaf-telega-backend-load-chats ((backend etaf-telega-backend-telega)
                                              &optional _limit)
  "Request additional chats from TDLib through Telega."
  (etaf-telega-backend-telega--guard
   backend "加载更多会话"
   (lambda ()
     (telega--loadChats
      (list :@type "chatListMain")
      (lambda (_res)
        (etaf-telega-backend-telega--schedule-chats))))))

(cl-defmethod etaf-telega-backend-chat-action ((backend etaf-telega-backend-telega)
                                               chat-id op &optional _value)
  "Execute chat operation OP on CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "会话操作"
   (lambda ()
     (when-let* ((chat (telega-chat-get chat-id)))
       (pcase op
         ('toggle-pin (telega-chat-toggle-pin chat))
         ('toggle-muted (telega-chat-toggle-muted chat))
         ('toggle-archive (telega-chat-toggle-archive chat))
         ('toggle-read (telega-chat-toggle-read chat))
         ('typing (telega--sendChatAction chat (list :@type "chatActionTyping")))
         ('leave (telega-chat-leave chat))
         ('delete (telega-chat-delete chat)))
       (unless (eq op 'typing)
         (etaf-telega-backend-telega--schedule-chats)))))
  op)

(cl-defmethod etaf-telega-backend-search-public-chats ((backend etaf-telega-backend-telega)
                                                       query callback)
  "Search public Telegram chats matching QUERY."
  (when (and query (not (string-empty-p (string-trim query))))
    (telega--searchPublicChats
     query
     (lambda (chats)
       (etaf-telega-backend-telega--guard
        backend "搜索公开会话"
        (lambda ()
          (funcall callback
                   (mapcar (lambda (chat)
                             (etaf-telega-backend-telega--project-chat chat))
                           (delq nil (append chats nil))))))))))

(defun etaf-telega-backend-telega--global-hit (backend msg)
  "Project global search hit MSG for BACKEND."
  (let* ((cid (plist-get msg :chat_id))
         (chat (etaf-telega-backend--chat-get cid 'offline))
         (raw-title (etaf-telega-backend--chat-title chat nil t))
         (title (or (and (stringp raw-title) (substring-no-properties raw-title))
                    (format "%s" cid))))
    (list :chat-id cid
          :chat-title title
          :message (etaf-telega-backend-telega--project-message backend msg))))

(cl-defmethod etaf-telega-backend-search-global-messages
    ((backend etaf-telega-backend-telega) query callback)
  "Search messages matching QUERY across all chats in Telega."
  (when (and query (not (string-empty-p (string-trim query))))
    (telega--searchMessages
     query :limit 40
     :callback
     (lambda (reply)
       (etaf-telega-backend-telega--guard
        backend "全局搜索消息"
        (lambda ()
          (funcall callback
                   (mapcar (lambda (msg)
                             (etaf-telega-backend-telega--global-hit backend msg))
                           (append (plist-get reply :messages) nil)))))))))

(cl-defmethod etaf-telega-backend-search-messages-filtered
    ((backend etaf-telega-backend-telega) query filter callback)
  "Search selected Telega chat with QUERY and media FILTER."
  (let* ((chat-id (etaf-telega-backend-telega-chat-id backend))
         (chat (and chat-id (telega-chat-get chat-id))))
    (when chat
      (telega--searchChatMessages
       chat (etaf-telega-backend--tdlib-msg-filter filter) 0 0
       :query (and query (not (string-empty-p (string-trim query))) query)
       :limit 50
       :callback
       (lambda (reply)
         (etaf-telega-backend-telega--guard
          backend "筛选消息"
          (lambda ()
            (funcall callback
                     (mapcar (lambda (msg)
                               (etaf-telega-backend-telega--project-message backend msg))
                             (append (plist-get reply :messages) nil))))))))))

(cl-defmethod etaf-telega-backend-pinned-messages ((backend etaf-telega-backend-telega)
                                                   chat-id callback)
  "Fetch up to 10 pinned messages in CHAT-ID through Telega."
  (if-let* ((chat (telega-chat-get chat-id)))
      (telega--searchChatMessages
       chat (list :@type "searchMessagesFilterPinned") 0 0
       :query nil :limit 10
       :callback
       (lambda (reply)
         (etaf-telega-backend-telega--guard
          backend "置顶消息列表"
          (lambda ()
            (funcall callback
                     (mapcar (lambda (msg)
                               (etaf-telega-backend-telega--project-message backend msg))
                             (append (plist-get reply :messages) nil)))))))
    (funcall callback nil)))

(cl-defmethod etaf-telega-backend-forward
    ((backend etaf-telega-backend-telega) from-chat-id message-ids to-chat-id &optional send-copy)
  "Forward MESSAGE-IDS from FROM-CHAT-ID to TO-CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "转发消息"
   (lambda ()
     (let* ((from-chat (or (telega-chat-get from-chat-id) (error "找不到源会话")))
            (to-chat (or (telega-chat-get to-chat-id) (error "找不到目标会话")))
            (msgs (delq nil (mapcar (lambda (id)
                                      (or (etaf-telega-backend-telega--raw backend from-chat-id id)
                                          (list :chat_id from-chat-id :id id)))
                                    message-ids))))
       (unless msgs (error "没有可转发的消息"))
       (telega--forwardMessages to-chat from-chat msgs nil send-copy nil :sync-p t))))
  message-ids)

(cl-defmethod etaf-telega-backend-delete ((backend etaf-telega-backend-telega)
                                          chat-id message-ids &optional revoke)
  "Delete MESSAGE-IDS in CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "删除消息"
   (lambda ()
     (let ((msgs (mapcar (lambda (id)
                           (or (etaf-telega-backend-telega--raw backend chat-id id)
                               (list :chat_id chat-id :id id)))
                         message-ids)))
       (when msgs
         (telega--deleteMessages msgs revoke)))))
  message-ids)

(cl-defmethod etaf-telega-backend-pin ((backend etaf-telega-backend-telega)
                                       chat-id message-id unpin-p &optional silent)
  "Pin or unpin MESSAGE-ID in CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "置顶消息"
   (lambda ()
     (let ((msg (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                    (list :chat_id chat-id :id message-id))))
       (if unpin-p
           (telega--unpinChatMessage msg)
         (telega--pinChatMessage msg silent)))))
  message-id)

(cl-defmethod etaf-telega-backend-message-link ((backend etaf-telega-backend-telega)
                                                chat-id message-id callback)
  "Fetch message link for MESSAGE-ID in CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "获取消息链接"
   (lambda ()
     (let* ((msg (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                     (list :chat_id chat-id :id message-id)))
            (link (condition-case err
                      (telega--getMessageLink msg)
                    (error
                     (message "etaf-telega: getMessageLink unavailable: %s"
                              (error-message-string err))
                     nil))))
       (funcall callback link)))))

(cl-defmethod etaf-telega-backend-translate
    ((backend etaf-telega-backend-telega) chat-id message-id language callback)
  "Translate MESSAGE-ID to LANGUAGE via TDLib through Telega."
  (etaf-telega-backend-telega--guard
   backend "翻译消息"
   (lambda ()
     (let* ((raw (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                     (list :chat_id chat-id :id message-id)))
            (deliver
             (lambda (res)
               (etaf-telega-backend-telega--guard
                backend "翻译消息"
                (lambda ()
                  (let ((txt (etaf-telega-backend--tl-str res :text 'no-properties)))
                    (funcall callback
                             (and (stringp txt) (not (string-empty-p txt)) txt))))))))
       (if (fboundp 'telega--translateMessageText)
           (telega--translateMessageText raw language :callback deliver)
         (let ((plain (or (etaf-telega-backend--content-text raw) "")))
           (if (string-empty-p plain)
               (funcall callback nil)
             (telega--translateText plain language :callback deliver))))))))

(cl-defmethod etaf-telega-backend-vote-poll ((backend etaf-telega-backend-telega)
                                             chat-id message-id option-ids)
  "Vote on poll MESSAGE-ID in CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "投票"
   (lambda ()
     (let ((msg (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                    (list :chat_id chat-id :id message-id))))
       (apply #'telega--setPollAnswer msg option-ids))))
  option-ids)

(cl-defmethod etaf-telega-backend-stop-poll ((backend etaf-telega-backend-telega)
                                             chat-id message-id)
  "Close poll MESSAGE-ID in CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "结束投票"
   (lambda ()
     (let ((msg (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                    (list :chat_id chat-id :id message-id))))
       (telega--stopPoll msg))))
  message-id)

(cl-defmethod etaf-telega-backend-send-poll ((backend etaf-telega-backend-telega)
                                             chat-id question options &optional opts)
  "Send a poll to CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "发起投票"
   (lambda ()
     (let ((chat (or (telega-chat-get chat-id) (error "没有选中的对话"))))
       (telega--sendMessage
        chat
        (list :@type "inputMessagePoll"
              :question (list :@type "formattedText" :text question)
              :options (vconcat (mapcar (lambda (o)
                                          (list :@type "formattedText" :text o))
                                        options))
              :is_anonymous (if (plist-member opts :anonymous)
                                (if (plist-get opts :anonymous) t :false)
                              t)
              :type (list :@type "pollTypeRegular"
                          :allow_multiple_answers
                          (if (plist-get opts :multiple) t :false))
              :is_closed :false)
        nil nil :sync-p t)))))

(cl-defmethod etaf-telega-backend-callback-query
    ((backend etaf-telega-backend-telega) chat-id message-id data callback)
  "Invoke inline keyboard callback DATA on MESSAGE-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "机器人回调"
   (lambda ()
     (let ((msg (or (etaf-telega-backend-telega--raw backend chat-id message-id)
                    (list :chat_id chat-id :id message-id))))
       (telega--getCallbackQueryAnswer
        msg (list :@type "callbackQueryPayloadData" :data data)
        :callback
        (lambda (answer)
          (when callback
            (funcall callback (or (plist-get answer :text) "已执行")))))))))

(cl-defmethod etaf-telega-backend-thread ((backend etaf-telega-backend-telega)
                                          chat-id message-id callback)
  "Load message thread/comments for MESSAGE-ID in CHAT-ID through Telega."
  (when-let* ((chat (telega-chat-get chat-id)))
    (telega--getMessageThread
     chat message-id
     (lambda (info)
       (etaf-telega-backend-telega--guard
        backend "加载评论串"
        (lambda ()
          (let* ((thread-chat-id (or (plist-get info :chat_id) chat-id))
                 (thread-chat (or (telega-chat-get thread-chat-id) chat))
                 (thread-id (plist-get info :message_thread_id)))
            (telega--getMessageThreadHistory
             thread-chat (list :chat_id thread-chat-id :id thread-id) 0 0 50
             (lambda (reply)
               (etaf-telega-backend-telega--guard
                backend "加载评论历史"
                (lambda ()
                  (funcall callback
                           (mapcar (lambda (m)
                                     (etaf-telega-backend-telega--project-message backend m))
                                   (append (plist-get reply :messages) nil))))))))))))))

(defun etaf-telega-backend-telega--project-topic (topic)
  "Project TDLib forum TOPIC into a plain plist."
  (let ((info (plist-get topic :info)))
    (list :id (plist-get info :forum_topic_id)
          :title (or (etaf-telega-backend--tl-str info :name 'no-properties) "话题")
          :unread (or (plist-get topic :unread_count) 0)
          :pinned (eq t (plist-get topic :is_pinned))
          :closed (eq t (plist-get info :is_closed)))))

(cl-defmethod etaf-telega-backend-topics ((backend etaf-telega-backend-telega)
                                          chat-id callback)
  "Load forum topics of CHAT-ID through Telega."
  (when-let* ((chat (telega-chat-get chat-id)))
    (telega-chat--forum-topics-fetch
     chat
     (lambda (reply)
       (etaf-telega-backend-telega--guard
        backend "加载话题"
        (lambda ()
          (funcall callback
                   (mapcar #'etaf-telega-backend-telega--project-topic
                           (append (plist-get reply :topics) nil)))))))))

(cl-defmethod etaf-telega-backend-topic-history
    ((backend etaf-telega-backend-telega) chat-id topic-id &key before limit callback)
  "Load messages in forum TOPIC-ID of CHAT-ID through Telega."
  (when-let* ((chat (telega-chat-get chat-id)))
    (telega--getForumTopicHistory
     chat (list :@type "forumTopic" :info (list :forum_topic_id topic-id))
     (or before 0) 0 (or limit 50)
     (lambda (reply)
       (etaf-telega-backend-telega--guard
        backend "加载话题消息"
        (lambda ()
          (when callback
            (funcall callback
                     (mapcar (lambda (m)
                               (etaf-telega-backend-telega--project-message backend m))
                             (append (plist-get reply :messages) nil))))))))))

(cl-defmethod etaf-telega-backend-scheduled ((backend etaf-telega-backend-telega)
                                             chat-id callback)
  "Load scheduled messages of CHAT-ID through Telega."
  (when-let* ((chat (telega-chat-get chat-id)))
    (telega--getChatScheduledMessages
     chat
     (lambda (reply)
       (etaf-telega-backend-telega--guard
        backend "定时消息"
        (lambda ()
          (let ((msgs (if (and (consp reply) (keywordp (car reply)))
                          (append (plist-get reply :messages) nil)
                        (append reply nil))))
            (funcall callback
                     (mapcar (lambda (m)
                               (etaf-telega-backend-telega--project-message backend m))
                             msgs)))))))))

(cl-defmethod etaf-telega-backend-saved-animations ((backend etaf-telega-backend-telega)
                                                    callback)
  "Load saved animations through Telega."
  (etaf-telega-backend-telega--guard
   backend "动图列表"
   (lambda ()
     (let* ((res (when (fboundp 'telega--getSavedAnimations)
                   (telega--getSavedAnimations)))
            (anims (if (and (consp res) (keywordp (car res)))
                       (append (plist-get res :animations) nil)
                     (append res nil))))
       (funcall callback
                (mapcar (lambda (anim)
                          (let ((aid (etaf-telega-backend--plist-path anim :animation :id)))
                            (list :id aid
                                  :label (or (plist-get anim :file_name) "GIF")
                                  :file-id aid
                                  :width (or (plist-get anim :width) 0)
                                  :height (or (plist-get anim :height) 0)
                                  :duration (or (plist-get anim :duration) 0))))
                        anims))))))

(cl-defmethod etaf-telega-backend-send-animation ((backend etaf-telega-backend-telega)
                                                  chat-id animation)
  "Send saved ANIMATION to CHAT-ID through Telega."
  (etaf-telega-backend-telega--guard
   backend "发送动图"
   (lambda ()
     (let ((chat (or (telega-chat-get chat-id) (error "没有选中的对话"))))
       (telega--sendMessage
        chat
        (list :@type "inputMessageAnimation"
              :animation (list :@type "inputFileId"
                               :id (plist-get animation :file-id))
              :duration (or (plist-get animation :duration) 0)
              :width (or (plist-get animation :width) 0)
              :height (or (plist-get animation :height) 0))
        nil nil :sync-p t))))
  (plist-get animation :id))

(cl-defmethod etaf-telega-backend-bot-commands ((backend etaf-telega-backend-telega)
                                                chat-id callback)
  "Load bot commands for CHAT-ID from Telega's full info."
  (let* ((chat (etaf-telega-backend--chat-get chat-id 'offline))
         (full (etaf-telega-backend--cached-full-info chat))
         (info (etaf-telega-backend--chat-info-locally chat))
         (ctype (etaf-telega-backend--plist-path chat :type :@type)))
    (cond
     (full
      (funcall callback (etaf-telega-backend--extract-bot-commands full)))
     ((and (equal ctype "chatTypePrivate")
           (equal (etaf-telega-backend--plist-path info :type :@type) "userTypeBot")
           (fboundp 'telega-server--call))
      (let ((uid (etaf-telega-backend--plist-path chat :type :user_id)))
        (telega-server--call
         (list :@type "getUserFullInfo" :user_id uid)
         (lambda (fetched)
           (etaf-telega-backend-telega--guard
            backend "机器人命令"
            (lambda ()
              (when-let* ((full-info (etaf-telega-backend--telega-var 'telega--full-info))
                          (tbl (cdr (assq 'user full-info)))
                          ((hash-table-p tbl)))
                (puthash uid fetched tbl))
              (funcall callback
                       (etaf-telega-backend--extract-bot-commands fetched))))))))
     (t (funcall callback nil)))))

(cl-defmethod etaf-telega-backend-saved-chat-id ((_backend etaf-telega-backend-telega))
  "Return the Saved Messages chat id through Telega."
  (when-let* ((chat (when (fboundp 'telega-chat-me)
                      (condition-case nil
                          (telega-chat-me t)
                        ((wrong-type-argument void-variable) nil)))))
    (plist-get chat :id)))

(cl-defmethod etaf-telega-backend-open-link ((backend etaf-telega-backend-telega)
                                             url callback)
  "Open Telegram link URL via Telega."
  (etaf-telega-backend-telega--guard
   backend "打开链接"
   (lambda ()
     (if (fboundp 'telega-tme-open)
         (progn
           (telega-tme-open url)
           (funcall callback (list :status (format "已打开：%s" url))))
       (funcall callback (list :status "当前环境未加载 telega-tme"))))))

(provide 'etaf-telega-backend-telega-ext)
;;; etaf-telega-backend-telega-ext.el ends here
