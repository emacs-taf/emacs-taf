;;; etaf-md-live.el --- Live file watching, scroll-follow and viewport sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Live preview synchronization for `etaf-md' built on `etaf-doc-live':
;; file watching with FD-reuse guard, frame-coalesced incremental repaints,
;; O(log N) block location, proportional follow-scroll and resize viewport
;; anchor preservation.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc)
(require 'etaf-md-session)
(require 'etaf-md-model)
(require 'etaf-md-views)

(defvar etaf-md--live-sources (make-hash-table :test #'equal)
  "Visiting buffers followed for unsaved edits by canonical source file name.")

(defun etaf-md--live-repaint (session &optional text dirty-span live-p)
  "Redraw SESSION's page from its markdown, now."
  (let ((contents (or text (etaf-md--session-text session))))
    (etaf-md--publish session contents dirty-span live-p)
    (plist-put session :live-text contents))
  (when-let* ((buffer (plist-get session :buffer))
              (runtime (and (buffer-live-p buffer)
                            (etaf-runtime-for-buffer buffer))))
    (etaf-runtime-flush runtime)))

(defun etaf-md--live-refresh (session text &optional dirty-span live-p)
  "Redraw SESSION from TEXT, the current markdown."
  (unless (plist-get session :source-buffer)
    (plist-put session :text text))
  (etaf-md--live-repaint session text dirty-span live-p))

(defun etaf-md--hub-repaint (_file session)
  "Repaint callback invoked by `etaf-md--live-hub' when a source file changed."
  (when-let* ((buffer (plist-get session :buffer))
              ((buffer-live-p buffer)))
    (condition-case err
        (let* ((source (plist-get session :source-buffer))
               (live-buf (and (buffer-live-p source) source))
               (tick (and live-buf
                          (with-current-buffer live-buf
                            (buffer-chars-modified-tick))))
               (live-p (and live-buf
                            (with-current-buffer live-buf
                              (buffer-modified-p))))
               (dirty-span (plist-get session :dirty-span)))
          (plist-put session :dirty-span nil)
          (unless (and tick
                       (eql tick (plist-get session :live-tick))
                       (or live-p (null (plist-get session :provisional-fence-span))))
            (let ((text (etaf-md--session-text session)))
              (when tick (plist-put session :live-tick tick))
              (when (or (not (equal text (plist-get session :live-text)))
                        (and (not live-p)
                             (plist-get session :provisional-fence-span)))
                (etaf-md--live-refresh session text dirty-span live-p)))))
      (etaf-md-error
       (message "Preview kept its last render: %s"
                (error-message-string err))))))

(defvar etaf-md--live-hub
  (etaf-doc-live-create-hub
   :frame-delay 0.016
   :max-wait 0.060
   :retry-delay 0.20
   :max-attempts 3
   :on-repaint #'etaf-md--hub-repaint
   :on-save (lambda (file session)
              (plist-put session :live-tick nil)
              (plist-put session :dirty-span nil)
              (etaf-doc-live-schedule etaf-md--live-hub file t))
   :on-visit (lambda (_file session buf)
               (etaf-md--live-start session buf))
   :on-event (lambda (_file session _action)
               (plist-put session :live-tick nil)
               (plist-put session :dirty-span nil)))
  "Shared `etaf-doc-live-hub' managing watches and repaints for `etaf-md'.")

(defvar etaf-md--follow-sessions
  (plist-get (etaf-doc-live-hub-tables etaf-md--live-hub) :sessions)
  "Displayed preview sessions by canonical source file name.")

;;; ---------------------------------------------------------------------------
;;; Dirty-span & buffer-change hooks
;;; ---------------------------------------------------------------------------

(defun etaf-md--record-dirty-span (session beg end old-len)
  "Merge an `after-change-functions' edit (BEG END OLD-LEN) into SESSION."
  (let* ((b (max 0 (1- beg)))
         (e (max b (1- end)))
         (prev (plist-get session :dirty-span)))
    (plist-put
     session :dirty-span
     (if (null prev)
         (list b (+ b old-len) e)
       (pcase-let* ((`(,p-beg ,p-old-end ,p-new-end) prev)
                    (min-beg (min p-beg b))
                    (after-old (+ b old-len)))
         (if (<= after-old p-new-end)
             (list min-beg p-old-end (+ p-new-end (- (- e b) old-len)))
           (list min-beg (+ p-old-end (- after-old p-new-end)) e)))))))

(defun etaf-md--live-changed (beg end old-len)
  "Record a source buffer edit (BEG END OLD-LEN) and schedule preview repaint."
  (when buffer-file-name
    (let ((file (etaf-md--canonical-file buffer-file-name)))
      (when-let* ((session (gethash file etaf-md--follow-sessions)))
        (etaf-md--record-dirty-span session beg end old-len)
        (etaf-doc-live-schedule etaf-md--live-hub file)))))

(defun etaf-md--live-start (session &optional source-buffer)
  "Make SESSION follow unsaved edits and scrolls of its visiting buffer."
  (when-let* ((path (plist-get session :file))
              (file (etaf-md--canonical-file path))
              (buffer (or (and (buffer-live-p source-buffer) source-buffer)
                          (find-buffer-visiting file)
                          (find-buffer-visiting path))))
    (puthash file buffer etaf-md--live-sources)
    (plist-put session :source-buffer buffer)
    (with-current-buffer buffer
      (plist-put session :live-tick (buffer-chars-modified-tick))
      (add-hook 'after-change-functions #'etaf-md--live-changed nil t)
      (add-hook 'post-command-hook #'etaf-md--follow-scroll-command nil t)
      (add-hook 'window-scroll-functions #'etaf-md--follow-scroll-window nil t))))

(defun etaf-md--live-stop (file)
  "Stop following unsaved edits of FILE and drop its visiting buffer."
  (when-let* ((file (etaf-md--canonical-file file))
              (buffer (gethash file etaf-md--live-sources)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (remove-hook 'after-change-functions #'etaf-md--live-changed t)
        (remove-hook 'post-command-hook #'etaf-md--follow-scroll-command t)
        (remove-hook 'window-scroll-functions #'etaf-md--follow-scroll-window t)))
    (remhash file etaf-md--live-sources)))

(defun etaf-md--follow-register (session)
  "Make displayed SESSION follow its source file via `etaf-md--live-hub'."
  (when-let* ((path (plist-get session :file)))
    (let ((file (etaf-md--canonical-file path)))
      (etaf-doc-live-register-file etaf-md--live-hub file session)
      (etaf-md--live-start session)
      (plist-put session :live-text (etaf-md--session-text session)))))

(defun etaf-md--follow-unregister (file)
  "Stop following FILE: drop its watch, pending repaint and scroll timers."
  (when-let* ((file (etaf-md--canonical-file file)))
    (when-let* ((session (gethash file etaf-md--follow-sessions)))
      (etaf-md--cancel-asset-timer session)
      (etaf-doc-live-cancel-scroll
       session :follow-scroll-timer :follow-scroll-pending :follow-scroll-marker))
    (etaf-md--live-stop file)
    (etaf-doc-live-unregister-file etaf-md--live-hub file)))

;;; ---------------------------------------------------------------------------
;;; Block location & line-fraction geometry
;;; ---------------------------------------------------------------------------

(defun etaf-md--block-content-end (preview-buf pbeg pend)
  "Return end position of content inside [PBEG, PEND] trimming blank margin rows."
  (with-current-buffer preview-buf
    (save-excursion
      (let* ((lo (max (point-min) (min (point-max) pbeg)))
             (hi (max lo (min (point-max) pend)))
             (content-end hi))
        (goto-char content-end)
        (while (and (> content-end lo)
                    (let ((lb (max lo (line-beginning-position))))
                      (string-blank-p
                       (buffer-substring-no-properties lb content-end))))
          (let ((prev (max lo (1- (line-beginning-position)))))
            (if (< prev content-end)
                (progn (setq content-end prev) (goto-char content-end))
              (setq content-end lo))))
        content-end))))

(defun etaf-md--preview-line-frac (preview-buf pbeg pend pos)
  "Return 0-based vertical fraction [0.0, 1.0] of POS inside [PBEG, PEND]."
  (with-current-buffer preview-buf
    (save-excursion
      (let* ((lo (max (point-min) (min (point-max) pbeg)))
             (content-end (etaf-md--block-content-end preview-buf lo pend))
             (clamped (max lo (min content-end pos)))
             (start-bol (progn (goto-char lo) (line-beginning-position)))
             (cur-bol (progn (goto-char clamped) (line-beginning-position)))
             (end-bol (progn (goto-char content-end) (line-beginning-position)))
             (total (count-lines start-bol end-bol))
             (offset (count-lines start-bol cur-bol)))
        (if (<= total 0)
            0.0
          (min 1.0 (/ (float offset) (float total))))))))

(defun etaf-md--locate-entry-at (entries runtime pos)
  "Locate the entry in ENTRIES around buffer POS in O(log N) bounds queries."
  (let* ((vec (vconcat entries))
         (n (length vec)))
    (when (> n 0)
      (cl-labels
          ((bounds-at (i)
             (when (and (>= i 0) (< i n))
               (when-let* ((ref (plist-get (aref vec i) :ref))
                           ((etaf-host-ref-live-p runtime ref)))
                 (etaf-host-ref-bounds runtime ref))))
           (first-valid ()
             (let ((i 0) res)
               (while (and (< i n) (null res))
                 (when-let* ((b (bounds-at i))) (setq res (cons i b)))
                 (setq i (1+ i)))
               res))
           (last-valid ()
             (let ((i (1- n)) res)
               (while (and (>= i 0) (null res))
                 (when-let* ((b (bounds-at i))) (setq res (cons i b)))
                 (setq i (1- i)))
               res)))
        (when-let* ((fv (first-valid)) (lv (last-valid)))
          (let* ((fi (car fv)) (fb (cdr fv))
                 (li (car lv)) (lb (cdr lv))
                 (match-i nil) (match-b nil)
                 (prev-i nil) (prev-b nil)
                 (next-i nil))
            (cond
             ((< pos (car fb)) (setq next-i fi))
             ((> pos (cdr lb)) (setq prev-i li prev-b lb))
             (t
              (let ((lo fi) (hi li))
                (while (and (<= lo hi) (null match-i))
                  (let* ((mid (/ (+ lo hi) 2))
                         (b (bounds-at mid))
                         (probe mid))
                    (while (and (null b) (< probe hi))
                      (setq probe (1+ probe) b (bounds-at probe)))
                    (cond
                     ((null b) (setq hi (1- mid)))
                     ((and (<= (car b) pos) (<= pos (cdr b)))
                      (setq match-i probe match-b b))
                     ((< (cdr b) pos)
                      (setq prev-i probe prev-b b lo (1+ probe)))
                     (t (setq next-i probe hi (1- mid)))))))))
            (list :first-entry (aref vec fi) :first-bounds fb
                  :last-entry (aref vec li) :last-bounds lb
                  :match (and match-i (aref vec match-i)) :match-bounds match-b
                  :prev (and prev-i (aref vec prev-i)) :prev-bounds prev-b
                  :next (and next-i (aref vec next-i)))))))))

(defun etaf-md--block-entry-at (session offset)
  "Return `(ENTRY . t)' at 0-based source OFFSET, `top' before block 0, or nil."
  (let ((first nil) (last nil) (found nil))
    (dolist (entry (plist-get session :entries))
      (let* ((block (plist-get entry :block))
             (begin (plist-get block :begin))
             (end (plist-get block :end)))
        (when (and (not found) (integerp begin) (integerp end))
          (setq first (or first begin) last entry)
          (when (< offset end) (setq found entry)))))
    (cond ((and first (< offset first)) 'top)
          (found (cons found t))
          (last (cons last t))
          (t nil))))

;;; ---------------------------------------------------------------------------
;;; Proportional follow-scroll & viewport resize anchors
;;; ---------------------------------------------------------------------------

(defun etaf-md--follow-scroll-session ()
  "Return the preview session the current buffer scrolls for, or nil."
  (or (let ((state (etaf-app-state)))
        (and (listp state)
             (etaf-ref-p (plist-get state :document))
             state))
      (and buffer-file-name
           (gethash (etaf-md--canonical-file buffer-file-name)
                    etaf-md--follow-sessions))))

(defun etaf-md--follow-command-p (_symbol buffer)
  "Enable `etaf-md-follow-scroll' in preview or linked source buffers."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (etaf-md--follow-scroll-session) t))))

(defun etaf-md-follow-scroll (&optional arg)
  "Toggle scrolling the preview along with its source buffer."
  (declare (completion etaf-md--follow-command-p))
  (interactive "P")
  (let* ((session (or (etaf-md--follow-scroll-session)
                      (user-error "No preview shows the current buffer")))
         (effective (or arg current-prefix-arg))
         (on (if effective
                 (> (prefix-numeric-value effective) 0)
               (not (plist-get session :follow-scroll)))))
    (plist-put session :follow-scroll (and on t))
    (etaf-doc-live-cancel-scroll
     session :follow-scroll-timer :follow-scroll-pending :follow-scroll-marker)
    (plist-put session :follow-scroll-line nil)
    (when on (etaf-md--follow-scroll-sync session t))
    (message "Preview follows the source scroll: %s" (if on "on" "off"))
    (plist-get session :follow-scroll)))

(defun etaf-md--follow-scroll-command ()
  "Move the current buffer's preview along with its source window."
  (when buffer-file-name
    (when-let* ((session (gethash (etaf-md--canonical-file buffer-file-name)
                                  etaf-md--follow-sessions))
                ((plist-get session :follow-scroll)))
      (etaf-md--follow-scroll-sync session))))

(defun etaf-md--follow-scroll-window (window new-start)
  "Move the preview along when source WINDOW scrolls to NEW-START."
  (when (and buffer-file-name (window-live-p window))
    (when-let* ((session (gethash (etaf-md--canonical-file buffer-file-name)
                                  etaf-md--follow-sessions))
                ((plist-get session :follow-scroll)))
      (etaf-doc-live-schedule-scroll
       session :follow-scroll-timer :follow-scroll-pending
       (lambda (win start)
         (when (and (plist-get session :follow-scroll) (window-live-p win))
           (etaf-md--follow-scroll-sync session nil win start)))
       window new-start))))

(defun etaf-md--scroll-extra-lines (source buffer block bounds start offset)
  "Return proportional extra preview rows inside tall BLOCK at source OFFSET."
  (let ((src-beg (plist-get block :begin))
        (src-end (plist-get block :end)))
    (if (not (and (consp bounds) (integerp src-beg) (integerp src-end)
                  (> offset src-beg) (< offset src-end)))
        0
      (let* ((src-frac
              (with-current-buffer source
                (save-excursion
                  (let* ((pmin (point-min)) (pmax (point-max))
                         (sb (max pmin (min pmax (+ pmin src-beg))))
                         (se (max sb (min pmax (+ pmin src-end))))
                         (sp (max sb (min se start)))
                         (se-trim (progn (goto-char se)
                                         (skip-chars-backward " \t\r\n" sb)
                                         (max sb (point))))
                         (sb-bol (progn (goto-char sb) (line-beginning-position)))
                         (sp-bol (progn (goto-char sp) (line-beginning-position)))
                         (se-bol (progn (goto-char se-trim) (line-beginning-position)))
                         (total (count-lines sb-bol se-bol))
                         (off (count-lines sb-bol sp-bol)))
                    (if (<= total 0) 0.0 (min 1.0 (/ (float off) (float total))))))))
             (prev-steps
              (with-current-buffer buffer
                (save-excursion
                  (let* ((pb (car bounds))
                         (pe (etaf-md--block-content-end buffer pb (cdr bounds)))
                         (pb-bol (progn (goto-char pb) (line-beginning-position)))
                         (pe-bol (progn (goto-char pe) (line-beginning-position))))
                    (count-lines pb-bol pe-bol))))))
        (if (> prev-steps 0) (min prev-steps (round (* src-frac prev-steps))) 0)))))

(defun etaf-md--scroll-sync-match (source buffer window match start offset)
  "Apply follow-scroll sync for matched block MATCH in preview WINDOW."
  (let* ((entry (car match))
         (ref (plist-get entry :ref))
         (block (plist-get entry :block))
         (runtime (etaf-runtime-for-buffer buffer))
         (live-ref (etaf-host-ref-live-p runtime ref))
         (bounds (and live-ref (etaf-host-ref-bounds runtime ref)))
         (position (or (car-safe bounds)
                       (and live-ref (etaf-host-ref-position runtime ref)))))
    (when position
      (let* ((extra (etaf-md--scroll-extra-lines
                     source buffer block bounds start offset))
             (row-start
              (with-current-buffer buffer
                (save-excursion
                  (goto-char position)
                  (when (> extra 0) (forward-line extra))
                  (line-beginning-position)))))
        (set-window-start window row-start nil)
        (set-window-point window row-start)
        (force-window-update window)
        row-start))))

(defun etaf-md--follow-scroll-sync (session &optional force source-win start-pos)
  "Scroll SESSION's window to match its source window's visible top line."
  (let* ((source (plist-get session :source-buffer))
         (buffer (plist-get session :buffer))
         (source-window (or source-win
                            (and (buffer-live-p source) (get-buffer-window source t))))
         (window (and (buffer-live-p buffer) (get-buffer-window buffer t)))
         (start (or start-pos (and source-window (window-start source-window)))))
    (when (and start window (buffer-live-p source)
               (eq (window-buffer window) buffer))
      (let ((marker (plist-get session :follow-scroll-marker)))
        (when (or force (not (etaf-doc-live-same-line-p source marker start)))
          (with-current-buffer source
            (let ((bol (save-excursion (goto-char start) (line-beginning-position))))
              (if (and (markerp marker) (eq (marker-buffer marker) source))
                  (set-marker marker bol)
                (plist-put session :follow-scroll-marker (copy-marker bol)))))
          (let* ((offset (max 0 (1- start)))
                 (match (etaf-md--block-entry-at session offset)))
            (cond
             ((eq match 'top)
              (let ((top (with-current-buffer buffer (point-min))))
                (set-window-start window top nil)
                (set-window-point window top)
                (force-window-update window)
                top))
             ((consp match)
              (etaf-md--scroll-sync-match
               source buffer window match start offset)))))))))

(defun etaf-md--anchor-for-pos (session preview-buf runtime pos)
  "Return a block-relative viewport anchor plist for POS in PREVIEW-BUF."
  (let* ((entries (plist-get session :entries))
         (found (and entries (etaf-md--locate-entry-at entries runtime pos))))
    (if (null found)
        (list :zone 'top)
      (let ((match (plist-get found :match))
            (mb (plist-get found :match-bounds))
            (fb (plist-get found :first-bounds))
            (lb (plist-get found :last-bounds))
            (next-entry (plist-get found :next)))
        (cond
         ((and match mb)
          (list :zone 'block :ref (plist-get match :ref)
                :frac (etaf-md--preview-line-frac preview-buf (car mb) (cdr mb) pos)))
         ((or (null fb) (< pos (car fb))) (list :zone 'top))
         ((and lb (> pos (cdr lb)))
          (list :zone 'tail
                :frac (etaf-md--preview-line-frac
                       preview-buf (cdr lb)
                       (with-current-buffer preview-buf (point-max)) pos)))
         (next-entry (list :zone 'block :ref (plist-get next-entry :ref) :frac 0.0))
         (t (list :zone 'top)))))))

(defun etaf-md--follow-source-window (session)
  "Return live source window when SESSION has follow-scroll enabled, else nil."
  (when (plist-get session :follow-scroll)
    (let ((source (plist-get session :source-buffer)))
      (and (buffer-live-p source) (get-buffer-window source t)))))

(defun etaf-md--capture-viewport-anchor (session preview-buf window)
  "Capture WINDOW's current scroll and cursor block anchors in PREVIEW-BUF."
  (when (and (not (etaf-md--follow-source-window session))
             (buffer-live-p preview-buf)
             (window-live-p window)
             (eq (window-buffer window) preview-buf))
    (when-let* ((runtime (etaf-runtime-for-buffer preview-buf))
                ((etaf-runtime-mounted-p runtime)))
      (let* ((start (window-start window))
             (pt (window-point window))
             (start-a (etaf-md--anchor-for-pos session preview-buf runtime start)))
        (list :start start-a
              :point (if (= pt start) start-a
                       (etaf-md--anchor-for-pos session preview-buf runtime pt)))))))

(defun etaf-md--resolve-anchor-position (session preview-buf runtime anchor)
  "Resolve ANCHOR to a column-0 buffer position in PREVIEW-BUF, or nil."
  (when (and anchor (buffer-live-p preview-buf) runtime)
    (with-current-buffer preview-buf
      (save-excursion
        (pcase (plist-get anchor :zone)
          ('top (point-min))
          ('block
           (when-let* ((ref (plist-get anchor :ref))
                       ((etaf-host-ref-live-p runtime ref))
                       (bounds (etaf-host-ref-bounds runtime ref)))
             (let* ((lo (max (point-min) (min (point-max) (car bounds))))
                    (cend (etaf-md--block-content-end preview-buf lo (cdr bounds)))
                    (start-bol (progn (goto-char lo) (line-beginning-position)))
                    (end-bol (progn (goto-char cend) (line-beginning-position)))
                    (total (count-lines start-bol end-bol))
                    (step (min total (max 0 (round (* (or (plist-get anchor :frac) 0.0) total))))))
               (goto-char start-bol)
               (when (> step 0) (forward-line step))
               (line-beginning-position))))
          ('tail
           (let ((last-end nil))
             (dolist (entry (plist-get session :entries))
               (when-let* ((ref (plist-get entry :ref))
                           ((etaf-host-ref-live-p runtime ref))
                           (bounds (etaf-host-ref-bounds runtime ref)))
                 (setq last-end (cdr bounds))))
             (let* ((lo (max (point-min) (min (point-max) (or last-end (point-min)))))
                    (cend (etaf-md--block-content-end preview-buf lo (point-max)))
                    (start-bol (progn (goto-char lo) (line-beginning-position)))
                    (end-bol (progn (goto-char cend) (line-beginning-position)))
                    (total (count-lines start-bol end-bol))
                    (step (min total (max 0 (round (* (or (plist-get anchor :frac) 0.0) total))))))
               (goto-char start-bol)
               (when (> step 0) (forward-line step))
               (line-beginning-position)))))))))

(defun etaf-md--restore-viewport-anchor (session preview-buf window anchor)
  "Restore WINDOW's scroll and point in PREVIEW-BUF from ANCHOR."
  (when (and anchor (buffer-live-p preview-buf)
             (window-live-p window)
             (eq (window-buffer window) preview-buf))
    (when-let* ((runtime (etaf-runtime-for-buffer preview-buf))
                ((etaf-runtime-mounted-p runtime))
                (new-start (etaf-md--resolve-anchor-position
                            session preview-buf runtime (plist-get anchor :start))))
      (let* ((raw-pt (or (etaf-md--resolve-anchor-position
                          session preview-buf runtime (plist-get anchor :point))
                         new-start))
             (max-rows (max 0 (- (window-body-height window) 2)))
             (new-pt (with-current-buffer preview-buf
                       (save-excursion
                         (goto-char new-start)
                         (let ((limit (progn (when (> max-rows 0) (forward-line max-rows))
                                             (line-beginning-position))))
                           (if (and (>= raw-pt new-start) (<= raw-pt limit))
                               raw-pt new-start))))))
        (set-window-start window new-start nil)
        (set-window-point window new-pt)
        (when (eq (current-buffer) preview-buf) (goto-char new-pt))
        (force-window-update window)
        new-start))))

(defun etaf-md--realign-after-resize (session preview-buf window anchor)
  "Keep PREVIEW-BUF aligned with its source or prior reading position in WINDOW."
  (let ((source-win (etaf-md--follow-source-window session)))
    (cond
     ((window-live-p source-win)
      (etaf-md--follow-scroll-sync session t source-win))
     (anchor
      (etaf-md--restore-viewport-anchor session preview-buf window anchor)))))

(defun etaf-md--on-fit (session window)
  "Fit SESSION's viewport width to WINDOW and keep alignment."
  (when (window-live-p window)
    (let* ((cols (window-body-width window))
           (px-w (window-body-width window t))
           (prev-cols (plist-get session :fit-cols))
           (prev-px-w (plist-get session :fit-pixel-width))
           (buf (plist-get session :buffer))
           (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
           (mounted (and rt (etaf-runtime-mounted-p rt)))
           (char-w (and mounted (plist-get (etaf-display-metrics rt) :char-width)))
           (prev-char-w (plist-get session :fit-char-width))
           (width-changed (or (and prev-cols (not (equal cols prev-cols)))
                              (and prev-px-w (not (equal px-w prev-px-w)))
                              (and prev-char-w char-w (not (equal char-w prev-char-w))))))
      (plist-put session :fit-cols cols)
      (plist-put session :fit-pixel-width px-w)
      (when char-w (plist-put session :fit-char-width char-w))
      (unless mounted
        (unless (equal cols (etaf-md--read session :viewport-width))
          (etaf-md--write session :viewport-width cols)))
      (when mounted
        (let ((anchor (plist-get session :resize-anchor))
              (gen (plist-get session :locate-gen)))
          (plist-put session :resize-anchor nil)
          (when (or width-changed anchor)
            (etaf-next-tick
             (lambda ()
               (when (and (eql gen (plist-get session :locate-gen))
                          (buffer-live-p buf) (window-live-p window)
                          (eq (window-buffer window) buf))
                 (etaf-md--realign-after-resize session buf window anchor))))))))))

(defun etaf-md--sync-preview-to-source-pos (session source-buf pos)
  "Position SESSION's preview buffer near the block matching POS in SOURCE-BUF."
  (when (and session (buffer-live-p source-buf) (integerp pos))
    (let* ((preview-buf (plist-get session :buffer))
           (win (and (buffer-live-p preview-buf) (get-buffer-window preview-buf t)))
           (match (etaf-md--block-entry-at session (max 0 (1- pos)))))
      (when (and (buffer-live-p preview-buf) (consp match))
        (let* ((entry (car match))
               (ref (plist-get entry :ref))
               (runtime (etaf-runtime-for-buffer preview-buf))
               (live-ref (etaf-host-ref-live-p runtime ref))
               (bounds (and live-ref (etaf-host-ref-bounds runtime ref)))
               (target (or (car-safe bounds)
                           (and live-ref (etaf-host-ref-position runtime ref)))))
          (when (integerp target)
            (with-current-buffer preview-buf
              (let ((bol (save-excursion (goto-char target) (line-beginning-position))))
                (goto-char bol)
                (when (window-live-p win)
                  (set-window-point win bol)
                  (with-selected-window win (recenter)))))))))))

(provide 'etaf-md-live)
;;; etaf-md-live.el ends here
