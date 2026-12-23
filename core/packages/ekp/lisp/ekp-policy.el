;;; ekp-policy.el --- Break policies, token classifiers, and kinsoku -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Character and box classification, kinsoku line-breaking boundaries,
;; bounded automatic token classifiers, and width-tiered break-policy
;; analysis for EKP.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'etaf-text-metrics)
(require 'ekp-params)

(cl-defstruct (ekp--policy-interval (:constructor ekp--policy-interval-create))
  "Resolved private policy interval before DP compilation."
  start end break-policy category)

(defvar ekp--policy-analysis-cache nil
  "Cache: base paragraph policy identity → width-tiered policy analysis.")

(defvar ekp--policy-analysis-sensitive-p nil
  "Non-nil when the most recent policy analysis depends on measure.")

;;;; Character, Box, and Glue Classification

(defvar ekp--str-type-table (make-char-table 'ekp-str-type)
  "Per-character memo for `ekp--str-type' (a pure classification).")

(defun ekp--str-type (str)
  "Classify single-character string STR.
Returns one of `space', `latin', `cjk', `cjk-open', `cjk-close'.
`cjk-open' must not end a line; `cjk-close' must not start one
\(kinsoku) — enforced via `ekp-para-breaks-allowed'."
  (let ((c (aref str 0)))
    (or (aref ekp--str-type-table c)
        (aset ekp--str-type-table c (ekp--str-type-1 str)))))

(defun ekp--str-type-1 (str)
  "Uncached `ekp--str-type' computation for STR."
  (let ((char (aref str 0)))
    (cond
     ((or (string-blank-p str) (= (string-width str) 0)) 'space)
     ((or (string= "“" str) (string= "”" str)) 'cjk)
     ((= (string-width str) 1) 'latin)
     ((etaf-text-metrics-kinsoku-no-end-p char) 'cjk-open)
     ((etaf-text-metrics-cjk-fullwidth-punct-p char) 'cjk-close)
     (t 'cjk))))

(defun ekp--box-edge-char (box from-end)
  "Return the first (or last, if FROM-END) visible char of BOX as a string.
Skips zero-width characters; falls back to the edge char."
  (let* ((len (length box))
         (idx (if from-end (1- len) 0))
         (step (if from-end -1 1)))
    (while (and (>= idx 0) (< idx len)
                (= (char-width (aref box idx)) 0))
      (setq idx (+ idx step)))
    (if (and (>= idx 0) (< idx len))
        (substring box idx (1+ idx))
      (substring box (if from-end (1- len) 0)
                 (if from-end len 1)))))

(defun ekp--box-space-p (box)
  "Return non-nil if BOX is a whitespace-only box."
  (and box (not (string-empty-p box))
       (or (string-blank-p box) (= (string-width box) 0))))

(defun ekp--space-box-type-p (box-type)
  "Return non-nil if BOX-TYPE describes a whitespace box."
  (and box-type (eq (car box-type) 'space)))

(defun ekp--box-type (box)
  "Return (START-TYPE . END-TYPE) for BOX, or nil for empty boxes."
  (unless (or (null box) (string-empty-p box))
    (if (or (string-blank-p box) (= (string-width box) 0))
        '(space . space)
      (cons (ekp--str-type (ekp--box-edge-char box nil))
            (ekp--str-type (ekp--box-edge-char box t))))))

(defun ekp--glue-type (prev-box-type curr-box-type)
  "Return the glue type between PREV-BOX-TYPE and CURR-BOX-TYPE.
It is `lws', `mws', `cws' or `nws'.  Lws means whitespace between
latin words; cws between cjk chars; mws between cjk and latin; nws
means no whitespace.  Space boxes (preserved whitespace) need no
additional glue."
  (let ((before (cdr prev-box-type))
        (after (car curr-box-type)))
    (if before
        (cond
         ((or (eq before 'space) (eq after 'space)) 'nws)
         ((eq before 'cjk-open) 'nws)
         ((eq after 'cjk-close) 'nws)
         ((and (eq before 'latin) (eq after 'latin)) 'lws)
         ((and (eq before 'cjk) (eq after 'cjk)) 'cws)
         ((or (and (eq before 'cjk) (eq after 'latin))
              (and (eq before 'latin) (eq after 'cjk)))
          'mws)
         ((or (eq before 'cjk-close) (eq after 'cjk-open)) 'cws))
      'nws)))

;;;; Kinsoku & No-Break Joiners

(defconst ekp--no-break-joiner-chars '(#x00A0 #x202F #x2007 #x2060 #xFEFF)
  "Characters that forbid a break between their neighbors.
NO-BREAK SPACE, NARROW NO-BREAK SPACE, FIGURE SPACE, WORD JOINER and
the deprecated ZWNBSP.")

(defconst ekp--ja-no-line-start-extra
  (concat "ぁぃぅぇぉっゃゅょゎゕゖァィゥェォッャュョヮヵヶ"
          "ㇰㇱㇲㇳㇴㇵㇶㇷㇸㇹㇺㇻㇼㇽㇾㇿ"
          "ーゝゞヽヾ々〻")
  "Immutable Japanese letters that must not start a line.")

(defun ekp--char-in-string-p (char string)
  "Return non-nil when CHAR occurs in STRING."
  (and (stringp string) (memq char (append string nil))))

(defun ekp--box-all-pred-p (box pred)
  "Return non-nil when BOX is non-empty and every char satisfies PRED."
  (let ((len (length box)) (i 0) (all t))
    (when (> len 0)
      (while (and all (< i len))
        (unless (funcall pred (aref box i))
          (setq all nil))
        (setq i (1+ i)))
      all)))

(defun ekp--box-no-line-start-p (box box-type)
  "Return non-nil if BOX must not appear at the start of a line.
BOX-TYPE is BOX's (start . end) type pair from `ekp--box-type'."
  (and (not (eq ekp-kinsoku-profile 'off))
       (or (eq (car box-type) 'cjk-close)
           (ekp--box-all-pred-p box #'etaf-text-metrics-kinsoku-no-start-p)
           (and (> (length box) 0)
                (eq ekp-kinsoku-profile 'ja)
                (ekp--char-in-string-p
                 (aref box 0) ekp--ja-no-line-start-extra))
           (and (> (length box) 0)
                (eq ekp-kinsoku-profile 'custom)
                (ekp--char-in-string-p
                 (aref box 0) ekp-cjk-no-line-start-extra)))))

(defun ekp--box-no-line-end-p (box box-type)
  "Return non-nil if BOX must not appear at the end of a line.
BOX-TYPE is BOX's (start . end) type pair from `ekp--box-type'."
  (and (not (eq ekp-kinsoku-profile 'off))
       (or (eq (cdr box-type) 'cjk-open)
           (ekp--box-all-pred-p box #'etaf-text-metrics-kinsoku-no-end-p)
           (and (> (length box) 0)
                (eq ekp-kinsoku-profile 'custom)
                (ekp--char-in-string-p
                 (aref box (1- (length box)))
                 ekp-cjk-no-line-end-extra)))))

;;;; Automatic Token Classifiers & Policy Analysis

(defun ekp--latin-like-token-p (token)
  "Return non-nil when TOKEN is a bounded non-whitespace Latin-like token."
  (and (> (length token) 0)
       (not (string-match-p "\\s-" token))
       (seq-every-p (lambda (char) (<= (char-width char) 1)) token)))

(defun ekp--number-unit-token-p (token)
  "Return non-nil when TOKEN is compact number plus configured unit."
  (and (> (length token) 1)
       (<= ?0 (aref token 0) ?9)
       (seq-some
        (lambda (unit)
          (and (string-suffix-p unit token)
               (string-match-p
                "\\`[0-9]+\\(?:[.,][0-9]+\\)?\\'"
                (substring token 0 (- (length token) (length unit))))))
        ekp-number-unit-suffixes)))

(defun ekp--identifier-char-p (char)
  "Return non-nil when CHAR is a bounded identifier constituent."
  (or (and (<= ?A char) (<= char ?Z))
      (and (<= ?a char) (<= char ?z))
      (and (<= ?0 char) (<= char ?9))))

(defun ekp--identifier-start-char-p (char)
  "Return non-nil when CHAR may start an automatic identifier token."
  (or (and (<= ?A char) (<= char ?Z))
      (and (<= ?a char) (<= char ?z))))

(defun ekp--identifier-separator-end (token index)
  "Return separator end index in TOKEN at INDEX, or nil."
  (pcase (aref token index)
    ((or ?_ ?.) (1+ index))
    (?: (and (< (1+ index) (length token))
             (= (aref token (1+ index)) ?:) (+ index 2)))
    (?- (and (< (1+ index) (length token))
             (= (aref token (1+ index)) ?>) (+ index 2)))))

(defun ekp--identifier-break-indexes (token)
  "Return legal identifier break indexes for TOKEN, or nil if invalid."
  (let ((i 0) breaks valid)
    (when (and (> (length token) 1)
               (ekp--identifier-start-char-p (aref token 0))
               (ekp--identifier-char-p (aref token (1- (length token)))))
      (setq valid t)
      (while (and valid (< i (length token)))
        (let ((char (aref token i)))
          (cond
           ((ekp--identifier-char-p char)
            (when (and (> i 0)
                       (let ((prev (aref token (1- i))))
                         (or (and (<= ?a prev ?z) (<= ?A char ?Z))
                             (and (or (<= ?A prev ?Z) (<= ?a prev ?z))
                                  (<= ?0 char ?9)))))
              (push i breaks))
            (setq i (1+ i)))
           ((let ((end (ekp--identifier-separator-end token i)))
              (if (and end (> i 0) (< end (length token))
                       (ekp--identifier-char-p (aref token (1- i)))
                       (ekp--identifier-char-p (aref token end)))
                  (setq breaks (cons end breaks) i end)
                (setq valid nil)))))))
      (and valid breaks (nreverse breaks)))))

(defun ekp--identifier-token-p (token)
  "Return non-nil when TOKEN matches the bounded identifier grammar."
  (not (null (ekp--identifier-break-indexes token))))

(defun ekp--classify-token (token)
  "Return TOKEN's automatic category, or nil."
  (when (ekp--latin-like-token-p token)
    (cond
     ((or (string-prefix-p "www." token)
          (string-match-p "\\`[[:alpha:]][[:alnum:].+-]*://" token))
      'url)
     ((or (string-match-p ".+/.+" token)
          (string-match-p ".+\\\\.+" token)) 'path)
     ((ekp--number-unit-token-p token) 'number-unit)
     ((ekp--identifier-token-p token) 'identifier))))

(defun ekp--token-policy (category)
  "Return configured policy for token CATEGORY."
  (or (cdr (assq category ekp-token-break-policies)) 'normal))

(defun ekp--ordinary-overlong-token-p (string line-pixel)
  "Return non-nil if STRING has an ordinary token over LINE-PIXEL."
  (let ((pos 0) found)
    (while (and (not found) (string-match "\\S-+" string pos))
      (let* ((start (match-beginning 0))
             (end (match-end 0))
             (token (match-string 0 string)))
        (setq found
              (and (ekp--latin-like-token-p token)
                   (not (text-property-not-all
                         start end 'ekp-no-break nil string))
                   (> (ekp--measured-width (substring string start end))
                      line-pixel))))
      (setq pos (match-end 0)))
    found))

(defun ekp--natural-overlong-token-p (string line-pixel)
  "Return non-nil when STRING should bypass KP at LINE-PIXEL."
  (and (eq ekp-overlong-token-policy 'natural)
       (ekp--ordinary-overlong-token-p string line-pixel)))

(defun ekp--put-analysis-policy (string start end policy provenance)
  "Attach POLICY with PROVENANCE to STRING from START to END."
  (put-text-property start end 'ekp--break-policy policy string)
  (put-text-property start end 'ekp--policy-provenance provenance string)
  (pcase policy
    ('no-hyphen (put-text-property start end 'ekp--no-hyphen t string))
    ('no-break (put-text-property start end 'ekp--automatic-no-break t string))))

(defun ekp--clear-automatic-policy-properties (string start end)
  "Clear automatic private policy markers in STRING from START to END."
  (remove-text-properties
   start end
   '(ekp--break-policy nil ekp--hyphenation nil ekp--literal-spacing nil
     ekp--policy-provenance nil ekp--automatic-no-break nil
     ekp--resolved-policy nil ekp--no-hyphen nil ekp--token-category nil
     ekp--downgraded-no-break nil)
   string))

(defun ekp--break-policy-rank (policy)
  "Return restrictiveness rank for POLICY."
  (pcase policy
    ('no-break 3)
    ('no-hyphen 2)
    ('normal 1)
    (_ 0)))

(defun ekp--stricter-break-policy (left right)
  "Return the stricter automatic policy from LEFT and RIGHT."
  (if (> (ekp--break-policy-rank right)
         (ekp--break-policy-rank left))
      right
    left))

(defun ekp--token-width-if-needed (string start end token policy)
  "Return TOKEN width in STRING from START to END when needed."
  (when (and ekp--policy-measure
             (ekp--latin-like-token-p token)
             (not (text-property-not-all start end 'ekp-no-break nil string))
             (or (eq ekp-overlong-token-policy 'overflow)
                 (eq policy 'no-break)))
    (ekp--measured-width (substring string start end))))

(defun ekp--token-policy-specs (string)
  "Return automatic policy specs for STRING from a single token scan."
  (let ((pos 0) specs no-break-token-p latin-token-p)
    (while (string-match "\\S-+" string pos)
      (let* ((start (match-beginning 0))
             (end (match-end 0))
             (token (match-string 0 string))
             (latin-p (and (ekp--latin-like-token-p token)
                           (not (text-property-not-all
                                 start end 'ekp-no-break nil string))))
             (category (ekp--classify-token token))
             (policy (and category (ekp--token-policy category)))
             (width (ekp--token-width-if-needed
                     string start end token policy))
             (overwide (and width (> width ekp--policy-measure)))
             downgraded)
        (when latin-p
          (setq latin-token-p t))
        (when (eq policy 'no-break)
          (setq no-break-token-p t))
        (when (and (eq ekp-overlong-token-policy 'overflow) overwide)
          (setq policy 'no-break))
        (when (and policy (not (eq policy 'normal)))
          (when (and (eq policy 'no-break)
                     (not (eq ekp-overlong-token-policy 'overflow))
                     overwide)
            (setq policy 'no-hyphen)
            (setq downgraded t))
          (push (list start end policy category downgraded) specs)))
      (setq pos (match-end 0)))
    (list (nreverse specs) no-break-token-p latin-token-p)))

(defun ekp--apply-token-spec (string spec)
  "Apply automatic token SPEC to STRING and return its interval."
  (pcase-let ((`(,start ,end ,policy ,category ,downgraded) spec))
    (ekp--put-analysis-policy string start end policy 'token)
    (put-text-property start end 'ekp--token-category category string)
    (when downgraded
      (put-text-property start end 'ekp--downgraded-no-break t string))
    (ekp--policy-interval-create
     :start start :end end :break-policy policy :category category)))

(defun ekp--face-policy-ranges (string)
  "Return automatic inline-face policy ranges in STRING."
  (let ((pos 0)
        (length (length string))
        raw-no-break-p
        ranges)
    (while (< pos length)
      (let* ((end (or (next-single-property-change
                       pos 'ekp--face-break-policy string length)
                      length))
             (policy (get-text-property
                      pos 'ekp--face-break-policy string)))
        (when (eq policy 'no-break)
          (setq raw-no-break-p t))
        (when (and (eq policy 'no-break) ekp--policy-measure
                   (> (ekp--measured-width
                       (ekp--clean-private-policy-source
                        (substring string pos end)))
                      ekp--policy-measure))
          (setq policy 'no-hyphen))
        (when (and (ekp--safe-break-policy-value-p policy)
                   (not (eq policy 'normal)))
          (push (list pos end policy) ranges))
        (setq pos end)))
    (list (nreverse ranges) raw-no-break-p)))

(defun ekp--region-policy-ranges (string)
  "Return explicit break-policy ranges in STRING."
  (seq-filter
   #'identity
   (mapcar
    (lambda (iv)
      (let ((policy (plist-get (nth 2 iv) 'ekp-break-policy)))
        (and (memq policy '(normal hyphenate no-hyphen))
             (list (nth 0 iv) (nth 1 iv) policy))))
    (object-intervals string))))

(defun ekp--policy-boundaries (length token-intervals face-ranges region-ranges)
  "Return sorted boundaries for LENGTH.
TOKEN-INTERVALS, FACE-RANGES, and REGION-RANGES supply policy spans."
  (let ((points (list 0 length)))
    (dolist (interval token-intervals)
      (push (ekp--policy-interval-start interval) points)
      (push (ekp--policy-interval-end interval) points))
    (dolist (range (append face-ranges region-ranges))
      (push (nth 0 range) points)
      (push (nth 1 range) points))
    (sort (delete-dups points) #'<)))

(defun ekp--policy-at (position ranges)
  "Return policy in RANGES active at POSITION."
  (seq-some
   (lambda (range)
     (and (<= (nth 0 range) position)
          (< position (nth 1 range))
          (nth 2 range)))
   ranges))

(defun ekp--token-interval-at (position intervals)
  "Return token interval from INTERVALS active at POSITION."
  (seq-find
   (lambda (interval)
     (and (<= (ekp--policy-interval-start interval) position)
          (< position (ekp--policy-interval-end interval))))
   intervals))

(defun ekp--downgraded-ranges (string)
  "Return ranges in STRING carrying downgraded automatic no-break markers."
  (seq-filter
   #'identity
   (mapcar
    (lambda (iv)
      (and (plist-get (nth 2 iv) 'ekp--downgraded-no-break)
           (list (nth 0 iv) (nth 1 iv))))
    (object-intervals string))))

(defun ekp--range-active-p (position ranges)
  "Return non-nil when POSITION is inside one of RANGES."
  (seq-some
   (lambda (range)
     (and (<= (car range) position) (< position (cadr range))))
   ranges))

(defun ekp--apply-effective-policy
    (string start end policy provenance category &optional downgraded)
  "Apply resolved POLICY to STRING from START to END."
  (ekp--put-analysis-policy string start end policy provenance)
  (when (eq provenance 'face)
    (put-text-property start end 'ekp--literal-spacing t string))
  (when category
    (put-text-property start end 'ekp--token-category category string))
  (when downgraded
    (put-text-property start end 'ekp--downgraded-no-break t string))
  (ekp--policy-interval-create
   :start start :end end :break-policy policy :category category))

(defun ekp--apply-region-policy-span (string start end region)
  "Apply explicit REGION policy on STRING from START to END."
  (put-text-property start end 'ekp--policy-provenance 'region string)
  (pcase region
    ('hyphenate
     (put-text-property start end 'ekp--hyphenation 'on string)
     (ekp--policy-interval-create
      :start start :end end :break-policy region :category nil))
    ('normal
     (ekp--policy-interval-create
      :start start :end end :break-policy region :category nil))
    ('no-hyphen
     (ekp--apply-effective-policy string start end region 'region nil))))

(defun ekp--apply-merged-policies
    (string token-intervals face-ranges region-ranges downgraded-ranges)
  "Apply TOKEN-INTERVALS, FACE-RANGES, and REGION-RANGES to STRING."
  (let ((boundaries (ekp--policy-boundaries
                     (length string) token-intervals
                     face-ranges region-ranges))
        intervals
        region-intervals)
    (cl-loop for start in boundaries
             for end in (cdr boundaries)
             when (< start end)
             do
             (let* ((region (ekp--policy-at start region-ranges))
                    (token (ekp--token-interval-at start token-intervals))
                    (token-policy
                     (and token
                          (ekp--policy-interval-break-policy token)))
                    (face (ekp--policy-at start face-ranges))
                    (policy (or region
                                (ekp--stricter-break-policy
                                 token-policy face)))
                    (provenance
                     (cond (region 'region)
                           ((and face
                                 (>= (ekp--break-policy-rank face)
                                     (ekp--break-policy-rank token-policy)))
                            'face)
                           (token 'token)))
                    (category (and (not region) token
                                   (ekp--policy-interval-category token)))
                    (downgraded
                     (and token
                          (ekp--range-active-p start downgraded-ranges))))
               (if region
                   (when-let* ((iv (ekp--apply-region-policy-span
                                    string start end region)))
                     (push iv region-intervals))
                 (when (and policy (not (eq policy 'normal)))
                   (push (ekp--apply-effective-policy
                          string start end policy provenance category
                          downgraded)
                         intervals)))))
    (append (nreverse intervals) (nreverse region-intervals))))

(defun ekp--analyze-policies (string)
  "Return (ANALYSIS . INTERVALS) for STRING."
  (let* ((token-data (ekp--token-policy-specs string))
         (face-data (ekp--face-policy-ranges string))
         (token-specs (nth 0 token-data))
         (face-ranges (nth 0 face-data))
         (region-ranges (ekp--region-policy-ranges string)))
    (setq ekp--policy-analysis-sensitive-p
          (or (nth 1 face-data)
              (nth 1 token-data)
              (and (eq ekp-overlong-token-policy 'overflow)
                   (nth 2 token-data))))
    (if (and (null token-specs) (null face-ranges) (null region-ranges))
        (cons string nil)
      (let* ((analysis (copy-sequence string))
             (token-intervals (mapcar
                               (lambda (spec)
                                 (ekp--apply-token-spec analysis spec))
                               token-specs))
             (downgraded-ranges (ekp--downgraded-ranges analysis))
             (intervals (ekp--apply-merged-policies
                         (progn
                           (ekp--clear-automatic-policy-properties
                            analysis 0 (length analysis))
                           analysis)
                         token-intervals face-ranges region-ranges
                         downgraded-ranges)))
        (cons analysis intervals)))))

(defun ekp--policy-analysis-base-key (string)
  "Return measure-independent policy-analysis cache key for STRING."
  (let ((source (ekp--clean-private-policy-source string))
        key-source copied)
    (setq key-source source)
    (dolist (iv (object-intervals string))
      (let ((plist (nth 2 iv)))
        (when (plist-member plist 'ekp--face-break-policy)
          (unless copied
            (setq key-source (copy-sequence source)
                  copied t))
          (put-text-property
           (nth 0 iv) (nth 1 iv) 'ekp--face-break-policy
           (plist-get plist 'ekp--face-break-policy) key-source))))
    (list key-source
          (prin1-to-string (ekp--key-intervals key-source))
          (ekp--policy-signature)
          (ekp--width-context))))

(defun ekp--cached-policy-analysis (string)
  "Return cached full policy analysis for STRING at current measure."
  (let* ((base-key (ekp--policy-analysis-base-key string))
         (entry (and ekp--policy-analysis-cache
                     (gethash base-key ekp--policy-analysis-cache)))
         (measure ekp--policy-measure))
    (cond
     ((and entry (not (car entry))) (cdr entry))
     ((and entry (gethash measure (cdr entry))))
     (t
      (let* ((ekp--policy-analysis-sensitive-p nil)
             (analysis (ekp--analyze-policies string))
             (sensitive ekp--policy-analysis-sensitive-p))
        (unless ekp--policy-analysis-cache
          (setq ekp--policy-analysis-cache
                (make-hash-table :test 'equal :size 100)))
        (when (>= (hash-table-count ekp--policy-analysis-cache)
                  ekp-para-cache-limit)
          (clrhash ekp--policy-analysis-cache))
        (if sensitive
            (let ((table (if (and entry (car entry))
                             (cdr entry)
                           (make-hash-table :test 'equal :size 4))))
              (puthash measure analysis table)
              (puthash base-key (cons t table) ekp--policy-analysis-cache))
          (puthash base-key (cons nil analysis) ekp--policy-analysis-cache))
        analysis)))))

(defun ekp--split-at-indexes (string indexes)
  "Split STRING at sorted character INDEXES, preserving properties."
  (let ((start 0) parts)
    (dolist (end indexes)
      (when (> end start)
        (push (substring string start end) parts))
      (setq start end))
    (when (< start (length string))
      (push (substring string start) parts))
    (nreverse parts)))

(defun ekp--path-break-indexes (string &optional skip-first)
  "Return legal path break indexes for STRING.
When SKIP-FIRST is non-nil, do not break after the first separator."
  (let (indexes seen)
    (dotimes (i (length string))
      (when (memq (aref string i) '(?/ ?\\))
        (if (and skip-first (not seen))
            (setq seen t)
          (push (1+ i) indexes))))
    (nreverse indexes)))

(defun ekp--split-no-hyphen-box (box)
  "Return no-hyphen BOX split at legal token boundaries, or nil."
  (pcase (get-text-property 0 'ekp--token-category box)
    ('path (ekp--split-at-indexes
            box (ekp--path-break-indexes
                 box (get-text-property 0 'ekp--downgraded-no-break box))))
    ('url (ekp--split-at-indexes box (ekp--path-break-indexes box)))
    ('identifier
     (ekp--split-at-indexes box (ekp--identifier-break-indexes box)))
    (_ nil)))

(provide 'ekp-policy)

;;; ekp-policy.el ends here
