;;; etaf-telega-nav.el --- Chat switching, search, media viewer & callbacks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Conversation opening and back navigation, list and in-chat search,
;; in-buffer media viewer, reactions and backend event callbacks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-telega-model)
(require 'etaf-telega-backend)
(require 'etaf-telega-format)
(require 'etaf-telega-runtime)
(require 'etaf-telega-compose)

(declare-function telega-msg-at "telega-msg" (&optional pos))
(declare-function telega-msg-open-content "telega-msg" (msg &optional clicked-p))

;;;; Open chat, back & swipe

(defun etaf-telega-open-chat (id)
  "Open the conversation with ID on the chat screen."
  (interactive (list (or (etaf-telega--row-at 'chat)
                         (when-let* ((sess (etaf-telega--find-session)))
                           (etaf-telega-model-cursor
                            (etaf-telega-session-model sess)))
                         (user-error "先把光标移到一个对话上"))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (backend (etaf-telega-session-backend session))
         (buffer (etaf-telega-session-buffer session))
         (chat (or (etaf-telega-model-chat-by-id model id)
                   (cl-find id (etaf-telega-model-search-results model)
                            :key (lambda (item) (plist-get item :id))
                            :test #'equal)
                   (user-error "没有这个对话：%s" id)))
         (previous (etaf-telega-model-chat model))
         (searching (etaf-telega-model-searching model)))
    (etaf-telega--cancel-pending-chat session)
    (when (etaf-text-input-active-p (etaf-telega--runtime buffer))
      (etaf-text-input-end t))
    (setf (etaf-telega-session-history-end session) nil
          (etaf-telega-session-older-pending session) nil
          (etaf-telega-session-history-retries session) 0
          (etaf-telega-session-jump-pending session) t
          (etaf-telega-session-jump-target session) nil)
    (etaf-telega--reset-input-history session)
    (etaf-batch
      (when searching
        (etaf-telega-model-add-recent model id)
        (etaf-telega-model-set-search model nil))
      (etaf-telega-model-set-popover model nil)
      (unless (equal (plist-get previous :id) id)
        (etaf-telega-model-set-chat-search model nil)
        (etaf-telega--save-draft (plist-get previous :id)
                                 (etaf-telega-model-draft model))
        (etaf-telega-model-set-draft model (or (plist-get chat :draft) "")))
      (etaf-telega-model-select model chat)
      (etaf-telega-model-set-cursor model id)
      (when etaf-telega-markdown-default
        (etaf-telega-model-set-send-option model 'markdown t))
      (etaf-telega--show-screen 'chat))
    (etaf-telega-backend-select backend id)
    (etaf-telega--refresh-pinned model id)
    (when (plist-get chat :is-forum)
      (etaf-telega-backend-topics
       backend id
       (lambda (topics)
         (when (and (etaf-telega--session-live-p session)
                    (equal (plist-get (etaf-telega-model-chat model) :id) id))
           (etaf-telega-model-set-topics model topics)))))
    (etaf-telega-backend-bot-commands
     backend id
     (lambda (cmds)
       (when (and (etaf-telega--session-live-p session)
                  (equal (plist-get (etaf-telega-model-chat model) :id) id))
         (etaf-telega-model-set-bot-commands model cmds))))
    id))

(defun etaf-telega-chat-with (id)
  "Open conversation ID, chosen by name when called interactively."
  (interactive
   (let* ((candidates (etaf-telega-backend-chat-candidates (etaf-telega--backend)))
          (counts (let ((table (make-hash-table :test #'equal)))
                    (dolist (item candidates)
                      (let ((name (etaf-telega--plain-text (or (plist-get item :title) "?"))))
                        (puthash name (1+ (gethash name table 0)) table)))
                    table))
          (names (mapcar (lambda (item)
                           (let ((name (etaf-telega--plain-text
                                        (or (plist-get item :title) "?"))))
                             (if (> (gethash name counts) 1)
                                 (format "%s (%s)" name
                                         (pcase (plist-get item :kind)
                                           ('group "群组") ('channel "频道")
                                           (_ "私聊")))
                               name)))
                         candidates)))
     (unless names (user-error "没有可用的会话"))
     (let ((choice (completing-read "会话：" names nil t)))
       (list (plist-get (nth (cl-position choice names :test #'equal)
                             candidates)
                        :id)))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (if (etaf-telega-model-chat-by-id model id)
        (etaf-telega-open-chat id)
      (etaf-telega-backend-ensure-chat (etaf-telega-session-backend session) id)
      (if (etaf-telega-model-chat-by-id model id)
          (etaf-telega-open-chat id)
        (etaf-telega--await-chat-async session id)
        nil))))

(defun etaf-telega-close-thread ()
  "Close the open comment thread and return to the main chat history."
  (interactive)
  (etaf-telega-model-set-thread (etaf-telega--model) nil))

(defun etaf-telega-chat-search-exit ()
  "Close the message search and show the whole history again."
  (interactive)
  (etaf-telega--end-editing)
  (let ((model (etaf-telega--model)))
    (etaf-batch
      (etaf-telega-model-set-chat-search model nil)
      (etaf-telega-model-set-chat-filter model 'all)
      (etaf-telega-model-set-chat-search-results model nil))))

(defun etaf-telega-back ()
  "Leave active chat subviews first, then leave the chat for the list."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (buffer (etaf-telega-session-buffer session)))
    (when (etaf-text-input-active-p (etaf-telega--runtime buffer))
      (etaf-text-input-end t))
    (cond
     ((etaf-telega-model-thread model)
      (etaf-telega-close-thread))
     ((etaf-telega-model-scheduled model)
      (etaf-telega-model-set-scheduled model nil))
     ((etaf-telega-model-chat-search model)
      (etaf-telega-chat-search-exit))
     (t
      (etaf-telega--save-current-draft)
      (etaf-telega--show-screen 'root)
      (or (and (etaf-telega-model-cursor model)
               (etaf-telega--focus-ref buffer
                                       (etaf-telega--ref 'chat
                                                         (etaf-telega-model-cursor model))))
          (with-current-buffer buffer (goto-char (point-min))))))))

(defun etaf-telega-swipe (direction)
  "Handle a two-finger swipe in DIRECTION, `left' or `right'."
  (let ((model (etaf-telega--model)))
    (unless (etaf-telega-model-viewer model)
      (if (eq (etaf-telega-model-screen model) 'chat)
          (when (eq direction 'right) (etaf-telega-back))
        (etaf-telega--step-filter (if (eq direction 'left) 1 -1))))))

;;;; List & in-chat search

(defun etaf-telega-search ()
  "Show the list search and begin typing its query (/ or s on the list)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (buffer (etaf-telega-session-buffer session))
         (runtime (etaf-telega--runtime buffer)))
    (unless (etaf-host-ref-position runtime 'telega-list-pane)
      (etaf-telega-back))
    (etaf-telega-model-set-search model t (etaf-telega-model-search model))
    (with-current-buffer buffer
      (etaf-text-input-begin runtime 'telega-search))))

(defun etaf-telega-search-exit ()
  "Leave the list search, clearing its query, and show the list again."
  (interactive)
  (etaf-telega--end-editing)
  (etaf-telega-model-set-search (etaf-telega--model) nil)
  (etaf-telega-model-set-search-results (etaf-telega--model) nil))

(defun etaf-telega--search-focused ()
  "Show the list search when its field begins editing."
  (let ((model (etaf-telega--model)))
    (unless (etaf-telega-model-searching model)
      (etaf-telega-model-set-search model t (etaf-telega-model-search model)))))

(defun etaf-telega--run-list-search (session query kind)
  "Dispatch backend search for QUERY under search tab KIND."
  (unless (string-empty-p (string-trim query))
    (let ((model (etaf-telega-session-model session))
          (backend (etaf-telega-session-backend session))
          (token query))
      (pcase kind
        ('public
         (etaf-telega-backend-search-public-chats
          backend query
          (lambda (chats)
            (when (and (etaf-telega--session-live-p session)
                       (equal token (etaf-telega-model-search model)))
              (etaf-telega-model-set-search-results model chats)))))
        ('messages
         (etaf-telega-backend-search-global-messages
          backend query
          (lambda (items)
            (when (and (etaf-telega--session-live-p session)
                       (equal token (etaf-telega-model-search model)))
              (etaf-telega-model-set-search-messages model items)))))
        (_
         (etaf-telega-backend-search-chats
          backend query
          (lambda (chats)
            (when (and (etaf-telega--session-live-p session)
                       (equal token (etaf-telega-model-search model)))
              (etaf-telega-model-set-search-results model chats)))))))))

(defun etaf-telega--search-changed (query)
  "Track QUERY and ask the backend for conversations or messages matching it."
  (when-let* ((session (etaf-telega--find-session))
              (model (etaf-telega-session-model session)))
    (let ((kind (etaf-value (plist-get model :search-kind))))
      (etaf-batch
        (etaf-telega-model-set-search model t query)
        (etaf-telega-model-set-search-results model nil)
        (etaf-telega-model-set-search-messages model nil))
      (etaf-telega--run-list-search session query kind))))

(defun etaf-telega--search-submit (_query)
  "Open the first conversation or global message the list search shows."
  (let* ((model (etaf-telega--model))
         (kind (etaf-value (plist-get model :search-kind))))
    (if (eq kind 'messages)
        (if-let* ((first (car (etaf-telega-model-search-messages model))))
            (progn
              (etaf-telega-open-chat (plist-get first :chat-id))
              (when-let* ((mid (plist-get (plist-get first :message) :id)))
                (etaf-telega-show-message mid)))
          (message "没有匹配的消息"))
      (if-let* ((id (car (etaf-telega--visible-chat-ids))))
          (etaf-telega-open-chat id)
        (message "没有匹配的对话")))))

(defun etaf-telega--search-cancelled (_query)
  "Leave the list search after its field was cancelled."
  (etaf-telega-model-set-search (etaf-telega--model) nil)
  (etaf-telega-model-set-search-results (etaf-telega--model) nil))

(defun etaf-telega--search-kind-select (kind)
  "Narrow the list search to conversations or messages of KIND."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (etaf-batch
      (etaf-telega-model-set-search-kind model kind)
      (etaf-telega-model-set-search-results model nil)
      (etaf-telega-model-set-search-messages model nil))
    (etaf-telega--run-list-search session (etaf-telega-model-search model) kind)))

(defun etaf-telega-search-clear-recent ()
  "Forget the recently opened search results."
  (interactive)
  (etaf-telega-model-clear-recent (etaf-telega--model)))

(defun etaf-telega-chat-search ()
  "Search the open conversation's loaded messages, typing the query (/)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (buffer (etaf-telega-session-buffer session)))
    (unless (etaf-telega-model-chat model)
      (user-error "先打开一个对话"))
    (unless (etaf-telega-model-chat-search model)
      (etaf-telega-model-set-chat-search model ""))
    (with-current-buffer buffer
      (etaf-text-input-begin (etaf-telega--runtime buffer)
                             'telega-chat-search))))

(defun etaf-telega--chat-search-cancelled (_query)
  "Close the message search after its field was cancelled."
  (let ((model (etaf-telega--model)))
    (etaf-batch
      (etaf-telega-model-set-chat-search model nil)
      (etaf-telega-model-set-chat-filter model 'all)
      (etaf-telega-model-set-chat-search-results model nil))))

(defun etaf-telega--chat-search-changed (query)
  "Track the message search QUERY and ask the backend for matches."
  (when-let* ((session (etaf-telega--find-session))
              (model (etaf-telega-session-model session))
              (backend (etaf-telega-session-backend session)))
    (let ((filter (etaf-telega-model-chat-filter model)))
      (etaf-batch
        (etaf-telega-model-set-chat-search model query)
        (etaf-telega-model-set-chat-search-results model nil))
      (when (or (not (string-empty-p (string-trim query)))
                (not (eq filter 'all)))
        (let ((token query))
          (if (eq filter 'all)
              (etaf-telega-backend-search-messages
               backend query
               (lambda (messages)
                 (when (and (etaf-telega--session-live-p session)
                            (equal token (etaf-telega-model-chat-search model)))
                   (etaf-telega-model-set-chat-search-results model messages))))
            (etaf-telega-backend-search-messages-filtered
             backend query filter
             (lambda (messages)
               (when (and (etaf-telega--session-live-p session)
                          (equal token (etaf-telega-model-chat-search model))
                          (eq filter (etaf-telega-model-chat-filter model)))
                 (etaf-telega-model-set-chat-search-results model messages))))))))))

;;;; Media viewer & reactions

(defun etaf-telega--open-content ()
  "Open the content of Telega's message at point like clicking it."
  (telega-msg-open-content (telega-msg-at (point)) t))

(defconst etaf-telega--viewable-kinds
  '(photo video video-note animation sticker voice audio)
  "Message kinds the in-buffer media viewer shows.")

(defun etaf-telega--media-ids ()
  "Return the ids of the open chat's viewable messages, oldest first."
  (cl-loop for message in (etaf-telega-model-messages (etaf-telega--model))
           when (and (memq (plist-get message :kind) etaf-telega--viewable-kinds)
                     (or (plist-get message :media)
                         (memq (plist-get message :kind) '(voice audio))))
           collect (plist-get message :id)))

(defun etaf-telega--show-media (message &optional source progress)
  "Show MESSAGE's media in the viewer, playing SOURCE once it is local."
  (let* ((model (etaf-telega--model))
         (id (plist-get message :id))
         (media (plist-get message :media))
         (video (memq (plist-get message :kind) '(video animation)))
         (audio (memq (plist-get message :kind) '(voice audio)))
         (ids (etaf-telega--media-ids))
         (index (cl-position id ids :test #'equal)))
    (etaf-telega-model-set-viewer
     model
     (list :id id
           :kind (cond ((and video source) 'video)
                       (audio 'audio)
                       (t 'image))
           :src (or source (plist-get media :src))
           :full (and source t)
           :duration (plist-get message :duration)
           :size (and (plist-get media :width) (plist-get media :height)
                      (cons (plist-get media :width) (plist-get media :height)))
           :title (etaf-telega--plain-text (or (plist-get message :sender) ""))
           :subtitle (concat (string-trim
                              (concat (or (plist-get message :date) "") " "
                                      (or (plist-get message :time) "")))
                             (if (and (not source) progress)
                                 (format " · 正在下载 %d%%" (round (* 100 progress)))
                               ""))
           :caption (let ((text (plist-get message :text)))
                      (and text (not (string-empty-p text)) text))
           :previous (and index (> index 0))
           :next (and index (< index (1- (length ids))))))))

(defun etaf-telega-open-media (id)
  "Preview message ID's photo or sticker, or play its video or audio."
  (interactive (list (or (etaf-telega--row-at 'message)
                         (user-error "先把光标移到一条消息上"))))
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (backend (etaf-telega-session-backend session))
         (message (or (etaf-telega-model-message-by-id model id)
                      (user-error "没有这条消息：%s" id))))
    (if (and (memq (plist-get message :kind) etaf-telega--viewable-kinds)
             (or (plist-get message :media)
                 (memq (plist-get message :kind) '(voice audio))))
        (progn
          (etaf-telega-model-set-selected model id)
          (etaf-telega--show-media message)
          (etaf-telega-backend-media
           backend id
           (lambda (progress source)
             (when-let* (((etaf-telega--session-live-p session))
                         ((equal (plist-get (etaf-telega-model-viewer model) :id) id))
                         (current (etaf-telega-model-message-by-id model id)))
               (etaf-telega--with-session session
                 (etaf-telega--show-media current source progress))))))
      (etaf-telega-backend-native
       backend
       (lambda () (interactive) (etaf-telega--open-content))
       (plist-get (etaf-telega-model-chat model) :id)
       id))))

(defun etaf-telega--viewer-step (delta)
  "Show the viewable message DELTA steps from the viewer's message."
  (when-let* ((viewer (etaf-telega-model-viewer (etaf-telega--model)))
              (ids (etaf-telega--media-ids))
              (index (cl-position (plist-get viewer :id) ids :test #'equal))
              ((< -1 (+ index delta) (length ids))))
    (etaf-telega-open-media (nth (+ index delta) ids))))

(defun etaf-telega-close-media ()
  "Close the media viewer and return to the message it showed."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (id (plist-get (etaf-telega-model-viewer model) :id)))
    (etaf-telega-model-set-viewer model nil)
    (when id
      (etaf-telega--goto-ref (etaf-telega-session-buffer session)
                             (etaf-telega--ref 'message id)))))

(defun etaf-telega-react (id key)
  "Toggle reaction KEY on message ID."
  (interactive
   (let ((id (or (etaf-telega--row-at 'message)
                 (user-error "先把光标移到一条消息上"))))
     (list id (completing-read "表情：" (mapcar #'car etaf-telega-reaction-choices)
                               nil t))))
  (etaf-telega-backend-react (etaf-telega--backend) id key))

;;;; Backend callbacks

(defun etaf-telega--on-messages (messages)
  "Show MESSAGES, newest first, as the open chat's newest page."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (etaf-telega-model-set-messages model (reverse messages))
    (cond
     ((and (null messages)
           (< (etaf-telega-session-history-retries session)
              etaf-telega--history-retry-limit))
      (cl-incf (etaf-telega-session-history-retries session))
      (etaf-telega--retry #'etaf-telega-backend-select
                          (etaf-telega-session-backend session)
                          (plist-get (etaf-telega-model-chat model) :id)))
     (t
      (setf (etaf-telega-session-history-end session) (null messages))
      (when (etaf-telega-session-jump-pending session)
        (setf (etaf-telega-session-jump-pending session) nil)
        (etaf-telega--show-newest)
        (etaf-telega--goto-ref (etaf-telega-session-buffer session) 'telega-composer))
      (etaf-telega--schedule-fill)))))

(defun etaf-telega--on-older (messages)
  "Prepend the older MESSAGES page, newest first."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (setf (etaf-telega-session-older-pending session) nil)
    (cond
     (messages
      (let ((before-count (length (etaf-telega-model-messages model))))
        (setf (etaf-telega-session-history-retries session) 0)
        (etaf-telega--keeping-view
         (lambda ()
           (etaf-telega-model-prepend-messages model (reverse messages))))
        (if (> (length (etaf-telega-model-messages model)) before-count)
            (etaf-telega--schedule-fill)
          (setf (etaf-telega-session-history-end session) t))))
     ((< (etaf-telega-session-history-retries session)
         etaf-telega--history-retry-limit)
      (cl-incf (etaf-telega-session-history-retries session))
      (etaf-telega--retry #'etaf-telega-load-more))
     (t (setf (etaf-telega-session-history-end session) t)))))

(defun etaf-telega--on-jump (messages)
  "Merge the MESSAGES page loaded around a requested message and select it."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (target (etaf-telega-session-jump-target session))
         (id (if (eq target t) (plist-get (car messages) :id) target)))
    (when messages
      (etaf-telega-model-prepend-messages model (reverse messages)))
    (when (or target messages)
      (setf (etaf-telega-session-jump-target session) nil)
      (if (and id (etaf-telega-model-message-by-id model id))
          (progn
            (etaf-telega-model-set-selected model id)
            (etaf-telega--goto-ref (etaf-telega-session-buffer session)
                                   (etaf-telega--ref 'message id)))
        (etaf-telega-model-set-status model "没有找到这条消息")))))

(defun etaf-telega--on-updated (message)
  "Replace MESSAGE's copy and refresh a viewer still showing its preview."
  (let ((model (etaf-telega--model)))
    (etaf-telega-model-replace-message model message)
    (let ((viewer (etaf-telega-model-viewer model)))
      (when (and viewer (equal (plist-get viewer :id) (plist-get message :id))
                 (not (plist-get viewer :full)))
        (etaf-telega--show-media message)))))

(defun etaf-telega--callbacks (session)
  "Return backend callbacks that update SESSION while it is live."
  (let ((model (etaf-telega-session-model session)))
    (cl-labels ((report (function &rest arguments)
                  (lambda (value)
                    (when (etaf-telega--session-live-p session)
                      (etaf-telega--with-session session
                        (condition-case error
                            (apply function (append arguments (list value)))
                          ((error quit)
                           (etaf-telega--report-callback-failure error session)))))))
                (finish-compose (message)
                  (when (or (equal (etaf-telega-model-draft model)
                                   (plist-get message :text))
                            (equal (etaf-telega-model-draft model)
                                   (etaf-telega-session-submitted-text session)))
                    (etaf-telega-model-set-draft model ""))
                  (setf (etaf-telega-session-submitted-text session) nil)
                  (etaf-telega--save-draft
                   (plist-get (etaf-telega-model-chat model) :id) "")
                  (when (etaf-telega-model-upload model)
                    (etaf-telega-model-set-upload model nil)
                    (etaf-telega-model-set-status model "就绪"))
                  (etaf-telega-model-set-compose model nil)))
      (list :status (report (lambda (status)
                              (etaf-telega-model-set-status
                               model (etaf-telega--clip-text status))))
            :me (report #'etaf-telega-model-set-me model)
            :chats (report (lambda (chats)
                             (etaf-telega-model-set-chats model chats)
                             (when-let* ((pending (etaf-telega-session-pending-chat-id session))
                                         ((etaf-telega-model-chat-by-id model pending)))
                               (etaf-telega--cancel-pending-chat session)
                               (etaf-telega-open-chat pending))))
            :folders (report #'etaf-telega-model-set-folders model)
            :actions (report (lambda (event)
                               (etaf-telega-model-set-chat-action
                                model (plist-get event :chat-id)
                                (plist-get event :label))))
            :outbox-read (report (lambda (event)
                                   (when (equal (plist-get event :chat-id)
                                                (plist-get (etaf-telega-model-chat model) :id))
                                     (etaf-telega-model-mark-outbox-read
                                      model (plist-get event :up-to-id)))))
            :pinned (report (lambda (msgs)
                              (etaf-telega-model-set-pinned-messages model msgs)))
            :messages (report #'etaf-telega--on-messages)
            :older (report #'etaf-telega--on-older)
            :sent (report (lambda (message)
                            (etaf-telega--remember-input
                             (plist-get (etaf-telega-model-chat model) :id)
                             (plist-get message :text))
                            (etaf-batch
                              (finish-compose message)
                              (if-let* ((thread (etaf-telega-model-thread model)))
                                  (etaf-telega-model-set-thread
                                   model
                                   (list :root (plist-get thread :root)
                                         :messages (append (plist-get thread :messages)
                                                           (list message))))
                                (etaf-telega-model-append-message model message)))
                            (etaf-telega--show-newest)))
            :edited (report (lambda (message)
                              (etaf-batch
                                (finish-compose message)
                                (etaf-telega-model-replace-message model message))))
            :updated (report #'etaf-telega--on-updated)
            :jump (report #'etaf-telega--on-jump)
            :upload (report (lambda (event) (etaf-telega--on-upload model event)))
            :deleted (report #'etaf-telega-model-remove-message model)
            :message (report #'etaf-telega-model-append-message model)
            :error (report (lambda (text)
                             (setf (etaf-telega-session-older-pending session) nil)
                             (when (etaf-telega-model-upload model)
                               (etaf-telega-model-set-upload model nil))
                             (etaf-telega-model-set-status
                              model (format "错误：%s"
                                            (etaf-telega--clip-text
                                             (replace-regexp-in-string
                                              "\\`telega error=[0-9]+: " ""
                                              (or text "")))))))))))

(provide 'etaf-telega-nav)
;;; etaf-telega-nav.el ends here
