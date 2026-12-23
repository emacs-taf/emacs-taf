;;; etaf-telega-views-details.el --- Details pane, footer & media viewer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view components for the conversation details pane (profile, shared
;; media/files/links, members), bottom hint footer and in-buffer media viewer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-telega-theme)
(require 'etaf-telega-model)
(require 'etaf-telega-format)

;;;; Details sections

(defun etaf-telega--details-section (title children)
  "Return a details section headed by muted TITLE over CHILDREN."
  (etaf-node 'flex (list :flex-direction 'column :width 'stretch
                         :padding-top '(lh 1))
             (cons (etaf-node 'text (list :font-weight 'bold
                                          :color (etaf-telega-color :muted))
                              (list title))
                   children)))

(defun etaf-telega--details-action-row (key label status action)
  "Return a clickable action row for the details pane."
  (let ((ref (etaf-telega--ref 'detail-act key)))
    (etaf-node
     'flex (list :ref ref
                 :flex-direction 'row :align-items 'center :width 'stretch
                 :padding '((lh 0) (ch 1)) :column-gap '(ch 1)
                 :pointer 'hand :role 'button :tab-index 0
                 :aria-label label
                 :hover-style (list :background-color (etaf-telega-color :surface-2))
                 :on-press action)
     (delq nil
           (list (etaf-node 'text (list :color (etaf-telega-color :ink)) (list label))
                 (etaf-telega--spacer)
                 (when status
                   (etaf-node 'text (list :color (etaf-telega-color :muted))
                              (list status))))))))

(defun etaf-telega--details-media-cell (message columns rows actions)
  "Return one thumbnail cell for MESSAGE in the details media grid."
  (let* ((id (plist-get message :id))
         (ref (etaf-telega--ref 'detail-media id))
         (src (plist-get (plist-get message :media) :src)))
    (etaf-node 'flex (list :ref ref
                           :flex-direction 'row :align-items 'center
                           :overflow 'hidden :pointer 'hand
                           :role 'button :tab-index 0 :help-echo "预览"
                           :aria-label "预览媒体"
                           :on-press (lambda ()
                                       (etaf-telega--dispatch actions :open-media id)))
               (list (if src
                         (etaf-node 'image (list :src src :columns columns :rows rows) nil)
                       (etaf-node 'text (list :color (etaf-telega-color :accent))
                                  (list (etaf-telega--media-label
                                         (plist-get message :kind)))))))))

(defun etaf-telega--details-media (messages actions)
  "Return thumbnail or media list rows for MESSAGES."
  (let* ((cell (etaf-telega--cell))
         (columns 10)
         (rows (max 2 (round (/ (* columns (car cell)) (float (cdr cell))))))
         (items (seq-take (nreverse (seq-filter
                                     (lambda (message)
                                       (or (plist-get (plist-get message :media) :src)
                                           (memq (plist-get message :kind)
                                                 '(photo video video-note))))
                                     messages))
                          9))
         lines)
    (while items
      (push (etaf-node
             'flex (list :flex-direction 'row :column-gap '(ch 1) :padding-top '(lh 0))
             (mapcar (lambda (msg)
                       (etaf-telega--details-media-cell msg columns rows actions))
                     (seq-take items 3)))
            lines)
      (setq items (nthcdr 3 items)))
    (nreverse lines)))

(defun etaf-telega--details-files (messages actions)
  "Return file rows from MESSAGES."
  (mapcar (lambda (message)
            (let* ((id (plist-get message :id))
                   (file (plist-get message :file))
                   (name (or (and file (plist-get file :name)) "文件"))
                   (size (etaf-telega--format-size (and file (plist-get file :size)))))
              (etaf-telega--details-action-row
               (format "file-%s" id)
               (etaf-telega--one-line name 28)
               size
               (lambda () (etaf-telega--dispatch actions :open-media id)))))
          (seq-take (nreverse (seq-filter (lambda (m) (eq (plist-get m :kind) 'file))
                                          messages))
                    9)))

(defun etaf-telega--details-link-row (message actions)
  "Return one shared link row for MESSAGE."
  (let* ((link (plist-get message :link))
         (id (plist-get message :id))
         (ref (etaf-telega--ref 'detail-link id))
         (title (or (and link (plist-get link :title)) ""))
         (site (or (and link (plist-get link :site)) ""))
         (heading (etaf-telega--one-line
                   (if (string-empty-p title) (or (plist-get message :text) site) title))))
    (etaf-node 'flex (list :ref ref
                           :flex-direction 'row :align-items 'flex-start :width 'stretch
                           :padding-top '(lh 0) :column-gap '(ch 1)
                           :pointer 'hand :role 'button :tab-index 0
                           :aria-label (if (string-empty-p title) site title)
                           :hover-style (list :background-color (etaf-telega-color :surface-2))
                           :on-press (lambda ()
                                       (etaf-telega--dispatch actions :show-message id)))
               (list (etaf-node 'flex (list :flex-direction 'column :flex-grow 1
                                            :flex-basis '(ch 0) :min-width '(ch 0))
                                (list (etaf-telega--clip heading (etaf-telega-color :accent))
                                      (etaf-telega--clip site (etaf-telega-color :muted))))))))

(defun etaf-telega--details-links (messages actions)
  "Return rows of the newest web pages shared among MESSAGES."
  (mapcar (lambda (msg) (etaf-telega--details-link-row msg actions))
          (seq-take (nreverse (seq-filter
                               (lambda (m)
                                 (or (plist-get m :link)
                                     (string-match-p "https?://" (or (plist-get m :text) ""))))
                               messages))
                    9)))

(defun etaf-telega--details-members (members actions)
  "Return numbered member rows from MEMBERS."
  (mapcar (lambda (member)
            (let* ((mid (plist-get member :id))
                   (name (etaf-telega--plain-text (or (plist-get member :name) "?")))
                   (uname (plist-get member :username)))
              (etaf-telega--details-action-row
               (format "mem-%s" mid)
               name
               (and uname (not (string-empty-p uname)) (format "@%s" uname))
               (lambda () (when mid (etaf-telega--dispatch actions :open-chat mid))))))
          (seq-take members 9)))

(defun etaf-telega--details-profile (chat)
  "Return the centered avatar and identity header for CHAT."
  (let ((title (or (plist-get chat :title) "?"))
        (username (or (plist-get chat :username) ""))
        (phone (plist-get chat :phone)))
    (etaf-node
     'flex (list :flex-direction 'column :align-items 'center :width 'stretch)
     (delq nil
           (list (etaf-node 'etaf-ui-avatar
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
                              (list (format "+%s" phone)))))))))

(defun etaf-telega--details-overview (chat messages actions)
  "Return the overview tab sections for CHAT and MESSAGES."
  (let* ((chat-id (plist-get chat :id))
         (desc (or (plist-get chat :description) ""))
         (unread (or (plist-get chat :unread) 0))
         (chips (delq nil (list (and (plist-get chat :pinned) "置顶")
                                (and (plist-get chat :muted) "免打扰")
                                (and (plist-get chat :archived) "已归档")
                                (and (plist-get chat :is-forum) "论坛")
                                (and (> unread 0) (format "%s 条未读"
                                                          (etaf-telega--count-label unread))))))
         (media (etaf-telega--details-media messages actions))
         (links (etaf-telega--details-links messages actions)))
    (delq
     nil
     (list
      (etaf-telega--details-profile chat)
      (when (not (string-empty-p desc))
        (etaf-telega--details-section
         "简介"
         (list (etaf-node 'text (list :color (etaf-telega-color :ink))
                          (list (etaf-telega--plain-text desc))))))
      (when chips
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
         (lambda () (etaf-telega--dispatch actions :chat-toggle-pin chat-id)))
        (etaf-telega--details-action-row
         'mute (if (plist-get chat :muted) "取消免打扰" "开启免打扰") "M"
         (lambda () (etaf-telega--dispatch actions :chat-toggle-muted chat-id)))
        (etaf-telega--details-action-row
         'archive (if (plist-get chat :archived) "取消归档" "归档会话") "A"
         (lambda () (etaf-telega--dispatch actions :chat-toggle-archive chat-id)))
        (etaf-telega--details-action-row
         'scheduled "查看定时消息" "C-c S"
         (etaf-telega--cb actions :toggle-scheduled))
        (etaf-telega--details-action-row
         'describe "完整 Telega 资料" "i"
         (lambda () (etaf-telega--dispatch actions :native 'telega-describe-chat)))))
      (and media (etaf-telega--details-section "共享媒体" media))
      (and links (etaf-telega--details-section "链接" links))))))

(etaf-define-component etaf-telega-chat-details (&key model width compact actions)
  "Render the open chat's profile, quick actions, media, files, links and members."
  :render
  (let* ((chat (etaf-value (plist-get model :chat)))
         (messages (etaf-value (plist-get model :messages)))
         (tab (etaf-telega-model-details-tab model))
         (tab-items (or (etaf-telega-model-details-items model) messages))
         (members (etaf-telega-model-details-members model))
         (keys (etaf-telega--dispatch actions :details-keys compact))
         (body (pcase tab
                 ('media (or (etaf-telega--details-media tab-items actions)
                             (list (etaf-telega--muted-line "没有共享媒体"))))
                 ('files (or (etaf-telega--details-files tab-items actions)
                             (list (etaf-telega--muted-line "没有共享文件"))))
                 ('links (or (etaf-telega--details-links tab-items actions)
                             (list (etaf-telega--muted-line "没有共享链接"))))
                 ('members (or (etaf-telega--details-members members actions)
                               (list (etaf-telega--muted-line "正在载入成员或无成员列表"))))
                 (_ (etaf-telega--details-overview chat messages actions)))))
    (etaf-node
     'flex (append (etaf-telega--pane-style 'telega-details-pane width keys)
                   (list :background-color (etaf-telega-color :surface))
                   (and width
                        (list :border-left (list '(px 1) 'solid
                                                 (etaf-telega-color :border)))))
     (list
      (etaf-telega--bar
       (list (etaf-node 'box (list :padding-inline '(ch 1))
                        (list (etaf-telega--bar-title "对话信息" nil)))
             (etaf-telega--spacer)
             (etaf-telega--bar-button 'close "关闭 (q / C-c i)"
                                      (etaf-telega--cb actions :toggle-details))))
      (etaf-node
       'flex (list :flex-shrink 0 :flex-direction 'row :width 'stretch
                   :padding-inline '(ch 1)
                   :border-bottom (list '(px 1) 'solid (etaf-telega-color :border)))
       (list (etaf-view
              (etaf-ui-tabs :items (mapcar (lambda (e) (list :key (car e) :label (cdr e)))
                                        etaf-telega--details-tabs)
                         :active tab
                         :on-change (etaf-telega--cb actions :select-details-tab)))))
      (etaf-node 'box (etaf-telega--scroll-body 'telega-details :padding '((lh 1) (ch 2)))
                 (list (etaf-node 'flex (list :flex-direction 'column :width 'stretch)
                                  body)))))))

;;;; Footer & media viewer

(etaf-define-component etaf-telega-footer (&key model)
  "Render a single-line status + reactive `etaf-ui-key-hint-bar' footer."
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
                     (t nil))))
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
                 (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                       :overflow 'hidden)
                            (list (etaf-view (etaf-ui-key-hint-bar
                                              :items items
                                              :show-core t)))))))))

(etaf-define-component etaf-telega-viewer (&key model actions)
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
           :on-close (etaf-telega--cb actions :close-media)
           :on-previous (and (plist-get viewer :previous)
                             (lambda () (etaf-telega--dispatch actions :viewer-step -1)))
           :on-next (and (plist-get viewer :next)
                         (lambda () (etaf-telega--dispatch actions :viewer-step 1))))
     nil)))

(provide 'etaf-telega-views-details)
;;; etaf-telega-views-details.el ends here
