;;; etaf-text-metrics-unicode.el --- CJK, kinsoku, and grapheme predicates -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Canonical predicates for CJK character detection, full-width CJK
;; punctuation, kinsoku line-breaking boundaries, Unicode grapheme
;; cluster boundaries, and zero-width attaching characters.

;;; Code:

(defsubst etaf-text-metrics-cjk-char-p (char)
  "Return non-nil when CHAR is in canonical CJK or fullwidth ranges.
Covers Hangul Jamo, CJK radicals/symbols/kana/bopomofo/compatibility,
CJK unified ideographs (BMP and SIP/TIP extensions), Hangul syllables,
and halfwidth/fullwidth forms."
  (declare (pure t) (side-effect-free t) (important-return-value t))
  (and (integerp char)
       (>= char #x1100)
       (or (<= char #x11FF)
           (and (>= char #x2E80) (<= char #x33FF))
           (and (>= char #x3400) (<= char #x4DBF))
           (and (>= char #x4E00) (<= char #x9FFF))
           (and (>= char #xA960) (<= char #xA97F))
           (and (>= char #xAC00) (<= char #xD7FF))
           (and (>= char #xF900) (<= char #xFAFF))
           (and (>= char #xFE10) (<= char #xFE1F))
           (and (>= char #xFE30) (<= char #xFE6F))
           (and (>= char #xFF00) (<= char #xFFEF))
           (and (>= char #x20000) (<= char #x3FFFF)))))

(defsubst etaf-text-metrics-cjk-fullwidth-punct-p (char)
  "Return non-nil when CHAR is a full-width CJK punctuation character.
Excludes full-width Latin letters and digits (U+FF10..FF19,
U+FF21..FF3A, U+FF41..FF5A) and U+3000 ideographic space."
  (declare (pure t) (side-effect-free t) (important-return-value t))
  (and (integerp char)
       (not (or (and (>= char #xFF10) (<= char #xFF19))
                (and (>= char #xFF21) (<= char #xFF3A))
                (and (>= char #xFF41) (<= char #xFF5A))))
       (or (and (>= char #x3001) (<= char #x303F))
           (and (>= char #xFE10) (<= char #xFE1F))
           (and (>= char #xFE30) (<= char #xFE6F))
           (and (>= char #xFF01) (<= char #xFF60)))))

(defconst etaf-text-metrics--kinsoku-no-start-chars
  (concat "!%),.:;?]}¢°’”‰′″℃"
          "、。〉》」』】〕〗〙〛〜〞ゝゞ・ヽヾ"
          "！％），．：；？］｝～｡｣､･…‥ー—"
          "»›·")
  "Prohibited line-start kinsoku punctuation covering Ebox and EKP.")

(defconst etaf-text-metrics--kinsoku-no-start-table
  (let ((table (make-char-table 'etaf-text-metrics-kinsoku nil)))
    (dolist (ch (string-to-list etaf-text-metrics--kinsoku-no-start-chars))
      (aset table ch t))
    (dolist (range '((#x3001 . #x303F)
                     (#xFE10 . #xFE1F)
                     (#xFE30 . #xFE6F)
                     (#xFF01 . #xFF60)))
      (let ((ch (car range))
            (limit (cdr range)))
        (while (<= ch limit)
          (when (and (etaf-text-metrics-cjk-fullwidth-punct-p ch)
                     (memq (get-char-code-property ch 'general-category)
                           '(Pe Pf Po Pd)))
            (aset table ch t))
          (setq ch (1+ ch)))))
    table)
  "O(1) lookup table for prohibited line-start kinsoku characters.")

(defconst etaf-text-metrics--kinsoku-no-end-extra
  '(?$ ?£ ?¥ #xFF04 #xFFE1 #xFFE5)
  "Currency prefix symbols prohibited at line end.")

(defun etaf-text-metrics-kinsoku-no-start-p (char)
  "Return non-nil when CHAR must not begin a wrapped line."
  (declare (important-return-value t))
  (and (characterp char)
       (aref etaf-text-metrics--kinsoku-no-start-table char)))

(defun etaf-text-metrics-kinsoku-no-end-p (char)
  "Return non-nil when CHAR must not end a wrapped line.
Matches Unicode opening/initial punctuation (`Ps'/`Pi') plus currency
prefixes such as `$', `£', and `¥'."
  (declare (important-return-value t))
  (and (characterp char)
       (or (memq (get-char-code-property char 'general-category) '(Ps Pi))
           (memq char etaf-text-metrics--kinsoku-no-end-extra))))

(defsubst etaf-text-metrics-extension-char-p (char)
  "Return non-nil when CHAR extends the preceding grapheme cluster."
  (declare (pure t) (side-effect-free t) (important-return-value t))
  (and (integerp char)
       (>= char #x300)
       (or (<= char #x36F)
           (and (>= char #x1AB0) (<= char #x1AFF))
           (and (>= char #x1DC0) (<= char #x1DFF))
           (and (>= char #x20D0) (<= char #x20FF))
           (and (>= char #xFE00) (<= char #xFE0F))
           (and (>= char #xFE20) (<= char #xFE2F))
           (and (>= char #x1F3FB) (<= char #x1F3FF))
           (and (>= char #xE0100) (<= char #xE01EF))
           (eq char #x200D))))

(defsubst etaf-text-metrics-regional-indicator-p (char)
  "Return non-nil when CHAR is a Unicode regional indicator symbol."
  (declare (pure t) (side-effect-free t) (important-return-value t))
  (and (integerp char)
       (>= char #x1F1E6)
       (<= char #x1F1FF)))

(defun etaf-text-metrics-cluster-end (string start end)
  "Return the exclusive end index of the grapheme cluster at START.
Scans STRING from START up to END."
  (declare (pure t) (side-effect-free t) (important-return-value t))
  (if (>= start end)
      end
    (let ((next (1+ start)))
      (if (and (< (aref string start) 128)
               (or (>= next end) (< (aref string next) 128)))
          next
        (when (and (< next end)
                   (etaf-text-metrics-regional-indicator-p (aref string start))
                   (etaf-text-metrics-regional-indicator-p (aref string next)))
          (setq next (1+ next)))
        (while (and (< next end)
                    (or (etaf-text-metrics-extension-char-p (aref string next))
                        (eq (aref string (1- next)) #x200D)))
          (setq next (1+ next)))
        next))))

(defun etaf-text-metrics-zero-width-attaching-p (char)
  "Return non-nil when zero-width CHAR attaches to the preceding glyph.
Combining marks (`Mn'/`Mc'/`Me'), ZWJ/ZWNJ, CGJ, word joiner, BOM, and
variation selectors return non-nil; zero-width space (U+200B) returns nil."
  (declare (important-return-value t))
  (and (characterp char)
       (or (memq (get-char-code-property char 'general-category) '(Mn Mc Me))
           (memq char '(#x200C #x200D #x034F #x2060 #xFEFF))
           (and (>= char #xFE00) (<= char #xFE0F))
           (and (>= char #xE0100) (<= char #xE01EF)))))

(provide 'etaf-text-metrics-unicode)
;;; etaf-text-metrics-unicode.el ends here
