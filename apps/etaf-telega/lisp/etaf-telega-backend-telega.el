;;; etaf-telega-backend-telega.el --- Live Telega/TDLib backend core -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Live Telega/TDLib backend state, projection pipelines, file download hooks,
;; event advices and lifecycle (`start' / `stop').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-telega-backend-proto)
(require 'etaf-telega-backend-extract)

(declare-function telega "telega" (&optional arg))
(declare-function telega-server-live-p "telega-server" ())
(declare-function telega-chat-muted-p "telega-chat" (chat))
(declare-function telega-chat-folders "telega-folders" (chat))
(declare-function telega-user-online-p "telega-user" (user))
(declare-function telega-user-me "telega-user" (&optional locally-p))
(declare-function telega-msg-sender "telega-msg" (tl-obj))
(declare-function telega--getRepliedMessage "telega-tdlib" (msg &optional callback))
(declare-function telega-file--download "telega-media" (file &rest args))
(declare-function telega-photo--best "telega-media" (photo &optional limits))
(declare-function telega-file--downloaded-p "telega-core" (file))
(declare-function telega-file--can-download-p "telega-core" (file))
(declare-function telega-file--uploading-progress "telega-core" (file))

(defvar telega--chats)
(defvar telega--cached-messages)
(defvar telega-ready-hook)
(defvar telega-chat-update-hook)
(defvar telega-chat-post-message-hook)

(cl-defstruct (etaf-telega-backend-telega
               (:constructor etaf-telega-backend-telega-create))
  callbacks chat-id pending
  (raws (make-hash-table :test #'equal))
  uploads topic-id)

(defvar etaf-telega-backend-telega-instances nil
  "Live telega backends observing the shared Telega event stream.")

(defvar etaf-telega-backend-telega--downloads (make-hash-table :test #'eql)
  "Ids of Telega files whose download this client has requested.")

(defvar etaf-telega-backend-telega--quote-requests (make-hash-table :test #'equal)
  "Messages whose quoted message was requested from TDLib, by (CHAT . ID).")

(defvar etaf-telega-backend-telega--chats-timer nil
  "Pending chat-list refresh; a TDLib sync storm becomes one report.")

(defvar-local etaf-telega-backend-telega--target nil
  "The (CHAT . MESSAGE) a native command run from this buffer operates on.")

;;;; File downloads & projections

(defun etaf-telega-backend-telega--file-source (place prop &optional on-ready)
  "Return the local path of the Telega file at PLACE's PROP, or nil.
A missing file starts downloading once; ON-READY runs when it is local."
  (when-let* ((file (etaf-telega-backend--file-renew place prop)))
    (if (telega-file--downloaded-p file)
        (etaf-telega-backend--plist-path file :local :path)
      (let ((id (plist-get file :id)))
        (when (and id on-ready
                   (not (gethash id etaf-telega-backend-telega--downloads))
                   (telega-file--can-download-p file))
          (puthash id t etaf-telega-backend-telega--downloads)
          (telega-file--download
           file :priority 16
           :update-callback
           (lambda (updated)
             (when (telega-file--downloaded-p updated)
               (funcall on-ready))))))
      nil)))

(defun etaf-telega-backend-telega--project-chat (chat &optional position)
  "Return CHAT's projection plist at chat list POSITION."
  (let* ((last (plist-get chat :last_message))
         (position (or position (etaf-telega-backend-telega--position chat)))
         (kind (etaf-telega-backend-telega--kind chat))
         (info (etaf-telega-backend--chat-info-locally chat))
         (text (etaf-telega-backend-telega--plain-text
                (and last (etaf-telega-backend--content-text last)) t))
         (title (etaf-telega-backend-telega--plain-text
                 (or (etaf-telega-backend--chat-title chat nil t) "?") t))
         (extra (etaf-telega-backend--chat-extra-fields chat))
         (member-count (and (listp info) (plist-get info :member_count))))
    (list :id (plist-get chat :id)
          :title (if (string-empty-p title) "?" title)
          :preview text
          :author (and last (eq kind 'group)
                       (if (eq t (plist-get last :is_outgoing))
                           "我"
                         (etaf-telega-backend-telega--sender last)))
          :unread (or (plist-get chat :unread_count) 0)
          :pinned (eq t (plist-get position :is_pinned))
          :muted (and (listp chat) (fboundp 'telega-chat-muted-p)
                      (telega-chat-muted-p chat) t)
          :kind kind
          :archived (equal (etaf-telega-backend--plist-path position :list :@type)
                           "chatListArchive")
          :mention (or (plist-get chat :unread_mention_count) 0)
          :draft (etaf-telega-backend-telega--draft-text chat)
          :last-read (or (plist-get chat :last_read_inbox_message_id) 0)
          :pinned-id (let ((id (plist-get chat :pinned_message_id)))
                       (and (natnump id) (> id 0) id))
          :online (and (listp info) (fboundp 'telega-user-online-p)
                       (equal (plist-get info :@type) "user")
                       (telega-user-online-p info) t)
          :can-post (etaf-telega-backend-telega--can-post-p chat)
          :username (etaf-telega-backend-telega--plain-text
                     (etaf-telega-backend--tl-str info :username 'no-properties) t)
          :members (and (memq kind '(group channel))
                        (natnump member-count) (> member-count 0) member-count)
          :time (if last
                    (etaf-telega-backend-telega--time-label (plist-get last :date))
                  "")
          :order (string-to-number (or (plist-get position :order) "0"))
          :photo (etaf-telega-backend-telega--file-source
                  (plist-get chat :photo) :small
                  #'etaf-telega-backend-telega--schedule-chats)
          :last-read-outbox (or (plist-get chat :last_read_outbox_message_id) 0)
          :unread-reactions (or (plist-get chat :unread_reaction_count) 0)
          :marked-unread (eq t (plist-get chat :is_marked_as_unread))
          :has-scheduled (eq t (plist-get chat :has_scheduled_messages))
          :folders (and (fboundp 'telega-chat-folders) (telega-chat-folders chat))
          :action (etaf-telega-backend--chat-action-label (plist-get chat :id))
          :description (or (plist-get extra :description) "")
          :verified (plist-get extra :verified)
          :is-bot (plist-get extra :is-bot)
          :is-forum (plist-get extra :is-forum)
          :is-secret (plist-get extra :is-secret)
          :is-saved (plist-get extra :is-saved)
          :phone (plist-get extra :phone))))

(defun etaf-telega-backend-telega--raw (backend chat-id id)
  "Return the raw TDLib message ID of CHAT-ID known to BACKEND or Telega."
  (let ((key (cons chat-id id)))
    (or (and (boundp 'telega--cached-messages)
             (hash-table-p telega--cached-messages)
             (gethash key telega--cached-messages))
        (gethash key (etaf-telega-backend-telega-raws backend)))))

(defun etaf-telega-backend-telega--quoted (backend message)
  "Return the raw message MESSAGE replies to, or nil while unknown."
  (let* ((reply-to (plist-get message :reply_to))
         (reply-id (and (listp reply-to) (plist-get reply-to :message_id)))
         (chat-id (plist-get message :chat_id))
         (quote-chat (let ((id (and (listp reply-to) (plist-get reply-to :chat_id))))
                       (if (and (numberp id) (/= id 0)) id chat-id))))
    (when (and (integerp reply-id) (/= reply-id 0))
      (or (etaf-telega-backend-telega--raw backend quote-chat reply-id)
          (let ((key (cons chat-id (plist-get message :id))))
            (when (and (not (gethash key etaf-telega-backend-telega--quote-requests))
                       (fboundp 'telega--getRepliedMessage))
              (puthash key t etaf-telega-backend-telega--quote-requests)
              (condition-case nil
                  (telega--getRepliedMessage
                   message
                   (lambda (quoted)
                     (when (equal (plist-get quoted :@type) "message")
                       (puthash (cons (plist-get quoted :chat_id)
                                      (plist-get quoted :id))
                                quoted (etaf-telega-backend-telega-raws backend))
                       (etaf-telega-backend-telega--media-ready
                        backend chat-id (cdr key)))))
                ((wrong-type-argument void-variable) nil)))
            nil)))))

(defun etaf-telega-backend-telega--media-ready (backend chat-id id)
  "Report message ID of CHAT-ID again to BACKEND once its media is local."
  (when (and (memq backend etaf-telega-backend-telega-instances)
             (equal (etaf-telega-backend-telega-chat-id backend) chat-id))
    (etaf-telega-backend-telega--guard
     backend "加载媒体"
     (lambda ()
       (when-let* ((raw (etaf-telega-backend-telega--raw backend chat-id id))
                   (report (plist-get (etaf-telega-backend-telega-callbacks backend)
                                      :updated)))
         (funcall report (etaf-telega-backend-telega--project-message
                          backend raw)))))))

(defun etaf-telega-backend-telega--senders-ready (backend chat-id sender)
  "Report BACKEND's loaded CHAT-ID messages from SENDER again."
  (when (and (memq backend etaf-telega-backend-telega-instances)
             (equal (etaf-telega-backend-telega-chat-id backend) chat-id))
    (let (ids)
      (maphash (lambda (key raw)
                 (when (and (equal (car key) chat-id)
                            (equal (plist-get raw :sender_id) sender))
                   (push (cdr key) ids)))
               (etaf-telega-backend-telega-raws backend))
      (dolist (id ids)
        (etaf-telega-backend-telega--media-ready backend chat-id id)))))

(defun etaf-telega-backend-telega--sender-photo (backend message)
  "Return the image source of MESSAGE's sender photo, or nil."
  (let* ((sender-id (plist-get message :sender_id))
         (chat-id (plist-get message :chat_id))
         (sender (when (and (listp message) (fboundp 'telega-msg-sender))
                   (condition-case nil
                       (telega-msg-sender message)
                     ((wrong-type-argument void-variable) nil))))
         (photo (and (listp sender)
                     (or (plist-get sender :profile_photo) (plist-get sender :photo)))))
    (and photo
         (etaf-telega-backend-telega--file-source
          photo :small
          (lambda ()
            (etaf-telega-backend-telega--senders-ready backend chat-id sender-id))))))

(defun etaf-telega-backend-telega--thumbnail (owner ready)
  "Return (SRC WIDTH HEIGHT) of OWNER's displayable thumbnail.
READY runs once a missing thumbnail file becomes local."
  (let* ((thumb (and (listp owner) (plist-get owner :thumbnail)))
         (format (etaf-telega-backend--plist-path thumb :format :@type))
         (src (and (member format '("thumbnailFormatJpeg" "thumbnailFormatPng"
                                    "thumbnailFormatWebp" "thumbnailFormatGif"))
                   (etaf-telega-backend-telega--file-source thumb :file ready))))
    (list (or src (etaf-telega-backend-telega--minithumb
                   (and (listp owner) (plist-get owner :minithumbnail))))
          (or (and (listp owner) (plist-get owner :width))
              (and (listp thumb) (plist-get thumb :width)))
          (or (and (listp owner) (plist-get owner :height))
              (and (listp thumb) (plist-get thumb :height))))))

(defun etaf-telega-backend-telega--message-media (backend message)
  "Return MESSAGE's visual media (:src :width :height), or nil."
  (let* ((content (and (listp message) (plist-get message :content)))
         (chat-id (plist-get message :chat_id))
         (id (plist-get message :id))
         (ready (lambda ()
                  (etaf-telega-backend-telega--media-ready backend chat-id id)))
         (found
          (pcase (and (listp content) (plist-get content :@type))
            ("messagePhoto"
             (let* ((photo (plist-get content :photo))
                    (size (and photo (fboundp 'telega-photo--best)
                               (telega-photo--best photo))))
               (when size
                 (list (or (etaf-telega-backend-telega--file-source size :photo ready)
                           (etaf-telega-backend-telega--minithumb
                            (plist-get photo :minithumbnail)))
                       (plist-get size :width) (plist-get size :height)))))
            ("messageVideo"
             (etaf-telega-backend-telega--thumbnail (plist-get content :video) ready))
            ("messageVideoNote"
             (etaf-telega-backend-telega--thumbnail (plist-get content :video_note) ready))
            ("messageAnimation"
             (etaf-telega-backend-telega--thumbnail (plist-get content :animation) ready))
            ("messageSticker"
             (let ((sticker (plist-get content :sticker)))
               (if (and (equal (etaf-telega-backend--plist-path sticker :format :@type)
                               "stickerFormatWebp")
                        (image-type-available-p 'webp))
                   (list (etaf-telega-backend-telega--file-source
                          sticker :sticker ready)
                         (plist-get sticker :width) (plist-get sticker :height))
                 (etaf-telega-backend-telega--thumbnail sticker ready)))))))
    (when (and found (natnump (nth 1 found)) (natnump (nth 2 found))
               (> (nth 1 found) 0) (> (nth 2 found) 0))
      (list :src (nth 0 found) :width (nth 1 found) :height (nth 2 found)))))

(defun etaf-telega-backend-telega--project-reply (quoted)
  "Return quoted reply summary plist for raw TDLib message QUOTED."
  (when quoted
    (list :id (plist-get quoted :id)
          :sender (etaf-telega-backend-telega--sender quoted)
          :kind (etaf-telega-backend-telega--message-kind quoted)
          :text (etaf-telega-backend-telega--plain-text
                 (etaf-telega-backend--content-text quoted) t))))

(defun etaf-telega-backend-telega--project-message (backend message)
  "Return MESSAGE's projection plist and remember MESSAGE in BACKEND."
  (let* ((chat-id (plist-get message :chat_id))
         (id (plist-get message :id))
         (chat (etaf-telega-backend--chat-get chat-id 'offline))
         (outbox-read (or (and chat (plist-get chat :last_read_outbox_message_id)) 0))
         (outgoing (eq t (plist-get message :is_outgoing)))
         (sending (pcase (etaf-telega-backend--plist-path message :sending_state :@type)
                    ("messageSendingStatePending" 'pending)
                    ("messageSendingStateFailed" 'failed)
                    (_ nil)))
         (date (seconds-to-time (or (plist-get message :date) 0)))
         (edit-date (plist-get message :edit_date))
         (quoted (etaf-telega-backend-telega--quoted backend message))
         (content (plist-get message :content))
         (fmt-text (or (plist-get content :text) (plist-get content :caption)))
         (interaction (plist-get message :interaction_info))
         (reply-count (or (etaf-telega-backend--plist-path interaction :reply_info :reply_count) 0))
         (scheduled (etaf-telega-backend--plist-path message :scheduling_state :send_date))
         (via-id (plist-get message :via_bot_user_id))
         (via-user (and (natnump via-id) (> via-id 0)
                        (etaf-telega-backend--user-get via-id 'locally)))
         (via-bot (and via-user (etaf-telega-backend-telega--username via-user)))
         (sig (etaf-telega-backend--tl-str message :author_signature 'no-properties))
         (topic-id (or (plist-get message :message_thread_id)
                       (etaf-telega-backend--plist-path message :topic_id :forum_topic_id)))
         (views (and (listp interaction) (plist-get interaction :view_count))))
    (puthash (cons chat-id id) message (etaf-telega-backend-telega-raws backend))
    (append
     (list :id id
           :outgoing outgoing
           :sending sending
           :read (and outgoing (null sending) (numberp id) (<= id outbox-read))
           :pinned (eq t (plist-get message :is_pinned))
           :scheduled scheduled
           :sender (etaf-telega-backend-telega--sender message)
           :time (format-time-string "%H:%M" date)
           :date (format-time-string "%Y-%m-%d" date)
           :edited (and (numberp edit-date) (> edit-date 0))
           :kind (etaf-telega-backend-telega--message-kind message)
           :file (etaf-telega-backend-telega--message-file message)
           :link (etaf-telega-backend-telega--message-link message)
           :media (etaf-telega-backend-telega--message-media backend message)
           :avatar (etaf-telega-backend-telega--sender-photo backend message)
           :reactions (etaf-telega-backend-telega--reactions message)
           :duration (etaf-telega-backend-telega--duration message)
           :views (and (numberp views) (> views 0) views)
           :reply-count (and (> reply-count 0) reply-count)
           :topic-id (and (natnump topic-id) (> topic-id 0) topic-id)
           :via-bot via-bot
           :signature (and sig (not (string-empty-p sig)) sig)
           :forward (etaf-telega-backend--extract-forward message)
           :entities (and fmt-text (etaf-telega-backend--extract-entities fmt-text))
           :poll (etaf-telega-backend--extract-poll message)
           :markup (etaf-telega-backend--extract-markup message)
           :reply (etaf-telega-backend-telega--project-reply quoted)
           :text (or (when-let* ((txt (etaf-telega-backend--tl-str
                                       fmt-text :text 'no-properties)))
                       (etaf-telega-backend-telega--plain-text txt))
                     (etaf-telega-backend-telega--plain-text
                      (etaf-telega-backend--content-text message))))
     (etaf-telega-backend--extract-extra-content message))))

;;;; Reporting, event stream & lifecycle

(defun etaf-telega-backend-telega--chats ()
  "Return the main list then the archive as projections, in server order."
  (let (result)
    (maphash (lambda (_id chat)
               (when-let* ((position (etaf-telega-backend-telega--position chat)))
                 (push (etaf-telega-backend-telega--project-chat chat position)
                       result)))
             telega--chats)
    (sort result (lambda (a b)
                   (if (eq (plist-get a :archived) (plist-get b :archived))
                       (> (plist-get a :order) (plist-get b :order))
                     (plist-get b :archived))))))

(cl-defun etaf-telega-backend-telega--report (backend &key status chats me error)
  "Report BACKEND's current facts through its callbacks."
  (let ((callbacks (etaf-telega-backend-telega-callbacks backend)))
    (when (and status (plist-get callbacks :status))
      (funcall (plist-get callbacks :status) status))
    (when (and me (plist-get callbacks :me))
      (funcall (plist-get callbacks :me) me))
    (when (and chats (plist-get callbacks :chats))
      (funcall (plist-get callbacks :chats)
               (etaf-telega-backend-telega--chats)))
    (when (and error (plist-get callbacks :error))
      (funcall (plist-get callbacks :error) error))))

(defun etaf-telega-backend-telega--guard (backend label function)
  "Call FUNCTION for BACKEND, reporting failures as readable status text."
  (condition-case err
      (funcall function)
    ((error quit)
     (let ((text (error-message-string err)))
       (etaf-telega-backend-telega--report
        backend :error
        (format "%s：%s" label
                (if (> (length text) 120)
                    (concat (substring text 0 120) "…")
                  text)))))))

(defun etaf-telega-backend-telega--ready ()
  "Report readiness to every live telega backend."
  (when etaf-telega-backend-telega--chats-timer
    (cancel-timer etaf-telega-backend-telega--chats-timer)
    (setq etaf-telega-backend-telega--chats-timer nil))
  (dolist (backend etaf-telega-backend-telega-instances)
    (etaf-telega-backend-telega--guard
     backend "连接就绪"
     (lambda ()
       (when-let* ((me (when (fboundp 'telega-user-me)
                         (condition-case nil
                             (telega-user-me)
                           ((wrong-type-argument void-variable) nil)))))
         (etaf-telega-backend-telega--report
          backend :me
          (list :id (plist-get me :id)
                :name (or (etaf-telega-backend--sender-title me) "")
                :username (etaf-telega-backend-telega--username me))))
       (when-let* ((report (plist-get (etaf-telega-backend-telega-callbacks backend)
                                      :folders)))
         (funcall report (etaf-telega-backend--folders-list)))
       (etaf-telega-backend-telega--report backend :status "就绪" :chats t)))))

(defun etaf-telega-backend-telega--flush-chats ()
  "Report the current chat list to every live backend."
  (setq etaf-telega-backend-telega--chats-timer nil)
  (dolist (backend etaf-telega-backend-telega-instances)
    (when-let* ((callbacks (etaf-telega-backend-telega-callbacks backend))
                (report (plist-get callbacks :chats)))
      (funcall report (etaf-telega-backend-telega--chats)))))

(defun etaf-telega-backend-telega--schedule-chats ()
  "Coalesce chat updates into one refreshed list per window."
  (unless etaf-telega-backend-telega--chats-timer
    (setq etaf-telega-backend-telega--chats-timer
          (run-at-time 0.15 nil #'etaf-telega-backend-telega--flush-chats))))

(defun etaf-telega-backend-telega--chat-update (_chat)
  "Schedule a chat-list refresh for every live telega backend."
  (etaf-telega-backend-telega--schedule-chats))

(defun etaf-telega-backend-telega--message (message)
  "Report a later MESSAGE to every backend viewing its chat."
  (let ((chat-id (plist-get message :chat_id)))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when (equal (etaf-telega-backend-telega-chat-id backend) chat-id)
        (etaf-telega-backend-telega--guard
         backend "接收消息"
         (lambda ()
           (let* ((callbacks (etaf-telega-backend-telega-callbacks backend))
                  (projected (etaf-telega-backend-telega--project-message
                              backend message))
                  (pending (etaf-telega-backend-telega-pending backend))
                  (text (plist-get projected :text))
                  (record (cl-find text pending
                                   :key (lambda (item) (plist-get item :text))
                                   :test #'equal))
                  (file (etaf-telega-backend--plist-path projected :file :name))
                  (upload (and file (plist-get projected :outgoing)
                               (cl-find file (etaf-telega-backend-telega-uploads backend)
                                        :key (lambda (item) (plist-get item :name))
                                        :test #'equal)))
                  (ack (and (plist-get projected :outgoing) (or record upload))))
             (if ack
                 (progn
                   (when record
                     (setf (etaf-telega-backend-telega-pending backend)
                           (delq record pending)))
                   (when upload
                     (setf (etaf-telega-backend-telega-uploads backend)
                           (delq upload (etaf-telega-backend-telega-uploads backend))))
                   (when-let* ((report (plist-get callbacks :sent)))
                     (funcall report
                              (append projected
                                      (when (plist-get record :reply)
                                        (list :reply (plist-get record :reply)))))))
               (when-let* ((report (plist-get callbacks :message)))
                 (funcall report projected))))))))))

(defun etaf-telega-backend-telega--send-failed (event)
  "Report a failed message send to every backend viewing its chat."
  (let* ((message (plist-get event :message))
         (chat-id (plist-get message :chat_id))
         (detail (or (etaf-telega-backend--plist-path event :error :message) "未知原因")))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when (equal (etaf-telega-backend-telega-chat-id backend) chat-id)
        (etaf-telega-backend-telega--guard
         backend "发送失败"
         (lambda ()
           (etaf-telega-backend-telega--report
            backend :error (format "发送失败：%s" detail))))))))

(defun etaf-telega-backend-telega--message-changed (event)
  "Report the message changed by update EVENT to backends viewing its chat."
  (let ((chat-id (plist-get event :chat_id))
        (id (plist-get event :message_id)))
    (dolist (backend etaf-telega-backend-telega-instances)
      (when (equal (etaf-telega-backend-telega-chat-id backend) chat-id)
        (etaf-telega-backend-telega--guard
         backend "更新消息"
         (lambda ()
           (when-let* ((raw (etaf-telega-backend-telega--raw backend chat-id id))
                       (report (plist-get (etaf-telega-backend-telega-callbacks backend)
                                          :updated)))
             (pcase (plist-get event :@type)
               ("updateMessageContent"
                (plist-put raw :content (plist-get event :new_content)))
               ("updateMessageEdited"
                (plist-put raw :edit_date (plist-get event :edit_date)))
               ("updateMessageInteractionInfo"
                (plist-put raw :interaction_info
                           (plist-get event :interaction_info))))
             (funcall report (etaf-telega-backend-telega--project-message
                              backend raw)))))))))

(defun etaf-telega-backend-telega--messages-deleted (event)
  "Report the permanently deleted messages of EVENT to viewing backends."
  (let ((chat-id (plist-get event :chat_id)))
    (when (eq t (plist-get event :is_permanent))
      (dolist (backend etaf-telega-backend-telega-instances)
        (when (equal (etaf-telega-backend-telega-chat-id backend) chat-id)
          (etaf-telega-backend-telega--guard
           backend "删除消息"
           (lambda ()
             (when-let* ((report (plist-get (etaf-telega-backend-telega-callbacks
                                             backend)
                                            :deleted)))
               (seq-doseq (id (plist-get event :message_ids))
                 (remhash (cons chat-id id)
                          (etaf-telega-backend-telega-raws backend))
                 (funcall report id))))))))))

(defun etaf-telega-backend-telega--file-updated (event)
  "Report upload progress of EVENT's file to backends whose uploads match it."
  (let* ((file (plist-get event :file))
         (path (etaf-telega-backend--plist-path file :local :path)))
    (when (and (stringp path) (fboundp 'telega-file--uploading-progress))
      (dolist (backend etaf-telega-backend-telega-instances)
        (dolist (upload (etaf-telega-backend-telega-uploads backend))
          (when (equal path (plist-get upload :path))
            (let ((progress (condition-case nil
                                (telega-file--uploading-progress file)
                              ((wrong-type-argument arith-error) nil)))
                  (report (plist-get (etaf-telega-backend-telega-callbacks backend)
                                     :upload)))
              (when (and (numberp progress) report)
                (funcall report (list :name (plist-get upload :name)
                                      :progress progress))))))))))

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

(defun etaf-telega-backend-telega--chat-at (&rest _)
  "Return the current buffer's native command chat, if any."
  (car-safe etaf-telega-backend-telega--target))

(defun etaf-telega-backend-telega--msg-at (&rest _)
  "Return the current buffer's native command message, if any."
  (cdr-safe etaf-telega-backend-telega--target))

(defconst etaf-telega-backend-telega--advices
  '((telega--on-updateMessageSendFailed :after
                                        etaf-telega-backend-telega--send-failed)
    (telega--on-updateMessageContent :after
                                     etaf-telega-backend-telega--message-changed)
    (telega--on-updateMessageEdited :after
                                    etaf-telega-backend-telega--message-changed)
    (telega--on-updateMessageInteractionInfo
     :after etaf-telega-backend-telega--message-changed)
    (telega--on-updateDeleteMessages :after
                                     etaf-telega-backend-telega--messages-deleted)
    (telega--on-updateFile :after etaf-telega-backend-telega--file-updated)
    (telega--on-updateChatAction :after etaf-telega-backend--on-chat-action)
    (telega--on-updateChatFolders :after etaf-telega-backend--on-chat-folders)
    (telega--on-updateChatReadOutbox :after etaf-telega-backend--on-read-outbox)
    (telega--on-updateMessageIsPinned :after etaf-telega-backend--on-message-pinned)
    (telega-chat-at :before-until etaf-telega-backend-telega--chat-at)
    (telega-msg-at :before-until etaf-telega-backend-telega--msg-at))
  "Advices the Telega backend installs while any instance is live.")

(cl-defmethod etaf-telega-backend-start ((backend etaf-telega-backend-telega)
                                         callbacks)
  "Start Telega's server if needed and observe CALLBACKS."
  (setf (etaf-telega-backend-telega-callbacks backend) callbacks)
  (add-to-list 'etaf-telega-backend-telega-instances backend)
  (condition-case err
      (progn
        (require 'telega)
        (add-hook 'telega-ready-hook #'etaf-telega-backend-telega--ready)
        (add-hook 'telega-chat-update-hook #'etaf-telega-backend-telega--chat-update)
        (add-hook 'telega-chat-post-message-hook #'etaf-telega-backend-telega--message)
        (dolist (advice etaf-telega-backend-telega--advices)
          (advice-add (nth 0 advice) (nth 1 advice) (nth 2 advice)))
        (if (telega-server-live-p)
            (etaf-telega-backend-telega--ready)
          (telega '(4))))
    (error (when-let* ((report (plist-get callbacks :error)))
             (funcall report (error-message-string err)))))
  backend)

(cl-defmethod etaf-telega-backend-stop ((backend etaf-telega-backend-telega))
  "Stop observing Telega without closing its server or account."
  (setq etaf-telega-backend-telega-instances
        (delq backend etaf-telega-backend-telega-instances))
  (unless etaf-telega-backend-telega-instances
    (when etaf-telega-backend-telega--chats-timer
      (cancel-timer etaf-telega-backend-telega--chats-timer)
      (setq etaf-telega-backend-telega--chats-timer nil))
    (remove-hook 'telega-ready-hook #'etaf-telega-backend-telega--ready)
    (remove-hook 'telega-chat-update-hook
                 #'etaf-telega-backend-telega--chat-update)
    (remove-hook 'telega-chat-post-message-hook
                 #'etaf-telega-backend-telega--message)
    (dolist (advice etaf-telega-backend-telega--advices)
      (advice-remove (nth 0 advice) (nth 2 advice)))))

(provide 'etaf-telega-backend-telega)
;;; etaf-telega-backend-telega.el ends here
