;;; etaf-telega-backend.el --- Telegram backends for etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Facade aggregating the `etaf-telega' backend capability contract and both
;; implementations (offline fake backend and live Telega/TDLib backend):
;;
;;   - `etaf-telega-backend-proto': `cl-defgeneric' protocol and safe helpers
;;   - `etaf-telega-backend-extract': pure TDLib projection extractors
;;   - `etaf-telega-backend-fake': deterministic offline backend for tests
;;   - `etaf-telega-backend-telega': live Telega state, projections & events
;;   - `etaf-telega-backend-telega-ops': core live Telega operations
;;   - `etaf-telega-backend-telega-ext': extended live Telega operations
;;
;; A backend owns one account's connection, data and actions.  It owns no
;; buffers and never reads the model; the application passes a CALLBACKS plist
;; (`:status', `:me', `:chats', `:folders', `:actions', `:outbox-read',
;; `:pinned', `:messages', `:older', `:message', `:sent', `:edited',
;; `:updated', `:jump', `:upload', `:deleted', `:read', `:error') and
;; projects every answer.

;;; Code:

(require 'etaf-telega-backend-proto)
(require 'etaf-telega-backend-extract)
(require 'etaf-telega-backend-fake)
(require 'etaf-telega-backend-telega)
(require 'etaf-telega-backend-telega-ops)
(require 'etaf-telega-backend-telega-ext)

(provide 'etaf-telega-backend)
;;; etaf-telega-backend.el ends here
