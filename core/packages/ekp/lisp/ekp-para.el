;;; ekp-para.el --- Paragraph preprocessing, caching, and line metrics -*- lexical-binding: t; -*-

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

;; Paragraph data structure (`ekp-para'), hyphenation-aware box splitting,
;; prefix-array construction, incremental append reuse, paragraph caches,
;; and O(1) line metric helpers.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ekp-text-metrics)
(require 'ekp-hyphen)
(require 'ekp-params)
(require 'ekp-utils)
(require 'ekp-policy)

(cl-defstruct (ekp-para (:constructor ekp-para--create))
  "Preprocessed paragraph data."
  string latin-font cjk-font
  boxes boxes-widths boxes-types glues-types
  hyphen-pixel hyphen-positions
  ideal-prefixs min-prefixs max-prefixs
  glue-ideals glue-shrinks glue-stretches
  lws-prefixs mws-prefixs cws-prefixs
  lead-spaces trail-spaces
  breaks-allowed forbidden-positions
  tail-protrudes hyphen-protrude
  (box-offsets-memo nil)
  (gap-naturals-memo nil)
  (resolved-policies nil)
  glue-params
  (layout-plan-cache nil :type hash-table)
  (dp-cache nil :type hash-table))

(defvar ekp--para-cache nil
  "Cache: equal-keyed table, content key → ekp-para struct.")

;;;; Hyphenation-Aware Box Splitting

(defconst ekp--latin-regexp
  (concat "[A-Za-z'"
          "\u00C0-\u00D6\u00D8-\u00F6\u00F8-\u00FF"
          "\u0100-\u024F\u1E00-\u1EFF"
          "\u0370-\u03FF\u1F00-\u1FFF"
          "\u0400-\u052F\u0900-\u0D7F\u0E00-\u0E7F-]")
  "Regexp matching hyphenatable word characters across supported scripts.")

(defconst ekp--word-left-punct "[({<„‚«‹¿¡*@\"'‘“"
  "Characters that may precede a hyphenatable Latin word.")

(defconst ekp--word-right-punct ")}>.,;:!?*\"'’”»›"
  "Characters that may follow a hyphenatable Latin word.
NB: `]' is included separately at the start of the character class.")

(defun ekp--split-with-hyphen (string)
  "Split STRING into boxes with hyphenation points marked.
Returns (boxes-vector . hyphen-positions-vector)."
  (let* ((boxes (ekp--split-to-boxes string))
         (word-re (format "^\\([%s]*\\)\\(%s+\\)\\([]%s]*\\)$"
                          ekp--word-left-punct
                          ekp--latin-regexp
                          ekp--word-right-punct))
         (hyphenator 'unset)
         (idx 0) new-boxes hyphen-idxs)
    (dolist (box (append boxes nil))
      (let ((parts nil)
            (hyphenated-p nil))
        (cond
         ((and (text-property-not-all 0 (length box) 'ekp--no-hyphen nil box)
               (setq parts (ekp--split-no-hyphen-box box)))
          nil)
         ((and (string-match word-re box)
               (null (text-property-not-all 0 (length box)
                                            'ekp-no-break nil box))
               (null (text-property-not-all 0 (length box)
                                            'ekp--no-hyphen nil box))
               (or (memq ekp-hyphenation '(auto on))
                   (text-property-not-all
                    0 (length box) 'ekp--hyphenation nil box)))
          (let ((left (match-string 1 box))
                (word (match-string 2 box))
                (right (match-string 3 box)))
            (when (eq hyphenator 'unset)
              (setq hyphenator
                    (condition-case nil
                        (ekp-hyphen-create ekp-latin-lang)
                      (ekp-hyphen-dictionary-not-found nil))))
            (when hyphenator
              (setq hyphenated-p t
                    parts (ekp-hyphen--boxes hyphenator word))
              (when (> (length left) 0)
                (setcar parts (concat left (car parts))))
              (when (> (length right) 0)
                (setcar (last parts)
                        (concat (car (last parts)) right)))))))
        (if parts
            (let ((n (length parts)))
              (push parts new-boxes)
              (dotimes (i n)
                (when (and hyphenated-p (< i (1- n)))
                  (push idx hyphen-idxs))
                (cl-incf idx)))
          (push (list box) new-boxes)
          (cl-incf idx))))
    (cons (vconcat (apply #'append (nreverse new-boxes)))
          (vconcat (nreverse hyphen-idxs)))))

;;;; Box & Line Geometry Helpers

(defun ekp--sorted-vector-member-p (vec n)
  "Return non-nil if N exists in sorted vector VEC.
Uses binary search for O(log n) lookup."
  (and vec
       (> (length vec) 0)
       (let ((lo 0)
             (hi (1- (length vec))))
         (while (< lo hi)
           (let ((mid (/ (+ lo hi) 2)))
             (if (< (aref vec mid) n)
                 (setq lo (1+ mid))
               (setq hi mid))))
         (= (aref vec lo) n))))

(defalias 'ekp--hyphenate-p #'ekp--sorted-vector-member-p
  "Return non-nil if position N in HYPHEN-POSITIONS ends with hyphenation.")

(defsubst ekp--line-stripped-space-pixel
    (raw-pixel start end lead-spaces trail-spaces)
  "Return edge-space width excluded from RAW-PIXEL for line START..END.
LEAD-SPACES and TRAIL-SPACES are the paragraph's precomputed run vectors."
  (min raw-pixel
       (+ (aref lead-spaces start) (aref trail-spaces end))))

(defun ekp--gaps-between (para i k)
  "Return (latin-gaps mix-gaps cjk-gaps) for PARA inside line I..K.
Counts glue indices I+1 .. K-1 using precomputed prefix counts."
  (let ((lp (ekp-para-lws-prefixs para))
        (mp (ekp-para-mws-prefixs para))
        (cp (ekp-para-cws-prefixs para))
        (j (1+ i)))
    (list (- (aref lp k) (aref lp j))
          (- (aref mp k) (aref mp j))
          (- (aref cp k) (aref cp j)))))

(defun ekp--line-ideal-pixel (para i k)
  "Return the ideal width of line I..K in PARA.
It sums box and glue ideals, subtracts leading glue and stripped
space-box runs, and adds the hyphen width when the line hyphenates."
  (let* ((ip (ekp-para-ideal-prefixs para))
         (raw (- (aref ip k) (aref ip i)
                 (aref (ekp-para-glue-ideals para) i)))
         (space-w
          (ekp--line-stripped-space-pixel
           raw i k (ekp-para-lead-spaces para)
           (ekp-para-trail-spaces para)))
         (ideal (- raw space-w)))
    (if (ekp--hyphenate-p (ekp-para-hyphen-positions para) (1- k))
        (+ ideal (ekp-para-hyphen-pixel para))
      ideal)))

(defun ekp--box-offsets (string boxes)
  "Locate each of BOXES in STRING; return a vector of (START . END).
Boxes are in order and separated only by characters the tokenizer
dropped (whitespace runs, zero-width breakers), so a sequential
leftmost scan aligns them unambiguously."
  (let ((offsets (make-vector (length boxes) nil))
        (p 0) (i 0))
    (dolist (box boxes)
      (let ((blen (length box)))
        (while (not (eq t (compare-strings string p (+ p blen) box 0 blen)))
          (setq p (1+ p)))
        (aset offsets i (cons p (+ p blen)))
        (setq p (+ p blen))
        (setq i (1+ i))))
    offsets))

(defun ekp--gap-natural-pixels (para offsets)
  "Return memoized natural gap widths for PARA at OFFSETS."
  (or (ekp-para-gap-naturals-memo para)
      (let* ((string (ekp-para-string para))
             (boxes (ekp-para-boxes para))
             (naturals (make-vector (length boxes) 0)))
        (cl-loop
         for right from 1 below (length boxes)
         for left = (1- right)
         for start = (cdr (aref offsets left))
         for end = (car (aref offsets right))
         for source = (if (< start end)
                          (substring string start end)
                        (car (last (string-glyph-split
                                    (aref boxes left)))))
         do (aset naturals right (ekp--measured-width source)))
        (setf (ekp-para-gap-naturals-memo para) naturals))))

(defun ekp--compute-glue-types (boxes boxes-types hyphen-positions)
  "Compute the glue-type vector for BOXES using BOXES-TYPES.
Positions right after HYPHEN-POSITIONS are forced to `nws'."
  (let* ((n (length boxes))
         (glues (make-vector n nil))
         prev-type)
    (dolist (i (append hyphen-positions nil))
      (aset glues (1+ i) 'nws))
    (dotimes (i n)
      (let ((curr-type (aref boxes-types i)))
        (unless (aref glues i)
          (aset glues i (ekp--glue-type prev-type curr-type)))
        (setq prev-type curr-type)))
    glues))

(defun ekp--measure-boxes (boxes uniform-props)
  "Measure pixel widths of BOXES, deduplicating identical boxes.
When UNIFORM-PROPS is non-nil, plain string equality suffices locally."
  (let* ((n (length boxes))
         (seen (make-hash-table :test 'equal :size n))
         (widths (make-vector n 0)))
    (dotimes (i n)
      (let* ((box (aref boxes i))
             (key (if uniform-props box
                    (cons box (object-intervals box))))
             (w (gethash key seen)))
        (unless w
          (setq w (ekp--measured-width box))
          (puthash key w seen))
        (aset widths i w)))
    widths))

(defun ekp--hyphen-width-for (string)
  "Return pixel width of the hyphen char, styled like STRING's first char."
  (let ((props (and (> (length string) 0) (text-properties-at 0 string))))
    (ekp--measured-width (if props (apply #'propertize "-" props) "-"))))

(defun ekp--tail-protrude-pixel (box box-type)
  "Pixels the last visible char of BOX may protrude past the flush edge.
BOX-TYPE is BOX's (start . end) type pair from `ekp--box-type'."
  (if (not ekp-protrusion)
      0
    (let* ((tail-type (cdr box-type))
           (last-char (aref box (1- (length box))))
           (last-str (substring box -1))
           (ratio (cond
                   ((eq tail-type 'cjk-close)
                    (alist-get 'cjk-close ekp-protrusion-ratios 0))
                   ((ekp--tm-kinsoku-no-start-p last-char)
                    (alist-get 'latin-close ekp-protrusion-ratios 0))
                   (t 0))))
      (if (> ratio 0)
          (floor (* ratio (ekp--measured-width last-str)))
        0))))

(defun ekp--line-edge-release (para _start end)
  "Pixels released at the right edge of PARA's line [START, END)."
  (if (ekp--hyphenate-p (ekp-para-hyphen-positions para) (1- end))
      (ekp-para-hyphen-protrude para)
    (aref (ekp-para-tail-protrudes para) end)))

(defun ekp--ragged-extra-stretch ()
  "Resolve the per-line flexibility for non-justify alignment."
  (or ekp-ragged-stretch-pixel
      (max 1 (* 8 (or ekp--lws-ideal-pixel 1)))))

(defun ekp--first-indent-pixel (para)
  "Resolve `ekp-first-line-indent' to pixels for PARA."
  (cond
   ((numberp ekp-first-line-indent) ekp-first-line-indent)
   (ekp-first-line-indent
    (let* ((str (ekp-para-string para))
           (letter (ekp--get-cjk-letter str))
           (face (cond
                  (letter (get-text-property 0 'face letter))
                  ((> (length str) 0) (get-text-property 0 'face str)))))
      (* 2 (ekp--measured-width
            (propertize "字" 'face
                        (ekp--merge-face-family
                         face (ekp-para-cjk-font para)))))))
   (t 0)))

(defun ekp--line-spec (para line-index measure)
  "Layout of PARA's LINE-INDEX (0-based) as (INDENT . WIDTH).
MEASURE is the paragraph measure passed to the justify call."
  (cond
   (ekp-parshape
    (let* ((shape (if (vectorp ekp-parshape)
                      (append ekp-parshape nil)
                    ekp-parshape))
           (spec (or (nth line-index shape) (car (last shape)))))
      (cons (max 0 (car spec)) (max 1 (cdr spec)))))
   (ekp-first-line-indent
    (if (= line-index 0)
        (let ((indent (ekp--first-indent-pixel para)))
          (cons indent (max 1 (- measure indent))))
      (cons 0 measure)))
   (t (cons 0 measure))))

(defun ekp--glue-params-snapshot ()
  "Return current paragraph glue parameters as a stable plist."
  (let ((justify (eq ekp-alignment 'justify)))
    (list :lws-ideal ekp--lws-ideal-pixel
          :lws-stretch (if justify ekp--lws-stretch-pixel 0)
          :lws-shrink (if justify ekp--lws-shrink-pixel 0)
          :mws-ideal ekp--mws-ideal-pixel
          :mws-stretch (if justify ekp--mws-stretch-pixel 0)
          :mws-shrink (if justify ekp--mws-shrink-pixel 0)
          :cws-ideal ekp--cws-ideal-pixel
          :cws-stretch (if justify ekp--cws-stretch-pixel 0)
          :cws-shrink (if justify ekp--cws-shrink-pixel 0)
          :alignment ekp-alignment
          :extra-stretch (if justify 0 (ekp--ragged-extra-stretch)))))

;;;; Paragraph Construction

(defun ekp--compute-break-permissions (boxes boxes-types glues-types)
  "Compute (BREAKS-ALLOWED . FORBIDDEN-POSITIONS) for BOXES.
Updates GLUES-TYPES in place for forbidden non-literal gaps."
  (let* ((n (length boxes))
         (breaks-allowed (make-bool-vector (1+ n) t))
         (forbidden nil)
         (k 1))
    (while (< k n)
      (let* ((prev-box (aref boxes (1- k)))
             (curr-box (aref boxes k))
             (prev-last (aref prev-box (1- (length prev-box))))
             (curr-first (aref curr-box 0))
             (literal-gap
              (and (get-text-property (1- (length prev-box))
                                      'ekp--literal-spacing prev-box)
                   (get-text-property 0 'ekp--literal-spacing curr-box)))
             (literal-line-start-space
              (and literal-gap (ekp--box-space-p curr-box))))
        (when (or (ekp--box-no-line-end-p prev-box (aref boxes-types (1- k)))
                  (ekp--box-no-line-start-p curr-box (aref boxes-types k))
                  (and (get-text-property (1- (length prev-box))
                                          'ekp-no-break prev-box)
                       (get-text-property 0 'ekp-no-break curr-box))
                  (and (get-text-property (1- (length prev-box))
                                          'ekp--automatic-no-break prev-box)
                       (get-text-property 0 'ekp--automatic-no-break curr-box))
                  literal-line-start-space
                  (memq prev-last ekp--no-break-joiner-chars)
                  (memq curr-first ekp--no-break-joiner-chars))
          (aset breaks-allowed k nil)
          (push k forbidden)
          (unless (or literal-gap (eq (aref glues-types k) 'nws))
            (aset glues-types k 'nws))))
      (setq k (1+ k)))
    (cons breaks-allowed (vconcat (nreverse forbidden)))))

(defun ekp--compute-tail-protrudes (boxes boxes-types)
  "Compute per-gap right-edge protrusion vector for BOXES of BOXES-TYPES."
  (let* ((n (length boxes))
         (tail-protrudes (make-vector (1+ n) 0)))
    (when ekp-protrusion
      (let ((pro (make-vector (max n 1) 0)))
        (dotimes (b n)
          (aset pro b (ekp--tail-protrude-pixel (aref boxes b)
                                                (aref boxes-types b))))
        (let ((k 1))
          (while (<= k n)
            (aset tail-protrudes k
                  (if (ekp--space-box-type-p (aref boxes-types (1- k)))
                      (aref tail-protrudes (1- k))
                    (aref pro (1- k))))
            (setq k (1+ k))))))
    tail-protrudes))

(defun ekp--compute-prefix-arrays (boxes-widths boxes-types glues-types)
  "Compute the 11 prefix and glue vectors from BOXES-WIDTHS and types."
  (let* ((n (length boxes-widths))
         (ideal-prefixs (make-vector (1+ n) 0))
         (min-prefixs (make-vector (1+ n) 0))
         (max-prefixs (make-vector (1+ n) 0))
         (glue-ideals (make-vector n 0))
         (glue-shrinks (make-vector n 0))
         (glue-stretches (make-vector n 0))
         (lws-prefixs (make-vector (1+ n) 0))
         (mws-prefixs (make-vector (1+ n) 0))
         (cws-prefixs (make-vector (1+ n) 0))
         (lead-spaces (make-vector (1+ n) 0))
         (trail-spaces (make-vector (1+ n) 0)))
    (dotimes (i n)
      (let* ((box-w (aref boxes-widths i))
             (glue-type (aref glues-types i))
             (g-ideal (ekp--glue-ideal-pixel glue-type))
             (g-min (if (eq ekp-alignment 'justify)
                        (ekp--glue-min-pixel glue-type)
                      g-ideal))
             (g-max (if (eq ekp-alignment 'justify)
                        (ekp--glue-max-pixel glue-type)
                      g-ideal)))
        (aset glue-ideals i g-ideal)
        (aset glue-shrinks i (- g-ideal g-min))
        (aset glue-stretches i (- g-max g-ideal))
        (aset ideal-prefixs (1+ i) (+ (aref ideal-prefixs i) box-w g-ideal))
        (aset min-prefixs (1+ i) (+ (aref min-prefixs i) box-w g-min))
        (aset max-prefixs (1+ i) (+ (aref max-prefixs i) box-w g-max))
        (aset lws-prefixs (1+ i) (+ (aref lws-prefixs i)
                                    (if (eq glue-type 'lws) 1 0)))
        (aset mws-prefixs (1+ i) (+ (aref mws-prefixs i)
                                    (if (eq glue-type 'mws) 1 0)))
        (aset cws-prefixs (1+ i) (+ (aref cws-prefixs i)
                                    (if (eq glue-type 'cws) 1 0)))
        (aset trail-spaces (1+ i)
              (if (ekp--space-box-type-p (aref boxes-types i))
                  (+ (aref trail-spaces i) box-w)
                0))))
    (let ((i (1- n)))
      (while (>= i 0)
        (aset lead-spaces i
              (if (ekp--space-box-type-p (aref boxes-types i))
                  (+ (aref boxes-widths i) (aref lead-spaces (1+ i)))
                0))
        (setq i (1- i))))
    (aset lead-spaces 0 0)
    (vector ideal-prefixs min-prefixs max-prefixs
            glue-ideals glue-shrinks glue-stretches
            lws-prefixs mws-prefixs cws-prefixs
            lead-spaces trail-spaces)))

(defun ekp--make-para (string &optional policy-analysis)
  "Create and fully initialize `ekp-para' for STRING.
POLICY-ANALYSIS is a precomputed result from `ekp--analyze-policies'."
  (unless (and ekp--params-explicit (ekp--params-set-p))
    (ekp--param-set-default string))
  (let* ((source (ekp--clean-private-policy-source string))
         (policy-analysis (or policy-analysis
                              (ekp--analyze-policies string)))
         (analysis-string (car policy-analysis))
         (resolved-policies (cdr policy-analysis))
         (latin-font (ekp--latin-font source))
         (cjk-font (ekp--cjk-font source))
         (split-result (ekp--split-with-hyphen analysis-string))
         (boxes (car split-result))
         (hyphen-positions (cdr split-result))
         (n (length boxes))
         (boxes-widths (ekp--measure-boxes
                        boxes (null (cdr (object-intervals source)))))
         (boxes-types (vconcat (mapcar #'ekp--box-type boxes)))
         (glues-types (ekp--compute-glue-types
                       boxes boxes-types hyphen-positions))
         (hyphen-pixel (ekp--hyphen-width-for source))
         (breaks (ekp--compute-break-permissions
                  boxes boxes-types glues-types))
         (hyphen-protrude
          (if ekp-protrusion
              (floor (* (alist-get 'hyphen ekp-protrusion-ratios 0)
                        hyphen-pixel))
            0)))
    (dotimes (i n)
      (aset boxes i (ekp--strip-private-policy-properties
                     (copy-sequence (aref boxes i)))))
    (let ((tail-protrudes (ekp--compute-tail-protrudes boxes boxes-types))
          (prefix (ekp--compute-prefix-arrays
                   boxes-widths boxes-types glues-types)))
      (ekp-para--create
       :string source
       :latin-font latin-font
       :cjk-font cjk-font
       :boxes boxes
       :boxes-widths boxes-widths
       :boxes-types boxes-types
       :glues-types glues-types
       :hyphen-pixel hyphen-pixel
       :hyphen-positions hyphen-positions
       :ideal-prefixs (aref prefix 0)
       :min-prefixs (aref prefix 1)
       :max-prefixs (aref prefix 2)
       :glue-ideals (aref prefix 3)
       :glue-shrinks (aref prefix 4)
       :glue-stretches (aref prefix 5)
       :lws-prefixs (aref prefix 6)
       :mws-prefixs (aref prefix 7)
       :cws-prefixs (aref prefix 8)
       :lead-spaces (aref prefix 9)
       :trail-spaces (aref prefix 10)
       :breaks-allowed (car breaks)
       :forbidden-positions (cdr breaks)
       :tail-protrudes tail-protrudes
       :hyphen-protrude hyphen-protrude
       :resolved-policies resolved-policies
       :glue-params (ekp--glue-params-snapshot)
       :dp-cache (make-hash-table :test 'equal :size 20)))))

;;;; Incremental Append Paragraph Reuse

(defun ekp--copy-vector-prefix (source length count initial)
  "Return LENGTH vector initialized from SOURCE's first COUNT entries."
  (vconcat (cl-subseq (if (bool-vector-p source)
                          (vconcat source)
                        source)
                      0 count)
           (make-vector (- length count) initial)))

(defun ekp--append-prefix-vector (prefix count suffix)
  "Return PREFIX through COUNT followed by SUFFIX as a vector."
  (vconcat (cl-subseq prefix 0 count) suffix))

(defun ekp--append-hyphen-positions (para stable tail-positions)
  "Merge PARA hyphen positions before STABLE with TAIL-POSITIONS."
  (vconcat
   (seq-filter
    (lambda (position) (< position stable))
    (ekp-para-hyphen-positions para))
   (mapcar
    (lambda (position) (+ stable position))
    (append tail-positions nil))))

(defun ekp--append-offsets (prefix stable tail-offsets cutoff)
  "Merge PREFIX offsets before STABLE with TAIL-OFFSETS at CUTOFF."
  (vconcat
   (cl-subseq prefix 0 stable)
   (mapcar
    (lambda (range)
      (cons (+ cutoff (car range)) (+ cutoff (cdr range))))
    (append tail-offsets nil))))

(defun ekp--gap-natural-at (string boxes offsets right)
  "Return STRING's natural gap width before box RIGHT in BOXES and OFFSETS."
  (let* ((left (1- right))
         (start (cdr (aref offsets left)))
         (end (car (aref offsets right)))
         (source (if (< start end)
                     (substring string start end)
                   (car (last (string-glyph-split
                               (aref boxes left)))))))
    (ekp--measured-width source)))

(defun ekp--append-gap-naturals (para string boxes offsets stable)
  "Reuse PARA gaps before STABLE and measure STRING's BOXES via OFFSETS."
  (let* ((old (or (ekp-para-gap-naturals-memo para)
                  (ekp--gap-natural-pixels
                   para (ekp-para-box-offsets-memo para))))
         (naturals
          (vconcat (cl-subseq old 0 stable)
                   (make-vector (- (length boxes) stable) 0))))
    (cl-loop for right from (max 1 stable) below (length boxes)
             do (aset naturals right
                      (ekp--gap-natural-at string boxes offsets right)))
    naturals))

(defun ekp--append-cutoff (old string)
  "Return an append-safe source cutoff from OLD into STRING, or nil."
  (when (and (< (length old) (length string))
             (null (ekp--key-intervals old))
             (null (ekp--key-intervals string))
             (not (string-match-p "[\n\t]" string))
             (string-prefix-p old string))
    (let ((tail (1- (length old))))
      (while (and (>= tail 0) (= (aref old tail) ?\s))
        (setq tail (1- tail)))
      (when (>= tail 0)
        (when-let* ((space
                     (cl-position ?\s old :from-end t :end (1+ tail))))
          (1+ space))))))

(defun ekp--para-has-box-type-p (para type)
  "Return non-nil when PARA has a box with TYPE at either edge."
  (seq-some
   (lambda (box-type)
     (if (eq type 'cjk)
         (or (memq (car box-type) '(cjk cjk-open cjk-close))
             (memq (cdr box-type) '(cjk cjk-open cjk-close)))
       (or (eq type (car box-type))
           (eq type (cdr box-type)))))
   (append (ekp-para-boxes-types para) nil)))

(defun ekp--append-stable-box-count (offsets cutoff)
  "Return the box index in OFFSETS beginning at CUTOFF."
  (let ((position (1- (length offsets)))
        found)
    (while (and (>= position 0) (not found))
      (if (= (car (aref offsets position)) cutoff)
          (setq found position)
        (setq position (1- position))))
    found))

(defun ekp--append-break-forbidden-p (boxes types position)
  "Return non-nil when BOXES of TYPES may not break at POSITION."
  (let* ((previous (aref boxes (1- position)))
         (current (aref boxes position))
         (previous-last (aref previous (1- (length previous))))
         (current-first (aref current 0)))
    (or (ekp--box-no-line-end-p previous (aref types (1- position)))
        (ekp--box-no-line-start-p current (aref types position))
        (memq previous-last ekp--no-break-joiner-chars)
        (memq current-first ekp--no-break-joiner-chars))))

(defun ekp--append-glue-types (para boxes types hyphens stable)
  "Extend PARA glue types for BOXES from STABLE using TYPES and HYPHENS."
  (let ((glues (ekp--copy-vector-prefix
                (ekp-para-glues-types para) (length boxes) stable nil)))
    (dolist (position (append hyphens nil))
      (when (>= position (1- stable))
        (aset glues (1+ position) 'nws)))
    (cl-loop for index from stable below (length boxes)
             unless (aref glues index)
             do (aset glues index
                      (ekp--glue-type
                       (and (> index 0) (aref types (1- index)))
                       (aref types index))))
    (cl-loop for position from stable below (length boxes)
             when (ekp--append-break-forbidden-p boxes types position)
             do (aset glues position 'nws))
    glues))

(defun ekp--append-prefix-data (para stable widths types glues)
  "Extend PARA prefix data from STABLE using WIDTHS, TYPES, and GLUES."
  (let* ((n (length widths))
         (prefix-count (1+ stable))
         (ideal (ekp--copy-vector-prefix
                 (ekp-para-ideal-prefixs para) (1+ n) prefix-count 0))
         (minimum (ekp--copy-vector-prefix
                   (ekp-para-min-prefixs para) (1+ n) prefix-count 0))
         (maximum (ekp--copy-vector-prefix
                   (ekp-para-max-prefixs para) (1+ n) prefix-count 0))
         (g-ideal (ekp--copy-vector-prefix
                   (ekp-para-glue-ideals para) n stable 0))
         (g-shrink (ekp--copy-vector-prefix
                    (ekp-para-glue-shrinks para) n stable 0))
         (g-stretch (ekp--copy-vector-prefix
                     (ekp-para-glue-stretches para) n stable 0))
         (lws (ekp--copy-vector-prefix
               (ekp-para-lws-prefixs para) (1+ n) prefix-count 0))
         (mws (ekp--copy-vector-prefix
               (ekp-para-mws-prefixs para) (1+ n) prefix-count 0))
         (cws (ekp--copy-vector-prefix
               (ekp-para-cws-prefixs para) (1+ n) prefix-count 0))
         (lead (ekp--copy-vector-prefix
                (ekp-para-lead-spaces para) (1+ n) stable 0))
         (trail (ekp--copy-vector-prefix
                 (ekp-para-trail-spaces para) (1+ n) prefix-count 0)))
    (cl-loop for index from stable below n do
             (let* ((width (aref widths index))
                    (type (aref glues index))
                    (gi (ekp--glue-ideal-pixel type))
                    (gmin (if (eq ekp-alignment 'justify)
                              (ekp--glue-min-pixel type) gi))
                    (gmax (if (eq ekp-alignment 'justify)
                              (ekp--glue-max-pixel type) gi)))
               (aset g-ideal index gi)
               (aset g-shrink index (- gi gmin))
               (aset g-stretch index (- gmax gi))
               (aset ideal (1+ index) (+ (aref ideal index) width gi))
               (aset minimum (1+ index) (+ (aref minimum index) width gmin))
               (aset maximum (1+ index) (+ (aref maximum index) width gmax))
               (aset lws (1+ index)
                     (+ (aref lws index) (if (eq type 'lws) 1 0)))
               (aset mws (1+ index)
                     (+ (aref mws index) (if (eq type 'mws) 1 0)))
               (aset cws (1+ index)
                     (+ (aref cws index) (if (eq type 'cws) 1 0)))
               (aset trail (1+ index)
                     (if (ekp--space-box-type-p (aref types index))
                         (+ (aref trail index) width) 0))))
    (cl-loop for index downfrom (1- n) to stable
             do (aset lead index
                      (if (ekp--space-box-type-p (aref types index))
                          (+ (aref widths index) (aref lead (1+ index)))
                        0)))
    (aset lead 0 0)
    (vector ideal minimum maximum g-ideal g-shrink g-stretch
            lws mws cws lead trail)))

(defun ekp--append-break-data (para boxes types stable)
  "Extend PARA break permissions for BOXES of TYPES from STABLE."
  (let* ((n (length boxes))
         (breaks (ekp--copy-vector-prefix
                  (ekp-para-breaks-allowed para)
                  (1+ n) stable t))
         (forbidden
          (seq-filter
           (lambda (position) (< position stable))
           (ekp-para-forbidden-positions para))))
    (cl-loop for position from stable below n
             when (ekp--append-break-forbidden-p boxes types position)
             do (aset breaks position nil)
             and do (push position forbidden))
    (cons breaks (vconcat (sort (append forbidden nil) #'<)))))

(defun ekp--append-tail-protrudes (para boxes types stable)
  "Extend PARA tail protrusions for BOXES of TYPES from STABLE."
  (let* ((n (length boxes))
         (tail (ekp--copy-vector-prefix
                (ekp-para-tail-protrudes para) (1+ n) (1+ stable) 0)))
    (when ekp-protrusion
      (cl-loop for position from (1+ stable) to n
               for index = (1- position)
               do (aset tail position
                        (if (ekp--space-box-type-p (aref types index))
                            (aref tail (1- position))
                          (ekp--tail-protrude-pixel
                           (aref boxes index) (aref types index))))))
    tail))

(defun ekp--append-para-record
    (para string stable boxes widths types glues hyphens offsets gaps)
  "Extend PARA with STRING after STABLE.
Use BOXES, WIDTHS, TYPES, GLUES, HYPHENS, OFFSETS, and GAPS."
  (let* ((prefix (ekp--append-prefix-data
                  para stable widths types glues))
         (breaks (ekp--append-break-data para boxes types stable))
         (extended (copy-ekp-para para)))
    (setf (ekp-para-string extended) string
          (ekp-para-boxes extended) boxes
          (ekp-para-boxes-widths extended) widths
          (ekp-para-boxes-types extended) types
          (ekp-para-glues-types extended) glues
          (ekp-para-hyphen-positions extended) hyphens
          (ekp-para-ideal-prefixs extended) (aref prefix 0)
          (ekp-para-min-prefixs extended) (aref prefix 1)
          (ekp-para-max-prefixs extended) (aref prefix 2)
          (ekp-para-glue-ideals extended) (aref prefix 3)
          (ekp-para-glue-shrinks extended) (aref prefix 4)
          (ekp-para-glue-stretches extended) (aref prefix 5)
          (ekp-para-lws-prefixs extended) (aref prefix 6)
          (ekp-para-mws-prefixs extended) (aref prefix 7)
          (ekp-para-cws-prefixs extended) (aref prefix 8)
          (ekp-para-lead-spaces extended) (aref prefix 9)
          (ekp-para-trail-spaces extended) (aref prefix 10)
          (ekp-para-breaks-allowed extended) (car breaks)
          (ekp-para-forbidden-positions extended) (cdr breaks)
          (ekp-para-tail-protrudes extended)
          (ekp--append-tail-protrudes para boxes types stable)
          (ekp-para-box-offsets-memo extended) offsets
          (ekp-para-gap-naturals-memo extended) gaps
          (ekp-para-layout-plan-cache extended)
          (make-hash-table :test 'equal :size 8)
          (ekp-para-dp-cache extended)
          (make-hash-table :test 'equal :size 20))
    extended))

(defun ekp--append-para (para string)
  "Return (NEW-PARA . STABLE-BOXES) for plain STRING appended to PARA.
Return nil when the tokenizer prefix cannot be reused exactly."
  (let* ((old (ekp-para-string para))
         (cutoff (and (> (length old) 0)
                      (ekp--append-cutoff old string)))
         (tail (and cutoff (substring string cutoff)))
         (tail-clean (and tail (null (cdr (ekp--analyze-policies tail)))))
         (latin-font
          (and tail-clean
               (if (ekp--para-has-box-type-p para 'latin)
                   (ekp-para-latin-font para)
                 (ekp--latin-font tail))))
         (cjk-font
          (and tail-clean
               (if (ekp--para-has-box-type-p para 'cjk)
                   (ekp-para-cjk-font para)
                 (ekp--cjk-font tail))))
         (fonts-stable
          (and tail-clean
               (equal (ekp-para-latin-font para) latin-font)
               (equal (ekp-para-cjk-font para) cjk-font)))
         (old-offsets (ekp-para-box-offsets-memo para))
         (stable (and fonts-stable old-offsets
                      (ekp--append-stable-box-count old-offsets cutoff))))
    (when (and stable (> stable 0))
      (let* ((split (ekp--split-with-hyphen tail))
             (tail-boxes (car split))
             (boxes (ekp--append-prefix-vector
                     (ekp-para-boxes para) stable tail-boxes))
             (widths (ekp--append-prefix-vector
                      (ekp-para-boxes-widths para) stable
                      (ekp--measure-boxes tail-boxes t)))
             (types (ekp--append-prefix-vector
                     (ekp-para-boxes-types para) stable
                     (vconcat (mapcar #'ekp--box-type tail-boxes))))
             (hyphens (ekp--append-hyphen-positions para stable (cdr split)))
             (glues (ekp--append-glue-types
                     para boxes types hyphens stable))
             (offsets (ekp--append-offsets
                       old-offsets stable
                       (ekp--box-offsets tail (append tail-boxes nil))
                       cutoff))
             (gaps (ekp--append-gap-naturals
                    para string boxes offsets stable)))
        (cons (ekp--append-para-record
               para string stable boxes widths types glues
               hyphens offsets gaps)
              stable)))))

;;;; Paragraph Cache

(defun ekp--para-key (string &optional policy-analysis)
  "Compute cache key for STRING and optional POLICY-ANALYSIS."
  (let* ((source (ekp--clean-private-policy-source string))
         (latin-font (ekp--latin-font source))
         (cjk-font (ekp--cjk-font source))
         (policy-analysis (or policy-analysis
                              (ekp--analyze-policies string))))
    (list source
          (prin1-to-string (ekp--key-intervals source))
          latin-font cjk-font
          (ekp--width-context)
          ekp-latin-lang
          ekp-alignment
          ekp-ragged-stretch-pixel
          (and ekp-protrusion ekp-protrusion-ratios)
          ekp-parshape
          ekp-first-line-indent
          (ekp--policy-signature)
          (cdr policy-analysis)
          (ekp--spacing-signature))))

(defun ekp--get-para (string)
  "Get or create `ekp-para' struct for STRING."
  (let* ((policy-analysis (ekp--cached-policy-analysis string))
         (key (ekp--para-key string policy-analysis))
         (source (car key)))
    (if (and ekp--last-para
             (eq (car ekp--last-para) source)
             (equal (nth 1 ekp--last-para) key))
        (nth 2 ekp--last-para)
      (unless ekp--para-cache
        (setq ekp--para-cache (make-hash-table :test 'equal :size 100)))
      (let ((para (or (gethash key ekp--para-cache)
                      (progn
                        (when (>= (hash-table-count ekp--para-cache)
                                  ekp-para-cache-limit)
                          (clrhash ekp--para-cache))
                        (let ((new-para
                               (ekp--make-para string policy-analysis)))
                          (puthash key new-para ekp--para-cache)
                          new-para)))))
        (setq ekp--last-para (list source key para))
        para))))

;;;###autoload
(defun ekp-clear-caches ()
  "Clear all paragraph and measurement caches.
Run after font or theme changes that affect glyph widths."
  (interactive)
  (setq ekp--para-cache nil)
  (setq ekp--policy-analysis-cache nil)
  (setq ekp--last-para nil)
  (clrhash ekp--box-width-cache)
  (clrhash ekp--glue-string-cache)
  (clrhash ekp--glue-space-string-cache)
  (ekp-hyphen--clear-word-caches))

(provide 'ekp-para)

;;; ekp-para.el ends here
