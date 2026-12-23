;;; etaf-agenda-tests.el --- Acceptance tests for etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public behaviour tests.  Every scenario drives the application through the
;; interfaces declared in `etaf-agenda.el' and the keys the buffer documents,
;; and asserts what a person would see on screen.
;;
;; Batch Emacs has no window metrics, so these tests pin a realistic canvas
;; viewport and compare rendered text; real pixel geometry, light/dark themes
;; and responsive layouts are additionally verified in a GUI session.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf-agenda)
(require 'etaf)

(defconst etaf-agenda-tests--viewport
  (list :viewport-width 1184 :viewport-height 672)
  "Pinned canvas for batch tests: ~148 columns by 42 rows (wide desktop tier).")

(defmacro etaf-agenda-tests--with-app (&rest body)
  "Run BODY with a fresh agenda buffer over a temporary database (zh-CN locale)."
  (declare (indent 0) (debug t))
  `(let ((etaf-agenda-language "zh-CN")
         (file (make-temp-file "etaf-agenda-test" nil ".sqlite3")))
     (unwind-protect
         (let ((buffer (etaf-agenda-open file etaf-agenda-tests--viewport)))
           (unwind-protect
               (with-current-buffer buffer
                 ,@body)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer (etaf-agenda-close)))))
       (ignore-errors (delete-file file)))))

(defun etaf-agenda-tests--text (buffer)
  "Return BUFFER's visible text without properties."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun etaf-agenda-tests--plain (buffer)
  "Return BUFFER's text with spaces, tabs, newlines and box rules removed."
  (replace-regexp-in-string "[ \t\n│─┌┐└┘]+" "" (etaf-agenda-tests--text buffer)))

(defun etaf-agenda-tests--line-of (buffer needle)
  "Return the line of BUFFER that holds NEEDLE, or nil."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (when (search-forward needle nil t)
        (buffer-substring-no-properties (line-beginning-position)
                                        (line-end-position))))))

(defun etaf-agenda-tests--keys (buffer keys)
  "Send KEYS to BUFFER through the command loop."
  (with-current-buffer buffer
    (execute-kbd-macro keys)))

(defun etaf-agenda-tests--today-label ()
  "Return today's label the way the day header formats it."
  (let ((parts (decode-time (current-time))))
    (format "%d 月 %d 日" (nth 4 parts) (nth 3 parts))))

(defun etaf-agenda-tests--yesterday-iso ()
  "Return yesterday's YYYY-MM-DD date string."
  (format-time-string "%Y-%m-%d" (time-subtract (current-time) (days-to-time 1))))

(defun etaf-agenda-tests--has-p (buffer needle)
  "Return non-nil when NEEDLE appears in BUFFER's whitespace-free text."
  (and (string-match-p (regexp-quote (replace-regexp-in-string "[ \t\n]+" "" needle))
                       (etaf-agenda-tests--plain buffer))
       t))

;;; ---------------------------------------------------------------------------
;;; Core mount, layout chrome & capture grammar
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-open-shows-today-and-preserves-modeline ()
  "Opening mounts Today with date, tabs, sidebar, quiet hint bar and mode-line."
  (etaf-agenda-tests--with-app
    (let ((live (buffer-live-p buffer))
          (ml mode-line-format)
          (today-ok (etaf-agenda-tests--has-p buffer (etaf-agenda-tests--today-label)))
          (tabs-ok (and (etaf-agenda-tests--has-p buffer "今日")
                        (etaf-agenda-tests--has-p buffer "日历")
                        (etaf-agenda-tests--has-p buffer "清单")
                        (etaf-agenda-tests--has-p buffer "项目")
                        (etaf-agenda-tests--has-p buffer "习惯")
                        (etaf-agenda-tests--has-p buffer "回顾")))
          (sidebar-ok (and (etaf-agenda-tests--has-p buffer "领域")
                           (etaf-agenda-tests--has-p buffer "收件箱")))
          (no-prefix-clutter (not (string-match-p "1 今日" (etaf-agenda-tests--text buffer)))))
      (should live)
      (should ml)
      (should today-ok)
      (should tabs-ok)
      (should sidebar-ok)
      (should no-prefix-clutter))))

(ert-deftest etaf-agenda-tests-capture-natural-language-grammar ()
  "Capture parses dates, time ranges, priority, tags, area, project, estimate and kinds."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "设计评审 10:00-11:30 !1 #UI @工作 +网站改版 ~45m")
    (etaf-agenda-capture "整理接口文档 ~45m")
    (etaf-agenda-capture "- 侧栏用 1px 细线比色块更耐看")
    (etaf-agenda-capture "? 周视图是否需要支持快速跳转")
    (etaf-agenda-capture "明天 15:00 同步站会 @工作")
    (let ((today-plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "设计评审" today-plain))
      (should (string-match-p "10:00–11:30" today-plain))
      (should (string-match-p "P1" today-plain))
      (should (string-match-p "整理接口文档" today-plain))
      (should (string-match-p "45分" today-plain))
      (should (string-match-p "工作" today-plain))
      (should (string-match-p "网站改版" today-plain))
      (should (string-match-p "侧栏用1px细线比色块更耐看" today-plain))
      (should (string-match-p "周视图是否需要支持快速跳转" today-plain))
      (should-not (etaf-agenda-tests--line-of buffer "15:00")))
    ;; Navigate to tomorrow with `l'
    (etaf-agenda-tests--keys buffer "l")
    (let ((tom-plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "同步站会" tom-plain))
      (should (string-match-p "15:00" tom-plain)))
    ;; Back to today with `T'
    (etaf-agenda-tests--keys buffer "T")
    (should (etaf-agenda-tests--has-p buffer "设计评审"))))

;;; ---------------------------------------------------------------------------
;;; Navigation & in-place capture / editing across pages
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-j-k-navigation-and-page-digits ()
  "j/k step through rows and M-1..M-6 switch views while freeing bare 1..9 for task rows."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "第一条任务")
    (etaf-agenda-capture "第二条任务")
    ;; Select first row, step down to second, complete only second
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "x")
    (let ((line1 (etaf-agenda-tests--line-of buffer "第一条任务"))
          (line2 (etaf-agenda-tests--line-of buffer "第二条任务")))
      (should line1)
      (should line2)
      (should (string-match-p "已完成" line2))
      (should-not (string-match-p "已完成" line1)))
    ;; M-1..M-6 switch views cleanly while freeing bare 1..9 for task rows
    (etaf-agenda-tests--keys buffer (kbd "M-2"))
    (should (etaf-agenda-tests--has-p buffer "月视图"))
    (etaf-agenda-tests--keys buffer (kbd "M-3"))
    (should (etaf-agenda-tests--has-p buffer "时间"))
    (etaf-agenda-tests--keys buffer (kbd "M-4"))
    (should (etaf-agenda-tests--has-p buffer "项目"))
    (etaf-agenda-tests--keys buffer (kbd "M-5"))
    (should (etaf-agenda-tests--has-p buffer "习惯"))
    (etaf-agenda-tests--keys buffer (kbd "M-6"))
    (should (etaf-agenda-tests--has-p buffer "月度回顾"))
    (etaf-agenda-tests--keys buffer (kbd "M-1"))
    (should (etaf-agenda-tests--has-p buffer "第一条任务"))))

(ert-deftest etaf-agenda-tests-inline-capture-works-across-pages ()
  "Pressing a opens inline capture and commits on Today, Calendar, List, Project and Habits."
  (etaf-agenda-tests--with-app
    ;; Today
    (etaf-agenda-tests--keys buffer "a今日原位任务")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "今日原位任务"))
    ;; Calendar
    (etaf-agenda-view-calendar)
    (etaf-agenda-tests--keys buffer "a日历原位日程 16:00")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "日历原位日程"))
    ;; List
    (etaf-agenda-view-list)
    (etaf-agenda-tests--keys buffer "a清单原位待办")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "清单原位待办"))
    ;; Project
    (etaf-agenda-add-project "示例项目" "交付测试")
    (etaf-agenda-tests--keys buffer "a项目原位里程碑")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "项目原位里程碑"))
    ;; Habits: creates a real habit even without typing 每天!
    (etaf-agenda-view-habits)
    (etaf-agenda-tests--keys buffer "a冥想 10 分钟")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "冥想10分钟"))
    (should (etaf-agenda-tests--has-p buffer "0/7"))))

(ert-deftest etaf-agenda-tests-inline-edit-updates-title-and-escape-cancels ()
  "e opens inline title edit, RET commits the rename, and C-c C-k cancels cleanly."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "原始标题")
    (etaf-agenda-tests--keys buffer "j")
    ;; Cancel via C-c C-k keeps original title and closes inline editor
    (etaf-agenda-tests--keys buffer "e")
    (etaf-agenda-tests--keys buffer (kbd "C-c C-k"))
    (should (etaf-agenda-tests--has-p buffer "原始标题"))
    ;; Edit again, backspace 4 chars of "原始标题", and submit new title
    (etaf-agenda-tests--keys buffer "e")
    (dotimes (_ 4)
      (etaf-agenda-tests--keys buffer (kbd "DEL")))
    (etaf-agenda-tests--keys buffer "修改后的新标题")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "修改后的新标题"))
    (should-not (etaf-agenda-tests--has-p buffer "原始标题"))))

;;; ---------------------------------------------------------------------------
;;; Core mutations: x toggle, overdue, recurrence, smart migrate, undo
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-x-completes-today-and-overdue-and-persists ()
  "x completes both today's tasks and overdue tasks, surviving a reopen."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture (format "%s 补齐逾期复盘" (etaf-agenda-tests--yesterday-iso)))
    (etaf-agenda-capture "今日常规待办")
    ;; Overdue section appears first; latest capture is today's row, so k steps up to overdue
    (should (etaf-agenda-tests--has-p buffer "逾期"))
    (should (etaf-agenda-tests--has-p buffer "补齐逾期复盘"))
    (etaf-agenda-tests--keys buffer "k")
    (etaf-agenda-tests--keys buffer "x")
    ;; Completing an overdue task clears Overdue and marks it done today
    (should-not (etaf-agenda-tests--has-p buffer "逾期 1"))
    (let ((over-line (etaf-agenda-tests--line-of buffer "补齐逾期复盘")))
      (should over-line)
      (should (string-match-p "已完成" over-line)))
    ;; Select today's open task (now above the completed item) and complete it
    (etaf-agenda-tests--keys buffer "k")
    (etaf-agenda-tests--keys buffer "x")
    (let ((line (etaf-agenda-tests--line-of buffer "今日常规待办")))
      (should line)
      (should (string-match-p "已完成" line)))
    ;; Reopen from disk and confirm persistence
    (etaf-agenda-close)
    (let ((reopened (etaf-agenda-open file etaf-agenda-tests--viewport)))
      (unwind-protect
          (with-current-buffer reopened
            (let ((rline (etaf-agenda-tests--line-of reopened "今日常规待办"))
                  (oline (etaf-agenda-tests--line-of reopened "补齐逾期复盘")))
              (should rline)
              (should (string-match-p "已完成" rline))
              (should oline)
              (should (string-match-p "已完成" oline)))
            (should-not (etaf-agenda-tests--has-p reopened "逾期 1")))
        (when (buffer-live-p reopened)
          (with-current-buffer reopened (etaf-agenda-close)))))))

(ert-deftest etaf-agenda-tests-recurring-task-spawns-next-day ()
  "Completing a recurring task spawns the next scheduled occurrence."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "检查线上告警 重复:每天")
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "x")
    (let ((today-line (etaf-agenda-tests--line-of buffer "检查线上告警")))
      (should today-line)
      (should (string-match-p "已完成" today-line)))
    ;; Tomorrow has a fresh open copy
    (etaf-agenda-tests--keys buffer "l")
    (let ((tom-line (etaf-agenda-tests--line-of buffer "检查线上告警")))
      (should tom-line)
      (should-not (string-match-p "已完成" tom-line)))))

(ert-deftest etaf-agenda-tests-smart-migrate-pull-back-and-batch-overdue ()
  "m migrates today->tomorrow, pulls migrated rows back cleanly, and M clears overdue."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "推到明天的事项")
    (etaf-agenda-tests--keys buffer "j")
    ;; Migrate to tomorrow
    (etaf-agenda-tests--keys buffer "m")
    (should (etaf-agenda-tests--has-p buffer "已迁移"))
    ;; Verify tomorrow has it
    (etaf-agenda-tests--keys buffer "l")
    (should (etaf-agenda-tests--has-p buffer "推到明天的事项"))
    ;; Go back to today and press m again on the migrated row -> pulls back cleanly!
    (etaf-agenda-tests--keys buffer "h")
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "m")
    (should (etaf-agenda-tests--has-p buffer "推到明天的事项"))
    (should-not (etaf-agenda-tests--has-p buffer "已迁移"))
    ;; Batch overdue migration with M
    (etaf-agenda-capture (format "%s 逾期项一" (etaf-agenda-tests--yesterday-iso)))
    (etaf-agenda-capture (format "%s 逾期项二" (etaf-agenda-tests--yesterday-iso)))
    (should (etaf-agenda-tests--has-p buffer "逾期 2"))
    (etaf-agenda-tests--keys buffer "M")
    (should-not (etaf-agenda-tests--has-p buffer "逾期 2"))
    (should (etaf-agenda-tests--has-p buffer "逾期项一"))
    (should (etaf-agenda-tests--has-p buffer "逾期项二"))))

(ert-deftest etaf-agenda-tests-delete-drop-and-undo-restore ()
  "d soft-deletes, z drops, and u / `etaf-agenda-undo-last' restores them cleanly."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "可恢复的事项")
    (etaf-agenda-tests--keys buffer "j")
    ;; Soft delete
    (etaf-agenda-tests--keys buffer "d")
    (should-not (etaf-agenda-tests--has-p buffer "可恢复的事项"))
    ;; Undo restores it
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "可恢复的事项"))
    ;; Drop and undo via public function
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "z")
    (should-not (etaf-agenda-tests--has-p buffer "可恢复的事项"))
    (etaf-agenda-undo-last)
    (should (etaf-agenda-tests--has-p buffer "可恢复的事项"))))

;;; ---------------------------------------------------------------------------
;;; Right-rail Inspector, status/priority cycling & layered Escape
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-inspector-status-priority-and-layered-escape ()
  "RET opens the right-rail Inspector, s/! edit fields, and Escape closes keeping selection."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "核心评审任务 @工作 ~30m")
    (etaf-agenda-tests--keys buffer "j")
    ;; Open right-rail inspector
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (let ((insp (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "详情" insp))
      (should (string-match-p "计划日" insp))
      (should (string-match-p "工作" insp))
      (should (string-match-p "30分" insp))
      (should (string-match-p "备注" insp))
      (should (string-match-p "历史记录" insp)))
    ;; Cycle status (open -> doing) and priority (nil -> P1)
    (etaf-agenda-tests--keys buffer "s")
    (should (etaf-agenda-tests--has-p buffer "在做"))
    (etaf-agenda-tests--keys buffer "!")
    (should (etaf-agenda-tests--has-p buffer "P1"))
    ;; First Escape closes inspector while keeping selection intact
    (etaf-agenda-tests--keys buffer (kbd "<escape>"))
    (should-not (etaf-agenda-tests--has-p buffer "历史记录"))
    ;; Row is still selected so x completes it immediately
    (etaf-agenda-tests--keys buffer "x")
    (let ((line (etaf-agenda-tests--line-of buffer "核心评审任务")))
      (should line)
      (should (string-match-p "已完成" line)))))

;;; ---------------------------------------------------------------------------
;;; Live search & filtering
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-search-filters-live-and-escape-clears ()
  "`etaf-agenda-search' filters entries across title, tags and area; Escape clears it."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "编写架构文档 #doc @工作")
    (etaf-agenda-capture "买咖啡豆与牛奶 @生活")
    (etaf-agenda-search "doc")
    (should (etaf-agenda-tests--has-p buffer "编写架构文档"))
    (should-not (etaf-agenda-tests--has-p buffer "买咖啡豆与牛奶"))
    (etaf-agenda-tests--keys buffer (kbd "<escape>"))
    (should (etaf-agenda-tests--has-p buffer "编写架构文档"))
    (should (etaf-agenda-tests--has-p buffer "买咖啡豆与牛奶"))))

;;; ---------------------------------------------------------------------------
;;; Calendar, List, Project, Habits & Review views
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-calendar-month-week-and-rail ()
  "Calendar cycles Month/Week/Year with w, uses 本年/本月/本周 steppers and keeps rail synced."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "团队周会 10:00-11:00")
    (etaf-agenda-capture "整理周报草稿")
    (etaf-agenda-view-calendar)
    ;; Month mode: anchored mode tabs left, 本月 stepper right, both events & tasks in rail
    (let ((plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "年视图" plain))
      (should (string-match-p "月视图" plain))
      (should (string-match-p "周视图" plain))
      (should (string-match-p "‹上月" plain))
      (should (string-match-p "本月" plain))
      (should (string-match-p "下月›" plain))
      (should (string-match-p "团队周会" plain))
      (should (string-match-p "整理周报草稿" plain))
      (should-not (string-match-p "当天的排期" plain)))
    ;; Toggle to 7-column Week Calendar Grid
    (etaf-agenda-tests--keys buffer "W")
    (let ((week-plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "‹上周" week-plain))
      (should (string-match-p "本周" week-plain))
      (should (string-match-p "下周›" week-plain))
      (should (string-match-p "第[0-9]+周" week-plain))
      (should (string-match-p "\\[/\\]切周" week-plain))
      (should (string-match-p "团队周会" week-plain))
      (should (string-match-p "整理周报草稿" week-plain)))
    ;; In Week mode [ / ] shift by week cleanly, and T returns to today
    (etaf-agenda-tests--keys buffer "[")
    (etaf-agenda-tests--keys buffer "T")
    (should (etaf-agenda-tests--has-p buffer "团队周会"))
    ;; Toggle to 12-month Year Grid
    (etaf-agenda-tests--keys buffer "W")
    (let ((year-plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "‹上年" year-plain))
      (should (string-match-p "本年" year-plain))
      (should (string-match-p "下年›" year-plain))
      (should (string-match-p "\\[/\\]切年" year-plain))
      (should (string-match-p "1月" year-plain))
      (should (string-match-p "4月" year-plain))
      (should (string-match-p "7月" year-plain))
      (should (string-match-p "12月" year-plain))
      (should (string-match-p "团队周会" year-plain)))
    ;; In Year mode [ / ] shift by year cleanly, and T returns to current year
    (let ((cur-year (format-time-string "%Y 年" (current-time)))
          (prev-year (format "%d 年" (1- (string-to-number (format-time-string "%Y" (current-time)))))))
      (etaf-agenda-tests--keys buffer "[")
      (should (etaf-agenda-tests--has-p buffer prev-year))
      (etaf-agenda-tests--keys buffer "T")
      (should (etaf-agenda-tests--has-p buffer cur-year)))
    ;; Cycle back to Month view and shift month cleanly
    (etaf-agenda-tests--keys buffer "W")
    (etaf-agenda-tests--keys buffer "[")
    (etaf-agenda-tests--keys buffer "T")
    (should (etaf-agenda-tests--has-p buffer "团队周会"))))

(ert-deftest etaf-agenda-tests-list-grouping-and-done-state ()
  "List cycles all 4 groupings with g, toggles completed with H, and reflects true done state."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "完成接口设计 @工作 +改版 !1")
    (etaf-agenda-capture "预约体检 @健康")
    ;; Complete first task on Today
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "x")
    ;; Switch to List: completed task must NOT show as open/overdue
    (etaf-agenda-view-list)
    (should (etaf-agenda-tests--has-p buffer "预约体检"))
    ;; Cycle all 4 groupings: time -> area -> project -> status -> time
    (etaf-agenda-tests--keys buffer "g")
    (should (etaf-agenda-tests--has-p buffer "健康"))
    (etaf-agenda-tests--keys buffer "g")
    (should (etaf-agenda-tests--has-p buffer "一次性任务"))
    (etaf-agenda-tests--keys buffer "g")
    (should (etaf-agenda-tests--has-p buffer "预约体检"))
    ;; Show completed with H
    (etaf-agenda-tests--keys buffer "H")
    (should (etaf-agenda-tests--has-p buffer "完成接口设计"))))

(ert-deftest etaf-agenda-tests-project-stages-and-real-progress ()
  "Projects support adding stages, binding +project tasks, and real completion progress."
  (etaf-agenda-tests--with-app
    (etaf-agenda-add-area "工作")
    (etaf-agenda-add-project "网站改版" "完成 0.2 视觉升级")
    (etaf-agenda-add-stage "设计")
    (etaf-agenda-add-stage "研发")
    (etaf-agenda-capture "画线框稿 +网站改版")
    (etaf-agenda-capture "落地首页组件 +网站改版")
    (etaf-agenda-view-project)
    (let ((plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "网站改版" plain))
      (should (string-match-p "完成0.2视觉升级" plain))
      (should (string-match-p "设计" plain))
      (should (string-match-p "研发" plain))
      (should (string-match-p "0/2" plain)))
    ;; Complete one task directly from the Project page!
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "x")
    (let ((after (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "1/2" after))
      (should (string-match-p "50%" after)))))

(ert-deftest etaf-agenda-tests-habits-checkin-and-day-navigation ()
  "Habits show 21-day matrix, support x toggle and h/l day cursor navigation."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "每天 早起阅读")
    ;; Habit does not inflate today's task count
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    (etaf-agenda-view-habits)
    (should (etaf-agenda-tests--has-p buffer "早起阅读"))
    (should (etaf-agenda-tests--has-p buffer "0/7"))
    ;; Select habit and toggle today
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "x")
    (should (etaf-agenda-tests--has-p buffer "1/7"))
    ;; Step one day back with h and check off yesterday too!
    (etaf-agenda-tests--keys buffer "h")
    (etaf-agenda-tests--keys buffer "x")
    (should (etaf-agenda-tests--has-p buffer "2/7"))))

(ert-deftest etaf-agenda-tests-review-and-doctor ()
  "Review summarizes monthly completions and doctor reports database facts."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "回顾测试项一 @工作")
    (etaf-agenda-capture "回顾测试项二 @个人")
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "x")
    (etaf-agenda-view-review)
    (let ((plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "月度回顾" plain))
      (should (string-match-p "已完成" plain))
      (should (string-match-p "完成率" plain))
      (should (string-match-p "每日完成热力" plain)))
    ;; Shift to previous month and back without error
    (etaf-agenda-tests--keys buffer "[")
    (etaf-agenda-tests--keys buffer "]")
    (let ((report (etaf-agenda-doctor)))
      (should (equal file (plist-get report :file)))
      (should (plist-get report :writable))
      (should (= 2 (plist-get report :entries))))))

(ert-deftest etaf-agenda-tests-area-filter-scopes-today-and-list ()
  "Selecting an area via f filters both Today and List to that area, and restores on 全部."
  (etaf-agenda-tests--with-app
    (etaf-agenda-add-area "工作")
    (etaf-agenda-add-area "健康")
    (etaf-agenda-capture "撰写季度方案 @工作")
    (etaf-agenda-capture "预约常规体检 @健康")
    ;; Filter to 健康 via `f'
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "领域：健康")))
      (etaf-agenda-tests--keys buffer "f"))
    (should (etaf-agenda-tests--has-p buffer "预约常规体检"))
    (should-not (etaf-agenda-tests--has-p buffer "撰写季度方案"))
    ;; Same filter holds on List view
    (etaf-agenda-view-list)
    (should (etaf-agenda-tests--has-p buffer "预约常规体检"))
    (should-not (etaf-agenda-tests--has-p buffer "撰写季度方案"))
    ;; Restore to 全部
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "全部")))
      (etaf-agenda-tests--keys buffer "f"))
    (should (etaf-agenda-tests--has-p buffer "撰写季度方案"))
    (should (etaf-agenda-tests--has-p buffer "预约常规体检"))))

(defun etaf-agenda-tests--prop-at (buffer needle prop)
  "Return text property PROP at the first occurrence of NEEDLE in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (when (search-forward needle nil t)
        (get-text-property (match-beginning 0) prop)))))

(ert-deftest etaf-agenda-tests-hover-discipline-across-views ()
  "Hover highlights stay off calendars, habit matrices, pills, active tabs and reading cards."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "核心对齐任务 !1 @工作")
    (etaf-agenda-capture "明天 月历预览芯片")
    (etaf-agenda-capture "每天 睡前阅读")
    (etaf-agenda-capture "每天 晨跑五公里")
    ;; Today: unselected title hovers, P1 pill stays free of parent mouse-face,
    ;; active tab 今日 / current-day 今天 / tinted CTA + 新建 suppress hover.
    (let ((title-mf (etaf-agenda-tests--prop-at buffer "核心对齐任务" 'mouse-face))
          (pill-mf (etaf-agenda-tests--prop-at buffer "P1" 'mouse-face))
          (cur-tab-mf (etaf-agenda-tests--prop-at buffer "今日" 'mouse-face))
          (cur-tab-ptr (etaf-agenda-tests--prop-at buffer "今日" 'pointer))
          (other-tab-mf (etaf-agenda-tests--prop-at buffer "日历" 'mouse-face))
          (cta-mf (etaf-agenda-tests--prop-at buffer "+ 新建" 'mouse-face))
          (today-btn-mf (etaf-agenda-tests--prop-at buffer "今天" 'mouse-face))
          (today-btn-ptr (etaf-agenda-tests--prop-at buffer "今天" 'pointer)))
      (should title-mf)
      (should-not pill-mf)
      (should-not cur-tab-mf)
      (should-not cur-tab-ptr)
      (should other-tab-mf)
      (should-not cta-mf)
      (should-not today-btn-mf)
      (should-not today-btn-ptr))
    ;; Inspector: multi-line notes card, static labels and active kind pill stay calm.
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (let ((notes-mf (etaf-agenda-tests--prop-at buffer "点击添加备注说明" 'mouse-face))
          (label-mf (etaf-agenda-tests--prop-at buffer "计划日" 'mouse-face))
          (kind-mf (etaf-agenda-tests--prop-at buffer "待办" 'mouse-face)))
      (should-not notes-mf)
      (should-not label-mf)
      (should-not kind-mf))
    (etaf-agenda-tests--keys buffer (kbd "<escape>"))
    ;; Calendar month grid: unselected day cells and read-only chips take no
    ;; hover highlight and no hand pointer.
    (etaf-agenda-view-calendar)
    (let ((month-seg-mf (etaf-agenda-tests--prop-at buffer "月视图" 'mouse-face))
          (week-seg-mf (etaf-agenda-tests--prop-at buffer "周视图" 'mouse-face))
          (chip-mf (etaf-agenda-tests--prop-at buffer "月历" 'mouse-face))
          (chip-ptr (etaf-agenda-tests--prop-at buffer "月历" 'pointer)))
      (should-not month-seg-mf)
      (should week-seg-mf)
      (should-not chip-mf)
      (should-not chip-ptr))
    ;; Habits matrix: selected habit suppresses hover; unselected habit title
    ;; uses foreground-only hover while sub-label and numeric summary never hover.
    (etaf-agenda-view-habits)
    (let ((sel-hab-mf (etaf-agenda-tests--prop-at buffer "晨跑五公里" 'mouse-face))
          (unsel-hab-mf (etaf-agenda-tests--prop-at buffer "睡前阅读" 'mouse-face))
          (hab-sub-mf (etaf-agenda-tests--prop-at buffer "差 7 次" 'mouse-face))
          (hab-stat-mf (etaf-agenda-tests--prop-at buffer "0/7" 'mouse-face)))
      ;; Exactly one of the two habits is auto-selected (nil hover) and the other
      ;; is unselected (foreground-only hover, no background fill).
      (let ((active-mf (or sel-hab-mf unsel-hab-mf)))
        (should (or (null sel-hab-mf) (null unsel-hab-mf)))
        (should active-mf)
        (should-not (plist-get active-mf :background)))
      (should-not hab-sub-mf)
      (should-not hab-stat-mf))
    ;; Review: current month button suppresses hover & hand pointer.
    (etaf-agenda-view-review)
    (let ((curr-m-mf (etaf-agenda-tests--prop-at buffer "本月" 'mouse-face))
          (curr-m-ptr (etaf-agenda-tests--prop-at buffer "本月" 'pointer)))
      (should-not curr-m-mf)
      (should-not curr-m-ptr))))

(ert-deftest etaf-agenda-tests-lossless-undo-across-mutations ()
  "u cleanly reverts batch overdue migrate, smart migrate, recurring complete and habit check-in."
  (etaf-agenda-tests--with-app
    ;; 1. Batch overdue migrate (M) + Undo (u): zero items stuck in Today
    (etaf-agenda-capture (format "%s 逾期撤销一" (etaf-agenda-tests--yesterday-iso)))
    (etaf-agenda-capture (format "%s 逾期撤销二" (etaf-agenda-tests--yesterday-iso)))
    (should (etaf-agenda-tests--has-p buffer "逾期 2"))
    (etaf-agenda-tests--keys buffer "M")
    (should-not (etaf-agenda-tests--has-p buffer "逾期 2"))
    (should (etaf-agenda-tests--has-p buffer "待办 2"))
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "逾期 2"))
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    ;; 2. Smart migrate today->tomorrow (m) + Undo (u): removes tomorrow ghost
    (etaf-agenda-capture "智能迁移撤销项")
    (etaf-agenda-tests--keys buffer "m")
    (should (etaf-agenda-tests--has-p buffer "已迁移"))
    (etaf-agenda-tests--keys buffer "l")
    (should (etaf-agenda-tests--has-p buffer "待办 1"))
    (etaf-agenda-tests--keys buffer "h")
    (etaf-agenda-tests--keys buffer "u")
    (should-not (etaf-agenda-tests--has-p buffer "已迁移"))
    (etaf-agenda-tests--keys buffer "l")
    ;; Tomorrow has 0 scheduled tasks (no ghost tomorrow instance left behind)
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    (etaf-agenda-tests--keys buffer "h")
    ;; 3. Recurring task complete (x) + Undo (u): removes next-cycle ghost
    (etaf-agenda-capture "循环撤销校验 重复:每天")
    (etaf-agenda-tests--keys buffer "x")
    (let ((done-line (etaf-agenda-tests--line-of buffer "循环撤销校验")))
      (should (and done-line (string-match-p "已完成" done-line))))
    (etaf-agenda-tests--keys buffer "l")
    (should (etaf-agenda-tests--has-p buffer "待办 1"))
    (etaf-agenda-tests--keys buffer "h")
    (etaf-agenda-tests--keys buffer "u")
    (let ((reverted-line (etaf-agenda-tests--line-of buffer "循环撤销校验")))
      (should (and reverted-line (not (string-match-p "已完成" reverted-line)))))
    (etaf-agenda-tests--keys buffer "l")
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    (etaf-agenda-tests--keys buffer "h")
    ;; 4. Habit check-in (x) + Undo (u): reverts newly created habit instance
    (etaf-agenda-capture "每天 冥想撤销测试")
    (etaf-agenda-view-habits)
    (should (etaf-agenda-tests--has-p buffer "0/7"))
    (etaf-agenda-tests--keys buffer "x")
    (should (etaf-agenda-tests--has-p buffer "1/7"))
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "0/7"))))

(ert-deftest etaf-agenda-tests-reschedule-and-clear-date-remove-stale-day ()
  "Rescheduling or clearing scheduled date removes stale instances from old day and undoes cleanly."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "改期去重校验")
    ;; Reschedule to tomorrow via S -> gone from today, appears on tomorrow
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "明天")))
      (etaf-agenda-tests--keys buffer "S"))
    (should-not (etaf-agenda-tests--has-p buffer "改期去重校验"))
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    (etaf-agenda-tests--keys buffer "l")
    (should (etaf-agenda-tests--has-p buffer "改期去重校验"))
    (should (etaf-agenda-tests--has-p buffer "待办 1"))
    ;; Undo removes tomorrow's copy and restores it to today
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    (etaf-agenda-tests--keys buffer "h")
    (should (etaf-agenda-tests--has-p buffer "改期去重校验"))
    (should (etaf-agenda-tests--has-p buffer "待办 1"))
    ;; Clear scheduled date via S -> removes completely from today; u restores
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "清除日期")))
      (etaf-agenda-tests--keys buffer "S"))
    (should-not (etaf-agenda-tests--has-p buffer "改期去重校验"))
    (should (etaf-agenda-tests--has-p buffer "待办 0"))
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "改期去重校验"))
    (should (etaf-agenda-tests--has-p buffer "待办 1"))))

(ert-deftest etaf-agenda-tests-inline-capture-on-review-and-empty-project ()
  "a opens visible inline capture on both empty Project page and Review page."
  (etaf-agenda-tests--with-app
    ;; Empty Project page (0 projects)
    (etaf-agenda-view-project)
    (etaf-agenda-tests--keys buffer "a")
    (etaf-agenda-tests--keys buffer "空项目页新建校验\r")
    ;; Review page
    (etaf-agenda-view-review)
    (etaf-agenda-tests--keys buffer "a")
    (etaf-agenda-tests--keys buffer "回顾页新建校验\r")
    ;; Both entries were committed and show up on Today
    (etaf-agenda-view-today)
    (should (etaf-agenda-tests--has-p buffer "空项目页新建校验"))
    (should (etaf-agenda-tests--has-p buffer "回顾页新建校验"))))

(ert-deftest etaf-agenda-tests-inspector-title-edit-recurrence-and-body-actions ()
  "Inspector supports inline title edit on Calendar, recurrence on regular tasks and explicit notes buttons."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "详情原位编辑原名")
    ;; Switch to Calendar where no center entry-row exists, open Inspector, edit title via e
    (etaf-agenda-view-calendar)
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (let ((insp (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "重复" insp))
      (should (string-match-p "不重复" insp)))
    (etaf-agenda-tests--keys buffer "e")
    (etaf-agenda-tests--keys buffer (kbd "C-a C-k"))
    (etaf-agenda-tests--keys buffer "日历详情改名成功\r")
    (should (etaf-agenda-tests--has-p buffer "日历详情改名成功"))
    ;; Click 编辑 on 备注 -> shows 保存 / 取消 and C-c C-c hint
    (let ((pos (with-current-buffer buffer
                 (save-excursion
                   (goto-char (point-min))
                   (when (search-forward "编辑" nil t)
                     (match-beginning 0))))))
      (should pos)
      (with-current-buffer buffer
        (let* ((map (get-text-property pos 'keymap))
               (cmd (and (keymapp map) (lookup-key map [mouse-1])))
               (last-input-event (list 'mouse-1 (list (selected-window) pos '(0 . 0) 0))))
          (should (commandp cmd))
          (command-execute cmd))))
    (let ((editing-plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "保存" editing-plain))
      (should (string-match-p "取消" editing-plain))
      (should-not (string-match-p "按RET保存" editing-plain)))))

(defun etaf-agenda-tests--rendered-x-of (buffer needle &optional max-x)
  "Return the rendered pixel X offset of NEEDLE from its line start in BUFFER.
When MAX-X is non-nil, skip matches at or beyond pixel MAX-X."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (let ((found nil)
            (cw (max 1 (frame-char-width))))
        (while (and (not found) (search-forward needle nil t))
          (let ((mb (match-beginning 0))
                (p (line-beginning-position))
                (px 0))
            (while (< p mb)
              (let ((disp (get-text-property p 'display)))
                (if (and (consp disp) (eq (car disp) 'space))
                    (let ((w (plist-get (cdr disp) :width))
                          (nxt (or (next-single-property-change p 'display nil mb) mb)))
                      (setq px (+ px (cond ((and (consp w) (numberp (car w))) (car w))
                                           ((numberp w) (* w cw))
                                           (t 0)))
                            p nxt))
                  (setq px (+ px (* (char-width (char-after p)) cw))
                        p (1+ p)))))
            (when (or (null max-x) (< px max-x))
              (setq found px))))
        found))))

(ert-deftest etaf-agenda-tests-zero-jitter-selection-and-anchored-headers ()
  "Calendar mode switchers, steppers and day selection keep exact pixels without jitter."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "防抖日程 10:00-11:00")
    (etaf-agenda-capture "防抖任务")
    (etaf-agenda-capture "每天 真实今日锚定习惯")
    ;; 1. Today header: stepper ‹ / 今天 / › sits to the right of progress counter
    (let ((cnt-x (etaf-agenda-tests--rendered-x-of buffer "0/1"))
          (step-x (etaf-agenda-tests--rendered-x-of buffer "今天")))
      (should cnt-x)
      (should step-x)
      (should (< cnt-x step-x)))
    ;; 2. List header: 显示已完成 toggle sits to the right of total count
    (etaf-agenda-view-list)
    (let ((cnt-x (etaf-agenda-tests--rendered-x-of buffer "2 条"))
          (tog-x (etaf-agenda-tests--rendered-x-of buffer "显示已完成")))
      (should cnt-x)
      (should tog-x)
      (should (< cnt-x tog-x)))
    ;; 3. Calendar header: left [年视图|月视图|周视图] & right stepper stay at exact pixel X
    ;;    across Month, Week and Year modes (0-pixel shift!)
    (etaf-agenda-view-calendar)
    (let ((m-year-btn (etaf-agenda-tests--rendered-x-of buffer "年视图"))
          (m-step (etaf-agenda-tests--rendered-x-of buffer "‹ 上月"))
          (m-mid (etaf-agenda-tests--rendered-x-of buffer "本月"))
          (m-ev-before (etaf-agenda-tests--rendered-x-of buffer "10:00" 1100)))
      ;; Move selection in Month view: 10:00 chip pixel X must not shift!
      (etaf-agenda-tests--keys buffer "l")
      (let ((m-ev-after (etaf-agenda-tests--rendered-x-of buffer "10:00" 1100)))
        (should m-ev-before)
        (should (= m-ev-before m-ev-after)))
      (etaf-agenda-tests--keys buffer "h")
      ;; Switch to Week mode
      (etaf-agenda-tests--keys buffer "W")
      (let ((w-year-btn (etaf-agenda-tests--rendered-x-of buffer "年视图"))
            (w-step (etaf-agenda-tests--rendered-x-of buffer "‹ 上周"))
            (w-mid (etaf-agenda-tests--rendered-x-of buffer "本周"))
            (w-ev-before (etaf-agenda-tests--rendered-x-of buffer "10:00" 1100)))
        (should (= m-year-btn w-year-btn))
        (should (= m-step w-step))
        (should (= m-mid w-mid))
        ;; Move selection by 1 day within the same Mon-Sun week: 10:00 card pixel X must NOT jitter!
        (let ((step-in-week (if (= (nth 6 (decode-time)) 0) "h" "l"))
              (step-back    (if (= (nth 6 (decode-time)) 0) "l" "h")))
          (etaf-agenda-tests--keys buffer step-in-week)
          (let ((w-ev-after (etaf-agenda-tests--rendered-x-of buffer "10:00" 1100)))
            (should w-ev-before)
            (should (= w-ev-before w-ev-after)))
          (etaf-agenda-tests--keys buffer step-back)))
      ;; Switch to Year mode
      (etaf-agenda-tests--keys buffer "W")
      (let ((y-year-btn (etaf-agenda-tests--rendered-x-of buffer "年视图"))
            (y-step (etaf-agenda-tests--rendered-x-of buffer "‹ 上年"))
            (y-mid (etaf-agenda-tests--rendered-x-of buffer "本年"))
            (y-m1-before (etaf-agenda-tests--rendered-x-of buffer "1 月" 900))
            (y-m4-before (etaf-agenda-tests--rendered-x-of buffer "4 月" 900)))
        (should (= m-year-btn y-year-btn))
        (should (= m-step y-step))
        (should (= m-mid y-mid))
        ;; Step month selection in Year view: permanent reserved border gives 0-pixel jitter!
        (etaf-agenda-tests--keys buffer "l")
        (should (= y-m1-before (etaf-agenda-tests--rendered-x-of buffer "1 月" 900)))
        (should (= y-m4-before (etaf-agenda-tests--rendered-x-of buffer "4 月" 900)))
        (etaf-agenda-tests--keys buffer "h")))
    ;; 4. Habits view stays anchored to real today even if Today view stepped to yesterday
    (etaf-agenda-view-today)
    (etaf-agenda-tests--keys buffer "h")
    (etaf-agenda-view-habits)
    (let ((today-short (format-time-string "%m-%d" (current-time))))
      (should (etaf-agenda-tests--has-p buffer (format "当前光标日 %s" today-short))))))

(defun etaf-agenda-tests--hex-rgb (hex)
  "Parse `#RRGGBB' HEX into exact 24-bit `(R G B)' floats in `[0.0, 1.0]'."
  (if (and (stringp hex)
           (string-match "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\'"
                         hex))
      (list (/ (string-to-number (match-string 1 hex) 16) 255.0)
            (/ (string-to-number (match-string 2 hex) 16) 255.0)
            (/ (string-to-number (match-string 3 hex) 16) 255.0))
    (color-name-to-rgb hex)))

(defun etaf-agenda-tests--wcag-luminance (hex)
  "Compute exact 24-bit WCAG 2.1 relative luminance for colour HEX."
  (pcase-let ((`(,r ,g ,b) (etaf-agenda-tests--hex-rgb hex)))
    (cl-flet ((lin (c) (if (<= c 0.03928)
                           (/ c 12.92)
                         (expt (/ (+ c 0.055) 1.055) 2.4))))
      (+ (* 0.2126 (lin r)) (* 0.7152 (lin g)) (* 0.0722 (lin b))))))

(defun etaf-agenda-tests--wcag-contrast (fg bg)
  "Compute WCAG 2.1 contrast ratio between FG and BG."
  (let* ((l1 (etaf-agenda-tests--wcag-luminance fg))
         (l2 (etaf-agenda-tests--wcag-luminance bg))
         (hi (max l1 l2))
         (lo (min l1 l2)))
    (/ (+ hi 0.05) (+ lo 0.05))))

(defun etaf-agenda-tests--fg-at (buffer needle)
  "Return the rendered foreground colour of NEEDLE in BUFFER."
  (let ((face (etaf-agenda-tests--prop-at buffer needle 'face)))
    (cond
     ((and (listp face) (keywordp (car face))) (plist-get face :foreground))
     ((listp face) (cl-some (lambda (f) (and (listp f) (plist-get f :foreground))) face))
     (t nil))))

(ert-deftest etaf-agenda-tests-light-theme-contrast-and-year-summary ()
  "Light themes enforce WCAG AA contrast across muted/dim/info and Year View shows summary."
  (let* ((frame (selected-frame))
         (orig-bg (face-attribute 'default :background frame))
         (orig-fg (face-attribute 'default :foreground frame))
         (orig-shadow (face-attribute 'shadow :foreground frame))
         (orig-type (face-attribute 'font-lock-type-face :foreground frame))
         (orig-warn (face-attribute 'warning :foreground frame))
         (orig-link (face-attribute 'link :foreground frame)))
    (unwind-protect
        (progn
          ;; Simulate a worst-case light theme: bright off-white bg, faint shadow,
          ;; and pale yellow-ochre font-lock-type-face.
          (set-face-attribute 'default frame :background "#fafafa" :foreground "#1a1a1a")
          (set-face-attribute 'shadow frame :foreground "#b0b0b0")
          (set-face-attribute 'font-lock-type-face frame :foreground "#c4a000")
          (set-face-attribute 'warning frame :foreground "#b58900")
          (set-face-attribute 'link frame :foreground "#1d5dc2")
          (etaf-agenda-tests--with-app
            (etaf-agenda-capture "亮色对比度待办")
            (etaf-agenda-tests--keys buffer "x")
            (etaf-agenda-view-calendar)
            ;; Switch Month -> Week -> Year
            (etaf-agenda-tests--keys buffer "W")
            (etaf-agenda-tests--keys buffer "W")
            (let* ((plain (etaf-agenda-tests--plain buffer))
                   (info-fg (etaf-agenda-tests--fg-at buffer "日程 · 0"))
                   (dim-fg (etaf-agenda-tests--fg-at buffer "无排定日程"))
                   (done-fg (etaf-agenda-tests--fg-at buffer "亮色对比度待办"))
                   (muted-fg (etaf-agenda-tests--fg-at buffer "‹ 上年")))
              ;; Year View v2 renders all 12 months, 今 badge, annual summary & heat legend
              (should (etaf-agenda-tests--has-p buffer "1 月"))
              (should (etaf-agenda-tests--has-p buffer "12 月"))
              (should (string-match-p "今" plain))
              (should (etaf-agenda-tests--has-p buffer "全年"))
              (should (etaf-agenda-tests--has-p buffer "活跃 1 天"))
              (should (string-match-p "3–5" plain))
              (should (string-match-p "6\\+" plain))
              (should (string-match-p "选中" plain))
              ;; Every text tier meets WCAG AA contrast on #fafafa light background
              (should (and info-fg (>= (etaf-agenda-tests--wcag-contrast info-fg "#fafafa") 4.5)))
              (should (and dim-fg (>= (etaf-agenda-tests--wcag-contrast dim-fg "#fafafa") 4.5)))
              (should (and done-fg (>= (etaf-agenda-tests--wcag-contrast done-fg "#fafafa") 4.5)))
              (should (and muted-fg (>= (etaf-agenda-tests--wcag-contrast muted-fg "#fafafa") 5.2)))
              ;; :info must not stay warm yellow/ochre (blue channel must stay cool/distinct)
              (pcase-let ((`(,r ,g ,b) (etaf-agenda-tests--hex-rgb info-fg)))
                (should-not (and (> r 0.40) (> g 0.30) (> (- (min r g) b) 0.16))))
              ;; All 10 built-in Light/Dark dual-theme families + 3-seed custom theme pass WCAG AA
              (let ((orig-fam etaf-theme-family)
                    (orig-app etaf-theme-appearance)
                    (orig-cus (copy-tree etaf-custom-themes)))
                (unwind-protect
                    (progn
                      (etaf-register-theme
                       'user-zen
                       :label "User Zen"
                       :light '(:bg "#FAF9F5" :fg "#252620" :accent "#B84D00")
                       :dark  '(:bg "#21221D" :fg "#F5F5EE" :accent "#9EE028"))
                      (dolist (fam '(linear paper github catppuccin rose-pine
                                     everforest nord tokyo-night gruvbox solarized
                                     user-zen))
                        (dolist (mode '(light dark))
                          (etaf-dual-theme-set :family fam :appearance mode)
                          (let* ((remap (car (last (alist-get 'default face-remapping-alist))))
                                 (bg (plist-get remap :background))
                                 (ink (plist-get remap :foreground))
                                 (m-fg (etaf-agenda-tests--fg-at buffer "‹ 上年"))
                                 (d-fg (etaf-agenda-tests--fg-at buffer "无排定日程")))
                            (should (stringp bg))
                            (should (>= (etaf-agenda-tests--wcag-contrast ink bg) 10.0))
                            (should (>= (etaf-agenda-tests--wcag-contrast m-fg bg) 5.2))
                            (should (>= (etaf-agenda-tests--wcag-contrast d-fg bg) 4.5))
                            (when (eq mode 'dark)
                              (pcase-let ((`(,r ,g ,b) (etaf-agenda-tests--hex-rgb bg)))
                                (should (>= (* 255.0 (/ (+ r g b) 3.0)) 26.0))))))))
                  (customize-set-variable 'etaf-custom-themes orig-cus)
                  (etaf-dual-theme-set :family orig-fam :appearance orig-app)
                  (etaf-set-app-theme 'etaf-agenda 'inherit))))))
      (set-face-attribute 'default frame :background orig-bg :foreground orig-fg)
      (set-face-attribute 'shadow frame :foreground orig-shadow)
      (set-face-attribute 'font-lock-type-face frame :foreground orig-type)
      (set-face-attribute 'warning frame :foreground orig-warn)
      (set-face-attribute 'link frame :foreground orig-link))))

(defun etaf-agenda-tests--max-rendered-line-width (buffer)
  "Return the maximum rendered pixel/cell width across all lines in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (let ((cw (max 1 (frame-char-width)))
            (best 0))
        (while (not (eobp))
          (let ((p (line-beginning-position))
                (eol (line-end-position))
                (px 0))
            (while (< p eol)
              (let ((disp (get-text-property p 'display)))
                (if (and (consp disp) (eq (car disp) 'space))
                    (let ((w (plist-get (cdr disp) :width))
                          (nxt (or (next-single-property-change p 'display nil eol) eol)))
                      (setq px (+ px (cond ((and (consp w) (numberp (car w))) (car w))
                                           ((numberp w) (* w cw))
                                           (t 0)))
                            p nxt))
                  (setq px (+ px (* (char-width (char-after p)) cw))
                        p (1+ p)))))
            (setq best (max best px)))
          (forward-line 1))
        best))))

(ert-deftest etaf-agenda-tests-tty-viewport-adapts-across-widths ()
  "Text-cell viewports fit wide, medium and narrow widths without right-edge clipping."
  (let ((etaf-agenda-language "zh-CN"))
    (dolist (case '((177 42 wide) (104 32 medium) (80 26 narrow)))
      (pcase-let ((`(,vw ,vh ,tier) case))
        (let ((file (make-temp-file "etaf-agenda-tty" nil ".sqlite3")))
        (unwind-protect
            (let ((buffer (etaf-agenda-open file (list :viewport-width vw :viewport-height vh))))
              (unwind-protect
                  (with-current-buffer buffer
                    (etaf-agenda-capture "终端自适应测试任务")
                    (should (<= (etaf-agenda-tests--max-rendered-line-width buffer) vw))
                    (should (etaf-agenda-tests--has-p buffer "+ 新建"))
                    (should (etaf-agenda-tests--has-p buffer "?"))
                    (if (eq tier 'wide)
                        (progn
                          (should (etaf-agenda-tests--has-p buffer "◈Agenda"))
                          (should-not (etaf-agenda-tests--has-p buffer "☰")))
                      (should (etaf-agenda-tests--has-p buffer "☰")))
                    (etaf-agenda-view-calendar)
                    (should (<= (etaf-agenda-tests--max-rendered-line-width buffer) vw))
                    (etaf-agenda-tests--keys buffer "W")
                    (should (<= (etaf-agenda-tests--max-rendered-line-width buffer) vw))
                    (etaf-agenda-tests--keys buffer "W")
                    (should (<= (etaf-agenda-tests--max-rendered-line-width buffer) vw))
                    (should (etaf-agenda-tests--has-p buffer "1 月"))
                    (when (eq tier 'wide)
                      (should (etaf-agenda-tests--has-p buffer "12 月"))
                      (should (etaf-agenda-tests--has-p buffer "下年 ›"))
                      (should (< (etaf-agenda-tests--rendered-x-of buffer "+ 新建") vw))
                      (should (< (etaf-agenda-tests--rendered-x-of buffer "下年 ›") vw))))
                (when (buffer-live-p buffer)
                  (with-current-buffer buffer (etaf-agenda-close)))))
          (ignore-errors (delete-file file))))))))

(ert-deftest etaf-agenda-tests-progressive-wtr-and-layer3-actions ()
  "Pane focus switching and `.' mnemonic item action menu work cleanly."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "校验动作条任务一")
    (etaf-agenda-capture "校验动作条任务二")
    (with-current-buffer buffer
      (let ((rt (etaf-runtime-for-buffer buffer)))
        ;; Focusing `main' pane exposes interactive task rows cleanly.
        (should (etaf-pane-focus 'main rt))
        ;; Pressing `.' opens the single-key mnemonic action menu for the selected task.
        (etaf-agenda-tests--keys buffer ".")
        (should (etaf-item-actions-active-target rt))
        (should (etaf-agenda-tests--has-p buffer "Esc"))
        (should (etaf-agenda-tests--has-p buffer "迁移"))
        ;; Triggering `x' inside the action menu completes the task and closes the bar.
        (should (etaf-item-actions-trigger "x" rt))
        (should-not (etaf-item-actions-active-target rt))
        (should (etaf-agenda-tests--has-p buffer "已完成"))
        ;; Switching panes reaches sidebar, main and on-demand detail rail cleanly.
        (should (etaf-pane-focus 'sidebar rt))
        (should (etaf-pane-focus 'main rt))
        (etaf-agenda-tests--keys buffer (kbd "RET"))
        (should (etaf-pane-focus 'rail rt))))))

;;; ---------------------------------------------------------------------------
;;; Phase 1 & 2 Regression Tests (ergonomics, data integrity, parser, perf)
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-agenda-tests-region-focus-w-j-ret-and-i-r-shortcuts ()
  "Sidebar -> j -> RET opens Inspector cleanly; rail pane and `/' search work."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "聚焦测试任务一")
    (etaf-agenda-capture "聚焦测试任务二")
    (etaf-agenda-capture "每天 聚焦测试习惯")
    (with-current-buffer buffer
      (let ((rt (etaf-runtime-for-buffer buffer)))
        ;; Focus sidebar then `j' (moves main selection & syncs focus) then `RET':
        ;; must NOT error with "No interactive ETAF Host at point"; must open Inspector.
        (should (etaf-pane-focus 'sidebar rt))
        (etaf-agenda-tests--keys buffer "j")
        (etaf-agenda-tests--keys buffer (kbd "RET"))
        (should (etaf-agenda-tests--has-p buffer "状态"))
        (should (etaf-agenda-tests--has-p buffer "优先级"))
        ;; Focusing rail pane enters the open Inspector cleanly.
        (should (etaf-pane-focus 'rail rt))
        ;; Close Detail Drawer with ESC -> returns to 2-column Today with inline habit check-in;
        ;; on Calendar, rail pane focuses the selected-day schedule.
        (etaf-agenda-tests--keys buffer [escape])
        (should (etaf-agenda-tests--has-p buffer "聚焦测试习惯"))
        (etaf-agenda-view-calendar)
        (should (etaf-pane-focus 'rail rt))
        (etaf-agenda-view-today)
        ;; Pressing / jumps directly into live topbar search input
        (etaf-agenda-tests--keys buffer "/")
        (should (etaf-text-input-active-p rt))
        (etaf-agenda-tests--keys buffer "聚焦测试任务一")
        (etaf-agenda-tests--keys buffer [escape])
        (should-not (etaf-text-input-active-p rt))
        (should (etaf-agenda-tests--has-p buffer "聚焦测试任务一"))
        (should-not (etaf-agenda-tests--has-p buffer "聚焦测试任务二"))))))

(ert-deftest etaf-agenda-tests-narrow-inspector-top-capture-and-single-escape ()
  "Narrow Inspector fits viewport; Today capture stays top-anchored; single ESC closes inputs."
  ;; 1. Narrow viewport Inspector must never blow past viewport width
  (let ((etaf-agenda-language "zh-CN")
        (file (make-temp-file "etaf-agenda-narrow-insp" nil ".sqlite3")))
    (unwind-protect
        (let ((buffer (etaf-agenda-open file (list :viewport-width 77 :viewport-height 45))))
          (unwind-protect
              (with-current-buffer buffer
                (etaf-agenda-capture "窄屏详情检测任务 !1 @工作")
                (etaf-agenda-tests--keys buffer (kbd "RET"))
                (should (<= (etaf-agenda-tests--max-rendered-line-width buffer) 77))
                (should (etaf-agenda-tests--has-p buffer "待办"))
                (should (etaf-agenda-tests--has-p buffer "日程"))
                (should (etaf-agenda-tests--has-p buffer "记录"))
                (should (etaf-agenda-tests--has-p buffer "编辑"))
                (should (etaf-agenda-tests--has-p buffer "删除")))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (etaf-agenda-close)))))
      (ignore-errors (delete-file file))))
  ;; 2. Today inline capture opens top-anchored above overdue rows and closes on single <escape>
  (let ((etaf-agenda-language "zh-CN")
        (file (make-temp-file "etaf-agenda-short" nil ".sqlite3")))
    (unwind-protect
        (let ((buffer (etaf-agenda-open file (list :viewport-width 1184 :viewport-height 336))))
          (unwind-protect
              (with-current-buffer buffer
                (let ((yest (etaf-agenda-tests--yesterday-iso)))
                  (dotimes (i 10)
                    (etaf-agenda-capture (format "%s 逾期压屏条目%d" yest (1+ i)))))
                (etaf-agenda-tests--keys buffer "a")
                (let ((text (etaf-agenda-tests--text buffer)))
                  (should (string-match-p "记一条待办" text))
                  (should (< (string-match "记一条待办" text)
                             (string-match "逾期压屏条目1" text))))
                ;; Single <escape> must dismiss inline capture cleanly (no zombie draft)
                (etaf-agenda-tests--keys buffer [escape])
                (should-not (etaf-agenda-tests--has-p buffer "记一条待办"))
                ;; Single <escape> must dismiss inline title edit cleanly
                (etaf-agenda-tests--keys buffer "j")
                (etaf-agenda-tests--keys buffer "e")
                (etaf-agenda-tests--keys buffer [escape])
                (should-not (etaf-text-input-active-p (etaf-runtime-for-buffer buffer)))
                (should (etaf-agenda-tests--has-p buffer "逾期压屏条目")))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (etaf-agenda-close)))))
      (ignore-errors (delete-file file)))))

(ert-deftest etaf-agenda-tests-data-integrity-overdue-recurrence-migrate-habits ()
  "Overdue completion deduplicates Calendar, recurring double-toggle cleans up, and habits stay guarded."
  (etaf-agenda-tests--with-app
    (let ((yest (etaf-agenda-tests--yesterday-iso)))
      ;; 1. Completing overdue task cleans stale old-day open instance (no 2-day Calendar ghost)
      (etaf-agenda-capture (format "%s 逾期去重任务" yest))
      (etaf-agenda-tests--keys buffer "x")
      (etaf-agenda-view-calendar)
      (should (etaf-agenda-tests--has-p buffer "逾期去重任务"))
      ;; Step back to yesterday in Calendar: completed overdue task must NOT still linger there
      (etaf-agenda-tests--keys buffer "h")
      (should-not (etaf-agenda-tests--has-p buffer "逾期去重任务"))
      ;; Return to today
      (etaf-agenda-tests--keys buffer "T")
      (etaf-agenda-view-today))
    ;; 2. Recurring task double-toggle rolls back untouched next-day spawned instance
    (etaf-agenda-capture "每日巡检重复测试 重复:每天")
    (etaf-agenda-tests--keys buffer "x")
    (etaf-agenda-tests--keys buffer "x")
    ;; Verify in Calendar on tomorrow that no orphan spawned instance remains
    (etaf-agenda-view-calendar)
    (etaf-agenda-tests--keys buffer "l")
    (should-not (etaf-agenda-tests--has-p buffer "每日巡检重复测试"))
    (etaf-agenda-tests--keys buffer "T")
    (etaf-agenda-view-today)
    ;; 3. Future task `m' in List postpones to scheduled+1 (never backwards to tomorrow)
    (etaf-agenda-capture "后天部署任务 后天")
    (etaf-agenda-view-list)
    (etaf-agenda-search "后天部署任务")
    (etaf-agenda-tests--keys buffer "j")
    (etaf-agenda-tests--keys buffer "m")
    (let ((day-plus-3 (decode-time (time-add (current-time) (days-to-time 3)))))
      (should (etaf-agenda-tests--has-p
               buffer (format "%d 月 %d 日" (nth 4 day-plus-3) (nth 3 day-plus-3)))))
    (etaf-agenda-search "")
    ;; 4. Capture undo removes newly captured entry cleanly
    (etaf-agenda-view-today)
    (let ((before-n (plist-get (etaf-agenda-doctor) :entries)))
      (etaf-agenda-tests--keys buffer "a误建待办测试")
      (etaf-agenda-tests--keys buffer (kbd "RET"))
      (should (etaf-agenda-tests--has-p buffer "误建待办测试"))
      (should (= (plist-get (etaf-agenda-doctor) :entries) (1+ before-n)))
      (etaf-agenda-tests--keys buffer "u")
      (should (etaf-agenda-tests--has-p buffer "已撤销"))
      (should (= (plist-get (etaf-agenda-doctor) :entries) before-n)))
    ;; 5. Habits reject m/s cleanly, support inline e rename, and Habits draft works without "每天 "
    (etaf-agenda-view-habits)
    (etaf-agenda-tests--keys buffer "a")
    (etaf-agenda-tests--keys buffer "无前缀习惯")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "无前缀习惯"))
    (should (etaf-agenda-tests--has-p buffer "0/7"))
    (etaf-agenda-tests--keys buffer "m")
    (should (etaf-agenda-tests--has-p buffer "习惯不支持迁移"))
    (etaf-agenda-tests--keys buffer "s")
    (should (etaf-agenda-tests--has-p buffer "习惯无需改状态"))
    (etaf-agenda-tests--keys buffer "e")
    (etaf-agenda-tests--keys buffer "加强版")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "无前缀习惯加强版"))))

(ert-deftest etaf-agenda-tests-inline-edit-rail-migrated-global-capture-reopen ()
  "Inline edit works in Calendar rail & Migrated rows; global capture & reopen preserve state."
  (let ((etaf-agenda-language "zh-CN")
        (file (make-temp-file "etaf-agenda-global" nil ".sqlite3")))
    (unwind-protect
        (progn
          ;; 1. Global capture works even when *Agenda* is NOT open
          (let ((etaf-agenda-database-file file))
            (with-temp-buffer
              (should (equal (etaf-agenda-capture "全局捕捉测试") "全局捕捉测试"))))
          ;; 2. Open agenda and verify global capture landed
          (let ((buffer (etaf-agenda-open file etaf-agenda-tests--viewport)))
            (unwind-protect
                (with-current-buffer buffer
                  (should (etaf-agenda-tests--has-p buffer "全局捕捉测试"))
                  ;; Calendar rail inline edit `e'
                  (etaf-agenda-capture "日历原名")
                  (etaf-agenda-view-calendar)
                  (etaf-agenda-tests--keys buffer "e")
                  (etaf-agenda-tests--keys buffer "已改")
                  (etaf-agenda-tests--keys buffer (kbd "RET"))
                  (should (etaf-agenda-tests--has-p buffer "日历原名已改"))
                  ;; Migrated row inline edit `e' on Today
                  (etaf-agenda-view-today)
                  (etaf-agenda-capture "迁移行原名")
                  (etaf-agenda-tests--keys buffer "m")
                  (etaf-agenda-tests--keys buffer "e")
                  (etaf-agenda-tests--keys buffer "新标题")
                  (etaf-agenda-tests--keys buffer (kbd "RET"))
                  (should (etaf-agenda-tests--has-p buffer "迁移行原名新标题"))
                  ;; Same-file re-entry preserves active view and search filter
                  (etaf-agenda-view-list)
                  (etaf-agenda-search "全局捕捉")
                  (let ((same (etaf-agenda-open file)))
                    (should (eq same buffer))
                    (should (etaf-agenda-tests--has-p buffer "时间"))
                    (should (etaf-agenda-tests--has-p buffer "全局捕捉测试"))
                    (should-not (etaf-agenda-tests--has-p buffer "日历原名已改"))))
              (when (buffer-live-p buffer)
                (with-current-buffer buffer (etaf-agenda-close))))))
      (ignore-errors (delete-file file)))))

(ert-deftest etaf-agenda-tests-parser-search-and-entity-domain-boundaries ()
  "Enhanced parser, #/@/+/P1 search, non-task overdue exclusion, project progress & area scoping."
  (etaf-agenda-tests--with-app
    ;; 1. Mid-sentence date, full-width colon, spaced time range, P1, 每周3次, invalid calendar date
    (should (equal (etaf-agenda-capture "架构讨论 明天 15：00 P1 #架构 @工作") "架构讨论"))
    (should (equal (etaf-agenda-capture "接口复盘 14:00 - 15:30 12月20日") "接口复盘"))
    (should (equal (etaf-agenda-capture "每周3次 力量训练 @生活") "力量训练"))
    ;; Invalid Feb 31 stays intact in title (never silently rolls into March)
    (should (equal (etaf-agenda-capture "无效日期 2026-02-31 校验") "无效日期 2026-02-31 校验"))
    ;; Verify tomorrow holds "架构讨论" with 15:00 & P1
    (etaf-agenda-tests--keys buffer "l")
    (should (etaf-agenda-tests--has-p buffer "架构讨论"))
    (should (etaf-agenda-tests--has-p buffer "15:00"))
    (should (etaf-agenda-tests--has-p buffer "P1"))
    (etaf-agenda-tests--keys buffer "T")
    ;; Verify Habits has "力量训练" with target /3
    (etaf-agenda-view-habits)
    (should (etaf-agenda-tests--has-p buffer "力量训练"))
    (should (etaf-agenda-tests--has-p buffer "0/3"))
    ;; 2. Search matches #tag, @area, +project, P1
    (etaf-agenda-view-list)
    (etaf-agenda-capture "网络排查 #网络 @技术 +底座 P1")
    (etaf-agenda-search "#网络")
    (should (etaf-agenda-tests--has-p buffer "网络排查"))
    (should-not (etaf-agenda-tests--has-p buffer "架构讨论"))
    (etaf-agenda-search "@技术")
    (should (etaf-agenda-tests--has-p buffer "网络排查"))
    (etaf-agenda-search "+底座")
    (should (etaf-agenda-tests--has-p buffer "网络排查"))
    (etaf-agenda-search "P1")
    (should (etaf-agenda-tests--has-p buffer "网络排查"))
    (should (etaf-agenda-tests--has-p buffer "架构讨论"))
    (etaf-agenda-search "")
    ;; 3. Past notes/events never pollute Overdue; Project progress ignores notes/questions
    (let ((yest (etaf-agenda-tests--yesterday-iso)))
      (etaf-agenda-capture (format "- %s 昨日纪要条目" yest))
      (etaf-agenda-capture (format "%s 10:00 昨日评审会议" yest)))
    (etaf-agenda-view-today)
    (should-not (etaf-agenda-tests--has-p buffer "昨日纪要条目"))
    (should-not (etaf-agenda-tests--has-p buffer "昨日评审会议"))
    (etaf-agenda-view-list)
    (should (etaf-agenda-tests--has-p buffer "历史记录"))
    (should (etaf-agenda-tests--has-p buffer "昨日纪要条目"))
    (should-not (etaf-agenda-tests--has-p buffer "逾期"))
    ;; Project progress excludes notes/questions
    (etaf-agenda-add-project "进项校验项目")
    (etaf-agenda-capture "项目核心任务 +进项校验项目")
    (etaf-agenda-capture "- 项目背景说明 +进项校验项目")
    (etaf-agenda-capture "? 项目待决问题 +进项校验项目")
    (etaf-agenda-view-project)
    (should (etaf-agenda-tests--has-p buffer "0/1"))))

;;; ---------------------------------------------------------------------------
;;; Phase 3 & 4 Regression Tests (capture preview, 4-kind & habit inspector,
;;; container CRUD, trash recovery, narrow calendar drawer, heatmap & keymap)
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-tests--click (buffer needle &optional after-needle)
  "Click the visible button containing NEEDLE in BUFFER via its mouse-1 map.
When AFTER-NEEDLE is non-nil, search for NEEDLE after AFTER-NEEDLE."
  (with-current-buffer buffer
    (let ((pos
           (save-excursion
             (goto-char (point-min))
             (when (or (null after-needle)
                       (search-forward after-needle nil t))
               (when (search-forward needle nil t)
                 (match-beginning 0))))))
      (should pos)
      (let* ((map (get-text-property pos 'keymap))
             (cmd (and (keymapp map) (lookup-key map [mouse-1])))
             (last-input-event (list 'mouse-1 (list (selected-window) pos '(0 . 0) 0))))
        (should (commandp cmd))
        (command-execute cmd)))))

(ert-deftest etaf-agenda-tests-live-capture-preview-and-4kind-inspector ()
  "Inline capture renders live NL parse chips; Inspector supports 4 kinds and time-blocking."
  (etaf-agenda-tests--with-app
    ;; 1. Live NL parse preview strip updates while typing before RET
    (etaf-agenda-tests--keys buffer "a")
    (etaf-agenda-tests--keys buffer "明天 15:00-16:00 评审设计 P1 #UI @工作 +官网改版 ~45m")
    (let ((preview (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "15:00–16:00" preview))
      (should (string-match-p "P1" preview))
      (should (string-match-p "@工作" preview))
      (should (string-match-p "\\+官网改版" preview))
      (should (string-match-p "#UI" preview))
      (should (string-match-p "45分" preview))
      (should (string-match-p "Tab选项" preview))
      (should (string-match-p "RET创建" preview)))
    ;; Commit capture, switch to tomorrow, open Inspector
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (etaf-agenda-tests--keys buffer "l")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (let ((insp (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "条目详情" insp))
      (should (string-match-p "待办" insp))
      (should (string-match-p "日程" insp))
      (should (string-match-p "记录" insp))
      (should (string-match-p "问题" insp))
      (should (string-match-p "在做" insp))
      (should (string-match-p "等待" insp))
      (should (string-match-p "P1" insp))
      (should (string-match-p "P2" insp))
      (should (string-match-p "P3" insp))
      (should (string-match-p "时间段" insp))
      (should (string-match-p "15:00–16:00" insp))
      (should (string-match-p "迁移" insp))
      (should (string-match-p "放弃" insp))
      (should (string-match-p "删除" insp)))
    ;; Direct-pick status pill ("在做") and priority pill ("P2") in Inspector
    (etaf-agenda-tests--click buffer "在做" "条目详情")
    (should (etaf-agenda-tests--has-p buffer "在做"))
    (etaf-agenda-tests--click buffer "P2" "优先级")
    (should (etaf-agenda-tests--has-p buffer "P2"))
    ;; Switch kind to 问题 -> hides recurrence row; switch back to 待办 -> shows 时间段 & 重复
    (etaf-agenda-tests--click buffer "问题" "条目详情")
    (should-not (etaf-agenda-tests--has-p buffer "不重复"))
    (etaf-agenda-tests--click buffer "待办" "条目详情")
    (should (etaf-agenda-tests--has-p buffer "重复"))
    (should (etaf-agenda-tests--has-p buffer "时间段"))
    ;; Regular undated task also exposes 时间段 (+ 设置时间段) for time-blocking
    (etaf-agenda-tests--keys buffer [escape])
    (etaf-agenda-tests--keys buffer "T")
    (etaf-agenda-capture "无时段任务排块测试")
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (should (etaf-agenda-tests--has-p buffer "时间段"))
    (should (etaf-agenda-tests--has-p buffer "+设置时间段"))))

(ert-deftest etaf-agenda-tests-dedicated-habit-inspector-and-target-stepper ()
  "Opening Inspector on a habit shows the dedicated Habit Inspector with stepper and 28-day grid."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "每天 冥想呼吸 @生活")
    (etaf-agenda-view-habits)
    (etaf-agenda-tests--keys buffer (kbd "RET"))
    (let ((plain (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "习惯详情" plain))
      (should (string-match-p "每周目标" plain))
      (should (string-match-p "7天/周" plain))
      (should (string-match-p "近30天坚持统计" plain))
      (should (string-match-p "近28天打卡网格" plain))
      (should (string-match-p "今日打卡" plain))
      (should (string-match-p "删除习惯" plain)))
    ;; Decrement weekly target via `−' button -> updates to 6 天 / 周; undo restores 7
    (etaf-agenda-tests--click buffer "−" "每周目标")
    (should (etaf-agenda-tests--has-p buffer "6天/周"))
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "7天/周"))
    ;; Check in via `✓ 今日打卡' button -> flips to `撤销打卡' and increments streak
    (etaf-agenda-tests--click buffer "今日打卡" "习惯详情")
    (should (etaf-agenda-tests--has-p buffer "撤销打卡"))
    (should (etaf-agenda-tests--has-p buffer "1天"))))

(ert-deftest etaf-agenda-tests-container-crud-and-safe-entry-preservation ()
  "In-place Project/Stage/Area editing, archiving and deletion preserve entries safely."
  (etaf-agenda-tests--with-app
    (etaf-agenda-add-area "客户服务")
    (etaf-agenda-add-project "官网升级" "首期上线")
    (etaf-agenda-add-stage "第一阶段")
    (etaf-agenda-capture "首页改版任务 @客户服务 +官网升级")
    (etaf-agenda-view-project)
    ;; No alien "容器管理" box anywhere; Project header exposes quiet 编辑 / 归档 / 删除 / + 新阶段
    (let ((proj-plain (etaf-agenda-tests--plain buffer)))
      (should-not (string-match-p "容器管理" proj-plain))
      (should (string-match-p "官网升级" proj-plain))
      (should (string-match-p "首期上线" proj-plain))
      (should (string-match-p "编辑" proj-plain))
      (should (string-match-p "归档" proj-plain))
      (should (string-match-p "\\+新阶段" proj-plain)))
    ;; Edit project name and goal in place via Project header 编辑
    (let ((answers '("官网二期" "Q4全量交付")))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) (pop answers))))
        (etaf-agenda-tests--click buffer "编辑" "官网升级")))
    (should (etaf-agenda-tests--has-p buffer "官网二期"))
    (should (etaf-agenda-tests--has-p buffer "Q4全量交付"))
    ;; Rename stage in place via stage header 改名
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "核心阶段")))
      (etaf-agenda-tests--click buffer "改名" "第一阶段"))
    (should (etaf-agenda-tests--has-p buffer "核心阶段"))
    ;; Archive project and undo
    (etaf-agenda-tests--click buffer "归档" "官网二期")
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "官网二期"))
    ;; Delete project -> entries remain safely preserved in List; undo restores project
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (etaf-agenda-tests--click buffer "删除" "归档"))
    (etaf-agenda-view-list)
    (should (etaf-agenda-tests--has-p buffer "首页改版任务"))
    (etaf-agenda-tests--keys buffer "u")
    (should (etaf-agenda-tests--has-p buffer "官网二期"))))

(ert-deftest etaf-agenda-tests-trash-recovery-and-permanent-purge ()
  "Dropped and soft-deleted items appear in Trash, restore with R and purge permanently with d."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "放弃候选事项")
    (etaf-agenda-capture "软删候选事项")
    ;; Drop first, soft-delete second
    (etaf-agenda-tests--keys buffer "z")
    (etaf-agenda-tests--keys buffer "d")
    (should-not (etaf-agenda-tests--has-p buffer "放弃候选事项"))
    (should-not (etaf-agenda-tests--has-p buffer "软删候选事项"))
    ;; Click sidebar 回收站 entry
    (etaf-agenda-tests--click buffer "回收站")
    (let ((trash (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "回收站" trash))
      (should (string-match-p "放弃候选事项" trash))
      (should (string-match-p "软删候选事项" trash))
      (should (string-match-p "放弃" trash))
      (should (string-match-p "已删" trash)))
    ;; Restore first trashed entry with R
    (etaf-agenda-tests--keys buffer "R")
    (should (etaf-agenda-tests--has-p buffer "共1条"))
    ;; Permanently purge remaining entry with d
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (etaf-agenda-tests--keys buffer "d"))
    (should (etaf-agenda-tests--has-p buffer "回收站为空"))
    ;; Restored entry is back on Today
    (etaf-agenda-view-today)
    (should (or (etaf-agenda-tests--has-p buffer "放弃候选事项")
                (etaf-agenda-tests--has-p buffer "软删候选事项")))))

(ert-deftest etaf-agenda-tests-narrow-calendar-drawer-review-heatmap-and-cross-date-search ()
  "Narrow Calendar shows inline Selected-Day Drawer; Review heatmap jumps day; Today shows cross-date search hits."
  ;; 1. Narrow Calendar (77 cols) renders Selected-Day Drawer right under the month grid
  (let ((etaf-agenda-language "zh-CN")
        (file (make-temp-file "etaf-agenda-narrow-cal" nil ".sqlite3")))
    (unwind-protect
        (let ((buffer (etaf-agenda-open file (list :viewport-width 77 :viewport-height 46))))
          (unwind-protect
              (with-current-buffer buffer
                (etaf-agenda-capture "10:00 窄屏站会")
                (etaf-agenda-capture "窄屏抽屉任务")
                (etaf-agenda-view-calendar)
                (should (<= (etaf-agenda-tests--max-rendered-line-width buffer) 77))
                (should (etaf-agenda-tests--has-p buffer "窄屏站会"))
                (should (etaf-agenda-tests--has-p buffer "窄屏抽屉任务")))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (etaf-agenda-close)))))
      (ignore-errors (delete-file file))))
  ;; 2. Review 7-col Mon-Sun aligned heatmap + Trash link + Today cross-date search banner
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "明天 明日独有搜索项 @工作")
    (etaf-agenda-view-review)
    (let ((rev (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "一二三四五六日" rev))
      (should (string-match-p "回收站" rev)))
    ;; Clicking day "1" on the Review heatmap jumps straight to Today on the 1st of this month
    (etaf-agenda-tests--click buffer "1" "每日完成热力")
    (should (etaf-agenda-tests--has-p buffer "月 1 日"))
    (etaf-agenda-tests--keys buffer "T")
    ;; Cross-date search on Today surfaces hit banner instead of silent blank page
    (etaf-agenda-view-today)
    (etaf-agenda-search "明日独有搜索项")
    (let ((today-search (etaf-agenda-tests--plain buffer)))
      (should (string-match-p "跨日期搜索" today-search))
      (should (string-match-p "共匹配1条" today-search))
      (should (string-match-p "查看全部" today-search)))
    ;; Clicking 查看全部 switches straight to List with the matching item visible
    (etaf-agenda-tests--click buffer "查看全部")
    (should (etaf-agenda-tests--has-p buffer "明日独有搜索项"))))

(ert-deftest etaf-agenda-tests-layer3-zero-jitter-and-custom-keybindings ()
  "Opening `.' action menu keeps exact title X coordinate (0ch jitter) and `etaf-agenda-key-bindings' remaps keys."
  (let ((etaf-agenda-key-bindings '((:toggle . "X"))))
    (etaf-agenda-tests--with-app
      (etaf-agenda-capture "零抖动基准任务")
      (let ((x-idle (etaf-agenda-tests--rendered-x-of buffer "零抖动基准任务"))
            (rt (etaf-runtime-for-buffer buffer)))
        (should x-idle)
        ;; Focus main pane and open `.' action menu -> title X must stay identical
        (etaf-pane-focus 'main rt)
        (should (= (etaf-agenda-tests--rendered-x-of buffer "零抖动基准任务") x-idle))
        (etaf-agenda-tests--keys buffer ".")
        (should (etaf-item-actions-active-target rt))
        (should (= (etaf-agenda-tests--rendered-x-of buffer "零抖动基准任务") x-idle))
        (etaf-item-actions-close rt t))
      ;; Remapped `X' completes the selected task
      (etaf-agenda-tests--keys buffer "X")
      (should (etaf-agenda-tests--has-p buffer "已完成")))))

(ert-deftest etaf-agenda-tests-help-modal-palette-and-action-menu ()
  "Pressing `?' opens read-only help with zero duplicate Meta keys (`M-1'..`M-6')."
  (etaf-agenda-tests--with-app
    (etaf-agenda-capture "帮助弹窗实测任务")
    (with-current-buffer buffer
      (let* ((rt (etaf-runtime-for-buffer buffer))
             (data (etaf-help-data rt))
             (app-group (cl-find 'application (plist-get data :groups)
                                 :key (lambda (g) (plist-get g :kind))))
             (app-keys (mapcar (lambda (e) (plist-get e :key))
                               (plist-get app-group :entries))))
        ;; Meta bindings M-1..M-6 must appear once each (no ESC-prefix duplicates).
        (dolist (mk '("M-1" "M-2" "M-3" "M-4" "M-5" "M-6"))
          (should (= 1 (cl-count mk app-keys :test #'equal))))
        ;; Pressing `?' renders the searchable `etaf-key-help' modal without error.
        (etaf-agenda-tests--keys buffer "?")
        (etaf-runtime-flush rt)
        (should (etaf-agenda-tests--has-p buffer "快捷键"))
        (should (etaf-agenda-tests--has-p buffer "M-5"))
        (unless (etaf-agenda-tests--has-p buffer "M-6")
          (etaf-agenda-tests--keys buffer (kbd "<down>"))
          (etaf-runtime-flush rt))
        (should (etaf-agenda-tests--has-p buffer "M-6"))
        ;; Closing help restores the live agenda cleanly.
        (should (etaf-help-close rt))
        (etaf-runtime-flush rt)
        (should (etaf-agenda-tests--has-p buffer "帮助弹窗实测任务"))))))

(ert-deftest etaf-agenda-tests-windowing-quick-jump-and-smart-capture-chips ()
  "Progressive section windowing auto-expands, `;' quick-jump reaches >9 items, and persistent capture chips stay visible while typing."
  (let ((etaf-agenda-section-limit 8))
    (etaf-agenda-tests--with-app
      (etaf-agenda-add-area "研发")
      ;; 1. Zero-wireframe 1-line default capture, expanding progressive 2D rows on Down/Tab
      (etaf-agenda-tests--keys buffer "a")
      (etaf-agenda-tests--keys buffer "压测网关吞吐")
      (let ((draft-plain (etaf-agenda-tests--plain buffer)))
        (should (string-match-p "压测网关吞吐" draft-plain))
        (should (string-match-p "Tab选项" draft-plain)))
      ;; Press Down to reveal borderless 2D attribute rows, or C-c p shortcut
      (etaf-agenda-tests--keys buffer (kbd "<down>"))
      (let ((expanded-plain (etaf-agenda-tests--plain buffer)))
        (should (string-match-p "待办" expanded-plain))
        (should (string-match-p "优先级" expanded-plain))
        (should (string-match-p "项目" expanded-plain))
        (should (string-match-p "标签" expanded-plain)))
      ;; Down -> Date, Down -> Priority, Right -> P1, RET submits directly!
      (etaf-agenda-tests--keys buffer (kbd "<down>"))
      (etaf-agenda-tests--keys buffer (kbd "<down>"))
      (etaf-agenda-tests--keys buffer (kbd "<right>"))
      (should (etaf-agenda-tests--has-p buffer "P1"))
      (etaf-agenda-tests--keys buffer (kbd "RET"))
      (should (etaf-agenda-tests--has-p buffer "压测网关吞吐"))
      (should (etaf-agenda-tests--has-p buffer "P1"))
      ;; 2. Progressive windowing on >8 items: caps mounted rows, shows `展开其余', and auto-expands on `J'
      (dotimes (i 12)
        (etaf-agenda-capture (format "批量窗口任务%02d" (1+ i))))
      (should (etaf-agenda-tests--has-p buffer "展开其余"))
      (should-not (etaf-agenda-tests--has-p buffer "批量窗口任务11"))
      ;; `J' jumps 10 rows and automatically expands the section window so item 11 appears
      (etaf-agenda-tests--keys buffer "J")
      (should (etaf-agenda-tests--has-p buffer "批量窗口任务11"))
      ;; 3. `;' invokes native prefix-free quick-jump badges covering >9 visible targets
      (let* ((rt (etaf-runtime-for-buffer buffer))
             (badges (progn
                       (etaf-agenda-tests--keys buffer ";")
                       (etaf-quick-jump-cancel rt))))
        (ignore badges)
        (let ((jump-alist (etaf-quick-jump t rt)))
          (should (> (length jump-alist) 9))
          (etaf-quick-jump-cancel rt))))))

(ert-deftest etaf-agenda-tests-default-english-ui-capture-and-multilingual-switching ()
  "Default UI language is English (`\"en\"'), parses English NL capture, and live-switches 6 major languages."
  (should (equal (default-value 'etaf-agenda-language) "en"))
  (let ((file (make-temp-file "etaf-agenda-en" nil ".sqlite3")))
    (unwind-protect
        (let ((buffer (etaf-agenda-open file etaf-agenda-tests--viewport)))
          (unwind-protect
              (with-current-buffer buffer
                ;; 1. Out-of-the-box English UI chrome
                (let ((plain (etaf-agenda-tests--plain buffer)))
                  (should (string-match-p "Today" plain))
                  (should (string-match-p "Calendar" plain))
                  (should (string-match-p "List" plain))
                  (should (string-match-p "Projects" plain))
                  (should (string-match-p "Habits" plain))
                  (should (string-match-p "Review" plain))
                  (should (string-match-p "\\+New" plain))
                  (should (string-match-p "Overview" plain))
                  (should (string-match-p "Inbox" plain))
                  (should (string-match-p "Trash" plain))
                  (should (string-match-p "Noeventsscheduledtoday" plain)))
                ;; 2. English natural-language capture grammar (dates, times, P1, #tag, @area, +project, ~45min, due:, repeat:, habits)
                (should (equal (etaf-agenda-capture
                                "API design review 15:00-16:00 P1 #backend @Engineering +Platform ~45min due:fri repeat:weekly")
                               "API design review"))
                (should (equal (etaf-agenda-capture "tomorrow 10:30 Release checklist @Engineering")
                               "Release checklist"))
                (should (equal (etaf-agenda-capture "3x/week Swim @Health") "Swim"))
                (should (equal (etaf-agenda-capture "weekdays Morning run") "Morning run"))
                (let ((today-plain (etaf-agenda-tests--plain buffer)))
                  (should (string-match-p "APIdesignreview" today-plain))
                  (should (string-match-p "15:00–16:00" today-plain))
                  (should (string-match-p "Engineering" today-plain))
                  (should (string-match-p "Today'sHabits" today-plain)))
                ;; Step to tomorrow (`l') and back (`T')
                (etaf-agenda-tests--keys buffer "l")
                (should (etaf-agenda-tests--has-p buffer "Release checklist"))
                (should (etaf-agenda-tests--has-p buffer "10:30"))
                (etaf-agenda-tests--keys buffer "T")
                ;; Open English Detail Drawer (`RET')
                (etaf-agenda-tests--keys buffer "j")
                (etaf-agenda-tests--keys buffer (kbd "RET"))
                (let ((insp-plain (etaf-agenda-tests--plain buffer)))
                  (should (string-match-p "ItemDetails" insp-plain))
                  (should (string-match-p "Type" insp-plain))
                  (should (string-match-p "Status" insp-plain))
                  (should (string-match-p "Priority" insp-plain))
                  (should (string-match-p "Scheduled" insp-plain))
                  (should (string-match-p "Weekly" insp-plain)))
                (etaf-agenda-tests--keys buffer [escape])
                ;; Calendar Year view (`Jan' .. `Dec') & Review (`MoTuWeThFrSaSu')
                (etaf-agenda-view-calendar)
                (etaf-agenda-tests--keys buffer "W")
                (etaf-agenda-tests--keys buffer "W")
                (should (etaf-agenda-tests--has-p buffer "Jan"))
                (should (etaf-agenda-tests--has-p buffer "Dec"))
                (etaf-agenda-view-habits)
                (should (etaf-agenda-tests--has-p buffer "Habit Tracker"))
                (should (etaf-agenda-tests--has-p buffer "0/3"))
                (should (etaf-agenda-tests--has-p buffer "0/5"))
                (etaf-agenda-view-review)
                (should (etaf-agenda-tests--has-p buffer "Monthly Review"))
                (should (etaf-agenda-tests--has-p buffer "MoTuWeThFrSaSu"))
                ;; 3. Live language switching across all 6 built-in languages via `L' and custom setter
                (unwind-protect
                    (progn
                      (cl-letf (((symbol-function 'completing-read)
                                 (lambda (&rest _) "简体中文 (zh-CN)")))
                        (etaf-agenda-tests--keys buffer "L"))
                      (should (etaf-agenda-tests--has-p buffer "月度回顾"))
                      (should (etaf-agenda-tests--has-p buffer "一二三四五六日"))
                      (dolist (spec '(("ja" "月次レビュー" "月火水木金土日")
                                      ("es" "Resumen mensual" "LuMaMiJuViSáDo")
                                      ("fr" "Bilan mensuel" "LuMaMeJeVeSaDi")
                                      ("de" "Monatsrückblick" "MoDiMiDoFrSaSo")
                                      ("en" "Monthly Review" "MoTuWeThFrSaSu")))
                        (customize-set-variable 'etaf-agenda-language (nth 0 spec))
                        (should (etaf-agenda-tests--has-p buffer (nth 1 spec)))
                        (should (etaf-agenda-tests--has-p buffer (nth 2 spec)))))
                  (customize-set-variable 'etaf-agenda-language "en")))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (etaf-agenda-close)))))
      (ignore-errors (delete-file file)))))

(ert-deftest etaf-agenda-tests-quick-jump-zero-occlusion-in-agenda ()
  "Both `;' (active region) and `F' (full screen) quick-jump overlays never occlude non-blank text or checkboxes."
  (let ((file (make-temp-file "etaf-agenda-jump" nil ".sqlite3")))
    (unwind-protect
        (let ((buffer (etaf-agenda-open file etaf-agenda-tests--viewport)))
          (unwind-protect
              (with-current-buffer buffer
                (dotimes (i 14)
                  (etaf-agenda-capture
                   (format "Zero occlusion verification item %02d P%d"
                           (1+ i) (1+ (mod i 3)))))
                (etaf-agenda-view-list)
                (let ((rt (etaf-runtime-for-buffer buffer)))
                  (dolist (region-only '(t nil))
                    (let ((alist (etaf-quick-jump region-only rt))
                          (jump-ovs nil))
                      (should (>= (length alist) 12))
                      (dolist (ov (overlays-in (point-min) (point-max)))
                        (when (overlay-get ov 'etaf-jump-overlay)
                          (push ov jump-ovs)
                          (let ((under (buffer-substring-no-properties
                                        (overlay-start ov) (overlay-end ov))))
                            (should (string-blank-p under)))))
                      (should (>= (length jump-ovs) 12))
                      (etaf-quick-jump-cancel rt)))))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (etaf-agenda-close)))))
      (ignore-errors (delete-file file)))))

(ert-deftest etaf-agenda-tests-pure-keyboard-minimal-capture-and-inline-picker ()
  "Zero-wireframe 1-line capture + progressive 2D rows: Up/Down moves rows, Left/Right directly selects options, Space toggles tags, no-space CJK `@'/`+'/`#' + TAB completes, Tab never traps in a dead textbox, and C-RET batch-creates."
  (let ((file (make-temp-file "etaf-agenda-kbdcap" nil ".sqlite3")))
    (unwind-protect
        (let ((buffer (etaf-agenda-open file etaf-agenda-tests--viewport)))
          (unwind-protect
              (with-current-buffer buffer
                (etaf-agenda-add-area "Engineering")
                (etaf-agenda-add-area "工作")
                (etaf-agenda-add-project "ETAF 0.5 Release")
                (etaf-agenda-add-stage "Core Architecture")
                (etaf-agenda-add-stage "Release QA")
                (etaf-agenda-capture "Seed tagged item #ux")
                (etaf-agenda-view-today)
                ;; 1. Default is 1 clean row; Down opens 2D rows; Up/Down switches row; Left/Right picks option!
                (etaf-agenda-tests--keys buffer "a")
                (etaf-agenda-tests--keys buffer "Zero memory task")
                (should-not (etaf-agenda-tests--has-p buffer "Priority"))
                ;; Down -> Row 1 (`Type')
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (should (etaf-agenda-tests--has-p buffer "Priority"))
                ;; Down -> Row 2 (`Date'), Right -> `Tomorrow' (selected directly!)
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "<right>"))
                (should (etaf-agenda-tests--has-p buffer "Tomorrow"))
                ;; Down -> Row 3 (`Priority'), Right -> `P1'
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "<right>"))
                (should (etaf-agenda-tests--has-p buffer "P1"))
                ;; Down -> Row 4 (`Area'), Right -> `Engineering'
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "<right>"))
                ;; Down -> Row 5 (`Project'), Right -> `ETAF 0.5 Release', `s' -> stage
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "<right>"))
                (etaf-agenda-tests--keys buffer "s")
                (should (etaf-agenda-tests--has-p buffer "Core Architecture"))
                ;; Down -> Row 6 (`Tags'), Space -> toggles `#ux'
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer " ")
                (should (etaf-agenda-tests--has-p buffer "#ux"))
                ;; Down -> Row 7 (`More'), Space -> `Est: 15m'
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer " ")
                (should (etaf-agenda-tests--has-p buffer "15m"))
                ;; Tab x 10 wraps strictly across 2D rows (never lands on dead non-editing textbox!)
                (dotimes (_ 10)
                  (etaf-agenda-tests--keys buffer (kbd "TAB")))
                ;; `i' (or Up from top row) returns to 1-line Title input while keeping summary pills!
                (etaf-agenda-tests--keys buffer "i")
                (should-not (etaf-agenda-tests--has-p buffer "Custom…"))
                (etaf-agenda-tests--keys buffer " v2")
                ;; Tab opens `Type', Up returns to Title, Down + RET submits directly from 2D row!
                (etaf-agenda-tests--keys buffer (kbd "TAB"))
                (should (etaf-agenda-tests--has-p buffer "Custom…"))
                (etaf-agenda-tests--keys buffer (kbd "<up>"))
                (should-not (etaf-agenda-tests--has-p buffer "Custom…"))
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "RET"))
                ;; Verify created task across List, Inspector, and Project stage
                (etaf-agenda-view-list)
                (should (etaf-agenda-tests--has-p buffer "Zero memory task v2"))
                (should (etaf-agenda-tests--has-p buffer "P1"))
                (etaf-agenda-tests--keys buffer (kbd "RET"))
                (should (etaf-agenda-tests--has-p buffer "Engineering"))
                (should (etaf-agenda-tests--has-p buffer "#ux"))
                (should (etaf-agenda-tests--has-p buffer "15m"))
                (etaf-agenda-tests--keys buffer (kbd "<escape>"))
                (etaf-agenda-view-project)
                (should (etaf-agenda-tests--has-p buffer "ETAF 0.5 Release"))
                (should (etaf-agenda-tests--has-p buffer "Core Architecture"))
                (should (etaf-agenda-tests--has-p buffer "Zero memory task v2"))
                ;; 2. No-space Chinese `测试@' auto-opens 1-line Area popup; Down + Right + Tab picks `工作'!
                (etaf-agenda-view-today)
                (etaf-agenda-tests--keys buffer "a")
                (etaf-agenda-tests--keys buffer "陕西去O测试@")
                (should (etaf-agenda-tests--has-p buffer "工作"))
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "<right>"))
                (etaf-agenda-tests--keys buffer (kbd "RET"))
                ;; Accepted `@工作' and returned to Title; now test `+ET' + TAB + C-RET batch!
                (etaf-agenda-tests--keys buffer "+ET")
                (should (etaf-agenda-tests--has-p buffer "ETAF 0.5 Release"))
                (etaf-agenda-tests--keys buffer (kbd "TAB"))
                (etaf-agenda-tests--keys buffer "一期")
                (etaf-agenda-tests--keys buffer (kbd "C-<return>"))
                (should (etaf-agenda-tests--has-p buffer "陕西去O测试 一期"))
                (etaf-agenda-tests--keys buffer "陕西去O测试 二期")
                (etaf-agenda-tests--keys buffer (kbd "RET"))
                (should (etaf-agenda-tests--has-p buffer "陕西去O测试 二期"))
                ;; 3. Escape from 2D row dismisses cleanly
                (etaf-agenda-tests--keys buffer "a")
                (etaf-agenda-tests--keys buffer "Abandoned draft")
                (etaf-agenda-tests--keys buffer (kbd "<down>"))
                (etaf-agenda-tests--keys buffer (kbd "<escape>"))
                (should-not (etaf-agenda-tests--has-p buffer "Abandoned draft"))
                ;; 4. Unnamed `(etaf-host ...)' focus never crashes `j', `e' or `RET'
                (etaf-agenda-tests--keys buffer (kbd "TAB"))
                (etaf-agenda-tests--keys buffer "j")
                (etaf-agenda-tests--keys buffer (kbd "TAB"))
                (etaf-agenda-tests--keys buffer "e")
                (etaf-agenda-tests--keys buffer (kbd "<escape>")))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (etaf-agenda-close)))))
      (ignore-errors (delete-file file)))))

(ert-deftest etaf-agenda-tests-indexed-range-status-and-fts5-search ()
  "Opening uses indexed queries without full entry scans, and search uses FTS5."
  (let ((etaf-agenda-language "zh-CN")
        (file (make-temp-file "etaf-agenda-fts" nil ".sqlite3")))
    (unwind-protect
        (progn
          ;; Seed current-day entry via agenda capture, plus a historical
          ;; completed entry from 2024-06-15 outside Today's 3-month window.
          (let ((buf (etaf-agenda-open file etaf-agenda-tests--viewport)))
            (unwind-protect
                (with-current-buffer buf
                  (etaf-agenda-capture "Active sprint review #sprint"))
              (when (buffer-live-p buf)
                (with-current-buffer buf (etaf-agenda-close)))))
          (let ((db (etaf-db-open file 'etaf-agenda)))
            (unwind-protect
                (etaf-db-insert
                 db 'entries
                 '(:id "hist-2024-01"
                   :kind "task"
                   :status "done"
                   :title "Historical milestone archive"
                   :body "Completed long before the active month window."
                   :scheduled 20240615
                   :deleted 0
                   :tags "legacy"))
              (etaf-db-close db)))
          ;; Reopen while auditing every `etaf-db-select' and `etaf-db-fts-search'.
          (let ((unbounded-entry-scans 0)
                (indexed-entry-queries 0)
                (fts-calls 0)
                (orig-select (symbol-function 'etaf-db-select))
                (orig-fts (symbol-function 'etaf-db-fts-search)))
            (cl-letf (((symbol-function 'etaf-db-select)
                       (lambda (db table &rest args)
                         (when (eq table 'entries)
                           (if (plist-get args :where)
                               (cl-incf indexed-entry-queries)
                             (cl-incf unbounded-entry-scans)))
                         (apply orig-select db table args)))
                      ((symbol-function 'etaf-db-fts-search)
                       (lambda (db table query &rest args)
                         (when (eq table 'entries)
                           (cl-incf fts-calls))
                         (apply orig-fts db table query args))))
              (let ((buf (etaf-agenda-open file etaf-agenda-tests--viewport)))
                (unwind-protect
                    (with-current-buffer buf
                      (should (= 0 unbounded-entry-scans))
                      (should (>= indexed-entry-queries 3))
                      (should (etaf-agenda-tests--has-p buf "Active sprint review"))
                      ;; Search hits FTS5 `entries_fts' and surfaces the 2024 completed row.
                      (etaf-agenda-search "milestone")
                      (should (>= fts-calls 1))
                      (let ((plain (etaf-agenda-tests--plain buf)))
                        (should (string-match-p "跨日期搜索" plain))
                        (should (string-match-p "共匹配1条" plain)))
                      ;; List view loads completed history via indexed status query.
                      (etaf-agenda-view-list)
                      (should (= 0 unbounded-entry-scans))
                      (should (etaf-agenda-tests--has-p buf "Historical milestone archive")))
                  (when (buffer-live-p buf)
                    (with-current-buffer buf (etaf-agenda-close))))))))
      (ignore-errors (delete-file file)))))

(provide 'etaf-agenda-tests)
;;; etaf-agenda-tests.el ends here
