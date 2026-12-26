;;; ebox-writer.el --- Mount struct, line anchors, and incremental buffer writer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Defines the `ebox-mount' record, sparse line-start anchor markers for
;; O(lines per anchor) positioning, window/point tracking across edits, and
;; part-level incremental buffer diff writing with extending line-end faces.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-inline)
(require 'ebox-paint-backdrop)
(require 'ebox-paint)

;;;; Mount record and accessors

(ebox--defstruct (ebox-mount (:constructor ebox-mount--make) (:copier nil))
  "A retained root painted into a buffer."
  root buffer (anchors []) (lines 0) vw vh fixed-vw fixed-vh
  queued observer (flushes 0) report last-report anchored
  focus active hover hover-saved hover-cb hover-p session display-saved
  focus-anchor (focus-memory (make-hash-table :test #'eq :weakness 'key))
  (written (make-hash-table)) written-old tick canvas canvas-cookie
  fringe-canvas fringe-cookie canvas-dimmed last-line-overlay
  (keyboard-owner 'ebox) paint-target scope-cache occlusion-cache
  explicit-inherit)

(setq ebox--mount-paint-target-p-fn
      (lambda (mount)
        (and (ebox-mount-p mount) (ebox-mount-paint-target mount) t)))

(defvar-local ebox--buffer-mount nil
  "The mount painted into the current buffer, or nil.")

(defconst ebox--anchor-span 128
  "Target number of lines between two line anchors.")

(defun ebox-buffer-mount (&optional buffer-or-name)
  "Return the mount of BUFFER-OR-NAME (default current buffer), or nil."
  (let ((buffer (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (and (buffer-live-p buffer)
         (buffer-local-value 'ebox--buffer-mount buffer))))

(defun ebox-buffer-root (&optional buffer-or-name)
  "Return the root node mounted in BUFFER-OR-NAME, or nil."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (and mount (ebox-mount-root mount))))

(defun ebox--mount-of (node)
  "Return the live mount showing NODE's tree, or nil."
  (let ((mount (ebox-node-mount (ebox-node-root node))))
    (and (ebox-mount-p mount) (buffer-live-p (ebox-mount-buffer mount)) mount)))

(defun ebox-node-buffer (node)
  "Return the buffer showing NODE, or nil."
  (let ((mount (ebox--mount-of node)))
    (and mount (ebox-mount-buffer mount))))

;;;; Sparse line anchors

(defun ebox--add-anchor (mount line pos)
  "Record an anchor for LINE at POS in MOUNT."
  (let* ((anchors (ebox-mount-anchors mount))
         (i (or (cl-position-if (lambda (a) (> (car a) line)) anchors) (length anchors)))
         (marker (copy-marker pos)))
    (setf (ebox-mount-anchors mount)
          (vconcat (substring anchors 0 i) (vector (cons line marker)) (substring anchors i)))))

(defun ebox--goto-line (mount line)
  "Move point to the start of LINE in MOUNT's buffer."
  (let* ((anchors (ebox-mount-anchors mount))
         (lo 0) (hi (1- (length anchors))) best)
    (while (<= lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (car (aref anchors mid)) line)
            (setq best mid lo (1+ mid))
          (setq hi (1- mid)))))
    (if best
        (let ((anchor (aref anchors best)))
          (goto-char (cdr anchor))
          (forward-line (- line (car anchor)))
          (when (> (- line (car anchor)) (* 2 ebox--anchor-span))
            (ebox--add-anchor mount line (point))))
      (goto-char (point-min))
      (forward-line line)
      (when (> line (* 2 ebox--anchor-span))
        (ebox--add-anchor mount line (point))))))

(defun ebox--rebuild-anchors (mount)
  "Recreate MOUNT's anchors after its buffer was rewritten."
  (mapc (lambda (a) (set-marker (cdr a) nil)) (ebox-mount-anchors mount))
  (let (anchors (line 0))
    (save-excursion
      (goto-char (point-min))
      (while (and (< line (ebox-mount-lines mount)) (not (eobp)))
        (when (zerop (% line ebox--anchor-span))
          (push (cons line (copy-marker (point))) anchors))
        (forward-line 1)
        (setq line (1+ line))))
    (setf (ebox-mount-anchors mount) (vconcat (nreverse anchors)))))

(defun ebox--shift-anchors (mount start old new total)
  "Adjust MOUNT's anchors after replacing OLD lines at START with NEW.
TOTAL is the line count before the edit."
  (unless (= old new)
    (let* ((delta (- new old))
           (end (+ start old))
           (dead-from (if (and (= new 0) (< end total)) (1+ start) (+ start new)))
           (anchors (ebox-mount-anchors mount))
           (n (length anchors))
           (lo 0) (hi n) (dead nil))
      (while (< lo hi)
        (let ((mid (/ (+ lo hi) 2)))
          (if (< (car (aref anchors mid)) start) (setq lo (1+ mid)) (setq hi mid))))
      (while (< lo n)
        (let* ((anchor (aref anchors lo)) (line (car anchor)))
          (cond
           ((and (>= line dead-from) (< line end))
            (set-marker (cdr anchor) nil)
            (aset anchors lo nil)
            (setq dead t))
           ((and (= old 0) (= line start)) nil)
           ((>= line end) (setcar anchor (+ line delta)))))
        (setq lo (1+ lo)))
      (when dead
        (setf (ebox-mount-anchors mount) (vconcat (delq nil (append anchors nil))))))))

(defun ebox--line-of (mount pos)
  "Return MOUNT line containing buffer POS."
  (let* ((anchors (ebox-mount-anchors mount))
         (n (length anchors))
         (lo 0) (hi (1- n)) best)
    (while (<= lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (marker-position (cdr (aref anchors mid))) pos)
            (setq best mid lo (1+ mid))
          (setq hi (1- mid)))))
    (let ((line (if best (car (aref anchors best)) 0))
          (limit (if (and best (< (1+ best) n))
                     (car (aref anchors (1+ best)))
                   (ebox-mount-lines mount))))
      (save-excursion
        (let ((from (if best (marker-position (cdr (aref anchors best))) (point-min)))
              (lo 0) (hi (max 0 (- limit line))))
          (while (< lo hi)
            (let ((mid (/ (+ lo hi 1) 2)))
              (goto-char from)
              (if (and (zerop (forward-line mid)) (<= (point) pos))
                  (setq lo mid)
                (setq hi (1- mid)))))
          (+ line lo))))))

;;;; Position preservation across rewrites

(defun ebox--pos-at-x (bol x)
  "Return the buffer position at pixel X of the line starting at BOL."
  (let* ((eol (save-excursion (goto-char bol) (line-end-position)))
         (string (buffer-substring bol eol)))
    (+ bol (car (ebox--px-cut string x 0 0)))))

(defun ebox--edits-end (mount edits)
  "Return the old buffer position where MOUNT's ordered EDITS end."
  (let ((delta 0) (rest edits))
    (while (cdr rest)
      (setq delta (+ delta (- (nth 2 (car rest)) (nth 1 (car rest))))
            rest (cdr rest)))
    (save-excursion
      (ebox--goto-line mount (+ (- (caar rest) delta) (nth 1 (car rest))))
      (point))))

(defun ebox--line-rewritten-p (line bol edits)
  "Return non-nil when ordered EDITS replace old LINE.
BOL non-nil means the position is at the line start."
  (let ((delta 0) (result 'unknown))
    (while (and edits (eq result 'unknown))
      (let* ((edit (car edits)) (old (nth 1 edit))
             (old-start (- (car edit) delta)))
        (cond ((< line old-start) (setq result nil))
              ((< line (+ old-start old)) (setq result t))
              ((and bol (= old 0) (= line old-start)) (setq result t))
              (t (setq delta (+ delta (- (nth 2 edit) old)))))
        (setq edits (cdr edits))))
    (eq result t)))

(defun ebox--tracked-position (mount kind window pos first last edits)
  "Return (KIND WINDOW LINE PIXEL-X) for POS when EDITS of MOUNT rewrite it."
  (unless (or (and first (< pos first)) (and last (> pos last)))
    (let* ((line (if (eql pos first) (caar edits) (ebox--line-of mount pos)))
           (px (if (eql pos first)
                   0
                 (save-excursion
                   (goto-char pos)
                   (let ((bol (line-beginning-position)))
                     (if (<= pos bol)
                         0
                       (ebox--measure-raw (buffer-substring bol pos))))))))
      (when (or (null edits) (ebox--line-rewritten-p line (zerop px) edits))
        (list kind window line px)))))

(defun ebox--track-positions (mount edits)
  "Return point and window positions of MOUNT's buffer that EDITS rewrite."
  (when (> (ebox-mount-lines mount) 0)
    (let* ((first (and edits
                       (save-excursion (ebox--goto-line mount (caar edits)) (point))))
           (last (and edits
                      (if (and (null (cdr edits)) (zerop (nth 1 (car edits))))
                          first
                        (ebox--edits-end mount edits))))
           tracked entry)
      (dolist (window (get-buffer-window-list (current-buffer) nil t))
        (when (setq entry (ebox--tracked-position mount 'start window (window-start window)
                                                  first last edits))
          (push entry tracked))
        (unless (eq window (selected-window))
          (when (setq entry (ebox--tracked-position mount 'point window (window-point window)
                                                    first last edits))
            (push entry tracked))))
      (when (setq entry (ebox--tracked-position mount 'buffer nil (point) first last edits))
        (push entry tracked))
      tracked)))

(defun ebox--map-line (line edits)
  "Map old LINE through ordered EDITS; return (NEW-LINE . INSIDE)."
  (let ((delta 0) (result nil))
    (dolist (edit edits)
      (unless result
        (let* ((start (car edit)) (old (nth 1 edit)) (new (nth 2 edit))
               (old-start (- start delta)))
          (cond
           ((< line old-start) (setq result (cons (+ line delta) nil)))
           ((< line (+ old-start old))
            (setq result (cons (+ start (min (- line old-start) (max 0 (1- new)))) t)))
           (t (setq delta (+ delta (- new old))))))))
    (or result (cons (+ line delta) nil))))

(defun ebox--restore-positions (mount tracked edits)
  "Restore TRACKED positions of MOUNT after EDITS."
  (let ((last (max 0 (1- (ebox-mount-lines mount)))))
    (dolist (entry tracked)
      (pcase-let* ((`(,kind ,window ,line ,px) entry)
                   (new-line (min last (car (ebox--map-line line edits))))
                   (pos (save-excursion
                          (ebox--goto-line mount new-line)
                          (if (or (eq kind 'start) (<= px 0))
                              (point)
                            (ebox--pos-at-x (point) px))))
                   (fits (and (window-live-p window)
                              (<= (ebox-mount-lines mount)
                                  (window-body-height window)))))
        (pcase kind
          ('buffer (goto-char pos))
          ('point (when (and (window-live-p window) (/= pos (window-point window)))
                    (set-window-point window pos)))
          ('start (when (window-live-p window)
                    (let ((start (if fits (point-min) pos)))
                      (unless (= start (window-start window))
                        (set-window-start window start t))))))))))

;;;; Part-level span diff writer

(defun ebox--rewrite-span-props (line bol start end)
  "Apply differing text properties of LINE between START and END at BOL."
  (let ((i start))
    (while (< i end)
      (let* ((next (min (or (next-property-change i line) end) end))
             (props (text-properties-at i line))
             (pos (+ bol i)))
        (unless (and (ebox--props-same-p props (text-properties-at pos))
                     (>= (next-property-change pos nil (+ bol next)) (+ bol next)))
          (set-text-properties pos (+ bol next) props))
        (setq i next)))))

(defun ebox--rewrite-span (line eol &optional old)
  "Make the span from point to EOL read LINE, a string, and end there."
  (let* ((bol (point))
         (len (length line))
         (old (or old (buffer-substring-no-properties bol eol)))
         (olen (length old))
         (same (compare-strings line 0 nil old 0 nil)))
    (if (eq same t)
        (ebox--rewrite-span-props line bol 0 len)
      (let* ((prefix (1- (abs same)))
             (limit (- (min len olen) prefix))
             (suffix 0))
        (while (and (< suffix limit)
                    (eq (aref line (- len suffix 1)) (aref old (- olen suffix 1))))
          (setq suffix (1+ suffix)))
        (goto-char (+ bol prefix))
        (delete-region (point) (- eol suffix))
        (let ((mid-end (- len suffix)))
          (when (< prefix mid-end)
            (insert (if (and (= prefix 0) (= suffix 0))
                        line
                      (substring line prefix mid-end)))))
        (when (> prefix 0)
          (ebox--rewrite-span-props line bol 0 prefix))
        (when (> suffix 0)
          (ebox--rewrite-span-props line bol (- len suffix) len))))
    (goto-char (+ bol len))))

(defconst ebox--written-max 8192
  "Most root lines whose written strings a mount remembers.")

(defconst ebox--written-gen-max (/ ebox--written-max 2)
  "Capacity of one generation in a mount's two-generation written-line cache.")

(defun ebox--rewrite-parts (old parts)
  "Make the buffer line at point, written from strings OLD, show PARTS."
  (let ((bol (point)) (prefix 0))
    (while (and old parts (eq (car old) (car parts)))
      (setq prefix (+ prefix (length (car old))) old (cdr old) parts (cdr parts)))
    (let* ((lo (length old)) (lp (length parts)) (n (min lo lp))
           (a (nthcdr (- lo n) old)) (b (nthcdr (- lp n) parts))
           (same 0) (suffix 0))
      (while a
        (if (eq (car a) (car b))
            (setq same (1+ same) suffix (+ suffix (length (car a))))
          (setq same 0 suffix 0))
        (setq a (cdr a) b (cdr b)))
      (let* ((old-count (- lo same)) (count (- lp same))
             (aligned (= old-count count))
             (remaining count) (a old) (b parts))
        (while (and aligned (> remaining 0))
          (setq aligned (= (length (car a)) (length (car b)))
                remaining (1- remaining) a (cdr a) b (cdr b)))
        (goto-char (+ bol prefix))
        (cond
         ((or aligned (and (= old-count 1) (= count 1)))
          (dotimes (_ count)
            (let ((end (+ (point) (length (car old)))))
              (if (eq (car old) (car parts))
                  (goto-char end)
                (ebox--rewrite-span (car parts) end (car old))))
            (setq old (cdr old) parts (cdr parts))))
         ((or (> old-count 0) (> count 0))
          (ebox--rewrite-span
           (pcase count
             (0 "")
             (1 (car parts))
             (_ (apply #'concat (cl-subseq parts 0 count))))
           (- (line-end-position) suffix))))))
    (end-of-line)))

(defun ebox--write-line (mount line parts)
  "Make buffer LINE of MOUNT, at point, show the strings PARTS."
  (let* ((written (ebox-mount-written mount))
         (prev (ebox-mount-written-old mount))
         (in-cur (gethash line written))
         (old (or in-cur
                  (and prev
                       (let ((hit (gethash line prev)))
                         (when hit (remhash line prev))
                         hit)))))
    (if old
        (ebox--rewrite-parts old parts)
      (ebox--rewrite-span (apply #'concat parts) (line-end-position)))
    (when (and (not in-cur) (>= (hash-table-count written) ebox--written-gen-max))
      (if prev
          (clrhash prev)
        (setq prev (make-hash-table :size ebox--written-gen-max)))
      (setf (ebox-mount-written-old mount) written
            (ebox-mount-written mount) prev
            written prev))
    (puthash line parts written)))

(defun ebox--forget-written-table (table from)
  "Remove entries at or after root line FROM from TABLE."
  (when (and table (> (hash-table-count table) 0))
    (let (stale)
      (maphash (lambda (line _) (when (>= line from) (push line stale))) table)
      (dolist (line stale) (remhash line table)))))

(defun ebox--forget-written (mount from)
  "Forget the strings MOUNT wrote to root lines FROM and later."
  (ebox--forget-written-table (ebox-mount-written mount) from)
  (ebox--forget-written-table (ebox-mount-written-old mount) from))

(defun ebox--insert-lines (lines)
  "Insert LINES, lists of strings, at point separated by newlines."
  (let ((first t))
    (dolist (parts lines)
      (if first (setq first nil) (insert "\n"))
      (apply #'insert parts))))

(defun ebox--replace-lines (mount start old lines)
  "Replace OLD buffer lines from START with LINES."
  (let* ((new (length lines))
         (total (ebox-mount-lines mount))
         (common (min old new)))
    (if (and (>= old 128) (>= new 128) (>= (* old 2) total))
        (progn
          (ebox--goto-line mount start)
          (let ((from (point)))
            (forward-line (1- old))
            (delete-region from (line-end-position)))
          (ebox--insert-lines lines)
          (ebox--forget-written mount start)
          (setf (ebox-mount-lines mount) (+ total (- new old)))
          (ebox--rebuild-anchors mount))
      (when (> common 0)
        (ebox--goto-line mount start)
        (dotimes (i common)
          (when (> i 0) (forward-line 1))
          (ebox--write-line mount (+ start i) (pop lines))))
      (unless (= new old) (ebox--forget-written mount (+ start common)))
      (cond
       ((> new old)
        (cond
         ((> common 0) (insert "\n") (ebox--insert-lines lines))
         ((< start total)
          (ebox--goto-line mount start) (ebox--insert-lines lines) (insert "\n"))
         ((> total 0) (goto-char (point-max)) (insert "\n") (ebox--insert-lines lines))
         (t (goto-char (point-min)) (ebox--insert-lines lines))))
       ((< new old)
        (cond
         ((> common 0)
          (let ((from (point)))
            (forward-line (- old new))
            (delete-region from (line-end-position))))
         ((< (+ start old) total)
          (ebox--goto-line mount start)
          (let ((from (point)))
            (forward-line old)
            (delete-region from (point))))
         ((> start 0)
          (ebox--goto-line mount (1- start))
          (delete-region (line-end-position) (point-max)))
         (t (delete-region (point-min) (point-max))))))
      (ebox--shift-anchors mount start old new total)
      (setf (ebox-mount-lines mount) (+ total (- new old))))))

(defmacro ebox--writing (&rest body)
  "Run BODY with buffer writes that bypass read-only, undo and hooks."
  (declare (indent 0) (debug t))
  (let ((modified (make-symbol "modified")))
    `(let ((inhibit-read-only t)
           (inhibit-modification-hooks t)
           (buffer-undo-list t)
           (,modified (buffer-modified-p)))
       (unwind-protect (progn ,@body)
         (restore-buffer-modified-p ,modified)))))

;;;; Line-end extensions and full/incremental paint drivers

(defun ebox--carry-mouse-face (position value next-value &optional object)
  "Make the newline at POSITION bridge a hover run in OBJECT."
  (let ((bridge (and value (eq value next-value) value)))
    (unless (eq bridge (get-text-property position 'mouse-face object))
      (if bridge
          (put-text-property position (1+ position) 'mouse-face bridge object)
        (remove-text-properties position (1+ position) '(mouse-face nil) object)))))

(defun ebox--carry-string-mouse-face (string)
  "Make STRING's newlines join the rows of one interactive element."
  (let ((position 0))
    (while (setq position (string-search "\n" string position))
      (ebox--carry-mouse-face position
                              (and (> position 0)
                                   (get-text-property (1- position) 'mouse-face string))
                              (and (< (1+ position) (length string))
                                   (get-text-property (1+ position) 'mouse-face string))
                              string)
      (cl-incf position)))
  string)

(defun ebox--line-end-face (bol eol)
  "Return the `:extend' face plist matching the last cell of BOL..EOL, or nil."
  (let ((tail (and (> eol bol) (get-text-property (1- eol) 'face)))
        (face nil))
    (dolist (key '(:overline :underline :background))
      (when-let* ((value (ebox--face-attribute tail key)))
        (setq face (cl-list* key value face))))
    (when face (cl-list* :extend t face))))

(defun ebox--sync-last-line-end (mount)
  "Extend MOUNT's final line to the window's right edge with a virtual newline."
  (let* ((ov (ebox-mount-last-line-overlay mount))
         (eol (point-max))
         (bol (save-excursion (goto-char eol) (line-beginning-position)))
         (face (and (> (ebox-mount-lines mount) 0)
                    (ebox--line-end-face bol eol))))
    (if face
        (progn
          (unless (and (overlayp ov) (eq (overlay-buffer ov) (current-buffer)))
            (when (overlayp ov) (delete-overlay ov))
            (setq ov (make-overlay eol eol nil t nil))
            (overlay-put ov 'ebox-last-line-end t)
            (setf (ebox-mount-last-line-overlay mount) ov))
          (unless (and (= (overlay-start ov) eol) (= (overlay-end ov) eol))
            (move-overlay ov eol eol))
          (let ((cur (overlay-get ov 'after-string)))
            (unless (and (stringp cur)
                         (equal face (get-text-property 0 'face cur)))
              (overlay-put ov 'after-string (propertize "\n" 'face face)))))
      (when (overlayp ov)
        (delete-overlay ov)
        (setf (ebox-mount-last-line-overlay mount) nil)))))

(defun ebox--extend-line-ends (mount from count)
  "Carry COUNT lines of MOUNT from FROM to the window's right edge."
  (let* ((total (ebox-mount-lines mount))
         (last (min (+ from count) (1- total))))
    (when (and (>= from 0) (< from last))
      (ebox--goto-line mount from)
      (let ((line from))
        (while (< line last)
          (let* ((bol (point))
                 (eol (line-end-position))
                 (hover (and (> eol bol) (get-text-property (1- eol) 'mouse-face)))
                 (face (ebox--line-end-face bol eol)))
            (unless (equal face (get-text-property eol 'face))
              (put-text-property eol (1+ eol) 'face face))
            (ebox--carry-mouse-face eol hover (get-text-property (1+ eol) 'mouse-face))
            (goto-char (1+ eol))
            (setq line (1+ line))))))
    (when (or (zerop total) (>= (+ from count) total))
      (ebox--sync-last-line-end mount))))

(defun ebox--paint-all (mount)
  "Rewrite MOUNT's whole buffer from its root."
  (let* ((root (ebox-mount-root mount))
         (height (ebox-node-h root))
         (tracked (and (> (ebox-mount-lines mount) 0) (ebox--track-positions mount nil))))
    (ebox--writing
      (erase-buffer)
      (clrhash (ebox-mount-written mount))
      (when-let* ((prev (ebox-mount-written-old mount)))
        (clrhash prev))
      (let ((i 0)
            (remember (<= height ebox--written-max))
            (written (ebox-mount-written mount)))
        (while (< i height)
          (when (> i 0) (insert "\n"))
          (let ((parts (ebox--root-parts root i)))
            (apply #'insert parts)
            (when remember
              (if (< i ebox--written-gen-max)
                  (puthash i parts written)
                (let ((prev (or (ebox-mount-written-old mount)
                                (setf (ebox-mount-written-old mount)
                                      (make-hash-table :size ebox--written-gen-max)))))
                  (puthash i parts prev)))))
          (setq i (1+ i)))))
    (setf (ebox-mount-lines mount) height)
    (ebox--rebuild-anchors mount)
    (ebox--writing (save-excursion (ebox--extend-line-ends mount 0 height)))
    (setf (ebox-mount-tick mount) (buffer-modified-tick))
    (if tracked
        (ebox--restore-positions mount tracked nil)
      (goto-char (point-min)))))

(defun ebox--apply-edits (mount edits)
  "Write ordered line EDITS of MOUNT's root to its buffer."
  (let* ((root (ebox-mount-root mount))
         (tracked (ebox--track-positions mount edits)))
    (unless (eql (ebox-mount-tick mount) (buffer-modified-tick))
      (clrhash (ebox-mount-written mount))
      (when-let* ((prev (ebox-mount-written-old mount)))
        (clrhash prev)))
    (ebox--writing
      (save-excursion
        (dolist (edit edits)
          (let ((start (car edit)) (new (nth 2 edit)) lines)
            (dotimes (i new)
              (push (ebox--root-parts root (+ start i)) lines))
            (setq lines (nreverse lines))
            (ebox--replace-lines mount start (nth 1 edit) lines)
            (ebox--extend-line-ends mount (max 0 (1- start)) (1+ new))))
        (when-let* ((ov (ebox-mount-last-line-overlay mount)))
          (when (and (overlayp ov) (eq (overlay-buffer ov) (current-buffer)))
            (let ((eol (point-max)))
              (unless (and (= (overlay-start ov) eol) (= (overlay-end ov) eol))
                (move-overlay ov eol eol)))))))
    (setf (ebox-mount-tick mount) (buffer-modified-tick))
    (ebox--restore-positions mount tracked edits)))

(provide 'ebox-writer)

;;; ebox-writer.el ends here
