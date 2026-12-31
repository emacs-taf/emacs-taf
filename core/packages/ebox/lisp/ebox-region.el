;;; ebox-region.el --- Column-clipped region highlight, extraction, and pointer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Implements column-clipped visual region overlays
;; (`redisplay-highlight-region-function'), multi-screen clean column text
;; extraction (`region-extract-function'), `ebox-cursor-mark-pane', and primary
;; pointer routing between selectable text and non-text canvas cells.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-inline)
(require 'ebox-paint)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-scroll)
(require 'ebox-drag)
(require 'ebox-input)
(require 'ebox-cursor)

(defvar-local ebox--cursor-region-cache nil
  "Per-window alist `((WINDOW KEY . OVERLAYS) ...)' for region highlights.")

(defvar-local ebox--saved-region-hooks nil
  "Saved `(HIGHLIGHT UNHIGHLIGHT EXTRACT SUBSTRING-FILTER)' while mode is on.")

;;;; Mark-pane command

(defun ebox-cursor-mark-pane (&optional whole-buffer)
  "Select all content of the active column pane (or WHOLE-BUFFER with prefix)."
  (interactive "P")
  (if (or whole-buffer (null ebox--buffer-mount))
      (progn
        (push-mark (point-max) t t)
        (goto-char (point-min)))
    (when-let* ((mount ebox--buffer-mount)
                (pane (ebox--active-pane mount))
                (m (ebox--pane-metrics pane mount)))
      (let* ((beg (or (ebox-cursor-first-text-position pane nil nil) (point-min)))
             (end (or (ebox-cursor-first-text-position pane nil t) (point-max)))
             (last-ci (if (plist-get m :scrollable-p)
                          (max 0 (1- (plist-get m :ch)))
                        (max 0 (- (ebox--line-of mount end)
                                  (plist-get m :raw-py0))))))
        (if (and (plist-get m :scrollable-p) (> (plist-get m :scroll) 0))
            (progn
              (push-mark beg t t)
              (setq ebox--cursor-mark-anchor (list pane 0 0))
              (goto-char end))
          (push-mark end t t)
          (setq ebox--cursor-mark-anchor (list pane last-ci most-positive-fixnum))
          (goto-char beg))
        (ebox--sync-windows-point (point))))))

(defun ebox-cursor-exchange-point-and-mark (&optional arg)
  "Exchange point and logical mark in the active column pane, scrolling if needed.
With prefix ARG, keep the mark inactive when already inactive."
  (interactive "P")
  (unless (mark t)
    (user-error "No mark set in this buffer"))
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount))
            (pt-anchor (ebox--point-logical-anchor (point)))
            (mk-anchor (or (and (consp ebox--cursor-mark-anchor)
                                (eq (car ebox--cursor-mark-anchor) pane)
                                ebox--cursor-mark-anchor)
                           (ebox--point-logical-anchor (mark t)))))
      (let* ((mci (max 0 (min (max 0 (1- (plist-get m :ch))) (nth 1 mk-anchor))))
             (mdx (nth 2 mk-anchor))
             (scroll (plist-get m :scroll))
             (vh (max 1 (plist-get m :vh))))
        (when (and (plist-get m :scrollable-p)
                   (or (< mci scroll) (>= mci (+ scroll vh))))
          (let ((ebox--cursor-inhibit-scroll-sync t))
            (ebox-node-set-scroll pane (- mci (/ vh 2)))))
        (when-let* ((nm (ebox--pane-metrics pane mount)))
          (let* ((row (max (plist-get nm :py0)
                           (min (1- (plist-get nm :py1))
                                (+ (plist-get nm :raw-py0)
                                   (- mci (plist-get nm :scroll))))))
                 (npos (ebox--place-on-row-at-dx nm mount row mdx)))
            (setq ebox--cursor-mark-anchor pt-anchor)
            (unless arg (setq mark-active t))
            (ebox--restore-mark-after-scroll mount pane nm)
            (unless (and (plist-get nm :scrollable-p))
              (set-marker (mark-marker)
                          (ebox--place-on-row-at-dx
                           nm mount
                           (+ (plist-get nm :raw-py0) (nth 1 pt-anchor))
                           (nth 2 pt-anchor))
                          (current-buffer)))
            (goto-char npos)
            (ebox--sync-windows-point npos))))
    (exchange-point-and-mark arg)))

(defun ebox--jump-pane-edge (to-end)
  "Scroll active pane to start (or end when TO-END) and place point there."
  (handle-shift-selection)
  (setq ebox--cursor-goal-x nil ebox--cursor-scroll-goal-x nil)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount)))
      (progn
        (when (plist-get m :scrollable-p)
          (let ((ebox--cursor-inhibit-scroll-sync t))
            (ebox-node-set-scroll pane (if to-end (plist-get m :max-scroll) 0)))
          (when-let* ((nm (ebox--pane-metrics pane mount)))
            (ebox--restore-mark-after-scroll mount pane nm)))
        (when-let* ((pos (ebox-cursor-first-text-position pane nil to-end)))
          (goto-char pos)
          (ebox--sync-windows-point pos)))
    (goto-char (if to-end (point-max) (point-min)))))

(defun ebox-cursor-beginning-of-pane ()
  "Scroll the active column pane to its top and place point on its first text."
  (interactive)
  (ebox--jump-pane-edge nil))

(defun ebox-cursor-end-of-pane ()
  "Scroll the active column pane to its end and place point after its last text."
  (interactive)
  (ebox--jump-pane-edge t))

(defun ebox--scroll-pane-preserve-row (mount pane old delta dir rel dx)
  "Scroll PANE from OLD by DELTA preserving viewport row REL and offset DX."
  (let ((applied nil))
    (let ((ebox--cursor-inhibit-scroll-sync t))
      (setq applied (ebox-node-set-scroll pane (+ old delta))))
    (when-let* ((nm (ebox--pane-metrics pane mount)))
      (let* ((py0 (plist-get nm :py0))
             (py1 (plist-get nm :py1))
             (row (if (= applied old)
                      (if (> dir 0) (1- py1) py0)
                    (min (1- py1) (+ py0 rel))))
             (npos (ebox--place-on-row-at-dx nm mount row dx)))
        (goto-char npos)
        (ebox--sync-windows-point npos)
        (ebox--restore-mark-after-scroll mount pane nm)))))

(defun ebox--cursor-scroll-pane-page (dir arg)
  "Scroll the active pane by DIR (`1' or `-1') pages with prefix ARG."
  (handle-shift-selection)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount)))
      (let* ((vh (plist-get m :vh))
             (base (if (> vh 0) vh (window-body-height)))
             (overlap (min next-screen-context-lines (max 0 (1- base))))
             (lines (if arg (prefix-numeric-value arg) (max 1 (- base overlap))))
             (delta (* dir lines))
             (row (max (plist-get m :py0)
                       (min (1- (plist-get m :py1)) (ebox--line-of mount (point)))))
             (rel (- row (plist-get m :py0)))
             (dx (if (and (ebox--scroll-command-p last-command)
                          (numberp ebox--cursor-scroll-goal-x))
                     ebox--cursor-scroll-goal-x
                   (max 0 (- (ebox--pos-pixel-x (point)) (plist-get m :px0))))))
        (setq ebox--cursor-scroll-goal-x dx ebox--cursor-goal-x dx)
        (cond
         ((and (plist-get m :scrollable-p) scroll-preserve-screen-position)
          (ebox--scroll-pane-preserve-row
           mount pane (plist-get m :scroll) delta dir rel dx))
         ((plist-get m :scrollable-p)
          (ebox-node-set-scroll pane (+ (plist-get m :scroll) delta)))
         (t
          (ebox--scroll-by delta (point) #'ebox--scroll-window t))))
    (if (> dir 0) (ebox-scroll-page-down arg) (ebox-scroll-page-up arg))))

(defun ebox-cursor-scroll-page-down (&optional arg)
  "Scroll the active column pane down one page (or ARG lines)."
  (interactive "P")
  (ebox--cursor-scroll-pane-page 1 arg))

(defun ebox-cursor-scroll-page-up (&optional arg)
  "Scroll the active column pane up one page (or ARG lines)."
  (interactive "P")
  (ebox--cursor-scroll-pane-page -1 arg))

(defvar-local ebox--recenter-step 0
  "Cycle state (`0' center, `1' top, `2' bottom) for `ebox-cursor-recenter'.")

(defun ebox-cursor-recenter (&optional arg)
  "Recenter the active scrollable pane around point (center, top, bottom)."
  (interactive "P")
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount))
            ((plist-get m :scrollable-p)))
      (let* ((step (if (eq last-command 'ebox-cursor-recenter)
                       (mod (1+ ebox--recenter-step) 3)
                     0))
             (row (ebox--line-of mount (point)))
             (ci (+ (plist-get m :scroll) (- row (plist-get m :raw-py0))))
             (vh (max 1 (plist-get m :vh)))
             (target (cond
                      (arg (let ((n (prefix-numeric-value arg)))
                             (if (>= n 0) (- ci n) (- ci (+ vh n)))))
                      ((= step 0) (- ci (/ vh 2)))
                      ((= step 1) ci)
                      (t (- ci (1- vh))))))
        (setq ebox--recenter-step step)
        (ebox-node-set-scroll pane target))
    (recenter-top-bottom arg)))

;;;; Column-clipped region highlighting (`redisplay-highlight-region-function')

(defun ebox--clear-region-overlays (&optional window)
  "Delete region overlays for WINDOW, or all windows when WINDOW is nil."
  (let (kept)
    (dolist (entry ebox--cursor-region-cache)
      (let ((win (car entry))
            (ovs (cddr entry)))
        (if (or (null window) (eq win window) (not (window-live-p win)))
            (dolist (ov ovs)
              (when (overlayp ov) (delete-overlay ov)))
          (push entry kept))))
    (setq ebox--cursor-region-cache (nreverse kept))))

(defun ebox--unhighlight-region (rol)
  "Remove Ebox or default region highlight artifact ROL without disturbing others."
  (cond
   ((overlayp rol) (delete-overlay rol))
   ((and (consp rol) (eq (car rol) 'ebox-region))
    (let ((win (cl-loop for ov in (cdr rol)
                        when (overlayp ov)
                        return (overlay-get ov 'window))))
      (dolist (ov (cdr rol))
        (when (overlayp ov) (delete-overlay ov)))
      (when win
        (ebox--clear-region-overlays win))))))

(defun ebox--logical-region-endpoints (pane m)
  "Return ordered `((CI0 . DX0) . (CI1 . DX1))' inside PANE M for active region."
  (let* ((pt-anchor (ebox--point-logical-anchor (point)))
         (mk-anchor (or (and (consp ebox--cursor-mark-anchor)
                             (eq (car ebox--cursor-mark-anchor) pane)
                             ebox--cursor-mark-anchor)
                        (and (mark t) (ebox--point-logical-anchor (mark t)))))
         (ci-p (or (nth 1 pt-anchor) (plist-get m :scroll)))
         (dx-p (or (nth 2 pt-anchor) 0))
         (ci-m (or (nth 1 mk-anchor) ci-p))
         (dx-m (or (nth 2 mk-anchor) dx-p)))
    (if (or (< ci-m ci-p) (and (= ci-m ci-p) (<= dx-m dx-p)))
        (cons (cons ci-m dx-m) (cons ci-p dx-p))
      (cons (cons ci-p dx-p) (cons ci-m dx-m)))))

(defun ebox--row-region-span (m mount vrow ci0 dx0 ci1 dx1)
  "Return `(BEG . END)' buffer span to highlight on visible row VROW, or nil."
  (let* ((ci (+ (plist-get m :scroll) (- vrow (plist-get m :raw-py0))))
         (px0 (plist-get m :px0))
         (info (ebox--pane-row-info m mount vrow)))
    (unless (plist-get info :empty-p)
      (let* ((bol (plist-get info :bol))
             (tbeg (plist-get info :text-beg))
             (tend (plist-get info :text-end))
             (obeg (if (= ci ci0)
                       (max tbeg (min tend (ebox--pos-at-x bol (+ px0 dx0))))
                     tbeg))
             (oend (if (= ci ci1)
                       (max obeg (min tend (ebox--pos-at-x bol (+ px0 dx1))))
                     tend)))
        (and (< obeg oend) (cons obeg oend))))))

(defun ebox--build-region-overlays (m mount endpoints window pool)
  "Build visible `region' overlays in WINDOW for ENDPOINTS, reusing POOL."
  (let* ((ci0 (caar endpoints))
         (dx0 (cdar endpoints))
         (ci1 (cadr endpoints))
         (dx1 (cddr endpoints))
         (base (- (plist-get m :raw-py0) (plist-get m :scroll)))
         (vrow (max (plist-get m :py0) (+ base ci0)))
         (vend (min (1- (plist-get m :py1)) (+ base ci1)))
         (used nil))
    (while (<= vrow vend)
      (when-let* ((span (ebox--row-region-span m mount vrow ci0 dx0 ci1 dx1)))
        (let ((ov (or (pop pool)
                      (let ((fresh (make-overlay (car span) (cdr span))))
                        (overlay-put fresh 'face 'region)
                        (overlay-put fresh 'priority 90)
                        fresh))))
          (move-overlay ov (car span) (cdr span) (current-buffer))
          (overlay-put ov 'window window)
          (push ov used)))
      (setq vrow (1+ vrow)))
    (dolist (stale pool)
      (when (overlayp stale) (delete-overlay stale)))
    (nreverse used)))

(defun ebox--highlight-region (start end window rol)
  "Highlight active region START..END in WINDOW clipped to the active column."
  (let* ((mount (and (not (ebox-input-active-p)) ebox--buffer-mount))
         (pane (and mount (ebox--active-pane mount)))
         (m (and pane (ebox--pane-metrics pane mount))))
    (if (null m)
        (progn
          (ebox--unhighlight-region rol)
          (ebox--clear-region-overlays window)
          nil)
      (let* ((endpoints (ebox--logical-region-endpoints pane m))
             (key (list (buffer-modified-tick) (ebox-mount-canvas mount)
                        start end window pane (plist-get m :scroll) endpoints))
             (entry (assq window ebox--cursor-region-cache)))
        (if (and (consp rol) (eq (car rol) 'ebox-region)
                 entry (equal key (cadr entry)))
            rol
          (let* ((pool (if (and (consp rol) (eq (car rol) 'ebox-region))
                           (progn
                             (dolist (ov (cddr entry))
                               (when (and (overlayp ov) (not (memq ov (cdr rol))))
                                 (delete-overlay ov)))
                             (cdr rol))
                         (when rol (ebox--unhighlight-region rol))
                         (cddr entry)))
                 (used (ebox--build-region-overlays
                        m mount endpoints window pool))
                 (fresh (cons window (cons key used))))
            (setq ebox--cursor-region-cache
                  (cons fresh
                        (cl-remove-if
                         (lambda (e)
                           (or (eq (car e) window)
                               (not (window-live-p (car e)))))
                         ebox--cursor-region-cache)))
            (cons 'ebox-region used)))))))

;;;; Clean column-isolated multi-screen text extraction (`region-extract-function')

(defun ebox--pane-content-line-string (pane m mount ci)
  "Return composed propertized string for content line CI of PANE."
  (if (plist-get m :scrollable-p)
      (ebox--join (ebox--content-parts pane (ebox-node-layout pane) ci nil))
    (let ((row (+ (plist-get m :raw-py0) ci)))
      (if (and (>= row (plist-get m :py0)) (< row (plist-get m :py1)))
          (let ((info (ebox--pane-row-info m mount row)))
            (buffer-substring (plist-get info :col-beg)
                              (plist-get info :col-end)))
        ""))))

(defun ebox--render-clean-run (line first-real stop cw)
  "Convert propertized LINE in FIRST-REAL..STOP to plain text with CW spacing."
  (let ((chunks nil)
        (p first-real))
    (while (< p stop)
      (let ((ch (aref line p))
            (disp (get-text-property p 'display line)))
        (cond
         ((eq ch ?\u200b) nil)
         ((get-text-property p 'ebox-kitty-image line) nil)
         ((and (ebox--fixed-space-width disp)
               (let ((node (ebox--text-node-at p line)))
                 (not (and (ebox-node-p node) (ebox-node-text-p node)))))
          (let ((cols (max 1 (round (ebox--fixed-space-width disp) (max 1 cw)))))
            (push (make-string cols ?\s) chunks)))
         ((not (ebox--display-has-image-p disp))
          (push (char-to-string ch) chunks))))
      (setq p (1+ p)))
    (replace-regexp-in-string "[ \t]+\\'" ""
                              (apply #'concat (nreverse chunks)))))

(defun ebox--clean-pane-line-segment (line cw &optional from-dx to-dx)
  "Extract `(INDENT-COLS . CLEAN-TEXT)' from propertized pane LINE."
  (let* ((len (length line))
         (sbeg (if from-dx (min len (car (ebox--px-cut line (max 0 from-dx) 0 0))) 0))
         (send (if (and to-dx (< to-dx most-positive-fixnum))
                   (min len (car (ebox--px-cut line (max 0 to-dx) 0 0)))
                 len))
         (first-real nil)
         (last-real nil)
         (i sbeg))
    (while (< i send)
      (when (ebox--visible-glyph-at-p i line)
        (unless first-real (setq first-real i))
        (setq last-real i))
      (setq i (1+ i)))
    (if (null first-real)
        (cons nil "")
      (let* ((lead-px (if (or from-dx (= first-real 0))
                          0
                        (ebox--measure-raw (substring line 0 first-real))))
             (indent (if (and (> lead-px 0) (> cw 0)) (round lead-px cw) 0)))
        (cons indent (ebox--render-clean-run line first-real (1+ last-real) cw))))))

(defun ebox--extract-single-line (pane m mount ci dx0 dx1 cw)
  "Extract single-line slice DX0..DX1 on content line CI of PANE."
  (let* ((line (ebox--pane-content-line-string pane m mount ci))
         (len (length line))
         (b (min len (car (ebox--px-cut line (max 0 dx0) 0 0))))
         (e (if (>= dx1 most-positive-fixnum)
                len
              (min len (car (ebox--px-cut line (max 0 dx1) 0 0))))))
    (if (and (<= b e)
             (cl-every (lambda (idx) (ebox--real-cell-at-p idx line))
                       (number-sequence b (max b (1- e)))))
        (substring-no-properties line b e)
      (cdr (ebox--clean-pane-line-segment line cw dx0 dx1)))))

(defun ebox--extract-pane-region-text (mount pane m)
  "Return clean dedented multi-line or exact single-line text from PANE."
  (let* ((endpoints (ebox--logical-region-endpoints pane m))
         (ci0 (max 0 (caar endpoints)))
         (dx0 (cdar endpoints))
         (ci1 (min (max 0 (1- (plist-get m :ch))) (cadr endpoints)))
         (dx1 (cddr endpoints))
         (cw (max 1 (or (plist-get (ebox-display-metrics (current-buffer))
                                   :char-width)
                        1))))
    (if (= ci0 ci1)
        (ebox--extract-single-line pane m mount ci0 dx0 dx1 cw)
      (let ((rows nil)
            (ci ci0))
        (while (<= ci ci1)
          (push (ebox--clean-pane-line-segment
                 (ebox--pane-content-line-string pane m mount ci) cw
                 (and (= ci ci0) (> dx0 0) dx0)
                 (and (= ci ci1) dx1))
                rows)
          (setq ci (1+ ci)))
        (setq rows (nreverse rows))
        (let* ((indents (delq nil (mapcar #'car (if (> dx0 0) (cdr rows) rows))))
               (min-ind (if indents (apply #'min indents) 0)))
          (mapconcat
           (lambda (pair)
             (if (null (car pair))
                 ""
               (let ((pad (max 0 (- (car pair) min-ind))))
                 (if (> pad 0) (concat (make-string pad ?\s) (cdr pair)) (cdr pair)))))
           rows "\n"))))))

(defun ebox--extract-region-bounds (mount pane m)
  "Return visible `(BEG . END)' bounds list for active region in PANE M."
  (let* ((endpoints (ebox--logical-region-endpoints pane m))
         (ci0 (caar endpoints)) (dx0 (cdar endpoints))
         (ci1 (cadr endpoints)) (dx1 (cddr endpoints))
         (base (- (plist-get m :raw-py0) (plist-get m :scroll)))
         (vrow (max (plist-get m :py0) (+ base ci0)))
         (vend (min (1- (plist-get m :py1)) (+ base ci1)))
         (bounds nil))
    (while (<= vrow vend)
      (when-let* ((span (ebox--row-region-span m mount vrow ci0 dx0 ci1 dx1)))
        (push span bounds))
      (setq vrow (1+ vrow)))
    (or (nreverse bounds) (list (cons (point) (point))))))

(defun ebox--extract-region (method)
  "Extract active Ebox column region according to `region-extract-function' METHOD."
  (if (or (null ebox--buffer-mount) (ebox-input-active-p))
      (let ((beg (region-beginning)) (end (region-end)))
        (pcase method
          ('bounds (list (cons beg end)))
          ('delete-only (delete-region beg end))
          ('nil (filter-buffer-substring beg end))
          (_ (filter-buffer-substring beg end t))))
    (let* ((mount ebox--buffer-mount)
           (pane (ebox--active-pane mount))
           (m (and pane (ebox--pane-metrics pane mount))))
      (pcase method
        ('bounds (if m (ebox--extract-region-bounds mount pane m)
                   (list (cons (region-beginning) (region-end)))))
        ('nil (if m (ebox--extract-pane-region-text mount pane m)
                (buffer-substring-no-properties (region-beginning) (region-end))))
        (_ (signal 'buffer-read-only (list (current-buffer))))))))

(defun ebox--format-filtered-rows (rows at-bol)
  "Join `(INDENT . TEXT)' ROWS with `\\n', dedenting lines when AT-BOL."
  (let* ((indents (delq nil (mapcar #'car (if at-bol rows (cdr rows)))))
         (min-ind (if indents (apply #'min indents) 0))
         (first t))
    (mapconcat
     (lambda (pair)
       (let ((is-first first)
             (ind (car pair))
             (txt (cdr pair)))
         (setq first nil)
         (cond
          ((null ind) "")
          ((and is-first (not at-bol)) txt)
          ((> ind min-ind) (concat (make-string (- ind min-ind) ?\s) txt))
          (t txt))))
     rows "\n")))

(defun ebox--filter-buffer-substring (beg end &optional delete)
  "Extract clean authored text from BEG..END without canvas properties or spacers."
  (if (or (null ebox--buffer-mount) (ebox-input-active-p))
      (let ((filter-buffer-substring-function
             (or (cdr (nth 3 ebox--saved-region-hooks))
                 #'buffer-substring--filter)))
        (filter-buffer-substring beg end delete))
    (when (> beg end) (cl-rotatef beg end))
    (when delete (delete-region beg end))
    (let* ((raw (buffer-substring beg end))
           (len (length raw))
           (metrics (and (> len 0) (ebox-display-metrics (current-buffer))))
           (cw (max 1 (or (plist-get metrics :char-width) 1))))
      (cond
       ((zerop len) "")
       ((not (string-search "\n" raw))
        (if (cl-every (lambda (idx) (ebox--real-cell-at-p idx raw))
                      (number-sequence 0 (1- len)))
            (substring-no-properties raw)
          (cdr (ebox--clean-pane-line-segment raw cw))))
       (t
        (let ((at-bol (save-excursion (goto-char beg) (bolp)))
              (rows (mapcar (lambda (ln) (ebox--clean-pane-line-segment ln cw))
                            (split-string raw "\n"))))
          (ebox--format-filtered-rows rows at-bol)))))))

;;;; Canvas primary-pointer text / non-text routing

(defun ebox--canvas-mouse-down (event)
  "Handle primary press EVENT on non-control canvas cells."
  (let* ((start (event-start event))
         (win (and (consp start) (posn-window start)))
         (area (and (consp start) (posn-area start)))
         (pos (and (consp start) (posn-point start))))
    (if (not (and (window-live-p win) (null area) (integerp pos)))
        (mouse-set-point event)
      (select-window win)
      (if (ebox-text-selectable-at-p pos (current-buffer))
          (let ((pane (ebox-cursor-pane-at pos (current-buffer))))
            (when (functionp ebox-pointer-text-action-function)
              (funcall ebox-pointer-text-action-function event 'text pos pane))
            (if ebox-allow-text-selection
                (mouse-drag-region event)
              (goto-char pos)
              (ebox--sync-windows-point pos)))
        (when (functionp ebox-pointer-text-action-function)
          (funcall ebox-pointer-text-action-function event 'non-text pos nil))
        (when mark-active (deactivate-mark))))))

(defun ebox--select-pane-click-unit (pane pos count)
  "Select word (COUNT 2) or active column row (COUNT >= 3) around POS in PANE."
  (if-let* ((mount ebox--buffer-mount)
            (m (and pane (ebox--pane-metrics pane mount))))
      (let* ((row (max (plist-get m :py0)
                       (min (1- (plist-get m :py1)) (ebox--line-of mount pos))))
             (info (ebox--pane-row-info m mount row))
             (tbeg (plist-get info :text-beg))
             (tend (plist-get info :text-end))
             (cpos (max tbeg (min tend pos)))
             (span (if (>= count 3)
                       (cons tbeg tend)
                     (save-excursion
                       (goto-char cpos)
                       (let ((wb (bounds-of-thing-at-point 'word)))
                         (if wb
                             (cons (max tbeg (car wb)) (min tend (cdr wb)))
                           (cons cpos (min tend (1+ cpos)))))))))
        (push-mark (car span) t t)
        (setq ebox--cursor-mark-anchor (ebox--point-logical-anchor (car span)))
        (goto-char (cdr span))
        (ebox--sync-windows-point (cdr span)))
    (goto-char pos)))

(defun ebox--canvas-mouse-click (event)
  "Handle primary click EVENT on non-control canvas cells."
  (let* ((end (or (event-end event) (event-start event)))
         (win (and (consp end) (posn-window end)))
         (area (and (consp end) (posn-area end)))
         (pos (and (consp end) (posn-point end)))
         (count (event-click-count event)))
    (when (and (window-live-p win) (null area) (integerp pos))
      (select-window win)
      (if (ebox-text-selectable-at-p pos (current-buffer))
          (let ((pane (ebox-cursor-pane-at pos (current-buffer))))
            (when (functionp ebox-pointer-text-action-function)
              (funcall ebox-pointer-text-action-function event 'text pos pane))
            (if (and ebox-allow-text-selection (> count 1))
                (ebox--select-pane-click-unit pane pos count)
              (when mark-active (deactivate-mark))
              (goto-char pos)
              (ebox--sync-windows-point pos)))
        (when (functionp ebox-pointer-text-action-function)
          (funcall ebox-pointer-text-action-function event 'non-text pos nil))
        (when mark-active (deactivate-mark))))))

(defun ebox--notify-before-control-gesture (buffer node)
  "Notify BUFFER's `ebox-pointer-text-action-function' before NODE's gesture."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (functionp ebox-pointer-text-action-function)
        (funcall ebox-pointer-text-action-function
                 last-input-event 'control (ebox-node-position node) nil)))))

(setq ebox--before-control-gesture-fn #'ebox--notify-before-control-gesture)

(provide 'ebox-region)

;;; ebox-region.el ends here
