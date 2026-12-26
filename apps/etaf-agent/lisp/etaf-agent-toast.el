;;; etaf-agent-toast.el --- Bottom-right floating notification cards -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Presents background agent execution progress, high-risk approval requests,
;; task outcomes, and `etaf-notify' events as non-focus-stealing bottom-right
;; stacked floating cards (`etaf-posframe-show'), keeping Emacs's minibuffer
;; and echo area completely quiet.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agent-theme)
(require 'etaf-agent-scheduler)
(require 'etaf-agent-views)

(declare-function superchat-dispatch-approve "superchat-dispatch" (id-or-tape decision))
(declare-function superchat-dispatch-undo "superchat-dispatch" (id-or-tape))

(defconst etaf-agent--toast-width 48
  "Column width of bottom-right floating notification cards.")

(defconst etaf-agent--toast-max-height 14
  "Maximum row budget of a single bottom-right notification card.")

(defvar etaf-agent--open-monitor-fn nil
  "Zero-argument function opening `*ETAF Agent*', wired by `etaf-agent-app'.")

(defvar etaf-agent--toasts (make-hash-table :test #'eq)
  "Active toast records keyed by panel `:key' symbol.")

(defun etaf-agent--frame-supports-toast-p (frame)
  "Return non-nil when top-level FRAME supports floating child frames."
  (and (frame-live-p frame)
       (frame-visible-p frame)
       (null (frame-parent frame))
       (or (plist-get (etaf-display-capabilities frame) :child-frame)
           (featurep 'tty-child-frames))))

(defun etaf-agent--toast-supported-p ()
  "Return non-nil when the active Emacs session can display toast child frames."
  (and (not noninteractive)
       (cl-some #'etaf-agent--frame-supports-toast-p (frame-list))))

(defun etaf-agent--toast-clean-text (text)
  "Normalize whitespace and strip noisy markdown fences from TEXT."
  (let* ((s (string-trim (or text "")))
         (s (replace-regexp-in-string "```[a-zA-Z0-9_-]*\n?" "" s))
         (s (replace-regexp-in-string "\r" "" s))
         (s (replace-regexp-in-string "\n\\{2,\\}" "\n" s)))
    (string-trim s)))

(defun etaf-agent--toast-clamp-body (text max-cols max-lines)
  "Clamp TEXT to MAX-LINES paragraphs and `(* MAX-COLS MAX-LINES)' display cols.
Returns `(CLAMPED-STRING . TRUNCATED-P)'."
  (let* ((clean (etaf-agent--toast-clean-text text))
         (raw-lines (split-string clean "\n" t "[ \t]+"))
         (budget (* max-cols max-lines))
         (truncated (> (length raw-lines) max-lines))
         (taken (seq-take raw-lines max-lines))
         (joined (string-join taken "\n")))
    (if (<= (string-width joined) budget)
        (cons joined (and truncated t))
      (cons (concat (truncate-string-to-width joined (max 12 (- budget 2))) "…")
            t))))

(defun etaf-agent--toast-close (key)
  "Close and release the floating toast card identified by KEY."
  (when-let* ((rec (gethash key etaf-agent--toasts)))
    (when-let* ((tm (plist-get rec :timer)))
      (when (timerp tm) (cancel-timer tm)))
    (when-let* ((retry (plist-get rec :retry-timer)))
      (when (timerp retry) (cancel-timer retry)))
    (plist-put rec :timer nil)
    (plist-put rec :retry-timer nil)
    (let ((panel (plist-get rec :panel)))
      (plist-put rec :panel nil)
      (when (and panel (etaf-posframe-live-p panel))
        (let ((inhibit-message t))
          (etaf-posframe-hide panel))))))

(defun etaf-agent--toast-dismiss-all ()
  "Dismiss every active `etaf-agent' floating notification card."
  (let (keys)
    (maphash (lambda (k _v) (push k keys)) etaf-agent--toasts)
    (dolist (k keys)
      (etaf-agent--toast-close k)))
  (clrhash etaf-agent--toasts))

(defun etaf-agent--toast-user-dismiss (key)
  "Handle manual user click on `[关闭]' for toast KEY."
  (when-let* ((rec (gethash key etaf-agent--toasts))
              (ref (plist-get rec :ref))
              (data (etaf-untracked (etaf-value ref))))
    (plist-put rec :dismissed-status (plist-get data :status))
    (when-let* ((nid (plist-get data :notify-id)))
      (etaf-notify-dismiss nid)))
  (etaf-agent--toast-close key))

(defun etaf-agent--toast-open-detail (key task-id)
  "Close toast KEY and open `*ETAF Agent*' focused on TASK-ID on parent frame."
  (let* ((rec (gethash key etaf-agent--toasts))
         (panel (and rec (plist-get rec :panel)))
         (cframe (and panel (etaf-posframe-live-p panel)
                      (etaf-posframe-panel-frame panel)))
         (parent (or (and (frame-live-p cframe) (frame-parent cframe))
                     (selected-frame))))
    (etaf-agent--toast-close key)
    (when (frame-live-p parent)
      (select-frame parent))
    (when (functionp etaf-agent--open-monitor-fn)
      (funcall etaf-agent--open-monitor-fn))
    (when (and task-id (etaf-agent-task task-id))
      (etaf-agent-select-task task-id))))

(defun etaf-agent--toast-decide (key task-id decision)
  "Send approval DECISION (`allow' or `deny') from toast KEY without focus theft."
  (when-let* ((rec (gethash key etaf-agent--toasts))
              (panel (plist-get rec :panel)))
    (when (etaf-posframe-live-p panel)
      (etaf-posframe-unfocus panel)))
  (when (fboundp 'superchat-dispatch-approve)
    (superchat-dispatch-approve task-id decision)))

(defun etaf-agent--toast-undo (key task-id)
  "Undo buffer edits of TASK-ID from toast KEY."
  (etaf-agent--toast-close key)
  (when (fboundp 'superchat-dispatch-undo)
    (let ((bufs (superchat-dispatch-undo task-id)))
      (etaf-notify (format "↺ #%d 已回滚修改" task-id)
                   :id (cons 'etaf-agent-undo task-id)
                   :app 'etaf-agent
                   :detail (string-join bufs ", ")
                   :variant 'info
                   :ttl etaf-agent-notify-ttl))))

(defun etaf-agent--toast-btn (label variant on-press)
  "Render a single-line action button with LABEL, VARIANT, and ON-PRESS."
  (etaf-view
   (etaf-ui-button :label label
                   :variant variant
                   :padding '((lh 0) (ch 1))
                   :on-press on-press)))

(defun etaf-agent--toast-action-buttons (data toast-key)
  "Return the right-aligned action button Views for toast DATA and TOAST-KEY."
  (let ((kind (plist-get data :kind))
        (st (plist-get data :status))
        (task-id (plist-get data :task-id))
        (can-undo (plist-get data :can-undo))
        (actions (plist-get data :actions)))
    (cond
     ((and (eq kind 'task) (eq st 'waiting))
      (list (etaf-agent--toast-btn
             "批准" 'tonal
             (lambda () (etaf-agent--toast-decide toast-key task-id 'allow)))
            (etaf-agent--toast-btn
             "拒绝" 'ghost
             (lambda () (etaf-agent--toast-decide toast-key task-id 'deny)))
            (etaf-agent--toast-btn
             "详情" 'ghost
             (lambda () (etaf-agent--toast-open-detail toast-key task-id)))))
     ((and (eq kind 'task) (memq st '(queued running)))
      (list (etaf-agent--toast-btn
             "取消" 'ghost
             (lambda ()
               (etaf-agent--toast-close toast-key)
               (etaf-agent-cancel task-id)))
            (etaf-agent--toast-btn
             "详情" 'ghost
             (lambda () (etaf-agent--toast-open-detail toast-key task-id)))))
     ((eq kind 'task)
      (append
       (when can-undo
         (list (etaf-agent--toast-btn
                "回滚" 'ghost
                (lambda () (etaf-agent--toast-undo toast-key task-id)))))
       (list (etaf-agent--toast-btn
              "详情" 'ghost
              (lambda () (etaf-agent--toast-open-detail toast-key task-id))))))
     (actions
      (mapcar (lambda (act)
                (let ((fn (plist-get act :fn))
                      (lbl (or (plist-get act :label) "执行")))
                  (etaf-agent--toast-btn
                   lbl 'ghost
                   (lambda ()
                     (etaf-agent--toast-close toast-key)
                     (when (functionp fn) (funcall fn))))))
              (seq-take actions 2))))))

(defun etaf-agent--toast-header-view (data palette icon st-fg)
  "Render the single-line header row of toast DATA."
  (let ((title (or (plist-get data :title) "Agent"))
        (badge (plist-get data :badge))
        (right-label (or (plist-get data :right-label) "")))
    (etaf-view
     (flex :width 'stretch :height '(lh 1) :flex-shrink 0
           :align-items 'center :justify-content 'space-between
           (flex :align-items 'center :column-gap '(ch 1) :min-width '(ch 0)
                 (box :flex-shrink 0
                      (expr (etaf-ui-icon icon :set 'etaf-agent
                                          :color st-fg :min-width 2)))
                 (text :color (plist-get palette :ink-1) :font-weight 'bold
                       (etaf-agent--fit-width title 22))
                 (expr
                  (when (and (stringp badge) (not (string-empty-p badge)))
                    (etaf-view
                     (text :color (plist-get palette :ink-2)
                           (etaf-agent--fit-width badge 16))))))
           (box :flex-shrink 0
                (text :color st-fg :font-weight 'bold right-label))))))

(defun etaf-agent--toast-body-view (data palette)
  "Render the wrapped body section of toast DATA."
  (let ((st (plist-get data :status))
        (headline (plist-get data :headline))
        (body (or (plist-get data :body) ""))
        (subline (plist-get data :subline))
        (inner (- etaf-agent--toast-width 4)))
    (etaf-view
     (column :width 'stretch
             (expr
              (when (and (stringp headline) (not (string-empty-p headline)))
                (etaf-view
                 (text :color (if (eq st 'waiting)
                                  (plist-get palette :warn)
                                (plist-get palette :ink-1))
                       :font-weight (if (eq st 'waiting) 'bold 'normal)
                       (etaf-agent--fit-width headline inner)))))
             (expr
              (when (and (stringp body) (not (string-empty-p body)))
                (etaf-view
                 (column :width 'stretch
                         (expr
                          (mapcar (lambda (para)
                                    (etaf-view
                                     (etaf-ui-label :text para
                                                    :width 'stretch
                                                    :wrap-mode 'word)))
                                  (split-string body "\n" t)))))))
             (expr
              (when (and (stringp subline) (not (string-empty-p subline)))
                (etaf-view
                 (text :color (plist-get palette :ink-3)
                       (etaf-agent--fit-width subline inner)))))))))

(etaf-define-component etaf-agent-toast-view (&key state-ref toast-key)
  "Render a single restrained bottom-right notification card."
  :bindings ((theme-ref (etaf-dual-theme-ref :app 'etaf-agent)))
  :setup
  (etaf-theme-provide theme-ref)
  :render
  (let* ((_ (etaf-value theme-ref))
         (palette (etaf-agent-palette))
         (data (etaf-value state-ref))
         (st (plist-get data :status))
         (mapped (pcase st
                   ('info 'running) ('success 'done)
                   ('warning 'waiting) ('danger 'error) (_ st)))
         (spec (etaf-agent--status-spec mapped palette))
         (icon (if (eq st 'info) 'spark (plist-get spec :icon)))
         (st-fg (plist-get spec :fg))
         (caption (or (plist-get data :caption) "")))
    (etaf-view
     (column :width 'stretch
             :padding '((lh 1) (ch 2))
             :item-gap '(lh 1)
             :bgcolor (plist-get palette :surface-1)
             :color (plist-get palette :ink-1)
             (column :width 'stretch :item-gap '(lh 0)
                     (expr (etaf-agent--toast-header-view data palette icon st-fg))
                     (expr (etaf-agent--toast-body-view data palette)))
             (flex :width 'stretch :height '(lh 1) :flex-shrink 0
                   :align-items 'center :justify-content 'space-between
                   (text :color (plist-get palette :ink-3)
                         (etaf-agent--fit-width caption 18))
                   (flex :align-items 'center :column-gap '(ch 1) :flex-shrink 0
                         (expr (etaf-agent--toast-action-buttons data toast-key))
                         (etaf-ui-button
                          :label "关闭" :variant 'ghost
                          :padding '((lh 0) (ch 1))
                          :on-press (lambda ()
                                      (etaf-agent--toast-user-dismiss toast-key)))))))))

(defun etaf-agent--toast-mount-panel (key ref)
  "Mount a bottom-right floating `etaf-posframe' panel for KEY and REF."
  (let ((inhibit-message t)
        (target-frame (cl-find-if #'etaf-agent--frame-supports-toast-p
                                  (cons (selected-frame) (frame-list)))))
    (when (frame-live-p target-frame)
      (with-selected-frame target-frame
        (with-current-buffer (get-buffer-create "*Messages*")
          (save-excursion
            (goto-char (point-min))
            (etaf-posframe-show
             (lambda ()
               (etaf-view
                (etaf-agent-toast-view :state-ref ref :toast-key key)))
             :key key
             :at '(frame-bottom-right -2 -1)
             :stack t
             :width etaf-agent--toast-width
             :height etaf-agent--toast-max-height
             :fill-height nil
             :scrollable nil
             :resizable nil
             :draggable nil
             :focusable t
             :focus-on-open nil
             :auto-hide nil
             :theme (etaf-dual-theme-ref :app 'etaf-agent))))))))

(defun etaf-agent--toast-schedule-ttl (key rec ttl)
  "Arm or clear the auto-hide TTL timer on toast record REC for KEY."
  (when-let* ((old (plist-get rec :timer)))
    (when (timerp old) (cancel-timer old))
    (plist-put rec :timer nil))
  (when (and (numberp ttl) (> ttl 0))
    (plist-put rec :timer
               (run-at-time ttl nil
                            (lambda ()
                              (let ((inhibit-message t))
                                (etaf-agent--toast-close key)))))))

(defun etaf-agent--toast-upsert (key data ttl)
  "Create or reactively update bottom-right toast card KEY with DATA and TTL."
  (when (and (bound-and-true-p etaf-agent-mode)
             (etaf-agent--toast-supported-p))
    (let* ((rec (gethash key etaf-agent--toasts))
           (ref (or (and rec (plist-get rec :ref)) (etaf-ref data)))
           (panel (and rec (plist-get rec :panel))))
      (unless rec
        (setq rec (list :key key :ref ref :panel nil :timer nil :retry-timer nil))
        (puthash key rec etaf-agent--toasts))
      (etaf-set-value ref data)
      (cond
       ((and panel (etaf-posframe-live-p panel))
        (etaf-posframe-refresh panel)
        (etaf-agent--toast-schedule-ttl key rec ttl))
       ((active-minibuffer-window)
        (unless (timerp (plist-get rec :retry-timer))
          (plist-put rec :retry-timer
                     (run-at-time
                      0.25 nil
                      (lambda ()
                        (plist-put rec :retry-timer nil)
                        (etaf-agent--toast-upsert
                         key (etaf-untracked (etaf-value ref)) ttl))))))
       (t
        (let ((mounted (condition-case err
                           (etaf-agent--toast-mount-panel key ref)
                         (error
                          (display-warning
                           'etaf-agent
                           (format "Toast card mount failed: %s"
                                   (error-message-string err))
                           :warning)
                          nil))))
          (when mounted
            (plist-put rec :panel mounted)
            (etaf-agent--toast-schedule-ttl key rec ttl))))))))

(defun etaf-agent--toast-task-payload (task)
  "Build `(DATA-PLIST . TTL)' for TASK."
  (let* ((id (plist-get task :id))
         (st (plist-get task :status))
         (targets (etaf-agent--task-targets task))
         (badge (and targets (format "· %s" (car targets))))
         (elapsed (etaf-agent--elapsed-label task))
         (prompt (or (plist-get task :prompt) ""))
         (stage (or (plist-get task :stage) "执行中"))
         (ans (plist-get task :answer))
         (sum (plist-get task :summary))
         (err (plist-get task :error))
         (q (plist-get task :question))
         (inner-cols (- etaf-agent--toast-width 4))
         (base-ttl (max 4.0 (or etaf-agent-notify-ttl 5.0))))
    (pcase st
      ((or 'queued 'running)
       (cons (list :kind 'task :task-id id :status st
                   :title (format "✦ #%d" id) :badge badge
                   :right-label (if (eq st 'queued) "排队中" "执行中")
                   :headline prompt :subline (format "→ %s" stage)
                   :caption "后台运行")
             nil))
      ('waiting
       (let* ((tool (or (plist-get q :tool) "shell"))
              (clamped (etaf-agent--toast-clamp-body
                        (or (plist-get q :summary) prompt) inner-cols 2)))
         (cons (list :kind 'task :task-id id :status 'waiting
                     :title (format "✦ #%d" id) :badge badge
                     :right-label "待批准"
                     :headline (format "请求执行 %s" tool)
                     :body (car clamped)
                     :caption "高危操作已挂起")
               nil)))
      ('done
       (let* ((has-ans (and (stringp ans) (not (string-empty-p (string-trim ans)))))
              (raw (if has-ans ans (or sum prompt "任务已完成")))
              (clamped (etaf-agent--toast-clamp-body
                        raw inner-cols (if has-ans 4 2))))
         (cons (list :kind 'task :task-id id :status 'done
                     :title (format "✦ #%d" id) :badge badge
                     :right-label (if (string-empty-p elapsed)
                                      "已完成"
                                    (format "已完成 · %s" elapsed))
                     :body (car clamped)
                     :can-undo (plist-get task :can-undo)
                     :caption (if (cdr clamped) "点详情看全文" "后台已完成"))
               (if has-ans (* 2.4 base-ttl) base-ttl))))
      ('error
       (let ((clamped (etaf-agent--toast-clamp-body
                       (or err sum "执行失败") inner-cols 3)))
         (cons (list :kind 'task :task-id id :status 'error
                     :title (format "✦ #%d" id) :badge badge
                     :right-label "执行失败"
                     :body (car clamped)
                     :can-undo (plist-get task :can-undo)
                     :caption "点详情看日志")
               (* 1.8 base-ttl)))))))

(defun etaf-agent--toast-clear-finished ()
  "Close finished (`done', `error', `cancelled') toast cards."
  (if (null (etaf-agent-tasks 'active))
      (etaf-agent--toast-dismiss-all)
    (let (to-close)
      (maphash (lambda (k rec)
                 (let* ((ref (plist-get rec :ref))
                        (st (and ref (plist-get (etaf-untracked (etaf-value ref))
                                                :status))))
                   (when (memq st '(done error cancelled))
                     (push k to-close))))
               etaf-agent--toasts)
      (dolist (k to-close)
        (etaf-agent--toast-close k)))))

(defun etaf-agent--toast-on-task (event task)
  "Synchronize bottom-right task toast cards on scheduler/Superchat EVENT."
  (cond
   ((eq event 'cleared)
    (etaf-agent--toast-clear-finished))
   ((and task (integerp (plist-get task :id)))
    (let* ((id (plist-get task :id))
           (st (plist-get task :status))
           (key (intern (format "etaf-agent-toast-task-%d" id)))
           (rec (gethash key etaf-agent--toasts))
           (dismissed (and rec (plist-get rec :dismissed-status))))
      (cond
       ((eq st 'cancelled)
        (etaf-agent--toast-close key))
       ((and dismissed
             (memq dismissed '(queued running))
             (memq st '(queued running)))
        nil)
       (t
        (when rec (plist-put rec :dismissed-status nil))
        (when-let* ((pair (etaf-agent--toast-task-payload task)))
          (etaf-agent--toast-upsert key (car pair) (cdr pair)))))))))

(defun etaf-agent--on-notify (entry)
  "Observer on `etaf-notify-functions' routing notifications to bottom-right cards.
Task lifecycle notifications (`etaf-agent-wait', `etaf-agent-done',
`etaf-agent-err') are already rendered in place by `etaf-agent--toast-on-task';
intercepting them here prevents `etaf-notify' from echoing to the minibuffer."
  (let* ((nid (plist-get entry :id))
         (app (plist-get entry :app))
         (lifecycle-p (and (eq app 'etaf-agent)
                           (consp nid)
                           (memq (car nid)
                                 '(etaf-agent-wait etaf-agent-done etaf-agent-err)))))
    (when (and (not lifecycle-p)
               (or (eq app 'etaf-agent)
                   (not (bound-and-true-p etaf-island-mode))))
      (let* ((key (intern (format "etaf-agent-toast-note-%s"
                                  (abs (sxhash-equal (or (plist-get entry :group) nid))))))
             (variant (or (plist-get entry :variant) 'info))
             (detail (or (plist-get entry :detail) ""))
             (ttl (max 3.0 (float (or (plist-get entry :ttl) etaf-agent-notify-ttl 5.0))))
             (clamped (etaf-agent--toast-clamp-body
                       (if (string-empty-p detail) (plist-get entry :title) detail)
                       (- etaf-agent--toast-width 4) 3))
             (data (list :kind 'notify
                         :notify-id nid
                         :status variant
                         :title (if (string-empty-p detail)
                                    (format "%s" (or app "ETAF"))
                                  (or (plist-get entry :title) "通知"))
                         :right-label (or (plist-get entry :time) "")
                         :body (car clamped)
                         :actions (plist-get entry :actions)
                         :caption (format "%s" (or app "etaf-agent")))))
        (etaf-agent--toast-upsert key data ttl)))))

(setq etaf-agent--toast-task-fn #'etaf-agent--toast-on-task)

(provide 'etaf-agent-toast)
;;; etaf-agent-toast.el ends here
