;;; etaf-telega-format.el --- Pure formatting, filtering & layout helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure text formatting, Host ref constructors, chat/message filtering and
;; sorting, layout geometry metrics and shared UI primitives for
;; `etaf-telega'.  Depends only on `etaf-telega-theme' and
;; `etaf-telega-model'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)

;;;; Action dispatch helpers

(defun etaf-telega--cb (actions key)
  "Return callback stored under KEY in ACTIONS plist, or nil."
  (plist-get actions key))

(defun etaf-telega--dispatch (actions key &rest args)
  "Invoke callback KEY in ACTIONS plist with ARGS, when present."
  (when-let* ((fn (plist-get actions key)))
    (apply fn args)))

;;;; Shared constants & layout preferences

(defconst etaf-telega-filters
  '((main . "全部") (important . "重要") (online . "在线")
    (unread . "未读") (private . "私聊")
    (groups . "群组") (channels . "频道") (archived . "归档"))
  "Chat filters shown in the root tab strip.")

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

(defconst etaf-telega--search-kinds
  '((all . "全部") (private . "私聊") (group . "群组")
    (channel . "频道") (public . "公开") (messages . "消息"))
  "Kinds of conversation or message search tabs.")

(defconst etaf-telega-reaction-choices
  '(("👍" . "👍") ("❤" . "❤️") ("🔥" . "🔥") ("😂" . "😂") ("😮" . "😮")
    ("😢" . "😢") ("🎉" . "🎉") ("👏" . "👏") ("🙏" . "🙏") ("👌" . "👌")
    ("🤔" . "🤔") ("💯" . "💯"))
  "Reactions offered by a message's add-reaction chip, as (KEY . LABEL).")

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
  "Narrowest chat, in columns, kept beside the list and the details pane.")

(defconst etaf-telega--details-pane-columns 44
  "Width, in columns, of the chat details pane.")

;;;; Host refs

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

;;;; Text & metadata formatting

(defconst etaf-telega--pictograph-regexp
  "[\U0001F000-\U0001FAFF\U00002600-\U000027BF\U00002B00-\U00002BFF\uFE0F\u200D]"
  "Pictographic ranges whose fallback fonts grow the canvas line height.")

(defun etaf-telega--plain-text (text)
  "Return TEXT without pictographs or Telega's faces."
  (if (stringp text)
      (replace-regexp-in-string etaf-telega--pictograph-regexp ""
                                (substring-no-properties text))
    text))

(defun etaf-telega--one-line (text &optional limit)
  "Return TEXT's first line, truncated to LIMIT display cells."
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

(defun etaf-telega--duration-label (seconds)
  "Return SECONDS as a playing time such as 1:05, or a play prompt."
  (if (and (numberp seconds) (> seconds 0))
      (format "%d:%02d" (/ seconds 60) (% seconds 60))
    "播放"))

(defun etaf-telega--day-label (date)
  "Return DATE (YYYY-MM-DD) as a day separator label."
  (cond ((null date) nil)
        ((equal date (format-time-string "%Y-%m-%d")) "今天")
        ((equal date (format-time-string "%Y-%m-%d"
                                         (time-subtract nil (* 24 3600))))
         "昨天")
        (t date)))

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

(defun etaf-telega--can-post-p (chat)
  "Return non-nil when CHAT accepts new messages from the user."
  (or (null chat)
      (not (plist-member chat :can-post))
      (and (plist-get chat :can-post) t)))

(defun etaf-telega--no-post-text (chat)
  "Return the reason CHAT cannot be posted to right now."
  (if (eq (plist-get chat :kind) 'channel)
      "此频道只允许管理员发言"
    "你不能在此对话发言"))

;;;; Chat & message list projection queries

(defun etaf-telega--active-messages (model)
  "Return the message list currently shown in MODEL's chat pane."
  (cond
   ((etaf-telega-model-thread model)
    (let ((thread (etaf-telega-model-thread model)))
      (delq nil (cons (plist-get thread :root) (plist-get thread :messages)))))
   ((etaf-telega-model-scheduled model)
    (plist-get (etaf-telega-model-scheduled model) :messages))
   (t (etaf-telega-model-messages model))))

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

(defun etaf-telega--search-chats (chats query kind)
  "Return CHATS of KIND, or `all'/`public', whose title or username matches QUERY."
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
  "Return the conversations MODEL's list pane shows, in order."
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
                                 (cl-find id chats :key (lambda (c) (plist-get c :id))
                                          :test #'equal))
                               (etaf-value (plist-get model :recent))))
             query kind))
           (t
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
  "Return COUNT conversations of CHATS to offer as frequent contacts."
  (let ((chats (cl-remove-if (lambda (chat) (plist-get chat :archived)) chats)))
    (seq-take (append (cl-remove-if-not (lambda (c) (eq (plist-get c :kind) 'private))
                                        chats)
                      (cl-remove-if (lambda (c) (eq (plist-get c :kind) 'private))
                                    chats))
              count)))

(defun etaf-telega--search-messages (messages query)
  "Return MESSAGES whose text or sender contains QUERY; all when blank."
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
  "Return MODEL's visible message-search results, oldest first."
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

;;;; Canvas geometry & shared view primitives

(defun etaf-telega--cell ()
  "Return (CHAR-WIDTH . LINE-HEIGHT) pixels of the canvas being drawn."
  (let ((metrics (when (etaf-current-runtime)
                   (condition-case nil
                       (etaf-display-metrics)
                     (etaf-runtime-error nil)))))
    (cons (max 1 (or (plist-get metrics :char-width) (frame-char-width)))
          (max 1 (or (plist-get metrics :line-height) (frame-char-height))))))

(defun etaf-telega--columns ()
  "Return the canvas width in columns; the read is reactive."
  (/ (or (car (etaf-viewport)) 0) (car (etaf-telega--cell))))

(defun etaf-telega--layout ()
  "Return the layout the canvas width selects: `compact' or `split'."
  (if (< (etaf-telega--columns) etaf-telega-split-columns) 'compact 'split))

(defun etaf-telega--list-pixels (model)
  "Return the list pane width in pixels: MODEL's dragged width or the default."
  (let* ((cw (car (etaf-telega--cell)))
         (canvas (or (car (etaf-viewport)) 0))
         (width (or (etaf-value (plist-get model :list-width))
                    (* etaf-telega--list-pane-columns cw))))
    (round (max (* etaf-telega--list-pane-min-columns cw)
                (min width (/ canvas 2))))))

(defun etaf-telega--strip-capacity (columns)
  "Return max item-action entries that fit cleanly inside COLUMNS."
  (max 2 (min 6 (/ (max 20 (- (or columns 60) 13)) 10))))

(defun etaf-telega--pane-style (ref &optional width keys)
  "Return the style of a full-height pane with REF answering KEYS."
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

(defun etaf-telega--spacer ()
  "Return a flexible gap that pushes the following items to the end."
  (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
             (list "")))

(defun etaf-telega--bar-button (icon help action)
  "Return a flat app bar icon button showing ICON that runs ACTION."
  (let ((color (etaf-telega-color :muted)))
    (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1) :color color
                          :hover-style (list :background-color
                                             (etaf-telega-color :surface-2))
                          :pointer 'hand :help-echo help
                          :role 'button :tab-index 0 :aria-label help :on-press action)
               (list (etaf-ui-icon icon :color color :min-width 1)))))

(defun etaf-telega--bar-menu (icon label items on-select placement)
  "Return an app bar ICON opening the menu of ITEMS, named LABEL."
  (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1)
                        :color (etaf-telega-color :muted))
             (list (etaf-node 'etaf-ui-dropdown-menu
                              (list :icon icon :label label :items items
                                    :on-select on-select :width '(ch 28)
                                    :placement placement)
                              nil))))

(defun etaf-telega--bar (children &optional field)
  "Return a three-line header band centering the non-nil CHILDREN."
  (etaf-node 'flex (list :flex-shrink 0 :flex-direction 'row :align-items 'center
                         :width 'stretch
                         :padding (list (if field '(lh 0) '(lh 1)) '(ch 1))
                         :column-gap '(ch 1)
                         :background-color (etaf-telega-color :surface)
                         :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
             (delq nil children)))

(defun etaf-telega--bar-title (title subtitle &optional color)
  "Return bold TITLE in COLOR followed by muted SUBTITLE on one line."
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

(defun etaf-telega--clip (text color &rest props)
  "Return one line of TEXT in COLOR clipped to the width it is given.
PROPS add text style such as `:font-weight'."
  (etaf-node 'box (list :flex-grow 1 :flex-basis 'auto :flex-shrink 1
                        :width 'stretch :min-width '(ch 0)
                        :overflow 'hidden :wrap-mode 'none)
             (list (etaf-node 'text (append (list :color color) props) (list text)))))

(defun etaf-telega--scroll-body (ref &rest props)
  "Return the style of a scrolling screen body with REF and extra PROPS."
  (append (list :ref ref :overflow 'scroll :width 'stretch :flex-grow 1
                :flex-basis '(lh 0) :min-height '(lh 0))
          props))

(defun etaf-telega--muted-line (text)
  "Return a padded muted line of TEXT for an empty list."
  (etaf-node 'box (list :padding '((lh 1) (ch 2)) :color (etaf-telega-color :muted))
             (list text)))

(defun etaf-telega--send-chip (label action)
  "Return a clickable LABEL chip running ACTION."
  (etaf-node 'box (list :flex-shrink 0 :padding-inline '(ch 1)
                        :color (etaf-telega-color :accent)
                        :background-color (etaf-telega-color :surface-2)
                        :pointer 'hand :help-echo label
                        :role 'button :tab-index 0 :aria-label label :on-press action)
             (list (etaf-node 'text nil (list label)))))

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

(provide 'etaf-telega-format)
;;; etaf-telega-format.el ends here
