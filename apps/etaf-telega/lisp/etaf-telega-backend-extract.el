;;; etaf-telega-backend-extract.el --- Pure TDLib projection extractors -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure TDLib projection helpers shared by the live Telega backend: rich text
;; entities, polls, inline/reply keyboards, forward headers, special content
;; kinds, chat metadata, reactions, media geometry and input content builders.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-telega-backend-proto)

(declare-function telega-msg-sender "telega-msg" (tl-obj))
(declare-function telega-sticker-emoji "telega-sticker" (sticker &optional no-props))

(defconst etaf-telega-backend-telega--custom-reaction-prefix "custom:"
  "Prefix of the reaction key naming a custom emoji by its TDLib id.")

;;;; Pure text & entity extraction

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

(defun etaf-telega-backend--entity-kind (tp)
  "Return normalized entity kind symbol for TDLib entity type TP, or nil."
  (pcase (plist-get tp :@type)
    ("textEntityTypeBold" 'bold)
    ("textEntityTypeItalic" 'italic)
    ("textEntityTypeUnderline" 'underline)
    ("textEntityTypeStrikethrough" 'strikethrough)
    ("textEntityTypeCode" 'code)
    ("textEntityTypePre" 'pre)
    ("textEntityTypePreCode" 'pre)
    ("textEntityTypeSpoiler" 'spoiler)
    ((or "textEntityTypeBlockQuote" "textEntityTypeExpandableBlockQuote")
     'blockquote)
    ("textEntityTypeUrl" 'url)
    ("textEntityTypeTextUrl" 'text-url)
    ("textEntityTypeMention" 'mention)
    ("textEntityTypeHashtag" 'hashtag)
    ("textEntityTypeBotCommand" 'bot-command)
    (_ nil)))

(defun etaf-telega-backend--extract-entities (fmt-text)
  "Return normalized entity plists from TDLib FMT-TEXT."
  (let* ((text (etaf-telega-backend--tl-str fmt-text :text 'no-properties))
         (raw (and (listp fmt-text) (plist-get fmt-text :entities))))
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
                 (kind (etaf-telega-backend--entity-kind tp)))
            (when (and kind (> len 0))
              (push (append (list :type kind :offset off :length len)
                            (when (eq kind 'text-url)
                              (list :url (plist-get tp :url)))
                            (when (and (eq kind 'pre) (plist-get tp :language))
                              (list :lang (plist-get tp :language))))
                    result))))
        (nreverse result)))))

;;;; Polls, keyboards & forward headers

(defun etaf-telega-backend--formatted-text (value)
  "Extract plain string from TDLib formattedText or plain string VALUE."
  (cond
   ((stringp value) (substring-no-properties value))
   ((listp value) (or (etaf-telega-backend--tl-str value :text 'no-properties) ""))
   (t "")))

(defun etaf-telega-backend--extract-poll (message)
  "Return poll projection plist for MESSAGE, or nil."
  (let* ((content (plist-get message :content))
         (poll (and (equal (plist-get content :@type) "messagePoll")
                    (plist-get content :poll))))
    (when poll
      (let* ((qtext (etaf-telega-backend--formatted-text (plist-get poll :question)))
             (ptype (plist-get poll :type))
             (quiz (equal (plist-get ptype :@type) "pollTypeQuiz"))
             (multiple (eq t (plist-get ptype :allow_multiple_answers)))
             (idx 0)
             options)
        (seq-doseq (opt (plist-get poll :options))
          (push (list :index idx
                      :text (etaf-telega-backend--formatted-text (plist-get opt :text))
                      :voters (or (plist-get opt :voter_count) 0)
                      :percent (or (plist-get opt :vote_percentage) 0)
                      :chosen (eq t (plist-get opt :is_chosen)))
                options)
          (setq idx (1+ idx)))
        (list :id (plist-get poll :id)
              :question qtext
              :options (nreverse options)
              :total (or (plist-get poll :total_voter_count) 0)
              :closed (eq t (plist-get poll :is_closed))
              :anonymous (eq t (plist-get poll :is_anonymous))
              :multiple multiple
              :quiz quiz)))))

(defun etaf-telega-backend--inline-button (btn)
  "Return normalized inline button plist from TDLib BTN."
  (let* ((text (or (etaf-telega-backend--tl-str btn :text 'no-properties) ""))
         (bt (plist-get btn :type)))
    (pcase (plist-get bt :@type)
      ("inlineKeyboardButtonTypeUrl"
       (list :text text :kind 'url :url (plist-get bt :url)))
      ("inlineKeyboardButtonTypeCallback"
       (list :text text :kind 'callback :data (plist-get bt :data)))
      ("inlineKeyboardButtonTypeSwitchInline"
       (list :text text :kind 'switch :data (or (plist-get bt :query) "")))
      ("inlineKeyboardButtonTypeWebApp"
       (list :text text :kind 'url :url (plist-get bt :url)))
      (_ (list :text text :kind 'callback :data "")))))

(defun etaf-telega-backend--extract-markup (message)
  "Return inline or reply keyboard markup plist for MESSAGE, or nil."
  (let ((rm (plist-get message :reply_markup)))
    (pcase (plist-get rm :@type)
      ("replyMarkupInlineKeyboard"
       (let (rows)
         (seq-doseq (row (plist-get rm :rows))
           (let (btns)
             (seq-doseq (btn row)
               (push (etaf-telega-backend--inline-button btn) btns))
             (when btns (push (nreverse btns) rows))))
         (when rows (list :kind 'inline :rows (nreverse rows)))))
      ("replyMarkupShowKeyboard"
       (let (rows)
         (seq-doseq (row (plist-get rm :rows))
           (let (btns)
             (seq-doseq (btn row)
               (let ((text (or (etaf-telega-backend--tl-str btn :text 'no-properties) "")))
                 (push (list :text text :kind 'text :data text) btns)))
             (when btns (push (nreverse btns) rows))))
         (when rows (list :kind 'reply :rows (nreverse rows))))))))

(defun etaf-telega-backend--extract-forward (message)
  "Return forward header plist (:from :date) for MESSAGE, or nil."
  (when-let* ((fi (plist-get message :forward_info)))
    (let* ((origin (plist-get fi :origin))
           (from
            (pcase (plist-get origin :@type)
              ("messageOriginUser"
               (let ((u (etaf-telega-backend--user-get
                         (plist-get origin :sender_user_id) 'locally)))
                 (or (etaf-telega-backend--sender-title u) "用户")))
              ("messageOriginHiddenUser"
               (or (etaf-telega-backend--tl-str origin :sender_name 'no-properties)
                   "隐藏用户"))
              ("messageOriginChat"
               (let ((c (etaf-telega-backend--chat-get
                         (plist-get origin :sender_chat_id) 'offline)))
                 (or (etaf-telega-backend--chat-title c) "群组")))
              ("messageOriginChannel"
               (let ((c (etaf-telega-backend--chat-get
                         (plist-get origin :chat_id) 'offline)))
                 (or (etaf-telega-backend--chat-title c)
                     (plist-get origin :author_signature) "频道")))
              (_ "转发消息")))
           (ts (plist-get fi :date)))
      (list :from from
            :date (if (and (numberp ts) (> ts 0))
                      (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time ts))
                    "")))))

;;;; Special content, service messages & chat metadata

(defun etaf-telega-backend--service-type-p (ctype)
  "Return non-nil when TDLib content type CTYPE denotes a service message."
  (and (stringp ctype)
       (or (string-prefix-p "messageChat" ctype)
           (string-prefix-p "messagePin" ctype)
           (string-prefix-p "messageBasicGroup" ctype)
           (string-prefix-p "messageSupergroup" ctype)
           (string-prefix-p "messageForumTopic" ctype)
           (string-prefix-p "messageVideoChat" ctype)
           (string-prefix-p "messageContactRegistered" ctype))))

(defun etaf-telega-backend--service-label (ctype content)
  "Return Chinese label for service message CTYPE and CONTENT."
  (pcase ctype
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
    (_ "系统消息")))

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
             (reason (pcase (etaf-telega-backend--plist-path content :discard_reason :@type)
                       ("callDiscardReasonMissed" "未接")
                       ("callDiscardReasonDeclined" "已拒绝")
                       ("callDiscardReasonDisconnected" "已断开")
                       (_ "已结束"))))
         (list :call (list :duration dur :video vid :reason reason))))
      ("messageDice"
       (list :dice (list :emoji (or (plist-get content :emoji) "🎲")
                         :value (or (plist-get content :value) 0))))
      ((pred etaf-telega-backend--service-type-p)
       (list :service (etaf-telega-backend--service-label ctype content)))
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
  (let ((actions (etaf-telega-backend--telega-var 'telega--actions)))
    (when (hash-table-p actions)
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
                        (u (etaf-telega-backend--user-get uid 'locally))
                        (raw-name (etaf-telega-backend--sender-title u))
                        (name (and (stringp raw-name) (substring-no-properties raw-name))))
                   (push (if (and name (not (string-empty-p name)))
                             (format "%s %s" name txt)
                           txt)
                         labels))))))
         actions)
        (car (nreverse labels))))))

(defun etaf-telega-backend--folders-list ()
  "Return user's Telegram chat folders from Telega as (:id :title) plists."
  (when-let* ((folder-alist (etaf-telega-backend--telega-var 'telega-tdlib--folder-name-alist)))
    (cl-loop for (name . info) in folder-alist
             when (and (stringp name) (not (string-empty-p name)))
             collect (list :id (or (plist-get info :id) name)
                           :title name))))

(defun etaf-telega-backend--cached-full-info (chat)
  "Return Telega's cached full-info plist for CHAT without network I/O."
  (when-let* ((full-info (and chat (etaf-telega-backend--telega-var 'telega--full-info))))
    (let* ((type-obj (plist-get chat :type))
           (ctype (plist-get type-obj :@type)))
      (pcase ctype
        ("chatTypePrivate"
         (let ((tbl (cdr (assq 'user full-info))))
           (and (hash-table-p tbl) (gethash (plist-get type-obj :user_id) tbl))))
        ("chatTypeSupergroup"
         (let ((tbl (cdr (assq 'supergroup full-info))))
           (and (hash-table-p tbl) (gethash (plist-get type-obj :supergroup_id) tbl))))
        ("chatTypeBasicGroup"
         (let ((tbl (cdr (assq 'basicGroup full-info))))
           (and (hash-table-p tbl) (gethash (plist-get type-obj :basic_group_id) tbl))))))))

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
  (let* ((info (etaf-telega-backend--chat-info-locally chat))
         (ctype (etaf-telega-backend--plist-path chat :type :@type))
         (full (etaf-telega-backend--cached-full-info chat))
         (bio (or (and full (plist-get full :description))
                  (etaf-telega-backend--plist-path full :bio :text)))
         (desc (etaf-telega-backend--formatted-text bio))
         (me-id (etaf-telega-backend--telega-var 'telega--me-id))
         (is-saved (and me-id
                        (equal (plist-get chat :id) me-id))))
    (list :description desc
          :verified (eq t (plist-get info :is_verified))
          :is-bot (equal (etaf-telega-backend--plist-path info :type :@type) "userTypeBot")
          :is-forum (eq t (plist-get info :is_forum))
          :is-secret (equal ctype "chatTypeSecret")
          :is-saved is-saved
          :phone (and info (plist-get info :phone_number)))))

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

;;;; Core message/chat projection helpers

(defun etaf-telega-backend-telega--time-label (seconds)
  "Return SECONDS as a chat list stamp: time today, weekday this week, date."
  (let ((time (seconds-to-time (or seconds 0))))
    (cond ((null seconds) "")
          ((equal (format-time-string "%F" time) (format-time-string "%F"))
           (format-time-string "%H:%M" time))
          ((< (float-time (time-subtract nil time)) (* 6 24 3600))
           (format-time-string "%a" time))
          (t (format-time-string "%m-%d" time)))))

(defun etaf-telega-backend-telega--kind (chat)
  "Return CHAT's interface kind: `channel', `private' or `group'."
  (cond ((etaf-telega-backend--chat-match-p chat '(type channel)) 'channel)
        ((etaf-telega-backend--chat-match-p chat '(type private bot secret)) 'private)
        (t 'group)))

(defun etaf-telega-backend-telega--sender (message)
  "Return MESSAGE's sender title, or the empty string."
  (let ((sender (when (and (listp message) (fboundp 'telega-msg-sender))
                  (condition-case nil
                      (telega-msg-sender message)
                    ((wrong-type-argument void-variable) nil)))))
    (etaf-telega-backend-telega--plain-text
     (etaf-telega-backend--sender-title sender) t)))

(defun etaf-telega-backend-telega--minithumb (minithumbnail)
  "Return MINITHUMBNAIL as an in-memory JPEG image descriptor, or nil."
  (when-let* ((data (and (listp minithumbnail) (plist-get minithumbnail :data)))
              ((stringp data))
              ((not (string-empty-p data)))
              (bytes (condition-case nil
                         (base64-decode-string data)
                       (invalid-read-syntax nil)
                       (wrong-type-argument nil))))
    (list 'image :type 'jpeg :data bytes)))

(defun etaf-telega-backend-telega--position (chat)
  "Return CHAT's main or archive chat list position, or nil."
  (let (main archive)
    (seq-doseq (position (plist-get chat :positions))
      (pcase (etaf-telega-backend--plist-path position :list :@type)
        ("chatListMain" (setq main position))
        ("chatListArchive" (setq archive position))))
    (let ((position (or main archive)))
      (and position (not (equal (plist-get position :order) "0"))
           position))))

(defun etaf-telega-backend-telega--draft-text (chat)
  "Return CHAT's text draft, or \"\"."
  (let ((text (etaf-telega-backend--plist-path chat :draft_message :content :text)))
    (etaf-telega-backend-telega--plain-text
     (etaf-telega-backend--tl-str text :text 'no-properties))))

(defun etaf-telega-backend-telega--can-post-p (chat)
  "Return non-nil when the current user may send messages to CHAT."
  (and chat (etaf-telega-backend--chat-match-p chat 'can-send-or-post)))

(defun etaf-telega-backend-telega--reaction-key (type)
  "Return the interface key of TDLib reaction TYPE, or nil."
  (pcase (plist-get type :@type)
    ("reactionTypeEmoji" (etaf-telega-backend--tl-str type :emoji 'no-properties))
    ("reactionTypeCustomEmoji"
     (concat etaf-telega-backend-telega--custom-reaction-prefix
             (format "%s" (plist-get type :custom_emoji_id))))
    ("reactionTypePaid" 'paid)))

(defun etaf-telega-backend-telega--reaction-label (key)
  "Return the chip label of interface reaction KEY."
  (cond ((and (stringp key)
              (string-prefix-p etaf-telega-backend-telega--custom-reaction-prefix
                               key))
         "✦")
        ((stringp key) key)
        ((eq key 'paid) "⭐")
        (t "✦")))

(defun etaf-telega-backend-telega--reactions (message)
  "Return MESSAGE's reactions as (:key :label :count :chosen) plists."
  (let (result)
    (seq-doseq (reaction (etaf-telega-backend--plist-path
                          message :interaction_info :reactions :reactions))
      (when-let* ((key (etaf-telega-backend-telega--reaction-key
                        (plist-get reaction :type))))
        (push (list :key key
                    :label (etaf-telega-backend-telega--reaction-label key)
                    :count (or (plist-get reaction :total_count) 0)
                    :chosen (eq t (plist-get reaction :is_chosen)))
              result)))
    (nreverse result)))

(defun etaf-telega-backend-telega--duration (message)
  "Return the playing time in seconds of MESSAGE's media, or nil."
  (let ((content (and (listp message) (plist-get message :content))))
    (pcase (and (listp content) (plist-get content :@type))
      ("messageVideo" (etaf-telega-backend--plist-path content :video :duration))
      ("messageVideoNote" (etaf-telega-backend--plist-path content :video_note :duration))
      ("messageAnimation" (etaf-telega-backend--plist-path content :animation :duration))
      ("messageVoiceNote" (etaf-telega-backend--plist-path content :voice_note :duration))
      ("messageAudio" (etaf-telega-backend--plist-path content :audio :duration)))))

(defun etaf-telega-backend-telega--full-file (message)
  "Return (PLACE . PROP) of MESSAGE's full-size media file, or nil."
  (let ((content (plist-get message :content)))
    (pcase (plist-get content :@type)
      ("messagePhoto"
       (let (best)
         (seq-doseq (size (etaf-telega-backend--plist-path content :photo :sizes))
           (when (or (null best)
                     (> (* (or (plist-get size :width) 0) (or (plist-get size :height) 0))
                        (* (or (plist-get best :width) 0) (or (plist-get best :height) 0))))
             (setq best size)))
         (and best (cons best :photo))))
      ("messageVideo" (cons (plist-get content :video) :video))
      ("messageVideoNote" (cons (plist-get content :video_note) :video))
      ("messageAnimation" (cons (plist-get content :animation) :animation))
      ("messageSticker" (cons (plist-get content :sticker) :sticker))
      ("messageDocument" (cons (plist-get content :document) :document))
      ("messageVoiceNote" (cons (plist-get content :voice_note) :voice))
      ("messageAudio" (cons (plist-get content :audio) :audio)))))

(defun etaf-telega-backend-telega--message-kind (message)
  "Return MESSAGE's content kind for the interface."
  (let ((type (etaf-telega-backend--plist-path message :content :@type)))
    (pcase type
      ("messagePhoto" 'photo)
      ("messageVideo" 'video)
      ("messageVideoNote" 'video-note)
      ("messageAnimation" 'animation)
      ("messageVoiceNote" 'voice)
      ("messageAudio" 'audio)
      ("messageSticker" 'sticker)
      ("messageDocument" 'file)
      ("messagePoll" 'poll)
      ((or "messageLocation" "messageVenue") 'location)
      ("messageContact" 'contact)
      ("messageCall" 'call)
      ("messageDice" 'dice)
      ("messageText" 'text)
      ((pred etaf-telega-backend--service-type-p) 'service)
      (_
       (cond ((etaf-telega-backend--msg-match-p message '(type Photo)) 'photo)
             ((etaf-telega-backend--msg-match-p message '(type Video)) 'video)
             ((etaf-telega-backend--msg-match-p message '(type Animation)) 'animation)
             ((etaf-telega-backend--msg-match-p message '(type VoiceNote)) 'voice)
             ((etaf-telega-backend--msg-match-p message '(type Audio)) 'audio)
             ((etaf-telega-backend--msg-match-p message '(type Sticker)) 'sticker)
             ((etaf-telega-backend--msg-match-p message '(type Document)) 'file)
             (t 'text))))))

(defun etaf-telega-backend-telega--message-file (message)
  "Return MESSAGE's document (:name :size) when it carries one."
  (when-let* ((document (etaf-telega-backend--plist-path message :content :document)))
    (list :name (or (plist-get document :file_name) "")
          :size (or (plist-get document :file_size) 0))))

(defun etaf-telega-backend-telega--message-link (message)
  "Return MESSAGE's web page (:site :title) when it carries one."
  (when-let* ((page (etaf-telega-backend--plist-path message :content :web_page)))
    (list :site (or (plist-get page :site_name) "")
          :title (or (plist-get page :title) "")
          :description (or (plist-get page :description) ""))))

(defun etaf-telega-backend-telega--username (user)
  "Return USER's first active username, or nil."
  (or (etaf-telega-backend--tl-str user :username)
      (let ((active (etaf-telega-backend--plist-path user :usernames :active_usernames)))
        (cond ((and (vectorp active) (> (length active) 0)) (aref active 0))
              ((consp active) (car active))))))

(defun etaf-telega-backend-telega--error-p (result)
  "Return non-nil when RESULT is a TDLib error object."
  (equal (and (listp result) (plist-get result :@type)) "error"))

(defconst etaf-telega-backend--audio-cache-limit 128
  "Maximum entries retained in `etaf-telega-backend--audio-duration-cache'.")

(defvar etaf-telega-backend--audio-duration-cache
  (etaf-list-cache-create :interval 86400)
  "Bounded `etaf-list-cache' mapping `(PATH MTIME SIZE)' to duration seconds.")

(defvar etaf-telega-backend--audio-lru-keys nil
  "Most-recently-used key order for `etaf-telega-backend--audio-duration-cache'.")

(defvar etaf-telega-backend--audio-put-count 0
  "Writes into `etaf-telega-backend--audio-duration-cache' since compaction.")

(defsubst etaf-telega-backend--u8 (idx)
  "Return unsigned byte at 0-based offset IDX in the current unibyte buffer."
  (char-after (1+ idx)))

(defsubst etaf-telega-backend--u16le (idx)
  "Return 16-bit little-endian unsigned integer at 0-based offset IDX."
  (logior (etaf-telega-backend--u8 idx)
          (ash (etaf-telega-backend--u8 (1+ idx)) 8)))

(defsubst etaf-telega-backend--u32le (idx)
  "Return 32-bit little-endian unsigned integer at 0-based offset IDX."
  (+ (etaf-telega-backend--u16le idx)
     (* (etaf-telega-backend--u16le (+ idx 2)) 65536)))

(defun etaf-telega-backend--probe-wav-duration (file-size)
  "Parse WAV/RIFF duration seconds from current unibyte header buffer."
  (let ((limit (buffer-size))
        (pos 12)
        (byte-rate nil)
        (data-bytes nil))
    (while (and (<= (+ pos 8) limit) (not (and byte-rate data-bytes)))
      (let ((tag (buffer-substring-no-properties (1+ pos) (+ pos 5)))
            (csize (etaf-telega-backend--u32le (+ pos 4))))
        (cond
         ((and (equal tag "fmt ") (>= csize 16) (<= (+ pos 20) limit))
          (setq byte-rate (etaf-telega-backend--u32le (+ pos 16))))
         ((equal tag "data")
          (setq data-bytes (if (> csize 0) csize
                             (max 0 (- file-size (+ pos 8)))))))
        (setq pos (+ pos 8 csize (logand csize 1)))))
    (when (and byte-rate (> byte-rate 0))
      (let ((bytes (or data-bytes (max 0 (- file-size 44)))))
        (max 1 (round (/ (float bytes) byte-rate)))))))

(defun etaf-telega-backend--ogg-last-granule (path file-size serial)
  "Scan trailing bytes of Ogg PATH for last valid granule position of SERIAL."
  (cl-loop
   for window in '(8192 65536)
   for start = (max 0 (- file-size window))
   for found =
   (with-temp-buffer
     (set-buffer-multibyte nil)
     (when (condition-case nil
               (progn (insert-file-contents-literally path nil start file-size) t)
             (file-error nil))
       (let ((limit (buffer-size)) (res nil))
         (goto-char (point-max))
         (while (and (not res) (search-backward "OggS" nil t))
           (let ((p (1- (point))))
             (when (and (<= (+ p 27) limit)
                        (= (etaf-telega-backend--u8 (+ p 4)) 0)
                        (<= (+ p 27 (etaf-telega-backend--u8 (+ p 26))) limit)
                        (= (etaf-telega-backend--u32le (+ p 14)) serial))
               (let ((lo (etaf-telega-backend--u32le (+ p 6)))
                     (hi (etaf-telega-backend--u32le (+ p 10))))
                 (unless (and (= lo #xffffffff) (= hi #xffffffff))
                   (setq res (+ lo (* hi 4294967296.0))))))))
         res)))
   when found return found
   until (= start 0)))

(defun etaf-telega-backend--probe-ogg-duration (path file-size)
  "Parse Ogg Opus or Ogg Vorbis duration seconds from current header and PATH."
  (let ((limit (buffer-size)))
    (when (and (>= limit 47)
               (= (etaf-telega-backend--u8 4) 0))
      (let* ((serial (etaf-telega-backend--u32le 14))
             (nsegs (etaf-telega-backend--u8 26))
             (pkt (+ 27 nsegs)))
        (when (<= (+ pkt 16) limit)
          (let ((rate nil) (pre-skip 0))
            (cond
             ((and (<= (+ pkt 19) limit)
                   (equal (buffer-substring-no-properties (1+ pkt) (+ pkt 9))
                          "OpusHead"))
              (setq rate 48000.0
                    pre-skip (etaf-telega-backend--u16le (+ pkt 10))))
             ((and (= (etaf-telega-backend--u8 pkt) 1)
                   (equal (buffer-substring-no-properties (+ pkt 2) (+ pkt 8))
                          "vorbis"))
              (let ((sr (etaf-telega-backend--u32le (+ pkt 12))))
                (when (> sr 0) (setq rate (float sr))))))
            (when rate
              (when-let* ((granule (etaf-telega-backend--ogg-last-granule
                                    path file-size serial)))
                (max 1 (round (/ (max 0.0 (- granule pre-skip)) rate)))))))))))

(defun etaf-telega-backend--probe-audio-header (path file-size)
  "Probe audio duration of PATH (size FILE-SIZE) from binary headers, or nil."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (when (condition-case nil
              (progn (insert-file-contents-literally path nil 0 4096) t)
            (file-error nil))
      (let ((size (buffer-size)))
        (cond
         ((and (>= size 36)
               (equal (buffer-substring-no-properties 1 5) "RIFF")
               (equal (buffer-substring-no-properties 9 13) "WAVE"))
          (etaf-telega-backend--probe-wav-duration file-size))
         ((and (>= size 47)
               (equal (buffer-substring-no-properties 1 5) "OggS"))
          (etaf-telega-backend--probe-ogg-duration path file-size)))))))

(defun etaf-telega-backend--ffprobe-audio-duration (path)
  "Query `ffprobe' with a 1.5 s I/O cap for audio duration of PATH, or nil."
  (when (executable-find "ffprobe")
    (condition-case nil
        (with-temp-buffer
          (when (zerop (call-process "ffprobe" nil (current-buffer) nil
                                     "-v" "error"
                                     "-rw_timeout" "1500000"
                                     "-show_entries" "format=duration"
                                     "-of" "default=noprint_wrappers=1:nokey=1"
                                     path))
            (let ((text (string-trim (buffer-string))))
              (unless (string-empty-p text)
                (max 1 (round (string-to-number text)))))))
      (file-error nil))))

(defun etaf-telega-backend--audio-cache-get (key)
  "Look up KEY in `etaf-telega-backend--audio-duration-cache', or nil."
  (when-let* ((rows (etaf-list-cache-rows
                     etaf-telega-backend--audio-duration-cache key)))
    (setq etaf-telega-backend--audio-lru-keys
          (cons key (delete key etaf-telega-backend--audio-lru-keys)))
    (etaf-list-cache-touch etaf-telega-backend--audio-duration-cache key)
    (car rows)))

(defun etaf-telega-backend--audio-cache-put (key duration)
  "Store DURATION under KEY in bounded 128-entry audio duration cache."
  (let* ((lc etaf-telega-backend--audio-duration-cache)
         (limit etaf-telega-backend--audio-cache-limit)
         (keys (cons key (delete key etaf-telega-backend--audio-lru-keys))))
    (etaf-list-cache-put lc key (list duration) 1)
    (setq etaf-telega-backend--audio-put-count
          (1+ etaf-telega-backend--audio-put-count))
    (while (> (length keys) limit)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (etaf-list-cache-put lc victim nil 0)))
    (setq etaf-telega-backend--audio-lru-keys keys)
    (when (> etaf-telega-backend--audio-put-count (* 2 limit))
      (let ((fresh (etaf-list-cache-create :interval 86400)))
        (dolist (k (reverse keys))
          (when-let* ((rows (etaf-list-cache-rows lc k)))
            (etaf-list-cache-put fresh k rows 1)))
        (setq etaf-telega-backend--audio-duration-cache fresh
              etaf-telega-backend--audio-put-count (length keys))))
    duration))

(defun etaf-telega-backend-telega--audio-duration (path)
  "Return the length of the audio file at PATH in seconds, at least 1."
  (if (not (and (stringp path) (file-readable-p path)))
      1
    (let* ((attrs (file-attributes path))
           (size (or (file-attribute-size attrs) 0))
           (mtime (file-attribute-modification-time attrs))
           (key (list path mtime size)))
      (or (etaf-telega-backend--audio-cache-get key)
          (etaf-telega-backend--audio-cache-put
           key (or (etaf-telega-backend--probe-audio-header path size)
                   (etaf-telega-backend--ffprobe-audio-duration path)
                   1))))))

(defun etaf-telega-backend-telega--file-imc (kind path caption)
  "Return the input message content for KIND at PATH with CAPTION."
  (let ((ifile (list :@type "inputFileLocal" :path path))
        (text (and caption (not (string-empty-p caption))
                   (list :@type "formattedText" :text caption))))
    (append
     (pcase kind
       ('photo (list :@type "inputMessagePhoto"
                     :photo (list :@type "inputPhoto" :photo ifile)))
       ('video (list :@type "inputMessageVideo"
                     :video (list :@type "inputVideo" :video ifile
                                  :supports_streaming t)))
       ('voice (list :@type "inputMessageVoiceNote"
                     :voice_note
                     (list :@type "inputVoiceNote"
                           :voice_note ifile
                           :duration (etaf-telega-backend-telega--audio-duration path)
                           :waveform (unibyte-string))))
       (_ (list :@type "inputMessageDocument"
                :document (list :@type "inputDocument" :document ifile
                                :disable_content_type_detection :false))))
     (when text (list :caption text)))))

(defun etaf-telega-backend-telega--member (user)
  "Return USER's projection for the composer's mention picker."
  (list :id (plist-get user :id)
        :name (or (etaf-telega-backend--sender-title user) "")
        :username (or (etaf-telega-backend--tl-str user :username) "")))

(defun etaf-telega-backend-telega--sticker (sticker)
  "Return STICKER's projection for the composer's sticker picker."
  (let* ((thumb (plist-get sticker :thumbnail))
         (emoji (or (when (and (listp sticker) (fboundp 'telega-sticker-emoji))
                      (condition-case nil
                          (telega-sticker-emoji sticker)
                        ((wrong-type-argument args-out-of-range) nil)))
                    "")))
    (list :id (plist-get sticker :id)
          :emoji emoji
          :label (if (string-empty-p emoji) "贴纸" emoji)
          :file-id (etaf-telega-backend--plist-path sticker :sticker :id)
          :thumb-id (etaf-telega-backend--plist-path thumb :photo :id)
          :thumb-width (or (plist-get thumb :width) 0)
          :thumb-height (or (plist-get thumb :height) 0)
          :width (or (plist-get sticker :width) 0)
          :height (or (plist-get sticker :height) 0))))

(provide 'etaf-telega-backend-extract)
;;; etaf-telega-backend-extract.el ends here
