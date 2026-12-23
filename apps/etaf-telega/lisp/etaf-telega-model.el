;;; etaf-telega-model.el --- State of etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The model owns plain data and reactive sources.  It never touches a buffer,
;; the network or storage; views read the refs and commands mutate them.
;; Chats and messages are plain plists so a backend can replace a record
;; without depending on any mutable object identity.
;;
;; Besides status, chats, history, the draft and the shown screen (the
;; conversation list `root' or the open `chat'), the model mirrors what Telega
;; keeps in point and its input prompt: the conversation and message under
;; point (`:cursor', `:selected') and the composer's compose state, which is
;; either a reply to, or an edit of, one message.
;;
;; The shell's own presentation state lives here too: the list search (its
;; query, whether search is shown, the kind tab and the recently opened
;; results), the in-chat message search, the details pane switch and the
;; list pane width the reader dragged.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)

(declare-function etaf-telega-open "etaf-telega" ())

(defun etaf-telega-model ()
  "Create the application model."
  (list :status (etaf-ref "正在连接 Telegram…" :name 'etaf-telega-status)
        :me (etaf-ref nil :name 'etaf-telega-me)
        :chats (etaf-ref nil :name 'etaf-telega-chats)
        :chat (etaf-ref nil :name 'etaf-telega-chat)
        :messages (etaf-ref nil :name 'etaf-telega-messages)
        :selected (etaf-ref nil :name 'etaf-telega-selected)
        :compose (etaf-ref nil :name 'etaf-telega-compose)
        :cursor (etaf-ref nil :name 'etaf-telega-cursor)
        :filter (etaf-ref 'main :name 'etaf-telega-filter)
        :draft (etaf-ref "" :name 'etaf-telega-draft)
        :screen (etaf-ref 'root :name 'etaf-telega-screen)
        :viewer (etaf-ref nil :name 'etaf-telega-viewer)
        :search (etaf-ref "" :name 'etaf-telega-search)
        :searching (etaf-ref nil :name 'etaf-telega-searching)
        :search-kind (etaf-ref 'all :name 'etaf-telega-search-kind)
        :search-results (etaf-ref nil :name 'etaf-telega-search-results)
        :recent (etaf-ref nil :name 'etaf-telega-recent)
        :chat-search (etaf-ref nil :name 'etaf-telega-chat-search)
        :chat-search-results (etaf-ref nil :name 'etaf-telega-chat-search-results)
        :details (etaf-ref nil :name 'etaf-telega-details)
        :list-width (etaf-ref nil :name 'etaf-telega-list-width)
        :send-silent (etaf-ref nil :name 'etaf-telega-send-silent)
        :send-no-preview (etaf-ref nil :name 'etaf-telega-send-no-preview)
        :send-at (etaf-ref nil :name 'etaf-telega-send-at)
        :send-markdown (etaf-ref nil :name 'etaf-telega-send-markdown)
        :upload (etaf-ref nil :name 'etaf-telega-upload)
        :popover (etaf-ref nil :name 'etaf-telega-popover)
        :folders (etaf-ref nil :name 'etaf-telega-folders)
        :sort (etaf-ref 'default :name 'etaf-telega-sort)
        :sort-invert (etaf-ref nil :name 'etaf-telega-sort-invert)
        :actions (etaf-ref nil :name 'etaf-telega-actions)
        :search-messages (etaf-ref nil :name 'etaf-telega-search-messages)
        :chat-filter (etaf-ref 'all :name 'etaf-telega-chat-filter)
        :pinned-messages (etaf-ref nil :name 'etaf-telega-pinned-messages)
        :pinned-index (etaf-ref 0 :name 'etaf-telega-pinned-index)
        :topics (etaf-ref nil :name 'etaf-telega-topics)
        :topic (etaf-ref nil :name 'etaf-telega-topic)
        :thread (etaf-ref nil :name 'etaf-telega-thread)
        :scheduled (etaf-ref nil :name 'etaf-telega-scheduled)
        :marks (etaf-ref nil :name 'etaf-telega-marks)
        :revealed-spoilers (etaf-ref nil :name 'etaf-telega-revealed-spoilers)
        :translations (etaf-ref nil :name 'etaf-telega-translations)
        :details-tab (etaf-ref 'overview :name 'etaf-telega-details-tab)
        :details-members (etaf-ref nil :name 'etaf-telega-details-members)
        :details-items (etaf-ref nil :name 'etaf-telega-details-items)
        :jump-stack (etaf-ref nil :name 'etaf-telega-jump-stack)
        :bot-commands (etaf-ref nil :name 'etaf-telega-bot-commands)
        :last-unmuted-unread nil))

(defun etaf-telega-model-screen (model)
  "Return MODEL's shown screen, `root' or `chat'."
  (etaf-value (plist-get model :screen)))

(defun etaf-telega-model-set-screen (model screen)
  "Show SCREEN, `root' or `chat', in MODEL."
  (setf (etaf-value (plist-get model :screen)) screen))

(defun etaf-telega-model-status (model)
  "Return MODEL's connection status."
  (etaf-value (plist-get model :status)))

(defun etaf-telega-model-me (model)
  "Return MODEL's own account projection."
  (etaf-value (plist-get model :me)))

(defun etaf-telega-model-chats (model)
  "Return MODEL's chat projections."
  (etaf-value (plist-get model :chats)))

(defun etaf-telega-model-chat (model)
  "Return MODEL's selected chat projection."
  (etaf-value (plist-get model :chat)))

(defun etaf-telega-model-messages (model)
  "Return MODEL's messages for the selected chat."
  (etaf-value (plist-get model :messages)))

(defun etaf-telega-model-draft (model)
  "Return MODEL's composer text."
  (etaf-value (plist-get model :draft)))

(defun etaf-telega-model-selected-id (model)
  "Return MODEL's selected message id, or nil."
  (etaf-value (plist-get model :selected)))

(defun etaf-telega-model-compose (model)
  "Return MODEL's compose state, a plist with `:kind' and `:target'."
  (etaf-value (plist-get model :compose)))

(defun etaf-telega-model-cursor (model)
  "Return MODEL's selected conversation id in the chat list."
  (etaf-value (plist-get model :cursor)))

(defun etaf-telega-model-set-cursor (model id)
  "Select the conversation with ID in MODEL's chat list."
  (setf (etaf-value (plist-get model :cursor)) id))

(defun etaf-telega-model-filter (model)
  "Return MODEL's active chat filter key."
  (or (etaf-value (plist-get model :filter)) 'main))

(defun etaf-telega-model-set-filter (model key)
  "Set MODEL's active chat filter to KEY."
  (setf (etaf-value (plist-get model :filter)) key))

(defun etaf-telega-model-message-by-id (model id)
  "Return MODEL's message with ID, or nil."
  (cl-find id (etaf-telega-model-messages model)
           :key (lambda (message) (plist-get message :id)) :test #'equal))

(defun etaf-telega-model-set-status (model status)
  "Set MODEL's STATUS."
  (setf (etaf-value (plist-get model :status)) status))

(defun etaf-telega-model-set-me (model me)
  "Set MODEL's account projection ME."
  (setf (etaf-value (plist-get model :me)) me))

(defun etaf-telega--sync-activity (model chats)
  "Publish unread Telegram summary from CHATS to the ETAF Live Activity protocol."
  (let ((total 0)
        (unmuted 0)
        (top nil)
        (prev-unmuted (plist-get model :last-unmuted-unread)))
    (dolist (chat chats)
      (let* ((raw-count (or (plist-get chat :unread) 0))
             (count (if (and (<= raw-count 0) (plist-get chat :marked-unread))
                        1 raw-count)))
        (when (and (> count 0) (not (plist-get chat :archived)))
          (setq total (+ total count))
          (unless (plist-get chat :muted)
            (setq unmuted (+ unmuted count))
            (unless top (setq top chat)))
          (unless top (setq top chat)))))
    (if (<= total 0)
        (when (etaf-activity-get 'etaf-telega)
          (etaf-activity-remove 'etaf-telega))
      (let* ((raw-title (or (and top (plist-get top :title)) "Telegram"))
             (raw-preview (or (and top (plist-get top :preview)) ""))
             (top-title (string-trim (car (split-string (format "%s" raw-title) "\n"))))
             (top-preview (string-trim (car (split-string (format "%s" raw-preview) "\n"))))
             (subtitle (if (not (string-empty-p top-preview))
                           (format "%s: %s" top-title top-preview)
                         top-title)))
        (etaf-activity-publish
         'etaf-telega
         (list
          :app 'etaf-telega
          :kind 'inbox
          :priority 62
          :state 'active
          :icon "✉"
          :title (format "Telegram · %d 条未读" total)
          :subtitle subtitle
          :compact (format "TG %d 未读" total)
          :open (lambda ()
                  (when (fboundp 'etaf-telega-open)
                    (etaf-telega-open)))))
        (when (and (integerp prev-unmuted) (> unmuted prev-unmuted))
          (etaf-notify
           top-title
           :app 'etaf-telega
           :group 'etaf-telega
           :variant 'info
           :detail (if (string-empty-p top-preview)
                       (format "共 %d 条未读消息" total)
                     top-preview)
           :ttl 6.0
           :actions (list (list :id 'open :label "查看消息" :primary t
                                :fn (lambda ()
                                      (when (fboundp 'etaf-telega-open)
                                        (etaf-telega-open)))))))))
    (setf (plist-get model :last-unmuted-unread) unmuted)))

(defun etaf-telega-model-set-chats (model chats)
  "Replace MODEL's chats with CHATS.
A chat whose projection is unchanged keeps its previous record, so only the
rows of chats that really changed render again.  The list cursor keeps its
conversation when it is still present and falls back to the newest one."
  (let* ((old (make-hash-table :test #'equal))
         (current (etaf-telega-model-cursor model)))
    (dolist (chat (etaf-telega-model-chats model))
      (puthash (plist-get chat :id) chat old))
    (setq chats (mapcar (lambda (chat)
                          (let ((previous (gethash (plist-get chat :id) old)))
                            (if (equal previous chat) previous chat)))
                        chats))
    (etaf-batch
      (unless (equal chats (etaf-telega-model-chats model))
        (setf (etaf-value (plist-get model :chats)) chats))
      (setf (etaf-value (plist-get model :cursor))
            (if (and current
                     (cl-find current chats
                              :key (lambda (chat) (plist-get chat :id))
                              :test #'equal))
                current
              (and chats (plist-get (car chats) :id)))))
    (etaf-telega--sync-activity model chats)))

(defun etaf-telega-model-select (model chat)
  "Select CHAT in MODEL.
The loaded history, message selection, compose state and chat-scoped
overlays clear until the backend reports the chat's messages."
  (etaf-batch
    (setf (etaf-value (plist-get model :chat)) chat
          (etaf-value (plist-get model :messages)) nil
          (etaf-value (plist-get model :selected)) nil
          (etaf-value (plist-get model :compose)) nil
          (etaf-value (plist-get model :marks)) nil
          (etaf-value (plist-get model :pinned-messages)) nil
          (etaf-value (plist-get model :pinned-index)) 0
          (etaf-value (plist-get model :topics)) nil
          (etaf-value (plist-get model :topic)) nil
          (etaf-value (plist-get model :thread)) nil
          (etaf-value (plist-get model :scheduled)) nil
          (etaf-value (plist-get model :chat-filter)) 'all
          (etaf-value (plist-get model :jump-stack)) nil
          (etaf-value (plist-get model :bot-commands)) nil
          (etaf-value (plist-get model :details-tab)) 'overview
          (etaf-value (plist-get model :details-members)) nil
          (etaf-value (plist-get model :details-items)) nil)))

(defun etaf-telega-model-reset-messages (model messages)
  "Replace MODEL's loaded history directly with MESSAGES, oldest first."
  (setf (etaf-value (plist-get model :messages))
        (etaf-telega--merge-messages nil messages)))

(defun etaf-telega--merge-messages (old new)
  "Return OLD and NEW merged by message id, oldest first.
NEW wins for an id both lists carry, so a refresh replaces an edited
message instead of keeping the stale copy."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (message (append old new))
      (when-let* ((id (plist-get message :id)))
        (puthash id message table)))
    (sort (hash-table-values table)
          (lambda (left right)
            (< (or (plist-get left :id) 0)
               (or (plist-get right :id) 0))))))

(defun etaf-telega-model-set-messages (model messages)
  "Merge MESSAGES into MODEL's loaded history.
A refresh that reports only part of the cached history must not drop
already loaded pages, so pages merge by id."
  (setf (etaf-value (plist-get model :messages))
        (etaf-telega--merge-messages (etaf-telega-model-messages model) messages)))

(defun etaf-telega-model-set-selected (model id)
  "Select the message with ID in MODEL."
  (setf (etaf-value (plist-get model :selected)) id))

(defun etaf-telega-model-viewer (model)
  "Return MODEL's open media viewer state, a plist, or nil."
  (etaf-value (plist-get model :viewer)))

(defun etaf-telega-model-set-viewer (model viewer)
  "Set MODEL's media VIEWER state; nil closes the viewer."
  (setf (etaf-value (plist-get model :viewer)) viewer))

(defun etaf-telega-model-set-compose (model compose)
  "Set MODEL's compose state to COMPOSE, a `(:kind :target)' plist or nil."
  (setf (etaf-value (plist-get model :compose)) compose))

(defun etaf-telega-model-prepend-messages (model messages)
  "Prepend older MESSAGES, in reading order, to MODEL's history.
Overlapping pages merge by id."
  (when messages
    (setf (etaf-value (plist-get model :messages))
          (etaf-telega--merge-messages
           (etaf-telega-model-messages model) messages))))

(defun etaf-telega-model-append-message (model message)
  "Append MESSAGE to MODEL's message list.
A message whose non-nil id is already present replaces its earlier copy, so a
confirmation delivered twice still shows once."
  (let* ((id (plist-get message :id))
         (messages (etaf-telega-model-messages model)))
    (setf (etaf-value (plist-get model :messages))
          (if (and id (cl-find id messages
                               :key (lambda (item) (plist-get item :id))
                               :test #'equal))
              (cl-mapcar (lambda (existing)
                           (if (equal (plist-get existing :id) id)
                               message existing))
                         messages)
            (append messages (list message))))))

(defun etaf-telega-model-replace-message (model message)
  "Replace MODEL's message with MESSAGE's id."
  (when-let* ((id (plist-get message :id)))
    (setf (etaf-value (plist-get model :messages))
          (cl-mapcar (lambda (existing)
                       (if (equal (plist-get existing :id) id)
                           message existing))
                     (etaf-telega-model-messages model)))
    (when-let* ((thread (etaf-telega-model-thread model)))
      (let* ((root (plist-get thread :root))
             (msgs (plist-get thread :messages))
             (new-root (if (equal (plist-get root :id) id) message root))
             (new-msgs (cl-mapcar (lambda (existing)
                                    (if (equal (plist-get existing :id) id)
                                        message existing))
                                  msgs)))
        (unless (and (equal new-root root) (equal new-msgs msgs))
          (etaf-telega-model-set-thread
           model (list :root new-root :messages new-msgs)))))))

(defun etaf-telega-model-remove-message (model id)
  "Remove the message with ID from MODEL.
The selection moves to the nearest remaining message."
  (let* ((messages (etaf-telega-model-messages model))
         (index (cl-position id messages :key (lambda (item) (plist-get item :id))
                             :test #'equal))
         (rest (cl-remove id messages :key (lambda (item) (plist-get item :id))
                          :test #'equal)))
    (setf (etaf-value (plist-get model :messages)) rest)
    (when (member id (etaf-telega-model-marks model))
      (etaf-telega-model-set-marks model (remove id (etaf-telega-model-marks model))))
    (when-let* ((thread (etaf-telega-model-thread model)))
      (let ((new-msgs (cl-remove id (plist-get thread :messages)
                                 :key (lambda (item) (plist-get item :id))
                                 :test #'equal)))
        (unless (equal new-msgs (plist-get thread :messages))
          (etaf-telega-model-set-thread
           model (list :root (plist-get thread :root) :messages new-msgs)))))
    (when (equal (etaf-telega-model-selected-id model) id)
      (setf (etaf-value (plist-get model :selected))
            (and rest (plist-get (nth (min (max 0 (1- (or index 0)))
                                          (1- (length rest)))
                                      rest)
                                 :id))))))

(defun etaf-telega-model-set-draft (model text)
  "Set MODEL's composer draft to TEXT."
  (setf (etaf-value (plist-get model :draft)) text))

(defun etaf-telega-model-chat-by-id (model id)
  "Return MODEL's chat projection with ID, or nil."
  (cl-find id (etaf-telega-model-chats model)
           :key (lambda (chat) (plist-get chat :id)) :test #'equal))

(defconst etaf-telega-model--recent-limit 12
  "Most recently opened search results the model remembers.")

(defun etaf-telega-model-searching (model)
  "Return non-nil while MODEL shows the list search."
  (etaf-value (plist-get model :searching)))

(defun etaf-telega-model-search (model)
  "Return MODEL's list search query."
  (or (etaf-value (plist-get model :search)) ""))

(defun etaf-telega-model-set-search (model searching &optional query)
  "Show the list search in MODEL when SEARCHING, with QUERY.
Leaving search clears the query, kind tab and global message results."
  (etaf-batch
    (setf (etaf-value (plist-get model :searching)) (and searching t))
    (setf (etaf-value (plist-get model :search)) (if searching (or query "") ""))
    (unless searching
      (setf (etaf-value (plist-get model :search-kind)) 'all)
      (setf (etaf-value (plist-get model :search-messages)) nil))))

(defun etaf-telega-model-set-search-kind (model kind)
  "Narrow MODEL's search results to chats of KIND, or `all'."
  (setf (etaf-value (plist-get model :search-kind)) kind))

(defun etaf-telega-model-search-results (model)
  "Return MODEL's backend-side search results."
  (etaf-value (plist-get model :search-results)))

(defun etaf-telega-model-set-search-results (model chats)
  "Set MODEL's backend-side search results to CHATS."
  (setf (etaf-value (plist-get model :search-results)) chats))

(defun etaf-telega-model-recent (model)
  "Return MODEL's recently opened search result ids, newest first."
  (etaf-value (plist-get model :recent)))

(defun etaf-telega-model-add-recent (model id)
  "Record chat ID as MODEL's most recently opened search result."
  (setf (etaf-value (plist-get model :recent))
        (seq-take (cons id (remove id (etaf-telega-model-recent model)))
                  etaf-telega-model--recent-limit)))

(defun etaf-telega-model-clear-recent (model)
  "Forget MODEL's recently opened search results."
  (setf (etaf-value (plist-get model :recent)) nil))

(defun etaf-telega-model-chat-search (model)
  "Return MODEL's in-chat search query, or nil while it is closed."
  (etaf-value (plist-get model :chat-search)))

(defun etaf-telega-model-set-chat-search (model query)
  "Open MODEL's in-chat search with QUERY, or close it when QUERY is nil."
  (setf (etaf-value (plist-get model :chat-search)) query))

(defun etaf-telega-model-set-chat-search-results (model messages)
  "Set MODEL's backend-side message-search results to MESSAGES."
  (setf (etaf-value (plist-get model :chat-search-results)) messages))

(defun etaf-telega-model-details (model)
  "Return non-nil while MODEL shows the chat details pane."
  (etaf-value (plist-get model :details)))

(defun etaf-telega-model-set-details (model shown)
  "Show MODEL's chat details pane when SHOWN."
  (setf (etaf-value (plist-get model :details)) (and shown t)))

(defun etaf-telega-model-set-list-width (model pixels)
  "Set MODEL's list pane width to PIXELS, or nil for the default."
  (setf (etaf-value (plist-get model :list-width)) pixels))

(defun etaf-telega-model-send-options (model)
  "Return MODEL's pending send options as a plist.
Keys are `:silent', `:no-preview', `:at' (a timestamp) and `:markdown'."
  (list :silent (etaf-value (plist-get model :send-silent))
        :no-preview (etaf-value (plist-get model :send-no-preview))
        :at (etaf-value (plist-get model :send-at))
        :markdown (etaf-value (plist-get model :send-markdown))))

(defun etaf-telega-model-set-send-option (model key value)
  "Set MODEL's send option KEY to VALUE.
KEY is `silent', `no-preview', `at' or `markdown'."
  (let ((ref (pcase key
               ('silent (plist-get model :send-silent))
               ('no-preview (plist-get model :send-no-preview))
               ('at (plist-get model :send-at))
               ('markdown (plist-get model :send-markdown))
               (_ (error "Unknown send option %S" key)))))
    (setf (etaf-value ref) value)))

(defun etaf-telega-model-upload (model)
  "Return MODEL's pending file upload, a (:path :name :progress) plist, or nil."
  (etaf-value (plist-get model :upload)))

(defun etaf-telega-model-set-upload (model upload)
  "Set MODEL's pending file UPLOAD plist, or nil when none is running."
  (setf (etaf-value (plist-get model :upload)) upload))

(defun etaf-telega-model-popover (model)
  "Return MODEL's composer popover, a (:kind :title :items :index) plist, or nil."
  (etaf-value (plist-get model :popover)))

(defun etaf-telega-model-set-popover (model popover)
  "Set MODEL's composer POPOVER plist, or nil to close it."
  (setf (etaf-value (plist-get model :popover)) popover))

(defun etaf-telega-model-folders (model)
  "Return MODEL's synced Telegram chat folders."
  (etaf-value (plist-get model :folders)))

(defun etaf-telega-model-set-folders (model folders)
  "Set MODEL's Telegram chat FOLDERS."
  (setf (etaf-value (plist-get model :folders)) folders))

(defun etaf-telega-model-sort (model)
  "Return MODEL's chat sort key (`default', `unread', `title' or `members')."
  (or (etaf-value (plist-get model :sort)) 'default))

(defun etaf-telega-model-set-sort (model key &optional invert)
  "Set MODEL's chat sort KEY and INVERT flag."
  (etaf-batch
    (setf (etaf-value (plist-get model :sort)) (or key 'default))
    (setf (etaf-value (plist-get model :sort-invert)) (and invert t))))

(defun etaf-telega-model-sort-invert (model)
  "Return non-nil when MODEL's chat sort order is inverted."
  (etaf-value (plist-get model :sort-invert)))

(defun etaf-telega-model-actions (model)
  "Return MODEL's chat action alist mapping CHAT-ID to an action label."
  (etaf-value (plist-get model :actions)))

(defun etaf-telega-model-chat-action (model chat-id)
  "Return the active typing/uploading label for CHAT-ID in MODEL, or nil."
  (cdr (assoc chat-id (etaf-telega-model-actions model))))

(defun etaf-telega-model-set-chat-action (model chat-id label)
  "Set CHAT-ID's live action LABEL in MODEL; nil clears it."
  (let* ((alist (cl-remove chat-id (etaf-telega-model-actions model)
                           :key #'car :test #'equal))
         (next (if (and (stringp label) (not (string-empty-p label)))
                   (cons (cons chat-id label) alist)
                 alist)))
    (setf (etaf-value (plist-get model :actions)) next)))

(defun etaf-telega-model-search-messages (model)
  "Return MODEL's global message search results."
  (etaf-value (plist-get model :search-messages)))

(defun etaf-telega-model-set-search-messages (model results)
  "Set MODEL's global message search RESULTS."
  (setf (etaf-value (plist-get model :search-messages)) results))

(defun etaf-telega-model-chat-filter (model)
  "Return MODEL's in-chat media filter key."
  (or (etaf-value (plist-get model :chat-filter)) 'all))

(defun etaf-telega-model-set-chat-filter (model filter)
  "Set MODEL's in-chat media FILTER key."
  (setf (etaf-value (plist-get model :chat-filter)) (or filter 'all)))

(defun etaf-telega-model-pinned-messages (model)
  "Return MODEL's pinned message projections for the open chat."
  (etaf-value (plist-get model :pinned-messages)))

(defun etaf-telega-model-set-pinned-messages (model messages)
  "Set MODEL's pinned MESSAGES for the open chat."
  (etaf-batch
    (setf (etaf-value (plist-get model :pinned-messages)) messages)
    (setf (etaf-value (plist-get model :pinned-index)) 0)))

(defun etaf-telega-model-pinned-index (model)
  "Return MODEL's active pinned banner index."
  (or (etaf-value (plist-get model :pinned-index)) 0))

(defun etaf-telega-model-set-pinned-index (model index)
  "Set MODEL's active pinned banner INDEX."
  (setf (etaf-value (plist-get model :pinned-index)) index))

(defun etaf-telega-model-topics (model)
  "Return MODEL's forum topics for the open chat."
  (etaf-value (plist-get model :topics)))

(defun etaf-telega-model-set-topics (model topics)
  "Set MODEL's forum TOPICS for the open chat."
  (setf (etaf-value (plist-get model :topics)) topics))

(defun etaf-telega-model-topic (model)
  "Return MODEL's selected forum topic plist, or nil for all topics."
  (etaf-value (plist-get model :topic)))

(defun etaf-telega-model-set-topic (model topic)
  "Set MODEL's selected forum TOPIC plist, or nil for all topics."
  (setf (etaf-value (plist-get model :topic)) topic))

(defun etaf-telega-model-thread (model)
  "Return MODEL's open comment thread `(:root :messages)' plist, or nil."
  (etaf-value (plist-get model :thread)))

(defun etaf-telega-model-set-thread (model thread)
  "Set MODEL's open comment THREAD plist, or nil to close."
  (setf (etaf-value (plist-get model :thread)) thread))

(defun etaf-telega-model-scheduled (model)
  "Return MODEL's scheduled messages view plist, or nil when inactive."
  (etaf-value (plist-get model :scheduled)))

(defun etaf-telega-model-set-scheduled (model scheduled)
  "Set MODEL's SCHEDULED view plist, or nil to leave scheduled mode."
  (setf (etaf-value (plist-get model :scheduled)) scheduled))

(defun etaf-telega-model-marks (model)
  "Return MODEL's marked message ids in the open chat."
  (etaf-value (plist-get model :marks)))

(defun etaf-telega-model-set-marks (model ids)
  "Set MODEL's marked message IDS."
  (setf (etaf-value (plist-get model :marks)) ids))

(defun etaf-telega-model-toggle-mark (model id)
  "Toggle message ID in MODEL's marked set and return the new marks list."
  (let* ((marks (etaf-telega-model-marks model))
         (next (if (member id marks)
                   (remove id marks)
                 (append marks (list id)))))
    (etaf-telega-model-set-marks model next)
    next))

(defun etaf-telega-model-spoiler-revealed-p (model id)
  "Return non-nil when message ID's spoilers are revealed in MODEL."
  (and (member id (etaf-value (plist-get model :revealed-spoilers))) t))

(defun etaf-telega-model-toggle-spoiler (model id)
  "Toggle spoiler visibility for message ID in MODEL."
  (let* ((ids (etaf-value (plist-get model :revealed-spoilers)))
         (next (if (member id ids) (remove id ids) (cons id ids))))
    (setf (etaf-value (plist-get model :revealed-spoilers)) next)
    (and (member id next) t)))

(defun etaf-telega-model-translation (model id)
  "Return translation entry `(:text :shown)' for message ID in MODEL, or nil."
  (cdr (assoc id (etaf-value (plist-get model :translations)))))

(defun etaf-telega-model-set-translation (model id text &optional shown)
  "Store translation TEXT for message ID in MODEL with SHOWN visibility."
  (let* ((alist (cl-remove id (etaf-value (plist-get model :translations))
                           :key #'car :test #'equal))
         (entry (list :text text :shown (if (null shown) t shown))))
    (setf (etaf-value (plist-get model :translations))
          (cons (cons id entry) alist))
    entry))

(defun etaf-telega-model-toggle-translation (model id)
  "Toggle visibility of an existing translation for message ID in MODEL."
  (when-let* ((entry (etaf-telega-model-translation model id)))
    (let* ((alist (cl-remove id (etaf-value (plist-get model :translations))
                             :key #'car :test #'equal))
           (next (list :text (plist-get entry :text)
                       :shown (not (plist-get entry :shown)))))
      (setf (etaf-value (plist-get model :translations))
            (cons (cons id next) alist))
      next)))

(defun etaf-telega-model-details-tab (model)
  "Return MODEL's active details pane tab."
  (or (etaf-value (plist-get model :details-tab)) 'overview))

(defun etaf-telega-model-set-details-tab (model tab)
  "Set MODEL's active details pane TAB."
  (setf (etaf-value (plist-get model :details-tab)) (or tab 'overview)))

(defun etaf-telega-model-details-members (model)
  "Return MODEL's loaded members list for the details pane."
  (etaf-value (plist-get model :details-members)))

(defun etaf-telega-model-set-details-members (model members)
  "Set MODEL's details pane MEMBERS list."
  (setf (etaf-value (plist-get model :details-members)) members))

(defun etaf-telega-model-details-items (model)
  "Return MODEL's loaded media/file/link messages for the details pane."
  (etaf-value (plist-get model :details-items)))

(defun etaf-telega-model-set-details-items (model items)
  "Set MODEL's details pane ITEMS list."
  (setf (etaf-value (plist-get model :details-items)) items))

(defun etaf-telega-model-jump-stack (model)
  "Return MODEL's message jump history stack."
  (etaf-value (plist-get model :jump-stack)))

(defun etaf-telega-model-push-jump (model id)
  "Push message ID onto MODEL's jump-back stack."
  (when id
    (let ((stack (etaf-telega-model-jump-stack model)))
      (unless (equal (car stack) id)
        (setf (etaf-value (plist-get model :jump-stack))
              (seq-take (cons id stack) 24))))))

(defun etaf-telega-model-pop-jump (model)
  "Pop and return the top message id from MODEL's jump-back stack, or nil."
  (let ((stack (etaf-telega-model-jump-stack model)))
    (when stack
      (setf (etaf-value (plist-get model :jump-stack)) (cdr stack))
      (car stack))))

(defun etaf-telega-model-bot-commands (model)
  "Return MODEL's bot commands for the open chat."
  (etaf-value (plist-get model :bot-commands)))

(defun etaf-telega-model-set-bot-commands (model commands)
  "Set MODEL's bot COMMANDS for the open chat."
  (setf (etaf-value (plist-get model :bot-commands)) commands))

(defun etaf-telega-model-mark-outbox-read (model up-to-id)
  "Mark MODEL's outgoing messages up to UP-TO-ID as read."
  (when (and (numberp up-to-id) (> up-to-id 0))
    (let* ((changed nil)
           (next
            (mapcar
            (lambda (msg)
              (if (and (plist-get msg :outgoing)
                       (not (plist-get msg :read))
                       (numberp (plist-get msg :id))
                       (<= (plist-get msg :id) up-to-id))
                  (progn
                    (setq changed t)
                    (let ((copy (copy-sequence msg)))
                      (setq copy (plist-put copy :read t))
                      (setq copy (plist-put copy :sending nil))
                      copy))
                msg))
            (etaf-telega-model-messages model))))
      (when changed
        (setf (etaf-value (plist-get model :messages)) next)))))

(provide 'etaf-telega-model)
;;; etaf-telega-model.el ends here
