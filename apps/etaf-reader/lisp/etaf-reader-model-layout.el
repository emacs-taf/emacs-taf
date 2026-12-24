;;; etaf-reader-model-layout.el --- Reader refs, wrapping and column packing -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reactive ref accessors, viewport layout metrics, CJK/ASCII line wrapping,
;; chapter loading, and visual column packing for `etaf-reader'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'etaf)
(require 'etaf-reader-theme)
(require 'etaf-reader-store)
(require 'etaf-reader-library)

(defcustom etaf-reader-font-size nil
  "Optional text size override (CSS pixels) for the reading column."
  :type '(choice (const :tag "Theme default" nil) integer)
  :group 'etaf-reader)

(defcustom etaf-reader-remember-positions t
  "Whether reading positions are stored and restored per book."
  :type 'boolean
  :group 'etaf-reader)

(defcustom etaf-reader-track-reading-time t
  "Whether the reader accumulates per-book reading time."
  :type 'boolean
  :group 'etaf-reader)

(defcustom etaf-reader-save-delay 2.0
  "Seconds of quiet before the reading position is written."
  :type 'number
  :group 'etaf-reader)

(defcustom etaf-reader-search-limit 200
  "Maximum matches collected by one in-book search."
  :type 'integer
  :group 'etaf-reader)

;;; ---------------------------------------------------------------------------
;;; Refs
;;; ---------------------------------------------------------------------------

(defun etaf-reader--ref (session key)
  "Return SESSION's reactive source named KEY."
  (plist-get session key))

(defun etaf-reader--read (session key)
  "Return SESSION's current value for KEY, tracked while rendering.
`:line' is a plain field: the page-turn fast path moves the visible window
through retained Hosts without an ordinary publication, so its authoritative
value must not be a reactive source."
  (if (eq key :line)
      (plist-get session :line)
    (etaf-value (etaf-reader--ref session key))))

(defun etaf-reader--write (session key value)
  "Publish VALUE as SESSION's value for KEY and return VALUE.
Writes to `:line' stay plain; use `etaf-reader-repaint' when the change needs
an ordinary publication (a chapter, a styled window or a reflow)."
  (if (eq key :line)
      (setf (plist-get session :line) value)
    (let ((ref (etaf-reader--ref session key)))
      (when ref
        (unless (equal (etaf-value ref) value)
          (etaf-set-value ref value)))))
  value)

(defun etaf-reader-repaint (session)
  "Repaint the mounted reader with an ordinary publication."
  (etaf-reader--write session :revision
                      (1+ (or (etaf-reader--read session :revision) 0))))

(defun etaf-reader-message (session text)
  "Show TEXT in SESSION's status line."
  (etaf-reader--write session :message text))

;;; ---------------------------------------------------------------------------
;;; Layout metrics
;;; ---------------------------------------------------------------------------

(defun etaf-reader--book-author (book)
  "Return BOOK's trimmed author, or \"未知作者\" when blank."
  (let ((author (string-trim (or (plist-get book :author) ""))))
    (if (string-empty-p author) "未知作者" author)))

(defun etaf-reader--single-line (text)
  "Collapse whitespace and line breaks in TEXT into one trimmed line."
  (string-trim (replace-regexp-in-string "[\n\r\t ]+" " " (or text ""))))

(defun etaf-reader--line-span (entry)
  "Return the source character length covered by wrapped line ENTRY."
  (max 0 (- (or (plist-get entry :end) 0)
            (or (plist-get entry :start) 0))))

(defun etaf-reader--line-shift (entry)
  "Return how many display prefix characters precede ENTRY's source text."
  (let ((len (length (or (plist-get entry :text) "")))
        (span (etaf-reader--line-span entry)))
    (max 0 (- len span))))

(defun etaf-reader--window (session)
  "Return the window showing SESSION, or nil."
  (let ((buffer (plist-get session :buffer)))
    (and (buffer-live-p buffer)
         (or (get-buffer-window buffer t)
             (and (eq (current-buffer) buffer) (selected-window))))))

(defun etaf-reader--metrics-for (width height mode &optional sidebar)
  "Return the reading metrics for WIDTH columns and HEIGHT rows.
When SIDEBAR is non-nil and WIDTH is not narrow, subtract its 26-column width
before deciding two-column spread and line wrap width.  Scroll mode always
uses a single column."
  (let* ((narrow (< width 68))
         (sidebar-width (if (and sidebar (not narrow)) 26 0))
         (content-width (max 24 (- width sidebar-width)))
         (layout (cond (narrow 'narrow)
                       ((>= content-width 104) 'wide)
                       (t 'medium)))
         (spread (if (and (eq mode 'page) (eq layout 'wide)) 2 1))
         (available (- content-width (+ (* spread 5) (* (1+ spread) 2) 4)))
         (columns (max 16 (min 48 (/ available spread))))
         (rows (max 4 (- height 7))))
    (list :columns columns :rows rows :spread spread :layout layout
          :mode mode)))

(defun etaf-reader--line-for-offset (lines offset)
  "Return the first line index whose end is past OFFSET."
  (let ((index 0) (found nil))
    (while (and lines (not found))
      (if (>= (or (plist-get (car lines) :end) 0) offset)
          (setq found index)
        (setq lines (cdr lines) index (1+ index))))
    (or found 0)))

;;; ---------------------------------------------------------------------------
;;; Wrapping
;;; ---------------------------------------------------------------------------

(defun etaf-reader--trim-line (text start end indent)
  "Return (STRING START TRIMMED-END) for TEXT[START,END) with INDENT."
  (let ((trimmed end))
    (while (and (> trimmed start)
                (memq (aref text (1- trimmed)) '(?\s ?\t)))
      (setq trimmed (1- trimmed)))
    (list (concat indent (substring text start trimmed)) start trimmed)))

(defconst etaf-reader--no-line-start-chars
  "。，、；：？！）》」』】〉”’.,;:?!)]}%"
  "Punctuation that should not start a wrapped line.")

(defconst etaf-reader--no-line-end-chars
  "（《「『【〈“‘([{"
  "Opening punctuation that should not be left alone at a line break.")

(defun etaf-reader--ascii-word-char-p (ch)
  "Return non-nil when CH is part of an ASCII word or number."
  (or (<= ?a ch ?z) (<= ?A ch ?Z) (<= ?0 ch ?9) (memq ch '(?' ?- ?_))))

(defun etaf-reader--choose-break (text start position)
  "Choose a clean break offset <= POSITION for TEXT starting at START.
Avoids splitting ASCII words mid-word and avoids starting the next line with
closing or separating punctuation."
  (let ((break position)
        (ch (aref text position)))
    (cond
     ((and (> position start)
           (etaf-reader--ascii-word-char-p ch)
           (etaf-reader--ascii-word-char-p (aref text (1- position))))
      (let ((scan (1- position))
            (limit (max (1+ start) (- position 18))))
        (while (and (> scan limit)
                    (etaf-reader--ascii-word-char-p (aref text (1- scan))))
          (setq scan (1- scan)))
        (when (and (> scan start)
                   (not (etaf-reader--ascii-word-char-p (aref text (1- scan)))))
          (setq break scan))))
     ((and (> (- position start) 2)
           (cl-position ch etaf-reader--no-line-start-chars)
           (not (cl-position (aref text (1- position))
                             etaf-reader--no-line-end-chars)))
      (setq break (1- position))))
    (when (and (> (- break start) 2)
               (cl-position (aref text (1- break))
                            etaf-reader--no-line-end-chars))
      (setq break (1- break)))
    break))

(defun etaf-reader--wrap-segment (text from to columns indent)
  "Wrap TEXT[FROM,TO) into (STRING START END) lines no wider than COLUMNS.
INDENT is prepended to the first produced line but keeps source offsets; its
own display width counts against the first line."
  (let ((lines nil) (position from) (start from)
        (width (if indent
                   (cl-loop for character across indent
                            sum (char-width character))
                 0))
        (pending indent))
    (while (< position to)
      (let* ((character (aref text position))
             (character-width (char-width character)))
        (if (and (> (+ width character-width) columns)
                 (> position start))
            (let ((break (etaf-reader--choose-break text start position)))
              (push (etaf-reader--trim-line text start break pending) lines)
              (setq start break width 0 pending nil)
              (while (and (< start to) (memq (aref text start) '(?\s ?\t)))
                (setq start (1+ start)))
              (setq position start))
          (setq width (+ width character-width))
          (setq position (1+ position)))))
    (when (or (> to from) (null lines))
      (push (etaf-reader--trim-line text start to pending) lines))
    (nreverse lines)))

(defun etaf-reader--wrap-text (text columns &optional indent)
  "Wrap TEXT into (STRING START END) lines, honoring explicit newlines."
  (let ((segments nil) (index 0) (length (length (or text ""))))
    (while (< index length)
      (let ((newline (or (cl-position ?\n text :start index) length)))
        (setq segments (nconc segments
                              (etaf-reader--wrap-segment
                               text index newline columns
                               (and (= index 0) indent))))
        (setq index (1+ newline))))
    segments))

(defun etaf-reader--block-kind (type)
  "Return the line kind and indent of block TYPE as a cons."
  (pcase type
    ((or "h1" "h2" "h3" "h4" "h5" "h6") '(heading . nil))
    ("quote" '(quote . nil))
    ("pre" '(pre . nil))
    (_ '(body . "  "))))

(defun etaf-reader--line-styles (block line-start line-end shift)
  "Return styled ranges of one line from BLOCK's runs.
SHIFT is how many display characters (indent/prefix) precede the source text."
  (let ((runs (plist-get block :runs)) (styles nil))
    (dolist (run runs)
      (let* ((start (max line-start (or (plist-get run :start) 0)))
             (end (min line-end (or (plist-get run :end) 0))))
        (when (< start end)
          (push (list (+ shift (- start line-start))
                      (+ shift (- end line-start))
                      (or (plist-get run :style) ""))
                styles))))
    (nreverse styles)))

(defun etaf-reader--wrap-chapter (chapter columns &optional paragraph-gaps)
  "Return CHAPTER's wrapped lines for COLUMNS.
Each line is a plist: `:key' `:start' `:end' `:text' `:kind' `:styles' `:src'."
  (let ((blocks (plist-get chapter :blocks))
        (text (or (plist-get chapter :text) ""))
        (lines nil)
        (key 0))
    (cl-labels ((emit (line-text start end kind styles src)
                  (push (list :key key :start start :end end :text line-text
                              :kind kind :styles styles :src src)
                        lines)
                  (setq key (1+ key)))
                (wrap-block (block)
                  (let* ((type (or (plist-get block :type) "p"))
                         (block-text (or (plist-get block :text) ""))
                         (base (or (plist-get block :start) 0))
                         (kind (car (etaf-reader--block-kind type)))
                         (indent (cdr (etaf-reader--block-kind type)))
                         (prefix (and (eq kind 'quote) "▎ ")))
                    (cond
                     ((equal type "img")
                      (emit (format "[图片%s]"
                                    (let ((alt (plist-get block :alt)))
                                      (if (and alt (not (string-empty-p alt)))
                                          (format "：%s" alt) "")))
                            base base 'img nil (plist-get block :src)))
                     ((equal type "hr")
                      (emit "· · ·" base base 'hr nil nil))
                     (t
                      (dolist (segment
                               (etaf-reader--wrap-text block-text columns indent))
                        (let* ((shift (length (or indent "")))
                               (line-text (nth 0 segment))
                               (start (nth 1 segment))
                               (end (nth 2 segment)))
                          (when prefix
                            (setq line-text (concat prefix line-text))
                            (setq shift (+ shift (length prefix))))
                          (emit line-text (+ base start) (+ base end) kind
                                (etaf-reader--line-styles block start end shift)
                                nil))))))))
      (if blocks
          (dolist (block blocks)
            (when (and paragraph-gaps lines)
              (let ((offset (or (plist-get block :start) 0)))
                (emit "" offset offset 'gap nil nil)))
            (wrap-block block))
        (dolist (segment (etaf-reader--wrap-text text columns))
          (emit (nth 0 segment) (nth 1 segment) (nth 2 segment)
                'body nil nil))))
    (nreverse lines)))

(defun etaf-reader-reflow (session)
  "Re-wrap the current chapter for the session's current columns.
Keeps the reading position by offset."
  (let* ((chapter (etaf-reader--read session :chapter))
         (lines (etaf-reader--read session :lines))
         (line (etaf-reader--read session :line))
         (columns (or (plist-get (etaf-reader--read session :metrics) :columns)
                      40)))
    (when chapter
      (let* ((entry (nth (min line (max 0 (1- (length lines)))) lines))
             (offset (or (plist-get entry :start) 0))
             (new-lines (etaf-reader--wrap-chapter
                         chapter columns
                         (eq (etaf-reader--read session :density)
                             'comfortable))))
        (etaf-batch
          (etaf-reader--write session :line
                              (etaf-reader--line-for-offset new-lines offset))
          (etaf-reader--write session :lines new-lines))))))

(defun etaf-reader-sync-metrics (session &optional width height)
  "Recompute SESSION's metrics from its window (or WIDTH/HEIGHT).
When the column count changes the current chapter is re-wrapped, so a window
resize or width change never leaves stale line breaks."
  (let* ((window (unless (and width height) (etaf-reader--window session)))
         (width (or width
                    (and (window-live-p window) (window-body-width window))
                    80))
         (height (or height
                     (and (window-live-p window) (window-body-height window))
                     24))
         (previous (etaf-reader--read session :metrics))
         (manual (plist-get previous :manual))
         (sidebar (etaf-reader--read session :sidebar))
         (content-width (max 24 (- width (if (and sidebar (>= width 68)) 26 0))))
         (metrics (etaf-reader--metrics-for width height
                                            (etaf-reader--read session :mode)
                                            sidebar)))
    (when (and manual
               (= (or (plist-get previous :spread) 1)
                  (or (plist-get metrics :spread) 1)))
      (let* ((requested (or (plist-get previous :requested-columns)
                            (plist-get previous :columns) 40))
             (spread (max 1 (plist-get metrics :spread)))
             (max-cols (max 16 (/ (- content-width (+ (* spread 5)
                                                      (* (1+ spread) 2) 4))
                                  spread))))
        (plist-put metrics :columns (min requested max-cols))
        (setq metrics (plist-put metrics :requested-columns requested))
        (setq metrics (plist-put metrics :manual t))))
    (etaf-batch
      (etaf-reader--write session :window-rows height)
      (etaf-reader--write session :window-columns width)
      (etaf-reader--write session :metrics metrics)
      (unless (equal (plist-get previous :columns) (plist-get metrics :columns))
        (etaf-reader-reflow session)))
    metrics))

(defun etaf-reader--page-size (session)
  "Return how many lines one page shows."
  (let ((metrics (etaf-reader--read session :metrics)))
    (* (or (plist-get metrics :rows) 20)
       (or (plist-get metrics :spread) 1))))

(defun etaf-reader-set-metrics (session columns rows spread layout mode)
  "Set SESSION's layout explicitly and re-wrap the current chapter.
Use this from scripts and tests to drive a headless session at a chosen
geometry; a mounted reader gets its metrics from its window instead."
  (etaf-batch
    (etaf-reader--write session :metrics
                        (list :columns columns :rows rows :spread spread
                              :layout layout :mode mode))
    (etaf-reader--write session :mode mode)
    (etaf-reader-reflow session)))

;;; ---------------------------------------------------------------------------
;;; Chapter loading and column packing
;;; ---------------------------------------------------------------------------

(defun etaf-reader--chapter-id (book index)
  "Return the chapter identity of BOOK's chapter INDEX."
  (format "%s#%d" book index))

(defun etaf-reader-chapter-summaries (book)
  "Return BOOK's chapter summaries from the store."
  (etaf-reader-store-chapters book))

(defun etaf-reader--chapter-start (session index)
  "Return how many characters precede chapter INDEX in SESSION's book."
  (let ((total 0))
    (dolist (chapter (etaf-reader--read session :chapters) total)
      (when (< (or (plist-get chapter :idx) 0) index)
        (setq total (+ total (or (plist-get chapter :chars) 0)))))))

(defun etaf-reader--parse-blocks (json)
  "Parse stored block JSON, returning nil for empty or broken data."
  (when (and json (stringp json) (not (string-empty-p json)))
    (condition-case nil
        (let ((value (json-parse-string json :object-type 'plist
                                        :array-type 'list
                                        :null-object nil :false-object nil)))
          (and (listp value) value))
      (json-error nil))))

(defun etaf-reader-load-chapter (session index &optional offset)
  "Load chapter INDEX of SESSION's book into the session and return it.
OFFSET positions the window inside the chapter before the single publication
that shows it.  Signals `etaf-reader-error' when the chapter is not stored."
  (let* ((book (etaf-reader--read session :book))
         (book-id (plist-get book :id))
         (summaries (etaf-reader--read session :chapters))
         (summary (seq-find (lambda (row)
                              (= (or (plist-get row :idx) -1) index))
                            summaries))
         (chapter-id (etaf-reader--chapter-id book-id index))
         (content (etaf-reader-store-content chapter-id)))
    (unless (and summary content)
      (signal 'etaf-reader-error
              (list (format "章节未导入：第 %d 章" index))))
    (let* ((chapter (list :index index
                          :title (or (plist-get summary :title) "")
                          :chars (or (plist-get summary :chars) 0)
                          :text (or (plist-get content :text) "")
                          :blocks (etaf-reader--parse-blocks
                                   (plist-get content :blocks))
                          :start (etaf-reader--chapter-start session index)))
           (metrics (etaf-reader--read session :metrics))
           (lines (etaf-reader--wrap-chapter
                   chapter (or (plist-get metrics :columns) 40)
                   (eq (etaf-reader--read session :density) 'comfortable))))
      (etaf-reader--write session :line
                          (if (and offset (> (or offset 0) 0))
                              (etaf-reader--line-for-offset lines offset)
                            0))
      (etaf-batch
        (etaf-reader--write session :chapter chapter)
        (etaf-reader--write session :lines lines)
        (etaf-reader--write session :annotations
                            (etaf-reader-store-annotations book-id index))
        (etaf-reader--write session :selection nil)
        (etaf-reader--write session :cursor nil)
        (etaf-reader--write session :toolbar nil))
      chapter)))

(defun etaf-reader-lines (session)
  "Return the wrapped lines of SESSION's current chapter."
  (etaf-reader--read session :lines))

(defun etaf-reader--clamp-line (session line)
  "Clamp LINE to SESSION's current chapter."
  (max 0 (min (max 0 (1- (length (etaf-reader--read session :lines)))) line)))

(defun etaf-reader--line-image (session line)
  "Return LINE's picture as (:src :columns :rows), or nil when unavailable.
Uses the cached image dimension loader in `etaf-reader-library' so Views stay
pure and never invoke `create-image' synchronously during render."
  (let* ((src (plist-get line :src))
         (book (etaf-reader--read session :book))
         (id (plist-get book :id))
         (path (and src id
                    (expand-file-name
                     src (etaf-reader--cache-book-directory id)))))
    (when (and path (file-readable-p path))
      (let* ((metrics (etaf-reader--read session :metrics))
             (columns (min 40 (max 16 (or (plist-get metrics :columns) 40))))
             (max-rows (max 4 (min 24 (- (or (plist-get metrics :rows) 20) 2))))
             (pixels (etaf-reader--image-pixel-size path))
             (dm (and (fboundp 'etaf-display-metrics)
                      (plist-get (etaf-display-capabilities) :graphic)
                      (etaf-display-metrics)))
             (char-width (max 1 (or (plist-get dm :char-width)
                                    (frame-char-width))))
             (char-height (max 1 (or (plist-get dm :line-height)
                                     (frame-char-height))))
             (rows (if pixels
                       (max 1 (min max-rows
                                   (round (/ (* columns char-width (cdr pixels))
                                             (* (car pixels) char-height)))))
                     (min max-rows 8))))
        (list :src path :columns columns :rows rows)))))

(defun etaf-reader--line-visual-rows (session line max-rows)
  "Return how many screen rows LINE occupies in SESSION, bounded by MAX-ROWS."
  (if (eq (plist-get line :kind) 'img)
      (if-let* ((image (etaf-reader--line-image session line)))
          (max 1 (min (max 1 max-rows) (or (plist-get image :rows) 1)))
        1)
    1))

(defun etaf-reader--pack-columns (session lines top rows spread)
  "Pack visible lines from TOP into SPREAD columns of up to ROWS visual rows.
Return (:slices SLICES :count COUNT) where each line carries a sequential
`:slot' index.  On text-only pages every line has height 1, so each column
holds ROWS lines and COUNT equals `(* rows spread)'."
  (let* ((rows (max 1 rows))
         (spread (max 1 spread))
         (remaining (nthcdr top lines))
         (has-img (cl-some (lambda (line) (eq (plist-get line :kind) 'img))
                           (seq-take remaining (* rows spread)))))
    (if (not has-img)
        (let* ((page-size (* rows spread))
               (visible (cl-loop for slot below page-size
                                 for line = (pop remaining)
                                 collect (plist-put (copy-sequence line)
                                                    :slot slot)))
               (slices (cl-loop for column from 0 below spread
                                for from = (* column rows)
                                for to = (min (length visible) (+ from rows))
                                when (< from to)
                                collect (seq-subseq visible from to))))
          (list :slices slices :count page-size))
      (let ((slot 0) (consumed 0) (slices nil))
        (dotimes (_ spread)
          (let ((used 0) (col nil))
            (while (and remaining (< used rows))
              (let* ((line (car remaining))
                     (h (etaf-reader--line-visual-rows
                         session line (max 1 (- rows 2)))))
                (if (and col (> (+ used h) rows))
                    (setq used rows)
                  (pop remaining)
                  (push (plist-put (copy-sequence line) :slot slot) col)
                  (setq slot (1+ slot)
                        consumed (1+ consumed)
                        used (+ used h)))))
            (when col
              (push (nreverse col) slices))))
        (list :slices (or (nreverse slices)
                          (list (list (list :slot 0 :text "" :kind 'gap))))
              :count (max 1 consumed))))))

(defun etaf-reader--visible-line-count (session &optional start)
  "Return how many lines fit on one page starting at START (or current line)."
  (let* ((metrics (etaf-reader--read session :metrics))
         (rows (max 1 (or (plist-get metrics :rows) 20)))
         (spread (max 1 (or (plist-get metrics :spread) 1)))
         (lines (etaf-reader--read session :lines))
         (top (or start (etaf-reader--read session :line))))
    (plist-get (etaf-reader--pack-columns session lines top rows spread)
               :count)))

(defun etaf-reader-percent (session)
  "Return SESSION's reading progress in percent."
  (let* ((book (etaf-reader--read session :book))
         (total (max 1 (or (plist-get book :chars) 0)))
         (chapter (etaf-reader--read session :chapter))
         (lines (etaf-reader--read session :lines))
         (line (etaf-reader--read session :line))
         (entry (nth (min (max 0 line) (max 0 (1- (length lines)))) lines))
         (offset (+ (or (plist-get chapter :start) 0)
                    (or (plist-get entry :start) 0))))
    (min 100.0 (* 100.0 (/ (float offset) total)))))

(defun etaf-reader--page-label (session)
  "Return SESSION's position label for the status line."
  (let* ((metrics (etaf-reader--read session :metrics))
         (rows (or (plist-get metrics :rows) 20))
         (spread (or (plist-get metrics :spread) 1))
         (page-size (max 1 (* rows spread)))
         (total (length (etaf-reader--read session :lines)))
         (top (etaf-reader--read session :line)))
    (if (eq (etaf-reader--read session :mode) 'page)
        (format "第 %d/%d 页"
                (1+ (/ top page-size))
                (max 1 (ceiling (/ (float total) page-size))))
      (format "第 %d/%d 行" (1+ top) total))))

(defun etaf-reader-percent-text (session)
  "Return SESSION's progress as a display string."
  (format "%.1f%%" (etaf-reader-percent session)))

(defun etaf-reader--offset-at (session line char)
  "Return chapter offset for LINE and source character index CHAR in SESSION."
  (let* ((lines (etaf-reader--read session :lines))
         (entry (nth (max 0 (min (1- (max 1 (length lines))) line)) lines)))
    (if (null entry)
        0
      (+ (or (plist-get entry :start) 0)
         (max 0 (min (or char 0) (etaf-reader--line-span entry)))))))

(defun etaf-reader--line-and-char-for-offset (session offset)
  "Return (LINE . CHAR) addressing OFFSET in SESSION's chapter."
  (let ((lines (etaf-reader--read session :lines))
        (index 0) (result nil) (previous nil))
    (while (and lines (not result))
      (let ((entry (car lines)))
        (if (>= (or (plist-get entry :end) 0) offset)
            (setq result
                  (cons index (max 0 (- offset (or (plist-get entry :start) 0)))))
          (setq previous index)
          (setq lines (cdr lines) index (1+ index)))))
    (or result (cons (or previous 0) 0))))

;;; ---------------------------------------------------------------------------
;;; Selection, annotations, notes export and bookmarks
;;; ---------------------------------------------------------------------------

(defun etaf-reader-selection (session)
  "Return SESSION's selection as (START . END), or nil."
  (let ((selection (etaf-reader--read session :selection)))
    (when (and selection
               (< (or (plist-get selection :start) 0)
                  (or (plist-get selection :end) 0)))
      (cons (plist-get selection :start) (plist-get selection :end)))))

(defun etaf-reader-set-selection (session start end)
  "Set SESSION's selection to the ordered range START..END."
  (let ((start (max 0 (min start end)))
        (end (max start end)))
    (if (= start end)
        (etaf-reader-clear-selection session)
      (etaf-reader--write session :selection (list :start start :end end)))
    (etaf-reader--read session :selection)))

(defun etaf-reader-clear-selection (session)
  "Clear SESSION's selection, cursor and toolbar."
  (etaf-batch
    (etaf-reader--write session :selection nil)
    (etaf-reader--write session :cursor nil)
    (etaf-reader--write session :toolbar nil))
  nil)

(defun etaf-reader-begin-selection (session line char)
  "Start a selection at LINE and CHAR."
  (let ((offset (etaf-reader--offset-at session line char)))
    (etaf-batch
      (etaf-reader--write session :cursor
                          (list :line line :char char :anchor offset))
      (etaf-reader--write session :selection nil))
    offset))

(defun etaf-reader-extend-selection (session line char)
  "Extend the selection started with `etaf-reader-begin-selection' to LINE/CHAR."
  (let* ((cursor (etaf-reader--read session :cursor))
         (anchor (or (plist-get cursor :anchor)
                     (etaf-reader-begin-selection session line char)))
         (offset (etaf-reader--offset-at session line char)))
    (etaf-batch
      (etaf-reader--write session :cursor
                          (list :line line :char char :anchor anchor))
      (etaf-reader--write session :selection
                          (unless (= anchor offset)
                            (list :start (min anchor offset)
                                  :end (max anchor offset)))))
    offset))

(defun etaf-reader-selection-text (session)
  "Return the selected text of SESSION, or an empty string."
  (let* ((range (etaf-reader-selection session))
         (chapter (etaf-reader--read session :chapter)))
    (if (null range)
        ""
      (let ((text (or (plist-get chapter :text) "")))
        (substring text (max 0 (car range))
                   (min (length text) (cdr range)))))))

(defun etaf-reader-selection-line (session)
  "Return the line index the selection starts on."
  (let ((range (etaf-reader-selection session)))
    (and range
         (car (etaf-reader--line-and-char-for-offset session (car range))))))

(defun etaf-reader-selection-end-line (session)
  "Return the line index the selection ends on."
  (let ((range (etaf-reader-selection session)))
    (and range
         (car (etaf-reader--line-and-char-for-offset
               session (max (car range) (1- (cdr range))))))))

(defun etaf-reader-annotations (session &optional chapter)
  "Return SESSION's annotations for CHAPTER or the current chapter."
  (if chapter
      (etaf-reader-store-annotations
       (plist-get (etaf-reader--read session :book) :id) chapter)
    (etaf-reader--read session :annotations)))

(defun etaf-reader--annotation-id (book chapter start end)
  "Return the identity of one annotation range."
  (secure-hash 'md5 (format "%s:%d:%d:%d" book chapter start end)))

(defun etaf-reader-annotate (session kind color)
  "Apply annotation KIND in COLOR to SESSION's selection."
  (let ((range (etaf-reader-selection session)))
    (if (or (null range) (>= (car range) (cdr range)))
        (progn (etaf-reader-message session "先选中一段文字") nil)
      (let* ((book (etaf-reader--read session :book))
             (chapter (etaf-reader--read session :chapter))
             (book-id (plist-get book :id))
             (index (or (plist-get chapter :index) 0))
             (text (or (plist-get chapter :text) ""))
             (start (max 0 (min (car range) (length text))))
             (end (max start (min (cdr range) (length text))))
             (id (etaf-reader--annotation-id book-id index start end))
             (now (floor (float-time)))
             (existing (seq-find (lambda (row) (equal (plist-get row :id) id))
                                 (etaf-reader--read session :annotations))))
        (if (>= start end)
            (progn (etaf-reader-message session "先选中一段文字") nil)
          (etaf-reader-store-put-annotation
           (list :id id :book book-id :chapter index :start start :end end
                 :kind kind :color color
                 :quote (substring text start end)
                 :note (or (plist-get existing :note) "")
                 :created (or (plist-get existing :created) now)
                 :updated now))
          (etaf-batch
            (etaf-reader--write session :last-color color)
            (unless (equal kind "note")
              (etaf-reader--write session :last-kind kind))
            (etaf-reader--write session :annotations
                                (etaf-reader-store-annotations book-id index))
            (etaf-reader--write session :book-notes
                                (etaf-reader-store-annotations book-id))
            (etaf-reader--write session :selection nil)
            (etaf-reader--write session :cursor nil)
            (etaf-reader--write session :toolbar nil))
          (etaf-reader-message
           session (format "已标注：%s"
                           (etaf-reader--single-line
                            (substring text start (min end (+ start 12))))))
          id)))))

(defun etaf-reader-annotation-note (session id note)
  "Attach NOTE to the annotation ID."
  (let* ((book (etaf-reader--read session :book))
         (rows (etaf-reader--read session :annotations))
         (existing (seq-find (lambda (row) (equal (plist-get row :id) id)) rows)))
    (unless existing
      (signal 'etaf-reader-error (list "标注不存在")))
    (etaf-reader-store-put-annotation
     (list :id (plist-get existing :id)
           :book (plist-get existing :book)
           :chapter (plist-get existing :chapter)
           :start (plist-get existing :start)
           :end (plist-get existing :end)
           :kind (plist-get existing :kind)
           :color (plist-get existing :color)
           :quote (plist-get existing :quote)
           :note (or note "")
           :created (plist-get existing :created)
           :updated (floor (float-time))))
    (etaf-batch
      (etaf-reader--write session :annotations
                          (etaf-reader-store-annotations
                           (plist-get book :id)
                           (plist-get existing :chapter)))
      (etaf-reader--write session :book-notes
                          (etaf-reader-store-annotations (plist-get book :id))))
    (etaf-reader-message session "想法已保存")
    (plist-get existing :id)))

(defun etaf-reader-annotation-delete (session id)
  "Delete the annotation ID."
  (let ((book (etaf-reader--read session :book)))
    (etaf-reader-store-delete-annotation id)
    (etaf-batch
      (etaf-reader--write session :annotations
                          (etaf-reader-store-annotations
                           (plist-get book :id)
                           (or (plist-get (etaf-reader--read session :chapter)
                                          :index)
                               0)))
      (etaf-reader--write session :book-notes
                          (etaf-reader-store-annotations (plist-get book :id)))
      (etaf-reader--write session :toolbar nil))
    (etaf-reader-message session "已删除标注")
    nil))

(defun etaf-reader--export-book-notes (session book file)
  "Write BOOK's annotations to FILE as Markdown and report in SESSION."
  (unless book
    (signal 'etaf-reader-error '("请先选择一本书")))
  (let* ((book-id (plist-get book :id))
         (rows (etaf-reader-store-annotations book-id))
         (chapters (if (equal book-id
                              (plist-get (etaf-reader--read session :book) :id))
                       (etaf-reader--read session :chapters)
                     (etaf-reader-store-chapters book-id)))
         (title (etaf-reader--book-title book)))
    (with-temp-buffer
      (insert (format "# %s\n\n" title))
      (insert (format "作者：%s\n\n" (etaf-reader--book-author book)))
      (dolist (row rows)
        (let* ((index (or (plist-get row :chapter) 0))
               (chapter (seq-find (lambda (entry)
                                    (= (or (plist-get entry :idx) -1) index))
                                  chapters)))
          (insert (format "## 第 %d 章 %s\n\n" (1+ index)
                          (or (plist-get chapter :title) "")))
          (insert (format "> %s\n\n" (or (plist-get row :quote) "")))
          (unless (string-empty-p (or (plist-get row :note) ""))
            (insert (format "%s\n\n" (plist-get row :note))))
          (insert (format "`%s`\n\n" (or (plist-get row :kind) "")))))
      (write-region (point-min) (point-max) file nil 'silent))
    (etaf-reader-message session (format "笔记已导出：%s" file))
    file))

(defun etaf-reader-export-notes (session file)
  "Write SESSION's annotations of the current book to FILE as Markdown."
  (etaf-reader--export-book-notes session (etaf-reader--read session :book) file))

(provide 'etaf-reader-model-layout)
;;; etaf-reader-model-layout.el ends here
