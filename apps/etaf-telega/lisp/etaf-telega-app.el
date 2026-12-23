;;; etaf-telega-app.el --- Application shell & view wiring of etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Top-level application shell for `etaf-telega': keymaps, menus, view-action
;; callback injection, theme switching, session info and mount/unmount
;; lifecycle (`etaf-telega-create', `etaf-telega-view', `etaf-telega-open',
;; `etaf-telega-close').

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)
(require 'etaf-telega-backend)
(require 'etaf-telega-format)
(require 'etaf-telega-views)
(require 'etaf-telega-runtime)
(require 'etaf-telega-compose)
(require 'etaf-telega-nav)
(require 'etaf-telega-actions)

(declare-function telega-chat-create "telega-chat" (chat-type))
(declare-function telega-chat-join-by-link "telega-chat" (link))

;;;; Keys & menus

(defun etaf-telega--telega-command (command)
  "Return a command calling Telega's COMMAND, which loads with Telega."
  (lambda () (interactive) (call-interactively command)))

(defconst etaf-telega--native-labels
  '((telega-describe-chat . "会话资料")
    (telega-chat-add-member . "添加会话成员")
    (telega-transient-chat-operate . "Telega 会话菜单")
    (telega-chat-toggle-read . "切换会话已读状态")
    (telega-transient-chat-delete . "删除会话选项")
    (telega-chat-toggle-pin . "置顶／取消置顶会话")
    (telega-chat-toggle-muted . "静音／取消静音会话")
    (telega-chat-toggle-archive . "归档／取消归档会话")
    (telega-chat-leave . "离开会话")
    (telega-chat-delete . "删除会话")
    (telega-msg-copy-dwim . "复制消息")
    (telega-transient-msg-delete . "删除消息")
    (telega-transient-msg-forward . "转发消息")
    (telega-msg-copy-link . "复制消息链接")
    (telega-transient-msg-save . "保存消息")
    (telega-transient-msg-translate . "翻译消息")
    (telega-msg-add-reaction . "添加表情回应")
    (telega-transient-msg-pin-toggle . "置顶／取消置顶消息")
    (telega-msg-favorite-toggle . "收藏／取消收藏消息")
    (telega-msg-open-thread-or-topic . "打开消息话题")
    (telega-msg-diff-edits . "查看编辑记录")
    (telega-msg-ban-sender . "封禁发送者")
    (telega-msg-resend . "重新发送消息")
    (telega-transient-msg-operate . "Telega 消息菜单")
    (telega-describe-message . "消息详情"))
  "Short names of the supported Telega commands, independent of key choices.")

(defun etaf-telega--native-keys (keys)
  "Return `:keys' entries running each Telega command of KEYS at point."
  (mapcar (lambda (entry)
            (let ((command (cdr entry)))
              (list (car entry)
                    (lambda () (interactive) (etaf-telega-native command))
                    (or (alist-get command etaf-telega--native-labels)
                        (format "Telega：%s" command)))))
          keys))

(defun etaf-telega--apply-key-overrides (entries &optional append-extra)
  "Apply `etaf-telega-keys' overrides onto `:keys' ENTRIES.
When APPEND-EXTRA is non-nil, override entries not already present are added."
  (if (null etaf-telega-keys)
      entries
    (let ((result (copy-sequence entries)))
      (dolist (ov etaf-telega-keys)
        (let* ((key (car ov))
               (cmd (cdr ov))
               (existing (cl-find key result :key #'car :test #'equal)))
          (cond
           ((null cmd)
            (setq result (cl-remove key result :key #'car :test #'equal)))
           (existing
            (setq result
                  (mapcar (lambda (e)
                            (if (equal (car e) key)
                                (list key cmd
                                      (or (nth 2 e)
                                          (if (symbolp cmd) (symbol-name cmd) "自定义命令")))
                              e))
                          result)))
           (append-extra
            (setq result
                  (append result
                          (list (list key cmd
                                      (if (symbolp cmd) (symbol-name cmd) "自定义命令")))))))))
      result)))

(defun etaf-telega--client-keys ()
  "Return the keys every screen of the client answers to."
  (etaf-telega--apply-key-overrides
   `((:theme ,#'etaf-telega-toggle-theme "切换主题")
     ("j" ,#'etaf-telega-chat-with "按名字打开会话")
     ("C-c g s" ,#'etaf-telega-open-saved-messages "打开收藏夹")
     ("C-c C-u" ,#'etaf-telega-cancel-upload "取消正在上传的文件")
     ("Q" ,#'etaf-telega-close "关闭客户端"))
   t))

(defun etaf-telega--list-keys (&optional compact has-chat)
  "Return the conversation list pane's keys, after Telega's root buffer."
  (etaf-telega--apply-key-overrides
   (append
    (etaf-telega--native-keys etaf-telega-root-native-keys)
    `((:refresh ,#'etaf-telega-refresh "刷新会话列表")
      (:search ,#'etaf-telega-search "搜索会话")
      (:close ,#'bury-buffer "隐藏客户端")
      ("n" ,#'etaf-telega-next-chat "下一个会话")
      ("p" ,#'etaf-telega-previous-chat "上一个会话")
      ("RET" ,#'etaf-telega-open-chat "打开会话")
      ("[" ,#'etaf-telega-previous-filter "上一个分组／文件夹")
      ("]" ,#'etaf-telega-next-filter "下一个分组／文件夹")
      ("F" ,#'etaf-telega-select-folder "选择分组／文件夹")
      ("\\" ,#'etaf-telega-sort "会话排序")
      ("M->" ,#'etaf-telega-load-more-chats "加载更多会话")
      ("s" ,#'etaf-telega-search "搜索会话")
      ("C-c g u" ,#'etaf-telega-next-unread-chat "下一个未读会话")
      ("C-c g i" ,#'etaf-telega-next-important-chat "下一个重要未读会话")
      ("C-c g m" ,#'etaf-telega-next-mention-chat "下一个提及会话")
      ("C-c g @" ,#'etaf-telega-next-mention-chat "下一个提及会话")
      ("C-c g !" ,#'etaf-telega-next-reaction-chat "下一个未读回应会话")
      ("M-r" ,#'etaf-telega-chat-toggle-read "切换已读／未读")
      ("P" ,#'etaf-telega-chat-toggle-pin "置顶／取消置顶会话")
      ("^" ,#'etaf-telega-chat-toggle-pin "置顶／取消置顶会话")
      ("M" ,#'etaf-telega-chat-toggle-muted "静音／取消静音会话")
      ("A" ,#'etaf-telega-chat-toggle-archive "归档／取消归档会话")
      ("." ,#'etaf-telega-chat-actions "展开会话快捷操作")
      ("C-c C-o" ,#'etaf-telega-chat-actions "展开会话快捷操作")
      ("J" ,(etaf-telega--telega-command 'telega-chat-join-by-link) "通过链接加入")
      ("N" ,(etaf-telega--telega-command 'telega-chat-create) "新建会话")
      ("+" ,(etaf-telega--telega-command 'telega-chat-create) "新建会话"))
    (when (and compact has-chat)
      `(("t" ,(lambda () (interactive) (etaf-telega--show-screen 'chat))
         "返回已打开的对话"))))))

(defun etaf-telega--chat-keys (&optional details-open compact)
  "Return the chat pane's keys, after Telega's chat buffer."
  (etaf-telega--apply-key-overrides
   (append
    (etaf-telega--native-keys etaf-telega-chat-native-keys)
    `((:refresh ,#'etaf-telega-reload-chat "重新载入最新历史")
      (:search ,#'etaf-telega-chat-search "搜索消息")
      (:close ,#'etaf-telega-back "返回")
      ("n" ,#'etaf-telega-next-message "下一条消息")
      ("p" ,#'etaf-telega-previous-message "上一条消息")
      ("RET" ,#'etaf-telega-activate "打开媒体／投票／链接或输入")
      ("i" ,#'etaf-telega-compose "输入消息")
      (">" ,#'etaf-telega-jump-newest "跳到最新消息")
      ("M->" ,#'etaf-telega-jump-newest "跳到最新消息")
      ("M-<" ,#'etaf-telega-load-more "加载更早的历史")
      ("C-c g q" ,#'etaf-telega-jump-quote "跳到被引用的消息")
      ("C-c g p" ,#'etaf-telega-jump-pinned "跳到置顶消息")
      ("C-c g d" ,#'etaf-telega-jump-date "跳到指定日期")
      ("C-c g x" ,#'etaf-telega-jump-back "返回跳转前位置")
      ("C-c g u" ,#'etaf-telega-next-unread-message "下一条未读消息")
      ("C-c g m" ,#'etaf-telega-next-mention "下一条提及我的消息")
      ("C-c g @" ,#'etaf-telega-next-mention "下一条提及我的消息")
      ("C-c g o" ,#'etaf-telega-next-outgoing "下一条我发送的消息")
      ("+" ,#'etaf-telega-react "表情回应")
      ("!" ,#'etaf-telega-react "表情回应")
      ("M-r" ,#'etaf-telega-reply "回复")
      ("e" ,#'etaf-telega-edit "编辑")
      ("c" ,#'etaf-telega-copy-message "复制消息")
      ("l" ,#'etaf-telega-copy-link "复制消息链接")
      ("f" ,#'etaf-telega-forward "转发消息")
      ("d" ,#'etaf-telega-delete-message "删除消息")
      ("DEL" ,#'etaf-telega-delete-message "删除消息")
      ("^" ,#'etaf-telega-pin-message "置顶／取消置顶消息")
      ("s" ,#'etaf-telega-save-media "保存媒体文件")
      ("M-t" ,#'etaf-telega-translate-message "行内翻译／收起译文")
      ("m" ,#'etaf-telega-toggle-mark "多选标记消息")
      ("U" ,#'etaf-telega-clear-marks "清除全部多选标记")
      ("S" ,#'etaf-telega-toggle-spoiler "显示／隐藏防剧透内容")
      ("C" ,#'etaf-telega-open-thread "打开评论串")
      ("." ,#'etaf-telega-chat-actions "展开消息快捷操作")
      ("C-c C-o" ,#'etaf-telega-chat-actions "展开消息快捷操作")
      ("C-c T" ,#'etaf-telega-select-topic "切换论坛话题")
      ("C-c S" ,#'etaf-telega-toggle-scheduled "查看定时消息")
      ("C-c /" ,#'etaf-telega-chat-filter "按媒体类型筛选")
      ("C-c C-k" ,#'etaf-telega-cancel-compose "取消回复或编辑")
      ("C-c i" ,#'etaf-telega-toggle-details "显示或隐藏对话信息")
      ("C-c C-s" ,#'etaf-telega-toggle-silent "静默发送")
      ("C-c C-l" ,#'etaf-telega-toggle-link-preview "不带链接预览")
      ("C-c C-m" ,#'etaf-telega-toggle-markdown "按 Markdown 解析")
      ("C-c C-t" ,#'etaf-telega-schedule-send "定时发送")
      ("C-c C-d" ,#'etaf-telega-clear-draft "放弃草稿")
      ("C-c C-a" ,#'etaf-telega-attach "发送文件")
      ("C-c C-v" ,#'etaf-telega-attach-clipboard "粘贴剪贴板图片")
      ("C-c e" ,#'etaf-telega-open-emoji "表情选择器")
      ("C-c C-p" ,#'etaf-telega-open-stickers "贴纸选择器")
      ("C-c C-f" ,#'etaf-telega-open-animations "动图选择器"))
    (unless details-open
      `(("r" ,#'etaf-telega-open-details "打开对话信息")))
    (when compact
      `(("w" ,#'etaf-telega-back "返回会话列表"))))))

(defun etaf-telega--details-keys (&optional compact)
  "Return the details pane's keys."
  (etaf-telega--apply-key-overrides
   (append
    `((:close ,#'etaf-telega-toggle-details "关闭对话信息")
      ("[" ,#'etaf-telega-previous-details-tab "上一个信息标签")
      ("]" ,#'etaf-telega-next-details-tab "下一个信息标签")
      ("C-c i" ,#'etaf-telega-toggle-details "隐藏对话信息"))
    (when compact
      `(("w" ,#'etaf-telega-back "返回会话列表")
        ("t" ,#'etaf-telega-toggle-details "返回消息区"))))))

(defun etaf-telega--list-menu-select (key)
  "Run the list menu item KEY."
  (let ((session (etaf-telega--find-session)))
    (pcase key
      ('saved (etaf-telega-open-saved-messages))
      ('sort (call-interactively #'etaf-telega-sort))
      ('folders (call-interactively #'etaf-telega-select-folder))
      ('create (call-interactively #'telega-chat-create))
      ('join (call-interactively #'telega-chat-join-by-link))
      ('help (etaf-telega--show-help))
      ('theme (run-at-time 0 nil #'etaf-telega-toggle-theme))
      ('close (run-at-time 0 nil
                           (lambda ()
                             (if session
                                 (etaf-telega--close-session-buffer session)
                               (etaf-telega-close))))))))

(defun etaf-telega--chat-menu-select (key)
  "Run the chat menu item KEY."
  (pcase key
    ('details (etaf-telega-toggle-details))
    ('search (etaf-telega-chat-search))
    ('filter (call-interactively #'etaf-telega-chat-filter))
    ('scheduled (etaf-telega-toggle-scheduled))
    ('topics (call-interactively #'etaf-telega-select-topic))
    ('poll (call-interactively #'etaf-telega-send-poll))
    ('newest (etaf-telega-jump-newest))
    ('reload (etaf-telega-reload-chat))
    ('help (etaf-telega--show-help))
    ('back (etaf-telega-back))))

(defun etaf-telega--view-actions ()
  "Return the action callback plist injected into `etaf-telega-app' views."
  (list :adopt #'etaf-telega--adopt
        :release #'etaf-telega--release
        :client-keys #'etaf-telega--client-keys
        :list-keys #'etaf-telega--list-keys
        :chat-keys #'etaf-telega--chat-keys
        :details-keys #'etaf-telega--details-keys
        :composer-keys etaf-telega--composer-keys
        :swipe #'etaf-telega-swipe
        :list-menu-select #'etaf-telega--list-menu-select
        :chat-menu-select #'etaf-telega--chat-menu-select
        :show-help #'etaf-telega--show-help
        :open-chat #'etaf-telega-open-chat
        :select-filter #'etaf-telega-select-filter
        :sort #'etaf-telega-sort
        :list-direction #'etaf-telega--list-direction
        :search-exit #'etaf-telega-search-exit
        :search-changed #'etaf-telega--search-changed
        :search-focused #'etaf-telega--search-focused
        :search-submit #'etaf-telega--search-submit
        :search-cancelled #'etaf-telega--search-cancelled
        :search-kind-select #'etaf-telega--search-kind-select
        :search-clear-recent #'etaf-telega-search-clear-recent
        :chat-toggle-pin #'etaf-telega-chat-toggle-pin
        :chat-toggle-muted #'etaf-telega-chat-toggle-muted
        :chat-toggle-read #'etaf-telega-chat-toggle-read
        :chat-toggle-archive #'etaf-telega-chat-toggle-archive
        :back #'etaf-telega-back
        :chat-search #'etaf-telega-chat-search
        :chat-search-exit #'etaf-telega-chat-search-exit
        :chat-search-changed #'etaf-telega--chat-search-changed
        :chat-search-cancelled #'etaf-telega--chat-search-cancelled
        :chat-filter #'etaf-telega-chat-filter
        :toggle-details #'etaf-telega-toggle-details
        :history-direction #'etaf-telega--history-direction
        :history-scrolled #'etaf-telega--history-scrolled
        :show-message #'etaf-telega-show-message
        :open-media #'etaf-telega-open-media
        :close-media #'etaf-telega-close-media
        :viewer-step #'etaf-telega--viewer-step
        :react #'etaf-telega-react
        :react-interactive (lambda () (call-interactively #'etaf-telega-react))
        :reply #'etaf-telega-reply
        :edit #'etaf-telega-edit
        :activate #'etaf-telega-activate
        :copy-message #'etaf-telega-copy-message
        :forward-interactive (lambda () (call-interactively #'etaf-telega-forward))
        :delete-interactive (lambda () (call-interactively #'etaf-telega-delete-message))
        :translate-message #'etaf-telega-translate-message
        :toggle-mark #'etaf-telega-toggle-mark
        :clear-marks #'etaf-telega-clear-marks
        :cycle-pinned #'etaf-telega-cycle-pinned
        :select-topic #'etaf-telega-select-topic
        :open-thread #'etaf-telega-open-thread
        :close-thread #'etaf-telega-close-thread
        :toggle-scheduled #'etaf-telega-toggle-scheduled
        :send #'etaf-telega-send
        :keep-draft #'etaf-telega--keep-draft
        :compose-changed #'etaf-telega--compose-changed
        :attach-as #'etaf-telega-attach-as
        :popover-choose #'etaf-telega--popover-choose
        :toggle-silent #'etaf-telega-toggle-silent
        :toggle-link-preview #'etaf-telega-toggle-link-preview
        :toggle-markdown #'etaf-telega-toggle-markdown
        :clear-schedule #'etaf-telega-clear-schedule
        :open-link #'etaf-telega-open-link
        :toggle-spoiler #'etaf-telega-toggle-spoiler
        :vote-poll #'etaf-telega-vote-poll
        :stop-poll #'etaf-telega-stop-poll
        :press-markup #'etaf-telega-press-markup
        :select-details-tab #'etaf-telega-select-details-tab
        :native #'etaf-telega-native))

;;;; Information, theme & lifecycle

(defun etaf-telega--canvas (key)
  "Return the active palette's color KEY for the application canvas."
  (etaf-value etaf-telega--canvas-version)
  (etaf-telega-color key))

(defun etaf-telega-info ()
  "Return visible client facts without network I/O."
  (let* ((session (etaf-telega--find-session))
         (model (and session (etaf-telega-session-model session)))
         (buffer (and session (etaf-telega-session-buffer session)))
         (chat (and model (etaf-telega-model-chat model))))
    (list :buffer (and (buffer-live-p buffer) buffer)
          :screen (and model (etaf-telega-model-screen model))
          :status (and model (etaf-telega-model-status model))
          :chats (length (and model (etaf-telega-model-chats model)))
          :filter (and model (etaf-telega-model-filter model))
          :folders (length (and model (etaf-telega-model-folders model)))
          :sort (and model (etaf-telega-model-sort model))
          :cursor (and model (etaf-telega-model-cursor model))
          :chat (plist-get chat :id)
          :messages (length (and model (etaf-telega-model-messages model)))
          :selected (and model (etaf-telega-model-selected-id model))
          :marks (length (and model (etaf-telega-model-marks model)))
          :pinned (length (and model (etaf-telega-model-pinned-messages model)))
          :topic (plist-get (and model (etaf-telega-model-topic model)) :id)
          :thread (plist-get (plist-get (and model (etaf-telega-model-thread model)) :root) :id)
          :scheduled (and model (etaf-telega-model-scheduled model) t)
          :chat-filter (and model (etaf-telega-model-chat-filter model))
          :compose (plist-get (and model (etaf-telega-model-compose model)) :kind)
          :draft (and model (etaf-telega-model-draft model))
          :history-end (and session (etaf-telega-session-history-end session))
          :viewer (plist-get (and model (etaf-telega-model-viewer model)) :id)
          :search (and model (etaf-telega-model-searching model)
                       (etaf-telega-model-search model))
          :chat-search (and model (etaf-telega-model-chat-search model))
          :details (and model (etaf-telega-model-details model))
          :details-tab (and model (etaf-telega-model-details-tab model))
          :editing (and (etaf-text-input-active-p
                         (etaf-telega--runtime buffer))
                        t))))

(defun etaf-telega-toggle-theme ()
  "Cycle the client through the dark, light and native palettes."
  (interactive)
  (let ((mode (pcase (etaf-telega--theme-name)
                ('dark 'light)
                ('light 'native)
                (_ 'dark))))
    (etaf-batch
      (etaf-set-value etaf-telega--theme-mode mode)
      (setq etaf-telega-theme mode)
      (etaf-set-value etaf-telega--canvas-version
                      (1+ (etaf-value etaf-telega--canvas-version)))))
  (message "etaf-telega 主题：%s" (etaf-telega--theme-name)))

(defun etaf-telega--session-from (obj)
  "Extract an `etaf-telega-session' struct from OBJ (struct, plist or model)."
  (cond
   ((etaf-telega-session-p obj) obj)
   ((and (listp obj) (etaf-telega-session-p (plist-get obj :session)))
    (plist-get obj :session))
   ((and (listp obj) (plist-get obj :model))
    (or (plist-get (plist-get obj :model) :session)
        (let ((sess (etaf-telega-session--make
                     :model (plist-get obj :model)
                     :backend (or (plist-get obj :backend)
                                  (plist-get (plist-get obj :model) :backend))
                     :buffer (plist-get obj :buffer))))
          (plist-put (plist-get obj :model) :session sess)
          sess)))
   (t nil)))

;;;###autoload
(defun etaf-telega-create ()
  "Create a client session without mounting it."
  (let* ((model (etaf-telega-model))
         (backend (funcall etaf-telega-backend-create-function))
         (session (etaf-telega-session--make :model model :backend backend)))
    (plist-put model :backend backend)
    (plist-put model :session session)
    session))

;;;###autoload
(defun etaf-telega-view (&optional session)
  "Return SESSION's View for mounting in a host of your own."
  (let* ((sess (or (etaf-telega--session-from session) (etaf-telega-create)))
         (model (etaf-telega-session-model sess)))
    (etaf-view (etaf-telega-app :model model
                                :actions (etaf-telega--view-actions)))))

(defun etaf-telega-session (&optional buffer)
  "Return the active session plist for BUFFER or the open Telegram client."
  (when-let* ((session (etaf-telega--find-session buffer)))
    (let ((buf (or (etaf-telega-session-buffer session) buffer)))
      (list :model (etaf-telega-session-model session)
            :backend (etaf-telega-session-backend session)
            :buffer (and (buffer-live-p buf) buf)))))

(defun etaf-telega-close-session (session)
  "Release SESSION and stop its backend without killing unrelated buffers."
  (if-let* ((sess (etaf-telega--session-from session)))
      (etaf-telega--dispose sess)
    (when-let* ((backend (and (listp session)
                              (or (plist-get session :backend)
                                  (plist-get (plist-get session :model) :backend)))))
      (etaf-telega-backend-stop backend))))

(defun etaf-telega--adopt (model)
  "Adopt the buffer that mounted MODEL's View and start the client there."
  (when-let* ((runtime (etaf-current-runtime))
              (buffer (and runtime (etaf-runtime-buffer runtime)))
              ((buffer-live-p buffer)))
    (let ((session (or (plist-get model :session)
                       (let ((s (etaf-telega-session--make
                                 :model model
                                 :backend (plist-get model :backend))))
                         (plist-put model :session s)
                         s))))
      (etaf-telega--register-session buffer session)
      (with-current-buffer buffer
        (add-hook 'post-command-hook #'etaf-telega--track-point nil t))
      (unless (plist-get model :started)
        (plist-put model :started t)
        (etaf-telega--with-session session
          (etaf-telega--show-screen 'root)
          (etaf-telega-backend-start (etaf-telega-session-backend session)
                                     (etaf-telega--callbacks session)))))))

(defun etaf-telega--release (model)
  "Stop MODEL's backend and forget the buffer that showed it."
  (when-let* ((session (and (listp model) (plist-get model :session))))
    (etaf-telega--dispose session)))

;;;###autoload
(defun etaf-telega-open ()
  "Show the client, starting it when needed, and return its buffer."
  (interactive)
  (if-let* ((buffer (etaf-app-buffer etaf-telega-buffer-name)))
      (pop-to-buffer-same-window buffer)
    (let* ((session (etaf-telega-create))
           (buffer (etaf-app-open etaf-telega-buffer-name
                                  (etaf-telega-view session)
                                  :state (etaf-telega-session-model session)
                                  :mode-line t
                                  :meta (list :app 'etaf-telega
                                              :kind 'application
                                              :title "Telegram")
                                  :background (lambda () (etaf-telega--canvas :bg))
                                  :foreground (lambda () (etaf-telega--canvas :ink))
                                  :cursor nil
                                  :on-close (lambda ()
                                              (etaf-telega--dispose session)))))
      (unless (etaf-telega-session-buffer session)
        (etaf-telega--register-session buffer session))
      (pop-to-buffer-same-window buffer)
      buffer)))

(defun etaf-telega--dispose (&optional session)
  "Stop SESSION's backend and release its host binding."
  (when-let* ((sess (or (etaf-telega--session-from session)
                        (and (null session) (etaf-telega--find-session)))))
    (let ((backend (etaf-telega-session-backend sess))
          (buffer (etaf-telega-session-buffer sess)))
      (etaf-telega--unregister-session sess)
      (when backend
        (setf (etaf-telega-session-backend sess) nil)
        (etaf-telega-backend-stop backend))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (remove-hook 'post-command-hook #'etaf-telega--track-point t)
          (when-let* ((runtime (etaf-telega--runtime buffer)))
            (when (etaf-text-input-active-p runtime)
              (etaf-text-input-end t))))))))

(defun etaf-telega--close-session-buffer (session)
  "Close SESSION's host buffer cleanly without affecting sibling sessions."
  (when-let* ((sess (etaf-telega--session-from session)))
    (let ((buf (etaf-telega-session-buffer sess)))
      (cond
       ((and (buffer-live-p buf) (etaf-app-state buf))
        (etaf-app-close buf))
       ((buffer-live-p buf)
        (when-let* ((rt (etaf-telega--runtime buf)))
          (etaf-unmount rt))
        (etaf-telega--dispose sess)
        (when (buffer-live-p buf) (kill-buffer buf)))
       (t (etaf-telega--dispose sess))))))

;;;###autoload
(defun etaf-telega-close ()
  "Close the current or standalone client buffer without affecting sibling hosts."
  (interactive)
  (cond
   ((etaf-telega-session-p etaf-telega--local-session)
    (etaf-telega--close-session-buffer etaf-telega--local-session))
   ((etaf-app-buffer etaf-telega-buffer-name)
    (etaf-app-close (etaf-app-buffer etaf-telega-buffer-name)))
   ((when-let* ((sess (etaf-telega--find-session)))
      (etaf-telega--close-session-buffer sess)))))

(provide 'etaf-telega-app)
;;; etaf-telega-app.el ends here
