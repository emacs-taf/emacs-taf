;;; etaf-telega-backend-fake.el --- Offline fake backend for etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Deterministic in-memory Telegram backend implementing the full
;; `etaf-telega-backend' capability contract for offline tests and demos.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-telega-backend-proto)

(cl-defstruct etaf-telega-backend-fake
  chats histories sent responder callbacks chat-id replies next-sent-id natives
  sends drafts dormant files members stickers
  folders topics pub-chats animations bot-cmds scheduled threads
  forwards deletes chat-ops poll-votes cb-queries)

(cl-defun etaf-telega-backend-fake-create
    (&key chats histories responder dormant members stickers
          folders topics pub-chats animations bot-cmds scheduled threads)
  "Create a fake backend seeded with CHATS, HISTORIES and extended data.
HISTORIES maps chat id to message plists.  RESPONDER, when non-nil, is called
with (BACKEND TEXT) after each send."
  (make-etaf-telega-backend-fake
   :chats (mapcar (lambda (chat)
                    (if (plist-member chat :can-post)
                        chat
                      (plist-put (copy-tree chat) :can-post t)))
                  chats)
   :histories (or histories (make-hash-table :test #'equal))
   :responder responder :sent nil :drafts (make-hash-table :test #'equal)
   :dormant dormant :members members :stickers stickers
   :folders folders
   :topics (or topics (make-hash-table :test #'equal))
   :pub-chats pub-chats
   :animations animations
   :bot-cmds bot-cmds
   :scheduled (or scheduled (make-hash-table :test #'equal))
   :threads (or threads (make-hash-table :test #'equal))))

(defconst etaf-telega-backend-fake-page-size 2
  "Messages per reported page, so tests can exercise pagination.")

(defun etaf-telega-backend-fake--page (backend chat-id start)
  "Return BACKEND's stored CHAT-ID messages from START, one page, newest first."
  (let* ((all (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (from (min start (length all)))
         (to (min (length all) (+ from etaf-telega-backend-fake-page-size))))
    (cl-subseq all from to)))

(defun etaf-telega-backend-fake--set-unread (backend chat-id unread)
  "Set CHAT-ID's stored unread count in BACKEND's chats."
  (setf (etaf-telega-backend-fake-chats backend)
        (cl-mapcar (lambda (chat)
                     (if (equal (plist-get chat :id) chat-id)
                         (plist-put (copy-tree chat) :unread unread)
                       chat))
                   (etaf-telega-backend-fake-chats backend))))

(defun etaf-telega-backend-fake--message-stamp (message)
  "Return MESSAGE's parsed `float-time' timestamp, or nil."
  (let ((date (plist-get message :date)))
    (when (and (stringp date) (not (string-empty-p date)))
      (let* ((raw (concat date " " (or (plist-get message :time) "00:00")))
             (parsed (parse-time-string raw)))
        (when (and (nth 3 parsed) (nth 4 parsed) (nth 5 parsed))
          (float-time (encode-time (list (or (nth 0 parsed) 0)
                                         (or (nth 1 parsed) 0)
                                         (or (nth 2 parsed) 0)
                                         (nth 3 parsed)
                                         (nth 4 parsed)
                                         (nth 5 parsed)
                                         nil -1 (nth 8 parsed)))))))))

;;;; Core methods

(cl-defmethod etaf-telega-backend-start ((backend etaf-telega-backend-fake)
                                         callbacks)
  "Seed CALLBACKS from BACKEND's fixed data."
  (setf (etaf-telega-backend-fake-callbacks backend) callbacks)
  (when-let* ((report (plist-get callbacks :status)))
    (funcall report "就绪"))
  (when-let* ((report (plist-get callbacks :me)))
    (funcall report (list :id 1 :name "Fixture" :username "fixture")))
  (when-let* ((report (plist-get callbacks :folders))
              (folders (etaf-telega-backend-fake-folders backend)))
    (funcall report (copy-tree folders)))
  (when-let* ((report (plist-get callbacks :chats)))
    (funcall report (copy-tree (etaf-telega-backend-fake-chats backend))))
  backend)

(cl-defmethod etaf-telega-backend-select ((backend etaf-telega-backend-fake)
                                          chat-id)
  "Open CHAT-ID, report its newest page and accept it as read."
  (setf (etaf-telega-backend-fake-chat-id backend) chat-id)
  (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                 :messages)))
    (funcall report (copy-tree (etaf-telega-backend-fake--page backend chat-id 0))))
  (etaf-telega-backend-fake--set-unread backend chat-id 0)
  (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                 :chats)))
    (funcall report (copy-tree (etaf-telega-backend-fake-chats backend))))
  chat-id)

(cl-defmethod etaf-telega-backend-history ((backend etaf-telega-backend-fake)
                                           &key before limit)
  "Report a page older than BEFORE in BACKEND's selected chat."
  (ignore limit)
  (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
         (all (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (index (if before
                    (1+ (or (cl-position before all
                                         :key (lambda (m) (plist-get m :id))
                                         :test #'equal)
                            -1))
                  0)))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :older)))
      (funcall report (copy-tree (etaf-telega-backend-fake--page backend chat-id index))))))

(cl-defmethod etaf-telega-backend-around ((backend etaf-telega-backend-fake)
                                          message-id &key limit)
  "Report the stored page around MESSAGE-ID in BACKEND's selected chat."
  (ignore limit)
  (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
         (all (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (index (cl-position message-id all
                             :key (lambda (m) (plist-get m :id))
                             :test #'equal))
         (start (and index
                     (max 0 (- index (1- etaf-telega-backend-fake-page-size))))))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :jump)))
      (funcall report
               (copy-tree (and start
                               (etaf-telega-backend-fake--page backend chat-id start)))))))

(cl-defmethod etaf-telega-backend-date-message ((backend etaf-telega-backend-fake)
                                                date)
  "Report the stored message nearest before DATE in BACKEND's selected chat."
  (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
         (all (gethash chat-id (etaf-telega-backend-fake-histories backend)))
         (found (cl-find-if
                 (lambda (message)
                   (let ((stamp (etaf-telega-backend-fake--message-stamp message)))
                     (and stamp (<= stamp date))))
                 all)))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :jump)))
      (funcall report (and found (copy-tree (list found)))))))

(cl-defmethod etaf-telega-backend-send ((backend etaf-telega-backend-fake)
                                        text &optional reply-to options)
  "Record TEXT and OPTIONS, then invoke BACKEND's responder."
  (push text (etaf-telega-backend-fake-sent backend))
  (push (list :text text :reply (plist-get reply-to :id) :options options)
        (etaf-telega-backend-fake-sends backend))
  (when reply-to
    (push (cons text (plist-get reply-to :id))
          (etaf-telega-backend-fake-replies backend)))
  (when-let* ((responder (etaf-telega-backend-fake-responder backend)))
    (funcall responder backend text))
  text)

(cl-defmethod etaf-telega-backend-edit ((backend etaf-telega-backend-fake)
                                        message text)
  "Replace MESSAGE's stored text with TEXT and report the result."
  (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
         (updated (copy-tree message)))
    (setf (plist-get updated :text) text
          (plist-get updated :edited) t)
    (puthash chat-id
             (cl-mapcar (lambda (item)
                          (if (equal (plist-get item :id) (plist-get message :id))
                              updated item))
                        (gethash chat-id (etaf-telega-backend-fake-histories backend)))
             (etaf-telega-backend-fake-histories backend))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :edited)))
      (funcall report (copy-tree updated)))
    text))

(cl-defmethod etaf-telega-backend-save-draft ((backend etaf-telega-backend-fake)
                                              chat-id text)
  "Record TEXT as CHAT-ID's draft and store it in the conversation."
  (puthash chat-id text (etaf-telega-backend-fake-drafts backend))
  (setf (etaf-telega-backend-fake-chats backend)
        (cl-mapcar (lambda (chat)
                     (if (equal (plist-get chat :id) chat-id)
                         (plist-put (copy-tree chat) :draft text)
                       chat))
                   (etaf-telega-backend-fake-chats backend)))
  (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                 :chats)))
    (funcall report (copy-tree (etaf-telega-backend-fake-chats backend))))
  text)

(cl-defmethod etaf-telega-backend-search-chats ((backend etaf-telega-backend-fake)
                                                query callback)
  "Report BACKEND's chats, and dormant ones, whose title matches QUERY."
  (let ((needle (downcase (string-trim (or query "")))))
    (funcall callback
             (copy-tree
              (cl-remove-if-not
               (lambda (chat)
                 (or (string-empty-p needle)
                     (string-search needle (downcase (or (plist-get chat :title) "")))
                     (string-search needle (downcase (or (plist-get chat :username) "")))))
               (append (etaf-telega-backend-fake-chats backend)
                       (etaf-telega-backend-fake-dormant backend)))))))

(cl-defmethod etaf-telega-backend-search-messages ((backend etaf-telega-backend-fake)
                                                   query callback)
  "Report BACKEND's stored messages whose text matches QUERY."
  (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
         (needle (downcase (string-trim (or query ""))))
         (messages (gethash chat-id (etaf-telega-backend-fake-histories backend))))
    (funcall callback
             (copy-tree
              (cl-remove-if-not
               (lambda (message)
                 (or (string-empty-p needle)
                     (string-search needle
                                    (downcase (or (plist-get message :text) "")))))
               messages)))))

(cl-defmethod etaf-telega-backend-pinned-message ((backend etaf-telega-backend-fake)
                                                  chat-id callback)
  "Report the pinned id BACKEND stores for CHAT-ID."
  (let ((chat (cl-find chat-id (append (etaf-telega-backend-fake-chats backend)
                                       (etaf-telega-backend-fake-dormant backend))
                       :key (lambda (item) (plist-get item :id))
                       :test #'equal)))
    (funcall callback (plist-get chat :pinned-id))))

(cl-defmethod etaf-telega-backend-send-file ((backend etaf-telega-backend-fake)
                                             _chat-id kind path caption options)
  "Record the file send for KIND at PATH and report a first progress step."
  (push (list :kind kind :path path :caption caption :options options)
        (etaf-telega-backend-fake-files backend))
  (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend) :upload)))
    (funcall report (list :name (file-name-nondirectory path) :progress 0.45)))
  path)

(cl-defmethod etaf-telega-backend-cancel-upload ((backend etaf-telega-backend-fake)
                                                 path)
  "Mark PATH's record in BACKEND as cancelled."
  (when-let* ((record (cl-find path (etaf-telega-backend-fake-files backend)
                               :key (lambda (item) (plist-get item :path))
                               :test #'equal)))
    (plist-put record :cancelled t))
  path)

(cl-defmethod etaf-telega-backend-search-members ((backend etaf-telega-backend-fake)
                                                  _chat-id query callback)
  "Report BACKEND's fixture members whose name or username matches QUERY."
  (let ((needle (downcase (string-trim (or query "")))))
    (funcall callback
             (cl-remove-if-not
              (lambda (member)
                (or (string-empty-p needle)
                    (string-prefix-p needle (downcase (or (plist-get member :name) "")))
                    (string-prefix-p needle
                                     (downcase (or (plist-get member :username) "")))))
              (copy-tree (etaf-telega-backend-fake-members backend))))))

(cl-defmethod etaf-telega-backend-search-stickers ((backend etaf-telega-backend-fake)
                                                   query callback)
  "Report BACKEND's fixture stickers matching QUERY by emoji or label."
  (let ((needle (downcase (string-trim (or query "")))))
    (funcall callback
             (cl-remove-if-not
              (lambda (sticker)
                (or (string-empty-p needle)
                    (string-search needle (downcase (or (plist-get sticker :emoji) "")))
                    (string-search needle (downcase (or (plist-get sticker :label) "")))))
              (copy-tree (etaf-telega-backend-fake-stickers backend))))))

(cl-defmethod etaf-telega-backend-send-sticker ((backend etaf-telega-backend-fake)
                                                _chat-id sticker)
  "Record the sticker send for STICKER's id."
  (push (list :kind 'sticker :path (plist-get sticker :id))
        (etaf-telega-backend-fake-files backend))
  (plist-get sticker :id))

(cl-defmethod etaf-telega-backend-stop ((_backend etaf-telega-backend-fake))
  "Fake backends own no connection.")

(cl-defmethod etaf-telega-backend-read ((backend etaf-telega-backend-fake)
                                        message-ids)
  "Accept MESSAGE-IDS as read in BACKEND's selected chat."
  (let ((chat-id (etaf-telega-backend-fake-chat-id backend)))
    (etaf-telega-backend-fake--set-unread backend chat-id 0)
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :read)))
      (funcall report (copy-sequence message-ids)))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :chats)))
      (funcall report (copy-tree (etaf-telega-backend-fake-chats backend))))
    message-ids))

(cl-defmethod etaf-telega-backend-react ((backend etaf-telega-backend-fake)
                                         message-id key)
  "Toggle KEY on MESSAGE-ID's stored reactions and report the message."
  (when-let* ((message (etaf-telega-backend-fake-message backend message-id)))
    (let* ((reactions (plist-get message :reactions))
           (old (cl-find key reactions :key (lambda (item) (plist-get item :key))
                         :test #'equal))
           (chosen (not (plist-get old :chosen)))
           (count (+ (or (plist-get old :count) 0) (if chosen 1 -1)))
           (item (list :key key :label (or (plist-get old :label) key)
                       :count count :chosen chosen))
           (updated (copy-tree message)))
      (setf (plist-get updated :reactions)
            (cond ((<= count 0) (remq old reactions))
                  (old (cl-substitute item old reactions))
                  (t (append reactions (list item)))))
      (etaf-telega-backend-fake-update backend updated)))
  key)

(cl-defmethod etaf-telega-backend-media ((backend etaf-telega-backend-fake)
                                         message-id callback)
  "Report MESSAGE-ID's stored full media, or its preview, as local."
  (let* ((message (etaf-telega-backend-fake-message backend message-id))
         (media (plist-get message :media)))
    (funcall callback 1.0 (or (plist-get media :full) (plist-get media :src)))))

(cl-defmethod etaf-telega-backend-native ((backend etaf-telega-backend-fake)
                                          command chat-id &optional message-id)
  "Record COMMAND on CHAT-ID and MESSAGE-ID instead of running it."
  (push (list command chat-id message-id)
        (etaf-telega-backend-fake-natives backend))
  command)

(cl-defmethod etaf-telega-backend-chat-candidates ((backend etaf-telega-backend-fake))
  "Return BACKEND's stored conversations as completable candidates."
  (mapcar (lambda (chat)
            (list :id (plist-get chat :id) :title (plist-get chat :title)))
          (etaf-telega-backend-fake-chats backend)))

(cl-defmethod etaf-telega-backend-ensure-chat ((_backend etaf-telega-backend-fake) id)
  "Return ID; a fake conversation is always available."
  id)

;;;; Extended methods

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
                   ('toggle-pin
                    (plist-put copy :pinned (not (plist-get copy :pinned))) (list copy))
                   ('toggle-muted
                    (plist-put copy :muted (not (plist-get copy :muted))) (list copy))
                   ('toggle-archive
                    (plist-put copy :archived (not (plist-get copy :archived))) (list copy))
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
            (cl-loop for opt in opts for pos from 0 collect
                     (let* ((idx (or (plist-get opt :index) pos))
                            (was (plist-get opt :chosen))
                            (now (and (memq idx option-ids) t))
                            (base (or (plist-get opt :voters) (plist-get opt :votes) 0))
                            (voters (+ base (cond ((and now (not was)) 1)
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

;;;; Fake test drivers

(defun etaf-telega-backend-fake-confirm-file (backend path)
  "Report the upload of PATH as accepted and append its message."
  (when-let* ((record (cl-find path (etaf-telega-backend-fake-files backend)
                               :key (lambda (item) (plist-get item :path))
                               :test #'equal)))
    (let* ((chat-id (etaf-telega-backend-fake-chat-id backend))
           (history (gethash chat-id (etaf-telega-backend-fake-histories backend)))
           (base (max (or (etaf-telega-backend-fake-next-sent-id backend) 0)
                      (or (cl-loop for message in history
                                   maximize (or (plist-get message :id) 0))
                          0)))
           (id (1+ base)))
      (setf (etaf-telega-backend-fake-next-sent-id backend) id)
      (let ((message (list :id id :outgoing t :sender "我" :time "" :date ""
                           :kind (if (eq (plist-get record :kind) 'document)
                                     'file
                                   (plist-get record :kind))
                           :text (or (plist-get record :caption) "")
                           :file (list :name (file-name-nondirectory path) :size 0))))
        (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                       :sent)))
          (funcall report message))))))

(defun etaf-telega-backend-fake-fail (backend text)
  "Report TEXT as a failed operation through BACKEND's error callback."
  (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                 :error)))
    (funcall report text)))

(defun etaf-telega-backend-fake-message (backend id)
  "Return BACKEND's stored message with ID, or nil."
  (cl-find id (gethash (etaf-telega-backend-fake-chat-id backend)
                       (etaf-telega-backend-fake-histories backend))
           :key (lambda (item) (plist-get item :id)) :test #'equal))

(defun etaf-telega-backend-fake-deliver (backend message)
  "Report MESSAGE as arriving in BACKEND's selected chat."
  (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                 :message)))
    (funcall report (copy-tree message))))

(defun etaf-telega-backend-fake-update (backend message)
  "Store MESSAGE in BACKEND's selected chat and report it as changed."
  (let ((chat-id (etaf-telega-backend-fake-chat-id backend)))
    (puthash chat-id
             (cl-mapcar (lambda (item)
                          (if (equal (plist-get item :id) (plist-get message :id))
                              message item))
                        (gethash chat-id (etaf-telega-backend-fake-histories backend)))
             (etaf-telega-backend-fake-histories backend))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :updated)))
      (funcall report (copy-tree message)))))

(defun etaf-telega-backend-fake-remove (backend id)
  "Remove message ID from BACKEND's selected chat and report the deletion."
  (let ((chat-id (etaf-telega-backend-fake-chat-id backend)))
    (puthash chat-id
             (cl-remove id (gethash chat-id (etaf-telega-backend-fake-histories backend))
                        :key (lambda (item) (plist-get item :id)) :test #'equal)
             (etaf-telega-backend-fake-histories backend))
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :deleted)))
      (funcall report id))))

(defun etaf-telega-backend-fake-complete (backend text)
  "Report TEXT as accepted by BACKEND, exactly like a server acknowledgement."
  (let* ((reply-id (cdr (assoc text (etaf-telega-backend-fake-replies backend))))
         (reply (and reply-id (etaf-telega-backend-fake-message backend reply-id)))
         (history (gethash (etaf-telega-backend-fake-chat-id backend)
                           (etaf-telega-backend-fake-histories backend)))
         (base (max (or (etaf-telega-backend-fake-next-sent-id backend) 0)
                    (or (cl-loop for message in history
                                 maximize (or (plist-get message :id) 0))
                        0)))
         (id (1+ base)))
    (setf (etaf-telega-backend-fake-next-sent-id backend) id)
    (when-let* ((report (plist-get (etaf-telega-backend-fake-callbacks backend)
                                   :sent)))
      (funcall report
               (append (list :id id
                             :outgoing t :sender "我"
                             :time (format-time-string "%H:%M")
                             :text text)
                       (when reply (list :reply reply)))))))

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

(provide 'etaf-telega-backend-fake)
;;; etaf-telega-backend-fake.el ends here
