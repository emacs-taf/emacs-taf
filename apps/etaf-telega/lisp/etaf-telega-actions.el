;;; etaf-telega-actions.el --- First-class Telegram actions for etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; First-class Telegram commands that run through the backend capability
;; contract so they work identically against live Telega and the offline fake
;; backend: chat actions, sorting, folders, Saved Messages, fast navigation,
;; message copy/link/forward/delete/pin/save/translate, multi-select marks,
;; spoilers, jump-back, polls, inline keyboards, comment threads, forum topics,
;; scheduled messages, media-filtered search, saved animations, clipboard
;; image paste, `t.me/' link handling and details pane tabs.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-telega-model)
(require 'etaf-telega-backend)
(require 'etaf-telega-backend-ext)

(defvar etaf-telega--model)
(defvar etaf-telega--backend)
(defvar etaf-telega--buffer)
(defvar etaf-telega--jump-target)
(defvar etaf-telega--history-end)
(defvar etaf-telega--older-pending)
(defvar etaf-telega--history-retries)
(defvar etaf-telega-translate-language)
(defvar etaf-telega-filters)

(declare-function etaf-telega--model "etaf-telega-app" ())
(declare-function etaf-telega--runtime "etaf-telega-app" (buffer))
(declare-function etaf-telega--row-at "etaf-telega-app" (kind &optional buffer))
(declare-function etaf-telega--focus-ref "etaf-telega-app" (buffer ref))
(declare-function etaf-telega--goto-ref "etaf-telega-app" (buffer ref))
(declare-function etaf-telega--ref "etaf-telega-views" (kind id))
(declare-function etaf-telega--plain-text "etaf-telega-views" (text))
(declare-function etaf-telega--list-chats "etaf-telega-views" (model))
(declare-function etaf-telega--message-at-point "etaf-telega-app" ())
(declare-function etaf-telega--set-composer "etaf-telega-app" (text))
(declare-function etaf-telega--popover-open "etaf-telega-app" (kind title items))
(declare-function etaf-telega--report-callback-failure "etaf-telega-app" (error))
(declare-function etaf-telega--can-post-p "etaf-telega-app" (chat))
(declare-function etaf-telega--no-post-text "etaf-telega-app" (chat))
(declare-function etaf-telega-open-chat "etaf-telega-app" (id))
(declare-function etaf-telega-show-message "etaf-telega-app" (id))
(declare-function etaf-telega-compose "etaf-telega-app" ())
(declare-function etaf-telega-send "etaf-telega-app" (text))
(declare-function etaf-telega-send-file-as "etaf-telega-app" (kind path))
(declare-function etaf-telega-select-filter "etaf-telega-app" (key))
(declare-function etaf-telega-reload-chat "etaf-telega-app" ())
(declare-function etaf-telega-toggle-details "etaf-telega-app" ())

;;;; Constants

(defconst etaf-telega--sort-choices
  '((default . "默认（最近活动）")
    (unread . "未读优先")
    (title . "按名称")
    (members . "按成员数"))
  "Chat list sort modes as (KEY . LABEL).")

(defconst etaf-telega--chat-filter-choices
  '((all . "全部")
    (photo . "图片")
    (video . "视频")
    (file . "文件")
    (link . "链接")
    (voice . "语音")
    (audio . "音频")
    (pinned . "置顶"))
  "In-chat media filter choices as (KEY . LABEL).")

(defconst etaf-telega--details-tabs
  '((overview . "概览")
    (media . "媒体")
    (files . "文件")
    (links . "链接")
    (members . "成员"))
  "Details pane tabs as (KEY . LABEL).")

;;;; Internal helpers

(defun etaf-telega--target-chat-id (&optional chat-id)
  "Return CHAT-ID, the chat row under point, the list cursor, or the open chat."
  (let ((model (etaf-telega--model)))
    (or chat-id
        (etaf-telega--row-at 'chat)
        (and (eq (etaf-telega-model-screen model) 'chat)
             (plist-get (etaf-telega-model-chat model) :id))
        (etaf-telega-model-cursor model)
        (user-error "先把光标移到一个对话上"))))

(defun etaf-telega--active-messages (model)
  "Return the message list currently shown in MODEL's chat pane."
  (cond
   ((etaf-telega-model-thread model)
    (let ((thread (etaf-telega-model-thread model)))
      (delq nil (cons (plist-get thread :root) (plist-get thread :messages)))))
   ((etaf-telega-model-scheduled model)
    (plist-get (etaf-telega-model-scheduled model) :messages))
   (t (etaf-telega-model-messages model))))

(defun etaf-telega--message-by-id-anywhere (model id)
  "Return message ID from MODEL's active view or loaded history."
  (or (cl-find id (etaf-telega--active-messages model)
               :key (lambda (m) (plist-get m :id)) :test #'equal)
      (etaf-telega-model-message-by-id model id)))

(defun etaf-telega--target-message-ids (model &optional message-id)
  "Return list of target message ids: MESSAGE-ID, marked ids, or point message."
  (cond
   (message-id (list message-id))
   ((etaf-telega-model-marks model)
    (copy-sequence (etaf-telega-model-marks model)))
   (t
    (let ((msg (etaf-telega--message-at-point)))
      (list (plist-get msg :id))))))

(defun etaf-telega--read-chat-id (prompt)
  "Prompt for a target chat id using PROMPT."
  (let* ((candidates (etaf-telega-backend-chat-candidates etaf-telega--backend))
         (names (mapcar (lambda (c)
                          (format "%s [%s]"
                                  (etaf-telega--plain-text (or (plist-get c :title) "?"))
                                  (plist-get c :id)))
                        candidates)))
    (unless names (user-error "没有可用的目标会话"))
    (let ((choice (completing-read prompt names nil t)))
      (plist-get (nth (cl-position choice names :test #'equal) candidates) :id))))

(defun etaf-telega--chat-has-unread-p (chat)
  "Return non-nil when CHAT has unread messages, mentions, or unread mark."
  (or (> (or (plist-get chat :unread) 0) 0)
      (> (or (plist-get chat :mention) 0) 0)
      (plist-get chat :marked-unread)))

(defun etaf-telega--jump-next-chat-matching (pred empty-msg)
  "Move cursor to the next visible chat matching PRED, or signal EMPTY-MSG."
  (let* ((model (etaf-telega--model))
         (chats (etaf-telega--list-chats model))
         (ids (mapcar (lambda (chat) (plist-get chat :id)) chats))
         (current (or (etaf-telega--row-at 'chat) (etaf-telega-model-cursor model)))
         (start (or (cl-position current ids :test #'equal) -1))
         (target (cl-loop for offset from 1 to (length ids)
                          for id = (nth (mod (+ start offset) (length ids)) ids)
                          for chat = (cl-find id chats
                                              :key (lambda (item) (plist-get item :id))
                                              :test #'equal)
                          when (and chat (funcall pred chat))
                          return id)))
    (unless target (user-error "%s" empty-msg))
    (etaf-telega-model-set-cursor model target)
    (etaf-telega--focus-ref (current-buffer) (etaf-telega--ref 'chat target))
    target))

;;;; Chat list actions, sorting, folders & fastnav

(defun etaf-telega-refresh ()
  "Refresh the conversation list and request additional chats from backend."
  (interactive)
  (let ((model (etaf-telega--model)))
    (etaf-telega-model-set-status model "正在刷新会话列表…")
    (etaf-telega-backend-load-chats etaf-telega--backend 50)
    (etaf-telega-model-set-status model "就绪")))

(defun etaf-telega-load-more-chats (&optional limit)
  "Load LIMIT more conversations from the backend (M-> on the list)."
  (interactive "P")
  (let ((model (etaf-telega--model))
        (count (if (numberp limit) limit 50)))
    (etaf-telega-model-set-status model "正在加载更多会话…")
    (etaf-telega-backend-load-chats etaf-telega--backend count)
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
  (let* ((model (etaf-telega--model))
         (id (or (etaf-telega-backend-saved-chat-id etaf-telega--backend)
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
  (let ((id (etaf-telega--target-chat-id chat-id)))
    (etaf-telega-backend-chat-action etaf-telega--backend id 'toggle-pin)))

(defun etaf-telega-chat-toggle-muted (&optional chat-id)
  "Toggle muted notification state on CHAT-ID or the chat under point (M)."
  (interactive)
  (let ((id (etaf-telega--target-chat-id chat-id)))
    (etaf-telega-backend-chat-action etaf-telega--backend id 'toggle-muted)))

(defun etaf-telega-chat-toggle-archive (&optional chat-id)
  "Toggle archived state on CHAT-ID or the chat under point (A)."
  (interactive)
  (let ((id (etaf-telega--target-chat-id chat-id)))
    (etaf-telega-backend-chat-action etaf-telega--backend id 'toggle-archive)))

(defun etaf-telega-chat-toggle-read (&optional chat-id)
  "Toggle read/unread mark on CHAT-ID or the chat under point (M-r)."
  (interactive)
  (let ((id (etaf-telega--target-chat-id chat-id)))
    (etaf-telega-backend-chat-action etaf-telega--backend id 'toggle-read)))

(defun etaf-telega-chat-actions ()
  "Open Layer 3 inline action strip for the chat or message row under point."
  (interactive)
  (let* ((model (etaf-telega--model))
         (runtime (etaf-telega--runtime etaf-telega--buffer))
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
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (id (or message-id (plist-get (etaf-telega--message-at-point) :id))))
    (etaf-telega-backend-message-link
     etaf-telega--backend (plist-get chat :id) id
     (lambda (link)
       (when (eq model etaf-telega--model)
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
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (ids (etaf-telega--target-message-ids model))
         (target (or to-chat-id (etaf-telega--read-chat-id "转发到会话："))))
    (etaf-telega-backend-forward etaf-telega--backend (plist-get chat :id)
                                 ids target send-copy)
    (etaf-telega-model-set-marks model nil)
    (etaf-telega-model-set-status model (format "已转发 %d 条消息" (length ids)))))

(defun etaf-telega-delete-message (&optional revoke no-confirm)
  "Delete marked messages or the message under point (d / DEL).
REVOKE non-nil removes for everyone.  Interactively confirms first unless
NO-CONFIRM is non-nil."
  (interactive (list current-prefix-arg nil))
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (ids (etaf-telega--target-message-ids model))
         (prompt (format "删除 %d 条消息%s？" (length ids)
                         (if revoke "（双方同时删除）" ""))))
    (when (or no-confirm (not (called-interactively-p 'interactive))
              (yes-or-no-p prompt))
      (etaf-telega-backend-delete etaf-telega--backend (plist-get chat :id)
                                  ids (if (null revoke) t revoke))
      (etaf-telega-model-set-marks model nil)
      (etaf-telega-model-set-status model (format "已删除 %d 条消息" (length ids))))))

(defun etaf-telega-pin-message (&optional message-id silent)
  "Toggle pin state on MESSAGE-ID or the message under point (^)."
  (interactive (list nil current-prefix-arg))
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id))
         (unpin-p (and (plist-get msg :pinned) t)))
    (etaf-telega-backend-pin etaf-telega--backend (plist-get chat :id) id unpin-p silent)
    (etaf-telega-model-set-status model (if unpin-p "已取消置顶" "已置顶消息"))
    (etaf-telega--refresh-pinned model (plist-get chat :id))))

(defun etaf-telega-save-media (&optional message-id dest)
  "Save media file of MESSAGE-ID or message under point to DEST (s)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id))
         (file-info (plist-get msg :file)))
    (etaf-telega-model-set-status model "正在准备媒体文件…")
    (etaf-telega-backend-media
     etaf-telega--backend id
     (lambda (_progress source)
       (when (and (eq model etaf-telega--model) (stringp source) (file-exists-p source))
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
  (let* ((model (etaf-telega--model))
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
          (etaf-telega--focus-ref etaf-telega--buffer (etaf-telega--ref 'message id)))
      (etaf-telega-model-set-status model "正在翻译消息…")
      (etaf-telega-backend-translate
       etaf-telega--backend (plist-get chat :id) id lang
       (lambda (translated)
         (when (eq model etaf-telega--model)
           (etaf-batch
             (etaf-telega-model-set-status model "就绪")
             (if (and (stringp translated) (not (string-empty-p translated)))
                 (etaf-telega-model-set-translation model id translated t)
               (etaf-telega-model-set-status model "无法翻译该消息")))
           (etaf-telega--focus-ref etaf-telega--buffer (etaf-telega--ref 'message id))))))))

;;;; Multi-select marks, spoilers & jump history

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

(defun etaf-telega--refresh-pinned (model chat-id)
  "Fetch pinned messages of CHAT-ID and store them in MODEL."
  (when (and model chat-id)
    (etaf-telega-backend-pinned-messages
     etaf-telega--backend chat-id
     (lambda (msgs)
       (when (and (eq model etaf-telega--model)
                  (equal (plist-get (etaf-telega-model-chat model) :id) chat-id))
         (etaf-telega-model-set-pinned-messages model msgs))))))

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

;;;; Polls & inline/reply keyboard markup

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
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话"))))
    (etaf-telega-backend-vote-poll etaf-telega--backend (plist-get chat :id)
                                   message-id option-ids)))

(defun etaf-telega-stop-poll (&optional message-id)
  "Close the open poll on MESSAGE-ID or the message under point."
  (interactive)
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point))))
    (unless (plist-get msg :poll)
      (user-error "这条消息不是投票"))
    (etaf-telega-backend-stop-poll etaf-telega--backend (plist-get chat :id)
                                   (plist-get msg :id))))

(defun etaf-telega-send-poll (question options &optional anonymous multiple)
  "Create and send a poll with QUESTION and OPTIONS to the open chat."
  (interactive
   (let* ((q (string-trim (read-string "投票问题：")))
          (raw (read-string "选项（用英文逗号 , 分隔，至少 2 项）："))
          (opts (cl-remove-if #'string-empty-p
                              (mapcar #'string-trim (split-string raw ","))))
          (anon (y-or-n-p "匿名投票？"))
          (mult (y-or-n-p "允许多选？")))
     (list q opts anon mult)))
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话"))))
    (unless (etaf-telega--can-post-p chat)
      (user-error "%s" (etaf-telega--no-post-text chat)))
    (when (string-empty-p (string-trim (or question "")))
      (user-error "投票问题不能为空"))
    (when (< (length options) 2)
      (user-error "投票至少需要 2 个选项"))
    (etaf-telega-backend-send-poll
     etaf-telega--backend (plist-get chat :id) question options
     (list :anonymous anonymous :multiple multiple))))

(defun etaf-telega-press-markup (message-id button)
  "Activate inline or reply keyboard BUTTON on MESSAGE-ID."
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (kind (plist-get button :kind))
         (data (plist-get button :data)))
    (pcase kind
      ('url (etaf-telega-open-link (plist-get button :url)))
      ('callback
       (etaf-telega-model-set-status model "正在响应按钮…")
       (etaf-telega-backend-callback-query
        etaf-telega--backend (plist-get chat :id) message-id data
        (lambda (answer)
          (when (eq model etaf-telega--model)
            (let ((text (if (and (stringp answer) (not (string-empty-p answer)))
                            answer
                          "已完成")))
              (etaf-telega-model-set-status model text)
              (message "%s" text))))))
      ('switch
       (etaf-telega--set-composer (or data "")))
      ('text
       (etaf-telega-send (or (plist-get button :text) "")))
      (_ (message "%s" (or (plist-get button :text) ""))))))

;;;; Comment threads, forum topics, scheduled messages & media filter

(defun etaf-telega-open-thread (&optional message-id)
  "Open the comment thread of MESSAGE-ID or the message under point (C)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话")))
         (msg (if message-id
                  (or (etaf-telega--message-by-id-anywhere model message-id)
                      (user-error "没有这条消息：%s" message-id))
                (etaf-telega--message-at-point)))
         (id (plist-get msg :id)))
    (etaf-telega-model-set-status model "正在加载评论串…")
    (etaf-telega-backend-thread
     etaf-telega--backend (plist-get chat :id) id
     (lambda (replies)
       (when (eq model etaf-telega--model)
         (etaf-batch
           (etaf-telega-model-set-scheduled model nil)
           (etaf-telega-model-set-thread
            model (list :root msg :messages (reverse replies)))
           (etaf-telega-model-set-status model "就绪")))))))

(defun etaf-telega-close-thread ()
  "Close the open comment thread and return to the main chat history."
  (interactive)
  (let ((model (etaf-telega--model)))
    (etaf-telega-model-set-thread model nil)))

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
  (let* ((model (etaf-telega--model))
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
           etaf-telega--backend (plist-get chat :id) topic-id
           :limit 30
           :callback (lambda (msgs)
                       (when (eq model etaf-telega--model)
                         (etaf-batch
                           (etaf-telega-model-reset-messages model (reverse msgs))
                           (etaf-telega-model-set-status model "就绪"))))))
      (etaf-telega-reload-chat))))

(defun etaf-telega-toggle-scheduled ()
  "Toggle scheduled messages view for the open conversation (C-c S)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (chat (or (etaf-telega-model-chat model) (user-error "先打开一个对话"))))
    (if (etaf-telega-model-scheduled model)
        (etaf-telega-model-set-scheduled model nil)
      (etaf-telega-model-set-status model "正在加载定时消息…")
      (etaf-telega-backend-scheduled
       etaf-telega--backend (plist-get chat :id)
       (lambda (msgs)
         (when (eq model etaf-telega--model)
           (etaf-batch
             (etaf-telega-model-set-thread model nil)
             (etaf-telega-model-set-scheduled
              model (list :active t :messages (reverse msgs)))
             (etaf-telega-model-set-status model "就绪"))))))))

(defun etaf-telega-chat-filter (filter)
  "Filter the open conversation by media type FILTER (C-c /).
FILTER is `all', `photo', `video', `file', `link', `voice', `audio' or
`pinned'."
  (interactive
   (let* ((labels (mapcar (lambda (e) (format "%s (%s)" (cdr e) (car e)))
                          etaf-telega--chat-filter-choices))
          (choice (completing-read "按类型筛选消息：" labels nil t))
          (idx (cl-position choice labels :test #'equal)))
     (list (car (nth idx etaf-telega--chat-filter-choices)))))
  (let* ((model (etaf-telega--model))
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
       etaf-telega--backend query filter
       (lambda (msgs)
         (when (and (eq model etaf-telega--model)
                    (eq (etaf-telega-model-chat-filter model) filter))
           (etaf-telega-model-set-chat-search-results model msgs)))))))

;;;; Saved animations, clipboard attach & t.me links

(defun etaf-telega-open-animations ()
  "Show the saved animations/GIFs picker over the composer (C-c C-f)."
  (interactive)
  (etaf-telega-compose)
  (let ((model (etaf-telega--model)))
    (etaf-telega-backend-saved-animations
     etaf-telega--backend
     (lambda (anims)
       (when (eq model etaf-telega--model)
         (if anims
             (etaf-telega--popover-open
              'animation "动图 (GIF)"
              (mapcar (lambda (a)
                        (list :label (or (plist-get a :label) "GIF")
                              :animation a))
                      anims))
           (etaf-telega-model-set-status model "没有已保存的动图")))))))

(defun etaf-telega-attach-clipboard (&optional path)
  "Paste an image from the system clipboard and send it as a photo (C-c C-v).
Optional PATH skips clipboard extraction and sends that image file directly."
  (interactive)
  (let* ((file (or path
                   (let ((tmp (make-temp-file "etaf-telega-clip-" nil ".png")))
                     (cond
                      ((executable-find "pngpaste")
                       (unless (zerop (call-process "pngpaste" nil nil nil tmp))
                         (delete-file tmp)
                         (user-error "剪贴板里没有图片")))
                      ((eq system-type 'darwin)
                       (unless (zerop
                                (call-process
                                 "osascript" nil nil nil "-e"
                                 (format
                                  (concat "set d to the clipboard as «class PNGf»\n"
                                          "set f to open for access POSIX file %S with write permission\n"
                                          "write d to f\nclose access f")
                                  tmp)))
                         (delete-file tmp)
                         (user-error "剪贴板里没有图片")))
                      ((executable-find "wl-paste")
                       (unless (zerop (call-process "wl-paste" nil `(:file ,tmp) nil
                                                    "--type" "image/png"))
                         (delete-file tmp)
                         (user-error "剪贴板里没有图片")))
                      ((executable-find "xclip")
                       (unless (zerop (call-process "xclip" nil `(:file ,tmp) nil
                                                    "-selection" "clipboard"
                                                    "-t" "image/png" "-o"))
                         (delete-file tmp)
                         (user-error "剪贴板里没有图片")))
                      (t
                       (delete-file tmp)
                       (user-error "当前环境不支持读取剪贴板图片")))
                     tmp))))
    (etaf-telega-send-file-as 'photo file)))

(defun etaf-telega-open-link (url)
  "Open URL; Telegram `t.me/' and `tg://' links navigate inside `etaf-telega'."
  (interactive (list (read-string "打开链接：")))
  (let ((model (etaf-telega--model)))
    (if (and (stringp url)
             (string-match-p "\\`\\(https?://\\)?\\(t\\.me/\\|telegram\\.me/\\|tg://\\)" url))
        (etaf-telega-backend-open-link
         etaf-telega--backend url
         (lambda (res)
           (when (eq model etaf-telega--model)
             (let ((cid (plist-get res :chat-id))
                   (mid (plist-get res :message-id))
                   (status (plist-get res :status)))
               (when cid
                 (etaf-telega-open-chat cid)
                 (when mid (etaf-telega-show-message mid)))
               (when status
                 (etaf-telega-model-set-status model status))))))
      (browse-url url))))

;;;; Details pane quick-open & tabs

(defun etaf-telega-open-details ()
  "Ensure the chat details pane is open and focus it (`r' when closed)."
  (interactive)
  (let ((model (etaf-telega--model)))
    (unless (etaf-telega-model-chat model)
      (user-error "先打开一个对话"))
    (unless (etaf-telega-model-details model)
      (etaf-telega-model-set-details model t))
    (etaf-next-tick
     (lambda ()
       (when (buffer-live-p etaf-telega--buffer)
         (etaf-telega--focus-ref etaf-telega--buffer 'telega-details-pane))))))

(defun etaf-telega-select-details-tab (tab)
  "Select details pane TAB (`overview', `media', `files', `links', `members')."
  (interactive
   (let* ((labels (mapcar (lambda (e) (format "%s (%s)" (cdr e) (car e)))
                          etaf-telega--details-tabs))
          (choice (completing-read "对话信息标签：" labels nil t))
          (idx (cl-position choice labels :test #'equal)))
     (list (car (nth idx etaf-telega--details-tabs)))))
  (let* ((model (etaf-telega--model))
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
            etaf-telega--backend chat-id ""
            (lambda (members)
              (when (and (eq model etaf-telega--model)
                         (equal (plist-get (etaf-telega-model-chat model) :id) chat-id))
                (etaf-telega-model-set-details-members model members))))))
        ((or 'media 'files 'links)
         (let ((filter (pcase tab ('media 'photo) ('files 'file) ('links 'link))))
           (etaf-telega-backend-search-messages-filtered
            etaf-telega--backend "" filter
            (lambda (msgs)
              (when (and (eq model etaf-telega--model)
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

(provide 'etaf-telega-actions)
;;; etaf-telega-actions.el ends here
