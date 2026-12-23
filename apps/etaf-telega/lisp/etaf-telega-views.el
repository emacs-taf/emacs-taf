;;; etaf-telega-views.el --- Root shell view of etaf-telega -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes the window-tall responsive shell of `etaf-telega' from the list,
;; chat, details, footer and media-viewer view modules.  All user actions and
;; keymaps are injected through the `:actions' callback plist so views remain
;; strictly acyclic projections of `etaf-telega-model'.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)
(require 'etaf-telega-format)
(require 'etaf-telega-rich)
(require 'etaf-telega-views-list)
(require 'etaf-telega-views-chat)
(require 'etaf-telega-views-details)

(defun etaf-telega--compact-panes (model open chat-screen details layout columns actions)
  "Return the single visible pane list for compact layout."
  (list (cond ((and open chat-screen details)
               (etaf-view (etaf-telega-chat-details :key 'details :model model
                                                    :compact t :actions actions)))
              ((and open chat-screen)
               (etaf-view (etaf-telega-chat-screen :key 'chat :model model
                                                   :layout layout :details details
                                                   :columns columns :actions actions)))
              (t (etaf-view (etaf-telega-chat-list :key 'list :model model
                                                   :columns columns :compact t
                                                   :has-chat open :actions actions))))))

(defun etaf-telega--split-panes (model open details layout cw columns actions)
  "Return the multi-pane list for split layout."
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
                         :columns list-cols :has-chat open :actions actions))
             (etaf-view (etaf-pane-resizer
                         :key 'resizer :size list-px
                         :min (* etaf-telega--list-pane-min-columns cw)
                         :max (/ (* columns cw) 2)
                         :background (etaf-telega-color :bg)
                         :on-change (lambda (pixels)
                                      (etaf-telega-model-set-list-width model pixels))))))
     (list (if open
               (etaf-view (etaf-telega-chat-screen :key 'chat :model model
                                                   :layout layout :details details
                                                   :columns chat-cols :actions actions))
             (etaf-telega--empty-chat-pane)))
     (when details
       (list (etaf-view (etaf-telega-chat-details
                         :key 'details :model model
                         :width (list 'ch etaf-telega--details-pane-columns)
                         :actions actions)))))))

(etaf-define-component etaf-telega-app (&key model actions)
  "Render MODEL as the whole client in one window-tall shell.
ACTIONS is a callback plist injected by the application controller."
  :setup
  (progn
    (etaf-theme-provide theme)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme theme
                            :mode etaf-telega--theme-mode
                            :modes etaf-telega--surface-modes))
    (etaf-on-mounted (lambda () (etaf-telega--dispatch actions :adopt model)))
    (etaf-on-unmounted (lambda () (etaf-telega--dispatch actions :release model))))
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
         (panes (if compact
                    (etaf-telega--compact-panes
                     model open chat-screen details layout columns actions)
                  (etaf-telega--split-panes
                   model open details layout cw columns actions))))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :height 'stretch
                 :color (etaf-telega-color :ink)
                 :background-color (etaf-telega-color :bg)
                 :keys (etaf-telega--dispatch actions :client-keys)
                 :aria-label "Telegram 客户端"
                 :help '("会话与消息由 Telega 的 TDLib 后端提供；关闭客户端不注销账号。"
                         "区域直达：w 会话列表，t 消息区，r 对话信息，b 输入框；1~9 直达当前区域条目或展开消息快捷操作。"
                         "自定义按键可配置 `etaf-telega-keys' 或全局 `etaf-key-app-overrides'（应用名 `etaf-telega'）。"
                         "C-c C-e 保留给 ETAF 扩展前缀；表情选择器为 C-c e（输入框内亦可用 M-e 或 :简码）。"
                         "同一 TDLib 数据目录只能由一个实例使用。")
                 :on-swipe (etaf-telega--cb actions :swipe))
     (list (etaf-node 'flex (list :flex-direction 'row :width 'stretch
                                  :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0))
                      (delq nil panes))
           (etaf-view (etaf-telega-footer :model model))
           (etaf-view (etaf-telega-viewer :model model :actions actions))))))

(provide 'etaf-telega-views)
;;; etaf-telega-views.el ends here
