;;; etaf-ui-workspace-bars.el --- Workspace bars: logs and status bar -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A workspace layout spends its edges on structure, so its bars have to live
;; inside single rows.  These two components cover the pieces a workspace puts
;; around its content: a log whose level column is coloured instead of boxed,
;; and a status bar that states the mode and the keys of the moment without a
;; frame of its own.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-style)

(defun etaf-ui--pane-colours ()
  "Return the colours the workspace bar components paint with."
  (etaf-ui--style-tokens :ui-panel-fg :ui-panel-bg :ui-panel-border
                         :ui-muted-fg :ui-accent :ui-success-fg
                         :ui-warning-fg :ui-danger-fg))

(defun etaf-ui--log-level-class (level)
  "Return semantic class suffix for log LEVEL."
  (pcase (and level (downcase (format "%s" level)))
    ("error" "error")
    ("warn" "warn")
    ((or "info" "notice") "info")
    ("success" "success")
    (_ "muted")))

(etaf-define-component etaf-ui-log
    (&key rows (level-width 5) (time-width 8) (width 'stretch) ref)
  "Render ROWS as a log, one entry per row.
Each row is a plist with :time, :level and :message.  The time and the level
are muted and coloured, the level column has LEVEL-WIDTH cells and the time
TIME-WIDTH, and the message fills the rest; nothing is boxed, because a pane
already draws the frame."
  :validate
  (etaf-check-prop :rows rows (proper-list-p rows)
                   "a list of entries" 'etaf-ui-log)
  :render
  (let ((mono (or (face-attribute 'fixed-pitch :family nil t) "monospace")))
    (etaf-node
     'column
     (append '(:class "etaf-log")
             (when ref (list :ref ref))
             (unless (eq width 'stretch) (list :width width)))
     (mapcar
      (lambda (row)
        (let ((time (or (plist-get row :time) ""))
              (level (or (plist-get row :level) ""))
              (message (or (plist-get row :message) "")))
          (etaf-node
           'flex '(:class "etaf-log-row")
           (list
            (etaf-node 'text
                       (list :class "etaf-log-time" :font-family mono)
                       (list (format (format "%%%ds" time-width) time)))
            (etaf-node 'text
                       (list :class (concat "etaf-log-level "
                                            (etaf-ui--log-level-class level))
                             :font-family mono)
                       (list (format (format "%%-%ds" level-width) level)))
            (etaf-node 'box '(:class "etaf-log-body")
                       (list (etaf-node 'text
                                        (list :class "etaf-log-message"
                                              :font-family mono)
                                        (list message))))))))
      rows)))
  :styles
  (("&" :width stretch :item-gap (lh 0))
   (".etaf-log-row" :width stretch :column-gap (ch 1))
   (".etaf-log-time, .etaf-log-level.muted"
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-log-level" :font-weight bold)
   (".etaf-log-level.error"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B"))
   (".etaf-log-level.warn"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08"))
   (".etaf-log-level.info"
    :color (etaf-theme-token :ui-accent "#2F6FE4"))
   (".etaf-log-level.success"
    :color (etaf-theme-token :ui-success-fg "#2F6B43"))
   (".etaf-log-body" :flex-basis (ch 0) :flex-grow 1 :wrap-mode char)
   (".etaf-log-message"
    :color (etaf-theme-token :ui-panel-fg "#252A2E"))))

(etaf-define-component etaf-ui-status-bar
    (&key mode (keys nil) (note nil) (width 'stretch) ref)
  "Render a one-row status bar with MODE, KEYS and NOTE.
MODE is a filled chip naming the current mode; KEYS is a list of (KEY .
LABEL) pairs, painted as a key and its meaning; NOTE sits at the right end.
The bar owns no frame: it reads as the bottom edge of the window."
  :validate
  (progn
    (etaf-check-prop :keys keys (proper-list-p keys)
                     "a list of (key . label) pairs" 'etaf-ui-status-bar)
    (etaf-check-prop :mode mode (or (null mode) (stringp mode))
                     "a string or nil" 'etaf-ui-status-bar))
  :render
  (let* ((colours (etaf-ui--pane-colours))
         (mono (or (face-attribute 'fixed-pitch :family nil t) "monospace"))
         (surface (plist-get colours :ui-panel-bg))
         (accent (plist-get colours :ui-accent)))
    (etaf-node
     'flex
     (append '(:class "etaf-status-bar")
             (when ref (list :ref ref))
             (unless (eq width 'stretch) (list :width width)))
     (append
      (when mode
        (list (etaf-node
               'box
               (list :class "etaf-status-bar-mode"
                     :color (etaf-color-legible surface accent))
               (list (etaf-node 'text
                                (list :class "etaf-status-bar-mode-text"
                                      :font-family mono)
                                (list (upcase mode)))))))
      (cl-loop for (key . label) in keys
               append
               (list (etaf-node 'text
                                (list :class "etaf-status-bar-muted"
                                      :font-family mono)
                                (list (format " %s " key)))
                     (etaf-node 'text
                                '(:class "etaf-status-bar-muted")
                                (list (format "%s  " label)))))
      (list (etaf-node 'box '(:class "etaf-status-bar-spacer") nil))
      (when note
        (list (etaf-node 'text '(:class "etaf-status-bar-muted")
                         (list note)))))))
  :styles
  (("&" :width stretch :align-items center :padding ((lh 0) (ch 1))
        :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8")
        :border-top-width (px 1) :border-top-style solid
        :border-top-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-status-bar-mode"
    :padding-inline (ch 1)
    :background-color (etaf-theme-token :ui-accent "#2F6FE4"))
   (".etaf-status-bar-mode-text" :font-weight bold)
   (".etaf-status-bar-muted"
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-status-bar-spacer"
    :flex-basis (ch 0) :flex-grow 1)))

(provide 'etaf-ui-workspace-bars)
;;; etaf-ui-workspace-bars.el ends here
