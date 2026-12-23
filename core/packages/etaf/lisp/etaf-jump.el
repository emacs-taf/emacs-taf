;;; etaf-jump.el --- On-demand Vimium quick-jump hints and caret copy mode -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Single on-demand spatial escape hatch (`etaf-quick-jump', default `M-f') and
;; pure-keyboard text selection/copy mode (`etaf-caret-toggle', default `C-c v').
;; Runs zero background timers, zero scroll/flush hooks and zero permanent UI
;; badges at rest.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-pane)

(defvar ebox-allow-text-selection)

(defun etaf--jump-set-option (symbol value)
  "Set custom option SYMBOL to VALUE and refresh ETAF base keymaps."
  (set-default symbol value)
  (when (fboundp 'etaf-keys-rebuild-base-maps)
    (etaf-keys-rebuild-base-maps)))

(defcustom etaf-key-quick-jump "M-f"
  "Fallback key sequence activating on-demand `etaf-quick-jump' hints, or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--jump-set-option
  :group 'etaf-keys)

(defcustom etaf-key-quick-jump-alphabet "asdfghjklqwertyuiop"
  "Home-row-first alphabet used for prefix-free `etaf-quick-jump' hint codes."
  :type 'string
  :group 'etaf-keys)

(defcustom etaf-key-caret-toggle "C-c v"
  "Fallback key sequence toggling `etaf-caret-toggle' copy mode, or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--jump-set-option
  :group 'etaf-keys)

;;;; Viewport visibility & prefix-free code generation

(defun etaf--jump-node-visible-p (runtime ref node)
  "Return NODE's geometry plist when Host REF/NODE is visible in RUNTIME."
  (let ((props (etaf-runtime-host-props-for runtime ref)))
    (unless (plist-get props :disabled)
      (when-let* ((geo (ebox-node-geometry node))
                  (nh (plist-get geo :height))
                  (nw (plist-get geo :width)))
        (when (and (> nh 0) (> nw 0))
          (let* ((first-beg (or (ebox-node-position node)
                                (cadr (car (ebox-node-row-spans node)))))
                 (ok (integerp first-beg)))
            (when ok
              (let* ((buf (etaf-runtime-buffer runtime))
                     (win (and (buffer-live-p buf) (get-buffer-window buf t))))
                (when (and (window-live-p win)
                           (< (window-start win) (window-end win)))
                  (unless (and (>= first-beg (window-start win))
                               (< first-beg (window-end win)))
                    (setq ok nil)))))
            (when ok geo)))))))

(defun etaf--jump-generate-codes (count)
  "Generate COUNT prefix-free hint strings from `etaf-key-quick-jump-alphabet'."
  (let* ((alpha (if (and (stringp etaf-key-quick-jump-alphabet)
                         (>= (length etaf-key-quick-jump-alphabet) 4))
                    etaf-key-quick-jump-alphabet
                  "asdfghjklqwertyuiop"))
         (chars (cl-remove-duplicates
                 (cl-loop for c across alpha
                          collect (char-to-string (downcase c)))
                 :test #'equal :from-end t))
         (n (length chars)))
    (cond
     ((<= count 0) nil)
     ((<= count n) (cl-subseq chars 0 count))
     (t
      (let* ((two-needed (ceiling (/ (float (max 0 (- count n))) (max 1 (1- n)))))
             (lead-two (min n (max 1 two-needed)))
             (single-count (max 0 (- n lead-two)))
             (singles (cl-subseq chars 0 single-count))
             (prefixes (if (> single-count 0)
                           (cl-subseq chars single-count)
                         chars))
             (rem (- count single-count))
             (pairs nil))
        (catch 'done
          (dolist (a prefixes)
            (dolist (b chars)
              (push (concat a b) pairs)
              (when (>= (length pairs) rem)
                (throw 'done nil)))))
        (append singles (nreverse pairs)))))))

(defun etaf--jump-collect-targets (runtime &optional pane-only)
  "Collect visible interactive Host targets in RUNTIME's active scope."
  (let* ((chain (etaf-keys-chain runtime))
         (top-ref (car (last chain)))
         (cur-boundary (and top-ref (etaf-keys-boundary-p runtime top-ref) top-ref))
         (scope (etaf-keys-scope-root runtime))
         (panes (and pane-only (etaf--panes-in-scope runtime)))
         (cur-pane (and panes (etaf--pane-current runtime panes)))
         (pane-ref (and cur-pane (plist-get cur-pane :ref)))
         (items nil)
         (doc 0))
    (dolist (entry (etaf-runtime-host-props-entries runtime))
      (cl-incf doc)
      (let* ((ref (car entry))
             (props (cdr entry))
             (disabled (plist-get props :disabled))
             (role (plist-get props :role))
             (tab (plist-get props :tab-index))
             (has-press (and (functionp (plist-get props :on-press)) t))
             (neg-tab (and (integerp tab) (< tab 0)))
             (focusable (and (integerp tab) (>= tab 0))))
        (when (and (not disabled)
                   (not (eq role 'presentation))
                   (not (and (eq role 'separator) (not has-press)))
                   (not neg-tab)
                   (or has-press focusable)
                   (or (null pane-ref)
                       (etaf--pane-contains-p runtime pane-ref ref))
                   (or (null cur-boundary)
                       (equal ref cur-boundary)
                       (equal (etaf--pane-ancestor-boundary runtime ref)
                              cur-boundary)))
          (when-let* ((node (etaf-runtime-host-node runtime ref)))
            (when (or (null scope)
                      (eq node scope)
                      (ebox-node-ancestor-p scope node))
              (when-let* ((geo (etaf--jump-node-visible-p runtime ref node)))
                (push (list :ref ref
                            :x (max 0 (or (plist-get geo :x) 0))
                            :y (max 0 (or (plist-get geo :y) 0))
                            :press has-press
                            :focusable focusable
                            :doc doc)
                      items)))))))
    (sort items
          (lambda (a b)
            (let ((ya (plist-get a :y)) (yb (plist-get b :y))
                  (xa (plist-get a :x)) (xb (plist-get b :x)))
              (cond
               ((/= ya yb) (< ya yb))
               ((/= xa xb) (< xa xb))
               (t (< (plist-get a :doc) (plist-get b :doc)))))))))

;;;; On-demand zero-occlusion hint overlay placement

(defun etaf--jump-delete-overlays (runtime)
  "Remove all active quick-jump buffer overlays on RUNTIME."
  (when runtime
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (dolist (ov (overlays-in (point-min) (point-max)))
            (when (overlay-get ov 'etaf-jump-overlay)
              (delete-overlay ov))))))))

(defun etaf--jump-spacer-cols (pos cw)
  "Return blank column count if POS is a pure blank spacer, else nil."
  (let ((disp (get-text-property pos 'display)))
    (cond
     ((and (consp disp) (eq (car disp) 'space))
      (let ((w (plist-get (cdr disp) :width)))
        (cond
         ((and (consp w) (numberp (car w)) (> (car w) 0))
          (max 1 (/ (round (car w)) (max 1 cw))))
         ((and (numberp w) (> w 0)) (round w)))))
     ((and (null disp) (eq (char-after pos) ?\s))
      (let ((prev-sp (and (> pos (point-min))
                          (null (get-text-property (1- pos) 'display))
                          (eq (char-after (1- pos)) ?\s)))
            (next-sp (and (< (1+ pos) (point-max))
                          (null (get-text-property (1+ pos) 'display))
                          (eq (char-after (1+ pos)) ?\s))))
        (when (or prev-sp next-sp) 1))))))

(defun etaf--jump-find-blank-run (beg end min-cols cw)
  "Find the widest blank spacer run `(:start :stop :cols :face)' in [BEG, END)."
  (let ((pos beg)
        (limit (min end (point-max)))
        (best nil))
    (while (< pos limit)
      (let ((sc (etaf--jump-spacer-cols pos cw)))
        (if (not sc)
            (setq pos (1+ pos))
          (let ((p0 pos)
                (cols sc)
                (face (get-text-property pos 'face)))
            (setq pos (1+ pos))
            (while (and (< pos limit)
                        (let ((nc (etaf--jump-spacer-cols pos cw)))
                          (when nc
                            (setq cols (+ cols nc)
                                  pos (1+ pos))
                            t))))
            (when (and (>= cols min-cols)
                       (or (null best) (> cols (plist-get best :cols))))
              (setq best (list :start p0 :stop pos :cols cols :face face)))))))
    best))

(defun etaf--jump-display-free-span (spans min-cols)
  "Find earliest display-free subspan `(START STOP COLS)' across Ebox SPANS."
  (let ((best nil)
        (fallback nil))
    (dolist (span spans (or best fallback))
      (unless best
        (let ((pos (cadr span))
              (limit (min (cddr span) (point-max))))
          (while (and (< pos limit) (null best))
            (while (and (< pos limit)
                        (or (get-text-property pos 'display)
                            (eq (char-after pos) ?\n)))
              (setq pos (1+ pos)))
            (let ((st pos) (cols 0))
              (while (and (< pos limit)
                          (< cols min-cols)
                          (not (get-text-property pos 'display))
                          (not (eq (char-after pos) ?\n)))
                (setq cols (+ cols (max 1 (char-width (char-after pos))))
                      pos (1+ pos)))
              (when (> pos st)
                (let ((cand (list st pos cols)))
                  (if (>= cols min-cols)
                      (setq best cand)
                    (unless fallback (setq fallback cand))))))))))))

(defun etaf--jump-primary-span (spans)
  "Return the earliest row span `(ROW BEG . END)' containing visible text."
  (or (cl-find-if
       (lambda (span)
         (let ((pos (cadr span))
               (end (min (cddr span) (point-max)))
               (found nil))
           (while (and (< pos end) (not found))
             (when (and (null (get-text-property pos 'display))
                        (not (memq (char-after pos) '(?\s ?\n ?│ ?▎ ?▏ ?┃ ?║))))
               (setq found t))
             (setq pos (1+ pos)))
           found))
       spans)
      (car spans)))

(defun etaf--jump-badge-face ()
  "Return high-legibility Theme face plist for quick-jump hint badges."
  (let ((accent (or (etaf-theme-value :ui-accent) "#2563EB"))
        (fg (or (etaf-theme-value :ui-accent-fg) "#FFFFFF")))
    (list :background accent :foreground fg :weight 'bold :extend nil)))

(defun etaf--jump-pad-badge (label cols badge-face bg-face)
  "Format hint LABEL inside COLS columns using BADGE-FACE and BG-FACE."
  (let* ((lw (string-width label))
         (cap-cols (min cols (max lw (if (<= lw 1) (min cols 2) lw))))
         (pad-l (max 0 (/ (- cap-cols lw) 2)))
         (pad-r (max 0 (- cap-cols lw pad-l)))
         (badge (propertize (concat (make-string pad-l ?\s)
                                    label
                                    (make-string pad-r ?\s))
                            'face badge-face))
         (rem (- cols cap-cols)))
    (if (<= rem 0)
        badge
      (let* ((left (max 0 (- rem 1)))
             (right (- rem left)))
        (concat (if (> left 0) (propertize (make-string left ?\s) 'face bg-face) "")
                badge
                (if (> right 0) (propertize (make-string right ?\s) 'face bg-face) ""))))))

(defun etaf--jump-line-blank-at (line-idx col-x min-cols cw)
  "Find blank/spacer run on LINE-IDX overlapping COL-X with >= MIN-COLS width.
Returns `(:start POS :stop POS :span-col C :cols N :offset OFF :face FACE)'."
  (save-excursion
    (goto-char (point-min))
    (forward-line line-idx)
    (let ((pos (line-beginning-position))
          (eol (line-end-position))
          (col 0)
          (found nil))
      (while (and (< pos eol) (null found))
        (let* ((disp (get-text-property pos 'display))
               (sc (or (etaf--jump-spacer-cols pos cw)
                       (and (null disp) (eq (char-after pos) ?\s) 1))))
          (if (not sc)
              (setq col (+ col (max 1 (char-width (char-after pos))))
                    pos (1+ pos))
            (let ((p0 pos)
                  (c0 col)
                  (cols sc)
                  (face (get-text-property pos 'face)))
              (setq pos (1+ pos)
                    col (+ col sc))
              (while (and (< pos eol)
                          (let* ((d2 (get-text-property pos 'display))
                                 (nc (or (etaf--jump-spacer-cols pos cw)
                                         (and (null d2) (eq (char-after pos) ?\s) 1))))
                            (when nc
                              (setq cols (+ cols nc)
                                    pos (1+ pos)
                                    col (+ col nc))
                              t))))
              (when (and (>= cols min-cols)
                         (<= c0 (+ col-x min-cols))
                         (>= (+ c0 cols) col-x))
                (let ((off (max 0 (min (- cols min-cols) (- col-x c0)))))
                  (setq found (list :start p0 :stop pos :span-col c0
                                    :cols cols :offset off :face face))))))))
      found)))

(defun etaf--jump-render-spacer-group (buf start stop cols face placements bface)
  "Paint multiple quick-jump PLACEMENTS `((OFF MIN-COLS REST) ...)' in one run."
  (let* ((sorted (sort (copy-sequence placements)
                       (lambda (a b) (< (nth 0 a) (nth 0 b)))))
         (cursor 0)
         (chunks nil)
         (labels nil))
    (dolist (pl sorted)
      (let* ((want (nth 0 pl))
             (mcols (nth 1 pl))
             (rest (nth 2 pl))
             (pos (max cursor want)))
        (when (<= (+ pos mcols) cols)
          (when (> pos cursor)
            (push (propertize (make-string (- pos cursor) ?\s) 'face face) chunks))
          (push (etaf--jump-pad-badge rest mcols bface face) chunks)
          (push rest labels)
          (setq cursor (+ pos mcols)))))
    (when (< cursor cols)
      (push (propertize (make-string (- cols cursor) ?\s) 'face face) chunks))
    (when labels
      (let ((ov (make-overlay start stop buf t nil)))
        (overlay-put ov 'etaf-jump-overlay t)
        (overlay-put ov 'etaf-cue-labels (nreverse labels))
        (overlay-put ov 'priority 210)
        (overlay-put ov 'evaporate t)
        (overlay-put ov 'display (apply #'concat (nreverse chunks)))))))

(defun etaf--jump-render-overlay (runtime state)
  "Render quick-jump hint badges for STATE on RUNTIME."
  (etaf--jump-delete-overlays runtime)
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((buf (etaf-runtime-buffer runtime))
           (prefix (or (plist-get state :prefix) ""))
           (items (plist-get state :items))
           (matched (cl-remove-if-not
                     (lambda (it) (string-prefix-p prefix (plist-get it :code)))
                     items)))
      (when (and matched (buffer-live-p buf))
        (with-current-buffer buf
          (let* ((metrics (ebox-display-metrics buf))
                 (cw (max 1 (or (plist-get metrics :char-width) 1)))
                 (bface (etaf--jump-badge-face))
                 (total-lines (count-lines (point-min) (point-max)))
                 (spacer-groups (make-hash-table :test #'equal)))
            (dolist (it matched)
              (let* ((ref (plist-get it :ref))
                     (code (plist-get it :code))
                     (rest (upcase (substring code (length prefix))))
                     (min-cols (max 2 (string-width rest))))
                (when (not (string-empty-p rest))
                  (when-let* ((node (etaf-runtime-host-node runtime ref))
                              (spans (ebox-node-row-spans node))
                              (geo (ebox-node-geometry node))
                              (prim (etaf--jump-primary-span spans)))
                    (let* ((blank (etaf--jump-find-blank-run
                                   (cadr prim) (cddr prim) min-cols cw))
                           (adj-blank
                            (when (null blank)
                              (let* ((y (or (car-safe prim) (plist-get geo :y) 0))
                                     (col-x (/ (max 0 (or (plist-get geo :x) 0)) cw)))
                                (or (and (< (1+ y) total-lines)
                                         (etaf--jump-line-blank-at (1+ y) col-x min-cols cw))
                                    (and (> y 0)
                                         (etaf--jump-line-blank-at (1- y) col-x min-cols cw)))))))
                      (cond
                       (blank
                        (let* ((st (plist-get blank :start))
                               (sp (plist-get blank :stop))
                               (cols (plist-get blank :cols))
                               (ov (make-overlay st sp buf t nil)))
                          (overlay-put ov 'etaf-jump-overlay t)
                          (overlay-put ov 'etaf-cue-labels (list rest))
                          (overlay-put ov 'priority 210)
                          (overlay-put ov 'evaporate t)
                          (overlay-put ov 'display
                                       (etaf--jump-pad-badge
                                        rest cols bface (plist-get blank :face)))))
                       (adj-blank
                        (let* ((st (plist-get adj-blank :start))
                               (sp (plist-get adj-blank :stop))
                               (key (cons st sp))
                               (entry (or (gethash key spacer-groups)
                                          (puthash key
                                                   (list :start st :stop sp
                                                         :cols (plist-get adj-blank :cols)
                                                         :face (plist-get adj-blank :face)
                                                         :placements nil)
                                                   spacer-groups))))
                          (plist-put entry :placements
                                     (cons (list (plist-get adj-blank :offset) min-cols rest)
                                           (plist-get entry :placements)))))
                       (t
                        (when-let* ((fspan (etaf--jump-display-free-span spans min-cols)))
                          (let* ((st (nth 0 fspan))
                                 (sp (nth 1 fspan))
                                 (cols (nth 2 fspan))
                                 (ov (make-overlay st sp buf t nil)))
                            (overlay-put ov 'etaf-jump-overlay t)
                            (overlay-put ov 'etaf-cue-labels (list rest))
                            (overlay-put ov 'priority 210)
                            (overlay-put ov 'evaporate t)
                            (overlay-put ov 'display
                                         (etaf--jump-pad-badge
                                          rest cols bface
                                          (get-text-property st 'face))))))))))))
            (maphash (lambda (_k entry)
                       (etaf--jump-render-spacer-group
                        buf
                        (plist-get entry :start)
                        (plist-get entry :stop)
                        (plist-get entry :cols)
                        (plist-get entry :face)
                        (plist-get entry :placements)
                        bface))
                     spacer-groups)))))))

(defun etaf--jump-stop (runtime &optional restore-focus)
  "Tear down any active quick-jump overlay and transient map on RUNTIME."
  (when runtime
    (etaf--jump-delete-overlays runtime)
    (when-let* ((st (etaf-runtime-ext-get runtime 'quick-jump-state)))
      (let ((prev-focus (plist-get st :prev-focus)))
        (etaf-runtime-ext-rem runtime 'quick-jump-state)
        (when-let* ((exit-fn (plist-get st :exit-map)))
          (when (functionp exit-fn)
            (funcall exit-fn)))
        (when (and restore-focus
                   (etaf-runtime-mounted-p runtime)
                   prev-focus
                   (etaf-host-ref-position runtime prev-focus))
          (etaf-focus runtime prev-focus))))))

(defun etaf--jump-activate-target (runtime target)
  "Focus and activate quick-jump TARGET plist on RUNTIME."
  (let* ((ref (plist-get target :ref))
         (has-press (plist-get target :press)))
    (when (etaf-runtime-mounted-p runtime)
      (when (and (plist-get target :focusable)
                 (etaf-host-ref-position runtime ref))
        (etaf-focus runtime ref))
      (when has-press
        (etaf-dispatch-event runtime ref 'press)))))

(defun etaf--jump-handle-char (runtime ch)
  "Feed single hint character CH (or `:backspace') into RUNTIME's quick-jump."
  (let ((st (and runtime (etaf-runtime-ext-get runtime 'quick-jump-state))))
    (if (null st)
        :cancelled
      (let* ((items (plist-get st :items))
             (old-prefix (or (plist-get st :prefix) ""))
             (prefix (if (eq ch :backspace)
                         (if (> (length old-prefix) 0)
                             (substring old-prefix 0 (1- (length old-prefix)))
                           "")
                       (concat old-prefix (downcase ch))))
             (matches (cl-remove-if-not
                       (lambda (it) (string-prefix-p prefix (plist-get it :code)))
                       items)))
        (cond
         ((null matches)
          (etaf--jump-stop runtime t)
          :cancelled)
         ((and (not (eq ch :backspace))
               (= (length matches) 1)
               (string= (plist-get (car matches) :code) prefix))
          (let ((target (car matches)))
            (etaf--jump-stop runtime nil)
            (etaf--jump-activate-target runtime target)
            :activated))
         (t
          (let ((next (plist-put (copy-sequence st) :prefix prefix)))
            (etaf-runtime-ext-put runtime 'quick-jump-state next)
            (etaf--jump-render-overlay runtime next)
            :prefix)))))))

(defun etaf--jump-install-transient (runtime)
  "Install transient keymap capturing hint letters for RUNTIME's quick-jump."
  (unless noninteractive
    (let* ((alpha (if (and (stringp etaf-key-quick-jump-alphabet)
                           (>= (length etaf-key-quick-jump-alphabet) 4))
                      etaf-key-quick-jump-alphabet
                    "asdfghjklqwertyuiop"))
           (map (make-sparse-keymap)))
      (cl-loop for c across alpha
               for s = (char-to-string (downcase c))
               do (let ((key s))
                    (define-key map key
                      (lambda () (interactive) (etaf--jump-handle-char runtime key)))
                    (define-key map (upcase key)
                      (lambda () (interactive) (etaf--jump-handle-char runtime key)))))
      (dolist (bs (list (kbd "DEL") (kbd "<backspace>")))
        (define-key map bs
          (lambda () (interactive) (etaf--jump-handle-char runtime :backspace))))
      (define-key map [escape]
        (lambda () (interactive) (etaf--jump-stop runtime t)))
      (let ((exit-fn
             (etaf-transient-begin
              map
              :keep-pred (lambda ()
                           (and (etaf-runtime-mounted-p runtime)
                                (etaf-runtime-ext-get runtime 'quick-jump-state)
                                t))
              :on-exit (lambda ()
                         (when (etaf-runtime-ext-get runtime 'quick-jump-state)
                           (etaf--jump-stop runtime t)))
              :prompt "Quick Jump: type hint letters, Backspace undo, Esc/C-g cancel")))
        (when-let* ((st (etaf-runtime-ext-get runtime 'quick-jump-state)))
          (etaf-runtime-ext-put runtime 'quick-jump-state
                                (plist-put (copy-sequence st) :exit-map exit-fn)))))))

;;;###autoload
(defun etaf-quick-jump (&optional pane-only runtime)
  "Show prefix-free quick-jump hints on visible controls in mounted RUNTIME.
With prefix argument PANE-ONLY, restrict labels to the active pane."
  (interactive "P")
  (setq runtime (etaf-runtime-require-mounted runtime))
  (if (etaf-runtime-ext-get runtime 'quick-jump-state)
      (progn
        (etaf--jump-stop runtime t)
        nil)
    (let ((targets (etaf--jump-collect-targets runtime pane-only)))
      (if (null targets)
          (progn
            (unless noninteractive
              (let ((message-log-max nil))
                (message "No visible interactive targets in scope")))
            nil)
        (let* ((codes (etaf--jump-generate-codes (length targets)))
               (items (cl-mapcar (lambda (tgt code)
                                   (plist-put (copy-sequence tgt) :code code))
                                 targets codes))
               (state (list :prefix ""
                            :items items
                            :pane-only (and pane-only t)
                            :prev-focus (etaf-focused-host-ref runtime))))
          (etaf-runtime-ext-put runtime 'quick-jump-state state)
          (etaf--jump-render-overlay runtime state)
          (etaf--jump-install-transient runtime)
          (mapcar (lambda (it) (cons (plist-get it :code) (plist-get it :ref)))
                  items))))))

;;;###autoload
(defun etaf-quick-jump-input (keys &optional runtime)
  "Feed hint letter string KEYS into RUNTIME's active quick-jump session."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let ((result :cancelled))
    (when (stringp keys)
      (cl-loop for ch across keys
               while (etaf-runtime-ext-get runtime 'quick-jump-state)
               do (setq result (etaf--jump-handle-char runtime (char-to-string ch)))))
    result))

;;;###autoload
(defun etaf-quick-jump-cancel (&optional runtime)
  "Cancel any active quick-jump hint overlay on mounted RUNTIME."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--jump-stop runtime t)
  t)

;;;; Pure-keyboard Caret / Visual text selection and copy mode

(defun etaf--caret-clean-text (raw)
  "Trim trailing canvas padding spaces on each line of RAW."
  (let* ((lines (split-string (substring-no-properties (or raw "")) "\n"))
         (trimmed (mapcar (lambda (line) (string-trim-right line "[ \t]+")) lines)))
    (string-trim (string-join trimmed "\n"))))

(defun etaf--caret-stop (runtime)
  "Exit keyboard caret selection mode on RUNTIME and restore canvas state."
  (when runtime
    (when-let* ((st (etaf-runtime-ext-get runtime 'caret-state)))
      (etaf-runtime-ext-rem runtime 'caret-state)
      (when-let* ((exit-fn (plist-get st :exit-map)))
        (when (functionp exit-fn)
          (funcall exit-fn)))
      (let ((buf (etaf-runtime-buffer runtime)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when mark-active (deactivate-mark))
            (setq-local cursor-type (plist-get st :cursor-type))
            (setq-local ebox-allow-text-selection (plist-get st :allow-sel))
            (when-let* ((focus (plist-get st :focus)))
              (when (and (etaf-runtime-mounted-p runtime)
                         (etaf-host-ref-position runtime focus))
                (etaf-focus runtime focus)))))))))

(defun etaf--caret-extract-scoped-text (beg end scope-node)
  "Extract buffer text in [BEG, END], clipped to SCOPE-NODE row spans if set."
  (if (and scope-node (ebox-node-row-spans scope-node))
      (let (chunks)
        (dolist (span (ebox-node-row-spans scope-node))
          (let* ((sbeg (cadr span))
                 (send (cddr span))
                 (lo (max beg sbeg))
                 (hi (min end send)))
            (when (< lo hi)
              (push (buffer-substring-no-properties lo hi) chunks))))
        (string-join (nreverse chunks) "\n"))
    (buffer-substring-no-properties beg end)))

(defun etaf--caret-copy-and-exit (runtime)
  "Copy active region (or current line) in RUNTIME and leave caret mode."
  (let* ((buf (etaf-runtime-buffer runtime))
         (st (etaf-runtime-ext-get runtime 'caret-state))
         (scope-node (plist-get st :scope-node))
         (text nil))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((beg (if (use-region-p) (region-beginning) (line-beginning-position)))
              (end (if (use-region-p) (region-end) (line-end-position))))
          (setq text (etaf--caret-clean-text
                      (etaf--caret-extract-scoped-text beg end scope-node))))))
    (etaf--caret-stop runtime)
    (when (and (stringp text) (not (string-empty-p text)))
      (kill-new text)
      (unless noninteractive
        (message "Copied %d chars" (length text))))
    text))

(defun etaf--caret-make-map (runtime)
  "Build transient keymap for Caret reading and selection mode on RUNTIME."
  (let* ((map (make-sparse-keymap))
         (scope-node (plist-get (etaf-runtime-ext-get runtime 'caret-state) :scope-node))
         (bounds (and scope-node (ebox-node-bounds scope-node t)))
         (go-beg (lambda ()
                   (interactive)
                   (goto-char (if bounds (car bounds) (point-min)))))
         (go-end (lambda ()
                   (interactive)
                   (goto-char (if bounds (max (car bounds) (1- (cdr bounds)))
                                (point-max)))))
         (toggle-mark (lambda ()
                        (interactive)
                        (if mark-active (deactivate-mark) (push-mark (point) t t))))
         (copy-fn (lambda () (interactive) (etaf--caret-copy-and-exit runtime)))
         (stop-fn (lambda () (interactive) (etaf--caret-stop runtime))))
    (dolist (pair (list (cons [left] #'backward-char)
                        (cons [right] #'forward-char)
                        (cons [up] #'previous-line)
                        (cons [down] #'next-line)
                        (cons (kbd "h") #'backward-char)
                        (cons (kbd "l") #'forward-char)
                        (cons (kbd "k") #'previous-line)
                        (cons (kbd "j") #'next-line)
                        (cons (kbd "C-b") #'backward-char)
                        (cons (kbd "C-f") #'forward-char)
                        (cons (kbd "C-p") #'previous-line)
                        (cons (kbd "C-n") #'next-line)
                        (cons (kbd "C-a") #'beginning-of-line)
                        (cons (kbd "C-e") #'end-of-line)
                        (cons (kbd "0") #'beginning-of-line)
                        (cons (kbd "$") #'end-of-line)
                        (cons (kbd "M-f") #'forward-word)
                        (cons (kbd "M-b") #'backward-word)
                        (cons (kbd "g") go-beg)
                        (cons (kbd "M-<") go-beg)
                        (cons (kbd "G") go-end)
                        (cons (kbd "M->") go-end)
                        (cons (kbd "C-v") #'ebox-scroll-page-down)
                        (cons (kbd "M-v") #'ebox-scroll-page-up)
                        (cons [next] #'ebox-scroll-page-down)
                        (cons [prior] #'ebox-scroll-page-up)))
      (define-key map (car pair) (cdr pair)))
    (dolist (k (list (kbd "SPC") (kbd "v") (kbd "C-SPC") (kbd "C-@")))
      (define-key map k toggle-mark))
    (dolist (k (list (kbd "w") (kbd "M-w") (kbd "y") (kbd "RET") [return]))
      (define-key map k copy-fn))
    (dolist (k (list [escape] (kbd "q")))
      (define-key map k stop-fn))
    (when (and (stringp etaf-key-caret-toggle)
               (not (string-empty-p etaf-key-caret-toggle)))
      (define-key map (kbd etaf-key-caret-toggle) stop-fn))
    map))

;;;###autoload
(defun etaf-caret-toggle (&optional runtime)
  "Toggle pure-keyboard caret reading and text-selection mode on RUNTIME."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (if (etaf-runtime-ext-get runtime 'caret-state)
      (progn (etaf--caret-stop runtime) nil)
    (etaf--jump-stop runtime)
    (let ((buf (etaf-runtime-buffer runtime)))
      (with-current-buffer buf
        (let* ((focus (etaf-focused-host-ref runtime))
               (chain (etaf-keys-chain runtime))
               (top-ref (car (last chain)))
               (scope-node (and top-ref
                                (etaf-keys-boundary-p runtime top-ref)
                                (etaf-runtime-host-node runtime top-ref)))
               (pos (and focus (etaf-host-ref-position runtime focus)))
               (state (list :cursor-type cursor-type
                            :allow-sel (and (boundp 'ebox-allow-text-selection)
                                            ebox-allow-text-selection)
                            :focus focus
                            :scope-node scope-node)))
          (setq-local cursor-type 'box)
          (setq-local ebox-allow-text-selection t)
          (when (and (integerp pos) (>= pos (point-min)) (<= pos (point-max)))
            (goto-char pos))
          (etaf-runtime-ext-put runtime 'caret-state state)
          (unless noninteractive
            (let ((exit-fn
                   (etaf-transient-begin
                    (etaf--caret-make-map runtime)
                    :keep-pred (lambda ()
                                 (and (etaf-runtime-mounted-p runtime)
                                      (etaf-runtime-ext-get runtime 'caret-state)
                                      t))
                    :on-exit (lambda ()
                               (when (etaf-runtime-ext-get runtime 'caret-state)
                                 (etaf--caret-stop runtime)))
                    :prompt "Caret Mode: arrows/hjkl move · SPC/v mark · w/RET copy · Esc/C-g exit")))
              (etaf-runtime-ext-put runtime 'caret-state
                                    (plist-put (copy-sequence state) :exit-map exit-fn))))
          t)))))

;;;###autoload
(defun etaf-caret-active-p (&optional runtime)
  "Return non-nil while keyboard caret selection mode is active on RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (and (etaf-runtime-ext-get runtime 'caret-state) t))

(defun etaf--jump-cleanup (runtime)
  "Clean up active quick-jump and caret sessions when RUNTIME unmounts."
  (etaf--jump-stop runtime)
  (etaf--caret-stop runtime))

(defun etaf--jump-bind-base (map _modal-p)
  "Register quick-jump and caret fallback keys on base keymap MAP."
  (when (and (stringp etaf-key-quick-jump)
             (not (string-empty-p etaf-key-quick-jump)))
    (define-key map (vconcat (kbd etaf-key-quick-jump)) #'etaf-quick-jump))
  (when (and (stringp etaf-key-caret-toggle)
             (not (string-empty-p etaf-key-caret-toggle)))
    (define-key map (vconcat (kbd etaf-key-caret-toggle)) #'etaf-caret-toggle)))

(add-hook 'etaf-keys-base-binding-functions #'etaf--jump-bind-base)
(add-hook 'etaf-runtime-unmount-functions #'etaf--jump-cleanup)

(provide 'etaf-jump)
;;; etaf-jump.el ends here
