;;; ekp-layout.el --- Semantic layout plans and string justification -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; URL: https://github.com/emacs-taf/etaf
;; Keywords: wp, text, typesetting, CJK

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

;; Semantic Knuth-Plass layout plans, glue distribution, lossless string
;; rendering, and public pixel-justification entry points.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ekp-params)
(require 'ekp-policy)
(require 'ekp-para)
(require 'ekp-dp)

;;;; Layout Plan Structures & Consumer Copies

(cl-defstruct (ekp-layout-gap (:constructor ekp-layout-gap--create))
  "One planned glue between two source boxes."
  kind left-box right-box source-start source-end natural-pixel target-pixel)

(cl-defstruct (ekp-layout-line (:constructor ekp-layout-line--create))
  "One display line in an `ekp-layout-plan'."
  index box-start box-end source-start source-end glues gaps
  leading-pixel trailing-pixel hyphen-p break-kind
  break-source-start break-source-end signature)

(cl-defstruct (ekp-layout-plan (:constructor ekp-layout-plan--create))
  "Semantic KP layout independent of any output representation."
  string line-pixel context para boxes offsets lines
  (state 'planned) reason)

(defun ekp--copy-layout-line (line)
  "Return a consumer-owned copy of LINE and its mutable children."
  (let ((copy (copy-ekp-layout-line line)))
    (setf (ekp-layout-line-glues copy)
          (copy-sequence (ekp-layout-line-glues line)))
    (setf (ekp-layout-line-gaps copy)
          (vconcat (mapcar #'copy-ekp-layout-gap
                           (append (ekp-layout-line-gaps line) nil))))
    (setf (ekp-layout-line-signature copy)
          (copy-tree (ekp-layout-line-signature line)))
    copy))

(defun ekp--copy-layout-plan-for-consumer (plan)
  "Return a consumer-owned copy of cached PLAN.
`ekp-layout-plan-para' is intentionally shared for append planning;
the plan and its mutable plan-owned payloads are copied."
  (let ((copy (copy-ekp-layout-plan plan)))
    (setf (ekp-layout-plan-string copy)
          (copy-sequence (ekp-layout-plan-string plan)))
    (setf (ekp-layout-plan-context copy)
          (ekp--copy-layout-context-value
           (ekp-layout-plan-context plan)))
    (setf (ekp-layout-plan-boxes copy)
          (vconcat (mapcar #'copy-sequence
                           (append (ekp-layout-plan-boxes plan) nil))))
    (setf (ekp-layout-plan-offsets copy)
          (vconcat (mapcar (lambda (offset)
                             (cons (car offset) (cdr offset)))
                           (append (ekp-layout-plan-offsets plan) nil))))
    (setf (ekp-layout-plan-lines copy)
          (vconcat (mapcar #'ekp--copy-layout-line
                           (append (ekp-layout-plan-lines plan) nil))))
    copy))

;;;; Line Glue Distribution

(defun ekp--distribute-gap-adjustment (para rest-pixel gaps-list stretch-p)
  "Distribute REST-PIXEL across GAPS-LIST using PARA's stored glue params.
STRETCH-P indicates stretch (t) or shrink (nil) mode.
Returns ((latin-adj . latin-extra) (mix-adj . mix-extra) (cjk-adj . cjk-extra))."
  (let* ((params (ekp-para-glue-params para))
         (latin-gaps (nth 0 gaps-list))
         (mix-gaps (nth 1 gaps-list))
         (cjk-gaps (nth 2 gaps-list))
         (remaining rest-pixel)
         (latin-change (plist-get params (if stretch-p :lws-stretch :lws-shrink)))
         (mix-change (plist-get params (if stretch-p :mws-stretch :mws-shrink)))
         (cjk-change (plist-get params (if stretch-p :cws-stretch :cws-shrink)))
         (latin-adj 0) (latin-extra 0)
         (mix-adj 0) (mix-extra 0)
         (cjk-adj 0) (cjk-extra 0))
    (let ((latin-capacity (* latin-gaps latin-change)))
      (if (< remaining latin-capacity)
          (when (> latin-gaps 0)
            (setq latin-adj (/ remaining latin-gaps)
                  latin-extra (% remaining latin-gaps)
                  remaining 0))
        (setq latin-adj latin-change
              remaining (- remaining latin-capacity))))
    (when (> remaining 0)
      (let ((mix-capacity (* mix-gaps mix-change)))
        (if (< remaining mix-capacity)
            (when (> mix-gaps 0)
              (setq mix-adj (/ remaining mix-gaps)
                    mix-extra (% remaining mix-gaps)
                    remaining 0))
          (setq mix-adj mix-change
                remaining (- remaining mix-capacity)))))
    (when (> remaining 0)
      (if stretch-p
          (when (> cjk-gaps 0)
            (setq cjk-adj (/ remaining cjk-gaps)
                  cjk-extra (% remaining cjk-gaps)))
        (let ((cjk-capacity (* cjk-gaps cjk-change)))
          (if (< remaining cjk-capacity)
              (when (> cjk-gaps 0)
                (setq cjk-adj (/ remaining cjk-gaps)
                      cjk-extra (% remaining cjk-gaps)))
            (setq cjk-adj cjk-change)))))
    (list (cons latin-adj latin-extra)
          (cons mix-adj mix-extra)
          (cons cjk-adj cjk-extra))))

(defun ekp--distribute-emergency-stretch (para rest-pixel gaps-list)
  "Distribute REST-PIXEL for PARA over stretchable GAPS-LIST.
Use TeX glue-set proportions from PARA's actual stretch capacities."
  (let* ((params (ekp-para-glue-params para))
         (changes (mapcar (lambda (key) (plist-get params key))
                          '(:lws-stretch :mws-stretch :cws-stretch)))
         (weights (cl-mapcar #'* gaps-list changes))
         (total (apply #'+ weights))
         (amounts (make-vector 3 0)))
    (when (> total 0)
      (let ((remainders nil) (used 0) (index 0))
        (dolist (weight weights)
          (let* ((numerator (* rest-pixel weight))
                 (base (/ numerator total)))
            (aset amounts index base)
            (cl-incf used base)
            (push (cons (% numerator total) index) remainders)
            (cl-incf index)))
        (dolist (entry (seq-take
                        (sort remainders
                              (lambda (a b)
                                (if (= (car a) (car b))
                                    (< (cdr a) (cdr b))
                                  (> (car a) (car b)))))
                        (- rest-pixel used)))
          (cl-incf (aref amounts (cdr entry))))))
    (cl-loop for amount across amounts
             for count in gaps-list
             collect (if (> count 0)
                         (cons (/ amount count) (% amount count))
                       (cons 0 0)))))

(defun ekp--fixed-line-glues (para types start end maximum trailing)
  "Return fixed glue pixels for PARA TYPES from START to END.
Use maximum widths when MAXIMUM is non-nil and finish with TRAILING."
  (let* ((params (ekp-para-glue-params para))
         (pixels (make-vector (1+ (- end start)) 0)))
    (cl-loop for position from (1+ start) below end
             for output from 1
             for type = (aref types position)
             for ideal = (pcase type
                           ('lws (plist-get params :lws-ideal))
                           ('mws (plist-get params :mws-ideal))
                           ('cws (plist-get params :cws-ideal))
                           (_ 0))
             for stretch = (if maximum
                               (pcase type
                                 ('lws (plist-get params :lws-stretch))
                                 ('mws (plist-get params :mws-stretch))
                                 ('cws (plist-get params :cws-stretch))
                                 (_ 0))
                             0)
             do (aset pixels output (+ ideal stretch)))
    (aset pixels (1- (length pixels)) trailing)
    pixels))

(defun ekp--adjusted-line-glues
    (para types start end rest-pixel gaps-list &optional emergency-stretch)
  "Distribute REST-PIXEL over GAPS-LIST for PARA TYPES from START to END."
  (if (= rest-pixel 0)
      (ekp--fixed-line-glues para types start end nil 0)
    (let* ((stretch-p (> rest-pixel 0))
           (distribution (if emergency-stretch
                             (ekp--distribute-emergency-stretch
                              para rest-pixel gaps-list)
                           (ekp--distribute-gap-adjustment
                            para (abs rest-pixel) gaps-list stretch-p)))
           (shares (vconcat distribution))
           (params (ekp-para-glue-params para))
           (pixels (make-vector (1+ (- end start)) 0))
           (indices (vector -1 -1 -1)))
      (cl-loop for position from (1+ start) below end
               for output from 1
               for type = (aref types position)
               for slot = (pcase type ('lws 0) ('mws 1) ('cws 2) (_ nil))
               for ideal = (pcase type
                             ('lws (plist-get params :lws-ideal))
                             ('mws (plist-get params :mws-ideal))
                             ('cws (plist-get params :cws-ideal))
                             (_ 0))
               do
               (let ((adjustment 0))
                 (when slot
                   (cl-incf (aref indices slot))
                   (let ((share (aref shares slot)))
                     (setq adjustment
                           (+ (car share)
                              (if (< (aref indices slot) (cdr share))
                                  1 0)))))
                 (aset pixels output
                       (max 0 (if stretch-p
                                  (+ ideal adjustment)
                                (- ideal adjustment))))))
      pixels)))

(defun ekp--line-max-pixel (para start end hyphen-p)
  "Return DP-consistent maximum stretched pixel width for PARA START..END."
  (let* ((mx (ekp-para-max-prefixs para))
         (ip (ekp-para-ideal-prefixs para))
         (gi (aref (ekp-para-glue-ideals para) start))
         (gs (aref (ekp-para-glue-stretches para) start))
         (raw-ideal (- (aref ip end) (aref ip start) gi))
         (space-w (ekp--line-stripped-space-pixel
                   raw-ideal start end
                   (ekp-para-lead-spaces para)
                   (ekp-para-trail-spaces para))))
    (+ (- (aref mx end) (aref mx start) (+ gi gs) space-w)
       (if hyphen-p (ekp-para-hyphen-pixel para) 0))))

(defun ekp--compute-one-line-glues
    (para start end line-index line-pixel rest line-gaps is-last)
  "Compute the glue vector for one line START..END of PARA."
  (let* ((types (ekp-para-glues-types para))
         (params (ekp-para-glue-params para))
         (alignment (or (plist-get params :alignment) 'justify))
         (ragged (not (eq alignment 'justify)))
         (hyphen-p (ekp--hyphenate-p
                    (ekp-para-hyphen-positions para) (1- end)))
         (line-spec (ekp--line-spec para line-index line-pixel))
         (line-indent (car line-spec))
         (eff-pixel (+ (cdr line-spec)
                       (if hyphen-p
                           (ekp-para-hyphen-protrude para)
                         (aref (ekp-para-tail-protrudes para) end))))
         (ideal-pixel (ekp--line-ideal-pixel para start end))
         (max-pixel (ekp--line-max-pixel para start end hyphen-p))
         (glue-vector
          (cond
           ((= 1 (- end start))
            (vector 0 (max 0 (- eff-pixel ideal-pixel))))
           ((or is-last ragged)
            (ekp--fixed-line-glues
             para types start end nil (max 0 (- eff-pixel ideal-pixel))))
           ((< max-pixel eff-pixel)
            (let ((cap (and line-gaps
                            (+ (* (nth 0 line-gaps)
                                  (plist-get params :lws-stretch))
                               (* (nth 1 line-gaps)
                                  (plist-get params :mws-stretch))
                               (* (nth 2 line-gaps)
                                  (plist-get params :cws-stretch))))))
              (if (and cap (> cap 0))
                  (ekp--adjusted-line-glues
                   para types start end rest line-gaps t)
                (ekp--fixed-line-glues
                 para types start end t (max 0 (- eff-pixel max-pixel))))))
           (t
            (ekp--adjusted-line-glues para types start end rest line-gaps)))))
    (when (and ragged (>= (length glue-vector) 2)
               (memq alignment '(center ragged-left)))
      (let* ((last (1- (length glue-vector)))
             (filler (aref glue-vector last))
             (lead (if (eq alignment 'center) (/ filler 2) filler)))
        (aset glue-vector 0 lead)
        (aset glue-vector last
              (if (eq alignment 'center) (- filler lead) 0))))
    (when (> line-indent 0)
      (aset glue-vector 0 (+ (aref glue-vector 0) line-indent)))
    glue-vector))

(defun ekp--line-glues-from-data
    (para line-pixel dp &optional previous-lines common)
  "Compute glue vectors from prepared PARA at LINE-PIXEL using DP.
Reuse COMMON entries from PREVIOUS-LINES when provided."
  (let* ((boxes-num (length (ekp-para-boxes para)))
         (breaks (plist-get dp :breaks))
         (lines-rests (plist-get dp :rests))
         (lines-gaps (plist-get dp :gaps))
         (line-glues (make-vector (length breaks) nil))
         (start (if (> (or common 0) 0) (nth (1- common) breaks) 0)))
    (dotimes (index (or common 0))
      (aset line-glues index
            (ekp-layout-line-glues (aref previous-lines index))))
    (cl-loop for i from (or common 0) below (length breaks) do
      (let ((end (nth i breaks)))
        (aset line-glues i
              (ekp--compute-one-line-glues
               para start end i line-pixel
               (nth i lines-rests) (nth i lines-gaps)
               (>= end boxes-num)))
        (setq start end)))
    line-glues))

;;;; Semantic Layout Plans

(defun ekp--strip-line-spaces (line-boxes line-glues
                                          &optional strip-leading strip-trailing)
  "Strip leading/trailing space boxes from LINE-BOXES based on flags.
Returns (kept-boxes kept-glues nlead ntrail)."
  (let ((boxes (append line-boxes nil))
        (glues (append line-glues nil))
        (nlead 0) (ntrail 0))
    (when (> (length boxes) 0)
      (when strip-trailing
        (while (and boxes (ekp--box-space-p (car (last boxes))))
          (setq ntrail (1+ ntrail)
                boxes (butlast boxes))
          (when (> (length glues) 1)
            (setq glues (append (butlast (butlast glues)) (last glues))))))
      (when strip-leading
        (while (and boxes (ekp--box-space-p (car boxes)))
          (setq nlead (1+ nlead)
                boxes (cdr boxes))
          (when (> (length glues) 1)
            (setq glues (cons (car glues) (cddr glues)))))))
    (list boxes glues nlead ntrail)))

(defun ekp--layout-line-gaps
    (para offsets naturals box-start box-end glues)
  "Build semantic gaps for one line of PARA."
  (let ((types (ekp-para-glues-types para))
        (glue-index 1)
        gaps)
    (cl-loop for right from (1+ box-start) below box-end do
             (let* ((left (1- right))
                    (source-start (cdr (aref offsets left)))
                    (source-end (car (aref offsets right)))
                    (natural (aref naturals right))
                    (target (aref glues glue-index)))
               (when (or (< source-start source-end) (> target 0))
                 (push (ekp-layout-gap--create
                        :kind (aref types right)
                        :left-box left
                        :right-box right
                        :source-start source-start
                        :source-end source-end
                        :natural-pixel natural
                        :target-pixel target)
                       gaps))
               (setq glue-index (1+ glue-index))))
    (vconcat (nreverse gaps))))

(defun ekp--layout-line-signature (line)
  "Return the stable layout signature for LINE."
  (list (ekp-layout-line-source-start line)
        (ekp-layout-line-source-end line)
        (ekp-layout-line-break-kind line)
        (append (ekp-layout-line-glues line) nil)))

(defun ekp--layout-break-kind (string line next-line)
  "Classify the visual break from LINE to NEXT-LINE in STRING."
  (cond
   ((ekp-layout-line-hyphen-p line) 'hyphen)
   ((string-blank-p
     (substring string
                (ekp-layout-line-source-end line)
                (ekp-layout-line-source-start next-line)))
    'space)
   (t 'cjk)))

(defun ekp--finalize-layout-breaks (string lines)
  "Add source break ranges, kinds, and signatures to LINES for STRING."
  (dotimes (i (length lines))
    (let* ((line (aref lines i))
           (next (and (< i (1- (length lines))) (aref lines (1+ i))))
           (start (ekp-layout-line-source-end line))
           (end (if next (ekp-layout-line-source-start next) start)))
      (setf (ekp-layout-line-break-source-start line) start
            (ekp-layout-line-break-source-end line) end
            (ekp-layout-line-break-kind line)
            (and next (ekp--layout-break-kind string line next))
            (ekp-layout-line-signature line)
            (ekp--layout-line-signature line))))
  lines)

(defun ekp--make-layout-line
    (para offsets naturals index start end line-glues last-line-p)
  "Build one semantic layout line from PARA's DP slice START through END."
  (let* ((boxes (ekp-para-boxes para))
         (stripped (ekp--strip-line-spaces
                    (cl-subseq boxes start end) line-glues
                    (> index 0) t))
         (kept (nth 0 stripped))
         (glues (vconcat (nth 1 stripped)))
         (box-start (+ start (nth 2 stripped)))
         (box-end (+ box-start (length kept)))
         (hyphen-p (and (not last-line-p)
                        (ekp--hyphenate-p
                         (ekp-para-hyphen-positions para) (1- end)))))
    (when kept
      (ekp-layout-line--create
       :index index :box-start box-start :box-end box-end
       :source-start (car (aref offsets box-start))
       :source-end (cdr (aref offsets (1- box-end)))
       :glues glues
       :gaps (ekp--layout-line-gaps
              para offsets naturals box-start box-end glues)
       :leading-pixel (aref glues 0)
       :trailing-pixel (aref glues (1- (length glues)))
       :hyphen-p hyphen-p))))

(defun ekp--common-layout-line-count (previous breaks stable)
  "Return the break prefix shared by PREVIOUS and BREAKS before STABLE."
  (let ((lines (and previous (ekp-layout-plan-lines previous)))
        (count 0))
    (while (and lines
                (< count (length lines))
                (< count (length breaks))
                (<= (ekp-layout-line-box-end (aref lines count)) stable)
                (= (ekp-layout-line-box-end (aref lines count))
                   (nth count breaks)))
      (cl-incf count))
    count))

(defun ekp--layout-context-snapshot (line-pixel)
  "Return every non-text input to a plan at LINE-PIXEL."
  (ekp--copy-layout-context-value
   (list (ekp--dp-key line-pixel)
         (ekp--width-context)
         ekp-latin-lang
         ekp-alignment
         ekp-ragged-stretch-pixel
         (and ekp-protrusion ekp-protrusion-ratios)
         ekp-parshape
         ekp-first-line-indent
         (ekp--policy-signature)
         (ekp--spacing-signature))))

(defun ekp--layout-plan-from-para
    (string line-pixel para dp &optional previous stable)
  "Build STRING's LINE-PIXEL plan from PARA and DP.
Reuse PREVIOUS lines that end before STABLE when both are non-nil."
  (let* ((boxes (ekp-para-boxes para))
         (offsets (or (ekp-para-box-offsets-memo para)
                      (setf (ekp-para-box-offsets-memo para)
                            (ekp--box-offsets string (append boxes nil)))))
         (naturals (ekp--gap-natural-pixels para offsets))
         (breaks (plist-get dp :breaks))
         (previous-lines (and previous (ekp-layout-plan-lines previous)))
         (common (if previous
                     (ekp--common-layout-line-count
                      previous breaks stable)
                   0))
         (line-glues (ekp--line-glues-from-data
                      para line-pixel dp previous-lines common))
         (start (if (> common 0) (nth (1- common) breaks) 0))
         (lines (reverse
                 (cl-subseq (append previous-lines nil) 0 common))))
    (cl-loop for i from common below (length breaks) do
      (let* ((end (nth i breaks))
             (line (ekp--make-layout-line
                    para offsets naturals i start end (aref line-glues i)
                    (= i (1- (length breaks))))))
        (when line (push line lines))
        (setq start end)))
    (setq lines (ekp--finalize-layout-breaks
                 string (vconcat (nreverse lines))))
    (ekp-layout-plan--create
     :string string :line-pixel line-pixel
     :context (ekp--layout-context-snapshot line-pixel)
     :para para :boxes boxes :offsets offsets :lines lines)))

(defun ekp-layout-plan (string line-pixel)
  "Return a semantic KP layout plan for STRING at LINE-PIXEL.
The plan records source offsets, glue targets, breaks, indentation,
and discretionary hyphens without choosing a display representation."
  (let ((ekp--policy-measure line-pixel)
        (source (ekp--clean-private-policy-source string)))
    (if (ekp--natural-overlong-token-p string line-pixel)
        (ekp-layout-plan--create
         :string source :line-pixel line-pixel
         :context (ekp--layout-context-snapshot line-pixel)
         :para nil :boxes [] :offsets [] :lines []
         :state 'natural :reason 'overlong-token)
      (let* ((para (ekp--get-para string))
             (dp (ekp--dp-cache-para para line-pixel))
             (key (ekp--layout-context-snapshot line-pixel))
             (cache (or (ekp-para-layout-plan-cache para)
                        (setf (ekp-para-layout-plan-cache para)
                              (make-hash-table :test 'equal :size 8))))
             (hit (gethash key cache)))
        (if hit
            (ekp--copy-layout-plan-for-consumer hit)
          (when (>= (hash-table-count cache) 8)
            (clrhash cache))
          (let ((plan (ekp--layout-plan-from-para
                       source line-pixel para dp)))
            (puthash key plan cache)
            (ekp--copy-layout-plan-for-consumer plan)))))))

(defun ekp--layout-plan-append (previous string line-pixel)
  "Return STRING's exact append plan by extending PREVIOUS, or nil.
Only property-free, context-stable 1D layouts take this fast path."
  (let ((old-para (and previous (ekp-layout-plan-para previous)))
        (ekp--policy-measure line-pixel))
    (when (and old-para
               (null (ekp-para-resolved-policies old-para))
               (not (ekp--natural-overlong-token-p string line-pixel))
               (equal (ekp-layout-plan-context previous)
                      (ekp--layout-context-snapshot line-pixel))
               (= ekp-looseness 0)
               (not ekp-parshape)
               (equal (ekp-para-glue-params old-para)
                      (ekp--glue-params-snapshot)))
      (when-let* ((append (ekp--append-para old-para string))
                  (para (car append))
                  (stable (cdr append))
                  ((null (ekp-para-resolved-policies para)))
                  (dp (ekp--dp-cache-append
                       para old-para stable line-pixel)))
        (ekp--layout-plan-from-para
         string line-pixel para dp previous stable)))))

;;;; Lossless String Rendering & Public Entry Points

(defconst ekp--layout-marker-properties
  '(ekp-glue ekp-soft-break ekp-soft-hyphen ekp-hidden ekp-justified)
  "Text properties owned by the lossless render/inversion protocol.")

(dolist (prop ekp--layout-marker-properties)
  (ekp--make-text-property-default-nonsticky prop))

(defun ekp--hide-string (string)
  "Return STRING marked `ekp-hidden' and displayed as nothing."
  (if (string-empty-p string)
      string
    (propertize string 'ekp-hidden t 'display "")))

(defun ekp--glue-cache-put (cache pixel value)
  "Store VALUE at PIXEL in bounded glue CACHE and return VALUE."
  (when (>= (hash-table-count cache) ekp--glue-string-cache-limit)
    (clrhash cache))
  (puthash pixel value cache))

(defun ekp--render-glue (pixel payload)
  "Render a glue of PIXEL width that replaced original text PAYLOAD."
  (cond
   ((and (= pixel 0) (string-empty-p payload)) "")
   ((<= pixel 0) (ekp--hide-string payload))
   ((string-empty-p payload)
    (or (gethash pixel ekp--glue-string-cache)
        (ekp--glue-cache-put
         ekp--glue-string-cache pixel
         (propertize " " 'display `(space :width (,pixel))
                     'ekp-glue payload))))
   ((and (string= payload " ") (null (object-intervals payload)))
    (or (gethash pixel ekp--glue-space-string-cache)
        (ekp--glue-cache-put
         ekp--glue-space-string-cache pixel
         (propertize " " 'display `(space :width (,pixel))
                     'ekp-glue payload))))
   (t (propertize " " 'display `(space :width (,pixel)) 'ekp-glue payload))))

(defun ekp--hyphen-for-box (box)
  "Return a hyphen string styled like the end of BOX."
  (let ((props (and (> (length box) 0)
                    (text-properties-at (1- (length box)) box))))
    (apply #'propertize "-" 'ekp-soft-hyphen t props)))

(defun ekp--render-layout-line-string (plan line)
  "Render LINE from PLAN using the reversible string marker protocol."
  (let* ((string (ekp-layout-plan-string plan))
         (boxes (ekp-layout-plan-boxes plan))
         (offsets (ekp-layout-plan-offsets plan))
         (start (ekp-layout-line-box-start line))
         (end (ekp-layout-line-box-end line))
         (glues (ekp-layout-line-glues line))
         parts)
    (cl-loop for box-index from start below end
             for glue-index from 0 do
             (push (ekp--render-glue
                    (aref glues glue-index)
                    (if (= box-index start) ""
                      (substring string
                                 (cdr (aref offsets (1- box-index)))
                                 (car (aref offsets box-index)))))
                   parts)
             (push (aref boxes box-index) parts))
    (when (ekp-layout-line-hyphen-p line)
      (push (ekp--hyphen-for-box (aref boxes (1- end))) parts))
    (push (ekp--render-glue (aref glues (1- (length glues))) "") parts)
    (apply #'concat (nreverse parts))))

(defun ekp--render-layout-string (plan)
  "Render PLAN as the public reversible justified string."
  (let* ((string (ekp-layout-plan-string plan))
         (lines (ekp-layout-plan-lines plan)))
    (cond
     ((eq (ekp-layout-plan-state plan) 'natural) string)
     ((= (length lines) 0) (ekp--hide-string string))
     (t
      (let ((parts (list (ekp--hide-string
                          (substring string 0
                                     (ekp-layout-line-source-start
                                      (aref lines 0)))))))
        (dotimes (i (length lines))
          (let ((line (aref lines i)))
            (when (> i 0)
              (let ((prev (aref lines (1- i))))
                (push (propertize
                       "\n" 'ekp-soft-break
                       (substring string
                                  (ekp-layout-line-source-end prev)
                                  (ekp-layout-line-source-start line)))
                      parts)))
            (push (ekp--render-layout-line-string plan line) parts)))
        (let ((last (aref lines (1- (length lines)))))
          (push (ekp--hide-string
                 (substring string (ekp-layout-line-source-end last)))
                parts))
        (apply #'concat (nreverse parts)))))))

(defun ekp--pixel-justify (string line-pixel)
  "Justify single-paragraph STRING to LINE-PIXEL, with render caching."
  (if (ekp--natural-overlong-token-p string line-pixel)
      string
    (let* ((ekp--policy-measure line-pixel)
           (para (ekp--get-para string))
           (dp (ekp--dp-data string line-pixel))
           (hit (plist-get dp :rendered)))
      (or hit
          (let ((rendered (ekp--render-layout-string
                           (ekp-layout-plan string line-pixel)))
                (cache (ekp-para-dp-cache para)))
            (when (<= (hash-table-count cache) 64)
              (puthash (ekp--dp-key line-pixel)
                       (plist-put dp :rendered rendered) cache))
            rendered)))))

(defun ekp-pixel-justify (string line-pixel)
  "Justify multiline STRING to LINE-PIXEL pixels.
Each newline-separated segment is treated as one paragraph.
When the C module is available, paragraphs are computed in parallel."
  (unless (stringp string)
    (signal 'wrong-type-argument (list 'stringp string)))
  (ekp--validate-width line-pixel)
  (let* ((strs (split-string string "\n"))
         (non-blank-strs (cl-remove-if #'string-blank-p strs))
         (use-batch (and (ekp--c-available-p)
                         (fboundp 'ekp-c-break-batch)
                         (> (length non-blank-strs) 1))))
    (when use-batch
      (ekp--dp-cache-batch non-blank-strs line-pixel))
    (mapconcat (lambda (str)
                 (if (string-blank-p str)
                     ""
                   (ekp--pixel-justify str line-pixel)))
               strs "\n")))

;;;; Optimal Width Search

(defun ekp--compute-avg-cost (strings pixel)
  "Compute average cost for STRINGS at PIXEL width."
  (when (and (ekp--c-available-p) (fboundp 'ekp-c-break-batch))
    (let ((non-blank (cl-remove-if #'string-blank-p strings)))
      (when (> (length non-blank) 1)
        (ekp--dp-cache-batch non-blank pixel))))
  (let ((total-cost 0)
        (count 0))
    (dolist (s strings)
      (unless (string-blank-p s)
        (cl-incf total-cost (abs (ekp--total-cost s pixel)))
        (cl-incf count)))
    (if (> count 0)
        (/ (float total-cost) count)
      most-positive-fixnum)))

(defun ekp--ternary-search-optimal-width (strings min-pixel max-pixel)
  "Find the optimal width for STRINGS in [MIN-PIXEL, MAX-PIXEL]."
  (let ((lo min-pixel)
        (hi max-pixel))
    (while (> (- hi lo) 2)
      (let* ((mid1 (+ lo (/ (- hi lo) 3)))
             (mid2 (- hi (/ (- hi lo) 3)))
             (cost1 (ekp--compute-avg-cost strings mid1))
             (cost2 (ekp--compute-avg-cost strings mid2)))
        (if (< cost1 cost2)
            (setq hi mid2)
          (setq lo mid1))))
    (let* ((center (/ (+ lo hi) 2))
           (best-pixel nil)
           (best-cost nil))
      (cl-loop for p from (max min-pixel (- center 3))
               to (min max-pixel (+ center 3))
               for cost = (ekp--compute-avg-cost strings p)
               when (or (null best-cost) (< cost best-cost))
               do (setq best-cost cost best-pixel p))
      best-pixel)))

(defun ekp-pixel-range-justify (string min-pixel max-pixel)
  "Find optimal width for STRING between MIN-PIXEL and MAX-PIXEL.
Returns (justified-text . optimal-pixel)."
  (unless (stringp string)
    (signal 'wrong-type-argument (list 'stringp string)))
  (ekp--validate-width min-pixel)
  (ekp--validate-width max-pixel)
  (when (> min-pixel max-pixel)
    (user-error "Min-pixel (%d) must be <= max-pixel (%d)"
                min-pixel max-pixel))
  (let* ((strings (split-string string "\n"))
         (_ (dolist (s strings)
              (unless (string-blank-p s)
                (ekp--get-para s))))
         (best-pixel (ekp--ternary-search-optimal-width
                      strings min-pixel max-pixel)))
    (cons (ekp-pixel-justify string best-pixel) best-pixel)))

(provide 'ekp-layout)

;;; ekp-layout.el ends here
