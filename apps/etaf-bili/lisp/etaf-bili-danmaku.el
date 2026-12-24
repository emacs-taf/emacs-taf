;;; etaf-bili-danmaku.el --- Native libass danmaku compiler -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Collision-free ASS subtitle compiler for Bilibili danmaku entries.
;; Schedules scrolling, top-fixed, and bottom-fixed comments into non-overlapping
;; lanes for native libmpv/libass overlay rendering.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defun etaf-bili--danmaku-ass-font ()
  "Return a crisp platform sans-serif CJK font for ASS danmaku rendering."
  (pcase system-type
    ('darwin "PingFang SC")
    ('windows-nt "Microsoft YaHei")
    (_ "Noto Sans CJK SC")))

(defun etaf-bili--danmaku-ass-time (seconds)
  "Format SECONDS as an ASS timestamp `H:MM:SS.cc'."
  (let* ((cs (max 0 (round (* (float seconds) 100.0))))
         (h (/ cs 360000))
         (m (/ (% cs 360000) 6000))
         (s (/ (% cs 6000) 100))
         (c (% cs 100)))
    (format "%d:%02d:%02d.%02d" h m s c)))

(defun etaf-bili--danmaku-ass-escape (text)
  "Escape TEXT safely for an ASS Dialogue payload."
  (let* ((clean (replace-regexp-in-string "[\000-\037\177]+" " " (or text "")))
         (clean (replace-regexp-in-string "[ \t]+" " " (string-trim clean)))
         (clean (replace-regexp-in-string "\\\\" "\\\\\\\\" clean))
         (clean (replace-regexp-in-string "{" "\\\\{" clean))
         (clean (replace-regexp-in-string "}" "\\\\}" clean)))
    clean))

(defun etaf-bili--danmaku-ass-color (hex)
  "Convert `#RRGGBB' HEX or 24-bit integer to ASS `&HBBGGRR&', or nil."
  (let ((s (cond ((stringp hex) hex)
                 ((integerp hex) (format "#%06X" (logand hex #xffffff)))
                 (t nil))))
    (when (and (stringp s)
               (string-match
                "\\`#\\([0-9A-Fa-f]\\{2\\}\\)\\([0-9A-Fa-f]\\{2\\}\\)\\([0-9A-Fa-f]\\{2\\}\\)\\'"
                s))
      (let ((rr (upcase (match-string 1 s)))
            (gg (upcase (match-string 2 s)))
            (bb (upcase (match-string 3 s))))
        (unless (and (string= rr "FF") (string= gg "FF") (string= bb "FF"))
          (format "\\c&H%s%s%s&" bb gg rr))))))

(defun etaf-bili--danmaku-ass-config (opts)
  "Normalize danmaku compiler OPTS into a layout/scheduling configuration plist."
  (let* ((area (or (plist-get opts :area) 'half))
         (opacity (max 10 (min 100 (or (plist-get opts :opacity) 80))))
         (size-key (or (plist-get opts :font-size) 'medium))
         (density (or (plist-get opts :density) 'medium))
         (font-px (pcase size-key ('small 36) ('large 54) (_ 44)))
         (lane-h (round (* font-px 1.26)))
         (usable-h (pcase area ('quarter 290) ('full 920) (_ 520)))
         (max-lanes (max 2 (floor usable-h lane-h)))
         (scroll-lanes (pcase density
                         ('low (max 2 (floor (* max-lanes 0.55))))
                         ('high max-lanes)
                         (_ (max 3 (floor (* max-lanes 0.85))))))
         (fixed-lanes (max 2 (min 5 (floor max-lanes 2))))
         (gap-px (pcase density ('low 150.0) ('high 28.0) (_ 76.0)))
         (alpha-num (round (* 255.0 (- 1.0 (/ (float opacity) 100.0))))))
    (list :show-scroll (if (plist-member opts :show-scroll)
                           (plist-get opts :show-scroll) t)
          :show-top (if (plist-member opts :show-top)
                        (plist-get opts :show-top) t)
          :show-bottom (if (plist-member opts :show-bottom)
                           (plist-get opts :show-bottom) nil)
          :font-px font-px :lane-h lane-h :top-pad 18
          :res-x 1920.0 :scroll-dur 9.5 :fixed-dur 4.5 :gap-px gap-px
          :scroll-lanes scroll-lanes :fixed-lanes fixed-lanes
          :alpha (format "%02X" alpha-num)
          :outline-alpha (format "%02X" (min 255 (+ 28 alpha-num)))
          :scroll-state (make-vector scroll-lanes nil)
          :top-ends (make-vector fixed-lanes -1.0)
          :bot-ends (make-vector fixed-lanes -1.0))))

(defun etaf-bili--danmaku-scroll-fits-p (prev t0 v res-x gap-px)
  "Return non-nil when a new scroll item fits behind PREV at T0."
  (or (null prev)
      (let ((p-start (nth 0 prev))
            (p-end (nth 1 prev))
            (p-w (nth 2 prev))
            (p-v (nth 3 prev)))
        (and (>= t0 (+ p-start (/ (+ p-w gap-px) p-v)))
             (>= (+ t0 (/ (- res-x gap-px) v)) p-end)))))

(defun etaf-bili--danmaku-schedule-scroll (cfg t0 raw-text text color-tag)
  "Try scheduling one scrolling danmaku line under CFG; return Dialogue or nil."
  (let* ((font-px (plist-get cfg :font-px))
         (res-x (plist-get cfg :res-x))
         (scroll-dur (plist-get cfg :scroll-dur))
         (gap-px (plist-get cfg :gap-px))
         (scroll-lanes (plist-get cfg :scroll-lanes))
         (fixed-lanes (plist-get cfg :fixed-lanes))
         (scroll-state (plist-get cfg :scroll-state))
         (top-ends (plist-get cfg :top-ends))
         (w (float (max font-px (round (* (string-width raw-text) font-px 0.54)))))
         (v (/ (+ res-x w) scroll-dur))
         (t1 (+ t0 scroll-dur))
         (chosen nil)
         (i 0))
    (while (and (< i scroll-lanes) (null chosen))
      (let ((top-busy (and (< i fixed-lanes) (> (aref top-ends i) t0))))
        (if (and (not top-busy)
                 (etaf-bili--danmaku-scroll-fits-p
                  (aref scroll-state i) t0 v res-x gap-px))
            (setq chosen i)
          (setq i (1+ i)))))
    (when chosen
      (aset scroll-state chosen (list t0 t1 w v))
      (let ((y (+ (plist-get cfg :top-pad) (* chosen (plist-get cfg :lane-h)))))
        (format "Dialogue: 0,%s,%s,Scroll,,0,0,0,,{\\move(%d,%d,%d,%d)%s}%s"
                (etaf-bili--danmaku-ass-time t0)
                (etaf-bili--danmaku-ass-time t1)
                (round res-x) y (- (round w)) y color-tag text)))))

(defun etaf-bili--danmaku-schedule-top (cfg t0 text color-tag)
  "Try scheduling one top-fixed danmaku line under CFG; return Dialogue or nil."
  (let ((fixed-lanes (plist-get cfg :fixed-lanes))
        (scroll-lanes (plist-get cfg :scroll-lanes))
        (scroll-state (plist-get cfg :scroll-state))
        (top-ends (plist-get cfg :top-ends))
        (chosen nil)
        (fallback nil)
        (i 0))
    (while (and (< i fixed-lanes) (null chosen))
      (when (<= (aref top-ends i) t0)
        (unless fallback (setq fallback i))
        (let ((sp (and (< i scroll-lanes) (aref scroll-state i))))
          (when (or (null sp) (<= (nth 1 sp) t0))
            (setq chosen i))))
      (setq i (1+ i)))
    (unless chosen (setq chosen fallback))
    (when chosen
      (let ((t1 (+ t0 (plist-get cfg :fixed-dur)))
            (y (+ (plist-get cfg :top-pad) (* chosen (plist-get cfg :lane-h)))))
        (aset top-ends chosen t1)
        (format "Dialogue: 1,%s,%s,Top,,0,0,0,,{\\an8\\pos(960,%d)%s}%s"
                (etaf-bili--danmaku-ass-time t0)
                (etaf-bili--danmaku-ass-time t1)
                y color-tag text)))))

(defun etaf-bili--danmaku-schedule-bottom (cfg t0 text color-tag)
  "Try scheduling one bottom-fixed danmaku line under CFG; return Dialogue."
  (let ((fixed-lanes (plist-get cfg :fixed-lanes))
        (bot-ends (plist-get cfg :bot-ends))
        (chosen nil)
        (i 0))
    (while (and (< i fixed-lanes) (null chosen))
      (if (<= (aref bot-ends i) t0)
          (setq chosen i)
        (setq i (1+ i))))
    (when chosen
      (let ((t1 (+ t0 (plist-get cfg :fixed-dur)))
            (y (- 1030 (* chosen (plist-get cfg :lane-h)))))
        (aset bot-ends chosen t1)
        (format "Dialogue: 1,%s,%s,Bottom,,0,0,0,,{\\an2\\pos(960,%d)%s}%s"
                (etaf-bili--danmaku-ass-time t0)
                (etaf-bili--danmaku-ass-time t1)
                y color-tag text)))))

(defun etaf-bili--danmaku-ass-document (cfg events)
  "Render the complete ASS script string for CFG and reversed EVENTS."
  (let ((font (etaf-bili--danmaku-ass-font))
        (font-px (plist-get cfg :font-px))
        (alpha (plist-get cfg :alpha))
        (outline-alpha (plist-get cfg :outline-alpha)))
    (concat
     "[Script Info]\n"
     "ScriptType: v4.00+\n"
     "PlayResX: 1920\n"
     "PlayResY: 1080\n"
     "WrapStyle: 2\n"
     "ScaledBorderAndShadow: yes\n\n"
     "[V4+ Styles]\n"
     "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour,"
     " OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut,"
     " ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow,"
     " Alignment, MarginL, MarginR, MarginV, Encoding\n"
     (format "Style: Scroll,%s,%d,&H%sFFFFFF,&H%sFFFFFF,&H%s000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.2,0.8,7,0,0,0,1\n"
             font font-px alpha alpha outline-alpha)
     (format "Style: Top,%s,%d,&H%sFFFFFF,&H%sFFFFFF,&H%s000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.2,0.8,8,0,0,0,1\n"
             font font-px alpha alpha outline-alpha)
     (format "Style: Bottom,%s,%d,&H%sFFFFFF,&H%sFFFFFF,&H%s000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.2,0.8,2,0,0,0,1\n\n"
             font font-px alpha alpha outline-alpha)
     "[Events]\n"
     "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
     (mapconcat #'identity (nreverse events) "\n")
     (when events "\n"))))

(defun etaf-bili--danmaku-compile-ass (entries &optional opts)
  "Compile sorted Bilibili danmaku ENTRIES into an ASS script string.
OPTS is a plist supporting `:area' (`quarter', `half' or `full'),
`:opacity' (10..100, default 80), `:font-size' (`small', `medium' or
`large'), `:density' (`low', `medium' or `high'), `:show-scroll',
`:show-top' and `:show-bottom'.  Uses collision-free lane scheduling so
scrolling and fixed danmaku never overlap."
  (let ((cfg (etaf-bili--danmaku-ass-config opts))
        (events nil))
    (dolist (item entries)
      (let* ((mode (or (plist-get item :mode) 1))
             (t0 (float (max 0.0 (or (plist-get item :time) 0.0))))
             (raw-text (or (plist-get item :text) ""))
             (text (etaf-bili--danmaku-ass-escape raw-text)))
        (unless (string-empty-p text)
          (let* ((color-tag (or (etaf-bili--danmaku-ass-color
                                 (plist-get item :color))
                                ""))
                 (line
                  (cond
                   ((and (plist-get cfg :show-scroll) (memq mode '(1 2 3 6)))
                    (etaf-bili--danmaku-schedule-scroll
                     cfg t0 raw-text text color-tag))
                   ((and (plist-get cfg :show-top) (= mode 5))
                    (etaf-bili--danmaku-schedule-top cfg t0 text color-tag))
                   ((and (plist-get cfg :show-bottom) (= mode 4))
                    (etaf-bili--danmaku-schedule-bottom cfg t0 text color-tag)))))
            (when line (push line events))))))
    (etaf-bili--danmaku-ass-document cfg events)))

(defun etaf-bili--danmaku-write-ass (entries path &optional opts)
  "Write compiled ASS danmaku for ENTRIES with OPTS to PATH.
Return PATH on success, or nil when ENTRIES is empty."
  (when (and entries (stringp path))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file path
        (insert (etaf-bili--danmaku-compile-ass entries opts))))
    path))

;;; O(log N) Sorted Vector Danmaku Lookup

(defvar etaf-bili--danmaku-vec-memo nil
  "Memoized `(ENTRIES . SORTED-VECTOR)' pair for `O(log N)' danmaku lookup.")

(defun etaf-bili--danmaku-sorted-vec (entries)
  "Return a vector of danmaku ENTRIES sorted ascending by `:time', memoized."
  (cond
   ((vectorp entries) entries)
   ((eq entries (car etaf-bili--danmaku-vec-memo))
    (cdr etaf-bili--danmaku-vec-memo))
   (t
    (let ((sorted-p t)
          (prev -1.0)
          (tail entries))
      (while (and sorted-p tail)
        (let ((tm (float (or (plist-get (car tail) :time) 0.0))))
          (if (< tm prev)
              (setq sorted-p nil)
            (setq prev tm tail (cdr tail)))))
      (let ((vec (vconcat (if sorted-p
                              entries
                            (sort (copy-sequence entries)
                                  (lambda (a b)
                                    (< (or (plist-get a :time) 0.0)
                                       (or (plist-get b :time) 0.0))))))))
        (setq etaf-bili--danmaku-vec-memo (cons entries vec))
        vec)))))

(defun etaf-bili--danmaku-lower-bound (vec from)
  "Return lowest index in sorted danmaku VEC with `:time' >= FROM (`O(log N)')."
  (let ((lo 0)
        (hi (length vec)))
    (while (< lo hi)
      (let* ((mid (/ (+ lo hi) 2))
             (tm (or (plist-get (aref vec mid) :time) 0.0)))
        (if (< tm from)
            (setq lo (1+ mid))
          (setq hi mid))))
    lo))

(defun etaf-bili--danmaku-slice (entries from limit)
  "Return up to LIMIT danmaku items starting at FROM via `O(log N)' search."
  (when entries
    (let* ((vec (etaf-bili--danmaku-sorted-vec entries))
           (len (length vec)))
      (when (> len 0)
        (let* ((idx (etaf-bili--danmaku-lower-bound vec from))
               (start (if (< idx len) idx 0))
               (end (min len (+ start (max 0 limit))))
               (res nil))
          (while (< start end)
            (push (aref vec start) res)
            (setq start (1+ start)))
          (nreverse res))))))

(defun etaf-bili-danmaku-window (entries seconds &optional span limit)
  "Return up to LIMIT danmaku entries within [SECONDS - SPAN, SECONDS]."
  (when (and entries (numberp seconds))
    (let* ((from (max 0.0 (- seconds (or span 4.5))))
           (to (+ seconds 0.4))
           (cap (max 0 (or limit 3)))
           (vec (etaf-bili--danmaku-sorted-vec entries))
           (len (length vec))
           (idx (etaf-bili--danmaku-lower-bound vec from))
           (res nil)
           (count 0))
      (while (and (< idx len) (< count cap)
                  (<= (or (plist-get (aref vec idx) :time) 0.0) to))
        (push (aref vec idx) res)
        (setq idx (1+ idx) count (1+ count)))
      (nreverse res))))

(provide 'etaf-bili-danmaku)
;;; etaf-bili-danmaku.el ends here
