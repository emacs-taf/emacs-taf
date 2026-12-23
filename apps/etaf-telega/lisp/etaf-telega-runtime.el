;;; etaf-telega-runtime.el --- Session state, runtime helpers & navigation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Session-level customization variables, runtime/buffer/focus helpers,
;; history pagination, point tracking, and list/message navigation commands.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)
(require 'etaf-telega-backend)
(require 'etaf-telega-format)

;;;; Customization & session state

(defcustom etaf-telega-buffer-name "*ETAF Telegram*"
  "Buffer name of the client.
Do not start it with \"*Telegram\": `telega-buffer-p' claims that prefix and
Telega's root-buffer cleanup kills every matching buffer."
  :type 'string
  :group 'etaf-telega)

(defcustom etaf-telega-keys nil
  "User key overrides for `etaf-telega', applied on top of default bindings.
Each entry is `(KEY . COMMAND)' where KEY is a key string (such as \"r\")
or a standard action slot (`:refresh', `:theme', `:search', `:close'), and
COMMAND is a command symbol/function or nil to unbind that key."
  :type '(alist :key-type (choice string symbol)
                :value-type (choice (const :tag "Unbind" nil) function))
  :group 'etaf-telega)

(defcustom etaf-telega-translate-language "zh"
  "Target ISO 639-1 language code for inline message translation (M-t)."
  :type 'string
  :group 'etaf-telega)

(defcustom etaf-telega-send-chat-action t
  "When non-nil, send throttled typing indicators while editing the composer."
  :type 'boolean
  :group 'etaf-telega)

(defcustom etaf-telega-markdown-default nil
  "When non-nil, enable Markdown parsing by default for outgoing messages."
  :type 'boolean
  :group 'etaf-telega)

(defcustom etaf-telega-root-native-keys
  '(("i" . telega-describe-chat) ("h" . telega-describe-chat)
    ("a" . telega-chat-add-member) ("o" . telega-transient-chat-operate)
    ("d" . telega-transient-chat-delete)
    ("L" . telega-chat-leave)
    ("DEL" . telega-chat-delete))
  "Keys of the conversation list that run Telega's own chat commands."
  :type '(alist :key-type string :value-type symbol)
  :group 'etaf-telega)

(defcustom etaf-telega-chat-native-keys
  '(("*" . telega-msg-favorite-toggle)
    ("=" . telega-msg-diff-edits)
    ("B" . telega-msg-ban-sender) ("R" . telega-msg-resend)
    ("o" . telega-transient-msg-operate) ("I" . telega-describe-message))
  "Keys of the chat buffer that run Telega's own message commands."
  :type '(alist :key-type string :value-type symbol)
  :group 'etaf-telega)

(defvar etaf-telega-backend-create-function
  #'etaf-telega-backend-telega-create
  "Return a fresh backend for `etaf-telega-open'.
Tests bind this to a fake backend factory so no network is touched.")

(defvar etaf-telega--last-typing-at 0.0
  "Timestamp of the last outgoing typing action sent to the backend.")

(defvar etaf-telega--model nil
  "Model shared by the conversation list and the chat buffer.")

(defvar etaf-telega--backend nil
  "Backend feeding `etaf-telega--model'.")

(defvar etaf-telega--buffer nil
  "The mounted client buffer.")

(defvar etaf-telega--history-end nil
  "Non-nil when the open chat has no older history.")

(defvar etaf-telega--older-pending nil
  "Non-nil while an older history page is in flight.")

(defvar etaf-telega--history-retries 0
  "Empty answers accepted so far for the open chat's history.")

(defvar etaf-telega--jump-pending nil
  "Non-nil until the opened chat's first page moves point to the composer.")

(defvar etaf-telega--jump-target nil
  "Message id a jump is loading around, or nil.")

(defvar etaf-telega--input-history (make-hash-table :test #'equal)
  "Sent texts per conversation id, newest first, for M-p and M-n.")

(defvar etaf-telega--input-index nil
  "Position while browsing the open conversation's input history.")

(defvar etaf-telega--input-stash nil
  "Composer text kept while browsing the input history.")

(defvar etaf-telega--submitted-text nil
  "Composer text last handed to the backend.")

(defconst etaf-telega--input-history-limit 50
  "Sent texts remembered per conversation for M-p and M-n.")

(defconst etaf-telega--history-retry-limit 2
  "Empty history answers retried before the history counts as complete.")

(defconst etaf-telega--history-retry-delay 0.8
  "Seconds before an empty history answer is asked again.")

(defconst etaf-telega--status-limit 160
  "Longest status or error text kept in the header.")

(defconst etaf-telega--screen-panes
  '((root . telega-list-pane) (chat . telega-chat-pane))
  "The pane whose keys answer on each screen.")

;;;; Core runtime helpers

(defun etaf-telega--model ()
  "Return the live model or signal a user error."
  (or etaf-telega--model (user-error "Telegram 客户端没有打开")))

(defun etaf-telega--runtime (buffer)
  "Return BUFFER's mounted Runtime, or nil."
  (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))

(defun etaf-telega--window (buffer)
  "Return a window showing BUFFER, if any."
  (and (buffer-live-p buffer) (get-buffer-window buffer t)))

(defun etaf-telega--clip-text (text)
  "Return TEXT shortened to one readable status line."
  (let ((text (or text "")))
    (if (<= (length text) etaf-telega--status-limit)
        text
      (concat (substring text 0 etaf-telega--status-limit) "…"))))

(defun etaf-telega--report-callback-failure (error)
  "Report ERROR from a backend callback without letting it escape."
  (when (and etaf-telega--model (plist-get etaf-telega--model :status))
    (condition-case status-err
        (etaf-telega-model-set-status
         etaf-telega--model
         (format "回调错误：%s" (etaf-telega--clip-text (error-message-string error))))
      (error (message "etaf-telega: callback status failed: %s"
                      (error-message-string status-err))))))

(defun etaf-telega--row-at (kind &optional buffer)
  "Return the id of the KIND row under point in BUFFER, or nil."
  (let ((buffer (or buffer (current-buffer))))
    (when-let* ((runtime (etaf-telega--runtime buffer)))
      (with-current-buffer buffer
        (etaf-telega--ref-id
         kind (etaf-host-ref-at runtime (point)
                                (lambda (ref) (etaf-telega--ref-id kind ref))))))))

(defun etaf-telega--goto-ref (buffer ref)
  "Scroll REF into view and move point, and BUFFER's window point, to it."
  (when-let* ((runtime (etaf-telega--runtime buffer)))
    (when (and (etaf-runtime-mounted-p runtime)
               (etaf-host-ref-position runtime ref))
      (condition-case nil
          (etaf-scroll-into-view runtime ref)
        (etaf-runtime-error nil)))
    (when-let* ((position (etaf-host-ref-position runtime ref)))
      (with-current-buffer buffer (goto-char position))
      (when-let* ((window (etaf-telega--window buffer)))
        (set-window-point window position))
      position)))

(defun etaf-telega--history-scroll (function &rest arguments)
  "Apply FUNCTION to the history Host and ARGUMENTS when the chat is shown."
  (when-let* ((runtime (etaf-telega--runtime etaf-telega--buffer))
              ((and etaf-telega--model
                    (eq (etaf-telega-model-screen etaf-telega--model) 'chat)
                    (etaf-runtime-mounted-p runtime)
                    (etaf-host-ref-position runtime 'telega-history))))
    (condition-case nil
        (apply function runtime 'telega-history arguments)
      (etaf-runtime-error nil))))

(defun etaf-telega--show-newest ()
  "Scroll the history to its newest message and keep following it."
  (etaf-telega--history-scroll #'etaf-scroll-to 'end))

(defun etaf-telega--pane-at-point ()
  "Return the screen whose pane holds point, or nil."
  (when-let* ((runtime (etaf-telega--runtime (current-buffer)))
              (pane (etaf-host-ref-at runtime (point)
                                      (lambda (ref)
                                        (rassq ref etaf-telega--screen-panes)))))
    (car (rassq pane etaf-telega--screen-panes))))

(defun etaf-telega--focus-ref (buffer ref)
  "Move point and keyboard focus to REF, so Tab continues from it."
  (when (etaf-telega--goto-ref buffer ref)
    (etaf-focus (etaf-telega--runtime buffer) ref)
    t))

(defun etaf-telega--enter-pane (screen)
  "Move point to SCREEN's entry: the list's conversation or the composer."
  (when (buffer-live-p etaf-telega--buffer)
    (with-current-buffer etaf-telega--buffer
      (let ((cursor (and etaf-telega--model
                         (etaf-telega-model-cursor etaf-telega--model))))
        (or (if (eq screen 'chat)
                (etaf-telega--focus-ref etaf-telega--buffer 'telega-composer)
              (and cursor
                   (etaf-telega--focus-ref etaf-telega--buffer
                                           (etaf-telega--ref 'chat cursor))))
            (etaf-telega--goto-ref etaf-telega--buffer
                                   (cdr (assq screen etaf-telega--screen-panes))))))))

(defun etaf-telega--show-screen (screen)
  "Show SCREEN, `root' or `chat', with point in its pane once painted."
  (let ((entered (eq (etaf-telega--pane-at-point) screen)))
    (etaf-telega-model-set-screen (etaf-telega--model) screen)
    (unless entered
      (etaf-next-tick (lambda () (etaf-telega--enter-pane screen))))))

(defun etaf-telega--end-editing ()
  "Leave the active text input, keeping its text."
  (when (etaf-text-input-active-p (etaf-telega--runtime etaf-telega--buffer))
    (etaf-text-input-end 'blur)))

(defun etaf-telega--reset-input-history ()
  "Stop browsing the open conversation's input history."
  (setq etaf-telega--input-index nil
        etaf-telega--input-stash nil))

(defun etaf-telega--message-by-id-anywhere (model id)
  "Return message ID from MODEL's active view or loaded history."
  (or (cl-find id (etaf-telega--active-messages model)
               :key (lambda (m) (plist-get m :id)) :test #'equal)
      (etaf-telega-model-message-by-id model id)))

(defun etaf-telega--message-at-point ()
  "Return the message under point or signal a user error."
  (let* ((model (etaf-telega--model))
         (id (or (etaf-telega--row-at 'message) (etaf-telega-model-selected-id model))))
    (or (and id (etaf-telega--message-by-id-anywhere model id))
        (user-error "先把光标移到一条消息上"))))

(defun etaf-telega--target-chat-id (&optional chat-id)
  "Return CHAT-ID, the chat row under point, the list cursor, or the open chat."
  (let ((model (etaf-telega--model)))
    (or chat-id
        (etaf-telega--row-at 'chat)
        (and (eq (etaf-telega-model-screen model) 'chat)
             (plist-get (etaf-telega-model-chat model) :id))
        (etaf-telega-model-cursor model)
        (user-error "先把光标移到一个对话上"))))

(defun etaf-telega--target-message-ids (model &optional message-id)
  "Return list of target message ids: MESSAGE-ID, marked ids, or point message."
  (cond
   (message-id (list message-id))
   ((etaf-telega-model-marks model)
    (copy-sequence (etaf-telega-model-marks model)))
   (t (list (plist-get (etaf-telega--message-at-point) :id)))))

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

(defun etaf-telega--refresh-pinned (model chat-id)
  "Fetch pinned messages of CHAT-ID and store them in MODEL."
  (when (and model chat-id)
    (etaf-telega-backend-pinned-messages
     etaf-telega--backend chat-id
     (lambda (msgs)
       (when (and (eq model etaf-telega--model)
                  (equal (plist-get (etaf-telega-model-chat model) :id) chat-id))
         (etaf-telega-model-set-pinned-messages model msgs))))))

(defun etaf-telega--await-chat (id)
  "Wait briefly for the backend to list conversation ID."
  (let ((deadline (+ (float-time) 2)))
    (while (and (not (etaf-telega-model-chat-by-id (etaf-telega--model) id))
                (< (float-time) deadline))
      (sit-for 0.05))))

(defun etaf-telega--show-help ()
  "Show read-only help after the current menu has closed and restored focus."
  (when-let* ((runtime (etaf-telega--runtime etaf-telega--buffer)))
    (etaf-next-tick
     (lambda ()
       (when (etaf-runtime-mounted-p runtime)
         (etaf-help runtime))))))

;;;; Older history pagination

(defun etaf-telega-load-more ()
  "Load one page of history older than the oldest loaded message."
  (interactive)
  (let* ((model (etaf-telega--model))
         (oldest (car (etaf-telega-model-messages model))))
    (when (and oldest (etaf-telega-model-chat model)
               (not etaf-telega--older-pending)
               (not etaf-telega--history-end))
      (setq etaf-telega--older-pending t)
      (etaf-telega-backend-history etaf-telega--backend
                                   :before (plist-get oldest :id)))))

(defun etaf-telega--fill-older ()
  "Load older history while the history's top line is shown."
  (when (and etaf-telega--model (not etaf-telega--jump-pending)
             (eql 0 (etaf-telega--history-scroll #'etaf-scroll-offset)))
    (with-current-buffer etaf-telega--buffer
      (etaf-telega-load-more))))

(defun etaf-telega--schedule-fill ()
  "Check, once the current update is painted, whether older history should load."
  (etaf-next-tick #'etaf-telega--fill-older))

(defun etaf-telega--history-scrolled (offset)
  "Load older history when the reader scrolls the history to OFFSET 0."
  (when (zerop offset)
    (etaf-telega--schedule-fill)))

(defun etaf-telega--retry (function &rest arguments)
  "Call FUNCTION with ARGUMENTS after the history retry delay."
  (let ((model etaf-telega--model)
        (chat (and etaf-telega--model (etaf-telega-model-chat etaf-telega--model))))
    (run-at-time etaf-telega--history-retry-delay nil
                 (lambda ()
                   (when (and model (eq model etaf-telega--model)
                              (equal (plist-get chat :id)
                                     (plist-get (etaf-telega-model-chat model) :id)))
                     (apply function arguments))))))

(defun etaf-telega--keeping-view (function)
  "Call FUNCTION, which adds rows above the history, keeping the reader's row."
  (let* ((oldest (car (etaf-telega-model-messages etaf-telega--model)))
         (anchor (and oldest (etaf-telega--ref 'message (plist-get oldest :id))))
         (runtime (etaf-telega--runtime etaf-telega--buffer))
         (top (eql 0 (etaf-telega--history-scroll #'etaf-scroll-offset))))
    (prog1 (funcall function)
      (when (and anchor top runtime)
        (etaf-next-tick
         (lambda ()
           (when (and (etaf-runtime-mounted-p runtime)
                      (etaf-host-ref-position runtime anchor))
             (condition-case nil
                 (etaf-scroll-into-view runtime anchor 'start)
               (etaf-runtime-error nil)))))))))

;;;; Point tracking & navigation commands

(defun etaf-telega--follow-point-pane ()
  "Make the screen follow point into the other pane of a split layout."
  (when-let* (((etaf-telega-model-chat etaf-telega--model))
              (screen (etaf-telega--pane-at-point)))
    (unless (eq screen (etaf-telega-model-screen etaf-telega--model))
      (etaf-telega--show-screen screen))))

(defun etaf-telega--track-point ()
  "Select the conversation or message under point in an application pane."
  (when (and etaf-telega--model (etaf-telega--pane-at-point))
    (etaf-telega--follow-point-pane)
    (pcase (etaf-telega-model-screen etaf-telega--model)
      ('root
       (when-let* ((id (etaf-telega--row-at 'chat)))
         (unless (equal id (etaf-telega-model-cursor etaf-telega--model))
           (etaf-telega-model-set-cursor etaf-telega--model id))))
      ('chat
       (let ((id (etaf-telega--row-at 'message))
             (runtime (etaf-telega--runtime (current-buffer))))
         (when (and (or id (etaf-host-ref-at
                            runtime nil (lambda (ref) (eq ref 'telega-composer))))
                    (not (equal id (etaf-telega-model-selected-id etaf-telega--model))))
           (etaf-telega-model-set-selected etaf-telega--model id)))))))

(defun etaf-telega--step (ids current delta)
  "Return the id DELTA steps from CURRENT in IDS, clamped to its ends."
  (let* ((index (or (cl-position current ids :test #'equal) (length ids)))
         (next (+ index delta)))
    (and ids (nth (max 0 (min (1- (length ids)) next)) ids))))

(defun etaf-telega--visible-chat-ids ()
  "Return the ids of the conversations the list pane shows."
  (mapcar (lambda (chat) (plist-get chat :id))
          (etaf-telega--list-chats (etaf-telega--model))))

(defun etaf-telega--move-chat (delta)
  "Move point DELTA conversations in the list."
  (let* ((model (etaf-telega--model))
         (ids (etaf-telega--visible-chat-ids))
         (current (or (etaf-telega--row-at 'chat) (etaf-telega-model-cursor model)))
         (target (if (member current ids)
                     (etaf-telega--step ids current delta)
                   (car ids))))
    (when target
      (etaf-telega-model-set-cursor model target)
      (etaf-telega--focus-ref (current-buffer) (etaf-telega--ref 'chat target)))))

(defun etaf-telega-next-chat ()
  "Move to the next conversation."
  (interactive)
  (etaf-telega--move-chat 1))

(defun etaf-telega-previous-chat ()
  "Move to the previous conversation."
  (interactive)
  (etaf-telega--move-chat -1))

(defun etaf-telega-next-unread-chat ()
  "Move to the next conversation with unread messages (C-c g u on the list)."
  (interactive)
  (etaf-telega--jump-next-chat-matching
   (lambda (chat)
     (or (> (or (plist-get chat :unread) 0) 0)
         (> (or (plist-get chat :mention) 0) 0)))
   "没有未读会话"))

(defun etaf-telega--move-message (delta)
  "Move point DELTA messages; past the newest message lands on the composer."
  (let* ((model (etaf-telega--model))
         (chat (etaf-telega-model-chat model))
         (ids (mapcar (lambda (message) (plist-get message :id))
                      (if (etaf-telega-model-chat-search model)
                          (etaf-telega--chat-search-results model)
                        (etaf-telega--active-messages model))))
         (current (etaf-telega--row-at 'message))
         (index (or (cl-position current ids :test #'equal) (length ids)))
         (next (+ index delta)))
    (cond
     ((null ids))
     ((>= next (length ids))
      (if (etaf-telega--can-post-p chat)
          (progn
            (etaf-telega-model-set-selected model nil)
            (etaf-telega--focus-ref (current-buffer) 'telega-composer))
        (let ((last-id (car (last ids))))
          (etaf-telega-model-set-selected model last-id)
          (etaf-telega--focus-ref (current-buffer)
                                  (etaf-telega--ref 'message last-id)))))
     (t
      (let ((target (nth (max 0 next) ids)))
        (when (and (< next 0)
                   (not (etaf-telega-model-chat-search model))
                   (not (etaf-telega-model-thread model))
                   (not (etaf-telega-model-scheduled model)))
          (etaf-telega-load-more))
        (etaf-telega-model-set-selected model target)
        (etaf-telega--focus-ref (current-buffer)
                                (etaf-telega--ref 'message target)))))))

(defun etaf-telega--list-direction (direction)
  "Handle arrow DIRECTION inside the conversation list."
  (pcase direction
    ('down (etaf-telega--move-chat 1) 'handled)
    ('up
     (let* ((ids (etaf-telega--visible-chat-ids))
            (current (or (etaf-telega--row-at 'chat)
                         (etaf-telega-model-cursor (etaf-telega--model)))))
       (if (and ids (equal current (car ids)))
           'release
         (etaf-telega--move-chat -1)
         'handled)))
    (_ 'release)))

(defun etaf-telega--history-direction (direction)
  "Handle arrow DIRECTION inside the message history."
  (pcase direction
    ('up (etaf-telega--move-message -1) 'handled)
    ('down (etaf-telega--move-message 1) 'handled)
    (_ 'release)))

(defun etaf-telega-show-message (id)
  "Select the open chat's message ID, loading its page when not loaded."
  (interactive (list (or (etaf-telega--row-at 'message)
                         (user-error "先把光标移到一条消息上"))))
  (let ((model (etaf-telega--model)))
    (unless (etaf-telega-model-chat model)
      (user-error "先打开一个对话"))
    (etaf-telega--show-screen 'chat)
    (if (etaf-telega-model-message-by-id model id)
        (progn
          (etaf-telega-model-set-selected model id)
          (etaf-telega--focus-ref etaf-telega--buffer
                                  (etaf-telega--ref 'message id)))
      (setq etaf-telega--jump-target id)
      (etaf-telega-backend-around etaf-telega--backend id))))

(defun etaf-telega-jump-quote ()
  "Jump to the message quoted by the message under point (C-c g q)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (message (etaf-telega--message-at-point))
         (id (plist-get (plist-get message :reply) :id)))
    (unless id (user-error "这条消息没有引用"))
    (etaf-telega-model-push-jump model (plist-get message :id))
    (etaf-telega-show-message id)))

(defun etaf-telega--read-date ()
  "Read a timestamp the client can jump to."
  (float-time
   (date-to-time
    (read-string "跳到日期（YYYY-MM-DD [HH:MM]）："
                 (format-time-string "%Y-%m-%d")))))

(defun etaf-telega-jump-date (date)
  "Jump to the message nearest before DATE, a timestamp (C-c g d)."
  (interactive (list (etaf-telega--read-date)))
  (let ((model (etaf-telega--model)))
    (unless (etaf-telega-model-chat model)
      (user-error "先打开一个对话"))
    (when-let* ((cur (or (etaf-telega--row-at 'message)
                         (etaf-telega-model-selected-id model))))
      (etaf-telega-model-push-jump model cur))
    (setq etaf-telega--jump-target t)
    (etaf-telega-backend-date-message etaf-telega--backend date)))

(defun etaf-telega--select-next-message (candidates)
  "Select the first CANDIDATE newer than the selected message."
  (let* ((model (etaf-telega--model))
         (current (etaf-telega-model-selected-id model))
         (target (or (cl-find-if (lambda (message)
                                   (> (or (plist-get message :id) 0)
                                      (or current 0)))
                                 candidates)
                     (car candidates))))
    (etaf-telega-show-message (plist-get target :id))))

(defun etaf-telega-next-unread-message ()
  "Select the next unread message in the open conversation (C-c g u)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (chat (etaf-telega-model-chat model))
         (last-read (or (and chat (plist-get chat :last-read)) 0))
         (candidates (cl-remove-if-not
                      (lambda (message)
                        (and (> (or (plist-get message :id) 0) last-read)
                             (not (plist-get message :outgoing))))
                      (etaf-telega-model-messages model))))
    (unless candidates (user-error "没有未读消息"))
    (etaf-telega--select-next-message candidates)))

(defun etaf-telega-next-mention ()
  "Select the next loaded message that mentions the account (C-c g m)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (username (plist-get (etaf-telega-model-me model) :username))
         (candidates
          (and (stringp username) (not (string-empty-p username))
               (let ((case-fold-search t)
                     (needle (regexp-quote (concat "@" username))))
                 (cl-remove-if-not
                  (lambda (message)
                    (string-match-p needle (or (plist-get message :text) "")))
                  (etaf-telega-model-messages model))))))
    (unless candidates (user-error "没有提及"))
    (etaf-telega--select-next-message candidates)))

(defun etaf-telega-next-outgoing ()
  "Select the next message sent by the account (C-c g o)."
  (interactive)
  (let* ((model (etaf-telega--model))
         (candidates (cl-remove-if-not (lambda (message)
                                         (plist-get message :outgoing))
                                       (etaf-telega-model-messages model))))
    (unless candidates (user-error "没有自己发送的消息"))
    (etaf-telega--select-next-message candidates)))

(defun etaf-telega-next-message ()
  "Move to the next message, or to the composer after the newest one."
  (interactive)
  (etaf-telega--move-message 1))

(defun etaf-telega-previous-message ()
  "Move to the previous message, loading older history at the top."
  (interactive)
  (etaf-telega--move-message -1))

(defun etaf-telega-jump-newest ()
  "Show the newest messages and select the newest one."
  (interactive)
  (let* ((model (etaf-telega--model))
         (newest (car (last (etaf-telega-model-messages model)))))
    (when (etaf-text-input-active-p (etaf-telega--runtime etaf-telega--buffer))
      (etaf-text-input-end t))
    (etaf-telega--show-newest)
    (when newest
      (etaf-telega-model-set-selected model (plist-get newest :id))
      (etaf-telega--focus-ref etaf-telega--buffer
                              (etaf-telega--ref 'message (plist-get newest :id))))))

(defun etaf-telega-select-filter (key)
  "Show the conversations of filter or folder KEY."
  (interactive
   (list (intern (completing-read "分组："
                                  (mapcar (lambda (entry) (symbol-name (car entry)))
                                          etaf-telega-filters)
                                  nil t))))
  (etaf-telega-model-set-filter (etaf-telega--model) key))

(defun etaf-telega--all-filter-keys (model)
  "Return ordered list of built-in filter keys plus synced Telegram folders."
  (append (mapcar #'car etaf-telega-filters)
          (mapcar (lambda (f) (cons 'folder (plist-get f :id)))
                  (etaf-telega-model-folders model))))

(defun etaf-telega--step-filter (delta)
  "Show the filter DELTA tabs away, staying at the strip's ends."
  (let* ((model (etaf-telega--model))
         (keys (etaf-telega--all-filter-keys model))
         (index (or (cl-position (etaf-telega-model-filter model)
                                 keys :test #'equal)
                    0))
         (next (+ index delta)))
    (when (< -1 next (length keys))
      (etaf-telega-select-filter (nth next keys)))))

(defun etaf-telega-next-filter ()
  "Show the next conversation filter (] on the list); the ends hold."
  (interactive)
  (etaf-telega--step-filter 1))

(defun etaf-telega-previous-filter ()
  "Show the previous conversation filter ([ on the list); the ends hold."
  (interactive)
  (etaf-telega--step-filter -1))

(defun etaf-telega-native (command)
  "Run Telega's COMMAND on the conversation or message under point."
  (interactive
   (let ((keys (if (eq (etaf-telega-model-screen (etaf-telega--model)) 'chat)
                   etaf-telega-chat-native-keys
                 etaf-telega-root-native-keys)))
     (list (intern (completing-read "Telega 命令："
                                    (delete-dups
                                     (mapcar (lambda (entry) (symbol-name (cdr entry)))
                                             keys))
                                    nil t)))))
  (let ((model (etaf-telega--model)))
    (if (eq (etaf-telega-model-screen model) 'chat)
        (let ((id (or (etaf-telega--row-at 'message)
                      (user-error "先把光标移到一条消息上"))))
          (etaf-telega-backend-native etaf-telega--backend command
                                      (plist-get (etaf-telega-model-chat model) :id)
                                      id))
      (etaf-telega-backend-native etaf-telega--backend command
                                  (or (etaf-telega--row-at 'chat)
                                      (etaf-telega-model-cursor model)
                                      (user-error "先把光标移到一个对话上"))))))

(defun etaf-telega-toggle-details ()
  "Show or hide the open conversation's details pane (C-c i)."
  (interactive)
  (let ((model (etaf-telega--model)))
    (unless (etaf-telega-model-chat model)
      (user-error "先打开一个对话"))
    (etaf-telega-model-set-details model (not (etaf-telega-model-details model)))))

(defun etaf-telega-reload-chat ()
  "Reload the open chat's newest history page."
  (interactive)
  (let ((chat (etaf-telega-model-chat (etaf-telega--model))))
    (unless chat (user-error "先选择一个对话"))
    (setq etaf-telega--history-end nil
          etaf-telega--older-pending nil
          etaf-telega--history-retries 0)
    (etaf-telega-backend-select etaf-telega--backend (plist-get chat :id))))

(provide 'etaf-telega-runtime)
;;; etaf-telega-runtime.el ends here
