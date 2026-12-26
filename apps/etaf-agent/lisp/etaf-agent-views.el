;;; etaf-agent-views.el --- Pure Read-Only Live UI for ETAF Agent -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Implements the 100% Read-Only Live UI (`*ETAF Agent*') matching the approved
;; visual design: registered `etaf-agent' vector icon set, top Command Deck
;; with segmented `etaf-ui-tabs' and worker-pool telemetry, left sidebar with
;; an `etaf-svg-stage' concurrency ring gauge and 3-row spatial task cards,
;; right main canvas with `T=0' origin snapshot strip, inline `waiting'
;; approval card, multi-line wrapped Answer/Outcome card, connected execution
;; timeline (`v' toggle code, `f' follow-up in Superchat, `u' atomic undo,
;; `y'/`a'/`n' approval, `x' cancel, `c' clear, `q' close), and responsive
;; narrow single-column stacking.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agent-theme)
(require 'etaf-agent-scheduler)

(declare-function etaf-agent-select-task "etaf-agent-scheduler" (id))
(declare-function etaf-agent-set-filter "etaf-agent-scheduler" (scope))

;;;; Vector icon set registration

(etaf-ui-icon-set-register
 'etaf-agent
 '(:kind svg
   :viewbox (0 0 16 16)
   :inset 1
   :paths ((spark   . "<path d='M8 1.5 L9.8 6.2 L14.5 8 L9.8 9.8 L8 14.5 L6.2 9.8 L1.5 8 L6.2 6.2 Z' fill='currentColor'/>")
           (check   . "<circle cx='8' cy='8' r='6' fill='none' stroke='currentColor' stroke-width='1.5'/><path d='M5.1 8.2 L7.1 10.2 L11.0 6.0' fill='none' stroke='currentColor' stroke-width='1.6' stroke-linecap='round' stroke-linejoin='round'/>")
           (spinner . "<path d='M8 2 A6 6 0 1 1 2.4 10.2' fill='none' stroke='currentColor' stroke-width='1.7' stroke-linecap='round'/>")
           (pause   . "<circle cx='8' cy='8' r='6' fill='none' stroke='currentColor' stroke-width='1.5'/><path d='M6.5 5.4 L6.5 10.6 M9.5 5.4 L9.5 10.6' stroke='currentColor' stroke-width='1.5' stroke-linecap='round'/>")
           (alert   . "<circle cx='8' cy='8' r='6' fill='none' stroke='currentColor' stroke-width='1.5'/><path d='M8 4.8 L8 8.6 M8 11.0 L8 11.4' stroke='currentColor' stroke-width='1.6' stroke-linecap='round'/>")
           (origin  . "<path d='M8 2.4 L13.6 8 L8 13.6 L2.4 8 Z' fill='none' stroke='currentColor' stroke-width='1.5'/><circle cx='8' cy='8' r='1.6' fill='currentColor'/>")
           (node    . "<circle cx='8' cy='8' r='4.2' fill='none' stroke='currentColor' stroke-width='1.8'/>"))
   :fallback ((spark . "*") (check . "v") (spinner . "o") (pause . "|")
              (alert . "!") (origin . "+") (node . "o"))))

;;;; Pure formatting & semantic color helpers

(defun etaf-agent--fit-width (text cols)
  "Clip single-line TEXT to COLS display columns."
  (let* ((line (car (split-string (or text "") "\n")))
         (clean (string-trim line)))
    (if (<= (string-width clean) cols)
        clean
      (truncate-string-to-width clean (max 4 cols) nil nil "…"))))

(defun etaf-agent--border-left (color &optional px)
  "Return a left solid border spec of PX (default 3) in COLOR."
  (list (list 'px (or px 3)) 'solid color))

(defun etaf-agent--status-spec (status palette)
  "Return `(:icon :label :fg :bg)' for task STATUS from PALETTE."
  (pcase status
    ('running   (list :icon 'spinner :label "RUNNING"
                      :fg (plist-get palette :accent) :bg (plist-get palette :accent-soft)))
    ('waiting   (list :icon 'pause   :label "WAITING"
                      :fg (plist-get palette :warn)   :bg (plist-get palette :warn-soft)))
    ('queued    (list :icon 'pause   :label "QUEUED"
                      :fg (plist-get palette :warn)   :bg (plist-get palette :warn-soft)))
    ('done      (list :icon 'check   :label "DONE"
                      :fg (plist-get palette :ok)     :bg (plist-get palette :ok-soft)))
    ('error     (list :icon 'alert   :label "ERROR"
                      :fg (plist-get palette :danger) :bg (plist-get palette :danger-soft)))
    ('cancelled (list :icon 'alert   :label "CANCEL"
                      :fg (plist-get palette :ink-3)  :bg (plist-get palette :surface-2)))
    (_          (list :icon 'node    :label "IDLE"
                      :fg (plist-get palette :ink-3)  :bg (plist-get palette :surface-2)))))

(defun etaf-agent--target-colors (target palette)
  "Deterministically map TARGET symbol/string to semantic `(FG . BG)' in PALETTE."
  (let* ((name (downcase (format "%s" target)))
         (role (cond
                ((string-match-p "browser\\|egfx\\|web\\|mail" name) '(:info . :info-soft))
                ((string-match-p "zettel\\|note\\|org\\|md\\|reader" name) '(:ok . :ok-soft))
                ((string-match-p "tabella\\|db\\|sheet\\|grid" name) '(:important . :important-soft))
                ((string-match-p "rss\\|bili\\|youtube\\|news" name) '(:warn . :warn-soft))
                ((string-match-p "pomodoro\\|timer\\|alarm" name) '(:danger . :danger-soft))
                (t '(:accent . :accent-soft)))))
    (cons (or (plist-get palette (car role)) (plist-get palette :accent))
          (or (plist-get palette (cdr role)) (plist-get palette :accent-soft)))))

(defun etaf-agent--task-targets (task)
  "Return up to 3 semantic target labels for TASK."
  (let* ((raw (or (plist-get task :targets)
                  (delq nil (list (or (plist-get task :origin-app)
                                      (plist-get task :origin-package)
                                      (plist-get task :origin-buffer))))))
         (names (delete-dups (delq nil (mapcar (lambda (x)
                                                 (let ((s (format "%s" x)))
                                                   (and (not (string-empty-p s)) s)))
                                               raw)))))
    (seq-take names 3)))

(defun etaf-agent--task-eval-ms (task)
  "Total synchronous main-thread evaluation milliseconds across TASK's steps."
  (cl-loop for s in (plist-get task :steps)
           for k = (format "%s" (or (plist-get s :kind) ""))
           when (and (numberp (plist-get s :eval-ms))
                     (not (member k '("eval_elisp_async" "eval_async" "shell" "grep"))))
           sum (plist-get s :eval-ms)))

(defun etaf-agent--pool-eval-ms (tasks)
  "Recent aggregate main-thread UI/tool evaluation milliseconds across TASKS."
  (cl-loop for tk in (seq-take tasks 6)
           sum (etaf-agent--task-eval-ms tk)))

(defun etaf-agent--elapsed-label (task)
  "Short elapsed duration label (`2.1s', `1.4s…') for TASK."
  (let ((st (plist-get task :status))
        (ms (plist-get task :elapsed-ms))
        (t0 (or (plist-get task :started-float) (plist-get task :created-float))))
    (cond
     ((numberp ms)
      (if (>= ms 100.0) (format "%.1fs" (/ ms 1000.0)) (format "%.0fms" ms)))
     ((and (memq st '(running waiting)) (numberp t0))
      (format "%.1fs…" (max 0.1 (- (float-time) t0))))
     (t (or (plist-get task :created-at) "")))))

(defun etaf-agent--filter-tasks (tasks scope)
  "Filter TASKS list according to lens SCOPE."
  (pcase scope
    ('active (seq-filter (lambda (x) (memq (plist-get x :status) '(queued running waiting))) tasks))
    ('done   (seq-filter (lambda (x) (eq (plist-get x :status) 'done)) tasks))
    ('error  (seq-filter (lambda (x) (memq (plist-get x :status) '(error waiting cancelled))) tasks))
    (_       tasks)))

(defun etaf-agent--render-chip (label fg bg)
  "Render a compact single-line semantic capsule badge."
  (etaf-view
   (box :bgcolor bg :padding '((lh 0) (ch 1)) :flex-shrink 0
        (text :color fg :font-weight 'bold label))))

;;;; 1. Top Command Deck (`etaf-ui-tabs' + live worker telemetry)

(defun etaf-agent--render-header (palette tasks scope cols)
  "Render the single-row top Command Deck across COLS columns."
  (let* ((running (cl-count-if (lambda (x) (eq (plist-get x :status) 'running)) tasks))
         (queued (cl-count-if (lambda (x) (eq (plist-get x :status) 'queued)) tasks))
         (waiting (cl-count-if (lambda (x) (eq (plist-get x :status) 'waiting)) tasks))
         (active (+ running queued waiting))
         (done (cl-count-if (lambda (x) (eq (plist-get x :status) 'done)) tasks))
         (err (+ waiting (cl-count-if (lambda (x) (memq (plist-get x :status) '(error cancelled))) tasks)))
         (narrow-p (< cols 96))
         (wide-p (>= cols 122))
         (max-w (max 1 etaf-agent-max-concurrency))
         (eval-ms (etaf-agent--pool-eval-ms tasks))
         (accent (plist-get palette :accent))
         (ink2 (plist-get palette :ink-2))
         (ink3 (plist-get palette :ink-3))
         (tab-items
          (list (list :key 'all    :label "1 All"    :count (length tasks))
                (list :key 'active :label (if narrow-p "2 Run" "2 Active") :count active)
                (list :key 'done   :label (if narrow-p "3 Ok" "3 Done")    :count done)
                (list :key 'error  :label (if narrow-p "4 Err" "4 Failed") :count err))))
    (etaf-view
     (flex :width 'stretch :height '(lh 1) :flex-shrink 0
           :align-items 'center :justify-content 'space-between
           :bgcolor (plist-get palette :surface-1)
           :border-bottom (etaf-style-border (plist-get palette :border))
           :padding '((lh 0) (ch 2))
           (flex :align-items 'center :column-gap '(ch 1) :flex-shrink 0
                 (expr (etaf-ui-icon 'spark :set 'etaf-agent :color accent :min-width 2))
                 (text :color (plist-get palette :ink-1) :font-weight 'bold
                       (if narrow-p "AGENT" "ETAF AGENT"))
                 (box :padding '((lh 0) (ch 1)) :flex-shrink 0
                      (etaf-ui-tabs :items tab-items
                                    :active scope
                                    :on-change #'etaf-agent-set-filter
                                    :framed t)))
           (flex :align-items 'center :column-gap (if wide-p '(ch 2) '(ch 1)) :flex-shrink 0
                 (text :color (if (> running 0) accent ink2) :font-weight 'bold
                       (if wide-p
                           (format "● %d/%d Workers" running max-w)
                         (format "●%d/%d" running max-w)))
                 (expr
                  (when (> waiting 0)
                    (etaf-view
                     (text :color (plist-get palette :warn) :font-weight 'bold
                           (format "⏸ %d 待批" waiting)))))
                 (expr
                  (when wide-p
                    (etaf-view
                     (text :color (if (> queued 0) (plist-get palette :warn) ink3)
                           (format "Queued %d" queued)))))
                 (text :color (plist-get palette :ok)
                       (if wide-p (format "✓ Done %d" done) (format "✓%d" done)))
                 (expr
                  (unless narrow-p
                    (etaf-view
                     (text :color accent
                           (if wide-p
                               (format "UI Eval %.1fms" eval-ms)
                             (format "%.1fms" eval-ms)))))))))))

;;;; 2. Left Sidebar (`etaf-svg-stage' concurrency ring + 3-row task cards)

(defun etaf-agent--ring-svg (running max-w palette w h)
  "Compose SVG markup for the concurrency ring gauge in a W by H box."
  (let* ((cx (/ w 2.0))
         (cy (/ h 2.0))
         (r (max 8.0 (- (min cx cy) 3.0)))
         (circ (* 2.0 float-pi r))
         (ratio (min 1.0 (/ (float (max 0 running)) (float (max 1 max-w)))))
         (filled (max (if (> running 0) 6.0 2.0) (* circ ratio)))
         (gap (max 1.0 (- circ filled)))
         (bg (or (plist-get palette :sidebar) "#181825"))
         (track (or (plist-get palette :surface-2) "#313244"))
         (accent (or (plist-get palette :accent) "#89B4FA"))
         (ink (or (plist-get palette :ink-1) "#CDD6F4"))
         (fam (format "%s" (or (face-attribute 'default :family nil t) "monospace"))))
    (concat
     (etaf-svg-rect 0 0 w h :fill bg)
     (etaf-svg-circle cx cy r :fill "none" :stroke track :stroke-width 3)
     (etaf-svg-circle cx cy r :fill "none" :stroke accent :stroke-width 3
                      :stroke-linecap "round"
                      :stroke-dasharray (format "%.2f %.2f" filled gap)
                      :transform (format "rotate(-90 %.1f %.1f)" cx cy))
     (etaf-svg-text cx (+ cy 1) (format "%d/%d" running max-w)
                    :font-family fam :font-size 10 :font-weight "bold"
                    :text-anchor "middle" :dominant-baseline "middle"
                    :fill ink))))

(defun etaf-agent--render-pool-strip (tasks palette cols)
  "Render the 2-row concurrency ring and zero-focus-theft status banner."
  (let* ((running (cl-count-if (lambda (x) (eq (plist-get x :status) 'running)) tasks))
         (waiting (cl-count-if (lambda (x) (eq (plist-get x :status) 'waiting)) tasks))
         (max-w (max 1 etaf-agent-max-concurrency))
         (sidebar-bg (plist-get palette :sidebar))
         (line1 (cond
                 ((> waiting 0)
                  (format "⏸ %d 项高危调用挂起待批  ·  按 y 放行 / n 拒绝" waiting))
                 ((> running 0)
                  "并发工作池运行中  ·  非阻塞后台调度")
                 (t
                  "并发工作池就绪  ·  按 C-c SPC 随时投递任务")))
         (line2 "T=0 现场快照 < 1ms  ·  主线程零抢焦点"))
    (etaf-view
     (flex :width 'stretch :align-items 'center :column-gap '(ch 2)
           :padding '((lh 0) (ch 2))
           :bgcolor sidebar-bg
           :border-bottom (etaf-style-border (plist-get palette :border-subtle))
           (box :flex-shrink 0
                (etaf-svg-stage
                 :rows 1 :columns 1 :cell-width 5 :cell-height 2
                 :tile-width 40 :tile-height 34
                 :cell-text (lambda (_r _c) (format " %d/%d " running max-w))
                 :cell-color (lambda (_r _c) (plist-get palette :accent))
                 :cell-background (lambda (_r _c) sidebar-bg)
                 :cell-svg (lambda (_r _c w h)
                             (etaf-agent--ring-svg running max-w palette w h))))
           (column :flex-grow 1 :min-width '(ch 0)
                   (text :color (if (> waiting 0)
                                    (plist-get palette :warn)
                                  (plist-get palette :ink-1))
                         :font-weight 'bold
                         (etaf-agent--fit-width line1 (max 14 (- cols 14))))
                   (text :color (plist-get palette :ink-3)
                         (etaf-agent--fit-width line2 (max 14 (- cols 14)))))))))

(defun etaf-agent--render-task-card (task selected-p cols compact-p palette)
  "Render one 3-row (or 2-row when COMPACT-P) spatial task card."
  (let* ((id (plist-get task :id))
         (st (plist-get task :status))
         (spec (etaf-agent--status-spec st palette))
         (sidebar-bg (plist-get palette :sidebar))
         (card-bg (if selected-p (plist-get palette :select) sidebar-bg))
         (bar-col (if selected-p (plist-get palette :accent) sidebar-bg))
         (elapsed (etaf-agent--elapsed-label task))
         (prompt-w (max 12 (- cols 14 (string-width elapsed))))
         (prompt (etaf-agent--fit-width (plist-get task :prompt) prompt-w))
         (targets (seq-take (etaf-agent--task-targets task) (if compact-p 1 2)))
         (chip-cols (apply #'+ (mapcar (lambda (s) (+ 3 (string-width s))) targets)))
         (stage-raw (or (and (eq st 'error) (plist-get task :error))
                        (plist-get task :summary)
                        (plist-get task :stage) ""))
         (stage (etaf-agent--fit-width stage-raw (max 8 (- cols 8 chip-cols)))))
    (etaf-node
     'column
     (append
      (list :key (format "task-%d" id)
            :ref (intern (format "etaf-agent-task-%d" id))
            :width 'stretch
            :background-color card-bg
            :border-left (etaf-agent--border-left bar-col 3)
            :border-bottom (etaf-style-border (plist-get palette :border-subtle))
            :padding (if compact-p '((lh 0) (ch 1)) '((lh 0) (ch 2))))
      (unless selected-p
        (list :role 'button :tab-index 0 :pointer 'hand
              :on-press (lambda () (etaf-agent-select-task id)))))
     (list
      (etaf-view
       (flex :width 'stretch :align-items 'center :justify-content 'space-between
             (flex :align-items 'center :column-gap '(ch 1) :min-width '(ch 0)
                   (box :flex-shrink 0
                        (expr (etaf-ui-icon (plist-get spec :icon)
                                            :set 'etaf-agent
                                            :color (plist-get spec :fg)
                                            :min-width 2)))
                   (text :color (if selected-p
                                    (plist-get palette :accent)
                                  (plist-get palette :ink-2))
                         :font-weight 'bold
                         (format "#%d" id))
                   (text :color (plist-get palette :ink-1)
                         :font-weight (if selected-p 'bold 'normal)
                         prompt))
             (box :flex-shrink 0
                  (text :color (if (memq st '(running waiting))
                                   (plist-get spec :fg)
                                 (plist-get palette :ink-3))
                        elapsed))))
      (etaf-view
       (flex :width 'stretch :align-items 'center :column-gap '(ch 1)
             :padding '((lh 0) (ch 0) (lh 0) (ch 3))
             (expr
              (mapcar (lambda (tg)
                        (let ((pair (etaf-agent--target-colors tg palette)))
                          (etaf-agent--render-chip tg (car pair) (cdr pair))))
                      targets))
             (text :color (if (eq st 'error)
                              (plist-get palette :danger)
                            (plist-get palette :ink-2))
                   stage)))))))

(defun etaf-agent--render-sidebar (tasks visible active-id cols compact-p palette)
  "Render left task stream pane with concurrency ring and task cards."
  (append
   (unless compact-p
     (list (etaf-agent--render-pool-strip tasks palette cols)))
   (if visible
       (mapcar (lambda (tk)
                 (etaf-agent--render-task-card
                  tk (eql (plist-get tk :id) active-id) cols compact-p palette))
               visible)
     (list (etaf-view
            (column :padding '((lh 2) (ch 3)) :item-gap '(lh 1)
                    (text :color (plist-get palette :ink-2) :font-weight 'bold
                          "当前过滤视图下暂无任务")
                    (text :color (plist-get palette :ink-3)
                          "在任意缓冲区按 C-c SPC 输入一句话即可后台并发执行。")))))))

;;;; 3. Right Main Canvas (Origin bar + Waiting banner + Multi-line Answer + Timeline)

(defun etaf-agent--render-origin-bar (task cols palette)
  "Render the single-row `T=0' Origin snapshot strip for TASK."
  (let* ((orig (plist-get task :origin))
         (buf (or (plist-get task :origin-buffer) (plist-get orig :buffer) "-"))
         (fws (plist-get orig :frameworks))
         (url (cl-some (lambda (f) (plist-get f :url)) fws))
         (file (and (plist-get orig :file)
                    (abbreviate-file-name (plist-get orig :file))))
         (extra (etaf-agent--fit-width (or url file (plist-get orig :mode) "")
                                       (max 10 (- cols 44))))
         (cap (or (plist-get task :created-at) "")))
    (etaf-view
     (flex :width 'stretch :align-items 'center :justify-content 'space-between
           :bgcolor (plist-get palette :surface-1)
           :border (etaf-style-border (plist-get palette :border-subtle))
           :padding '((lh 0) (ch 2))
           (flex :align-items 'center :column-gap '(ch 1) :min-width '(ch 0)
                 (expr (etaf-ui-icon 'origin :set 'etaf-agent
                                     :color (plist-get palette :accent) :min-width 2))
                 (text :color (plist-get palette :accent) :font-weight 'bold "T=0 Origin")
                 (text :color (plist-get palette :ink-1) :font-weight 'bold
                       (etaf-agent--fit-width buf 26))
                 (expr
                  (unless (string-empty-p extra)
                    (etaf-view
                     (text :color (plist-get palette :ink-3) (concat "· " extra))))))
           (box :flex-shrink 0
                (text :color (plist-get palette :ink-3)
                      (if (string-empty-p cap) "" (concat "Captured " cap))))))))

(defun etaf-agent--render-waiting-card (task cols palette)
  "Render the non-focus-stealing inline `G3` high-risk approval card."
  (let* ((q (plist-get task :question))
         (tool (or (plist-get q :tool) "shell"))
         (sum (etaf-agent--fit-width (or (plist-get q :summary) "") (max 20 (- cols 8)))))
    (etaf-view
     (column :width 'stretch
             :bgcolor (plist-get palette :warn-soft)
             :border-left (etaf-agent--border-left (plist-get palette :warn) 3)
             :padding '((lh 1) (ch 2))
             :item-gap '(lh 0)
             (flex :align-items 'center :column-gap '(ch 2)
                   (text :color (plist-get palette :warn) :font-weight 'bold
                         "⏸ 高危操作挂起待批（未打断当前焦点）")
                   (text :color (plist-get palette :ink-1) :font-weight 'bold tool))
             (text :color (plist-get palette :ink-2) sum)
             (text :color (plist-get palette :warn) :font-weight 'bold
                   "按 [y] 本次允许   [a] 本任务总是允许   [n] 拒绝执行")))))

(defun etaf-agent--render-answer-card (task palette)
  "Render multi-line wrapped Answer or Outcome card without clipping."
  (let* ((st (plist-get task :status))
         (ans (plist-get task :answer))
         (err (plist-get task :error))
         (sum (plist-get task :summary))
         (body (string-trim (or err ans sum (plist-get task :stage) "")))
         (bar (pcase st
                ('error (plist-get palette :danger))
                ('waiting (plist-get palette :warn))
                ('done (plist-get palette :ok))
                (_ (plist-get palette :accent))))
         (bg (if (eq st 'error)
                 (plist-get palette :danger-soft)
               (plist-get palette :surface-1)))
         (title (cond
                 ((eq st 'error) "✕ ERROR")
                 ((and ans (not (string-empty-p ans))) "✦ ANSWER")
                 ((memq st '(running queued)) "◐ LIVE PROGRESS")
                 (t "✓ OUTCOME")))
         (can-undo (plist-get task :can-undo))
         (undone (plist-get task :undone))
         (sc-p (eq (plist-get task :backend) 'superchat))
         (footer-notes
          (delq nil
                (list (when can-undo "[u] 可原子回滚缓冲区修改")
                      (when undone "✓ 已原子回滚缓冲区修改")
                      (when sc-p "完整上下文已写入 Tape · 按 [f] 切入 Superchat 多轮追问")))))
    (when (not (string-empty-p body))
      (etaf-view
       (column :width 'stretch
               :bgcolor bg
               :border-left (etaf-agent--border-left bar 3)
               :padding '((lh 1) (ch 2))
               :item-gap '(lh 1)
               (flex :width 'stretch :align-items 'center :justify-content 'space-between
                     (flex :align-items 'center :column-gap '(ch 2)
                           (text :color bar :font-weight 'bold title)
                           (expr
                            (when (and ans sum (not (equal ans sum)))
                              (etaf-view
                               (text :color (plist-get palette :ink-2)
                                     (etaf-agent--fit-width sum 52))))))
                     (text :color (plist-get palette :ink-3)
                           (or (plist-get task :finished-at)
                               (plist-get task :created-at) "")))
               (column :width 'stretch :item-gap '(lh 0)
                       (expr
                        (mapcar (lambda (para)
                                  (etaf-view
                                   (etaf-ui-label
                                    :text (if (string-empty-p para) " " para)
                                    :width 'stretch
                                    :wrap-mode 'word)))
                                (split-string body "\n"))))
               (expr
                (when footer-notes
                  (etaf-view
                   (text :color (plist-get palette :ink-3)
                         (string-join footer-notes "  ·  "))))))))))

(defun etaf-agent--render-timeline-step (step index expanded-p line-w palette)
  "Render step INDEX of the connected execution timeline within LINE-W cols."
  (let* ((kind (format "%s" (or (plist-get step :kind) "step")))
         (ok (plist-get step :ok))
         (ms (plist-get step :eval-ms))
         (at (or (plist-get step :at) ""))
         (code (plist-get step :code))
         (out (plist-get step :output))
         (node-col (cond
                    ((eq ok nil) (and (plist-get step :output) (plist-get palette :danger)))
                    ((equal kind "undo") (plist-get palette :warn))
                    ((member kind '("eval_elisp" "eval_elisp_async" "eval" "eval_async" "edit" "write"))
                     (plist-get palette :accent))
                    (t (plist-get palette :ok))))
         (eff-col (or node-col (plist-get palette :accent)))
         (rhs-w (+ 8 (string-width kind) (if (numberp ms) 8 0) (string-width at)))
         (detail (etaf-agent--fit-width (or (plist-get step :detail) kind)
                                        (max 10 (- line-w rhs-w)))))
    (etaf-view
     (column :width 'stretch
             :padding '((lh 0) (ch 1))
             :border-bottom (etaf-style-border (plist-get palette :border-subtle))
             (flex :width 'stretch :align-items 'center :justify-content 'space-between
                   (flex :align-items 'center :column-gap '(ch 1) :min-width '(ch 0)
                         (expr (etaf-ui-icon 'node :set 'etaf-agent :color eff-col :min-width 2))
                         (text :color (plist-get palette :ink-3) (format "%02d" index))
                         (text :color (plist-get palette :ink-1) detail))
                   (flex :align-items 'center :column-gap '(ch 1) :flex-shrink 0
                         (text :color eff-col :font-weight 'bold kind)
                         (expr
                          (when (numberp ms)
                            (etaf-view
                             (text :color (plist-get palette :ink-3)
                                   (format "%.1fms" ms)))))
                         (expr
                          (unless (string-empty-p at)
                            (etaf-view
                             (text :color (plist-get palette :ink-3) at))))))
             (expr
              (when (and expanded-p (or code out))
                (etaf-view
                 (column :width 'stretch
                         :bgcolor (plist-get palette :surface-1)
                         :border-left (etaf-agent--border-left eff-col 2)
                         :padding '((lh 0) (ch 2))
                         (expr
                          (when code
                            (etaf-view
                             (text :color (plist-get palette :info)
                                   (etaf-agent--fit-width
                                    (replace-regexp-in-string "[\n\r\t ]+" " " code)
                                    (max 18 (- line-w 8)))))))
                         (expr
                          (when out
                            (etaf-view
                             (text :color (if (and (plist-get step :output) (null ok))
                                              (plist-get palette :danger)
                                            (plist-get palette :ink-2))
                                   (etaf-agent--fit-width
                                    (concat "=> " (replace-regexp-in-string "[\n\r]+" " " out))
                                    (max 18 (- line-w 8)))))))))))))))

(defun etaf-agent--render-detail (task expanded-ids cols palette)
  "Render the right main canvas for selected TASK across COLS columns."
  (if (null task)
      (etaf-view
       (column :width 'stretch :padding '((lh 3) (ch 4)) :item-gap '(lh 1)
               (flex :align-items 'center :column-gap '(ch 1)
                     (expr (etaf-ui-icon 'spark :set 'etaf-agent
                                         :color (plist-get palette :accent) :min-width 2))
                     (text :color (plist-get palette :ink-1) :font-weight 'bold
                           "Emacs Universal Background Agent · Read-Only Live UI"))
               (text :color (plist-get palette :ink-2)
                     "在任意缓冲区（普通代码、Org、Dired、EGFX 浏览器或 ETAF 应用）按 C-c SPC 输入一句话。")
               (text :color (plist-get palette :ink-3)
                     "任务在后台并发运行，零弹窗抢焦点；完成后可按 f 切入 Superchat 追问，或按 u 原子回滚修改。")))
    (let* ((id (plist-get task :id))
           (st (plist-get task :status))
           (spec (etaf-agent--status-spec st palette))
           (targets (etaf-agent--task-targets task))
           (compact-detail-p (< cols 68))
           (hdr-targets (seq-take targets (if compact-detail-p 1 3)))
           (steps (plist-get task :steps))
           (elapsed (etaf-agent--elapsed-label task))
           (eval-ms (etaf-agent--task-eval-ms task))
           (elapsed-lbl (cond ((string-empty-p elapsed) "")
                              (compact-detail-p elapsed)
                              (t (concat "Elapsed " elapsed))))
           (eval-lbl (format (if compact-detail-p "· %.1fms" "· Main-thread %.1fms")
                             eval-ms))
           (line-w (max 26 (- cols 6)))
           (expanded-p (not (null (memq id expanded-ids)))))
      (etaf-view
       (column :width 'stretch :padding '((lh 1) (ch 3)) :item-gap '(lh 1)
               (flex :width 'stretch :align-items 'center :justify-content 'space-between
                     (flex :align-items 'center :column-gap '(ch 1) :min-width '(ch 0)
                           (text :color (plist-get palette :accent) :font-weight 'bold
                                 (format "TASK #%d" id))
                           (expr (etaf-agent--render-chip (plist-get spec :label)
                                                          (plist-get spec :fg)
                                                          (plist-get spec :bg)))
                           (expr
                            (mapcar (lambda (tg)
                                      (let ((pair (etaf-agent--target-colors tg palette)))
                                        (etaf-agent--render-chip tg (car pair) (cdr pair))))
                                    hdr-targets)))
                     (flex :align-items 'center :column-gap '(ch 1) :flex-shrink 0
                           (text :color (plist-get palette :ink-2) elapsed-lbl)
                           (text :color (plist-get palette :ok) eval-lbl)))
               (etaf-ui-label :text (or (plist-get task :prompt) "")
                              :variant 'strong
                              :width 'stretch
                              :wrap-mode 'word)
               (expr (etaf-agent--render-origin-bar task cols palette))
               (expr
                (when (eq st 'waiting)
                  (etaf-agent--render-waiting-card task cols palette)))
               (expr (etaf-agent--render-answer-card task palette))
               (flex :width 'stretch :align-items 'center :justify-content 'space-between
                     (text :color (plist-get palette :ink-3) :font-weight 'bold
                           (format "EXECUTION TIMELINE  ·  %d steps  ·  press v to %s code"
                                   (length steps) (if expanded-p "fold" "expand")))
                     (expr
                      (when (plist-get task :tape)
                        (etaf-view
                         (text :color (plist-get palette :ink-3)
                               (format "Tape %s" (plist-get task :tape)))))))
               (column :width 'stretch
                       (expr
                        (if steps
                            (cl-loop for s in steps for i from 1
                                     collect (etaf-agent--render-timeline-step
                                              s i (or expanded-p (= i 2)) line-w palette))
                          (list (etaf-view
                                 (text :color (plist-get palette :ink-3)
                                       "等待首个推理与工具轮次返回…")))))))))))

;;;; 4. Responsive Workspace Layout & Root Component

(defun etaf-agent--hint-items (active-task cols)
  "Build responsive bottom `etaf-ui-key-hint-bar' items for ACTIVE-TASK."
  (let ((st (plist-get active-task :status))
        (can-undo (plist-get active-task :can-undo))
        (narrow-p (< cols 96)))
    (cond
     ((eq st 'waiting)
      '(("j/k" . "Select") ("y/a/n" . "Approve/Deny") ("f" . "Follow-up")
        ("x" . "Cancel") ("q" . "Close")))
     (narrow-p
      '(("j/k" . "Sel") ("1-4" . "Lens") ("v" . "Code")
        ("f" . "Chat") ("q" . "Quit")))
     (t
      (append '(("j/k" . "Select") ("1-4" . "Lens") ("v" . "Toggle Code")
                ("f" . "Follow-up"))
              (when can-undo '(("u" . "Undo")))
              '(("x" . "Cancel Task") ("c" . "Clear Done") ("q" . "Close")))))))

(defun etaf-agent--render-body (wide-p left-cols right-cols cols tasks visible active-task expanded-ids palette)
  "Render wide two-column split or narrow single-column stacked workspace."
  (let ((active-id (plist-get active-task :id)))
    (if wide-p
        (etaf-view
         (flex :width 'stretch :flex-grow 1 :flex-basis 'auto :min-height '(lh 0)
               :align-items 'stretch
               (column :width (list 'ch left-cols)
                       :flex-shrink 0
                       :overflow 'scroll
                       :pane '(:id etaf-agent-stream :label "Task Stream")
                       :bgcolor (plist-get palette :sidebar)
                       :border-right (etaf-style-border (plist-get palette :border))
                       (expr (etaf-agent--render-sidebar
                              tasks visible active-id left-cols nil palette)))
               (column :flex-basis '(ch 0)
                       :flex-grow 1
                       :overflow 'scroll
                       :pane '(:id etaf-agent-detail :label "Task Timeline")
                       :bgcolor (plist-get palette :surface-0)
                       (expr (etaf-agent--render-detail
                              active-task expanded-ids right-cols palette)))))
      (etaf-view
       (column :width 'stretch :flex-grow 1 :flex-basis 'auto :min-height '(lh 0)
               :overflow 'scroll
               :bgcolor (plist-get palette :surface-0)
               (column :width 'stretch
                       :bgcolor (plist-get palette :sidebar)
                       :border-bottom (etaf-style-border (plist-get palette :border))
                       (expr (etaf-agent--render-sidebar
                              tasks visible active-id cols t palette)))
               (expr (etaf-agent--render-detail
                      active-task expanded-ids cols palette)))))))

(etaf-define-component etaf-agent-root-view (&key keys)
  :bindings ((theme-ref (etaf-dual-theme-ref :app 'etaf-agent)))
  :setup
  (etaf-theme-provide theme-ref)
  :render
  (let* ((_ (etaf-value theme-ref))
         (palette (etaf-agent-palette))
         (rt (etaf-current-runtime))
         (cols (max 44 (if (and rt (etaf-runtime-mounted-p rt))
                           (etaf-canvas-columns rt)
                         108)))
         (rows (max 10 (or (and rt (etaf-runtime-mounted-p rt)
                                (when-let* ((buf (etaf-runtime-buffer rt))
                                            (win (get-buffer-window buf t)))
                                  (window-body-height win)))
                           28)))
         (wide-p (>= cols 96))
         (left-cols (if wide-p (min 56 (max 38 (/ (* cols 41) 100))) cols))
         (right-cols (if wide-p (max 36 (- cols left-cols 1)) cols))
         (all-tasks (etaf-value etaf-agent--tasks-ref))
         (scope (etaf-value etaf-agent--filter-ref))
         (expanded-ids (etaf-value etaf-agent--expanded-ref))
         (visible (etaf-agent--filter-tasks all-tasks scope))
         (sel-id (etaf-value etaf-agent--selected-ref))
         (active-task (or (cl-find-if (lambda (x) (eql (plist-get x :id) sel-id)) visible)
                          (car visible))))
    (etaf-view
     (flex :flex-direction 'column
           :width 'stretch
           :height (list 'lh rows)
           :overflow 'hidden
           :box-sizing 'border-box
           :bgcolor (plist-get palette :surface-0)
           :color (plist-get palette :ink-1)
           :keys keys
           :help '("Read-only concurrent task monitor for ETAF Agent."
                   "Customize camera keys via `etaf-agent-keys'.")
           (expr (etaf-agent--render-header palette all-tasks scope cols))
           (expr (etaf-agent--render-body
                  wide-p left-cols right-cols cols all-tasks visible
                  active-task expanded-ids palette))
           (flex :width 'stretch
                 :height '(lh 1)
                 :flex-shrink 0
                 :align-items 'center
                 :padding '((lh 0) (ch 2))
                 :bgcolor (plist-get palette :surface-1)
                 :border-top (etaf-style-border (plist-get palette :border))
                 (etaf-ui-key-hint-bar
                  :items (etaf-agent--hint-items active-task cols)))))))

(provide 'etaf-agent-views)
;;; etaf-agent-views.el ends here
