;;; ebox-inline.el --- Inline formatting, line breaking, and part slicing -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Geometry and paragraph records (`ebox-geo', `ebox-para'), display-unit
;; measurement, inline piece construction, kinsoku line breaking via
;; `ebox-text-metrics', and pixel-exact string/part slicing utilities.

;;; Code:

(require 'cl-lib)
(require 'ebox-text-metrics)
(require 'ebox-measure)
(require 'ebox-emoji)
(require 'ebox-node)
(require 'ebox-node-style)

;;;; Geometry and paragraph records

(ebox--defstruct (ebox-geo (:constructor ebox-geo--make) (:copier nil))
  "Resolved box metrics and content items of one laid-out node."
  (ml 0) (mr 0) (mt 0) (mb 0) (bl 0) (br 0) (pl 0) (pr 0) (pt 0) (pb 0)
  (bw 0) (bh 0) (cw 0) (vh 0) (ch 0) (scroll 0)
  items (n 0) stack kind gap iused nat)

(defmacro ebox--do-items (spec &rest body)
  "Bind (VAR GEO) to each of GEO's N items in order and run BODY.
Stacked items are a chunked sequence; other layouts keep a vector."
  (declare (indent 1))
  (let ((items (make-symbol "items")) (i (make-symbol "i")))
    `(let ((,items (ebox-geo-items ,(cadr spec))))
       (if (recordp ,items)
           (ebox--seq-do (,(car spec) ,items) ,@body)
         (dotimes (,i (ebox-geo-n ,(cadr spec)))
           (let ((,(car spec) (aref ,items ,i)))
             ,@body))))))

(defsubst ebox--set-items (geo items)
  "Store vector ITEMS as GEO's unstacked items."
  (dotimes (i (length items))
    (let ((item (aref items i)))
      (when (ebox-node-p item) (setf (ebox-node-irun item) nil))))
  (setf (ebox-geo-items geo) items
        (ebox-geo-n geo) (length items)))

(ebox--defstruct (ebox-para (:constructor ebox-para--make) (:copier nil))
  "Anonymous paragraph of inline nodes inside one block owner."
  owner nodes (x 0) (y 0) (w 0) (h 0) lines run (pos 0) pieces key)

(defvar ebox--decorate-function nil
  "Function of NODE, LINE and FRESH returning LINE with interaction properties.
FRESH non-nil means LINE is a new string the function may modify.")

(defvar ebox--old-items nil
  "Items of the layout `ebox--do-layout' is replacing, for reuse.")

(defsubst ebox--item-h (item)
  "Return ITEM's height in lines."
  (if (ebox-para-p item) (ebox-para-h item) (ebox-node-h item)))

(defsubst ebox--item-w (item)
  "Return ITEM's width in pixels."
  (if (ebox-para-p item) (ebox-para-w item) (ebox-node-w item)))

(defsubst ebox--item-y (item)
  "Return ITEM's top line in its container's content box.
A stacked item stores its line relative to its run's offset."
  (if (ebox-para-p item)
      (let ((run (ebox-para-run item)))
        (if run (+ (ebox-para-y item) (ebox-run-dy run)) (ebox-para-y item)))
    (ebox--node-item-y item)))

(defun ebox--item-ref (item run pos old)
  "Record that stacked ITEM sits at POS of RUN.
An item arriving from OLD, another run, keeps its line."
  (if (ebox-para-p item)
      (progn
        (when (and old (not (eq old run)))
          (setf (ebox-para-y item)
                (+ (ebox-para-y item) (- (ebox-run-dy old) (ebox-run-dy run)))))
        (setf (ebox-para-run item) run (ebox-para-pos item) pos))
    (when (and old (not (eq old run)))
      (setf (ebox-node-y item)
            (+ (ebox-node-y item) (- (ebox-run-dy old) (ebox-run-dy run)))))
    (setf (ebox-node-irun item) run (ebox-node-ipos item) pos)))

(defun ebox--item-run (item)
  "Return the run holding stacked ITEM, or nil."
  (if (ebox-para-p item) (ebox-para-run item) (ebox-node-irun item)))

(defun ebox--item-pos (item)
  "Return stacked ITEM's position in its run."
  (if (ebox-para-p item) (ebox-para-pos item) (ebox-node-ipos item)))

(defun ebox--release-items (items)
  "Detach the stacked ITEMS sequence's items from their runs."
  (when (recordp items)
    (ebox--seq-do (item items)
      (if (ebox-para-p item)
          (setf (ebox-para-run item) nil)
        (setf (ebox-node-irun item) nil)))))

(defsubst ebox--item-x (item)
  "Return ITEM's left pixel in its container's content box."
  (if (ebox-para-p item) (ebox-para-x item) (ebox-node-x item)))

(defun ebox--reset-geo (geo)
  "Return GEO with every field restored to its initial value."
  (setf (ebox-geo-ml geo) 0 (ebox-geo-mr geo) 0 (ebox-geo-mt geo) 0 (ebox-geo-mb geo) 0
        (ebox-geo-bl geo) 0 (ebox-geo-br geo) 0 (ebox-geo-pl geo) 0 (ebox-geo-pr geo) 0
        (ebox-geo-pt geo) 0 (ebox-geo-pb geo) 0 (ebox-geo-bw geo) 0 (ebox-geo-bh geo) 0
        (ebox-geo-cw geo) 0 (ebox-geo-vh geo) 0 (ebox-geo-ch geo) 0 (ebox-geo-scroll geo) 0
        (ebox-geo-items geo) nil (ebox-geo-n geo) 0 (ebox-geo-stack geo) nil
        (ebox-geo-kind geo) nil (ebox-geo-gap geo) nil (ebox-geo-iused geo) nil
        (ebox-geo-nat geo) nil)
  geo)

(defun ebox--box-metrics (node cbw &optional reuse)
  "Return a geometry record of NODE's edges against CBW pixels.
The record is fresh unless REUSE, a geometry record, is given to reset."
  (let* ((cs (ebox-node-cs node))
         (geo (if reuse (ebox--reset-geo reuse) (ebox-geo--make))))
    (if (eq (ebox-node-tag node) 'text)
        geo
      (setf (ebox-geo-ml geo) (max 0 (or (ebox--px (ebox-cs-ml cs) cs cbw) 0))
            (ebox-geo-mr geo) (max 0 (or (ebox--px (ebox-cs-mr cs) cs cbw) 0))
            (ebox-geo-pl geo) (max 0 (or (ebox--px (ebox-cs-pl cs) cs cbw) 0))
            (ebox-geo-pr geo) (max 0 (or (ebox--px (ebox-cs-pr cs) cs cbw) 0))
            (ebox-geo-mt geo) (max 0 (or (ebox--lines (ebox-cs-mt cs) cs nil) 0))
            (ebox-geo-mb geo) (max 0 (or (ebox--lines (ebox-cs-mb cs) cs nil) 0))
            (ebox-geo-pt geo) (or (ebox--pad-lines (ebox-cs-pt cs)) 0)
            (ebox-geo-pb geo) (or (ebox--pad-lines (ebox-cs-pb cs)) 0)
            (ebox-geo-bl geo) (ebox-cs-bl cs)
            (ebox-geo-br geo) (ebox-cs-br cs))
      geo)))

(defsubst ebox--h-extras (geo)
  "Return horizontal border and padding pixels of GEO."
  (+ (ebox-geo-bl geo) (ebox-geo-br geo) (ebox-geo-pl geo) (ebox-geo-pr geo)))

(defsubst ebox--h-margins (geo)
  "Return horizontal margin pixels of GEO."
  (+ (ebox-geo-ml geo) (ebox-geo-mr geo)))

(defsubst ebox--hpx (spec cs cbw)
  "Return horizontal edge SPEC of CS in pixels against CBW, at least 0."
  (max 0 (or (ebox--px spec cs cbw) 0)))

(defun ebox--node-h-extras (node cbw)
  "Return NODE's horizontal border and padding pixels against CBW."
  (if (eq (ebox-node-tag node) 'text) 0
    (let ((cs (ebox-node-cs node)))
      (+ (ebox-cs-bl cs) (ebox-cs-br cs)
         (ebox--hpx (ebox-cs-pl cs) cs cbw) (ebox--hpx (ebox-cs-pr cs) cs cbw)))))

(defun ebox--node-h-margins (node cbw)
  "Return NODE's horizontal margin pixels against CBW."
  (if (eq (ebox-node-tag node) 'text) 0
    (let ((cs (ebox-node-cs node)))
      (+ (ebox--hpx (ebox-cs-ml cs) cs cbw) (ebox--hpx (ebox-cs-mr cs) cs cbw)))))

(defun ebox--inline-p (node)
  "Return non-nil when NODE participates in inline formatting."
  (or (eq (ebox-node-tag node) 'text)
      (and (eq (ebox-node-tag node) 'box)
           (eq (ebox-cs-outer (ebox-node-cs node)) 'inline)
           (let ((ok t))
             (ebox--do-kids (child node)
               (unless (or (ebox--abs-p child) (ebox--inline-p child))
                 (setq ok nil)))
             ok))))

(defun ebox--flow-groups (node)
  "Return NODE's in-flow children grouped as nodes and inline lists."
  (let (groups run)
    (ebox--do-kids (child node)
      (cond ((ebox--abs-p child) nil)
            ((ebox--inline-p child) (push child run))
            (t (when run (push (nreverse run) groups) (setq run nil))
               (push child groups))))
    (when run (push (nreverse run) groups))
    (nreverse groups)))

;;;; Face helpers and pixel-exact part slicing

(defvar ebox--part-widths (make-hash-table :test 'eq :weakness 'key)
  "Pixel widths of composed part strings, which are shared and immutable.")

(defun ebox--border-face (color)
  "Return the side border face for COLOR."
  (ebox--intern-face (list :background (if (eq color 'default) "gray50" color))))

(defun ebox--face-attribute (face key)
  "Return the value of KEY that FACE, a face plist or a list of them, sets.
The first plist that sets KEY wins, as in Emacs face merging."
  (cond ((keywordp (car-safe face)) (plist-get face key))
        ((consp face) (let (value) (while (and face (not value))
                                     (setq value (ebox--face-attribute (pop face) key)))
                           value))))

(defun ebox--face-background (face)
  "Return the background color that FACE, a face plist or a list of them, sets."
  (cond ((keywordp (car-safe face)) (plist-get face :background))
        ((consp face) (let (bg) (while (and face (not bg))
                                  (setq bg (ebox--face-background (pop face))))
                           bg))))

(defun ebox--px-cut-plain-run (string x pos px run-end face)
  "Walk plain characters of STRING from POS to RUN-END at PX toward X.
Return `(DONE POS PX &optional NEXT W)' where DONE is non-nil when hit."
  (let ((len (length string)) result)
    (while (and (not result) (< pos run-end))
      (if (>= px x)
          (setq result (list t pos px))
        (let* ((next (ebox--tm-cluster-end string pos len))
               (w (if (= next (1+ pos))
                      (ebox--char-width (aref string pos) face)
                    (ebox--measure-raw (substring string pos next)))))
          (if (> (+ px w) x)
              (setq result (list t pos px next w))
            (setq px (+ px w) pos next)))))
    (or result (list nil pos px))))

(defun ebox--px-cut (string x pos px)
  "Find the display unit of STRING holding pixel X, walking from POS at PX.
Return (POS PX) when a unit starts at or after X, (POS PX NEXT W) when the
unit from POS to NEXT, W pixels wide, straddles X, or (LEN PX) when STRING
ends first."
  (let ((len (length string)) result)
    (while (and (not result) (< pos len))
      (if (>= px x)
          (setq result (list pos px))
        (let ((display (get-text-property pos 'display string)))
          (if display
              (let* ((space (ebox--fixed-space-width display))
                     (next (or (next-single-property-change pos 'display string)
                               len))
                     (w (or space (ebox--display-width string pos next))))
                (if (> (+ px w) x)
                    (setq result (list pos px next w))
                  (setq px (+ px w) pos next)))
            (let* ((face (get-text-property pos 'face string))
                   (run-end (next-property-change pos string len))
                   (step (ebox--px-cut-plain-run string x pos px run-end face)))
              (if (car step)
                  (setq result (cdr step))
                (setq pos (nth 1 step) px (nth 2 step))))))))
    (or result (list len px))))

(defun ebox--space-face-plist (plist)
  "Return face PLIST without `:family' or `:height' attributes."
  (if (not (or (plist-member plist :family)
               (plist-member plist :height)))
      plist
    (let (out)
      (while plist
        (let ((k (car plist)) (v (cadr plist)))
          (unless (memq k '(:family :height))
            (setq out (cons v (cons k out)))))
        (setq plist (cddr plist)))
      (nreverse out))))

(defun ebox--space-face (face)
  "Return FACE stripped of `:family' and `:height' for a blank pixel spacer."
  (cond
   ((null face) nil)
   ((keywordp (car-safe face)) (ebox--space-face-plist face))
   ((consp face)
    (let ((changed nil) (items nil))
      (dolist (item face)
        (let ((clean (if (and (consp item) (keywordp (car item)))
                         (ebox--space-face-plist item)
                       item)))
          (unless (eq clean item) (setq changed t))
          (when clean (push clean items))))
      (if changed (nreverse items) face)))
   (t face)))

(defun ebox--unit-space (width string pos &optional offset)
  "Return WIDTH pixels of STRING's unit at POS, starting OFFSET pixels in.
An image unit keeps the visible part as a slice, preserving display modifiers.
Any other unit becomes a space that keeps its text properties other than
`display', so a cut interactive or faced unit keeps its keymap and face."
  (let* ((props (and (< pos (length string)) (text-properties-at pos string)))
         (display (plist-get props 'display))
         (image (cond ((eq (car-safe display) 'image) display)
                      ((consp (car-safe display))
                       (if (eq (car-safe (cadr display)) 'image) (cadr display)
                         (assq 'image display)))))
         (slice (and image (not (eq image display))
                     (if (eq (car-safe (car display)) 'slice) (car display)
                       (assq 'slice display)))))
    (if (and image (> width 0)
             (or (null slice) (natnump (nth 1 slice))))
        (let* ((part (substring string pos (1+ pos)))
               (crop (list 'slice (+ (if slice (nth 1 slice) 0) (or offset 0))
                           (if slice (nth 2 slice) 0) width
                           (if slice (nth 4 slice) 1.0))))
          (put-text-property
           0 1 'display
           (cond ((eq image display) (list crop image))
                 (slice (mapcar (lambda (item) (if (eq item slice) crop item)) display))
                 (t (cons crop display)))
           part)
          part)
      (let ((sface (ebox--space-face (plist-get props 'face))))
        (if (null (cl-loop for (key) on props by #'cddr
                           thereis (not (memq key '(display face)))))
            (ebox--space width sface)
          (let ((space (copy-sequence (ebox--space width))))
            (unless (equal space "")
              (cl-loop for (key value) on props by #'cddr
                       unless (memq key '(display face))
                       do (put-text-property 0 1 key value space))
              (when sface
                (put-text-property 0 1 'face sface space)))
            space))))))

(defun ebox--cut-left (string x cut)
  "Return the part of STRING left of pixel X given its CUT at X."
  (pcase-let ((`(,pos ,px) cut))
    (if (< px x)
        (ebox--join (list (substring string 0 pos)
                          (ebox--unit-space (- x px) string pos)))
      (substring string 0 pos))))

(defun ebox--cut-right (string x cut)
  "Return the part of STRING right of pixel X given its CUT at X."
  (pcase-let ((`(,pos ,px ,next ,w) cut))
    (cond ((>= pos (length string)) "")
          (next (ebox--join (list (ebox--unit-space (- (+ px w) x) string pos
                                                    (- x px))
                                  (substring string next))))
          (t (substring string pos)))))

(defun ebox--split-at (string x)
  "Split composed STRING at pixel X; return (LEFT . RIGHT).
A unit straddling X is replaced by spaces of the two partial widths."
  (let ((cut (ebox--px-cut string x 0 0)))
    (cons (ebox--cut-left string x cut) (ebox--cut-right string x cut))))

;;;; Text units

(defun ebox--text-meas (node)
  "Return text NODE's measurement vector under its font and wrap mode."
  (let* ((cs (ebox-node-cs node))
         (fontface (ebox-cs-fontface cs))
         (wrap (ebox-cs-wrap cs))
         (text (ebox--node-display-text node))
         (m (ebox-node-meas node)))
    (if (and m (eq (aref m 0) fontface) (eq (aref m 1) text)
             (eq (aref m 2) ebox--width-epoch) (eq (aref m 3) wrap))
        m
      (unless m
        (setq m (make-vector 8 nil))
        (setf (ebox-node-meas node) m))
      (aset m 0 fontface) (aset m 1 text) (aset m 2 ebox--width-epoch) (aset m 3 wrap)
      (aset m 7 nil)
      (if (ebox--display-free-p text)
          (ebox--measure-runs m text fontface wrap)
        (ebox--measure-units m text (ebox--unit-vector text fontface) wrap))
      m)))

(defsubst ebox--word-step (word w ch wrap)
  "Return the unbreakable run width after a unit of width W starting with CH."
  (cond ((memq wrap '(none nowrap)) (+ word w))
        ((eq wrap 'char) w)
        ((memq ch '(?\s ?\t)) 0)
        ((ebox--tm-cjk-char-p ch) w)
        (t (+ word w))))

(defun ebox--measure-runs (m text face wrap)
  "Store MAXW, MINW and NEWLINE of display-free TEXT under FACE in M."
  (let* ((len (length text)) (pos 0) (run-end 0)
         run-face ascii wide
         (maxw 0) (minw 0) (line 0) (word 0) (newline nil))
    (while (< pos len)
      (when (>= pos run-end)
        (let* ((own (get-text-property pos 'face text))
               (table (ebox--face-table
                       (setq run-face (if own (ebox--merge-face own face) face)))))
          (setq run-end (or (next-single-property-change pos 'face text len) len)
                ascii (car table) wide (cdr table))))
      (let* ((ch (aref text pos))
             (next (if (and (< ch 128)
                            (or (= (1+ pos) len) (< (aref text (1+ pos)) 128)))
                       (1+ pos)
                     (ebox--tm-cluster-end text pos len)))
             (w (if (= next (1+ pos))
                    (or (if (< ch 128) (aref ascii ch) (gethash ch wide))
                        (ebox--char-width ch run-face))
                  (ebox--cluster-width text pos next run-face))))
        (if (eq ch ?\n)
            (setq maxw (max maxw line) line 0 word 0 newline t)
          (setq line (+ line w)
                word (ebox--word-step word w ch wrap)
                minw (max minw word)))
        (setq pos next)))
    (aset m 4 (max maxw line))
    (aset m 5 minw)
    (aset m 6 newline)))

(defun ebox--measure-units (m text units wrap)
  "Store TEXT's widths from its unit vector UNITS under WRAP in M."
  (let ((maxw 0) (minw 0) (line 0) (word 0) (newline nil)
        (i 0) (n (length units)) (start 0))
    (while (< i n)
      (let ((ch (aref text start)) (w (aref units (1+ i))))
        (if (eq ch ?\n)
            (setq maxw (max maxw line) line 0 word 0 newline t)
          (setq line (+ line w)
                word (ebox--word-step word w ch wrap)
                minw (max minw word))))
      (setq start (aref units i) i (+ i 3)))
    (aset m 4 (max maxw line))
    (aset m 5 minw)
    (aset m 6 newline)
    (aset m 7 units)))

(defun ebox--unit-kind (string unit)
  "Classify UNIT of STRING for line breaking."
  (or (nth 3 unit)
      (let ((ch (aref string (car unit))))
        (cond ((eq ch ?\n) 'newline)
              ((memq ch '(?\s ?\t)) 'space)
              ((ebox--tm-cjk-char-p ch) 'cjk)
              (t 'word)))))

(defun ebox--unit-vector (text face)
  "Return TEXT's display units under FACE as a flat [END WIDTH KIND ...]."
  (let* ((units (ebox--units text face))
         (v (make-vector (* 3 (length units)) nil))
         (i 0))
    (dolist (u units)
      (aset v i (nth 1 u))
      (aset v (+ i 1) (nth 2 u))
      (aset v (+ i 2) (ebox--unit-kind text u))
      (setq i (+ i 3)))
    v))

(defun ebox--text-unit-vector (node)
  "Return text NODE's cached unit vector."
  (let ((m (ebox--text-meas node)))
    (or (aref m 7)
        (aset m 7 (ebox--unit-vector (ebox--node-display-text node) (aref m 0))))))

;;;; Inline pieces and kinsoku line breaking

(defun ebox--run-face (node)
  "Return the face painted on NODE's text."
  (ebox-cs-face (ebox-node-cs node)))

(defun ebox--fit-glyphs (string text fontface)
  "Display STRING's clusters taller than the line in their fitted form."
  (let ((len (length text)) (pos 0) last)
    (while (and (< pos len)
                (setq pos (ebox--next-fit-candidate text pos)))
      (let* ((start (if (and (> pos 0)
                             (ebox--tm-extension-char-p (aref text pos)))
                        (1- pos)
                      pos))
             (end (ebox--tm-cluster-end text start len))
             (own (get-text-property start 'display text)))
        (if own
            (setq last own)
          (let* ((face (get-text-property start 'face text))
                 (cluster (substring-no-properties text start end))
                 (fit (ebox--fit cluster (if face (ebox--merge-face face fontface)
                                           fontface))))
            (when fit
              (let ((display (cadr fit))
                    (family (cddr fit)))
                (when display
                  (when (eq display last)
                    (setq display (ebox--display-twin display)))
                  (put-text-property start end 'display display string)
                  (setq last display))
                (when family
                  (add-face-text-property
                   start end (ebox--family-face family) nil string))))))
        (setq pos (max end (1+ pos)))))
    string))

(defun ebox--stamp-offsets (string span)
  "Put each character's index on STRING as `ebox-offset'; underline SPAN."
  (dotimes (i (length string))
    (put-text-property i (1+ i) 'ebox-offset i string))
  (when span
    (add-face-text-property (car span) (cdr span) '(:underline t) nil string))
  string)

(defvar ebox--node-handle-counter 0
  "Monotonic integer counter for `ebox-node' text-property handles.")

(defvar ebox--node-handles (make-hash-table :test #'eq :weakness 'key)
  "Weak-key map from live `ebox-node' records to integer handles.")

(defvar ebox--nodes-by-handle (make-hash-table :test #'eql :weakness 'value)
  "Weak-value map from integer handles back to live `ebox-node' records.")

(defun ebox--node-handle (node)
  "Return the opaque integer text-property handle for `ebox-node' NODE."
  (or (gethash node ebox--node-handles)
      (let ((id (cl-incf ebox--node-handle-counter)))
        (puthash node id ebox--node-handles)
        (puthash id node ebox--nodes-by-handle)
        id)))

(defun ebox--text-node-at (pos &optional object)
  "Return the live `ebox-node' stamped at POS in OBJECT (nil for current buffer)."
  (when-let* ((id (get-text-property pos 'ebox-node object)))
    (if (ebox-node-p id) id (gethash id ebox--nodes-by-handle))))

(defun ebox--decorate-text (text face node)
  "Return TEXT carrying FACE (after its own faces) and NODE ownership."
  (let ((string (copy-sequence text)) (len (length text)))
    (when (> len 0)
      (if (and face (ebox--plain-string-p text))
          (put-text-property 0 len 'face face string)
        (when face (add-face-text-property 0 len face t string)))
      (put-text-property 0 len 'ebox-node (ebox--node-handle node) string)
      (when (and (not noninteractive) (ebox--fit-candidate-string-p text))
        (ebox--fit-glyphs string text (ebox-cs-fontface (ebox-node-cs node)))))
    string))

(defun ebox--hidden-text (node)
  "Return hidden text NODE's characters displayed as blank space."
  (let* ((text (ebox--node-display-text node))
         (units (ebox--text-unit-vector node))
         (blank (substring-no-properties text))
         (i 0) (n (length units)) (start 0))
    (while (< i n)
      (let ((end (aref units i)))
        (unless (eq (aref text start) ?\n)
          (put-text-property start end 'display
                             (list 'space :width (list (aref units (1+ i))))
                             blank))
        (setq start end i (+ i 3))))
    blank))

(defun ebox--push-pad (pieces width face)
  "Push a pad piece WIDTH pixels wide painted with FACE onto PIECES."
  (if (> width 0) (cons (cons (ebox--space width face) width) pieces) pieces))

(defun ebox--node-pieces (node pieces)
  "Push NODE's inline pieces onto PIECES in reverse order and return them."
  (let ((mark pieces))
    (cond
     ((ebox--abs-p node) nil)
     ((eq (ebox-node-tag node) 'text)
      (push (cons (if (ebox--hidden-p node)
                      (ebox--hidden-text node)
                    (let ((string (ebox--decorate-text (ebox--node-display-text node)
                                                       (ebox--run-face node) node))
                          (editing (and ebox--editing (assq node ebox--editing))))
                      (if editing (ebox--stamp-offsets string (cdr editing)) string)))
                  node)
            pieces))
     (t
      (let* ((cs (ebox-node-cs node))
             (parent (ebox-node-parent node))
             (parent-face (and parent (ebox-cs-padface (ebox-node-cs parent))))
             (padface (ebox-cs-padface cs)))
        (setq pieces (ebox--push-pad pieces (ebox--hpx (ebox-cs-ml cs) cs 0) parent-face))
        (when (ebox-cs-blc cs)
          (setq pieces (ebox--push-pad pieces (ebox-cs-bl cs)
                                       (ebox--border-face (ebox-cs-blc cs)))))
        (setq pieces (ebox--push-pad pieces (ebox--hpx (ebox-cs-pl cs) cs 0) padface))
        (ebox--do-kids (child node) (setq pieces (ebox--node-pieces child pieces)))
        (setq pieces (ebox--push-pad pieces (ebox--hpx (ebox-cs-pr cs) cs 0) padface))
        (when (ebox-cs-brc cs)
          (setq pieces (ebox--push-pad pieces (ebox-cs-br cs)
                                       (ebox--border-face (ebox-cs-brc cs)))))
        (setq pieces (ebox--push-pad pieces (ebox--hpx (ebox-cs-mr cs) cs 0) parent-face)))))
    (when (and ebox--decorate-function
               (or (ebox-node-inter node)
                   (ebox--node-scopes-use-hover-p node)))
      (let ((cell pieces))
        (while (and cell (not (eq cell mark)))
          (setcar (car cell) (funcall ebox--decorate-function node (caar cell)))
          (setq cell (cdr cell)))))
    pieces))

(defun ebox--inline-key (node key)
  "Push the values NODE's inline pieces depend on onto KEY and return it."
  (let* ((cell (and ebox--editing (assq node ebox--editing)))
         (edit (and cell (or (cdr cell) t))))
    (setq key (cons (ebox-node-cs node)
                    (cons (ebox--node-display-text node)
                          (cons (ebox-node-inter node)
                                (cons edit key))))))
  (ebox--do-kids (kid node) (setq key (ebox--inline-key kid key)))
  key)

(defun ebox--para-pieces (nodes)
  "Return inline pieces for NODES as (STRING . SOURCE) in order.
SOURCE is the text node a string displays, or a pad's pixel width."
  (let (pieces)
    (dolist (node nodes) (setq pieces (ebox--node-pieces node pieces)))
    (nreverse pieces)))

(defun ebox--para-cached-pieces (para)
  "Return PARA's inline pieces, rebuilding them when an inline node changed."
  (let ((key (list ebox--width-epoch (ebox-node-cs (ebox-para-owner para)))))
    (dolist (node (ebox-para-nodes para)) (setq key (ebox--inline-key node key)))
    (let ((old (ebox-para-key para)) (new key))
      (while (and old new (eq (car old) (car new))) (setq old (cdr old) new (cdr new)))
      (if (and (null old) (null new) (ebox-para-pieces para))
          (ebox-para-pieces para)
        (setf (ebox-para-key para) key
              (ebox-para-pieces para) (ebox--para-pieces (ebox-para-nodes para)))))))

(defun ebox--piece-units (piece)
  "Return PIECE's unit vector."
  (let ((source (cdr piece)))
    (if (integerp source) (vector 1 source 'glue) (ebox--text-unit-vector source))))

(defun ebox--pieces-line-width (pieces)
  "Return the width of PIECES on one line, or nil when one has a newline."
  (let ((total 0))
    (catch 'newline
      (dolist (piece pieces total)
        (let ((source (cdr piece)))
          (setq total
                (+ total
                   (if (integerp source) source
                     (let ((m (ebox--text-meas source)))
                       (when (aref m 6) (throw 'newline nil))
                       (aref m 4))))))))))

(defun ebox--break-emit (pstr pbase uv from to w)
  "Slice units FROM..TO from PSTR/PBASE/UV into a `(STRING . W)' line."
  (let ((p 0) parts)
    (while (< from to)
      (while (>= from (aref pbase (1+ p))) (setq p (1+ p)))
      (let* ((base (aref pbase p))
             (end (min to (aref pbase (1+ p))))
             (s (aref pstr p))
             (cs (if (= from base) 0 (aref uv (* 3 (1- from)))))
             (ce (aref uv (* 3 (1- end)))))
        (push (if (and (= cs 0) (= ce (length s))) s (substring s cs ce)) parts)
        (setq from end)))
    (cons (ebox--join (nreverse parts)) w)))

(defun ebox--break-char-at (pstr pbase uv j)
  "Return the first character of unit J in PSTR/PBASE/UV."
  (let ((p 0))
    (while (>= j (aref pbase (1+ p))) (setq p (1+ p)))
    (aref (aref pstr p)
          (if (= j (aref pbase p)) 0 (aref uv (* 3 (1- j)))))))

(defun ebox--break-soft (pstr pbase uv ls n b)
  "Return the soft break index <= B obeying `ebox-text-metrics' kinsoku rules."
  (let ((tries 3) (orig b))
    (while (and (> tries 0) (> b ls) (< b n)
                (or (ebox--tm-kinsoku-no-start-p
                     (ebox--break-char-at pstr pbase uv b))
                    (ebox--tm-kinsoku-no-end-p
                     (ebox--break-char-at pstr pbase uv (1- b)))))
      (setq b (1- b) tries (1- tries))
      (while (and (> b ls)
                  (eq (aref uv (+ (* 3 b) 2)) 'word)
                  (eq (aref uv (+ (* 3 (1- b)) 2)) 'word))
        (setq b (1- b))))
    (if (and (> b ls) (not (eq (aref uv (+ (* 3 (1- b)) 2)) 'newline)))
        b
      orig)))

(defun ebox--break-span-width (uv from to)
  "Return total pixel width of units FROM..TO in UV."
  (let ((sum 0))
    (while (< from to)
      (setq sum (+ sum (aref uv (1+ (* 3 from)))) from (1+ from)))
    sum))

(defun ebox--break-long-word (pstr pbase uv ls i j cur width lines)
  "Break oversized word units I..J across WIDTH; return (LS CUR . LINES)."
  (while (< i j)
    (let ((cw (aref uv (1+ (* 3 i)))))
      (when (> (+ cur cw) width)
        (when (< ls i)
          (push (ebox--break-emit pstr pbase uv ls i cur) lines))
        (setq ls i cur 0))
      (setq cur (+ cur cw) i (1+ i))))
  (cons ls (cons cur lines)))

(defun ebox--break-lines (pieces width wrap clip)
  "Break PIECES into lines no wider than WIDTH under WRAP mode.
Return a list of (STRING . PIXELS).  Uses `ebox-text-metrics' kinsoku rules
to avoid prohibited line-start and line-end punctuation on soft breaks."
  (let* ((np (length pieces))
         (pstr (make-vector np nil))
         (pbase (make-vector (1+ np) 0))
         (n 0) (k 0) uvecs)
    (dolist (piece pieces)
      (let ((uvec (ebox--piece-units piece)))
        (aset pstr k (car piece))
        (aset pbase k n)
        (setq n (+ n (/ (length uvec) 3)) k (1+ k))
        (push uvec uvecs)))
    (aset pbase np n)
    (let ((uv (if (cdr uvecs) (apply #'vconcat (nreverse uvecs)) (or (car uvecs) [])))
          (nowrap (memq wrap '(none nowrap)))
          (char-mode (eq wrap 'char))
          (lines nil) (ls 0) (cur 0) (i 0) (newline-last t) (stop nil))
      (while (< i n)
        (let ((kind (aref uv (+ (* 3 i) 2))) (w (aref uv (1+ (* 3 i)))))
          (setq newline-last nil)
          (cond
           ((eq kind 'newline)
            (push (ebox--break-emit pstr pbase uv ls (or stop i) cur) lines)
            (setq i (1+ i) ls i cur 0 newline-last t stop nil))
           (nowrap
            (when (and clip (not stop) (> (+ cur w) width)) (setq stop i))
            (unless stop (setq cur (+ cur w)))
            (setq i (1+ i)))
           ((and (eq kind 'space) (not char-mode) (> (+ cur w) width))
            (when (< ls i) (push (ebox--break-emit pstr pbase uv ls i cur) lines))
            (setq i (1+ i) ls i cur 0))
           ((or char-mode (memq kind '(cjk glue space)))
            (when (> (+ cur w) width)
              (let* ((b (if char-mode i (ebox--break-soft pstr pbase uv ls n i)))
                     (moved (ebox--break-span-width uv b i)))
                (when (< ls b)
                  (push (ebox--break-emit pstr pbase uv ls b (- cur moved)) lines))
                (setq ls b cur moved)))
            (setq cur (+ cur w) i (1+ i)))
           (t
            (let ((j i) (run 0))
              (while (and (< j n) (eq (aref uv (+ (* 3 j) 2)) 'word))
                (setq run (+ run (aref uv (1+ (* 3 j)))) j (1+ j)))
              (cond
               ((> run width)
                (let ((res (ebox--break-long-word pstr pbase uv ls i j cur width lines)))
                  (setq ls (car res) cur (cadr res) lines (cddr res) i j)))
               ((<= (+ cur run) width)
                (setq cur (+ cur run) i j))
               (t
                (let* ((b (ebox--break-soft pstr pbase uv ls n i))
                       (moved (ebox--break-span-width uv b i)))
                  (when (< ls b)
                    (push (ebox--break-emit pstr pbase uv ls b (- cur moved)) lines))
                  (setq ls b cur (+ moved run) i j)))))))))
      (cond
       (stop (push (ebox--break-emit pstr pbase uv ls stop cur) lines))
       ((or (< ls n) newline-last (null lines))
        (push (ebox--break-emit pstr pbase uv ls n cur) lines)))
      (nreverse lines))))

;;;; Paragraph intrinsic widths and layout

(defun ebox--para-intrinsic (nodes)
  "Return (MIN . MAX) widths of an inline paragraph of NODES."
  (let ((minw 0) (maxw 0) (line 0))
    (cl-labels
        ((visit (node)
           (cond
            ((ebox--abs-p node) nil)
            ((eq (ebox-node-tag node) 'text)
             (let ((m (ebox--text-meas node)))
               (setq minw (max minw (aref m 5)))
               (if (not (aref m 6))
                   (setq line (+ line (aref m 4)))
                 (let* ((units (ebox--text-unit-vector node))
                        (i 0) (n (length units)))
                   (while (< i n)
                     (if (eq (aref units (+ i 2)) 'newline)
                         (setq maxw (max maxw line) line 0)
                       (setq line (+ line (aref units (1+ i)))))
                     (setq i (+ i 3)))))))
            (t
             (setq line (+ line (ebox--node-h-margins node 0)
                           (ebox--node-h-extras node 0)))
             (ebox--do-kids (child node) (visit child))))))
      (mapc #'visit nodes))
    (cons minw (max maxw line))))

(defun ebox--drop-dkids (node)
  "Forget NODE's pending dirty children and structural operations."
  (dolist (kid (ebox-node-dkids node))
    (setf (ebox-node-dirty kid) (logand (ebox-node-dirty kid) (lognot ebox--d-queued))))
  (setf (ebox-node-dkids node) nil
        (ebox-node-ops node) nil))

(defun ebox--clean-subtree (node)
  "Clear layout dirt below inline NODE after its paragraph relayout.
Absolutely positioned descendants stay dirty; their host lays them out."
  (ebox--drop-dkids node)
  (setf (ebox-node-dirty node) (logand (ebox-node-dirty node) ebox--d-queued))
  (ebox--do-kids (child node)
    (unless (ebox--abs-p child) (ebox--clean-subtree child))))

(defun ebox--para-of (geo node)
  "Return the paragraph of GEO containing inline NODE, or nil."
  (catch 'found
    (ebox--do-items (item geo)
      (when (and (ebox-para-p item)
                 (cl-some (lambda (n) (ebox-node-ancestor-p n node))
                          (ebox-para-nodes item)))
        (throw 'found item)))
    nil))

(defsubst ebox--align-left (align free)
  "Return the left offset of a line with FREE pixels under ALIGN."
  (pcase align
    ('center (/ (max 0 free) 2))
    ((or 'right 'end) (max 0 free))
    (_ 0)))

(defvar ebox-optimal-line-break-function)

(defun ebox--layout-para (para width)
  "Wrap PARA's inline nodes to WIDTH pixels and cache its lines."
  (let* ((owner (ebox-para-owner para))
         (cs (ebox-node-cs owner))
         (wrap (ebox-cs-wrap cs))
         (clip (eq (ebox-cs-overflow cs) 'hidden))
         (pieces (ebox--para-cached-pieces para))
         (padface (ebox-cs-padface cs))
         (align (ebox-cs-align cs))
         (one (ebox--pieces-line-width pieces))
         (old (ebox-para-lines para))
         lines)
    (if (and one (or (<= one width) (and (memq wrap '(none nowrap)) (not clip))))
        (let* ((free (- width one))
               (left (ebox--align-left align free))
               (strings (mapcar #'car pieces)))
          (unless (and (zerop left) (<= free 0))
            (setq strings (cons (ebox--space left padface)
                                (nconc strings (list (ebox--space (- free left) padface))))))
          (setq lines (if (and old (= (length old) 1)) old (make-vector 1 nil)))
          (aset lines 0 (if (> one width)
                            (car (ebox--split-at (ebox--join strings) width))
                          (ebox--join strings))))
      (let ((broken (or (and (eq wrap 'optimal)
                             (functionp ebox-optimal-line-break-function)
                             (funcall ebox-optimal-line-break-function
                                      pieces width align padface clip))
                        (ebox--break-lines pieces width
                                           (if (eq wrap 'optimal) 'word wrap)
                                           clip)))
            (i 0))
        (setq lines (make-vector (length broken) nil))
        (dolist (line broken)
          (let* ((free (- width (cdr line)))
                 (left (ebox--align-left align free)))
            (aset lines i
                  (if (and (zerop left) (<= free 0))
                      (if (< free 0) (car (ebox--split-at (car line) width)) (car line))
                    (ebox--join (list (ebox--space left padface) (car line)
                                      (ebox--space (- free left) padface)))))
            (setq i (1+ i))))))
    (setf (ebox-para-lines para) lines
          (ebox-para-w para) width
          (ebox-para-h para) (length lines))
    (dolist (node (ebox-para-nodes para)) (ebox--clean-subtree node))
    para))

(defun ebox--layout-para-items (node geo nodes)
  "Lay out NODES as NODE's single paragraph; return its height.
The paragraph NODE's previous layout held for the same NODES is reused."
  (let* ((old ebox--old-items)
         (prev (and (recordp old) (= (ebox-seq-n old) 1) (ebox--seq-ref old 0)))
         (para (and prev (ebox-para-p prev) (eq (ebox-para-owner prev) node)
                    (let ((a (ebox-para-nodes prev)) (b nodes))
                      (while (and a b (eq (car a) (car b))) (setq a (cdr a) b (cdr b)))
                      (and (null a) (null b)))
                    prev)))
    (if para
        (setf (ebox-para-x para) 0 (ebox-para-y para) 0)
      (setq para (ebox-para--make :owner node :nodes nodes)))
    (ebox--layout-para para (ebox-geo-cw geo))
    (if (eq para prev)
        (setf (ebox-run-dy (ebox-para-run para)) 0
              (ebox-geo-items geo) old (ebox-geo-n geo) 1)
      (ebox--release-items old)
      (setf (ebox-geo-items geo) (ebox--seq-build (list para) #'ebox--item-ref)
            (ebox-geo-n geo) 1))
    (setf (ebox-geo-stack geo) t
          (ebox-geo-kind geo) 'stack)
    (ebox-para-h para)))

(provide 'ebox-inline)

;;; ebox-inline.el ends here
