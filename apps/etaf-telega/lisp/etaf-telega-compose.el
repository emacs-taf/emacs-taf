;;; etaf-telega-compose.el --- Composer, drafts, attachments & popovers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composer input history, per-chat drafts, send options (silent, no-preview,
;; markdown, schedule), file/clipboard/poll sending, completion popovers
;; (mentions, hashtags, bot commands, emoji shortcodes, stickers, animations)
;; and reply/edit/send lifecycle.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-telega-model)
(require 'etaf-telega-backend)
(require 'etaf-telega-format)
(require 'etaf-telega-runtime)

;;;; Input history & drafts

(defun etaf-telega--remember-input (chat-id text)
  "Remember TEXT as CHAT-ID's latest sent text, newest first."
  (when-let* ((session (and chat-id (stringp text) (not (string-empty-p text))
                            (etaf-telega--find-session)))
              (table (etaf-telega-session-input-history session)))
    (let ((texts (cons text (remove text (gethash chat-id table)))))
      (puthash chat-id
               (if (> (length texts) etaf-telega--input-history-limit)
                   (cl-subseq texts 0 etaf-telega--input-history-limit)
                 texts)
               table))))

(defun etaf-telega--save-draft (chat-id text)
  "Store TEXT as CHAT-ID's draft through the backend."
  (when-let* ((session (and chat-id (etaf-telega--find-session)))
              (backend (etaf-telega-session-backend session)))
    (etaf-telega-backend-save-draft backend chat-id text)))

(defun etaf-telega--save-current-draft ()
  "Store the open conversation's current draft through the backend."
  (when-let* ((session (etaf-telega--find-session))
              (model (etaf-telega-session-model session)))
    (etaf-telega--save-draft (plist-get (etaf-telega-model-chat model) :id)
                             (etaf-telega-model-draft model))))

(defun etaf-telega--set-composer (text)
  "Show TEXT in the composer, keeping it editable."
  (let* ((session (etaf-telega--require-session))
         (buffer (etaf-telega-session-buffer session))
         (runtime (etaf-telega--runtime buffer)))
    (when (etaf-text-input-active-p runtime)
      (etaf-text-input-end 'blur))
    (etaf-telega-model-set-draft (etaf-telega-session-model session) text)
    (etaf-telega--goto-ref buffer 'telega-composer)
    (etaf-text-input-begin runtime 'telega-composer)))

(defun etaf-telega--history-step (delta)
  "Replace the composer text with the sent text DELTA positions away."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (etaf-telega-model-chat model))
         (texts (and chat (gethash (plist-get chat :id)
                                   (etaf-telega-session-input-history session)))))
    (unless texts (user-error "没有输入历史"))
    (cond
     ((null (etaf-telega-session-input-index session))
      (when (> delta 0)
        (setf (etaf-telega-session-input-stash session) (etaf-telega-model-draft model)
              (etaf-telega-session-input-index session) 0)
        (etaf-telega--set-composer (car texts))))
     (t
      (let ((index (+ (etaf-telega-session-input-index session) delta)))
        (cond
         ((< index 0)
          (setf (etaf-telega-session-input-index session) nil)
          (etaf-telega--set-composer (or (etaf-telega-session-input-stash session) "")))
         ((>= index (length texts))
          (etaf-telega--set-composer (nth (1- (length texts)) texts)))
         (t
          (setf (etaf-telega-session-input-index session) index)
          (etaf-telega--set-composer (nth index texts)))))))))

(defun etaf-telega-history-previous ()
  "Replace the composer text with the previous sent text (M-p)."
  (interactive)
  (etaf-telega--history-step 1))

(defun etaf-telega-history-next ()
  "Replace the composer text with the next sent text (M-n)."
  (interactive)
  (etaf-telega--history-step -1))

(defun etaf-telega-clear-draft ()
  "Discard the composer's text and leave the input (C-c C-d)."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (runtime (etaf-telega--runtime (etaf-telega-session-buffer session))))
    (when (etaf-text-input-active-p runtime)
      (etaf-text-input-end 'blur))
    (etaf-telega--reset-input-history session)
    (etaf-telega-model-set-draft model "")
    (etaf-telega--save-current-draft)))

;;;; Send options

(defun etaf-telega--toggle-send-option (key)
  "Toggle the send option KEY for the next message."
  (let* ((model (etaf-telega--model))
         (options (etaf-telega-model-send-options model)))
    (etaf-telega-model-set-send-option model key (not (plist-get options key)))))

(defun etaf-telega-toggle-silent ()
  "Send the next message without a notification (C-c C-s)."
  (interactive)
  (etaf-telega--toggle-send-option 'silent))

(defun etaf-telega-toggle-link-preview ()
  "Disable the link preview for the next message (C-c C-l)."
  (interactive)
  (etaf-telega--toggle-send-option 'no-preview))

(defun etaf-telega-toggle-markdown ()
  "Parse the next message as Markdown into formatted text (C-c C-m)."
  (interactive)
  (etaf-telega--toggle-send-option 'markdown))

(defun etaf-telega--read-schedule ()
  "Read the timestamp the next message should be sent at, or nil."
  (let ((text (string-trim
               (read-string "定时发送（HH:MM 或 YYYY-MM-DD HH:MM，留空取消）："))))
    (unless (string-empty-p text)
      (let ((time (date-to-time
                   (if (and (string-match-p ":" text)
                            (not (string-match-p " " text)))
                       (concat (format-time-string "%Y-%m-%d") " " text)
                     text))))
        (float-time (if (time-less-p time (current-time))
                        (time-add time 86400)
                      time))))))

(defun etaf-telega-schedule-send (time)
  "Send the next message at TIME, a timestamp; nil sends it now."
  (interactive (list (etaf-telega--read-schedule)))
  (etaf-telega-model-set-send-option (etaf-telega--model) 'at time))

(defun etaf-telega-clear-schedule ()
  "Send the next message immediately, cancelling the schedule."
  (interactive)
  (etaf-telega-model-set-send-option (etaf-telega--model) 'at nil))

(defun etaf-telega--reset-send-options (model)
  "Clear MODEL's pending send options after a send."
  (etaf-telega-model-set-send-option model 'silent nil)
  (etaf-telega-model-set-send-option model 'no-preview nil)
  (etaf-telega-model-set-send-option model 'at nil)
  (etaf-telega-model-set-send-option model 'markdown (and etaf-telega-markdown-default t)))

;;;; Attachments, clipboard & polls

(defconst etaf-telega--attach-kinds
  '((photo . "图片") (video . "视频") (voice . "语音") (document . "文件"))
  "Attachment kinds of the composer's paperclip menu, as (KIND . LABEL).")

(defun etaf-telega--file-kind (path)
  "Return the Telegram kind for the file at PATH from its extension."
  (pcase (downcase (or (file-name-extension path) ""))
    ((or "png" "jpg" "jpeg" "gif" "webp" "heic" "bmp") 'photo)
    ((or "mp4" "mov" "m4v" "mkv" "webm" "avi") 'video)
    ((or "ogg" "oga" "opus" "m4a" "mp3" "wav" "flac") 'voice)
    (_ 'document)))

(defun etaf-telega-send-file-as (kind path)
  "Send the file at PATH as KIND, using the composer draft as its caption."
  (interactive
   (list (intern (completing-read "附件类型：" '("photo" "video" "voice" "document")
                                  nil t))
         (read-file-name "附件：")))
  (let* ((model (etaf-telega--model))
         (chat (etaf-telega-model-chat model))
         (caption (etaf-telega-model-draft model)))
    (unless chat (user-error "先选择一个对话"))
    (unless (etaf-telega--can-post-p chat)
      (user-error "%s" (etaf-telega--no-post-text chat)))
    (unless (and (stringp path) (not (string-empty-p path)))
      (user-error "没有选择文件"))
    (when (file-directory-p path)
      (user-error "不能发送文件夹：%s" path))
    (etaf-telega--reset-input-history)
    (etaf-telega-model-set-upload model
                                  (list :path path
                                        :name (file-name-nondirectory path)
                                        :progress 0))
    (etaf-telega-model-set-status model (format "正在上传 %s…"
                                                (file-name-nondirectory path)))
    (etaf-telega-backend-send-file
     (etaf-telega--backend) (plist-get chat :id) kind path
     (and caption (not (string-empty-p (string-trim caption))) caption)
     (etaf-telega-model-send-options model))
    (etaf-telega--reset-send-options model)
    path))

(defun etaf-telega-attach (path)
  "Send the file at PATH, choosing its Telegram kind by extension (C-c C-a)."
  (interactive (list (read-file-name "附件：")))
  (etaf-telega-send-file-as (etaf-telega--file-kind path) path))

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
     (etaf-telega--backend) (plist-get chat :id) question options
     (list :anonymous anonymous :multiple multiple))))

(defun etaf-telega-attach-as (kind &optional path)
  "Send the file at PATH as KIND, the composer's paperclip menu action.
KIND is `photo', `video', `voice', `document', `clipboard' or `poll'."
  (interactive
   (list (intern (completing-read "附件类型："
                                  (mapcar (lambda (entry) (symbol-name (car entry)))
                                          etaf-telega--attach-kinds)
                                  nil t))))
  (pcase kind
    ('poll (call-interactively #'etaf-telega-send-poll))
    ('clipboard (etaf-telega-attach-clipboard path))
    (_
     (unless (assq kind etaf-telega--attach-kinds)
       (user-error "未知附件类型：%s" kind))
     (etaf-telega-send-file-as
      kind (or path
               (read-file-name
                (format "发送%s：" (cdr (assq kind etaf-telega--attach-kinds)))))))))

(defun etaf-telega-cancel-upload ()
  "Cancel the file upload in progress (C-c C-u)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (upload (etaf-telega-model-upload model)))
    (if (null upload)
        (user-error "没有正在上传的文件")
      (etaf-telega-backend-cancel-upload (etaf-telega--backend)
                                         (plist-get upload :path))
      (etaf-telega-model-set-upload model nil)
      (etaf-telega-model-set-status model "已取消上传"))))

(defun etaf-telega--on-upload (model event)
  "Show upload EVENT's progress in MODEL's status line and upload row."
  (let ((name (or (plist-get event :name) "文件"))
        (progress (or (plist-get event :progress) 0))
        (upload (etaf-telega-model-upload model)))
    (etaf-telega-model-set-upload
     model (list :path (plist-get upload :path)
                 :name name :progress progress))
    (etaf-telega-model-set-status
     model (format "正在上传 %s：%d%%" name (round (* 100 progress))))))

;;;; Completion popovers

(defconst etaf-telega--emoji-choices
  '("👍" "❤️" "🔥" "😂" "😮" "😢" "🎉" "👏" "🙏" "👌"
    "🤔" "💯" "😍" "🥰" "😎" "🤝" "✨" "☕" "🍺" "🌙")
  "Emoji offered by the composer's emoji picker.")

(defconst etaf-telega--emoji-shortcodes
  '(("thumbsup" . "👍") ("+1" . "👍") ("heart" . "❤️") ("fire" . "🔥")
    ("joy" . "😂") ("laugh" . "😂") ("wow" . "😮") ("cry" . "😢")
    ("tada" . "🎉") ("party" . "🎉") ("clap" . "👏") ("pray" . "🙏")
    ("ok" . "👌") ("thinking" . "🤔") ("100" . "💯") ("eyes" . "👀")
    ("rocket" . "🚀") ("star" . "⭐") ("check" . "✅") ("warning" . "⚠️")
    ("coffee" . "☕") ("sparkles" . "✨") ("wave" . "👋") ("smile" . "😊"))
  "Emoji shortcodes offered when typing `:name' in the composer.")

(defun etaf-telega--popover-close ()
  "Close the composer popover."
  (when-let* ((session (etaf-telega--find-session))
              (model (etaf-telega-session-model session)))
    (etaf-telega-model-set-popover model nil)))

(defun etaf-telega--popover-open (kind title items)
  "Show the composer popover of KIND with TITLE over ITEMS."
  (when items
    (etaf-telega-model-set-popover
     (etaf-telega--model)
     (list :kind kind :title title :items items :index 0))))

(defun etaf-telega--popover-mention (query)
  "Offer the open conversation's members matching QUERY."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (chat (etaf-telega-model-chat model)))
    (etaf-telega-backend-search-members
     (etaf-telega-session-backend session) (plist-get chat :id) query
     (lambda (members)
       (when (and (etaf-telega--session-live-p session)
                  (string-match-p "@\\([[:alnum:]_]*\\)\\'"
                                  (etaf-telega-model-draft model)))
         (etaf-telega--with-session session
           (etaf-telega--popover-open
            'mention "选择成员"
            (mapcar (lambda (member)
                      (let ((handle (or (plist-get member :username)
                                        (plist-get member :name))))
                        (list :label (format "@%s" handle)
                              :insert (format "@%s " handle))))
                    members))))))))

(defun etaf-telega--popover-hashtag (query)
  "Offer hashtags from the loaded history matching QUERY."
  (let* ((model (etaf-telega--model))
         (tags (let (result)
                 (dolist (message (etaf-telega-model-messages model))
                   (let ((start 0)
                         (text (or (plist-get message :text) "")))
                     (while (string-match "#\\([[:alnum:]_]+\\)" text start)
                       (push (match-string 1 text) result)
                       (setq start (match-end 0)))))
                 (delete-dups (nreverse result))))
         (items (cl-remove-if-not (lambda (tag) (string-prefix-p query tag t)) tags)))
    (etaf-telega--popover-open
     'hashtag "标签"
     (mapcar (lambda (tag)
               (list :label (format "#%s" tag) :insert (format "#%s " tag)))
             (cl-subseq items 0 (min 12 (length items)))))))

(defun etaf-telega--popover-command (query)
  "Offer bot commands matching QUERY."
  (let* ((model (etaf-telega--model))
         (cmds (etaf-telega-model-bot-commands model))
         (needle (downcase (or query "")))
         (items (cl-remove-if-not
                 (lambda (c)
                   (string-prefix-p needle (downcase (or (plist-get c :command) ""))))
                 cmds)))
    (if items
        (etaf-telega--popover-open
         'command "机器人命令"
         (mapcar (lambda (c)
                   (let ((cmd (plist-get c :command))
                         (desc (or (plist-get c :description) "")))
                     (list :label (if (string-empty-p desc)
                                      (format "/%s" cmd)
                                    (format "/%s — %s" cmd desc))
                           :insert (format "/%s " cmd))))
                 (cl-subseq items 0 (min 12 (length items)))))
      (etaf-telega--popover-close))))

(defun etaf-telega--popover-shortcode (query)
  "Offer emoji shortcodes matching QUERY."
  (let* ((needle (downcase (or query "")))
         (items (cl-remove-if-not
                 (lambda (pair) (string-search needle (car pair)))
                 etaf-telega--emoji-shortcodes)))
    (if items
        (etaf-telega--popover-open
         'shortcode "表情简码"
         (mapcar (lambda (pair)
                   (list :label (format "%s :%s:" (cdr pair) (car pair))
                         :insert (cdr pair)))
                 (cl-subseq items 0 (min 10 (length items)))))
      (etaf-telega--popover-close))))

(defun etaf-telega--compose-changed (text)
  "Track composer TEXT, emit throttled typing action and update popover."
  (when-let* ((session (etaf-telega--find-session))
              (model (etaf-telega-session-model session)))
    (let ((chat (etaf-telega-model-chat model)))
      (etaf-telega-model-set-draft model text)
      (when (and etaf-telega-send-chat-action chat
                 (not (string-empty-p (string-trim text)))
                 (> (- (float-time) (etaf-telega-session-last-typing-at session)) 4.0))
        (setf (etaf-telega-session-last-typing-at session) (float-time))
        (etaf-telega-backend-chat-action (etaf-telega-session-backend session)
                                         (plist-get chat :id) 'typing))
      (cond
       ((and chat (string-match "\\`/\\([[:alnum:]_]*\\)\\'" text)
             (etaf-telega-model-bot-commands model))
        (etaf-telega--popover-command (match-string 1 text)))
       ((and chat (string-match "@\\([[:alnum:]_]*\\)\\'" text))
        (etaf-telega--popover-mention (match-string 1 text)))
       ((string-match "#\\([[:alnum:]_]*\\)\\'" text)
        (etaf-telega--popover-hashtag (match-string 1 text)))
       ((string-match ":\\([[:alnum:]_+]+\\)\\'" text)
        (etaf-telega--popover-shortcode (match-string 1 text)))
       (t (etaf-telega--popover-close))))))

(defun etaf-telega-compose ()
  "Start typing in the composer."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (buffer (etaf-telega-session-buffer session))
         (chat (etaf-telega-model-chat model)))
    (unless chat (user-error "先选择一个对话"))
    (unless (etaf-telega--can-post-p chat)
      (user-error "%s" (etaf-telega--no-post-text chat)))
    (etaf-telega--reset-input-history session)
    (let ((runtime (etaf-telega--runtime buffer)))
      (etaf-telega--goto-ref buffer 'telega-composer)
      (etaf-text-input-begin runtime 'telega-composer))))

(defun etaf-telega-open-emoji ()
  "Show the emoji picker over the composer (C-c e / M-e)."
  (interactive)
  (etaf-telega-compose)
  (etaf-telega--popover-open
   'emoji "表情"
   (mapcar (lambda (emoji) (list :label emoji :insert emoji))
           etaf-telega--emoji-choices)))

(defun etaf-telega-open-stickers (query)
  "Show the sticker picker over the composer (C-c C-p).
QUERY is an emoji or keyword; an empty one asks for trending stickers."
  (interactive (list (read-string "贴纸（表情或关键词，可留空）：")))
  (etaf-telega-compose)
  (let ((session (etaf-telega--require-session)))
    (etaf-telega-backend-search-stickers
     (etaf-telega-session-backend session) query
     (lambda (stickers)
       (when (etaf-telega--session-live-p session)
         (etaf-telega--with-session session
           (etaf-telega--popover-open
            'sticker "贴纸"
            (mapcar (lambda (sticker)
                      (list :label (or (plist-get sticker :emoji) "贴纸")
                            :sticker sticker))
                    stickers))))))))

(defun etaf-telega-open-animations ()
  "Show the saved animations/GIFs picker over the composer (C-c C-f)."
  (interactive)
  (etaf-telega-compose)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (etaf-telega-backend-saved-animations
     (etaf-telega-session-backend session)
     (lambda (anims)
       (when (etaf-telega--session-live-p session)
         (etaf-telega--with-session session
           (if anims
               (etaf-telega--popover-open
                'animation "动图 (GIF)"
                (mapcar (lambda (a)
                          (list :label (or (plist-get a :label) "GIF")
                                :animation a))
                        anims))
             (etaf-telega-model-set-status model "没有已保存的动图"))))))))

(defun etaf-telega--popover-step (delta)
  "Move the popover selection DELTA items, wrapping at the ends."
  (let* ((model (etaf-telega--model))
         (popover (etaf-telega-model-popover model)))
    (when popover
      (let* ((items (plist-get popover :items))
             (index (mod (+ (plist-get popover :index) delta) (length items))))
        (etaf-telega-model-set-popover
         model (plist-put (copy-sequence popover) :index index))))))

(defun etaf-telega-popover-next ()
  "Move the composer popover's selection down (C-n)."
  (interactive)
  (etaf-telega--popover-step 1))

(defun etaf-telega-popover-previous ()
  "Move the composer popover's selection up (C-p)."
  (interactive)
  (etaf-telega--popover-step -1))

(defun etaf-telega-popover-select (&optional index)
  "Select the composer popover's item INDEX, the current one by default."
  (interactive)
  (let* ((model (etaf-telega--model))
         (popover (etaf-telega-model-popover model)))
    (when popover
      (when (numberp index)
        (setq popover (plist-put (copy-sequence popover) :index index))
        (etaf-telega-model-set-popover model popover))
      (let ((item (nth (or (plist-get popover :index) 0) (plist-get popover :items))))
        (pcase (plist-get popover :kind)
          ('sticker
           (etaf-telega--popover-close)
           (etaf-telega--end-editing)
           (etaf-telega-backend-send-sticker
            (etaf-telega--backend)
            (plist-get (etaf-telega-model-chat model) :id)
            (plist-get item :sticker)))
          ('animation
           (etaf-telega--popover-close)
           (etaf-telega--end-editing)
           (etaf-telega-backend-send-animation
            (etaf-telega--backend)
            (plist-get (etaf-telega-model-chat model) :id)
            (plist-get item :animation)))
          (_
           (let ((text (etaf-telega-model-draft model))
                 (insert (plist-get item :insert)))
             (etaf-telega--popover-close)
             (etaf-telega--set-composer
              (pcase (plist-get popover :kind)
                ((or 'mention 'hashtag)
                 (replace-regexp-in-string "[@#][[:alnum:]_]*\\'" insert text))
                ('command
                 (replace-regexp-in-string "\\`/[[:alnum:]_]*\\'" insert text))
                ('shortcode
                 (replace-regexp-in-string ":[[:alnum:]_+]+\\'" insert text))
                (_ (concat text insert)))))))))))

(defun etaf-telega--popover-choose (item)
  "Select ITEM from the open composer popover."
  (let* ((model (etaf-telega--model))
         (popover (etaf-telega-model-popover model))
         (index (cl-position item (plist-get popover :items) :test #'equal)))
    (when index
      (etaf-telega-popover-select index))))

(defun etaf-telega--compose-return ()
  "Select the popover's item, or submit the composer."
  (if (etaf-telega-model-popover (etaf-telega--model))
      (etaf-telega-popover-select)
    (etaf-text-input-end)))

;;;; Reply, edit, cancel & send

(defun etaf-telega-reply ()
  "Compose a reply to the message under point."
  (interactive)
  (let ((message (etaf-telega--message-at-point))
        (model (etaf-telega--model)))
    (etaf-telega-model-set-compose model
                                   (list :kind 'reply :target message))
    (etaf-telega-compose)))

(defun etaf-telega-edit ()
  "Edit the outgoing message under point in the composer."
  (interactive)
  (let ((message (etaf-telega--message-at-point))
        (model (etaf-telega--model)))
    (unless (plist-get message :outgoing)
      (user-error "只能编辑自己发送的消息"))
    (etaf-batch
      (etaf-telega-model-set-compose
       model (list :kind 'edit :target message :draft (etaf-telega-model-draft model)))
      (etaf-telega-model-set-draft model (or (plist-get message :text) "")))
    (etaf-telega-compose)))

(defun etaf-telega-cancel-compose ()
  "Cancel the active reply or edit.
An edit restores the draft that was present before editing began."
  (interactive)
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session)))
    (when (etaf-text-input-active-p
           (etaf-telega--runtime (etaf-telega-session-buffer session)))
      (etaf-text-input-end t))
    (let ((compose (etaf-telega-model-compose model)))
      (etaf-telega--popover-close)
      (when compose
        (etaf-batch
          (when (eq (plist-get compose :kind) 'edit)
            (etaf-telega-model-set-draft model (or (plist-get compose :draft) "")))
          (etaf-telega-model-set-compose model nil))
        (etaf-telega--save-current-draft)))))

(defun etaf-telega-send (text)
  "Send TEXT to the open chat, honouring the compose state."
  (let* ((session (etaf-telega--require-session))
         (model (etaf-telega-session-model session))
         (backend (etaf-telega-session-backend session))
         (chat (etaf-telega-model-chat model))
         (compose (etaf-telega-model-compose model)))
    (unless chat (user-error "先选择一个对话"))
    (unless (etaf-telega--can-post-p chat)
      (user-error "%s" (etaf-telega--no-post-text chat)))
    (etaf-telega--popover-close)
    (unless (string-empty-p (string-trim text))
      (etaf-telega--reset-input-history session)
      (setf (etaf-telega-session-submitted-text session) text)
      (let* ((base-options (etaf-telega-model-send-options model))
             (topic (etaf-telega-model-topic model))
             (thread (etaf-telega-model-thread model))
             (options (append base-options
                              (when topic (list :topic-id (plist-get topic :id)))
                              (when thread
                                (list :thread-id (plist-get (plist-get thread :root) :id))))))
        (pcase (plist-get compose :kind)
          ('reply (etaf-telega-backend-send backend text
                                            (plist-get compose :target) options))
          ('edit (etaf-telega-backend-edit backend
                                           (plist-get compose :target) text))
          (_ (etaf-telega-backend-send backend text nil options)))
        (etaf-telega--reset-send-options model)))))

(defun etaf-telega--keep-draft (text)
  "Keep TEXT as the draft after leaving the composer."
  (when-let* ((session (etaf-telega--find-session))
              (model (etaf-telega-session-model session)))
    (etaf-telega--popover-close)
    (etaf-telega--reset-input-history session)
    (let ((compose (etaf-telega-model-compose model)))
      (etaf-batch
        (etaf-telega-model-set-draft
         model
         (if (eq (plist-get compose :kind) 'edit)
             (or (plist-get compose :draft) "")
           text))
        (etaf-telega-model-set-compose model nil))
      (etaf-telega--save-current-draft))))

(defconst etaf-telega--composer-keys
  `(("M-p" ,#'etaf-telega-history-previous "上一条发送记录")
    ("M-n" ,#'etaf-telega-history-next "下一条发送记录")
    ("C-c C-s" ,#'etaf-telega-toggle-silent "切换静音发送")
    ("C-c C-l" ,#'etaf-telega-toggle-link-preview "切换链接预览")
    ("C-c C-m" ,#'etaf-telega-toggle-markdown "切换 Markdown")
    ("C-c C-t" ,#'etaf-telega-schedule-send "定时发送")
    ("C-c C-d" ,#'etaf-telega-clear-draft "清空草稿")
    ("C-c C-a" ,#'etaf-telega-attach "添加附件")
    ("C-c C-v" ,#'etaf-telega-attach-clipboard "粘贴剪贴板图片")
    ("C-c C-u" ,#'etaf-telega-cancel-upload "取消上传")
    ("RET" ,(lambda () (etaf-telega--compose-return)) "发送或选择候选")
    ("C-n" ,#'etaf-telega-popover-next "下一候选")
    ("C-p" ,#'etaf-telega-popover-previous "上一候选")
    ("C-c C-j" ,#'etaf-telega-popover-select "确认候选")
    ("C-c e" ,#'etaf-telega-open-emoji "选择表情")
    ("M-e" ,#'etaf-telega-open-emoji "选择表情")
    ("C-c C-p" ,#'etaf-telega-open-stickers "选择贴纸")
    ("C-c C-f" ,#'etaf-telega-open-animations "选择动图"))
  "Composer `:keys': sent texts, send options, attachments and popovers.")

(provide 'etaf-telega-compose)
;;; etaf-telega-compose.el ends here
