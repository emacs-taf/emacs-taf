;;; etaf-telega-views.el --- Views of etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Views are pure projections of the model into one window-tall shell: a
;; fixed app bar above one of two screens that follow Telega's own buffers,
;; and the media viewer over both.  The list screen pins its filter tabs above
;; a scrolling column of four-line conversation rows; the chat screen scrolls
;; its history, anchored at the newest message, above a fixed composer.
;; Messages share one left-aligned style, the account's own included: an
;; avatar and sender line open each sender group and reactions sit under the
;; text.  Only the scrolling bodies move, so headers, tabs and the composer
;; never shift.
;;
;; Every chat and message row carries an explicit Host ref, so the
;; application maps point to the row under it and moves point between rows.
;; Selection highlighting reads a keyed selector: moving the selection
;; re-renders the previous and the new row only.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-rich)

(declare-function etaf-telega--adopt "etaf-telega-app" (model))
(declare-function etaf-telega--release "etaf-telega-app" (model))
(declare-function etaf-telega-send "etaf-telega-app" (text))
(declare-function etaf-telega--keep-draft "etaf-telega-app" (text))
(declare-function etaf-telega--can-post-p "etaf-telega-app" (chat))
(declare-function etaf-telega--no-post-text "etaf-telega-app" (chat))
(declare-function etaf-telega-attach-as "etaf-telega-app" (kind &optional path))
(declare-function etaf-telega-open-chat "etaf-telega-app" (id))
(declare-function etaf-telega-select-filter "etaf-telega-app" (key))
(declare-function etaf-telega-back "etaf-telega-app" ())
(declare-function etaf-telega-react "etaf-telega-app" (id key))
(declare-function etaf-telega-close-media "etaf-telega-app" ())
(declare-function etaf-telega--show-help "etaf-telega-app" ())
(declare-function etaf-telega--client-keys "etaf-telega-app" ())
(declare-function etaf-telega--list-keys "etaf-telega-app" (&optional compact has-chat))
(declare-function etaf-telega--chat-keys "etaf-telega-app" (&optional details-open compact))
(declare-function etaf-telega--details-keys "etaf-telega-app" (&optional compact))
(declare-function etaf-telega--list-direction "etaf-telega-app" (direction))
(declare-function etaf-telega--history-direction "etaf-telega-app" (direction))
(declare-function etaf-telega-swipe "etaf-telega-app" (direction))
(declare-function etaf-telega--history-scrolled "etaf-telega-app" (offset))
(declare-function etaf-telega--viewer-step "etaf-telega-app" (delta))
(declare-function etaf-telega-jump-newest "etaf-telega-app" ())
(declare-function etaf-telega-open-media "etaf-telega-app" (id))
(declare-function etaf-telega-show-message "etaf-telega-app" (id))
(declare-function etaf-telega-search-exit "etaf-telega-app" ())
(declare-function etaf-telega-search-clear-recent "etaf-telega-app" ())
(declare-function etaf-telega--search-focused "etaf-telega-app" ())
(declare-function etaf-telega--search-changed "etaf-telega-app" (query))
(declare-function etaf-telega--search-submit "etaf-telega-app" (query))
(declare-function etaf-telega--search-cancelled "etaf-telega-app" (query))
(defvar etaf-telega--composer-keys)
(defvar etaf-telega--sort-choices)
(defvar etaf-telega--chat-filter-choices)
(defvar etaf-telega--details-tabs)
(declare-function etaf-telega-model-send-options "etaf-telega-model" (model))
(declare-function etaf-telega-model-folders "etaf-telega-model" (model))
(declare-function etaf-telega-model-sort "etaf-telega-model" (model))
(declare-function etaf-telega-model-sort-invert "etaf-telega-model" (model))
(declare-function etaf-telega-model-chat-action "etaf-telega-model" (model chat-id))
(declare-function etaf-telega-model-search-messages "etaf-telega-model" (model))
(declare-function etaf-telega-model-chat-filter "etaf-telega-model" (model))
(declare-function etaf-telega-model-pinned-messages "etaf-telega-model" (model))
(declare-function etaf-telega-model-pinned-index "etaf-telega-model" (model))
(declare-function etaf-telega-model-topics "etaf-telega-model" (model))
(declare-function etaf-telega-model-topic "etaf-telega-model" (model))
(declare-function etaf-telega-model-thread "etaf-telega-model" (model))
(declare-function etaf-telega-model-scheduled "etaf-telega-model" (model))
(declare-function etaf-telega-model-marks "etaf-telega-model" (model))
(declare-function etaf-telega-model-spoiler-revealed-p "etaf-telega-model" (model id))
(declare-function etaf-telega-model-translation "etaf-telega-model" (model id))
(declare-function etaf-telega-model-details-tab "etaf-telega-model" (model))
(declare-function etaf-telega-model-details-members "etaf-telega-model" (model))
(declare-function etaf-telega-model-details-items "etaf-telega-model" (model))
(declare-function etaf-telega-toggle-silent "etaf-telega-app" ())
(declare-function etaf-telega-toggle-link-preview "etaf-telega-app" ())
(declare-function etaf-telega-toggle-markdown "etaf-telega-app" ())
(declare-function etaf-telega-clear-schedule "etaf-telega-app" ())
(declare-function etaf-telega--search-kind-select "etaf-telega-app" (kind))
(declare-function etaf-telega-chat-search "etaf-telega-app" ())
(declare-function etaf-telega-reply "etaf-telega-app" ())
(declare-function etaf-telega-edit "etaf-telega-app" ())
(declare-function etaf-telega-activate "etaf-telega-app" ())
(declare-function etaf-telega-chat-search-exit "etaf-telega-app" ())
(declare-function etaf-telega--chat-search-cancelled "etaf-telega-app" (query))
(declare-function etaf-telega--chat-search-changed "etaf-telega-app" (query))
(declare-function etaf-telega--compose-changed "etaf-telega-app" (text))
(declare-function etaf-telega--popover-choose "etaf-telega-app" (item))
(declare-function etaf-telega-toggle-details "etaf-telega-app" ())
(declare-function etaf-telega--list-menu-select "etaf-telega-app" (key))
(declare-function etaf-telega--chat-menu-select "etaf-telega-app" (key))
(declare-function etaf-telega-native "etaf-telega-app" (command))
(declare-function etaf-telega-chat-toggle-pin "etaf-telega-actions" (&optional chat-id))
(declare-function etaf-telega-chat-toggle-muted "etaf-telega-actions" (&optional chat-id))
(declare-function etaf-telega-chat-toggle-archive "etaf-telega-actions" (&optional chat-id))
(declare-function etaf-telega-chat-toggle-read "etaf-telega-actions" (&optional chat-id))
(declare-function etaf-telega-copy-message "etaf-telega-actions" (&optional message-id))
(declare-function etaf-telega-forward "etaf-telega-actions" (&optional to-chat-id send-copy))
(declare-function etaf-telega-delete-message "etaf-telega-actions" (&optional revoke no-confirm))
(declare-function etaf-telega-pin-message "etaf-telega-actions" (&optional message-id silent))
(declare-function etaf-telega-translate-message "etaf-telega-actions" (&optional message-id language))
(declare-function etaf-telega-toggle-mark "etaf-telega-actions" (&optional message-id))
(declare-function etaf-telega-clear-marks "etaf-telega-actions" ())
(declare-function etaf-telega-open-thread "etaf-telega-actions" (&optional message-id))
(declare-function etaf-telega-close-thread "etaf-telega-actions" ())
(declare-function etaf-telega-select-topic "etaf-telega-actions" (topic-id))
(declare-function etaf-telega-toggle-scheduled "etaf-telega-actions" ())
(declare-function etaf-telega-chat-filter "etaf-telega-actions" (filter))
(declare-function etaf-telega-cycle-pinned "etaf-telega-actions" ())
(declare-function etaf-telega-select-details-tab "etaf-telega-actions" (tab))
(declare-function etaf-telega-sort "etaf-telega-actions" (key &optional invert))
(declare-function etaf-telega--active-messages "etaf-telega-actions" (model))

(defvar etaf-telega--refs (obarray-make)
  "Private obarray holding the Host ref symbols of chat and message rows.")

(defun etaf-telega--ref (kind id)
  "Return the Host ref symbol of the KIND row (`chat' or `message') with ID."
  (let ((symbol (intern (format "%s:%s" kind id) etaf-telega--refs)))
    (unless (get symbol 'etaf-telega-kind)
      (put symbol 'etaf-telega-kind kind)
      (put symbol 'etaf-telega-id id))
    symbol))

(defun etaf-telega--ref-id (kind ref)
  "Return the row id carried by REF when it is a KIND row ref, else nil."
  (and (symbolp ref) (eq (get ref 'etaf-telega-kind) kind)
       (get ref 'etaf-telega-id)))

(defconst etaf-telega--pictograph-regexp
  "[\U0001F000-\U0001FAFF\U00002600-\U000027BF\U00002B00-\U00002BFF\uFE0F\u200D]"
  "Pictographic ranges whose fallback fonts grow the canvas line height.
Rows and pane headers keep a fixed row budget, so their text drops these
characters instead of letting a colour emoji font stretch the line.")

(defun etaf-telega--plain-text (text)
  "Return TEXT without pictographs or Telega's faces.
Pictographs would grow the canvas line height, and faces Telega attaches
to titles and entities would override the application's palette."
  (if (stringp text)
      (replace-regexp-in-string etaf-telega--pictograph-regexp ""
                                (substring-no-properties text))
    text))

(defun etaf-telega--one-line (text &optional limit)
  "Return TEXT's first line, truncated to LIMIT display cells.
Pictographs are removed so the row keeps the canvas line height."
  (let ((line (etaf-telega--plain-text
               (car (split-string (or text "") "\n" nil)))))
    (if (and limit (> (string-width line) limit))
        (concat (truncate-string-to-width line (max 1 (- limit 1))) "…")
      line)))

(defun etaf-telega--initial (title)
  "Return TITLE's avatar initial, skipping leading punctuation."
  (let* ((title (or title ""))
         (char (cl-find-if (lambda (character)
                             (string-match-p "\\w" (char-to-string character)))
                           (string-to-list title))))
    (if char (upcase (char-to-string char)) "?")))

(defun etaf-telega--count-label (count)
  "Return COUNT as a compact badge label for narrow columns."
  (cond ((>= count 10000) (format "%.0fK" (/ count 1000.0)))
        ((>= count 1000) (format "%.1fK" (/ count 1000.0)))
        (t (number-to-string count))))

(defun etaf-telega--message-body-text (message)
  "Return MESSAGE's body text."
  (or (plist-get message :text) ""))

(defun etaf-telega--media-label (kind)
  "Return KIND's short placeholder label."
  (pcase kind
    ('photo "[图片]")
    ('video "▶ 视频")
    ('video-note "◉ 视频消息")
    ('animation "▶ 动图")
    ('voice "[语音]")
    ('audio "[音频]")
    ('sticker "[贴纸]")
    ('file "[文件]")
    ('poll "[投票]")
    ('location "[位置]")
    ('contact "[联系人]")
    ('call "[通话]")
    ('dice "[骰子]")
    (_ "")))

(defun etaf-telega--format-size (size)
  "Return SIZE bytes as a short readable string."
  (cond ((or (null size) (zerop size)) "")
        ((< size 1024) (format "%dB" size))
        ((< size (* 1024 1024)) (format "%.0fK" (/ size 1024.0)))
        (t (format "%.1fM" (/ size (* 1024.0 1024.0))))))

(defun etaf-telega--message-extras (message)
  "Return MESSAGE's extra display lines (media, file, link)."
  (let ((kind (plist-get message :kind))
        (file (plist-get message :file))
        (link (plist-get message :link))
        lines)
    (when (and kind (not (memq kind '(text poll location contact call dice service video-note)))
               (not (and (plist-get message :media)
                         (memq kind '(photo sticker video animation)))))
      (push (if (and (eq kind 'file) file)
                (format "%s %s %s"
                        (etaf-telega--media-label kind)
                        (or (plist-get file :name) "")
                        (etaf-telega--format-size (plist-get file :size)))
              (etaf-telega--media-label kind))
            lines))
    (when link
      (push (format "链接 %s：%s"
                    (or (plist-get link :site) "")
                    (or (plist-get link :title) ""))
            lines))
    (mapcar #'etaf-telega--plain-text (nreverse lines))))

(defun etaf-telega--reply-text (reply)
  "Return REPLY's one-line quote text, naming its media when it has no text."
  (let ((text (etaf-telega--one-line (plist-get reply :text) 60)))
    (if (string-empty-p (string-trim text))
        (let ((label (etaf-telega--media-label (plist-get reply :kind))))
          (if (string-empty-p label) "消息" label))
      text)))

(defun etaf-telega--compose-label (compose)
  "Return COMPOSE's prompt line, or nil while plainly composing."
  (let ((target (plist-get compose :target)))
    (pcase (plist-get compose :kind)
      ('reply (format "回复 %s：%s"
                      (etaf-telega--plain-text (or (plist-get target :sender) "?"))
                      (etaf-telega--one-line (plist-get target :text) 40)))
      ('edit (format "编辑：%s"
                     (etaf-telega--one-line (plist-get target :text) 40)))
      (_ nil))))

(defun etaf-telega--send-chip (label action)
  "Return a clickable LABEL chip running ACTION."
  (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1)
                        :color (etaf-telega-color :accent)
                        :background-color (etaf-telega-color :surface-2)
                        :pointer 'hand :help-echo label
                        :role 'button :tab-index 0 :aria-label label :on-press action)
             (list (etaf-node 'text nil (list label)))))

(defun etaf-telega--send-options-strip (model)
  "Return the pending send options as clickable chips, or nil.
Each chip clears or toggles its option."
  (let* ((options (etaf-telega-model-send-options model))
         (chips (delq nil
                      (list (when (plist-get options :silent)
                              (etaf-telega--send-chip "静默"
                                                      #'etaf-telega-toggle-silent))
                            (when (plist-get options :no-preview)
                              (etaf-telega--send-chip "不预览链接"
                                                      #'etaf-telega-toggle-link-preview))
                            (when (plist-get options :at)
                              (etaf-telega--send-chip
                               (format "定时 %s"
                                       (format-time-string "%m-%d %H:%M"
                                                           (plist-get options :at)))
                               #'etaf-telega-clear-schedule))
                            (when (plist-get options :markdown)
                              (etaf-telega--send-chip "Markdown"
                                                      #'etaf-telega-toggle-markdown))))))
    (when chips
      (etaf-node 'flex (list :flex-direction 'row :align-items 'center
                             :column-gap '(ch 1) :width 'stretch
                             :padding-bottom '(lh 1))
                 chips))))

(defun etaf-telega--upload-strip (model)
  "Return the pending upload's progress line, or nil."
  (let ((upload (etaf-value (plist-get model :upload))))
    (when upload
      (etaf-node 'flex (list :flex-direction 'row :align-items 'center
                             :column-gap '(ch 1) :width 'stretch
                             :padding-bottom '(lh 1))
                 (list (etaf-node 'text (list :color (etaf-telega-color :accent))
                                  (list (format "正在上传 %s：%d%%"
                                                (or (plist-get upload :name) "文件")
                                                (round (* 100
                                                          (or (plist-get upload :progress)
                                                              0))))))
                       (etaf-node 'text (list :color (etaf-telega-color :muted))
                                  (list "C-c C-u 取消")))))))

(defun etaf-telega--popover-panel (model)
  "Return the composer's open completion popover, or nil."
  (let ((popover (etaf-value (plist-get model :popover))))
    (when popover
      (let ((index (or (plist-get popover :index) 0)))
        (etaf-node
         'flex (list :flex-direction 'column :width 'stretch
                     :background-color (etaf-telega-color :surface-2)
                     :border (list '(px 1) 'solid (etaf-telega-color :border))
                     :padding '((lh 0) (ch 1)) :margin-bottom '(lh 1)
                     :max-height '(lh 9) :overflow 'hidden)
         (append
          (list (etaf-node 'text (list :color (etaf-telega-color :muted)
                                       :font-weight 'bold)
                           (list (format "%s · C-n/C-p 选择 · RET/C-c C-j 插入"
                                         (or (plist-get popover :title) "")))))
          (cl-loop for item in (plist-get popover :items)
                   for i from 0
                   collect
                   (let ((entry item))
                     (etaf-node
                      'flex (list :flex-direction 'row :align-items 'center
                                  :column-gap '(ch 1) :width 'stretch
                                  :background-color (when (= i index)
                                                      (etaf-telega-color :selected))
                                  :role 'button :tab-index 0
                                  :aria-label (plist-get entry :label)
                                  :hover-style
                                  (unless (= i index)
                                    (list :background-color (etaf-telega-color :selected)))
                                  :on-press (lambda ()
                                              (etaf-telega--popover-choose entry)))
                      (list (etaf-node 'text nil (list (plist-get entry :label)))))))))))))

(defun etaf-telega--group-digits (count)
  "Return natural number COUNT with thousands separated by commas."
  (let ((digits (number-to-string count)))
    (while (string-match "\\([0-9]\\)\\([0-9]\\{3\\}\\)\\(?:,\\|$\\)" digits)
      (setq digits (replace-match "\\1,\\2" t nil digits)))
    digits))

(defun etaf-telega--chat-meta (chat &optional action)
  "Return CHAT's one-line meta text: live ACTION, members or presence."
  (if (and (stringp action) (not (string-empty-p action)))
      action
    (let ((members (plist-get chat :members))
          (username (or (plist-get chat :username) "")))
      (pcase (plist-get chat :kind)
        ('channel (if members
                      (format "%s 位订阅者" (etaf-telega--group-digits members))
                    "频道"))
        ('group (if members
                    (format "%s 位成员%s"
                            (etaf-telega--group-digits members)
                            (if (plist-get chat :is-forum) " · 论坛" ""))
                  (if (plist-get chat :is-forum) "论坛群组" "群组")))
        ('private (cond ((plist-get chat :is-saved) "收藏夹")
                        ((plist-get chat :is-bot) "机器人")
                        ((plist-get chat :online) "在线")
                        ((not (string-empty-p username)) (format "@%s" username))
                        (t "私聊")))
        (_ "")))))

;;;; Root list

(defconst etaf-telega-filters
  '((main . "全部") (important . "重要") (online . "在线")
    (unread . "未读") (private . "私聊")
    (groups . "群组") (channels . "频道") (archived . "归档"))
  "Chat filters shown in the root tab strip.")

(defun etaf-telega--filter-chats (chats key &optional folders)
  "Return CHATS matching built-in filter or folder KEY."
  (cond
   ((and (consp key) (eq (car key) 'folder))
    (let* ((fid (cdr key))
           (folder (cl-find fid folders
                            :key (lambda (f) (plist-get f :id)) :test #'equal))
           (ftitle (and folder (plist-get folder :title))))
      (cl-remove-if-not
       (lambda (chat)
         (let ((cfolders (plist-get chat :folders)))
           (or (member fid cfolders)
               (and ftitle (member ftitle cfolders)))))
       chats)))
   (t
    (pcase key
      ('main (cl-remove-if (lambda (chat) (plist-get chat :archived)) chats))
      ('unread (cl-remove-if-not
                (lambda (chat)
                  (and (not (plist-get chat :archived))
                       (or (> (or (plist-get chat :unread) 0) 0)
                           (plist-get chat :marked-unread))))
                chats))
      ('important (cl-remove-if-not
                   (lambda (chat)
                     (or (> (or (plist-get chat :mention) 0) 0)
                         (and (not (plist-get chat :muted))
                              (not (plist-get chat :archived))
                              (> (or (plist-get chat :unread) 0) 0))))
                   chats))
      ('online (cl-remove-if-not (lambda (chat) (plist-get chat :online)) chats))
      ('private (cl-remove-if-not (lambda (chat)
                                    (eq (plist-get chat :kind) 'private)) chats))
      ('groups (cl-remove-if-not (lambda (chat)
                                   (eq (plist-get chat :kind) 'group)) chats))
      ('channels (cl-remove-if-not (lambda (chat)
                                     (eq (plist-get chat :kind) 'channel)) chats))
      ('archived (cl-remove-if-not (lambda (chat)
                                     (plist-get chat :archived)) chats))
      (_ chats)))))

(defun etaf-telega--sort-chats (chats key invert)
  "Return CHATS sorted by KEY (`default', `unread', `title', `members').
INVERT reverses the sort order."
  (let ((sorted
         (pcase key
           ('unread
            (sort (copy-sequence chats)
                  (lambda (a b)
                    (> (or (plist-get a :unread) 0)
                       (or (plist-get b :unread) 0)))))
           ('title
            (sort (copy-sequence chats)
                  (lambda (a b)
                    (string-lessp (downcase (or (plist-get a :title) ""))
                                  (downcase (or (plist-get b :title) ""))))))
           ('members
            (sort (copy-sequence chats)
                  (lambda (a b)
                    (> (or (plist-get a :members) 0)
                       (or (plist-get b :members) 0)))))
           (_ (copy-sequence chats)))))
    (if invert (nreverse sorted) sorted)))

(defun etaf-telega--filter-items (chats &optional folders)
  "Return the filter and folder tab items over CHATS, with unread chat counts."
  (append
   (mapcar (lambda (entry)
             (let* ((matching (etaf-telega--filter-chats chats (car entry) folders))
                    (unread (cl-count-if (lambda (chat)
                                           (or (> (or (plist-get chat :unread) 0) 0)
                                               (plist-get chat :marked-unread)))
                                         matching)))
               (append (list :key (car entry) :label (cdr entry))
                       (when (> unread 0) (list :count unread)))))
           etaf-telega-filters)
   (mapcar (lambda (folder)
             (let* ((key (cons 'folder (plist-get folder :id)))
                    (matching (etaf-telega--filter-chats chats key folders))
                    (unread (cl-count-if (lambda (chat)
                                           (> (or (plist-get chat :unread) 0) 0))
                                         matching)))
               (append (list :key key
                             :label (etaf-telega--plain-text
                                     (or (plist-get folder :title) "文件夹")))
                       (when (> unread 0) (list :count unread)))))
           folders)))

;;;; Layout

(defcustom etaf-telega-split-columns 120
  "Narrowest window, in columns, that shows the list beside the open chat.
Narrower windows show one screen at a time in Telega's compact line style;
wider ones use Telegram's two-pane layout with message bubbles."
  :type 'natnum
  :group 'etaf-telega)

(defconst etaf-telega--list-pane-columns 52
  "Default width, in columns, of the conversation list beside the chat.")

(defconst etaf-telega--list-pane-min-columns 30
  "Narrowest width, in columns, the list pane can be dragged to.")

(defconst etaf-telega--chat-pane-min-columns 64
  "Narrowest chat, in columns, kept beside the list and the details pane.
When the details pane would squeeze the chat below it, the list hides.")

(defconst etaf-telega--details-pane-columns 44
  "Width, in columns, of the chat details pane.")

(defun etaf-telega--cell ()
  "Return (CHAR-WIDTH . LINE-HEIGHT) pixels of the canvas being drawn.
`ch' and `lh' resolve against the canvas's own face, so a text scale keeps the
grid, the panes and the thumbnails inside the region they measured."
  (let ((metrics (ignore-errors (etaf-display-metrics))))
    (cons (max 1 (or (plist-get metrics :char-width) (frame-char-width)))
          (max 1 (or (plist-get metrics :line-height) (frame-char-height))))))

(defun etaf-telega--columns ()
  "Return the canvas width in columns; the read is reactive.
The width is the host region's, so the client adapts when a desktop or
pane embeds it instead of the whole buffer (see `etaf-viewport')."
  (/ (or (car (etaf-viewport)) 0) (car (etaf-telega--cell))))

(defun etaf-telega--layout ()
  "Return the layout the canvas width selects: `compact' or `split'.
The read is reactive, so a resize across the threshold switches layouts."
  (if (< (etaf-telega--columns) etaf-telega-split-columns) 'compact 'split))

(defun etaf-telega--list-pixels (model)
  "Return the list pane width in pixels: MODEL's dragged width or the default.
The width stays between the minimum and half the canvas."
  (let* ((cw (car (etaf-telega--cell)))
         (canvas (or (car (etaf-viewport)) 0))
         (width (or (etaf-value (plist-get model :list-width))
                    (* etaf-telega--list-pane-columns cw))))
    (round (max (* etaf-telega--list-pane-min-columns cw)
                (min width (/ canvas 2))))))

(defun etaf-telega--pane-style (ref &optional width keys)
  "Return the style of a full-height pane with REF answering KEYS.
A pane with WIDTH keeps it; one without grows into the remaining width."
  (append (list :ref ref :flex-direction 'column :min-width '(ch 0)
                :min-height '(lh 0) :keys keys
                :region (pcase ref
                          ('telega-list-pane
                           '(:id telega-list :label "会话列表" :key ?w :direct t
                             :number-mode activate
                             :neighbors (:right telega-chat)))
                          ('telega-details-pane
                           '(:id telega-details :label "对话信息" :key ?r :direct t
                             :number-mode activate
                             :neighbors (:left telega-chat))))
                :aria-label (pcase ref
                              ('telega-list-pane "会话列表")
                              ('telega-chat-pane "消息区")
                              ('telega-details-pane "对话信息")))
          (if width
              (list :width width :flex-shrink 0)
            (list :flex-grow 1 :flex-basis '(ch 0)))))

;;;; Bars

(defun etaf-telega--spacer ()
  "Return a flexible gap that pushes the following items to the end."
  (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
             (list "")))

(defun etaf-telega--bar-button (icon help action)
  "Return a flat app bar icon button showing ICON that runs ACTION.
HELP is its tooltip; the icon is muted and its cell tints on hover."
  (let ((color (etaf-telega-color :muted)))
    (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1) :color color
                          :hover-style (list :background-color
                                             (etaf-telega-color :surface-2))
                          :pointer 'hand :help-echo help
                          :role 'button :tab-index 0 :aria-label help :on-press action)
               (list (etaf-ui-icon icon :color color :min-width 1)))))

(defun etaf-telega--bar-menu (icon label items on-select placement)
  "Return an app bar ICON opening the menu of ITEMS, named LABEL.
ON-SELECT receives the chosen item's key; PLACEMENT follows `etaf-popover'."
  (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1)
                        :color (etaf-telega-color :muted))
             (list (etaf-node 'etaf-dropdown-menu
                              (list :icon icon :label label :items items
                                    :on-select on-select :width '(ch 28)
                                    :placement placement)
                              nil))))

(defun etaf-telega--bar (children &optional field)
  "Return a three-line header band centering the non-nil CHILDREN.
Every pane's header has this height, so headers side by side line up.
FIELD non-nil drops the band's own block padding because a search field
among CHILDREN is already three lines tall."
  (etaf-node 'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                         :width 'stretch
                         :padding (list (if field '(lh 0) '(lh 1)) '(ch 1))
                         :column-gap '(ch 1)
                         :background-color (etaf-telega-color :surface)
                         :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
             (delq nil children)))

(defun etaf-telega--bar-title (title subtitle &optional color)
  "Return bold TITLE in COLOR followed by muted SUBTITLE on one line.
The title keeps its width first; the subtitle is clipped before it."
  (etaf-node 'flex (list :flex-direction 'row :column-gap '(ch 2)
                         :flex-shrink 1 :min-width '(ch 0))
             (delq nil
                   (list (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none
                                               :flex-shrink 1 :min-width '(ch 0))
                                    (list (etaf-node 'text
                                                     (list :font-weight 'bold
                                                           :color (or color (etaf-telega-color :ink)))
                                                     (list title))))
                         (and subtitle (not (string-empty-p subtitle))
                              (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none
                                                    :flex-shrink 100 :min-width '(ch 0))
                                         (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                          (list subtitle)))))))))

(defun etaf-telega--list-menu-items (me)
  "Return the list menu items, headed by account name ME."
  (list (list :key 'account :label (if (string-empty-p me) "未登录" me)
              :icon 'account :disabled t)
        (list :key 'saved :label "收藏夹 (C-c g s)" :icon 'bookmark)
        (list :key 'folders :label "分组与文件夹 (F)" :icon 'folder)
        (list :key 'sort :label "会话排序 (\\)" :icon 'filter)
        (list :key 'create :label "新建对话 (N)" :icon 'plus)
        (list :key 'join :label "通过链接加入 (J)" :icon 'users)
        (list :key 'help :label "键盘快捷键" :icon 'info)
        (list :key 'theme :label "切换主题 (T)" :icon 'settings)
        (list :key 'close :label "关闭 (Q)" :icon 'close)))

(etaf-define-component etaf-telega-list-bar (&key model)
  "Render the list header: the menu, or search's back button, and the search.
Until the account is ready the empty search field shows the connection
state instead of its prompt."
  :render
  (let* ((status (or (etaf-value (plist-get model :status)) ""))
         (ready (equal status "就绪"))
         (me-obj (etaf-value (plist-get model :me)))
         (me (etaf-telega--plain-text (or (plist-get me-obj :name) "")))
         (placeholder (cond ((or ready me-obj) "搜索")
                            ((string-empty-p status) "搜索")
                            (t (etaf-telega--one-line status 18)))))
    (etaf-telega--bar
     (list (etaf-node 'etaf-region-badge
                      (list :region-id 'telega-list :shortcut "w") nil)
           (if (etaf-value (plist-get model :searching))
               (etaf-telega--bar-button 'chevron-left "退出搜索 (ESC)"
                                        #'etaf-telega-search-exit)
             (etaf-telega--bar-menu 'menu "菜单" (etaf-telega--list-menu-items me)
                                    #'etaf-telega--list-menu-select 'bottom-start))
           (etaf-view
            (etaf-search-field :ref 'telega-search :value (plist-get model :search)
                               :placeholder placeholder :icon t
                               :on-change #'etaf-telega--search-changed
                               :on-focus #'etaf-telega--search-focused
                               :on-submit #'etaf-telega--search-submit
                               :on-cancel #'etaf-telega--search-cancelled)))
     t)))

(defconst etaf-telega--chat-menu-items
  '((:key details :label "对话信息 (C-c i)" :icon info)
    (:key search :label "搜索消息 (/)" :icon search)
    (:key filter :label "按类型筛选 (C-c /)" :icon filter)
    (:key scheduled :label "定时消息 (C-c S)" :icon clock)
    (:key topics :label "论坛话题 (C-c T)" :icon list)
    (:key poll :label "发起投票" :icon check)
    (:key newest :label "跳到最新消息 (>)" :icon chevron-down)
    (:key reload :label "重新载入 (g)" :icon refresh)
    (:key help :label "键盘快捷键" :icon info)
    (:key back :label "关闭对话 (q)" :icon close))
  "Items of the chat header's more menu.")

(etaf-define-component etaf-telega-chat-bar (&key model back)
  "Render the open chat's header; BACK adds the return-to-list button.
The title and member count (or live typing status) lead; message search,
the details pane switch and the more menu end the band."
  :render
  (let* ((chat (etaf-value (plist-get model :chat)))
         (chat-id (plist-get chat :id))
         (title (or (plist-get chat :title) "?"))
         (action (or (and chat-id (etaf-telega-model-chat-action model chat-id))
                     (plist-get chat :action)))
         (topic (etaf-telega-model-topic model))
         (subtitle (if topic
                       (format "话题：%s" (etaf-telega--plain-text (plist-get topic :title)))
                     (etaf-telega--chat-meta chat action)))
         (query (etaf-value (plist-get model :chat-search)))
         (back (and back (etaf-telega--bar-button 'chevron-left "返回会话列表 (q)"
                                                  #'etaf-telega-back))))
    (if query
        (etaf-telega--bar
         (list (etaf-telega--bar-button 'chevron-left "关闭搜索 (ESC)"
                                        #'etaf-telega-chat-search-exit)
               (etaf-view
                (etaf-search-field :ref 'telega-chat-search
                                   :value (plist-get model :chat-search)
                                   :placeholder "搜索消息" :icon t
                                   :on-change #'etaf-telega--chat-search-changed
                                   :on-cancel #'etaf-telega--chat-search-cancelled)))
         t)
      (etaf-telega--bar
       (list back
             (etaf-node 'etaf-region-badge
                        (list :region-id 'telega-chat :shortcut "t") nil)
             (etaf-node 'box (list :flex-shrink 1 :flex-grow 1 :flex-basis '(ch 0)
                                   :min-width '(ch 0) :padding-inline '(ch 1))
                        (list (etaf-telega--bar-title
                               (concat (etaf-telega--plain-text title)
                                       (if (plist-get chat :verified) " ✓" "")
                                       (if (plist-get chat :is-bot) " [Bot]" ""))
                               subtitle)))
             (etaf-telega--bar-button 'search "搜索消息 (/)" #'etaf-telega-chat-search)
             (etaf-telega--bar-button 'sidebar "对话信息 (C-c i / r)"
                                      #'etaf-telega-toggle-details)
             (etaf-telega--bar-help)
             (etaf-telega--bar-menu 'more-vertical "更多" etaf-telega--chat-menu-items
                                    #'etaf-telega--chat-menu-select 'bottom-end))))))

;;;; Conversation list

(defun etaf-telega--clip (text color &rest props)
  "Return one line of TEXT in COLOR clipped to the width it is given.
In a row it takes the free width.  PROPS add text style such as
`:font-weight'."
  (etaf-node 'box (list :flex-grow 1 :flex-basis 'auto :flex-shrink 1
                        :width 'stretch :min-width '(ch 0)
                        :overflow 'hidden :wrap-mode 'none)
             (list (etaf-node 'text (append (list :color color) props) (list text)))))

(defun etaf-telega--unread-badge (unread muted)
  "Return the pill counting UNREAD messages, gray when MUTED."
  (etaf-node 'box (list :padding-inline '(ch 1) :font-weight 'bold
                        :color (if muted (etaf-telega-color :ink) "#FFFFFF")
                        :background-color (if muted (etaf-telega-color :border)
                                            (etaf-telega-color :accent)))
             (list (etaf-telega--count-label unread))))

(defun etaf-telega--strip-capacity (columns)
  "Return max Layer 3 action items that fit cleanly inside COLUMNS.
`etaf-action-strip' renders a single nowrap row; keeping item count within
the pane's width prevents flex-shrink from collapsing labels."
  (max 2 (min 6 (/ (max 20 (- (or columns 60) 13)) 10))))

(defun etaf-telega--chat-item-actions (chat &optional max-items)
  "Return Layer 3 `:item-actions' for CHAT bounded by MAX-ITEMS."
  (let ((id (plist-get chat :id))
        (muted (plist-get chat :muted))
        (unread (or (plist-get chat :unread) 0))
        (marked-unread (plist-get chat :marked-unread)))
    (seq-take
     (list (list "打开" (lambda () (etaf-telega-open-chat id)))
           (list (if (plist-get chat :pinned) "撤顶" "置顶")
                 (lambda () (etaf-telega-chat-toggle-pin id)))
           (list (if muted "开声" "静音")
                 (lambda () (etaf-telega-chat-toggle-muted id)))
           (list (if (or (> unread 0) marked-unread) "已读" "未读")
                 (lambda () (etaf-telega-chat-toggle-read id)))
           (list (if (plist-get chat :archived) "撤档" "归档")
                 (lambda () (etaf-telega-chat-toggle-archive id))))
     (or max-items 4))))

(etaf-define-component etaf-telega-chat-row (&key chat selected action max-actions)
  "Render CHAT as a four-line row; SELECTED is the cursor selector.
ACTION carries a live typing/uploading indicator for CHAT when active."
  :render
  (let* ((id (plist-get chat :id))
         (row-ref (etaf-telega--ref 'chat id))
         (title (or (plist-get chat :title) "?"))
         (title-display (concat (etaf-telega--plain-text title)
                                (if (plist-get chat :verified) " ✓" "")
                                (if (plist-get chat :is-bot) " [Bot]" "")
                                (if (plist-get chat :is-forum) " [话题]" "")))
         (unread (or (plist-get chat :unread) 0))
         (marked-unread (plist-get chat :marked-unread))
         (mention (or (plist-get chat :mention) 0))
         (unread-react (or (plist-get chat :unread-reactions) 0))
         (muted (plist-get chat :muted))
         (author (plist-get chat :author))
         (draft (let ((d (plist-get chat :draft)))
                  (and (stringp d) (not (string-empty-p (string-trim d))) d)))
         (live-action (or action (plist-get chat :action)))
         (preview (etaf-telega--plain-text (or (plist-get chat :preview) "")))
         (current (funcall selected id))
         (muted-color (if current (etaf-telega-color :ink) (etaf-telega-color :muted))))
    (etaf-node
     'flex (list :ref row-ref
                 :number-item t
                 :item-actions (etaf-telega--chat-item-actions chat max-actions)
                 :flex-direction 'column :width 'stretch
                 :background-color (if current (etaf-telega-color :selected)
                                     (etaf-telega-color :bg))
                 :hover-style (unless current
                                (list :background-color (etaf-telega-color :surface-2)))
                 :role 'button :tab-index 0 :aria-selected (and current t)
                 :on-press (lambda () (etaf-telega-open-chat id)))
     (list
      (etaf-node
       'flex (list :flex-direction 'row :align-items 'flex-start :width 'stretch
                   :padding-inline '(ch 1) :column-gap '(ch 1))
       (list
        (etaf-node 'etaf-number-gutter (list :ref row-ref :width 2) nil)
        (etaf-node 'etaf-avatar
                   (list :name title :initials (etaf-telega--initial title)
                         :src (plist-get chat :photo) :size '(ch 6) :lines 4
                         :background (etaf-telega-sender-color title))
                   nil)
        (etaf-node
         'flex (list :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0)
                     :min-width '(ch 0) :padding-top '(lh 1)
                     :border-bottom (list '(px 1) 'solid
                                          (if current (etaf-telega-color :selected)
                                            (etaf-telega-color :hairline))))
         (list
          (etaf-node 'flex (list :flex-direction 'row :align-items 'center
                                 :width 'stretch :column-gap '(ch 1))
                     (delq nil
                           (list (etaf-telega--clip title-display
                                                    (etaf-telega-color :ink)
                                                    :font-weight 'bold)
                                 (and (plist-get chat :online)
                                      (etaf-node 'text (list :color (etaf-telega-color :ok))
                                                 (list "●")))
                                 (and muted (etaf-ui-icon 'bell-off :min-width 1
                                                          :color muted-color))
                                 (etaf-node 'text (list :color muted-color)
                                            (list (or (plist-get chat :time) ""))))))
          (etaf-node
           'flex (list :flex-direction 'row :align-items 'flex-end :width 'stretch
                       :column-gap '(ch 1))
           (delq nil
                 (list
                  (cond
                   ((and (stringp live-action) (not (string-empty-p live-action)))
                    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                          :height '(lh 2) :overflow 'hidden)
                               (list (etaf-node 'text (list :color (etaf-telega-color :accent)
                                                            :font-style 'italic)
                                                (list live-action)))))
                   (draft
                    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                          :height '(lh 2) :overflow 'hidden)
                               (list (etaf-node 'text (list :color (etaf-telega-color :danger))
                                                (list (format "草稿：%s"
                                                              (etaf-telega--one-line draft 48)))))))
                   ((and author (not (string-empty-p author)))
                    (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                           :flex-basis '(ch 0) :min-width '(ch 0))
                               (list (etaf-telega--clip (etaf-telega--plain-text author)
                                                        (etaf-telega-color :ink))
                                     (etaf-telega--clip (etaf-telega--one-line preview)
                                                        muted-color))))
                   (t
                    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                          :height '(lh 2) :overflow 'hidden)
                               (list (etaf-node 'text (list :color muted-color)
                                                (list (replace-regexp-in-string
                                                       "[\n\t ]+" " " preview)))))))
                  (and (> unread-react 0)
                       (etaf-node 'text (list :color (etaf-telega-color :accent))
                                  (list "♥")))
                  (and (> mention 0)
                       (etaf-ui-icon 'at :min-width 1 :color (etaf-telega-color :accent)))
                  (cond ((> unread 0) (etaf-telega--unread-badge unread muted))
                        (marked-unread
                         (etaf-node 'box (list :padding-inline '(ch 1)
                                               :color "#FFFFFF"
                                               :background-color (etaf-telega-color :accent))
                                    (list "●")))
                        ((plist-get chat :pinned)
                         (etaf-ui-icon 'pin :min-width 1 :color muted-color))))))))))
      (etaf-node 'etaf-action-strip (list :ref row-ref) nil)))))

(defun etaf-telega--scroll-body (ref &rest props)
  "Return the style of a scrolling screen body with REF and extra PROPS.
The body takes the height its fixed siblings leave in the shell."
  (append (list :ref ref :overflow 'scroll :width 'stretch :flex-grow 1
                :flex-basis '(lh 0) :min-height '(lh 0))
          props))

(defconst etaf-telega--search-kinds
  '((all . "全部") (private . "私聊") (group . "群组")
    (channel . "频道") (public . "公开") (messages . "消息"))
  "Kinds of conversation or message search tabs.")

(defun etaf-telega--search-chats (chats query kind)
  "Return CHATS of KIND, or `all'/`public', whose title or username contains QUERY."
  (let ((needle (downcase (string-trim (or query "")))))
    (cl-remove-if-not
     (lambda (chat)
       (and (or (memq kind '(all public)) (eq (plist-get chat :kind) kind))
            (or (string-empty-p needle)
                (string-search needle (downcase (etaf-telega--plain-text
                                                 (or (plist-get chat :title) ""))))
                (string-search needle (downcase (or (plist-get chat :username) ""))))))
     chats)))

(defun etaf-telega--list-chats (model)
  "Return the conversations MODEL's list pane shows, in order.
While searching these are the matches of the query, or the recently
opened results before anything is typed; otherwise the active filter or
folder sorted by the active sort mode."
  (let ((chats (etaf-value (plist-get model :chats))))
    (if (etaf-value (plist-get model :searching))
        (let ((query (or (etaf-value (plist-get model :search)) ""))
              (kind (etaf-value (plist-get model :search-kind))))
          (cond
           ((eq kind 'messages) nil)
           ((eq kind 'public)
            (etaf-value (plist-get model :search-results)))
           ((string-empty-p (string-trim query))
            (etaf-telega--search-chats
             (delq nil (mapcar (lambda (id)
                                 (cl-find id chats :key (lambda (chat) (plist-get chat :id))
                                          :test #'equal))
                               (etaf-value (plist-get model :recent))))
             query kind))
           (t
            ;; Local matches stay instant; the backend's server-side results
            ;; add conversations the list has not loaded.
            (let* ((local (etaf-telega--search-chats chats query kind))
                   (found (etaf-telega--search-chats
                           (etaf-value (plist-get model :search-results))
                           query kind)))
              (append local
                      (cl-remove-if
                       (lambda (chat)
                         (cl-find (plist-get chat :id) local
                                  :key (lambda (item) (plist-get item :id))
                                  :test #'equal))
                       found))))))
      (etaf-telega--sort-chats
       (etaf-telega--filter-chats chats
                                  (etaf-value (plist-get model :filter))
                                  (etaf-telega-model-folders model))
       (etaf-telega-model-sort model)
       (etaf-telega-model-sort-invert model)))))

(defun etaf-telega--frequent-chats (chats count)
  "Return COUNT conversations of CHATS to offer as frequent contacts.
People come before groups and channels, each in the list's order."
  (let ((chats (cl-remove-if (lambda (chat) (plist-get chat :archived)) chats)))
    (seq-take (append (cl-remove-if-not (lambda (chat) (eq (plist-get chat :kind) 'private))
                                        chats)
                      (cl-remove-if (lambda (chat) (eq (plist-get chat :kind) 'private))
                                    chats))
              count)))

(defun etaf-telega--section-title (title &optional action label)
  "Return a muted section TITLE line; LABEL is a link running ACTION."
  (etaf-node 'flex (list :flex-direction 'row :width 'stretch
                         :padding-inline '(ch 2) :padding-top '(lh 1))
             (delq nil
                   (list (etaf-node 'text (list :font-weight 'bold
                                                :color (etaf-telega-color :muted))
                                    (list title))
                         (etaf-telega--spacer)
                         (and action
                              (etaf-node 'box (list :color (etaf-telega-color :accent)
                                                    :pointer 'hand :role 'button :tab-index 0
                                                    :help-echo label :on-press action)
                                         (list label)))))))

(defun etaf-telega--frequent-contact (chat)
  "Return CHAT as a frequent contact: its avatar over its clipped name."
  (let* ((id (plist-get chat :id))
         (title (or (plist-get chat :title) "?")))
    (etaf-node 'flex (list :flex-direction 'column :align-items 'center
                           :width '(ch 8) :flex-shrink 0
                           :pointer 'hand :role 'button :tab-index 0 :help-echo title
                           :hover-style (list :background-color
                                              (etaf-telega-color :surface-2))
                           :on-press (lambda () (etaf-telega-open-chat id)))
               (list (etaf-node 'etaf-avatar
                                (list :name title :initials (etaf-telega--initial title)
                                      :src (plist-get chat :photo) :size '(ch 6) :lines 4
                                      :background (etaf-telega-sender-color title))
                                nil)
                     (etaf-node 'box (list :width 'stretch :overflow 'hidden
                                           :wrap-mode 'none :text-align 'center)
                                (list (etaf-node 'text (list :color (etaf-telega-color :ink))
                                                 (list (etaf-telega--plain-text title)))))))))

(etaf-define-component etaf-telega-search-row (&key chat selected)
  "Render CHAT as a two-line search result; SELECTED is the cursor selector.
A two-line avatar sits beside the title over its member count or presence."
  :render
  (let* ((id (plist-get chat :id))
         (row-ref (etaf-telega--ref 'chat id))
         (title (or (plist-get chat :title) "?"))
         (current (funcall selected id)))
    (etaf-node
     'flex (list :ref row-ref
                 :number-item t
                 :flex-direction 'row :align-items 'center :width 'stretch
                 :padding-inline '(ch 2) :column-gap '(ch 2)
                 :background-color (if current (etaf-telega-color :selected)
                                     (etaf-telega-color :bg))
                 :hover-style (unless current
                                (list :background-color (etaf-telega-color :surface-2)))
                 :role 'button :tab-index 0 :aria-selected (and current t)
                 :on-press (lambda () (etaf-telega-open-chat id)))
     (list (etaf-node 'etaf-number-gutter (list :ref row-ref :width 2) nil)
           (etaf-node 'etaf-avatar
                      (list :name title :initials (etaf-telega--initial title)
                            :src (plist-get chat :photo) :size '(ch 4) :lines 2
                            :background (etaf-telega-sender-color title))
                      nil)
           (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                  :flex-basis '(ch 0) :min-width '(ch 0))
                      (list (etaf-telega--clip (etaf-telega--plain-text title)
                                               (etaf-telega-color :ink)
                                               :font-weight 'bold)
                            (etaf-telega--clip (etaf-telega--chat-meta chat)
                                               (if current (etaf-telega-color :ink)
                                                 (etaf-telega-color :muted)))))))))

(defun etaf-telega--muted-line (text)
  "Return a padded muted line of TEXT for an empty list."
  (etaf-node 'box (list :padding '((lh 1) (ch 2)) :color (etaf-telega-color :muted))
             (list text)))

(defun etaf-telega--global-message-row (item idx)
  "Render one global message search result ITEM at index IDX."
  (let* ((cid (plist-get item :chat-id))
         (ctitle (etaf-telega--plain-text (or (plist-get item :chat-title) "?")))
         (msg (plist-get item :message))
         (mid (plist-get msg :id))
         (sender (etaf-telega--plain-text (or (plist-get msg :sender) "")))
         (snippet (etaf-telega--one-line (or (plist-get msg :text) "") 48))
         (row-ref (etaf-telega--ref 'gmsg (format "%s:%s:%d" cid mid idx))))
    (etaf-node
     'flex (list :ref row-ref :number-item t
                 :flex-direction 'row :align-items 'flex-start :width 'stretch
                 :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                 :border-bottom (list '(px 1) 'solid (etaf-telega-color :hairline))
                 :pointer 'hand :role 'button :tab-index 0
                 :aria-label (format "%s：%s" ctitle snippet)
                 :hover-style (list :background-color (etaf-telega-color :surface-2))
                 :on-press (lambda ()
                             (etaf-telega-open-chat cid)
                             (when mid (etaf-telega-show-message mid))))
     (list (etaf-node 'etaf-number-gutter (list :ref row-ref :width 2) nil)
           (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                  :flex-basis '(ch 0) :min-width '(ch 0))
                      (list (etaf-node 'flex (list :flex-direction 'row :width 'stretch
                                                   :column-gap '(ch 1))
                                       (list (etaf-telega--clip ctitle
                                                                (etaf-telega-color :ink)
                                                                :font-weight 'bold)
                                             (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                        (list (or (plist-get msg :time) "")))))
                            (etaf-telega--clip
                             (if (string-empty-p sender)
                                 snippet
                               (format "%s：%s" sender snippet))
                             (etaf-telega-color :muted))))))))

(etaf-define-component etaf-telega-search-results (&key model selected columns)
  "Render the list search below the header in a pane COLUMNS wide.
Kind tabs narrow conversations, search public chats, or search global
messages.  SELECTED is the cursor selector."
  :render
  (let* ((query (string-trim (or (etaf-value (plist-get model :search)) "")))
         (kind (etaf-value (plist-get model :search-kind)))
         (chats (etaf-value (plist-get model :chats)))
         (msg-results (and (eq kind 'messages) (etaf-telega-model-search-messages model)))
         (results (unless (eq kind 'messages) (etaf-telega--list-chats model)))
         (rows (cond
                ((eq kind 'messages)
                 (when msg-results
                   (list (etaf-node
                          'flex (list :flex-direction 'column :width 'stretch
                                      :focus-group 'vertical)
                          (cl-loop for item in msg-results for i from 0
                                   collect (etaf-telega--global-message-row item i))))))
                (results
                 (list (etaf-node
                        'flex (list :flex-direction 'column :width 'stretch
                                    :focus-group 'vertical)
                        (mapcar (lambda (chat)
                                  (etaf-view (etaf-telega-search-row
                                              :key (plist-get chat :id)
                                              :chat chat :selected selected)))
                                results)))))))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :flex-grow 1
                 :flex-basis '(lh 0) :min-height '(lh 0))
     (list
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :width 'stretch
                   :padding-inline '(ch 1)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-view
              (etaf-tabs :items (mapcar (lambda (entry)
                                          (list :key (car entry) :label (cdr entry)))
                                        etaf-telega--search-kinds)
                         :active kind
                         :on-change #'etaf-telega--search-kind-select))))
      (etaf-node
       'box (etaf-telega--scroll-body 'telega-list)
       (list
        (etaf-node
         'flex (list :flex-direction 'column :width 'stretch)
         (if (string-empty-p query)
             (if (memq kind '(public messages))
                 (list (etaf-telega--muted-line
                        (if (eq kind 'public)
                            "输入公开群组、频道名或 @username 进行全局搜索"
                          "输入关键词搜索全部对话中的消息")))
               (let ((frequent (etaf-telega--frequent-chats
                                chats (max 1 (/ (- columns 2) 10)))))
                 (append
                  (when frequent
                    (list (etaf-telega--section-title "常用联系人")
                          (etaf-node 'flex (list :flex-direction 'row :width 'stretch
                                                 :padding '((lh 1) (ch 1))
                                                 :column-gap '(ch 2)
                                                 :focus-group 'horizontal)
                                     (mapcar #'etaf-telega--frequent-contact frequent))))
                  (list (etaf-telega--section-title
                         "最近" (and results #'etaf-telega-search-clear-recent) "清除"))
                  (or rows (list (etaf-telega--muted-line "打开的搜索结果会列在这里"))))))
           (or rows (list (etaf-telega--muted-line
                           (format "没有找到“%s”" query))))))))))))

(etaf-define-component etaf-telega-chat-list (&key model width columns compact has-chat)
  "Render MODEL's list pane: header, filter/folder tabs and conversations."
  :bindings ((selected (etaf-selector (plist-get model :cursor))))
  :render
  (let* ((sort-key (etaf-telega-model-sort model))
         (sort-inv (etaf-telega-model-sort-invert model))
         (folders (etaf-telega-model-folders model))
         (actions (etaf-value (plist-get model :actions))))
    (etaf-node
     'flex (etaf-telega--pane-style 'telega-list-pane width
                                    (etaf-telega--list-keys compact has-chat))
     (list
      (etaf-view (etaf-telega-list-bar :model model))
      (if (etaf-value (plist-get model :searching))
          (etaf-view (etaf-telega-search-results :model model :selected selected
                                                 :columns columns))
        (etaf-node
         'flex (list :flex-direction 'column :width 'stretch :flex-grow 1
                     :flex-basis '(lh 0) :min-height '(lh 0))
         (delq
          nil
          (list
           (etaf-node
            'flex (list :flex-shrink 0 :flex-direction 'row :width 'stretch
                        :padding-inline '(ch 1)
                        :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
            (list (etaf-view
                   (etaf-tabs :items (etaf-telega--filter-items
                                      (etaf-value (plist-get model :chats))
                                      folders)
                              :active (etaf-value (plist-get model :filter))
                              :on-change #'etaf-telega-select-filter))))
           (when (or (not (eq sort-key 'default)) sort-inv)
             (etaf-node
              'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                          :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                          :background-color (etaf-telega-color :surface-2)
                          :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
              (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                               (list (format "排序：%s%s"
                                             (or (alist-get sort-key etaf-telega--sort-choices)
                                                 sort-key)
                                             (if sort-inv "（倒序）" ""))))
                    (etaf-telega--spacer)
                    (etaf-node 'box (list :color (etaf-telega-color :accent)
                                          :pointer 'hand :role 'button :tab-index 0
                                          :aria-label "恢复默认排序"
                                          :on-press (lambda () (etaf-telega-sort 'default nil)))
                               (list "重置")))))
           (let ((chats (etaf-telega--list-chats model))
                 (cursor-ref (plist-get model :cursor))
                 (has-any (etaf-value (plist-get model :chats))))
             (etaf-node
              'flex (list :flex-direction 'column :width 'stretch :flex-grow 1
                          :flex-basis '(lh 0) :min-height '(lh 0)
                          :on-direction #'etaf-telega--list-direction)
              (list
               (etaf-view
                (etaf-virtual-list
                 :ref 'telega-list
                 :items chats
                 :item-key (lambda (chat) (plist-get chat :id))
                 :estimate-height 4
                 :height 'stretch
                 :width 'stretch
                 :overscan 6
                 :selected-key cursor-ref
                 :focus-group 'vertical
                 :label "会话列表"
                 :empty-view (etaf-telega--muted-line
                              (if has-any
                                  "这个分组没有对话"
                                "正在载入对话…"))
                 :render-item (lambda (chat _idx _sel)
                                (let ((act (cdr (assoc (plist-get chat :id) actions))))
                                  (etaf-view
                                   (etaf-telega-chat-row
                                    :chat chat
                                    :selected selected
                                    :action act
                                    :max-actions (etaf-telega--strip-capacity columns))))))))))))))))))

;;;; Chat

(defun etaf-telega--day-label (date)
  "Return DATE (YYYY-MM-DD) as a day separator label."
  (cond ((null date) nil)
        ((equal date (format-time-string "%Y-%m-%d")) "今天")
        ((equal date (format-time-string "%Y-%m-%d"
                                         (time-subtract nil (* 24 3600))))
         "昨天")
        (t date)))

(defun etaf-telega--media-grid (media kind)
  "Return (COLUMNS . ROWS) showing MEDIA of KIND at its aspect ratio.
Photos and videos fit 432x432 pixels and stickers 160x160, measured in the
canvas's character cells so the grid keeps the source's shape."
  (let* ((cell (etaf-telega--cell))
         (cw (car cell))
         (lh (cdr cell))
         (width (max 1 (or (plist-get media :width) 4)))
         (height (max 1 (or (plist-get media :height) 3)))
         (limit (if (eq kind 'sticker) '(160 . 160) '(432 . 432)))
         (scale (min (/ (float (car limit)) width)
                     (/ (float (cdr limit)) height))))
    (cons (max 2 (round (/ (* width scale) cw)))
          (max 1 (round (/ (* height scale) lh))))))

(defun etaf-telega--media-columns (message)
  "Return the width in columns of MESSAGE's thumbnail, or nil without one."
  (when-let* ((media (plist-get message :media))
              ((plist-get media :src))
              ((display-images-p)))
    (car (etaf-telega--media-grid media (plist-get message :kind)))))

(defun etaf-telega--media-view (message &optional inset)
  "Return the clickable thumbnail View of MESSAGE, or nil without one.
INSET is the image's (TOP . BOTTOM) pixel gap from adjacent text."
  (when-let* ((media (plist-get message :media))
              (src (plist-get media :src))
              ((display-images-p)))
    (let ((grid (etaf-telega--media-grid media (plist-get message :kind)))
          (id (plist-get message :id)))
      (etaf-node 'box (list :overflow 'hidden :flex-shrink 0
                            :pointer 'hand :help-echo "预览 (RET)" :role 'button :tab-index 0
                            :on-press (lambda () (etaf-telega-open-media id)))
                 (list (etaf-node 'image
                                  (list :src src :columns (car grid)
                                        :rows (cdr grid) :inset inset)
                                  nil))))))

(defun etaf-telega--media-duration (message)
  "Return the play prompt shown under MESSAGE's video thumbnail, or nil."
  (when (and (memq (plist-get message :kind) '(video animation))
             (etaf-telega--media-columns message))
    (etaf-node 'flex (list :flex-direction 'row :column-gap '(ch 1)
                           :color (etaf-telega-color :accent))
               (list (etaf-ui-icon 'play :color (etaf-telega-color :accent))
                     (etaf-node 'text nil
                                (list (etaf-telega--duration-label
                                       (plist-get message :duration))))))))

(defun etaf-telega--duration-label (seconds)
  "Return SECONDS as a playing time such as 1:05, or a play prompt."
  (if (and (numberp seconds) (> seconds 0))
      (format "%d:%02d" (/ seconds 60) (% seconds 60))
    "播放"))

(defconst etaf-telega-reaction-choices
  '(("👍" . "👍") ("❤" . "❤️") ("🔥" . "🔥") ("😂" . "😂") ("😮" . "😮")
    ("😢" . "😢") ("🎉" . "🎉") ("👏" . "👏") ("🙏" . "🙏") ("👌" . "👌")
    ("🤔" . "🤔") ("💯" . "💯"))
  "Reactions offered by a message's add-reaction chip, as (KEY . LABEL).")

(defun etaf-telega--message-quote (reply &optional jump)
  "Return the quote of REPLY: its sender over one line behind a colored bar.
JUMP, when non-nil, runs when the quote is activated."
  (let ((color (etaf-telega-sender-color (plist-get reply :sender))))
    (etaf-node 'flex (append
                      (list :flex-direction 'column :min-width '(ch 0)
                            :align-self 'stretch :padding-inline '(ch 1)
                            :border-left (list '(px 3) 'solid color))
                      (when jump
                        (list :role 'button :tab-index 0
                              :help-echo "跳到被引消息"
                              :aria-label "跳到被引消息"
                              :hover-style
                              (list :background-color (etaf-telega-color :surface-2))
                              :on-press jump)))
               (list (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                                (list (etaf-node 'text (list :font-weight 'bold :color color)
                                                 (list (etaf-telega--plain-text
                                                        (or (plist-get reply :sender) "?"))))))
                     (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                                (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                 (list (etaf-telega--reply-text reply)))))))))

(defun etaf-telega--message-meta (message)
  "Return MESSAGE's muted meta: signature, views, pinned, edited, time and tick."
  (let* ((views (plist-get message :views))
         (sig (plist-get message :signature))
         (muted (etaf-telega-color :muted))
         (tick (cond
                ((not (plist-get message :outgoing)) "")
                ((plist-get message :sending) " ⏳")
                ((plist-get message :read) " ✓✓")
                (t " ✓"))))
    (etaf-node
     'flex (list :flex-direction 'row :flex-shrink 0 :column-gap '(ch 1)
                 :color muted)
     (delq nil
           (list (when (and (stringp sig) (not (string-empty-p sig)))
                   (etaf-node 'text nil (list (etaf-telega--plain-text sig))))
                 (when views (etaf-ui-icon 'eye :color muted))
                 (when views
                   (etaf-node 'text nil (list (etaf-telega--count-label views))))
                 (etaf-node 'text nil
                            (list (concat (if (plist-get message :pinned) "置顶 " "")
                                          (if (plist-get message :edited) "已编辑 " "")
                                          (or (plist-get message :time) "")
                                          tick))))))))

(defun etaf-telega--message-body (message reactions &optional revealed-p)
  "Return MESSAGE's text and meta rows, with the REACTIONS View or nil."
  (let* ((text-view (etaf-telega--rich-text-view message revealed-p))
         (row (lambda (lead)
                (etaf-node 'flex (list :flex-direction 'row :align-items 'flex-end
                                       :justify-content 'flex-end :flex-wrap 'wrap
                                       :column-gap '(ch 2) :width 'stretch)
                           (delq nil (list lead (etaf-telega--message-meta message)))))))
    (if reactions
        (delq nil (list text-view
                        (funcall row (etaf-node 'box (list :flex-grow 1 :flex-shrink 1
                                                           :min-width '(ch 0))
                                                (list reactions)))))
      (list (funcall row text-view)))))

(defun etaf-telega--message-parts (message head bubble &optional revealed-p translation in-thread)
  "Return the content Views of MESSAGE; HEAD adds the sender name.
REVEALED-P controls spoiler visibility, TRANSLATION carries any inline
translated entry, and IN-THREAD hides duplicate comment chips."
  (let* ((sender (or (plist-get message :sender) "?"))
         (reply (plist-get message :reply))
         (reactions (plist-get message :reactions))
         (id (plist-get message :id))
         (pad (lambda (view)
                (if bubble
                    (etaf-node 'flex (list :flex-direction 'column :width 'stretch
                                           :min-width '(ch 0) :padding-inline '(ch 2))
                               (list view))
                  view))))
    (append
     (when head
       (list (funcall
              pad (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                             (list (etaf-node 'text
                                              (list :font-weight 'bold
                                                    :color (if (plist-get message :outgoing)
                                                               (etaf-telega-color :accent)
                                                             (etaf-telega-sender-color sender)))
                                              (list (etaf-telega--plain-text sender))))))))
     (when-let* ((fwd (etaf-telega--forward-header message)))
       (list (funcall pad fwd)))
     (when reply
       (list (funcall pad
                      (etaf-telega--message-quote
                       reply
                       (lambda () (etaf-telega-show-message (plist-get reply :id)))))))
     (delq nil (list (etaf-telega--media-view
                      message (cons (if (or head reply) 6 0) 6))))
     (mapcar pad (delq nil (list (etaf-telega--media-duration message))))
     (mapcar pad (etaf-telega--special-content-view message))
     (when-let* ((poll-view (etaf-telega--poll-view message)))
       (list (funcall pad poll-view)))
     (mapcar (lambda (line)
               (funcall pad (etaf-node 'text (list :color (etaf-telega-color :accent))
                                       (list line))))
             (etaf-telega--message-extras message))
     (mapcar pad
             (etaf-telega--message-body
              message
              (when reactions
                (etaf-view
                 (etaf-reactions
                  :items reactions
                  :choices etaf-telega-reaction-choices
                  :add-label "添加表情"
                  :on-toggle (lambda (key) (etaf-telega-react id key)))))
              revealed-p))
     (when-let* ((trans-view (etaf-telega--translation-view id translation)))
       (list (funcall pad trans-view)))
     (when-let* ((kbd-view (etaf-telega--inline-keyboard-view message)))
       (list (funcall pad kbd-view)))
     (when-let* ((thread-chip (etaf-telega--thread-chip message in-thread)))
       (list (funcall pad thread-chip))))))

(defun etaf-telega--message-gutter (message head)
  "Return the four-cell gutter of MESSAGE: the avatar when HEAD, else blank."
  (let ((sender (or (plist-get message :sender) "?")))
    (if head
        (etaf-node 'etaf-avatar
                   (list :name sender :initials (etaf-telega--initial sender)
                         :src (plist-get message :avatar)
                         :size '(ch 4) :lines 2
                         :background (etaf-telega-sender-color sender))
                   nil)
      (etaf-node 'box (list :width '(ch 4) :flex-shrink 0) (list "")))))

(defconst etaf-telega--bubble-inner-padding '(lh 0.875)
  "Bubble block padding between messages of one sender group.")

(defconst etaf-telega--bubble-group-padding '(lh 0.625)
  "Bubble block padding at a sender group's edge, spacing groups apart.")

(defun etaf-telega--message-item-actions (message &optional max-items)
  "Return Layer 3 `:item-actions' entries for MESSAGE bounded by MAX-ITEMS."
  (let ((outgoing (plist-get message :outgoing))
        (has-thread (> (or (plist-get message :reply-count) 0) 0))
        (is-actionable (or (plist-get message :poll)
                           (memq (plist-get message :kind)
                                 '(photo video video-note animation sticker voice audio file)))))
    (seq-take
     (delq nil
           (list (list "回复" #'etaf-telega-reply)
                 (when outgoing (list "编辑" #'etaf-telega-edit))
                 (when is-actionable (list "打开" #'etaf-telega-activate))
                 (list "复制" #'etaf-telega-copy-message)
                 (list "转发" (lambda () (call-interactively #'etaf-telega-forward)))
                 (list "翻译" #'etaf-telega-translate-message)
                 (list "表情" (lambda () (call-interactively #'etaf-telega-react)))
                 (if has-thread
                     (list "评论" #'etaf-telega-open-thread)
                   (list "标记" #'etaf-telega-toggle-mark))
                 (list "删除" (lambda () (call-interactively #'etaf-telega-delete-message)))))
     (or max-items 5))))

(etaf-define-component etaf-telega-message-row
    (&key message head tail gap separator unread-sep selected marked
          revealed translation in-thread bubble posts max-actions)
  "Render MESSAGE as compact lines, a Telegram bubble, or a service pill."
  :render
  (let* ((id (plist-get message :id))
         (msg-ref (etaf-telega--ref 'message id)))
    (if (eq (plist-get message :kind) 'service)
        (etaf-telega--service-message-view msg-ref message separator)
      (let* ((outgoing (plist-get message :outgoing))
             (is-sel (funcall selected id))
             (rule (cond (marked (etaf-telega-color :ok))
                         (is-sel (etaf-telega-color :accent))
                         (t (etaf-telega-color :canvas))))
             (parts (etaf-telega--message-parts
                     message head bubble revealed translation in-thread))
             (media (and bubble (etaf-telega--media-columns message))))
        (etaf-node
         'flex (list :ref msg-ref
                     ;; Reading commands focus rows without adding Tab stops.
                     :tab-index -1
                     :number-item t
                     :item-actions (etaf-telega--message-item-actions message max-actions)
                     :flex-direction 'column :width 'stretch
                     :padding-top (if (or separator unread-sep (and gap (not bubble)))
                                      '(lh 1) '(lh 0))
                     :background-color (etaf-telega-color :chat-bg))
         (delq
          nil
          (list
           (when separator
             (etaf-node 'flex (list :flex-direction 'row :justify-content 'center
                                    :width 'stretch :padding-bottom '(lh 1))
                        (list (etaf-node 'box (list :padding-inline '(ch 2)
                                                    :background-color (etaf-telega-color :surface-2)
                                                    :color (etaf-telega-color :muted))
                                         (list separator)))))
           (when unread-sep
             (etaf-node 'flex (list :flex-direction 'row :justify-content 'center
                                    :width 'stretch :padding-bottom '(lh 1))
                        (list (etaf-node 'box (list :padding-inline '(ch 2)
                                                    :color (etaf-telega-color :accent)
                                                    :background-color (etaf-telega-color :surface-2))
                                         (list "── 以下为未读消息 ──")))))
           (if bubble
               (etaf-node
                'flex (list :flex-direction 'row :align-items 'flex-start :width 'stretch
                            :padding-inline '(ch 2) :column-gap '(ch 1)
                            :border-left (list '(px 2) 'solid rule))
                (delq nil
                      (list (etaf-node 'etaf-number-gutter (list :ref msg-ref :width 2) nil)
                            (when marked
                              (etaf-node 'text (list :color (etaf-telega-color :ok)
                                                     :font-weight 'bold)
                                         (list "✓")))
                            (unless posts (etaf-telega--message-gutter message head))
                            (etaf-node 'flex
                                       (append
                                        (list :flex-direction 'column :flex-shrink 1
                                              :min-width '(ch 0)
                                              :padding-top (if head
                                                               etaf-telega--bubble-group-padding
                                                             etaf-telega--bubble-inner-padding)
                                              :padding-bottom (if tail
                                                                  etaf-telega--bubble-group-padding
                                                                etaf-telega--bubble-inner-padding)
                                              :border-radius '(px 12)
                                              :background-color
                                              (etaf-telega-color (if outgoing :bubble-out :bubble-in)))
                                        (if media
                                            (list :width (list 'ch media))
                                          (list :max-width '(ch 72))))
                                       parts))))
             (etaf-node
              'flex (list :flex-direction 'row :align-items 'flex-start :width 'stretch
                          :padding-inline '(ch 1) :column-gap '(ch 1))
              (delq nil
                    (list (etaf-node 'etaf-number-gutter (list :ref msg-ref :width 2) nil)
                          (when marked
                            (etaf-node 'text (list :color (etaf-telega-color :ok)
                                                   :font-weight 'bold)
                                       (list "✓")))
                          (etaf-telega--message-gutter message head)
                          (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                                 :flex-basis '(ch 0) :min-width '(ch 0)
                                                 :padding-left '(ch 1)
                                                 :border-left (list '(px 2) 'solid rule))
                                     parts)))))
           (etaf-node 'etaf-action-strip (list :ref msg-ref) nil))))))))

(defun etaf-telega--message-rows
    (messages selected posts bubble &optional model in-thread max-actions)
  "Return keyed row Views for MESSAGES with SELECTED as their selector."
  (let* ((chat (and model (etaf-value (plist-get model :chat))))
         (last-read (or (and chat (plist-get chat :last-read)) 0))
         (unread-id (and (> last-read 0)
                         (not in-thread)
                         (let ((first (cl-find-if
                                       (lambda (m)
                                         (and (not (plist-get m :outgoing))
                                              (not (eq (plist-get m :kind) 'service))
                                              (numberp (plist-get m :id))
                                              (> (plist-get m :id) last-read)))
                                       messages)))
                           (and first (plist-get first :id)))))
         (marks (and model (etaf-telega-model-marks model)))
         (revealed-ids (and model (etaf-value (plist-get model :revealed-spoilers))))
         (translations (and model (etaf-value (plist-get model :translations))))
         entries last-date last-sender)
    (dolist (message messages)
      (let* ((date (plist-get message :date))
             (separator (and date (not (equal date last-date))
                             (etaf-telega--day-label date)))
             (sender (plist-get message :sender))
             (is-service (eq (plist-get message :kind) 'service))
             (head (or posts is-service separator (not (equal sender last-sender)))))
        (setq last-date (or date last-date)
              last-sender (if is-service nil sender))
        (push (list message separator (and head t)) entries)))
    (let (rows (next-head t))
      (dolist (entry entries)
        (pcase-let ((`(,message ,separator ,head) entry))
          (let ((mid (plist-get message :id)))
            (push (etaf-view (etaf-telega-message-row
                              :key mid :message message
                              :head head :tail next-head :gap head
                              :separator separator
                              :unread-sep (and unread-id (equal mid unread-id))
                              :selected selected
                              :marked (and (member mid marks) t)
                              :revealed (and (member mid revealed-ids) t)
                              :translation (cdr (assoc mid translations))
                              :in-thread in-thread
                              :bubble bubble :posts posts
                              :max-actions max-actions))
                  rows))
          (setq next-head head)))
      rows)))

(defun etaf-telega--search-messages (messages query)
  "Return MESSAGES whose text or sender contains QUERY; all when it is blank."
  (let ((needle (downcase (string-trim (or query "")))))
    (if (string-empty-p needle)
        messages
      (cl-remove-if-not
       (lambda (message)
         (or (string-search needle (downcase (etaf-telega--plain-text
                                              (or (plist-get message :text) ""))))
             (string-search needle (downcase (etaf-telega--plain-text
                                              (or (plist-get message :sender) ""))))))
       messages))))

(defun etaf-telega--match-chat-filter-p (message filter)
  "Return non-nil when MESSAGE matches in-chat media FILTER."
  (let ((kind (plist-get message :kind)))
    (pcase filter
      ('all t)
      ('photo (eq kind 'photo))
      ('video (memq kind '(video video-note)))
      ('file (eq kind 'file))
      ('link (or (plist-get message :link)
                 (string-match-p "https?://" (or (plist-get message :text) ""))))
      ('voice (eq kind 'voice))
      ('audio (eq kind 'audio))
      ('pinned (plist-get message :pinned))
      (_ t))))

(defun etaf-telega--chat-search-results (model)
  "Return MODEL's visible message-search results, oldest first.
Respects both the search query and active media filter."
  (let* ((query (or (etaf-value (plist-get model :chat-search)) ""))
         (filter (etaf-telega-model-chat-filter model))
         (local (cl-remove-if-not
                 (lambda (m) (etaf-telega--match-chat-filter-p m filter))
                 (etaf-telega--search-messages
                  (etaf-value (plist-get model :messages)) query)))
         (found (etaf-value (plist-get model :chat-search-results))))
    (sort (etaf-telega--merge-messages local found)
          (lambda (left right)
            (< (or (plist-get left :id) 0) (or (plist-get right :id) 0))))))

(defun etaf-telega--composer-attach ()
  "Return the composer's attach control: a paperclip menu of send kinds."
  (etaf-node 'box
             (list :flex-shrink 0 :padding-inline '(ch 0.5)
                   :color (etaf-telega-color :muted))
             (list (etaf-node 'etaf-dropdown-menu
                              (list :icon 'paperclip
                                    :label "发送图片或文件"
                                    :width '(ch 26)
                                    :placement 'top-start
                                    :items '((:key photo :label "图片" :icon image)
                                             (:key video :label "视频" :icon video)
                                             (:key voice :label "语音" :icon mic)
                                             (:key document :label "文件" :icon file)
                                             (:key clipboard :label "剪贴板图片 (C-c C-v)" :icon image)
                                             (:key poll :label "发起投票" :icon check))
                                    :on-select #'etaf-telega-attach-as)
                              nil))))

(defun etaf-telega--pinned-banner (model)
  "Return the clickable pinned message banner for MODEL's open chat, or nil."
  (let ((pinned (etaf-telega-model-pinned-messages model)))
    (when pinned
      (let* ((total (length pinned))
             (idx (mod (etaf-telega-model-pinned-index model) total))
             (msg (nth idx pinned))
             (snippet (etaf-telega--one-line
                       (or (plist-get msg :text)
                           (etaf-telega--media-label (plist-get msg :kind))
                           "置顶消息")
                       56))
             (tag (if (> total 1)
                      (format "置顶 %d/%d" (1+ idx) total)
                    "置顶消息")))
        (etaf-node
         'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                     :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                     :background-color (etaf-telega-color :surface)
                     :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
         (list (etaf-node 'text (list :color (etaf-telega-color :accent) :font-weight 'bold)
                          (list tag))
               (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                     :overflow 'hidden :wrap-mode 'none
                                     :pointer 'hand :role 'button :tab-index 0
                                     :aria-label (format "跳到%s：%s" tag snippet)
                                     :help-echo "点击或按 C-c g p 跳到置顶消息"
                                     :hover-style (list :background-color
                                                        (etaf-telega-color :surface-2))
                                     :on-press #'etaf-telega-cycle-pinned)
                          (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                                           (list snippet))))))))))

(defun etaf-telega--topics-bar (model)
  "Return forum topics chip strip for MODEL's open forum chat, or nil."
  (let ((topics (etaf-telega-model-topics model))
        (active (etaf-telega-model-topic model)))
    (when topics
      (let ((active-id (and active (plist-get active :id))))
        (etaf-node
         'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                     :flex-wrap 'wrap :width 'stretch
                     :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                     :background-color (etaf-telega-color :surface)
                     :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
         (cons
          (let ((sel (null active-id)))
            (etaf-node 'box (list :padding-inline '(ch 1)
                                  :color (if sel "#FFFFFF" (etaf-telega-color :muted))
                                  :background-color (if sel (etaf-telega-color :accent)
                                                      (etaf-telega-color :surface-2))
                                  :pointer (unless sel 'hand)
                                  :role 'button :tab-index 0
                                  :aria-label "全部话题" :aria-selected (and sel t)
                                  :hover-style (unless sel
                                                 (list :background-color
                                                       (etaf-telega-color :selected)))
                                  :on-press (lambda () (etaf-telega-select-topic nil)))
                       (list "全部话题")))
          (mapcar
           (lambda (tp)
             (let* ((tid (plist-get tp :id))
                    (sel (equal tid active-id))
                    (unread (or (plist-get tp :unread) 0))
                    (label (format "%s%s"
                                   (etaf-telega--plain-text (or (plist-get tp :title) "?"))
                                   (if (> unread 0) (format " (%d)" unread) ""))))
               (etaf-node 'box (list :padding-inline '(ch 1)
                                     :color (if sel "#FFFFFF" (etaf-telega-color :ink))
                                     :background-color (if sel (etaf-telega-color :accent)
                                                         (etaf-telega-color :surface-2))
                                     :pointer (unless sel 'hand)
                                     :role 'button :tab-index 0
                                     :aria-label label :aria-selected (and sel t)
                                     :hover-style (unless sel
                                                    (list :background-color
                                                          (etaf-telega-color :selected)))
                                     :on-press (lambda () (etaf-telega-select-topic tid)))
                          (list label))))
           (seq-take topics 12))))))))

(defun etaf-telega--mode-banner (model)
  "Return subview banner when viewing a comment thread or scheduled messages."
  (let ((thread (etaf-telega-model-thread model))
        (scheduled (etaf-telega-model-scheduled model)))
    (cond
     (thread
      (let ((root (plist-get thread :root)))
        (etaf-node
         'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                     :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                     :background-color (etaf-telega-color :surface-2)
                     :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
         (list (etaf-node 'box (list :color (etaf-telega-color :accent)
                                     :pointer 'hand :role 'button :tab-index 0
                                     :aria-label "退出评论串"
                                     :on-press #'etaf-telega-close-thread)
                          (list "← 返回消息"))
               (etaf-node 'text (list :color (etaf-telega-color :ink) :font-weight 'bold)
                          (list (format "评论串：%s（%d 条回复）"
                                        (etaf-telega--one-line
                                         (or (plist-get root :text) "消息") 36)
                                        (length (plist-get thread :messages)))))))))
     (scheduled
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                   :background-color (etaf-telega-color :surface-2)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-node 'box (list :color (etaf-telega-color :accent)
                                   :pointer 'hand :role 'button :tab-index 0
                                   :aria-label "退出定时消息"
                                   :on-press #'etaf-telega-toggle-scheduled)
                        (list "← 返回消息"))
             (etaf-node 'text (list :color (etaf-telega-color :ink) :font-weight 'bold)
                        (list (format "定时消息（%d 条）"
                                      (length (plist-get scheduled :messages)))))))))))

(defun etaf-telega--chat-filter-bar (model)
  "Return media filter chip bar while in-chat search is open, or nil."
  (when (etaf-value (plist-get model :chat-search))
    (let ((active (etaf-telega-model-chat-filter model)))
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :flex-wrap 'wrap :width 'stretch
                   :padding '((lh 0) (ch 2)) :column-gap '(ch 1)
                   :background-color (etaf-telega-color :surface)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (mapcar
        (lambda (entry)
          (let* ((k (car entry))
                 (lbl (cdr entry))
                 (sel (eq k active)))
            (etaf-node 'box (list :padding-inline '(ch 1)
                                  :color (if sel "#FFFFFF" (etaf-telega-color :muted))
                                  :background-color (if sel (etaf-telega-color :accent)
                                                      (etaf-telega-color :surface-2))
                                  :pointer (unless sel 'hand)
                                  :role 'button :tab-index 0
                                  :aria-label lbl :aria-selected (and sel t)
                                  :hover-style (unless sel
                                                 (list :background-color
                                                       (etaf-telega-color :selected)))
                                  :on-press (lambda () (etaf-telega-chat-filter k)))
                       (list lbl))))
        etaf-telega--chat-filter-choices)))))

(defun etaf-telega--marks-bar (model)
  "Return multi-select action toolbar when MODEL has marked messages, or nil."
  (let ((marks (etaf-telega-model-marks model)))
    (when marks
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :width 'stretch :padding-bottom '(lh 1) :column-gap '(ch 1))
       (list (etaf-node 'text (list :color (etaf-telega-color :ok) :font-weight 'bold)
                        (list (format "已选 %d 条" (length marks))))
             (etaf-telega--send-chip "转发 (f)"
                                     (lambda () (call-interactively #'etaf-telega-forward)))
             (etaf-telega--send-chip "删除 (d)"
                                     (lambda () (call-interactively #'etaf-telega-delete-message)))
             (etaf-telega--send-chip "复制 (c)" #'etaf-telega-copy-message)
             (etaf-telega--spacer)
             (etaf-telega--send-chip "清除 (U)" #'etaf-telega-clear-marks))))))

(etaf-define-component etaf-telega-chat-screen (&key model layout details columns)
  "Render MODEL's chat pane: header, banners, scrolling history and composer."
  :bindings ((selected (etaf-selector (plist-get model :selected))))
  :render
  (let* ((chat (etaf-value (plist-get model :chat)))
         (can-post (etaf-telega--can-post-p chat))
         (thread (etaf-telega-model-thread model))
         (scheduled (etaf-telega-model-scheduled model))
         (query (etaf-value (plist-get model :chat-search)))
         (loaded (etaf-value (plist-get model :messages)))
         (active-msgs (cond (query (etaf-telega--chat-search-results model))
                            (thread (etaf-telega--active-messages model))
                            (scheduled (plist-get scheduled :messages))
                            (t loaded)))
         (max-actions (etaf-telega--strip-capacity columns))
         (input-region (if can-post
                           '(:id telega-input :label "输入框" :key ?b :direct t
                             :auto-edit t :enter telega-composer
                             :neighbors (:up telega-chat))
                         '(:id telega-input :label "输入框" :key ?b :direct t
                           :neighbors (:up telega-chat)))))
    (etaf-node
     'flex (etaf-telega--pane-style 'telega-chat-pane nil
                                    (etaf-telega--chat-keys details (eq layout 'compact)))
     (delq
      nil
      (list
       (etaf-view (etaf-telega-chat-bar :model model :back (eq layout 'compact)))
       (etaf-telega--chat-filter-bar model)
       (etaf-telega--mode-banner model)
       (unless (or query thread scheduled) (etaf-telega--pinned-banner model))
       (unless (or query thread scheduled) (etaf-telega--topics-bar model))
       (etaf-node
        'box (etaf-telega--scroll-body
              'telega-history
              :scroll-anchor 'end
              :on-direction #'etaf-telega--history-direction
              :region '(:id telega-chat :label "消息区" :key ?t :direct t
                        :number-mode select-actions
                        :neighbors (:left telega-list :right telega-details
                                    :down telega-input))
              :background-color (etaf-telega-color :chat-bg)
              :on-scroll #'etaf-telega--history-scrolled)
        (list
         (etaf-view
          (flex :flex-direction 'column :width 'stretch :padding-bottom '(lh 1)
                :background-color (etaf-telega-color :chat-bg)
            (expr
             (if active-msgs
                 (etaf-telega--message-rows
                  active-msgs selected
                  (eq (plist-get chat :kind) 'channel)
                  (not (eq layout 'compact))
                  model
                  (and thread t)
                  max-actions)
               (list (etaf-telega--muted-line
                      (cond (scheduled "当前没有定时消息")
                            (thread "暂无评论回复")
                            (loaded
                             (format "没有匹配“%s”的消息" (string-trim (or query ""))))
                            (t "正在载入消息…"))))))))))
       (etaf-view
        (flex :flex-shrink 0 :flex-direction 'column :width 'stretch
              :region input-region
              :padding '((lh 1) (ch 2))
              :background-color (etaf-telega-color :surface)
              :border-top (list '(px 1) 'solid (etaf-telega-color :border))
          (expr (etaf-telega--marks-bar model))
          (expr (when can-post (etaf-telega--reply-keyboard-strip loaded)))
          (expr (when-let* ((label (etaf-telega--compose-label
                                    (etaf-value (plist-get model :compose)))))
                  (etaf-view
                   (flex :flex-direction 'row :column-gap '(ch 1) :width 'stretch
                     (text :color (etaf-telega-color :accent) "▎")
                     (text :color (etaf-telega-color :accent) (expr label))
                     (expr (etaf-telega--spacer))
                     (text :color (etaf-telega-color :muted) "C-c C-k 取消")))))
          (expr (etaf-telega--popover-panel model))
          (expr (etaf-telega--upload-strip model))
          (expr (etaf-telega--send-options-strip model))
          (expr (if can-post
                    (etaf-view
                     (flex :flex-direction 'row :align-items 'center :width 'stretch
                           :column-gap '(ch 1)
                       (etaf-region-badge :region-id 'telega-input :shortcut "b")
                       (expr (etaf-telega--composer-attach))
                       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                         (etaf-text-input
                          :ref 'telega-composer :value (plist-get model :draft)
                          :label "消息" :hide-label t :rows 1 :width 'stretch :variant 'plain
                          :placeholder (if thread
                                           "回复评论串… (RET 发送)"
                                         "写消息… (i 输入 · RET 发送 · S-RET 换行)")
                          :submit-on-return t
                          :keys etaf-telega--composer-keys
                          :on-change #'etaf-telega--compose-changed
                          :on-submit #'etaf-telega-send
                          :on-cancel #'etaf-telega--keep-draft))
                       (etaf-ui-icon :name 'send :color (etaf-telega-color :accent)
                                     :help-echo "发送 (RET)"
                                     :on-press (lambda ()
                                                 (etaf-telega-send
                                                  (etaf-value (plist-get model :draft)))))))
                  (etaf-view
                   (flex :flex-direction 'row :align-items 'center
                         :justify-content 'center :width 'stretch
                         :padding-top '(lh 0.5)
                     (text :color (etaf-telega-color :muted)
                           (expr (etaf-telega--no-post-text chat))))))))))))))

(defun etaf-telega--empty-chat-pane ()
  "Return the chat pane shown beside the list before a chat is opened."
  (etaf-node 'flex (append (etaf-telega--pane-style 'telega-chat-pane)
                           (list :justify-content 'center :align-items 'center
                                 :background-color (etaf-telega-color :chat-bg)))
             (list (etaf-node 'flex (list :flex-direction 'column
                                          :align-items 'center
                                          :row-gap '(lh 1))
                              (list (etaf-node 'box
                                               (list :padding-inline '(ch 2)
                                                     :background-color
                                                     (etaf-telega-color :surface-2)
                                                     :color (etaf-telega-color :muted))
                                               (list "选择一个对话开始聊天"))
                                    (etaf-node 'box (list :color (etaf-telega-color :muted))
                                               (list "按 ? 查看全部键盘快捷键 · w 切会话 · 1~9 直达")))))))

(defun etaf-telega--bar-help ()
  "Return the app bar button that opens read-only help for the current pane."
  (etaf-telega--bar-button 'info "键盘快捷键 (?)" #'etaf-telega--show-help))

(defun etaf-telega--details-section (title children)
  "Return a details section headed by muted TITLE over CHILDREN."
  (etaf-node 'flex (list :flex-direction 'column :width 'stretch
                         :padding-top '(lh 1))
             (cons (etaf-node 'text (list :font-weight 'bold
                                          :color (etaf-telega-color :muted))
                              (list title))
                   children)))

(defun etaf-telega--details-action-row (key label status action)
  "Return a numbered clickable action row for the details pane."
  (let ((ref (etaf-telega--ref 'detail-act key)))
    (etaf-node
     'flex (list :ref ref :number-item t
                 :flex-direction 'row :align-items 'center :width 'stretch
                 :padding '((lh 0) (ch 1)) :column-gap '(ch 1)
                 :pointer 'hand :role 'button :tab-index 0
                 :aria-label label
                 :hover-style (list :background-color (etaf-telega-color :surface-2))
                 :on-press action)
     (delq nil
           (list (etaf-node 'etaf-number-gutter (list :ref ref :width 2) nil)
                 (etaf-node 'text (list :color (etaf-telega-color :ink)) (list label))
                 (etaf-telega--spacer)
                 (when status
                   (etaf-node 'text (list :color (etaf-telega-color :muted))
                              (list status))))))))

(defun etaf-telega--details-media (messages)
  "Return numbered thumbnail or media list rows for MESSAGES."
  (let* ((cell (etaf-telega--cell))
         (cw (car cell))
         (lh (cdr cell))
         (columns 10)
         (rows (max 2 (round (/ (* columns cw) (float lh)))))
         (items (seq-take (nreverse (seq-filter
                                     (lambda (message)
                                       (or (plist-get (plist-get message :media) :src)
                                           (memq (plist-get message :kind) '(photo video video-note))))
                                     messages))
                          9))
         lines)
    (while items
      (push (etaf-node
             'flex (list :flex-direction 'row :column-gap '(ch 1) :padding-top '(lh 0))
             (mapcar (lambda (message)
                       (let* ((id (plist-get message :id))
                              (ref (etaf-telega--ref 'detail-media id))
                              (src (plist-get (plist-get message :media) :src)))
                         (etaf-node 'flex (list :ref ref :number-item t
                                                :flex-direction 'row :align-items 'center
                                                :overflow 'hidden :pointer 'hand
                                                :role 'button :tab-index 0 :help-echo "预览"
                                                :aria-label "预览媒体"
                                                :on-press (lambda () (etaf-telega-open-media id)))
                                    (list (etaf-node 'etaf-number-gutter
                                                     (list :ref ref :width 2) nil)
                                          (if src
                                              (etaf-node 'image
                                                         (list :src src
                                                               :columns columns :rows rows)
                                                         nil)
                                            (etaf-node 'text (list :color (etaf-telega-color :accent))
                                                       (list (etaf-telega--media-label
                                                              (plist-get message :kind)))))))))
                     (seq-take items 3)))
            lines)
      (setq items (nthcdr 3 items)))
    (nreverse lines)))

(defun etaf-telega--details-files (messages)
  "Return numbered file rows from MESSAGES."
  (mapcar (lambda (message)
            (let* ((id (plist-get message :id))
                   (file (plist-get message :file))
                   (name (or (and file (plist-get file :name)) "文件"))
                   (size (etaf-telega--format-size (and file (plist-get file :size)))))
              (etaf-telega--details-action-row
               (format "file-%s" id)
               (etaf-telega--one-line name 28)
               size
               (lambda () (etaf-telega-open-media id)))))
          (seq-take (nreverse (seq-filter (lambda (m) (eq (plist-get m :kind) 'file))
                                          messages))
                    9)))

(defun etaf-telega--details-links (messages)
  "Return numbered rows of the newest web pages shared among MESSAGES."
  (mapcar (lambda (message)
            (let* ((link (plist-get message :link))
                   (id (plist-get message :id))
                   (ref (etaf-telega--ref 'detail-link id))
                   (title (or (and link (plist-get link :title)) ""))
                   (site (or (and link (plist-get link :site)) "")))
              (etaf-node 'flex (list :ref ref :number-item t
                                     :flex-direction 'row :align-items 'flex-start :width 'stretch
                                     :padding-top '(lh 0) :column-gap '(ch 1)
                                     :pointer 'hand :role 'button :tab-index 0
                                     :aria-label (if (string-empty-p title) site title)
                                     :hover-style (list :background-color
                                                        (etaf-telega-color :surface-2))
                                     :on-press (lambda () (etaf-telega-show-message id)))
                         (list (etaf-node 'etaf-number-gutter (list :ref ref :width 2) nil)
                               (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                                      :flex-basis '(ch 0) :min-width '(ch 0))
                                          (list (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                                                           (list (etaf-node 'text (list :color (etaf-telega-color :accent))
                                                                            (list (etaf-telega--one-line
                                                                                   (if (string-empty-p title)
                                                                                       (or (plist-get message :text) site)
                                                                                     title))))))
                                                (etaf-node 'box (list :overflow 'hidden :wrap-mode 'none)
                                                           (list (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                                            (list site))))))))))
          (seq-take (nreverse (seq-filter
                               (lambda (m)
                                 (or (plist-get m :link)
                                     (string-match-p "https?://" (or (plist-get m :text) ""))))
                               messages))
                    9)))

(defun etaf-telega--details-members (members)
  "Return numbered member rows from MEMBERS."
  (mapcar (lambda (member)
            (let* ((mid (plist-get member :id))
                   (name (etaf-telega--plain-text (or (plist-get member :name) "?")))
                   (uname (plist-get member :username)))
              (etaf-telega--details-action-row
               (format "mem-%s" mid)
               name
               (and uname (not (string-empty-p uname)) (format "@%s" uname))
               (lambda ()
                 (when mid (etaf-telega-open-chat mid))))))
          (seq-take members 9)))

(etaf-define-component etaf-telega-chat-details (&key model width compact)
  "Render the open chat's profile, quick actions, media, files, links and members."
  :render
  (let* ((chat (etaf-value (plist-get model :chat)))
         (chat-id (plist-get chat :id))
         (messages (etaf-value (plist-get model :messages)))
         (tab (etaf-telega-model-details-tab model))
         (tab-items (or (etaf-telega-model-details-items model) messages))
         (members (etaf-telega-model-details-members model))
         (title (or (plist-get chat :title) "?"))
         (username (or (plist-get chat :username) ""))
         (phone (plist-get chat :phone))
         (desc (or (plist-get chat :description) ""))
         (unread (or (plist-get chat :unread) 0))
         (chips (delq nil (list (and (plist-get chat :pinned) "置顶")
                                (and (plist-get chat :muted) "免打扰")
                                (and (plist-get chat :archived) "已归档")
                                (and (plist-get chat :is-forum) "论坛")
                                (and (> unread 0) (format "%s 条未读"
                                                          (etaf-telega--count-label unread)))))))
    (etaf-node
     'flex (append (etaf-telega--pane-style 'telega-details-pane width
                                            (etaf-telega--details-keys compact))
                   (list :background-color (etaf-telega-color :surface))
                   (and width
                        (list :border-left (list '(px 1) 'solid
                                                 (etaf-telega-color :border)))))
     (list
      (etaf-telega--bar (list (etaf-node 'etaf-region-badge
                                         (list :region-id 'telega-details :shortcut "r") nil)
                              (etaf-node 'box (list :padding-inline '(ch 1))
                                         (list (etaf-telega--bar-title "对话信息" nil)))
                              (etaf-telega--spacer)
                              (etaf-telega--bar-button 'close "关闭 (q / C-c i)"
                                                       #'etaf-telega-toggle-details)))
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :width 'stretch
                   :padding-inline '(ch 1)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-view
              (etaf-tabs :items (mapcar (lambda (e) (list :key (car e) :label (cdr e)))
                                        etaf-telega--details-tabs)
                         :active tab
                         :on-change #'etaf-telega-select-details-tab))))
      (etaf-node
       'box (etaf-telega--scroll-body 'telega-details :padding '((lh 1) (ch 2)))
       (list
        (etaf-node
         'flex (list :flex-direction 'column :width 'stretch)
         (pcase tab
           ('media
            (or (etaf-telega--details-media tab-items)
                (list (etaf-telega--muted-line "没有共享媒体"))))
           ('files
            (or (etaf-telega--details-files tab-items)
                (list (etaf-telega--muted-line "没有共享文件"))))
           ('links
            (or (etaf-telega--details-links tab-items)
                (list (etaf-telega--muted-line "没有共享链接"))))
           ('members
            (or (etaf-telega--details-members members)
                (list (etaf-telega--muted-line "正在载入成员或无成员列表"))))
           (_
            (let ((media (etaf-telega--details-media messages))
                  (links (etaf-telega--details-links messages)))
              (delq
               nil
               (append
                (list
                 (etaf-node 'flex (list :flex-direction 'column :align-items 'center
                                        :width 'stretch)
                            (delq nil
                                  (list (etaf-node 'etaf-avatar
                                                   (list :name title :initials (etaf-telega--initial title)
                                                         :src (plist-get chat :photo) :size '(ch 10) :lines 5
                                                         :background (etaf-telega-sender-color title))
                                                   nil)
                                        (etaf-node 'box (list :padding-top '(lh 1) :overflow 'hidden
                                                              :wrap-mode 'none :max-width 'stretch)
                                                   (list (etaf-node 'text (list :font-weight 'bold
                                                                                :color (etaf-telega-color :ink))
                                                                    (list (etaf-telega--plain-text title)))))
                                        (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                   (list (etaf-telega--chat-meta chat)))
                                        (when (not (string-empty-p username))
                                          (etaf-node 'text (list :color (etaf-telega-color :accent))
                                                     (list (format "@%s" username))))
                                        (when (and (stringp phone) (not (string-empty-p phone)))
                                          (etaf-node 'text (list :color (etaf-telega-color :muted))
                                                     (list (format "+%s" phone)))))))
                 (when (not (string-empty-p desc))
                   (etaf-telega--details-section
                    "简介"
                    (list (etaf-node 'text (list :color (etaf-telega-color :ink))
                                     (list (etaf-telega--plain-text desc))))))
                 (and chips
                      (etaf-node 'flex (list :flex-direction 'row :justify-content 'center
                                             :column-gap '(ch 1) :width 'stretch
                                             :padding-top '(lh 1))
                                 (mapcar (lambda (chip)
                                           (etaf-node 'box (list :padding-inline '(ch 1)
                                                                 :background-color (etaf-telega-color :surface-2)
                                                                 :color (etaf-telega-color :muted))
                                                      (list chip)))
                                         chips)))
                 (etaf-telega--details-section
                  "快捷操作"
                  (list
                   (etaf-telega--details-action-row
                    'pin (if (plist-get chat :pinned) "取消置顶会话" "置顶会话") "P"
                    (lambda () (etaf-telega-chat-toggle-pin chat-id)))
                   (etaf-telega--details-action-row
                    'mute (if (plist-get chat :muted) "取消免打扰" "开启免打扰") "M"
                    (lambda () (etaf-telega-chat-toggle-muted chat-id)))
                   (etaf-telega--details-action-row
                    'archive (if (plist-get chat :archived) "取消归档" "归档会话") "A"
                    (lambda () (etaf-telega-chat-toggle-archive chat-id)))
                   (etaf-telega--details-action-row
                    'scheduled "查看定时消息" "C-c S"
                    #'etaf-telega-toggle-scheduled)
                   (etaf-telega--details-action-row
                    'describe "完整 Telega 资料" "i"
                    (lambda () (etaf-telega-native 'telega-describe-chat))))))
                (list (and media (etaf-telega--details-section "共享媒体" media))
                      (and links (etaf-telega--details-section "链接" links)))))))))))))))

(etaf-define-component etaf-telega-footer (&key model)
  "Render a single-line status + reactive `etaf-key-hint-bar' footer."
  :render
  (let* ((status (or (etaf-value (plist-get model :status)) ""))
         (screen (etaf-value (plist-get model :screen)))
         (details (etaf-value (plist-get model :details)))
         (marks (length (etaf-telega-model-marks model)))
         (cols (etaf-telega--columns))
         (wide (>= cols 105))
         (medium (>= cols 78))
         (items (cond
                 (details (cond (wide '(("[" . "上标签") ("]" . "下标签") ("q" . "关闭")))
                                (medium '(("q" . "关闭")))))
                 ((eq screen 'chat)
                  (cond (wide '(("i" . "输入") ("M-r" . "回复") ("T" . "主题")))
                        (medium '(("i" . "输入")))))
                 (t
                  (cond (wide '(("/" . "搜索") ("j" . "切换") ("T" . "主题")))
                        (medium '(("/" . "搜索")))))))
         (lead (cond ((> marks 0) (format "已选 %d 条" marks))
                     ((and (not (string-empty-p status))
                           (not (equal status "就绪")))
                      status)
                     (t nil)))
         (snap (etaf-ui-cue-state))
         (hint-shown (or (null snap)
                         (plist-get snap :layer3-target)
                         (plist-get snap :modal-p)
                         (plist-get snap :selecting-region-p)
                         (not (memq (plist-get snap :mode) '(hold flash off))))))
    (if (and (null lead) (not hint-shown))
        (etaf-node 'fragment nil nil)
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                   :width 'stretch :padding '((lh 0) (ch 2)) :column-gap '(ch 2)
                   :background-color (etaf-telega-color :surface)
                   :border-top (list '(px 1) 'solid (etaf-telega-color :border)))
       (delq nil
             (list (when lead
                     (etaf-node 'box (list :flex-shrink 0 :max-width '(ch 26)
                                           :overflow 'hidden :wrap-mode 'none)
                                (list (etaf-node 'text (list :color (etaf-telega-color :accent))
                                                 (list (etaf-telega--one-line lead 24))))))
                   (when hint-shown
                     (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                           :overflow 'hidden)
                                (list (etaf-view (etaf-key-hint-bar
                                                  :items items
                                                  :show-regions t
                                                  :show-numbers t
                                                  :show-core t)))))))))))

(etaf-define-component etaf-telega-viewer (&key model)
  "Show MODEL's open photo, video or audio in the in-buffer media viewer."
  :render
  (let ((viewer (etaf-value (plist-get model :viewer))))
    (etaf-node
     'etaf-media-viewer
     (list :open (and viewer t)
           :kind (or (plist-get viewer :kind) 'image)
           :src (plist-get viewer :src)
           :source-size (plist-get viewer :size)
           :duration (plist-get viewer :duration)
           :title (or (plist-get viewer :title) "")
           :subtitle (plist-get viewer :subtitle)
           :caption (plist-get viewer :caption)
           :on-close #'etaf-telega-close-media
           :on-previous (and (plist-get viewer :previous)
                             (lambda () (etaf-telega--viewer-step -1)))
           :on-next (and (plist-get viewer :next)
                         (lambda () (etaf-telega--viewer-step 1))))
     nil)))

;;;; Application

(etaf-define-component etaf-telega-app (&key model)
  "Render MODEL as the whole client in one window-tall shell.
The window width selects the layout (see `etaf-telega-split-columns'): one
compact screen at a time, or the list beside a bubble chat.  The list's
right edge drags to resize it.  The details pane, when switched on, joins
the chat, hiding the list when the window cannot fit all three, or
replaces the compact chat.  The media viewer opens over every pane.  A
two-finger swipe goes back from a chat or switches filter tabs."
  :setup
  (progn
    ;; The catalog reads this plist through the Theme scope, so it has to track
    ;; the palette cell: otherwise a switch repaints this client's own rows but
    ;; leaves shared etaf-ui controls such as the search field at the old look.
    (etaf-theme-provide theme)
    ;; One appearance state: a host that frames the client paints its frame,
    ;; title bar and border from this palette and offers these modes, so its
    ;; switch and `T' write the same cell and neither can leave the panel on
    ;; one palette while the messages keep the other.
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme theme
                            :mode etaf-telega--theme-mode
                            :modes etaf-telega--surface-modes))
    ;; A host mounts this View without `etaf-app-open', so the client adopts
    ;; the buffer it renders into and releases it when the host unmounts.
    (etaf-on-mounted (lambda () (etaf-telega--adopt model)))
    (etaf-on-unmounted (lambda () (etaf-telega--release model))))
  :bindings ((theme (etaf-computed
                     (lambda ()
                       (etaf-value etaf-telega--canvas-version)
                       (etaf-telega-theme-defaults))))
             (layout (etaf-computed #'etaf-telega--layout))
             (open (etaf-computed (lambda ()
                                    (and (etaf-value (plist-get model :chat)) t)))))
  :render
  (let* ((layout (etaf-value layout))
         (compact (eq layout 'compact))
         (open (etaf-value open))
         (details (and open (etaf-value (plist-get model :details))))
         (chat-screen (eq (etaf-value (plist-get model :screen)) 'chat))
         (cw (car (etaf-telega--cell)))
         (columns (etaf-telega--columns))
         (panes
          (if compact
              (list (cond ((and open chat-screen details)
                           (etaf-view (etaf-telega-chat-details :key 'details
                                                                :model model
                                                                :compact t)))
                          ((and open chat-screen)
                           (etaf-view (etaf-telega-chat-screen :key 'chat :model model
                                                               :layout layout
                                                               :details details
                                                               :columns columns)))
                          (t (etaf-view (etaf-telega-chat-list :key 'list :model model
                                                               :columns columns
                                                               :compact t
                                                               :has-chat open)))))
            (let* ((list-px (etaf-telega--list-pixels model))
                   (list-cols (/ list-px cw))
                   (show-list (or (not details)
                                  (>= columns (+ list-cols
                                                 etaf-telega--chat-pane-min-columns
                                                 etaf-telega--details-pane-columns))))
                   (chat-cols (max 24 (- columns
                                         (if show-list (1+ list-cols) 0)
                                         (if details etaf-telega--details-pane-columns 0)))))
              (append
               (when show-list
                 (list (etaf-view (etaf-telega-chat-list
                                   :key 'list :model model :width (list 'px list-px)
                                   :columns list-cols :has-chat open))
                       (etaf-view (etaf-pane-resizer
                                   :key 'resizer :size list-px
                                   :min (* etaf-telega--list-pane-min-columns cw)
                                   :max (/ (* columns cw) 2)
                                   :background (etaf-telega-color :bg)
                                   :on-change (lambda (pixels)
                                                (etaf-telega-model-set-list-width
                                                 model pixels))))))
               (list (if open
                         (etaf-view (etaf-telega-chat-screen :key 'chat :model model
                                                             :layout layout
                                                             :details details
                                                             :columns chat-cols))
                       (etaf-telega--empty-chat-pane)))
               (when details
                 (list (etaf-view (etaf-telega-chat-details
                                   :key 'details :model model
                                   :width (list 'ch etaf-telega--details-pane-columns))))))))))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :height 'stretch
                 ;; The palette owns the inherited ink: without this, plain
                 ;; text such as the composer falls back to the frame's
                 ;; default foreground, which the light palette can render
                 ;; invisible on its own surfaces.
                 :color (etaf-telega-color :ink)
                 :background-color (etaf-telega-color :bg)
                 :keys (etaf-telega--client-keys)
                 :aria-label "Telegram 客户端"
                 :help '("会话与消息由 Telega 的 TDLib 后端提供；关闭客户端不注销账号。"
                         "区域直达：w 会话列表，t 消息区，r 对话信息，b 输入框；1~9 直达当前区域条目或展开消息快捷操作。"
                         "自定义按键可配置 `etaf-telega-keys' 或全局 `etaf-key-app-overrides'（应用名 `etaf-telega'）。"
                         "C-c C-e 保留给 ETAF 扩展前缀；表情选择器为 C-c e（输入框内亦可用 M-e 或 :简码）。"
                         "同一 TDLib 数据目录只能由一个实例使用。")
                 :on-swipe #'etaf-telega-swipe)
     (list (etaf-node 'flex (list :flex-direction 'row :width 'stretch
                                  :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0))
                      (delq nil panes))
           (etaf-view (etaf-telega-footer :model model))
           (etaf-view (etaf-telega-viewer :model model))))))

(provide 'etaf-telega-views)
;;; etaf-telega-views.el ends here
