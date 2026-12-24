;;; etaf-telega-backend-proto.el --- Backend protocol & safe TDLib helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Defines the `cl-defgeneric' capability contract implemented by both the
;; offline fake backend and the live Telega/TDLib backend, along with typed,
;; guard-checked TDLib accessor helpers shared across backend modules.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function telega-chat-get "telega-chat" (chat-id &optional offline-p))
(declare-function telega-chat-title "telega-chat" (chat &optional fmt-type no-badges))
(declare-function telega-chat-match-p "telega-chat" (chat chat-temex))
(declare-function telega-chat--info-locally "telega-chat" (chat))
(declare-function telega-msg-match-p "telega-msg" (msg msg-temex))
(declare-function telega-msg-content-text "telega-msg"
                  (msg &optional with-speech-recognition-p))
(declare-function telega-msg-sender-title "telega-msg" (msg-sender &rest args))
(declare-function telega-tl-str "telega-core" (obj &optional prop no-properties))
(declare-function telega-user-get "telega-user" (user-id &optional locally-p))
(declare-function telega-file--renew "telega-media" (place prop))

;;;; Safe TDLib / plist helpers

(defun etaf-telega-backend--telega-var (symbol)
  "Return the value of upstream Telega dynamic variable SYMBOL if bound, else nil."
  (and (boundp symbol) (symbol-value symbol)))

(defun etaf-telega-backend--plist-path (obj &rest keys)
  "Walk nested plist OBJ along KEYS, returning nil if any step is non-list."
  (let ((cur obj))
    (while (and keys (listp cur))
      (setq cur (plist-get cur (pop keys))))
    (if keys nil cur)))

(defun etaf-telega-backend-telega--plain-text (text &optional single-line)
  "Return TEXT stripped of foreign Emacs text properties, or \"\".
When SINGLE-LINE is non-nil, collapse line breaks into single spaces."
  (let ((clean (if (stringp text) (substring-no-properties text) "")))
    (if single-line
        (string-trim (replace-regexp-in-string "[\r\n]+" " " clean))
      clean)))

(defun etaf-telega-backend--tl-str (obj prop &optional no-properties)
  "Read string property PROP from TDLib plist OBJ safely, or nil."
  (when (listp obj)
    (let ((raw (plist-get obj prop)))
      (cond
       ((and (stringp raw) (fboundp 'telega-tl-str))
        (condition-case nil
            (telega-tl-str obj prop no-properties)
          ((wrong-type-argument args-out-of-range)
           (if no-properties (substring-no-properties raw) raw))))
       ((stringp raw)
        (if no-properties (substring-no-properties raw) raw))))))

(defun etaf-telega-backend--chat-get (chat-id &optional offline-p)
  "Return Telega chat object for CHAT-ID safely, or nil."
  (when (and (integerp chat-id) (fboundp 'telega-chat-get))
    (condition-case nil
        (telega-chat-get chat-id offline-p)
      ((wrong-type-argument void-variable cl-assertion-failed) nil))))

(defun etaf-telega-backend--user-get (user-id &optional locally-p)
  "Return Telega user object for USER-ID safely, or nil."
  (when (and (integerp user-id) (fboundp 'telega-user-get))
    (condition-case nil
        (telega-user-get user-id locally-p)
      ((wrong-type-argument void-variable cl-assertion-failed) nil))))

(defun etaf-telega-backend--chat-info-locally (chat)
  "Return Telega's local info plist for CHAT safely, or nil."
  (when (and (listp chat) (fboundp 'telega-chat--info-locally))
    (condition-case nil
        (telega-chat--info-locally chat)
      ((wrong-type-argument void-variable cl-assertion-failed) nil))))

(defun etaf-telega-backend--sender-title (sender)
  "Return display title string of Telega SENDER safely, or nil."
  (when (and (listp sender) (fboundp 'telega-msg-sender-title))
    (condition-case nil
        (telega-msg-sender-title sender)
      ((wrong-type-argument args-out-of-range void-variable) nil))))

(defun etaf-telega-backend--chat-title (chat &optional fmt-type no-badges)
  "Return display title string of Telega CHAT safely, or nil."
  (when (and (listp chat) (fboundp 'telega-chat-title))
    (condition-case nil
        (telega-chat-title chat fmt-type no-badges)
      ((wrong-type-argument args-out-of-range void-variable) nil))))

(defun etaf-telega-backend--content-text (msg)
  "Return plain content text of Telega MSG safely, or nil."
  (when (and (listp msg) (fboundp 'telega-msg-content-text))
    (condition-case nil
        (telega-msg-content-text msg)
      ((wrong-type-argument args-out-of-range void-variable) nil))))

(defun etaf-telega-backend--chat-match-p (chat temex)
  "Return non-nil when Telega CHAT matches TEMEX without signaling."
  (when (and (listp chat) (fboundp 'telega-chat-match-p))
    (condition-case nil
        (and (telega-chat-match-p chat temex) t)
      ((wrong-type-argument void-variable cl-assertion-failed) nil))))

(defun etaf-telega-backend--msg-match-p (msg temex)
  "Return non-nil when Telega MSG matches TEMEX without signaling."
  (when (and (listp msg) (fboundp 'telega-msg-match-p))
    (condition-case nil
        (and (telega-msg-match-p msg temex) t)
      ((wrong-type-argument void-variable cl-assertion-failed) nil))))

(defun etaf-telega-backend--file-renew (place prop)
  "Return refreshed Telega file object at PLACE's PROP safely, or nil."
  (when (and (listp place) (plist-get place prop) (fboundp 'telega-file--renew))
    (condition-case nil
        (telega-file--renew place prop)
      ((wrong-type-argument void-variable cl-assertion-failed) nil))))

;;;; Core capability generics

(cl-defgeneric etaf-telega-backend-start (backend callbacks)
  "Start BACKEND and report through CALLBACKS.  Return BACKEND.")

(cl-defgeneric etaf-telega-backend-select (backend chat-id)
  "Make CHAT-ID current in BACKEND and load its newest history page.")

(cl-defgeneric etaf-telega-backend-history (backend &key before limit)
  "Load a page older than BEFORE in BACKEND's selected chat.
BEFORE is the oldest loaded message id, or nil for the newest page.")

(cl-defgeneric etaf-telega-backend-around (backend message-id &key limit)
  "Load the page at MESSAGE-ID in BACKEND's selected chat.
The page arrives through the `:jump' callback, newest first.")

(cl-defgeneric etaf-telega-backend-date-message (backend date)
  "Load the message at DATE, a `float-time', in BACKEND's selected chat.
The message arrives through the `:jump' callback.")

(cl-defgeneric etaf-telega-backend-save-draft (backend chat-id text)
  "Store TEXT as CHAT-ID's draft through BACKEND; an empty TEXT clears it.")

(cl-defgeneric etaf-telega-backend-search-chats (backend query callback)
  "Search BACKEND's account for conversations matching QUERY.
CALLBACK receives a list of chat projections, including conversations the
account has not loaded into the list yet.  QUERY matching is the backend's
server-side search, not the client's local substring filter.")

(cl-defgeneric etaf-telega-backend-search-messages (backend query callback)
  "Search BACKEND's selected chat for messages matching QUERY.
CALLBACK receives message projections, newest first, including messages the
client has not loaded; QUERY matching is the backend's search.")

(cl-defgeneric etaf-telega-backend-pinned-message (backend chat-id callback)
  "Report CHAT-ID's newest pinned message id through CALLBACK.
CALLBACK receives the message id, or nil when the conversation has nothing
pinned.")

(cl-defgeneric etaf-telega-backend-send-file (backend chat-id kind path caption options)
  "Send the file at PATH to CHAT-ID through BACKEND as KIND.
KIND is `photo', `video', `voice' or `document'; CAPTION is the text shown
with it, OPTIONS are the send options of `etaf-telega-backend-send'.")

(cl-defgeneric etaf-telega-backend-cancel-upload (backend path)
  "Cancel BACKEND's pending upload of the file at PATH.")

(cl-defgeneric etaf-telega-backend-search-members (backend chat-id query callback)
  "Search CHAT-ID's members by QUERY through BACKEND.
CALLBACK receives member plists with `:id', `:name' and `:username'.")

(cl-defgeneric etaf-telega-backend-search-stickers (backend query callback)
  "Search stickers matching QUERY through BACKEND.
CALLBACK receives sticker plists with `:id', `:emoji', `:label', `:file-id',
`:thumb-id', `:thumb-width', `:thumb-height', `:width' and `:height'.")

(cl-defgeneric etaf-telega-backend-send-sticker (backend chat-id sticker)
  "Send STICKER, a picker item, to CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-send (backend text &optional reply-to options)
  "Send TEXT through BACKEND, replying to the message REPLY-TO when non-nil.
OPTIONS is a plist: `:silent', `:no-preview', `:at' and `:markdown'.")

(cl-defgeneric etaf-telega-backend-edit (backend message text)
  "Replace MESSAGE's text with TEXT through BACKEND.")

(cl-defgeneric etaf-telega-backend-read (backend message-ids)
  "Accept MESSAGE-IDS in BACKEND's selected chat as read.")

(cl-defgeneric etaf-telega-backend-react (backend message-id key)
  "Toggle reaction KEY on MESSAGE-ID in BACKEND's selected chat.
KEY is an emoji string or `custom:<id>' naming a custom emoji by its TDLib id.")

(cl-defgeneric etaf-telega-backend-media (backend message-id callback)
  "Fetch MESSAGE-ID's full media in BACKEND's selected chat.
CALLBACK receives (PROGRESS SOURCE); SOURCE is non-nil once local.")

(cl-defgeneric etaf-telega-backend-native (backend command chat-id &optional message-id)
  "Run BACKEND's interactive COMMAND on CHAT-ID, or on its MESSAGE-ID.
The command sees that chat or message as the one at point.")

(cl-defgeneric etaf-telega-backend-chat-candidates (backend)
  "Return conversations and contacts BACKEND offers by name.
Each item is a plist with `:id' and `:title'.")

(cl-defgeneric etaf-telega-backend-ensure-chat (backend id)
  "Make conversation ID available to open through BACKEND.")

(cl-defgeneric etaf-telega-backend-stop (backend)
  "Release BACKEND's connection without touching Telega's account data.")

;;;; Extended capability generics

(cl-defgeneric etaf-telega-backend-load-chats (backend &optional limit)
  "Request additional chats from BACKEND up to LIMIT.")

(cl-defgeneric etaf-telega-backend-chat-action (backend chat-id op &optional value)
  "Run first-class chat operation OP on CHAT-ID through BACKEND.
OP is `toggle-pin', `toggle-muted', `toggle-archive', `toggle-read',
`typing', `leave' or `delete'.  VALUE carries optional arguments.")

(cl-defgeneric etaf-telega-backend-search-public-chats (backend query callback)
  "Search public chats matching QUERY; pass projections to CALLBACK.")

(cl-defgeneric etaf-telega-backend-search-global-messages (backend query callback)
  "Search messages matching QUERY across all chats.
CALLBACK receives plists with `:chat-id', `:chat-title' and `:message'.")

(cl-defgeneric etaf-telega-backend-search-messages-filtered
    (backend query filter callback)
  "Search the selected chat for QUERY constrained by FILTER.
FILTER is `all', `photo', `video', `file', `link', `voice', `audio'
or `pinned'.")

(cl-defgeneric etaf-telega-backend-pinned-messages (backend chat-id callback)
  "Report CHAT-ID's pinned messages (projections, newest first) to CALLBACK.")

(cl-defgeneric etaf-telega-backend-forward
    (backend from-chat-id message-ids to-chat-id &optional send-copy)
  "Forward MESSAGE-IDS from FROM-CHAT-ID to TO-CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-delete (backend chat-id message-ids &optional revoke)
  "Delete MESSAGE-IDS in CHAT-ID through BACKEND; REVOKE removes for everyone.")

(cl-defgeneric etaf-telega-backend-pin (backend chat-id message-id unpin-p &optional silent)
  "Pin or unpin MESSAGE-ID in CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-message-link (backend chat-id message-id callback)
  "Resolve MESSAGE-ID's shareable link in CHAT-ID and pass it to CALLBACK.")

(cl-defgeneric etaf-telega-backend-translate
    (backend chat-id message-id language callback)
  "Translate MESSAGE-ID in CHAT-ID to LANGUAGE and pass the text to CALLBACK.")

(cl-defgeneric etaf-telega-backend-vote-poll (backend chat-id message-id option-ids)
  "Submit OPTION-IDS (list of 0-based indices, or nil to retract) on a poll.")

(cl-defgeneric etaf-telega-backend-stop-poll (backend chat-id message-id)
  "Close the poll in MESSAGE-ID of CHAT-ID.")

(cl-defgeneric etaf-telega-backend-send-poll (backend chat-id question options &optional opts)
  "Send a poll with QUESTION and OPTIONS strings to CHAT-ID.
OPTS is a plist with `:anonymous' and `:multiple'.")

(cl-defgeneric etaf-telega-backend-callback-query
    (backend chat-id message-id data callback)
  "Send inline keyboard callback DATA for MESSAGE-ID.
CALLBACK receives the server answer string.")

(cl-defgeneric etaf-telega-backend-thread (backend chat-id message-id callback)
  "Load comment thread around MESSAGE-ID in CHAT-ID.
CALLBACK receives message projections.")

(cl-defgeneric etaf-telega-backend-topics (backend chat-id callback)
  "Load forum topics of CHAT-ID; CALLBACK receives topic plists.")

(cl-defgeneric etaf-telega-backend-topic-history
    (backend chat-id topic-id &key before limit callback)
  "Load messages in CHAT-ID's TOPIC-ID older than BEFORE.
CALLBACK receives message projections.")

(cl-defgeneric etaf-telega-backend-scheduled (backend chat-id callback)
  "Load scheduled messages of CHAT-ID; CALLBACK receives message projections.")

(cl-defgeneric etaf-telega-backend-saved-animations (backend callback)
  "Load saved animations/GIFs; CALLBACK receives animation plists.")

(cl-defgeneric etaf-telega-backend-send-animation (backend chat-id animation)
  "Send saved ANIMATION to CHAT-ID through BACKEND.")

(cl-defgeneric etaf-telega-backend-bot-commands (backend chat-id callback)
  "Load bot commands available in CHAT-ID.
CALLBACK receives `(:command :description)' plists.")

(cl-defgeneric etaf-telega-backend-saved-chat-id (backend)
  "Return the Saved Messages chat id for BACKEND, or nil.")

(cl-defgeneric etaf-telega-backend-open-link (backend url callback)
  "Resolve Telegram link URL (`t.me/...').
CALLBACK receives a `(:chat-id :message-id :status)' plist.")

(provide 'etaf-telega-backend-proto)
;;; etaf-telega-backend-proto.el ends here
