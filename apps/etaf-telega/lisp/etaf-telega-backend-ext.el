;;; etaf-telega-backend-ext.el --- Extended Telega/Fake backend capabilities -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Extended Telegram capability contract and rich TDLib projections for
;; `etaf-telega': chat folders, typing actions, read receipts, rich text
;; entities, polls, inline/reply keyboards, forum topics, comment threads,
;; scheduled messages, media-filtered search, public/global search, first-class
;; forward/delete/pin/link/translate/chat-action operations, bot commands,
;; saved animations and `t.me/' link handling.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-telega-backend)

(declare-function telega-chat-get "telega-chat" (chat-id &optional offline-p))
(declare-function telega-chat-title "telega-chat" (chat &optional fmt-type no-badges))
(declare-function telega-chat-me "telega-chat" (&optional can-create-p))
(declare-function telega-chat--info-locally "telega-chat" (chat))
(declare-function telega-chat-muted-p "telega-chat" (chat))
(declare-function telega-chat-match-p "telega-chat" (chat chat-temex &optional no-error))
(declare-function telega-chat-toggle-pin "telega-chat" (chat))
(declare-function telega-chat-toggle-muted "telega-chat" (chat &optional muted-for))
(declare-function telega-chat-toggle-archive "telega-chat" (chat))
(declare-function telega-chat-toggle-read "telega-chat" (chat))
(declare-function telega-chat-leave "telega-chat" (chat))
(declare-function telega-chat-delete "telega-chat" (chat))
(declare-function telega-user-get "telega-user" (user-id &optional locally-p))
(declare-function telega-msg-sender-title "telega-msg" (msg-sender &rest args))
(declare-function telega-msg-content-text "telega-msg" (msg &optional with-voice-note-p))
(declare-function telega-tl-str "telega-core" (obj &optional prop no-properties))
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
(declare-function telega--getCallbackQueryAnswer "telega-inline"
                  (msg payload &rest args))
(declare-function telega--getMessageThread "telega-tdlib"
                  (chat msg-id &optional callback))
(declare-function telega--getMessageThreadHistory "telega-tdlib"
                  (chat thread-msg from-msg-id offset &optional limit callback))
(declare-function telega-chat--forum-topics-fetch "telega-topic"
                  (chat &optional callback))
(declare-function telega--getForumTopicHistory "telega-tdlib"
                  (chat forum-topic from-msg-id offset &optional limit callback))
(declare-function telega--getChatScheduledMessages "telega-tdlib"
                  (chat &optional callback))
(declare-function telega--getSavedAnimations "telega-tdlib" ())
(declare-function telega--tl-get "telega-core" (obj &rest keys))
(declare-function telega-server--call "telega-server" (sexp &optional callback))
(defvar telega--actions)
(defvar telega--full-info)
(defvar telega--me-id)
(defvar telega-tdlib--folder-name-alist)

;;;; Extended capability generics

(cl-defgeneric etaf-telega-backend-load-chats (backend &optional limit)
  "Request additional chats from BACKEND up to LIMIT.")

(cl-defgeneric etaf-telega-backend-chat-action (backend chat-id op &optional value)
  "Run first-class chat operation OP on CHAT-ID through BACKEND.
OP is `toggle-pin', `toggle-muted', `toggle-archive', `toggle-read',
`typing', `leave' or `delete'.  VALUE carries optional arguments.")

(cl-defgeneric etaf-telega-backend-search-public-chats (backend query callback)
  "Search public chats matching QUERY; pass projections to CALLBACK.")

(cl-defgeneric etaf-telega-backend-search-global-messages (backend query callback)
  "Search messages matching QUERY across all chats.
CALLBACK receives plists with `:chat-id', `:chat-title' and `:message'.")

(cl-defgeneric etaf-telega-backend-search-messages-filtered
    (backend query filter callback)
  "Search the selected chat for QUERY constrained by FILTER.
FILTER is `all', `photo', `video', `file', `link', `voice', `audio'
or `pinned'.")

(cl-defgeneric etaf-telega-backend-pinned-messages (backend chat-id callback)
  "Report CHAT-ID's pinned messages (projections, newest first) to CALLBACK.")

(cl-defgeneric etaf-telega-backend-forward
    (backend from-chat-id message-ids to-chat-id &optional send-copy)
  "Forward MESSAGE-IDS from FROM-CHAT-ID to TO-CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-delete (backend chat-id message-ids &optional revoke)
  "Delete MESSAGE-IDS in CHAT-ID through BACKEND; REVOKE removes for everyone.")

(cl-defgeneric etaf-telega-backend-pin (backend chat-id message-id unpin-p &optional silent)
  "Pin or unpin MESSAGE-ID in CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-message-link (backend chat-id message-id callback)
  "Resolve MESSAGE-ID's shareable link in CHAT-ID and pass it to CALLBACK.")

(cl-defgeneric etaf-telega-backend-translate
    (backend chat-id message-id language callback)
  "Translate MESSAGE-ID in CHAT-ID to LANGUAGE and pass the text to CALLBACK.")

(cl-defgeneric etaf-telega-backend-vote-poll (backend chat-id message-id option-ids)
  "Submit OPTION-IDS (list of 0-based indices, or nil to retract) on a poll.")

(cl-defgeneric etaf-telega-backend-stop-poll (backend chat-id message-id)
  "Close the poll in MESSAGE-ID of CHAT-ID.")

(cl-defgeneric etaf-telega-backend-send-poll (backend chat-id question options &optional opts)
  "Send a poll with QUESTION and OPTIONS strings to CHAT-ID.
OPTS is a plist with `:anonymous' and `:multiple'.")

(cl-defgeneric etaf-telega-backend-callback-query
    (backend chat-id message-id data callback)
  "Send inline keyboard callback DATA for MESSAGE-ID.
CALLBACK receives the server answer string.")

(cl-defgeneric etaf-telega-backend-thread (backend chat-id message-id callback)
  "Load comment thread around MESSAGE-ID in CHAT-ID.
CALLBACK receives message projections.")

(cl-defgeneric etaf-telega-backend-topics (backend chat-id callback)
  "Load forum topics of CHAT-ID; CALLBACK receives topic plists.")

(cl-defgeneric etaf-telega-backend-topic-history
    (backend chat-id topic-id &key before limit callback)
  "Load messages in CHAT-ID's TOPIC-ID older than BEFORE.
CALLBACK receives message projections.")

(cl-defgeneric etaf-telega-backend-scheduled (backend chat-id callback)
  "Load scheduled messages of CHAT-ID; CALLBACK receives message projections.")

(cl-defgeneric etaf-telega-backend-saved-animations (backend callback)
  "Load saved animations/GIFs; CALLBACK receives animation plists.")

(cl-defgeneric etaf-telega-backend-send-animation (backend chat-id animation)
  "Send saved ANIMATION to CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-bot-commands (backend chat-id callback)
  "Load bot commands available in CHAT-ID.
CALLBACK receives `(:command :description)' plists.")

(cl-defgeneric etaf-telega-backend-saved-chat-id (backend)
  "Return the Saved Messages chat id for BACKEND, or nil.")

(cl-defgeneric etaf-telega-backend-open-link (backend url callback)
  "Resolve Telegram link URL (`t.me/...').
CALLBACK receives a `(:chat-id :message-id :status)' plist.")

;;;; Rich TDLib projection helpers

(defun etaf-telega-backend--utf16-to-char-map (text)
  "Map UTF-16 code-unit offsets to Emacs character offsets in TEXT."
  (let* ((len (length text))
         (units (list 0))
         (ci 0))
    (while (< ci len)
      (let ((ch (aref text ci)))
        (setq ci (1+ ci))
        (push ci units)
        (when (> ch #xFFFF)
          (push ci units))))
    (vconcat (nreverse units))))

(defun etaf-telega-backend--extract-entities (fmt-text)
  "Return normalized entity plists from TDLib FMT-TEXT."
  (let* ((text (and fmt-text (or (ignore-errors (telega-tl-str fmt-text :text 'no-properties))
                                 (plist-get fmt-text :text))))
         (raw (and fmt-text (plist-get fmt-text :entities))))
    (when (and (stringp text) raw (> (length raw) 0))
      (let* ((map (etaf-telega-backend--utf16-to-char-map text))
             (max-u (1- (length map)))
             result)
        (seq-doseq (ent raw)
          (let* ((uoff (max 0 (min max-u (or (plist-get ent :offset) 0))))
                 (uend (max uoff (min max-u (+ uoff (or (plist-get ent :length) 0)))))
                 (off (aref map uoff))
                 (len (- (aref map uend) off))
                 (tp (plist-get ent :type))
                 (kind (pcase (plist-get tp :@type)
                         ("textEntityTypeBold" 'bold)
                         ("textEntityTypeItalic" 'italic)
                         ("textEntityTypeUnderline" 'underline)
                         ("textEntityTypeStrikethrough" 'strikethrough)
                         ("textEntityTypeCode" 'code)
                         ("textEntityTypePre" 'pre)
                         ("textEntityTypePreCode" 'pre)
                         ("textEntityTypeSpoiler" 'spoiler)
                         ((or "textEntityTypeBlockQuote"
                              "textEntityTypeExpandableBlockQuote")
                          'blockquote)
                         ("textEntityTypeUrl" 'url)
                         ("textEntityTypeTextUrl" 'text-url)
                         ("textEntityTypeMention" 'mention)
                         ("textEntityTypeHashtag" 'hashtag)
                         ("textEntityTypeBotCommand" 'bot-command)
                         (_ nil))))
            (when (and kind (> len 0))
              (push (append (list :type kind :offset off :length len)
                            (when (eq kind 'text-url)
                              (list :url (plist-get tp :url)))
                            (when (and (eq kind 'pre) (plist-get tp :language))
                              (list :lang (plist-get tp :language))))
                    result))))
        (nreverse result)))))

(defun etaf-telega-backend--extract-poll (message)
  "Return poll projection plist for MESSAGE, or nil."
  (let* ((content (plist-get message :content))
         (poll (and (equal (plist-get content :@type) "messagePoll")
                    (plist-get content :poll))))
    (when poll
      (let* ((q (plist-get poll :question))
             (qtext (cond ((stringp q) q)
                          ((listp q) (or (ignore-errors (telega-tl-str q :text 'no-properties))
                                         (plist-get q :text) ""))
                          (t "")))
             (ptype (plist-get poll :type))
             (quiz (equal (plist-get ptype :@type) "pollTypeQuiz"))
             (multiple (eq t (plist-get ptype :allow_multiple_answers)))
             (idx 0)
             options)
        (seq-doseq (opt (plist-get poll :options))
          (let* ((ot (plist-get opt :text))
                 (otext (cond ((stringp ot) ot)
                              ((listp ot) (or (ignore-errors (telega-tl-str ot :text 'no-properties))
                                              (plist-get ot :text) ""))
                              (t ""))))
            (push (list :index idx
                        :text otext
                        :voters (or (plist-get opt :voter_count) 0)
                        :percent (or (plist-get opt :vote_percentage) 0)
                        :chosen (eq t (plist-get opt :is_chosen)))
                  options)
            (setq idx (1+ idx))))
        (list :id (plist-get poll :id)
              :question qtext
              :options (nreverse options)
              :total (or (plist-get poll :total_voter_count) 0)
              :closed (eq t (plist-get poll :is_closed))
              :anonymous (eq t (plist-get poll :is_anonymous))
              :multiple multiple
              :quiz quiz)))))

(defun etaf-telega-backend--extract-markup (message)
  "Return inline or reply keyboard markup plist for MESSAGE, or nil."
  (let ((rm (plist-get message :reply_markup)))
    (pcase (plist-get rm :@type)
      ("replyMarkupInlineKeyboard"
       (let (rows)
         (seq-doseq (row (plist-get rm :rows))
           (let (btns)
             (seq-doseq (btn row)
               (let* ((text (or (ignore-errors (telega-tl-str btn :text 'no-properties))
                                (plist-get btn :text) ""))
                      (bt (plist-get btn :type))
                      (btype (plist-get bt :@type)))
                 (push
                  (pcase btype
                    ("inlineKeyboardButtonTypeUrl"
                     (list :text text :kind 'url :url (plist-get bt :url)))
                    ("inlineKeyboardButtonTypeCallback"
                     (list :text text :kind 'callback :data (plist-get bt :data)))
                    ("inlineKeyboardButtonTypeSwitchInline"
                     (list :text text :kind 'switch :data (or (plist-get bt :query) "")))
                    ("inlineKeyboardButtonTypeWebApp"
                     (list :text text :kind 'url :url (plist-get bt :url)))
                    (_ (list :text text :kind 'callback :data "")))
                  btns)))
             (when btns (push (nreverse btns) rows))))
         (when rows (list :kind 'inline :rows (nreverse rows)))))
      ("replyMarkupShowKeyboard"
       (let (rows)
         (seq-doseq (row (plist-get rm :rows))
           (let (btns)
             (seq-doseq (btn row)
               (let ((text (or (ignore-errors (telega-tl-str btn :text 'no-properties))
                               (plist-get btn :text) "")))
                 (push (list :text text :kind 'text :data text) btns)))
             (when btns (push (nreverse btns) rows))))
         (when rows (list :kind 'reply :rows (nreverse rows))))))))

(defun etaf-telega-backend--extract-forward (message)
  "Return forward header plist (:from :date) for MESSAGE, or nil."
  (when-let* ((fi (plist-get message :forward_info)))
    (let* ((origin (plist-get fi :origin))
           (otype (plist-get origin :@type))
           (from
            (pcase otype
              ("messageOriginUser"
               (let ((u (ignore-errors (telega-user-get (plist-get origin :sender_user_id) 'locally))))
                 (or (and u (ignore-errors (telega-msg-sender-title u))) "用户")))
              ("messageOriginHiddenUser"
               (or (ignore-errors (telega-tl-str origin :sender_name 'no-properties))
                   (plist-get origin :sender_name) "隐藏用户"))
              ("messageOriginChat"
               (let ((c (ignore-errors (telega-chat-get (plist-get origin :sender_chat_id) 'offline))))
                 (or (and c (ignore-errors (telega-chat-title c))) "群组")))
              ("messageOriginChannel"
               (let ((c (ignore-errors (telega-chat-get (plist-get origin :chat_id) 'offline))))
                 (or (and c (ignore-errors (telega-chat-title c)))
                     (plist-get origin :author_signature) "频道")))
              (_ "转发消息")))
           (ts (plist-get fi :date)))
      (list :from from
            :date (if (and (numberp ts) (> ts 0))
                      (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time ts))
                    "")))))

(defun etaf-telega-backend--extract-extra-content (message)
  "Return extra content plist properties for special Telegram message kinds."
  (let* ((content (plist-get message :content))
         (ctype (plist-get content :@type)))
    (pcase ctype
      ("messageLocation"
       (let ((loc (plist-get content :location)))
         (list :location (list :lat (plist-get loc :latitude)
                               :lon (plist-get loc :longitude)))))
      ("messageVenue"
       (let* ((v (plist-get content :venue))
              (loc (plist-get v :location)))
         (list :location (list :lat (plist-get loc :latitude)
                               :lon (plist-get loc :longitude)
                               :title (or (plist-get v :title) "")
                               :address (or (plist-get v :address) "")))))
      ("messageContact"
       (let ((c (plist-get content :contact)))
         (list :contact (list :name (string-trim
                                     (concat (or (plist-get c :first_name) "") " "
                                             (or (plist-get c :last_name) "")))
                              :phone (or (plist-get c :phone_number) "")))))
      ("messageCall"
       (let ((dur (or (plist-get content :duration) 0))
             (vid (eq t (plist-get content :is_video)))
             (reason (pcase (plist-get (plist-get content :discard_reason) :@type)
                       ("callDiscardReasonMissed" "未接")
                       ("callDiscardReasonDeclined" "已拒绝")
                       ("callDiscardReasonDisconnected" "已断开")
                       (_ "已结束"))))
         (list :call (list :duration dur :video vid :reason reason))))
      ("messageDice"
       (list :dice (list :emoji (or (plist-get content :emoji) "🎲")
                         :value (or (plist-get content :value) 0))))
      ((pred (lambda (v)
               (and (stringp v)
                    (or (string-prefix-p "messageChat" v)
                        (string-prefix-p "messagePin" v)
                        (string-prefix-p "messageBasicGroup" v)
                        (string-prefix-p "messageSupergroup" v)
                        (string-prefix-p "messageForumTopic" v)
                        (string-prefix-p "messageVideoChat" v)
                        (string-prefix-p "messageContactRegistered" v)))))
       (list :service (pcase ctype
                        ("messagePinMessage" "置顶了一条消息")
                        ("messageChatJoinByLink" "通过邀请链接加入了群组")
                        ("messageChatJoinByRequest" "加入了群组")
                        ("messageChatAddMembers" "加入了群组")
                        ("messageChatDeleteMember" "离开了群组")
                        ("messageChatChangeTitle"
                         (format "将群名称改为「%s」" (or (plist-get content :title) "")))
                        ("messageChatChangePhoto" "更换了群头像")
                        ("messageChatDeletePhoto" "移除了群头像")
                        ("messageContactRegistered" "加入了 Telegram")
                        ("messageForumTopicCreated"
                         (format "创建了话题「%s」" (or (plist-get content :name) "")))
                        ("messageForumTopicClosed" "关闭了话题")
                        ("messageForumTopicReopened" "重新打开了话题")
                        ("messageVideoChatStarted" "开始了语音/视频聊天")
                        ("messageVideoChatEnded" "结束了语音/视频聊天")
                        (_ "系统消息"))))
      (_ nil))))

(defun etaf-telega-backend--action-text (action)
  "Return a concise Chinese label for TDLib chat ACTION."
  (pcase (plist-get action :@type)
    ("chatActionTyping" "正在输入…")
    ("chatActionRecordingVoiceNote" "正在录制语音…")
    ("chatActionUploadingVoiceNote" "正在发送语音…")
    ("chatActionRecordingVideo" "正在录制视频…")
    ("chatActionUploadingVideo" "正在发送视频…")
    ("chatActionRecordingVideoNote" "正在录制圆形视频…")
    ("chatActionUploadingPhoto" "正在发送图片…")
    ("chatActionUploadingDocument" "正在发送文件…")
    ("chatActionChoosingSticker" "正在选贴纸…")
    ("chatActionChoosingLocation" "正在选位置…")
    ("chatActionChoosingContact" "正在选联系人…")
    (_ nil)))

(defun etaf-telega-backend--chat-action-label (chat-id)
  "Return the active typing/chat action string for CHAT-ID, or nil."
  (when (and (boundp 'telega--actions) (hash-table-p telega--actions))
    (let (labels)
      (maphash
       (lambda (key entries)
         (when (equal (car-safe key) chat-id)
           (dolist (entry entries)
             (when-let* ((act (cdr entry))
                         (txt (etaf-telega-backend--action-text act)))
               (let* ((sender-id (car entry))
                      (uid (and (equal (plist-get sender-id :@type) "messageSenderUser")
                                (plist-get sender-id :user_id)))
                      (u (and uid (ignore-errors (telega-user-get uid 'locally))))
                      (raw-name (and u (ignore-errors (telega-msg-sender-title u))))
                      (name (and (stringp raw-name) (substring-no-properties raw-name))))
                 (push (if (and name (not (string-empty-p name)))
                           (format "%s %s" name txt)
                         txt)
                       labels))))))
       telega--actions)
      (when labels
        (car (nreverse labels))))))

(defun etaf-telega-backend--folders-list ()
  "Return user's Telegram chat folders from Telega as (:id :title) plists."
  (when (boundp 'telega-tdlib--folder-name-alist)
    (cl-loop for (name . info) in telega-tdlib--folder-name-alist
             when (and (stringp name) (not (string-empty-p name)))
             collect (list :id (or (plist-get info :id) name)
                           :title name))))

(defun etaf-telega-backend--cached-full-info (chat)
  "Return Telega's cached full-info plist for CHAT without network I/O."
  (when (and chat (boundp 'telega--full-info))
    (let* ((type-obj (plist-get chat :type))
           (ctype (plist-get type-obj :@type)))
      (pcase ctype
        ("chatTypePrivate"
         (let ((tbl (cdr (assq 'user telega--full-info))))
           (and (hash-table-p tbl)
                (gethash (plist-get type-obj :user_id) tbl))))
        ("chatTypeSupergroup"
         (let ((tbl (cdr (assq 'supergroup telega--full-info))))
           (and (hash-table-p tbl)
                (gethash (plist-get type-obj :supergroup_id) tbl))))
        ("chatTypeBasicGroup"
         (let ((tbl (cdr (assq 'basicGroup telega--full-info))))
           (and (hash-table-p tbl)
                (gethash (plist-get type-obj :basic_group_id) tbl))))))))

(defun etaf-telega-backend--extract-bot-commands (full)
  "Extract `(:command :description)' plists from FULL info plist."
  (let* ((bot-info (and full (plist-get full :bot_info)))
         (raw (or (and bot-info (plist-get bot-info :commands))
                  (and full (plist-get full :bot_commands))))
         result)
    (seq-doseq (entry raw)
      (if (plist-get entry :commands)
          (seq-doseq (cmd (plist-get entry :commands))
            (push (list :command (or (plist-get cmd :command) "")
                        :description (or (plist-get cmd :description) ""))
                  result))
        (when (plist-get entry :command)
          (push (list :command (plist-get entry :command)
                      :description (or (plist-get entry :description) ""))
                result))))
    (nreverse result)))

(defun etaf-telega-backend--chat-extra-fields (chat)
  "Return extra profile metadata plist for Telega CHAT."
  (let* ((info (ignore-errors (telega-chat--info-locally chat)))
         (ctype (plist-get (plist-get chat :type) :@type))
         (full (etaf-telega-backend--cached-full-info chat))
         (bio (or (and full (plist-get full :description))
                  (and full (plist-get (plist-get full :bio) :text))))
         (desc (cond ((stringp bio) (substring-no-properties bio))
                     ((listp bio) (or (ignore-errors (telega-tl-str bio :text 'no-properties))
                                      (let ((txt (plist-get bio :text)))
                                        (and (stringp txt) (substring-no-properties txt)))
                                      ""))
                     (t "")))
         (is-saved (and (boundp 'telega--me-id)
                        (equal (plist-get chat :id) telega--me-id))))
    (list :description desc
          :verified (eq t (plist-get info :is_verified))
          :is-bot (equal (plist-get (plist-get info :type) :@type) "userTypeBot")
          :is-forum (eq t (plist-get info :is_forum))
          :is-secret (equal ctype "chatTypeSecret")
          :is-saved is-saved
          :phone (and info (plist-get info :phone_number)))))

;;;; Extended Telega update hooks

(defun etaf-telega-backend--on-chat-action (event)
  "Propagate live chat action EVENT to viewing backends."
  (let* ((chat-id (plist-get event :chat_id))
         (label (etaf-telega-backend--chat-action-label chat-id)))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when-let* ((cb (plist-get (etaf-telega-backend-telega-callbacks backend) :actions)))
        (funcall cb (list :chat-id chat-id :label label))))
    (etaf-telega-backend-telega--schedule-chats)))

(defun etaf-telega-backend--on-chat-folders (_event)
  "Propagate chat folder updates to live backends."
  (let ((folders (etaf-telega-backend--folders-list)))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when-let* ((cb (plist-get (etaf-telega-backend-telega-callbacks backend) :folders)))
        (funcall cb folders)))))

(defun etaf-telega-backend--on-read-outbox (event)
  "Propagate outbox read-receipt EVENT to live backends."
  (let ((chat-id (plist-get event :chat_id))
        (last-id (or (plist-get event :last_read_outbox_message_id) 0)))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when-let* ((cb (plist-get (etaf-telega-backend-telega-callbacks backend) :outbox-read)))
        (funcall cb (list :chat-id chat-id :up-to-id last-id))))))

(defun etaf-telega-backend--on-message-pinned (event)
  "Refresh pinned messages when a message is pinned/unpinned in open chat."
  (let ((chat-id (plist-get event :chat_id)))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when (equal (etaf-telega-backend-telega-chat-id backend) chat-id)
        (when-let* ((cb (plist-get (etaf-telega-backend-telega-callbacks backend) :pinned)))
          (etaf-telega-backend-pinned-messages backend chat-id cb))))))

;;;; Fake backend implementations

(cl-defmethod etaf-telega-backend-load-chats ((backend etaf-telega-backend-fake)
                                              &optional _limit)
  "Report BACKEND's chats again."
  (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :chats)))
    (funcall cb (copy-tree (etaf-telega-backend-fake-chats backend)))))

(cl-defmethod etaf-telega-backend-chat-action ((backend etaf-telega-backend-fake)
                                               chat-id op &optional value)
  "Apply chat operation OP to CHAT-ID in BACKEND and report updated chats."
  (push (list op chat-id value) (etaf-telega-backend-fake-chat-ops backend))
  (unless (eq op 'typing)
    (setf (etaf-telega-backend-fake-chats backend)
          (cl-mapcan
           (lambda (chat)
             (if (not (equal (plist-get chat :id) chat-id))
                 (list chat)
               (let ((copy (copy-tree chat)))
                 (pcase op
                   ('toggle-pin (plist-put copy :pinned (not (plist-get copy :pinned))) (list copy))
                   ('toggle-muted (plist-put copy :muted (not (plist-get copy :muted))) (list copy))
                   ('toggle-archive (plist-put copy :archived (not (plist-get copy :archived))) (list copy))
                   ('toggle-read
                    (if (> (or (plist-get copy :unread) 0) 0)
                        (progn (plist-put copy :unread 0) (plist-put copy :marked-unread nil))
                      (progn (plist-put copy :unread 1) (plist-put copy :marked-unread t)))
                    (list copy))
                   ((or 'leave 'delete) nil)
                   (_ (list copy))))))
           (etaf-telega-backend-fake-chats backend)))
    (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :chats)))
      (funcall cb (copy-tree (etaf-telega-backend-fake-chats backend)))))
  op)

(cl-defmethod etaf-telega-backend-search-public-chats ((backend etaf-telega-backend-fake)
                                                       query callback)
  "Search BACKEND's public chats matching QUERY."
  (let ((needle (downcase (string-trim (or query "")))))
    (funcall callback
             (copy-tree
              (cl-remove-if-not
               (lambda (chat)
                 (or (string-empty-p needle)
                     (string-search needle (downcase (or (plist-get chat :title) "")))
                     (string-search needle (downcase (or (plist-get chat :username) "")))))
               (etaf-telega-backend-fake-pub-chats backend))))))

(cl-defmethod etaf-telega-backend-search-global-messages ((backend etaf-telega-backend-fake)
                                                          query callback)
  "Search messages across all histories in BACKEND matching QUERY."
  (let ((needle (downcase (string-trim (or query ""))))
        (chats (append (etaf-telega-backend-fake-chats backend)
                       (etaf-telega-backend-fake-dormant backend)))
        results)
    (unless (string-empty-p needle)
      (maphash
       (lambda (cid msgs)
         (let* ((chat (cl-find cid chats :key (lambda (c) (plist-get c :id)) :test #'equal))
                (title (or (and chat (plist-get chat :title)) (format "%s" cid))))
           (dolist (msg msgs)
             (when (string-search needle (downcase (or (plist-get msg :text) "")))
               (push (list :chat-id cid :chat-title title :message (copy-tree msg))
                     results)))))
       (etaf-telega-backend-fake-histories backend)))
    (funcall callback (nreverse results))))

(cl-defmethod etaf-telega-backend-search-messages-filtered
    ((backend etaf-telega-backend-fake) query filter callback)
  "Search BACKEND's selected chat matching QUERY and media FILTER."
  (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
         (needle (downcase (string-trim (or query ""))))
         (messages (gethash chat-id (etaf-telega-backend-fake-histories backend))))
    (funcall
     callback
     (copy-tree
      (cl-remove-if-not
       (lambda (msg)
         (and (pcase filter
                ((or 'nil 'all) t)
                ('photo (eq (plist-get msg :kind) 'photo))
                ('video (memq (plist-get msg :kind) '(video video-note animation)))
                ('file (eq (plist-get msg :kind) 'file))
                ('link (and (plist-get msg :link) t))
                ('voice (eq (plist-get msg :kind) 'voice))
                ('audio (eq (plist-get msg :kind) 'audio))
                ('pinned (plist-get msg :pinned))
                (_ t))
              (or (string-empty-p needle)
                  (string-search needle (downcase (or (plist-get msg :text) "")))
                  (string-search needle (downcase (or (plist-get msg :sender) ""))))))
       messages)))))

(cl-defmethod etaf-telega-backend-pinned-messages ((backend etaf-telega-backend-fake)
                                                   chat-id callback)
  "Return pinned message projections in CHAT-ID from BACKEND."
  (let* ((chat (cl-find chat-id (append (etaf-telega-backend-fake-chats backend)
                                        (etaf-telega-backend-fake-dormant backend))
                        :key (lambda (c) (plist-get c :id)) :test #'equal))
         (pinned-id (plist-get chat :pinned-id))
         (history (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (pinned (cl-remove-if-not
                  (lambda (m)
                    (or (plist-get m :pinned)
                        (and pinned-id (equal (plist-get m :id) pinned-id))))
                  history)))
    (funcall callback (copy-tree pinned))))

(cl-defmethod etaf-telega-backend-forward
    ((backend etaf-telega-backend-fake) from-chat-id message-ids to-chat-id &optional send-copy)
  "Forward MESSAGE-IDS from FROM-CHAT-ID to TO-CHAT-ID in BACKEND."
  (push (list :from from-chat-id :ids message-ids :to to-chat-id :copy send-copy)
        (etaf-telega-backend-fake-forwards backend))
  (let* ((src (gethash from-chat-id (etaf-telega-backend-fake-histories backend)))
         (dst (gethash to-chat-id (etaf-telega-backend-fake-histories backend)))
         (base (max (or (etaf-telega-backend-fake-next-sent-id backend) 0)
                    (or (cl-loop for m in dst maximize (or (plist-get m :id) 0)) 0))))
    (dolist (mid message-ids)
      (when-let* ((orig (cl-find mid src :key (lambda (m) (plist-get m :id)) :test #'equal)))
        (setq base (1+ base))
        (let ((copy (copy-tree orig)))
          (setf (plist-get copy :id) base
                (plist-get copy :outgoing) t
                (plist-get copy :sender) "我")
          (unless send-copy
            (setq copy (plist-put copy :forward
                                  (list :from (or (plist-get orig :sender) "?")
                                        :date (or (plist-get orig :date) "")))))
          (push copy dst)
          (when (equal (etaf-telega-backend-fake-chat-id backend) to-chat-id)
            (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :message)))
              (funcall cb (copy-tree copy)))))))
    (setf (etaf-telega-backend-fake-next-sent-id backend) base)
    (puthash to-chat-id dst (etaf-telega-backend-fake-histories backend)))
  message-ids)

(cl-defmethod etaf-telega-backend-delete ((backend etaf-telega-backend-fake)
                                          chat-id message-ids &optional revoke)
  "Delete MESSAGE-IDS from CHAT-ID in BACKEND."
  (push (list :chat chat-id :ids message-ids :revoke revoke)
        (etaf-telega-backend-fake-deletes backend))
  (dolist (id message-ids)
    (puthash chat-id
             (cl-remove id (gethash chat-id (etaf-telega-backend-fake-histories backend))
                        :key (lambda (m) (plist-get m :id)) :test #'equal)
             (etaf-telega-backend-fake-histories backend))
    (when (equal (etaf-telega-backend-fake-chat-id backend) chat-id)
      (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :deleted)))
        (funcall cb id))))
  message-ids)

(cl-defmethod etaf-telega-backend-pin ((backend etaf-telega-backend-fake)
                                       chat-id message-id unpin-p &optional _silent)
  "Pin or unpin MESSAGE-ID in CHAT-ID in BACKEND."
  (let ((history (gethash chat-id (etaf-telega-backend-fake-histories backend))))
    (puthash chat-id
             (mapcar (lambda (m)
                       (if (equal (plist-get m :id) message-id)
                           (let ((copy (copy-tree m)))
                             (setq copy (plist-put copy :pinned (not unpin-p)))
                             (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend)
                                                        :updated)))
                               (funcall cb (copy-tree copy)))
                             copy)
                         m))
                     history)
             (etaf-telega-backend-fake-histories backend)))
  (setf (etaf-telega-backend-fake-chats backend)
        (mapcar (lambda (c)
                  (if (equal (plist-get c :id) chat-id)
                      (plist-put (copy-tree c) :pinned-id (unless unpin-p message-id))
                    c))
                (etaf-telega-backend-fake-chats backend)))
  (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :pinned)))
    (etaf-telega-backend-pinned-messages backend chat-id cb))
  message-id)

(cl-defmethod etaf-telega-backend-message-link ((backend etaf-telega-backend-fake)
                                                chat-id message-id callback)
  "Return a deterministic `t.me/...' link for MESSAGE-ID."
  (let* ((chat (cl-find chat-id (append (etaf-telega-backend-fake-chats backend)
                                        (etaf-telega-backend-fake-dormant backend))
                        :key (lambda (c) (plist-get c :id)) :test #'equal))
         (uname (and chat (plist-get chat :username))))
    (funcall callback
             (if (and (stringp uname) (not (string-empty-p uname)))
                 (format "https://t.me/%s/%s" uname message-id)
               (format "https://t.me/c/%s/%s" (abs chat-id) message-id)))))

(cl-defmethod etaf-telega-backend-translate ((backend etaf-telega-backend-fake)
                                             _chat-id message-id language callback)
  "Return a deterministic translated string for MESSAGE-ID."
  (let* ((msg (etaf-telega-backend-fake-message backend message-id))
         (text (or (plist-get msg :text) "")))
    (funcall callback (format "[%s] %s" language text))))

(cl-defmethod etaf-telega-backend-vote-poll ((backend etaf-telega-backend-fake)
                                             chat-id message-id option-ids)
  "Apply poll vote OPTION-IDS to MESSAGE-ID in BACKEND."
  (push (list chat-id message-id option-ids) (etaf-telega-backend-fake-poll-votes backend))
  (when-let* ((msg (etaf-telega-backend-fake-message backend message-id))
              (poll (copy-tree (plist-get msg :poll))))
    (let* ((opts (plist-get poll :options))
           (new-opts
            (cl-loop for opt in opts
                     for pos from 0
                     collect
                     (let* ((idx (or (plist-get opt :index) pos))
                            (was (plist-get opt :chosen))
                            (now (and (memq idx option-ids) t))
                            (base (or (plist-get opt :voters) (plist-get opt :votes) 0))
                            (voters (+ base
                                       (cond ((and now (not was)) 1)
                                             ((and was (not now)) -1)
                                             (t 0)))))
                       (list :index idx :text (plist-get opt :text)
                             :voters (max 0 voters) :chosen now :percent 0))))
           (total (cl-loop for o in new-opts sum (plist-get o :voters)))
           (final-opts
            (mapcar (lambda (o)
                      (plist-put o :percent
                                 (if (> total 0)
                                     (round (* 100.0 (/ (float (plist-get o :voters)) total)))
                                   0)))
                    new-opts))
           (updated (copy-tree msg)))
      (plist-put poll :options final-opts)
      (plist-put poll :total total)
      (plist-put updated :poll poll)
      (etaf-telega-backend-fake-update backend updated)))
  option-ids)

(cl-defmethod etaf-telega-backend-stop-poll ((backend etaf-telega-backend-fake)
                                             _chat-id message-id)
  "Mark poll MESSAGE-ID closed in BACKEND."
  (when-let* ((msg (etaf-telega-backend-fake-message backend message-id))
              (poll (copy-tree (plist-get msg :poll))))
    (let ((updated (copy-tree msg)))
      (plist-put poll :closed t)
      (plist-put updated :poll poll)
      (etaf-telega-backend-fake-update backend updated)))
  message-id)

(cl-defmethod etaf-telega-backend-send-poll ((backend etaf-telega-backend-fake)
                                             chat-id question options &optional opts)
  "Append a new poll message to CHAT-ID in BACKEND."
  (let* ((history (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (base (max (or (etaf-telega-backend-fake-next-sent-id backend) 0)
                    (or (cl-loop for m in history maximize (or (plist-get m :id) 0)) 0)))
         (id (1+ base))
         (poll-opts (cl-loop for text in options for i from 0
                             collect (list :index i :text text :voters 0
                                           :percent 0 :chosen nil)))
         (msg (list :id id :outgoing t :sender "我"
                    :time (format-time-string "%H:%M")
                    :date (format-time-string "%Y-%m-%d")
                    :kind 'poll :text ""
                    :poll (list :id id :question question :options poll-opts
                                :total 0 :closed nil
                                :anonymous (if (plist-member opts :anonymous)
                                               (plist-get opts :anonymous)
                                             t)
                                :multiple (and (plist-get opts :multiple) t)
                                :quiz nil))))
    (setf (etaf-telega-backend-fake-next-sent-id backend) id)
    (puthash chat-id (cons msg history) (etaf-telega-backend-fake-histories backend))
    (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :sent)))
      (funcall cb (copy-tree msg)))
    id))

(cl-defmethod etaf-telega-backend-callback-query
    ((backend etaf-telega-backend-fake) chat-id message-id data callback)
  "Record callback query DATA in BACKEND and report a confirmation string."
  (push (list chat-id message-id data) (etaf-telega-backend-fake-cb-queries backend))
  (when callback
    (funcall callback (format "已触发：%s" data)))
  data)

(cl-defmethod etaf-telega-backend-thread ((backend etaf-telega-backend-fake)
                                          chat-id message-id callback)
  "Return thread messages for (CHAT-ID . MESSAGE-ID) from BACKEND."
  (let ((msgs (or (gethash (cons chat-id message-id)
                           (etaf-telega-backend-fake-threads backend))
                  (gethash message-id (etaf-telega-backend-fake-threads backend)))))
    (funcall callback (copy-tree msgs))))

(cl-defmethod etaf-telega-backend-topics ((backend etaf-telega-backend-fake)
                                          chat-id callback)
  "Return forum topics for CHAT-ID from BACKEND."
  (funcall callback (copy-tree (gethash chat-id (etaf-telega-backend-fake-topics backend)))))

(cl-defmethod etaf-telega-backend-topic-history
    ((backend etaf-telega-backend-fake) chat-id topic-id &key before limit callback)
  "Return history of CHAT-ID filtered to TOPIC-ID."
  (ignore before limit)
  (let* ((all (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (matched (cl-remove-if-not
                   (lambda (m) (equal (plist-get m :topic-id) topic-id))
                   all)))
    (when callback (funcall callback (copy-tree matched)))))

(cl-defmethod etaf-telega-backend-scheduled ((backend etaf-telega-backend-fake)
                                             chat-id callback)
  "Return scheduled messages for CHAT-ID from BACKEND."
  (funcall callback (copy-tree (gethash chat-id (etaf-telega-backend-fake-scheduled backend)))))

(cl-defmethod etaf-telega-backend-saved-animations ((backend etaf-telega-backend-fake)
                                                    callback)
  "Return saved animations from BACKEND."
  (funcall callback (copy-tree (etaf-telega-backend-fake-animations backend))))

(cl-defmethod etaf-telega-backend-send-animation ((backend etaf-telega-backend-fake)
                                                  _chat-id animation)
  "Record animation send in BACKEND."
  (push (list :kind 'animation :path (plist-get animation :id))
        (etaf-telega-backend-fake-files backend))
  (plist-get animation :id))

(cl-defmethod etaf-telega-backend-bot-commands ((backend etaf-telega-backend-fake)
                                                chat-id callback)
  "Return seeded bot commands for CHAT-ID from BACKEND."
  (let ((cmds (etaf-telega-backend-fake-bot-cmds backend)))
    (funcall callback
             (copy-tree (if (hash-table-p cmds)
                            (gethash chat-id cmds)
                          cmds)))))

(cl-defmethod etaf-telega-backend-saved-chat-id ((backend etaf-telega-backend-fake))
  "Return Saved Messages chat id from BACKEND's chats."
  (when-let* ((saved (cl-find-if (lambda (c) (plist-get c :is-saved))
                                 (etaf-telega-backend-fake-chats backend))))
    (plist-get saved :id)))

(cl-defmethod etaf-telega-backend-open-link ((backend etaf-telega-backend-fake)
                                             url callback)
  "Resolve `t.me/<username>' or `t.me/c/<id>/<msg>' in BACKEND."
  (let ((chats (append (etaf-telega-backend-fake-chats backend)
                       (etaf-telega-backend-fake-dormant backend)
                       (etaf-telega-backend-fake-pub-chats backend))))
    (cond
     ((string-match "t\\.me/c/\\([0-9]+\\)/\\([0-9]+\\)" url)
      (let ((cid (string-to-number (match-string 1 url)))
            (mid (string-to-number (match-string 2 url))))
        (funcall callback (list :chat-id cid :message-id mid))))
     ((string-match "t\\.me/\\([[:alnum:]_]+\\)\\(?:/\\([0-9]+\\)\\)?" url)
      (let* ((uname (downcase (match-string 1 url)))
             (mid (and (match-string 2 url) (string-to-number (match-string 2 url))))
             (chat (cl-find-if (lambda (c)
                                 (equal uname (downcase (or (plist-get c :username) ""))))
                               chats)))
        (funcall callback (if chat
                              (list :chat-id (plist-get chat :id) :message-id mid)
                            (list :status (format "未找到链接目标：%s" url))))))
     (t (funcall callback (list :status (format "无法解析链接：%s" url)))))))

(defun etaf-telega-backend-fake-trigger-action (backend chat-id label)
  "Simulate live chat action LABEL on CHAT-ID in BACKEND."
  (setf (etaf-telega-backend-fake-chats backend)
        (mapcar (lambda (c)
                  (if (equal (plist-get c :id) chat-id)
                      (plist-put (copy-tree c) :action label)
                    c))
                (etaf-telega-backend-fake-chats backend)))
  (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :actions)))
    (funcall cb (list :chat-id chat-id :label label)))
  (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :chats)))
    (funcall cb (copy-tree (etaf-telega-backend-fake-chats backend)))))

(defun etaf-telega-backend-fake-mark-outbox-read (backend chat-id up-to-id)
  "Simulate recipient reading outgoing messages up to UP-TO-ID in CHAT-ID."
  (when-let* ((cb (plist-get (etaf-telega-backend-fake-callbacks backend) :outbox-read)))
    (funcall cb (list :chat-id chat-id :up-to-id up-to-id))))

;;;; Telega backend implementations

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
          (let ((msgs (append (plist-get reply :messages) nil)))
            (funcall
             callback
             (mapcar
              (lambda (msg)
                (let* ((cid (plist-get msg :chat_id))
                       (chat (ignore-errors (telega-chat-get cid 'offline)))
                       (raw-title (and chat (ignore-errors (telega-chat-title chat nil t))))
                       (title (or (and (stringp raw-title)
                                       (substring-no-properties raw-title))
                                  (format "%s" cid))))
                  (list :chat-id cid
                        :chat-title title
                        :message (etaf-telega-backend-telega--project-message backend msg))))
              msgs)))))))))

(defun etaf-telega-backend--tdlib-msg-filter (filter)
  "Return TDLib SearchMessagesFilter object for FILTER symbol."
  (list :@type
        (pcase filter
          ('photo "searchMessagesFilterPhoto")
          ('video "searchMessagesFilterVideo")
          ('file "searchMessagesFilterDocument")
          ('link "searchMessagesFilterUrl")
          ('voice "searchMessagesFilterVoiceNote")
          ('audio "searchMessagesFilterAudio")
          ('pinned "searchMessagesFilterPinned")
          (_ "searchMessagesFilterEmpty"))))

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
            (link (ignore-errors (telega--getMessageLink msg))))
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
                  (let ((txt (or (ignore-errors (telega-tl-str res :text 'no-properties))
                                 (let ((raw-txt (plist-get res :text)))
                                   (and (stringp raw-txt) (substring-no-properties raw-txt))))))
                    (funcall callback
                             (and (stringp txt) (not (string-empty-p txt)) txt))))))))
       (if (fboundp 'telega--translateMessageText)
           (telega--translateMessageText raw language :callback deliver)
         (let ((plain (or (ignore-errors (telega-msg-content-text raw)) "")))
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
  (let ((chat (telega-chat-get chat-id)))
    (when chat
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
                                     (append (plist-get reply :messages) nil)))))))))))))))

(cl-defmethod etaf-telega-backend-topics ((backend etaf-telega-backend-telega)
                                          chat-id callback)
  "Load forum topics of CHAT-ID through Telega."
  (let ((chat (telega-chat-get chat-id)))
    (when chat
      (telega-chat--forum-topics-fetch
       chat
       (lambda (reply)
         (etaf-telega-backend-telega--guard
          backend "加载话题"
          (lambda ()
            (funcall
             callback
             (mapcar
              (lambda (topic)
                (let ((info (plist-get topic :info)))
                  (list :id (plist-get info :forum_topic_id)
                        :title (or (ignore-errors (telega-tl-str info :name 'no-properties))
                                   (plist-get info :name) "话题")
                        :unread (or (plist-get topic :unread_count) 0)
                        :pinned (eq t (plist-get topic :is_pinned))
                        :closed (eq t (plist-get info :is_closed)))))
              (append (plist-get reply :topics) nil))))))))))

(cl-defmethod etaf-telega-backend-topic-history
    ((backend etaf-telega-backend-telega) chat-id topic-id &key before limit callback)
  "Load messages in forum TOPIC-ID of CHAT-ID through Telega."
  (let ((chat (telega-chat-get chat-id)))
    (when chat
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
                               (append (plist-get reply :messages) nil)))))))))))

(cl-defmethod etaf-telega-backend-scheduled ((backend etaf-telega-backend-telega)
                                             chat-id callback)
  "Load scheduled messages of CHAT-ID through Telega."
  (let ((chat (telega-chat-get chat-id)))
    (when chat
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
                               msgs))))))))))

(cl-defmethod etaf-telega-backend-saved-animations ((backend etaf-telega-backend-telega)
                                                    callback)
  "Load saved animations through Telega."
  (etaf-telega-backend-telega--guard
   backend "动图列表"
   (lambda ()
     (let* ((res (ignore-errors (telega--getSavedAnimations)))
            (anims (if (and (consp res) (keywordp (car res)))
                       (append (plist-get res :animations) nil)
                     (append res nil))))
       (funcall callback
                (mapcar (lambda (anim)
                          (list :id (ignore-errors (telega--tl-get anim :animation :id))
                                :label (or (plist-get anim :file_name) "GIF")
                                :file-id (ignore-errors (telega--tl-get anim :animation :id))
                                :width (or (plist-get anim :width) 0)
                                :height (or (plist-get anim :height) 0)
                                :duration (or (plist-get anim :duration) 0)))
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
  (let* ((chat (ignore-errors (telega-chat-get chat-id 'offline)))
         (full (etaf-telega-backend--cached-full-info chat))
         (info (and chat (ignore-errors (telega-chat--info-locally chat))))
         (ctype (and chat (plist-get (plist-get chat :type) :@type))))
    (cond
     (full
      (funcall callback (etaf-telega-backend--extract-bot-commands full)))
     ((and (equal ctype "chatTypePrivate")
           (equal (plist-get (plist-get info :type) :@type) "userTypeBot")
           (fboundp 'telega-server--call))
      (let ((uid (plist-get (plist-get chat :type) :user_id)))
        (telega-server--call
         (list :@type "getUserFullInfo" :user_id uid)
         (lambda (fetched)
           (etaf-telega-backend-telega--guard
            backend "机器人命令"
            (lambda ()
              (when (and (boundp 'telega--full-info)
                         (hash-table-p (cdr (assq 'user telega--full-info))))
                (puthash uid fetched (cdr (assq 'user telega--full-info))))
              (funcall callback
                       (etaf-telega-backend--extract-bot-commands fetched))))))))
     (t (funcall callback nil)))))

(cl-defmethod etaf-telega-backend-saved-chat-id ((_backend etaf-telega-backend-telega))
  "Return the Saved Messages chat id through Telega."
  (when-let* ((chat (ignore-errors (telega-chat-me t))))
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

(provide 'etaf-telega-backend-ext)
;;; etaf-telega-backend-ext.el ends here
