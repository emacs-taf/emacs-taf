;;; etaf-jump.el --- On-demand Vimium quick-jump hints and caret copy mode -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Single on-demand spatial escape hatch (`etaf-quick-jump', default `M-f') and
;; pure-keyboard text selection/copy mode (`etaf-caret-toggle', default `C-c v').
;; Runs zero background timers, zero scroll/flush hooks and zero permanent UI
;; badges at rest.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-pane)

(defvar ebox-allow-text-selection)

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

;;;; On-demand hint overlay placement

(defun etaf--jump-delete-overlays (runtime)
  "Remove all active quick-jump buffer overlays on RUNTIME."
  (when runtime
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (dolist (ov (overlays-in (point-min) (point-max)))
            (when (overlay-get ov 'etaf-jump-overlay)
              (delete-overlay ov))))))))

;; Every badge hugs the left edge of its target's label.  It takes the blank
;; padding right before the label, stopping where the background changes so it
;; never bleeds into a neighbouring box.  When that padding is too narrow it
;; takes the first wide enough blank run after the label inside the target, and
;; covers label glyphs only when the target has no such blank at all.  The hidden text collapses to nothing and a
;; `before-string' (where nested pixel spacers are honoured, unlike a `display'
;; string) redraws exactly the pixels it hid, so showing hints moves nothing.

(defconst etaf--jump-badge-pad 2
  "Pixels of badge background on each side of a hint label, when room allows.")

(defconst etaf--jump-badge-gap 3
  "Pixels of blank kept between a badge and its target label, when room allows.")

(defun etaf--jump-blank-p (pos)
  "Return non-nil when POS is a blank space or pixel spacer."
  (let ((disp (get-text-property pos 'display)))
    (if disp
        (and (consp disp) (eq (car disp) 'space))
      (eq (char-after pos) ?\s))))

(defun etaf--jump-char-px (pos cw)
  "Return the pixel width of the character at POS on a CW-pixel column grid."
  (let* ((disp (get-text-property pos 'display))
         (w (and (consp disp) (eq (car disp) 'space)
                 (plist-get (cdr disp) :width))))
    (cond
     ((and (consp w) (numberp (car w))) (max 0 (round (car w))))
     ((numberp w) (round (* w cw)))
     (t (* cw (max 1 (char-width (char-after pos))))))))

(defun etaf--jump-face-bg (pos)
  "Return the background colour the face at POS paints, or nil."
  (let ((face (get-text-property pos 'face)))
    (cl-some (lambda (f)
               (cond ((and (consp f) (keywordp (car f))) (plist-get f :background))
                     ((facep f) (face-background f nil t))))
             (if (and (consp face) (not (keywordp (car face)))) face (list face)))))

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

(defun etaf--jump-filler (px face)
  "Return a blank string exactly PX pixels wide painted in FACE."
  (if (<= px 0)
      ""
    (propertize " " 'display (list 'space :width (list px)) 'face face)))

(defun etaf--jump-label-start (span used)
  "Return the first label position in row SPAN `(ROW BEG . END)' not in USED."
  (let ((pos (cadr span))
        (end (min (cddr span) (point-max))))
    (while (and (< pos end)
                (or (etaf--jump-blank-p pos)
                    (memq (char-after pos) '(?\n ?│ ?▎ ?▏ ?┃ ?║))))
      (setq pos (1+ pos)))
    (when (>= pos end) (setq pos (cadr span)))
    (let ((hit nil))
      (while (setq hit (cl-find-if (lambda (r) (and (>= pos (car r)) (< pos (cdr r))))
                                   used))
        (setq pos (cdr hit))))
    pos))

(defun etaf--jump-used-p (pos used)
  "Return non-nil when POS lies in one of the USED `(BEG . END)' regions."
  (cl-find-if (lambda (r) (and (>= pos (car r)) (< pos (cdr r)))) used))

(defun etaf--jump-badge-region (start limit want room cw used)
  "Return `(BEG END PX SIDE)' for a badge of WANT..ROOM pixels near START.
SIDE is `before' when the badge fills the blank padding left of START (the
label start) and `after' when it fills a blank run between START and LIMIT.
Only blanks sharing one background are taken, never positions in USED.  With
no wide enough blank, label glyphs from START are covered.  CW is the column
width in pixels."
  (let* ((bol (save-excursion (goto-char start) (line-beginning-position)))
         (eol (min limit (save-excursion (goto-char start) (line-end-position))))
         (bg (and (> start bol) (etaf--jump-face-bg (1- start))))
         (beg start)
         (px 0))
    (while (and (< px room) (> beg bol)
                (etaf--jump-blank-p (1- beg))
                (equal (etaf--jump-face-bg (1- beg)) bg)
                (not (etaf--jump-used-p (1- beg) used)))
      (setq beg (1- beg)
            px (+ px (etaf--jump-char-px beg cw))))
    (if (>= px want)
        (list beg start px 'before)
      (or (let ((pos start) (found nil))
            (while (and (< pos eol) (not found))
              (if (or (not (etaf--jump-blank-p pos)) (etaf--jump-used-p pos used))
                  (setq pos (1+ pos))
                (let ((rbeg pos) (rpx 0) (rbg (etaf--jump-face-bg pos)))
                  (while (and (< pos eol) (< rpx room)
                              (etaf--jump-blank-p pos)
                              (equal (etaf--jump-face-bg pos) rbg)
                              (not (etaf--jump-used-p pos used)))
                    (setq rpx (+ rpx (etaf--jump-char-px pos cw))
                          pos (1+ pos)))
                  (when (>= rpx want)
                    (setq found (list rbeg pos rpx 'after))))))
            found)
          (let ((end start))
            (while (and (< px want) (< end eol))
              (setq px (+ px (etaf--jump-char-px end cw))
                    end (1+ end)))
            (list beg end px 'before))))))

(defun etaf--jump-badge-string (label bpx want gap rest after bface gface)
  "Return LABEL centred in a BPX-pixel badge in BFACE, with blank pixels.
WANT is the pixel width of LABEL.  GAP blank pixels in GFACE separate the
badge from its target label and REST blank pixels fill the far side: the
string reads REST, badge, GAP, or with AFTER non-nil GAP, badge, REST."
  (let* ((pad-l (/ (- bpx want) 2))
         (badge (concat (etaf--jump-filler pad-l bface)
                        (propertize label 'face bface)
                        (etaf--jump-filler (- bpx want pad-l) bface))))
    (if after
        (concat (etaf--jump-filler gap gface) badge (etaf--jump-filler rest gface))
      (concat (etaf--jump-filler rest gface) badge (etaf--jump-filler gap gface)))))

(defun etaf--jump-merge-face (top under)
  "Return face plist TOP plus the line rules of face value UNDER.
UNDER is the face of the covered padding; its `:underline' and `:overline'
rules (such as a bar's bottom border) continue under the badge, while its font
is ignored so the label keeps the default column width."
  (let ((faces (if (and (consp under) (not (keywordp (car under))))
                   under
                 (list under)))
        (extra nil))
    (dolist (f faces)
      (dolist (attr '(:underline :overline))
        (let ((v (cond ((and (consp f) (keywordp (car f))) (plist-get f attr))
                       ((facep f) (face-attribute f attr nil t)))))
          (when (and v (not (eq v 'unspecified)) (not (plist-member extra attr)))
            (setq extra (plist-put extra attr v))))))
    (append top extra)))

(defun etaf--jump-render-overlay (runtime state)
  "Render quick-jump hint badges for STATE on RUNTIME."
  (etaf--jump-delete-overlays runtime)
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((buf (etaf-runtime-buffer runtime))
           (prefix (or (plist-get state :prefix) ""))
           (matched (cl-remove-if-not
                     (lambda (it) (string-prefix-p prefix (plist-get it :code)))
                     (plist-get state :items))))
      (when (and matched (buffer-live-p buf))
        (with-current-buffer buf
          (let* ((cw (max 1 (or (plist-get (ebox-display-metrics buf) :char-width) 1)))
                 (bface (etaf--jump-badge-face))
                 (used nil))
            (dolist (it matched)
              (let* ((label (upcase (substring (plist-get it :code) (length prefix))))
                     (node (etaf-runtime-host-node runtime (plist-get it :ref)))
                     (spans (and node (ebox-node-row-spans node))))
                (when (and spans (not (string-empty-p label)))
                  (let* ((want (* cw (string-width label)))
                         (ideal (+ want (* 2 etaf--jump-badge-pad)))
                         (room (+ ideal etaf--jump-badge-gap))
                         (span (etaf--jump-primary-span spans))
                         (start (etaf--jump-label-start span used))
                         (region (etaf--jump-badge-region
                                  start (cddr span) want room cw used))
                         (beg (nth 0 region))
                         (end (nth 1 region))
                         (px (nth 2 region))
                         (after (eq (nth 3 region) 'after)))
                    (when (and (< beg end) (>= px want))
                      (let* ((ov (make-overlay beg end buf t nil))
                             (gap (min etaf--jump-badge-gap (- px want)))
                             (bpx (min ideal (- px gap)))
                             (gface (get-text-property beg 'face)))
                        (overlay-put ov 'etaf-jump-overlay t)
                        (overlay-put ov 'etaf-cue-labels (list label))
                        (overlay-put ov 'priority 210)
                        (overlay-put ov 'evaporate t)
                        (overlay-put ov 'display '(space :width (0)))
                        (overlay-put ov 'before-string
                                     (etaf--jump-badge-string
                                      label bpx want gap (- px bpx gap) after
                                      (etaf--jump-merge-face bface gface)
                                      gface))
                        (push (cons beg end) used)))))))))))))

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

;;;; Read-only Text Cursor (`caret') modality

(defun etaf--caret-visible-cursor (current)
  "Resolve visible native `cursor-type' from CURRENT or Emacs default."
  (or (and current current)
      (default-value 'cursor-type)
      'box))

(defun etaf--caret-activate-at-point (runtime)
  "Activate an enabled pressable Host directly under point in RUNTIME, if any."
  (when (etaf-runtime-mounted-p runtime)
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when-let* ((node (ebox-node-at (point) buf))
                      (ref (etaf-runtime-node-host-ref runtime node))
                      (target (etaf--activation-target runtime ref)))
            (etaf-caret-exit runtime)
            (etaf--dispatch-activation runtime target)))))))

(defun etaf--caret-cycle-pane (runtime delta)
  "Cycle `ebox-cursor-locked-pane' across visible panes by DELTA (`1' or `-1')."
  (when (etaf-runtime-mounted-p runtime)
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (let* ((scope (etaf-keys-scope-root runtime))
                 (panes (ebox-cursor-panes buf scope)))
            (when panes
              (let* ((cur (or ebox-cursor-locked-pane (ebox-cursor-pane-at (point) buf)))
                     (idx (or (cl-position cur panes :test #'eq) 0))
                     (next (nth (mod (+ idx delta) (length panes)) panes))
                     (pos (ebox-cursor-first-text-position next buf)))
                (when mark-active (deactivate-mark))
                (setq-local ebox-cursor-locked-pane next)
                (when (integerp pos)
                  (goto-char pos)
                  (dolist (win (get-buffer-window-list buf nil t))
                    (set-window-point win pos)))))))))))

(defun etaf--caret-make-map (runtime)
  "Build native Emacs cursor and selection keymap for `caret' state on RUNTIME."
  (let ((map (make-sparse-keymap))
        (stop-fn (lambda () (interactive) (etaf-caret-exit runtime)))
        (ret-fn (lambda () (interactive) (etaf--caret-activate-at-point runtime)))
        (tab-fwd (lambda () (interactive) (etaf--caret-cycle-pane runtime 1)))
        (tab-bwd (lambda () (interactive) (etaf--caret-cycle-pane runtime -1))))
    ;; Shadow unbound printable ASCII so single-letter app shortcuts never
    ;; fire on read-only prose, while C-SPC, M-w, C-s/C-r, C-u and Shift-motion
    ;; pass straight through to native Emacs commands.
    (dolist (ch (number-sequence 33 126))
      (define-key map (vector ch) #'ignore))
    (dolist (ch (number-sequence ?0 ?9))
      (define-key map (vector ch) #'digit-argument))
    (define-key map "-" #'negative-argument)
    (dolist (pair (list (cons [right] #'ebox-cursor-forward-char)
                        (cons (kbd "C-f") #'ebox-cursor-forward-char)
                        (cons [left] #'ebox-cursor-backward-char)
                        (cons (kbd "C-b") #'ebox-cursor-backward-char)
                        (cons [down] #'ebox-cursor-next-line)
                        (cons (kbd "C-n") #'ebox-cursor-next-line)
                        (cons [up] #'ebox-cursor-previous-line)
                        (cons (kbd "C-p") #'ebox-cursor-previous-line)
                        (cons (kbd "C-a") #'ebox-cursor-beginning-of-line)
                        (cons [home] #'ebox-cursor-beginning-of-line)
                        (cons (kbd "C-e") #'ebox-cursor-end-of-line)
                        (cons [end] #'ebox-cursor-end-of-line)
                        (cons (kbd "M-f") #'ebox-cursor-forward-word)
                        (cons [C-right] #'ebox-cursor-forward-word)
                        (cons [M-right] #'ebox-cursor-forward-word)
                        (cons (kbd "M-b") #'ebox-cursor-backward-word)
                        (cons [C-left] #'ebox-cursor-backward-word)
                        (cons [M-left] #'ebox-cursor-backward-word)
                        (cons (kbd "M-}") #'ebox-cursor-forward-paragraph)
                        (cons [C-down] #'ebox-cursor-forward-paragraph)
                        (cons (kbd "M-{") #'ebox-cursor-backward-paragraph)
                        (cons [C-up] #'ebox-cursor-backward-paragraph)
                        (cons (kbd "M-<") #'ebox-cursor-beginning-of-pane)
                        (cons [C-home] #'ebox-cursor-beginning-of-pane)
                        (cons (kbd "M->") #'ebox-cursor-end-of-pane)
                        (cons [C-end] #'ebox-cursor-end-of-pane)
                        (cons (kbd "C-v") #'ebox-cursor-scroll-page-down)
                        (cons [next] #'ebox-cursor-scroll-page-down)
                        (cons [kp-next] #'ebox-cursor-scroll-page-down)
                        (cons (kbd "SPC") #'ebox-cursor-scroll-page-down)
                        (cons (kbd "M-v") #'ebox-cursor-scroll-page-up)
                        (cons [prior] #'ebox-cursor-scroll-page-up)
                        (cons [kp-prior] #'ebox-cursor-scroll-page-up)
                        (cons (kbd "S-SPC") #'ebox-cursor-scroll-page-up)
                        (cons (kbd "DEL") #'ebox-cursor-scroll-page-up)
                        (cons [backspace] #'ebox-cursor-scroll-page-up)
                        (cons (kbd "C-l") #'ebox-cursor-recenter)
                        (cons (kbd "C-x h") #'ebox-cursor-mark-pane)
                        (cons (kbd "C-x C-x") #'ebox-cursor-exchange-point-and-mark)
                        (cons (kbd "TAB") tab-fwd)
                        (cons [tab] tab-fwd)
                        (cons (kbd "S-TAB") tab-bwd)
                        (cons [backtab] tab-bwd)
                        (cons (kbd "RET") ret-fn)
                        (cons [return] ret-fn)
                        (cons [escape] stop-fn)
                        (cons (kbd "q") stop-fn)))
      (define-key map (car pair) (cdr pair)))
    (when (and (stringp etaf-key-help-open)
               (not (string-empty-p etaf-key-help-open)))
      (define-key map (vconcat (kbd etaf-key-help-open)) #'etaf-help))
    (when (and (stringp etaf-key-caret-toggle)
               (not (string-empty-p etaf-key-caret-toggle)))
      (define-key map (vconcat (kbd etaf-key-caret-toggle)) stop-fn))
    map))

;;;###autoload
(defun etaf-caret-enter (&optional runtime pane position)
  "Enter read-only Emacs text cursor (`caret') state on mounted RUNTIME.
Locks column motion and selection to PANE (or the pane enclosing POSITION /
point), displays the user's native Emacs cursor, enables
`ebox-allow-text-selection', and places point at POSITION (or the active
pane's first visible selectable text when entered from the keyboard).
Return t."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--jump-stop runtime)
  (let ((buf (etaf-runtime-buffer runtime)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((focused-pos (let ((focus (etaf-focused-host-ref runtime)))
                             (and focus (etaf-host-ref-position runtime focus)))))
          (unless (etaf-runtime-ext-get runtime 'caret-state)
            (let ((saved (list :had-cursor (local-variable-p 'cursor-type)
                               :cursor-type cursor-type
                               :had-allow-sel (local-variable-p 'ebox-allow-text-selection)
                               :allow-sel ebox-allow-text-selection)))
              (when (ebox-focused-node buf)
                (ebox-focus nil buf))
              (setq-local cursor-type (etaf--caret-visible-cursor cursor-type))
              (setq-local ebox-allow-text-selection t)
              (etaf-runtime-ext-put runtime 'caret-state saved)
              (etaf--keys-set-state runtime 'caret (etaf--caret-make-map runtime))))
          (let* ((seed-pos (or (and (integerp position)
                                    (>= position (point-min))
                                    (< position (point-max))
                                    position)
                               focused-pos
                               (point)))
                 (target-pane (or pane (ebox-cursor-pane-at seed-pos buf)))
                 (land-pos (cond
                            ((and (integerp position)
                                  (>= position (point-min))
                                  (< position (point-max)))
                             position)
                            ((and (ebox-text-selectable-at-p (point) buf t)
                                  (eq (ebox-cursor-pane-at (point) buf) target-pane))
                             (point))
                            (t
                             (or (ebox-cursor-first-text-position target-pane buf)
                                 seed-pos)))))
            (setq-local ebox-cursor-locked-pane target-pane)
            (when (and (integerp land-pos)
                       (>= land-pos (point-min))
                       (<= land-pos (point-max)))
              (goto-char land-pos)
              (dolist (win (get-buffer-window-list buf nil t))
                (set-window-point win land-pos))))))))
  t)

;;;###autoload
(defun etaf-caret-exit (&optional runtime)
  "Exit read-only text cursor (`caret') state on RUNTIME back to `navigation'.
Deactivates any active mark, clears `ebox-cursor-locked-pane', and restores the
pre-caret `cursor-type' and `ebox-allow-text-selection' without scrolling.
Return nil."
  (when (or runtime (etaf-current-runtime) (etaf-runtime-for-buffer (current-buffer)))
    (setq runtime (etaf-runtime-require-mounted runtime)))
  (when runtime
    (when-let* ((st (etaf-runtime-ext-get runtime 'caret-state)))
      (etaf-runtime-ext-rem runtime 'caret-state)
      (let ((buf (etaf-runtime-buffer runtime)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when mark-active (deactivate-mark))
            (kill-local-variable 'ebox-cursor-locked-pane)
            (if (plist-get st :had-cursor)
                (setq-local cursor-type (plist-get st :cursor-type))
              (kill-local-variable 'cursor-type))
            (if (plist-get st :had-allow-sel)
                (setq-local ebox-allow-text-selection (plist-get st :allow-sel))
              (kill-local-variable 'ebox-allow-text-selection)))))
      (when (and (etaf-runtime-mounted-p runtime)
                 (eq (etaf-runtime-key-state runtime) 'caret))
        (etaf--keys-set-state runtime 'navigation))))
  nil)

;;;###autoload
(defun etaf-caret-toggle (&optional runtime)
  "Toggle read-only Emacs text cursor (`caret') state on mounted RUNTIME."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (if (etaf-runtime-ext-get runtime 'caret-state)
      (etaf-caret-exit runtime)
    (etaf-caret-enter runtime)))

;;;###autoload
(defun etaf-caret-active-p (&optional runtime)
  "Return non-nil while read-only text cursor (`caret') state is active on RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (and (etaf-runtime-ext-get runtime 'caret-state) t))

(defun etaf--caret-dismiss (runtime &optional query-only)
  "Dismiss active `caret' state on RUNTIME via `Escape' or `C-g' (no active mark)."
  (when (etaf-runtime-ext-get runtime 'caret-state)
    (if query-only
        t
      (etaf-caret-exit runtime)
      t)))

(defun etaf--jump-cleanup (runtime)
  "Clean up active quick-jump and caret sessions when RUNTIME unmounts."
  (etaf--jump-stop runtime)
  (etaf-caret-exit runtime))

(add-hook 'etaf-keys-dismiss-functions #'etaf--caret-dismiss)
(add-hook 'etaf-runtime-unmount-functions #'etaf--jump-cleanup)

(provide 'etaf-jump)
;;; etaf-jump.el ends here
