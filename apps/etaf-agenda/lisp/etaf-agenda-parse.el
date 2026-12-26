;;; etaf-agenda-parse.el --- Natural-language capture grammar of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; One pure function turns a captured line into structured fields.  Recognised
;; tokens include dates anywhere as bounded words (`今天', `明天', `本周五',
;; `周五', `下周一', `2026-11-02', `12-20', `12月20日'), times (`15:00',
;; `15：00', `15:00-16:00', `14:00 - 15:00'), priorities (`!1'..`!3',
;; `P1'..`P3'), tags (`#tag'), area (`@area'), project (`+project'), estimate
;; (`~30m', `~1.5h', `~45分'), deadline (`截止:明天', `截止:2026-11-25'), habits
;; (`每天', `工作日', `每周', `每周3次'), recurrence (`重复:每天|工作日|每周|每月')
;; and leading `- ' (note) or `? ' (question).  Unrecognised words always stay
;; in the title, so capture never fails.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-agenda-date)

(defconst etaf-agenda--date-words
  '(("day-after-tomorrow" . 2)
    ("tomorrow" . 1) ("tmrw" . 1) ("tmr" . 1)
    ("today" . 0) ("tod" . 0)
    ("yesterday" . -1)
    ("大后天" . 3) ("今天" . 0) ("今日" . 0) ("明天" . 1) ("明日" . 1)
    ("后天" . 2) ("昨天" . -1) ("前天" . -2))
  "Relative day words (English & Chinese) and their offset in days.")

(defconst etaf-agenda--weekday-words
  '(("一" . 1) ("二" . 2) ("三" . 3) ("四" . 4) ("五" . 5) ("六" . 6)
    ("日" . 0) ("天" . 0))
  "Chinese weekday names and their `calendar-day-of-week' value.")

(defconst etaf-agenda--en-weekday-words
  '(("monday" . 1) ("mon" . 1)
    ("tuesday" . 2) ("tues" . 2) ("tue" . 2)
    ("wednesday" . 3) ("wed" . 3)
    ("thursday" . 4) ("thurs" . 4) ("thur" . 4) ("thu" . 4)
    ("friday" . 5) ("fri" . 5)
    ("saturday" . 6) ("sat" . 6)
    ("sunday" . 0) ("sun" . 0))
  "English weekday names and their `calendar-day-of-week' value.")

(defconst etaf-agenda--en-month-words
  '(("jan" . 1) ("january" . 1) ("feb" . 2) ("february" . 2)
    ("mar" . 3) ("march" . 3) ("apr" . 4) ("april" . 4)
    ("may" . 5) ("jun" . 6) ("june" . 6)
    ("jul" . 7) ("july" . 7) ("aug" . 8) ("august" . 8)
    ("sep" . 9) ("sept" . 9) ("september" . 9)
    ("oct" . 10) ("october" . 10) ("nov" . 11) ("november" . 11)
    ("dec" . 12) ("december" . 12))
  "English month names and their 1..12 month index.")

(defconst etaf-agenda--habit-words
  '(("daily" . 7) ("weekdays" . 5) ("weekly" . 1)
    ("每天" . 7) ("每周" . 1) ("工作日" . 5))
  "Habit prefixes and their weekly target days.")

(defconst etaf-agenda--recurrence-words
  '(("daily" . "daily") ("day" . "daily")
    ("weekdays" . "weekdays") ("weekday" . "weekdays")
    ("weekly" . "weekly") ("week" . "weekly")
    ("monthly" . "monthly") ("month" . "monthly")
    ("每天" . "daily") ("每日" . "daily")
    ("工作日" . "weekdays")
    ("每周" . "weekly") ("每星期" . "weekly")
    ("每月" . "monthly"))
  "Recurrence keywords mapped to stored recurrence tokens.")

(defun etaf-agenda--take-bounded (regexp text)
  "Remove the first bounded match of REGEXP from TEXT and return (VALUE . REST).
A match must start at the beginning of TEXT or after whitespace and end at
whitespace or end of TEXT."
  (let ((full (concat "\\(?:^\\|[ \t]\\)\\(" regexp "\\)\\(?:[ \t]\\|$\\)")))
    (if (not (string-match full text))
        (cons nil text)
      (let ((value (match-string 1 text))
            (rest (concat (substring text 0 (match-beginning 0))
                          " "
                          (substring text (match-end 0)))))
        (cons value rest)))))

(defun etaf-agenda--parse-date-token (token today)
  "Parse a single date TOKEN relative to TODAY, returning valid YYYYMMDD or nil."
  (when (and token (not (string-empty-p token)))
    (let ((case-fold-search nil)
          (base-year (/ today 10000)))
      (cond
       ;; YYYY-MM-DD
       ((string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{1,2\\}\\)-\\([0-9]\\{1,2\\}\\)\\'" token)
        (let ((y (string-to-number (match-string 1 token)))
              (m (string-to-number (match-string 2 token)))
              (d (string-to-number (match-string 3 token))))
          (when (etaf-agenda--valid-ymd-p y m d)
            (+ (* 10000 y) (* 100 m) d))))
       ;; MM-DD (current year; roll to next year only if explicitly invalid? keep current year)
       ((string-match "\\`\\([0-9]\\{1,2\\}\\)-\\([0-9]\\{1,2\\}\\)\\'" token)
        (let ((m (string-to-number (match-string 1 token)))
              (d (string-to-number (match-string 2 token))))
          (when (etaf-agenda--valid-ymd-p base-year m d)
            (+ (* 10000 base-year) (* 100 m) d))))
       ;; M月D日 / M月D号
       ((string-match "\\`\\([0-9]\\{1,2\\}\\)月\\([0-9]\\{1,2\\}\\)[日号]\\'" token)
        (let ((m (string-to-number (match-string 1 token)))
              (d (string-to-number (match-string 2 token))))
          (when (etaf-agenda--valid-ymd-p base-year m d)
            (+ (* 10000 base-year) (* 100 m) d))))
       ;; 下周X / 下个周X
       ((string-match "\\`下\\(?:个\\)?\\(?:周\\|星期\\|礼拜\\)\\([一二三四五六日天]\\)\\'" token)
        (etaf-agenda--next-weekday
         today (cdr (assoc (match-string 1 token) etaf-agenda--weekday-words)) t))
       ;; 本周X / 这周X / 周X
       ((string-match "\\`\\(?:[本这]\\)?\\(?:周\\|星期\\|礼拜\\)\\([一二三四五六日天]\\)\\'" token)
        (etaf-agenda--next-weekday
         today (cdr (assoc (match-string 1 token) etaf-agenda--weekday-words)) nil))
       ;; Relative date words (case-insensitive for ASCII)
       ((assoc (downcase token) etaf-agenda--date-words)
        (etaf-agenda--shift today (cdr (assoc (downcase token) etaf-agenda--date-words))))
       ;; English weekday names (`fri', `friday', `next-mon', `next-friday')
       ((let ((low (downcase token)))
          (cond
           ((and (string-prefix-p "next-" low)
                 (assoc (substring low 5) etaf-agenda--en-weekday-words))
            (etaf-agenda--next-weekday
             today (cdr (assoc (substring low 5) etaf-agenda--en-weekday-words)) t))
           ((and (string-prefix-p "this-" low)
                 (assoc (substring low 5) etaf-agenda--en-weekday-words))
            (etaf-agenda--next-weekday
             today (cdr (assoc (substring low 5) etaf-agenda--en-weekday-words)) nil))
           ((assoc low etaf-agenda--en-weekday-words)
            (etaf-agenda--next-weekday
             today (cdr (assoc low etaf-agenda--en-weekday-words)) nil)))))
       (t nil)))))

(defun etaf-agenda--parse-leading-date (text today)
  "Remove a leading date word or ISO/CN date from TEXT and return (YMD . REST)."
  (let ((case-fold-search nil)
        (found nil))
    (cond
     ;; Leading YYYY-MM-DD (requires boundary after date)
     ((string-match "\\`[ \t]*\\([0-9]\\{4\\}-[0-9]\\{1,2\\}-[0-9]\\{1,2\\}\\)\\(?:[ \t]\\|$\\)" text)
      (let* ((tok (match-string 1 text))
             (end1 (match-end 1))
             (parsed (etaf-agenda--parse-date-token tok today)))
        (if parsed
            (cons parsed (concat " " (substring text end1)))
          (cons nil text))))
     ;; Leading M月D日 / M月D号 / MM-DD
     ((string-match "\\`[ \t]*\\([0-9]\\{1,2\\}月[0-9]\\{1,2\\}[日号]\\|[0-9]\\{1,2\\}-[0-9]\\{1,2\\}\\)\\(?:[ \t]\\|$\\)" text)
      (let* ((tok (match-string 1 text))
             (end1 (match-end 1))
             (parsed (etaf-agenda--parse-date-token tok today)))
        (if parsed
            (cons parsed (concat " " (substring text end1)))
          (cons nil text))))
     (t
      (let ((next-week nil)
            (probe text)
            wday mend)
        (when (string-match "\\`[ \t]*下\\(?:个\\)?\\(周\\|星期\\|礼拜\\)" probe)
          (setq next-week t
                probe (concat " " (match-string 1 probe)
                              (substring probe (match-end 0)))))
        (when (and (not next-week)
                   (string-match "\\`[ \t]*[本这]\\(周\\|星期\\|礼拜\\)" probe))
          (setq probe (concat " " (match-string 1 probe)
                              (substring probe (match-end 0)))))
        (if (and (string-match "\\`[ \t]*\\(?:周\\|星期\\|礼拜\\)\\([一二三四五六日天]\\)"
                               probe)
                 (progn
                   (setq wday (match-string 1 probe)
                         mend (match-end 0))
                   (let ((tail (substring probe mend)))
                     (or (string-empty-p tail)
                         (string-match-p "\\`[ \t0-9]" tail)))))
            (let ((target (cdr (assoc wday etaf-agenda--weekday-words)))
                  (rest (concat " " (substring probe mend))))
              (cons (etaf-agenda--next-weekday today target next-week)
                    rest))
          (let* ((trimmed (string-trim-left text))
                 (case-fold-search t))
            (cond
             ;; Leading `next Mon' / `this Fri'
             ((and (string-match
                    "\\`\\(next\\|this\\)[ \t]+\\([a-zA-Z]+\\)\\(?:[ \t]\\|$\\)"
                    trimmed)
                   (assoc (downcase (match-string 2 trimmed))
                          etaf-agenda--en-weekday-words))
              (let ((nxt (equal (downcase (match-string 1 trimmed)) "next"))
                    (dow (cdr (assoc (downcase (match-string 2 trimmed))
                                     etaf-agenda--en-weekday-words))))
                (setq found (etaf-agenda--next-weekday today dow nxt)
                      text (concat " " (substring trimmed (match-end 2))))))
             ;; Leading `Dec 25' / `January 5'
             ((and (string-match
                    "\\`\\([a-zA-Z]+\\)[ \t]+\\([0-9]\\{1,2\\}\\)\\(?:[ \t]\\|$\\)"
                    trimmed)
                   (assoc (downcase (match-string 1 trimmed))
                          etaf-agenda--en-month-words))
              (let* ((base-year (/ today 10000))
                     (m (cdr (assoc (downcase (match-string 1 trimmed))
                                    etaf-agenda--en-month-words)))
                     (d (string-to-number (match-string 2 trimmed))))
                (when (etaf-agenda--valid-ymd-p base-year m d)
                  (setq found (+ (* 10000 base-year) (* 100 m) d)
                        text (concat " " (substring trimmed (match-end 2)))))))
             (t
              (cl-loop for (word . offset) in etaf-agenda--date-words
                       for ascii-p = (string-match-p "\\`[a-zA-Z-]+\\'" word)
                       when (and (if ascii-p
                                     (string-prefix-p word (downcase trimmed))
                                   (string-prefix-p word trimmed))
                                 (let ((tail (substring trimmed (length word))))
                                   (or (string-empty-p tail)
                                       (if ascii-p
                                           (string-match-p "\\`[ \t]" tail)
                                         (string-match-p "\\`[ \t0-9]" tail)))))
                       do (setq found (etaf-agenda--shift today offset))
                          (setq text (concat " " (substring trimmed (length word))))
                          (cl-return))))
            (cons found text))))))))

(defun etaf-agenda--parse-date (text today)
  "Remove a date expression from TEXT (leading or bounded mid/trailing token).
Return (YMD . REST).  Mid-sentence matches require whitespace boundaries so
compound Chinese phrases like `明天见' remain untouched."
  (let ((lead (etaf-agenda--parse-leading-date text today)))
    (if (car lead)
        lead
      ;; Scan whitespace-bounded tokens for dates anywhere in TEXT
      (let ((found nil)
            (pos 0)
            (out text))
        (while (and (null found)
                    (string-match "\\(?:^\\|[ \t]\\)\\([^ \t]+\\)\\(?:[ \t]\\|$\\)" out pos))
          (let* ((tok (match-string 1 out))
                 (beg (match-beginning 0))
                 (end (match-end 0))
                 (tok-end (match-end 1))
                 (parsed (etaf-agenda--parse-date-token tok today)))
            (if parsed
                (setq found parsed
                      out (concat (substring out 0 beg) " " (substring out end)))
              (setq pos tok-end))))
        (cons found out)))))

(defun etaf-agenda--hhmm (string)
  "Return the HHMM integer of STRING (H:MM or H：MM), or nil."
  (when (and string
             (string-match "\\`\\([0-9]\\{1,2\\}\\)[:：]\\([0-9]\\{2\\}\\)\\'" string))
    (let ((hour (string-to-number (match-string 1 string)))
          (minute (string-to-number (match-string 2 string))))
      (and (< hour 24) (< minute 60) (+ (* hour 100) minute)))))

(defun etaf-agenda--parse-time (text)
  "Remove a clock time or range from TEXT (supports `:'/`：' and spaced ranges).
Return (AT END . REST); AT and END are HHMM integers or nil."
  (let ((regexp (concat "\\(?:^\\|[ \t]\\)"
                        "\\([0-9]\\{1,2\\}[:：][0-9]\\{2\\}\\)"
                        "\\(?:[ \t]*[-~–][ \t]*\\([0-9]\\{1,2\\}[:：][0-9]\\{2\\}\\)\\)?"
                        "\\(?:[ \t]\\|$\\)")))
    (if (not (string-match regexp text))
        (list nil nil text)
      (let* ((first (match-string 1 text))
             (second (match-string 2 text))
             (beg (match-beginning 0))
             (end (match-end 0))
             (at (etaf-agenda--hhmm first))
             (end-at (etaf-agenda--hhmm second)))
        (if (null at)
            (list nil nil text)
          (list at end-at
                (concat (substring text 0 beg) " " (substring text end))))))))

(defun etaf-agenda--parse-estimate (token)
  "Parse estimate TOKEN such as `~30m', `~1.5h', `~45分', returning minutes."
  (when (and token (string-prefix-p "~" token))
    (let ((body (substring token 1))
          (case-fold-search t))
      (cond
       ((string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:hr?s?\\|小时\\)\\'" body)
        (round (* 60 (string-to-number (match-string 1 body)))))
       ((string-match "\\`\\([0-9]+\\)\\(?:m\\|mins?\\|分\\|分钟\\)\\'" body)
        (string-to-number (match-string 1 body)))
       (t nil)))))

(defun etaf-agenda--parse-habit-prefix (text)
  "Parse a leading habit frequency prefix from TEXT.
Supports `3x/week', `every day', `daily', `weekdays', `weekly', `每周N次', `每天'.
Return (TARGET . REST) where TARGET is 1..7 or nil."
  (let ((trimmed (string-trim-left text))
        (case-fold-search t))
    (cond
     ((string-match "\\`每周[ \t]*\\([1-7]\\)[ \t]*[次天][ \t]+" trimmed)
      (cons (string-to-number (match-string 1 trimmed))
            (concat " " (substring trimmed (match-end 0)))))
     ((string-match "\\`\\([1-7]\\)x[ \t]*\\(?:/\\|a[ \t]+\\|per[ \t]+\\)\\(?:wk\\|week\\)[ \t]+"
                    trimmed)
      (cons (string-to-number (match-string 1 trimmed))
            (concat " " (substring trimmed (match-end 0)))))
     ((string-match "\\`every[ \t]+day[ \t]+" trimmed)
      (cons 7 (concat " " (substring trimmed (match-end 0)))))
     (t
      (let ((found nil) (rest text) (low (downcase trimmed)))
        (dolist (pair etaf-agenda--habit-words)
          (let* ((word (car pair))
                 (ascii-p (string-match-p "\\`[a-z]+\\'" word)))
            (when (and (not found)
                       (if ascii-p
                           (string-prefix-p word low)
                         (string-prefix-p word trimmed))
                       (string-match-p "\\`[ \t]+" (substring trimmed (length word))))
              (setq found (cdr pair)
                    rest (concat " " (substring trimmed (length word)))))))
        (unless found
          (dolist (pair etaf-agenda--habit-words)
            (when (not found)
              (let ((tk (etaf-agenda--take-bounded (regexp-quote (car pair)) text)))
                (when (car tk)
                  (setq found (cdr pair) rest (cdr tk)))))))
        (cons found rest))))))

(defun etaf-agenda--clean (text)
  "Collapse whitespace in TEXT and trim it."
  (string-trim (replace-regexp-in-string "[ \t\n]+" " " text)))

(defun etaf-agenda-parse (text &optional today)
  "Return the structured capture fields of TEXT relative to TODAY.
Result plist keys: `:title', `:kind', `:date', `:at', `:end', `:deadline',
`:estimate', `:priority', `:tags', `:container' (area name), `:project'
(project name), `:habit' and `:recurrence'."
  (let* ((today (or today (etaf-agenda--today)))
         (rest text)
         (kind nil)
         (tags nil)
         (container nil)
         (project nil)
         (priority nil)
         (estimate nil)
         (deadline nil)
         (habit nil)
         (recurrence nil)
         (case-fold-search nil))
    ;; Leading note/question shorthand
    (let ((trimmed (string-trim-left rest)))
      (cond
       ((string-prefix-p "- " trimmed)
        (setq kind "note" rest (substring trimmed 2)))
       ((or (string-prefix-p "? " trimmed) (string-prefix-p "？ " trimmed))
        (setq kind "question" rest (substring trimmed 2)))))
    ;; #tags (repeatable)
    (while (string-match "\\(?:^\\|[ \t]\\)#\\([^ \t]+\\)\\(?:[ \t]\\|$\\)" rest)
      (push (match-string 1 rest) tags)
      (setq rest (concat (substring rest 0 (match-beginning 0)) " "
                         (substring rest (match-end 0)))))
    ;; @area (supports @"Multi Word" or @word)
    (if (string-match "\\(?:^\\|[ \t]\\)@\"\\([^\"]+\\)\"\\(?:[ \t]\\|$\\)" rest)
        (setq container (match-string 1 rest)
              rest (concat (substring rest 0 (match-beginning 0)) " "
                           (substring rest (match-end 0))))
      (let ((pair (etaf-agenda--take-bounded "@[^ \t]+" rest)))
        (setq container (and (car pair) (substring (car pair) 1))
              rest (cdr pair))))
    ;; +project (supports +"Multi Word" or +word)
    (if (string-match "\\(?:^\\|[ \t]\\)\\+\"\\([^\"]+\\)\"\\(?:[ \t]\\|$\\)" rest)
        (setq project (match-string 1 rest)
              rest (concat (substring rest 0 (match-beginning 0)) " "
                           (substring rest (match-end 0))))
      (let ((pair (etaf-agenda--take-bounded "\\+[^ \t]+" rest)))
        (setq project (and (car pair) (substring (car pair) 1))
              rest (cdr pair))))
    ;; !1..!3 or P1..P3 / p1..p3 priority
    (let ((pair (etaf-agenda--take-bounded "[!Pp][123]" rest)))
      (setq priority (and (car pair) (string-to-number (substring (car pair) 1)))
            rest (cdr pair)))
    ;; ~estimate
    (let ((pair (etaf-agenda--take-bounded
                 "~[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[hHmM]\\|hrs?\\|mins?\\|小时\\|分钟?\\)"
                 rest)))
      (when (car pair)
        (setq estimate (etaf-agenda--parse-estimate (car pair))
              rest (cdr pair))))
    ;; due:DATE / deadline:DATE / 截止:DATE
    (let* ((case-fold-search t)
           (pair (etaf-agenda--take-bounded "\\(?:due\\|deadline\\|截止\\)[:：][^ \t]+" rest)))
      (when (car pair)
        (let* ((raw (replace-regexp-in-string
                     "\\`\\(?:due\\|deadline\\|截止\\)[:：]" "" (car pair)))
               (parsed (etaf-agenda--parse-date-token raw today)))
          (when parsed
            (setq deadline parsed
                  rest (cdr pair))))))
    ;; repeat:FREQ / every:FREQ / 重复:FREQ
    (let* ((case-fold-search t)
           (pair (etaf-agenda--take-bounded "\\(?:repeat\\|every\\|重复\\)[:：][^ \t]+" rest)))
      (when (car pair)
        (let* ((raw (downcase (replace-regexp-in-string
                               "\\`\\(?:repeat\\|every\\|重复\\)[:：]" "" (car pair))))
               (freq (cdr (assoc raw etaf-agenda--recurrence-words))))
          (when freq
            (setq recurrence freq
                  rest (cdr pair))))))
    ;; Leading habit prefix (only when not explicit recurrence)
    (unless recurrence
      (let ((hpair (etaf-agenda--parse-habit-prefix rest)))
        (when (car hpair)
          (setq habit (car hpair)
                rest (cdr hpair)))))
    ;; Time and date
    (let* ((time-pair (etaf-agenda--parse-time rest))
           (at (nth 0 time-pair))
           (end (nth 1 time-pair))
           (date-pair (etaf-agenda--parse-date (nth 2 time-pair) today)))
      (when (and (null kind) at (not habit))
        (setq kind "event"))
      (list :title (let ((title (etaf-agenda--clean (cdr date-pair))))
                     (if (string-empty-p title) (string-trim text) title))
            :kind kind
            :date (and (not habit) (car date-pair))
            :at at
            :end end
            :deadline deadline
            :estimate estimate
            :priority priority
            :tags (nreverse tags)
            :container container
            :project project
            :habit habit
            :recurrence recurrence))))

(provide 'etaf-agenda-parse)
;;; etaf-agenda-parse.el ends here
