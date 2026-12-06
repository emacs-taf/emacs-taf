;;; etaf-jump.el --- Native scoped quick-jump hints and keyboard caret selection -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Long-tail full-keyboard completion built directly on ETAF core primitives
;; with zero extension dependencies:
;;   - `etaf-quick-jump' overlays prefix-free home-row badges on every visible
;;     interactive Host inside the active modal scope (or active region with
;;     prefix argument), allowing 1-2 key reach for dense inline links and
;;     scattered toolbar controls outside `1'..`9' reuse.
;;   - `etaf-caret-toggle' enters a transient keyboard caret and visual text
;;     selection mode on any ETAF canvas so users can select and copy arbitrary
;;     substrings without a mouse.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-txn)
(require 'etaf-context)
(require 'etaf-events)
(require 'etaf-regions)
(require 'etaf-keys)
(require 'etaf-keys-cues)

(defvar etaf-key-quick-jump-alphabet)
(defvar etaf-key-caret-toggle)
(defvar ebox-allow-text-selection)

;;;; Quick-jump prefix-free code generation & target collection

(defun etaf--jump-generate-codes (count)
  "Generate COUNT prefix-free hint strings from `etaf-key-quick-jump-alphabet'."
  (let* ((alpha (if (and (stringp etaf-key-quick-jump-alphabet)
                         (>= (length etaf-key-quick-jump-alphabet) 4))
                    etaf-key-quick-jump-alphabet
                  "asdfghjklqwertyuiop"))
         (chars (cl-loop for c across alpha
                         collect (char-to-string (downcase c))))
         (chars (cl-remove-duplicates chars :test #'equal :from-end t))
         (n (length chars)))
    (cond
     ((<= count 0) nil)
     ((<= count n)
      (cl-subseq chars 0 count))
     (t
      ;; Reserve single-letter codes for high-priority first targets only when
      ;; remaining targets fit in two-letter suffixes of unused lead letters.
      (let* ((two-needed (ceiling (/ (float (max 0 (- count n))) (max 1 (1- n)))))
             (lead-two (min n (max 1 two-needed)))
             (single-count (max 0 (- n lead-two)))
             (singles (cl-subseq chars 0 single-count))
             (prefixes (cl-subseq chars single-count)))
        (if (= single-count 0)
            (let ((pairs nil))
              (catch 'done-pairs
                (dolist (a chars)
                  (dolist (b chars)
                    (push (concat a b) pairs)
                    (when (>= (length pairs) count)
                      (throw 'done-pairs nil)))))
              (nreverse pairs))
          (let ((pairs nil)
                (rem (- count single-count)))
            (catch 'done-mixed
              (dolist (a prefixes)
                (dolist (b chars)
                  (push (concat a b) pairs)
                  (when (>= (length pairs) rem)
                    (throw 'done-mixed nil)))))
            (append singles (nreverse pairs)))))))))

(defun etaf--jump-collect-targets (runtime &optional region-only)
  "Collect visible interactive Host targets in RUNTIME's active scope.
When REGION-ONLY is non-nil and an active region exists, restrict targets to
that region.  Respects `:focus-scope' boundaries so embedded windows never
leak hints across sibling windows.  Returns a list of plists
`(:ref :x :y :press :focusable)'."
  (let* ((chain (etaf--keys-chain runtime))
         (top-ref (car (last chain)))
         (cur-boundary (and top-ref (etaf--keys-boundary-p runtime top-ref) top-ref))
         (scope (etaf--keys-scope-root runtime))
         (regions (and region-only (etaf--regions-in-scope runtime)))
         (cur-reg (and regions (etaf--regions-current runtime regions)))
         (reg-ref (and cur-reg (plist-get cur-reg :ref)))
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
                   (not neg-tab)
                   (or has-press focusable)
                   (or (null reg-ref)
                       (etaf--regions-contains-p runtime reg-ref ref))
                   (or (null cur-boundary)
                       (equal ref cur-boundary)
                       (equal (etaf--regions-ancestor-boundary runtime ref)
                              cur-boundary)))
          (when-let* ((node (etaf-runtime-host-node runtime ref)))
            (when (or (null scope)
                      (eq node scope)
                      (ebox-node-ancestor-p scope node))
              (when-let* ((geo (etaf--keys-node-visible-in-viewport-p runtime ref node)))
                (push (list :ref ref
                            :x (max 0 (or (plist-get geo :x) 0))
                            :y (max 0 (or (plist-get geo :y) 0))
                            :press has-press
                            :focusable focusable
                            :doc doc)
                      items)))))))
    (setq items
          (sort items
                (lambda (a b)
                  (let ((ya (plist-get a :y)) (yb (plist-get b :y))
                        (xa (plist-get a :x)) (xb (plist-get b :x)))
                    (cond
                     ((/= ya yb) (< ya yb))
                     ((/= xa xb) (< xa xb))
                     (t (< (plist-get a :doc) (plist-get b :doc))))))))
    items))

(defun etaf--jump-render-overlay (runtime state)
  "Render floating quick-jump hint badges for STATE on RUNTIME."
  (let* ((prefix (or (plist-get state :prefix) ""))
         (items (plist-get state :items))
         (matched (cl-remove-if-not
                   (lambda (it)
                     (string-prefix-p prefix (plist-get it :code)))
                   items))
         (bg (or (etaf-theme-value :ui-cue-flash-bg)
                 (etaf-theme-value :ui-accent)
                 "#3B82F6"))
         (fg (or (etaf-theme-value :ui-cue-flash-fg)
                 (etaf-theme-value :ui-accent-fg)
                 "#FFFFFF"))
         (border (or (etaf-theme-value :ui-cue-flash-border)
                     (etaf-theme-value :ui-accent)
                     "#60A5FA"))
         (muted (or (etaf-theme-value :ui-muted-fg) "#94A3B8"))
         (children
          (mapcar
           (lambda (it)
             (let* ((code (plist-get it :code))
                    (x (plist-get it :x))
                    (y (plist-get it :y))
                    (rest (substring code (length prefix))))
               (etaf-node
                'box
                (list :key code
                      :layer 'root
                      :position 'absolute
                      :left (list 'px x)
                      :top (list 'lh y)
                      :z-index 1050
                      :background-color bg
                      :border (list '(px 1) 'solid border)
                      :padding '((lh 0) (ch 0)))
                (list
                 (etaf-node
                  'flex (list :align-items 'center :gap '((lh 0) (ch 0)))
                  (delq
                   nil
                   (list
                    (unless (string-empty-p prefix)
                      (etaf-node 'text (list :color muted :font-weight 'bold)
                                 (list (upcase prefix))))
                    (etaf-node 'text (list :color fg :font-weight 'bold)
                               (list (format " %s " (upcase rest)))))))))))
           matched)))
    (if children
        (etaf-runtime-set-overlay runtime 'etaf-quick-jump
                                  (etaf-node 'fragment nil children))
      (etaf-runtime-clear-overlay runtime 'etaf-quick-jump))))

(defun etaf--jump-stop (runtime &optional restore-focus)
  "Tear down any active quick-jump overlay and transient map on RUNTIME.
When RESTORE-FOCUS is non-nil, restore the Host focused before quick-jump
opened so cancelling never loses `:focus-scope' ownership."
  (when runtime
    (when-let* ((st (etaf-runtime-quick-jump-state runtime)))
      (let ((prev-focus (plist-get st :prev-focus)))
        (setf (etaf-runtime-quick-jump-state runtime) nil)
        (when-let* ((exit-fn (plist-get st :exit-map)))
          (when (functionp exit-fn)
            (funcall exit-fn)))
        (when (etaf-runtime-mounted-p runtime)
          (etaf-runtime-clear-overlay runtime 'etaf-quick-jump)
          (when (and restore-focus prev-focus
                     (etaf-host-ref-position runtime prev-focus))
            (etaf-focus runtime prev-focus)))))))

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
  (let* ((st (and runtime (etaf-runtime-quick-jump-state runtime))))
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
                       (lambda (it)
                         (string-prefix-p prefix (plist-get it :code)))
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
            (setf (etaf-runtime-quick-jump-state runtime) next)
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
             (etaf--transient-begin
              map
              (lambda ()
                (and (etaf-runtime-mounted-p runtime)
                     (etaf-runtime-quick-jump-state runtime)
                     t))
              (lambda ()
                (when (etaf-runtime-quick-jump-state runtime)
                  (etaf--jump-stop runtime t)))
              nil
              "快捷跳转：输入标签字母直达，Backspace 退格，Esc 取消")))
        (when-let* ((st (etaf-runtime-quick-jump-state runtime)))
          (setf (etaf-runtime-quick-jump-state runtime)
                (plist-put (copy-sequence st) :exit-map exit-fn)))))))

;;;###autoload
(defun etaf-quick-jump (&optional region-only runtime)
  "Show prefix-free quick-jump hints on visible controls in mounted RUNTIME.
With prefix argument REGION-ONLY, restrict labels to the active region;
otherwise label every visible interactive control within the current modal
scope.  Return the alist of `(CODE . REF)' badges displayed, or nil."
  (interactive "P")
  (setq runtime (etaf-runtime-require-mounted runtime))
  (if (etaf-runtime-quick-jump-state runtime)
      (progn
        (etaf--jump-stop runtime t)
        nil)
    (when (fboundp 'etaf--keys-clear-cue-peek)
      (etaf--keys-clear-cue-peek runtime))
    (let ((targets (etaf--jump-collect-targets runtime region-only)))
      (if (null targets)
          (progn
            (unless noninteractive
              (let ((message-log-max nil))
                (message "当前范围没有可见可交互元素")))
            nil)
        (let* ((codes (etaf--jump-generate-codes (length targets)))
               (items (cl-mapcar (lambda (tgt code)
                                   (plist-put (copy-sequence tgt) :code code))
                                 targets codes))
               (state (list :prefix ""
                            :items items
                            :region-only (and region-only t)
                            :prev-focus (etaf-focused-host-ref runtime))))
          (setf (etaf-runtime-quick-jump-state runtime) state)
          (etaf--jump-render-overlay runtime state)
          (etaf--jump-install-transient runtime)
          (mapcar (lambda (it) (cons (plist-get it :code) (plist-get it :ref)))
                  items))))))

;;;###autoload
(defun etaf-quick-jump-input (keys &optional runtime)
  "Feed hint letter string KEYS into RUNTIME's active quick-jump session.
Return `:activated', `:prefix', or `:cancelled'."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let ((result :cancelled))
    (when (stringp keys)
      (cl-loop for ch across keys
               while (etaf-runtime-quick-jump-state runtime)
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
    (when-let* ((st (etaf-runtime-caret-state runtime)))
      (setf (etaf-runtime-caret-state runtime) nil)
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
         (st (etaf-runtime-caret-state runtime))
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
        (message "已复制 %d 字符" (length text))))
    text))

(defun etaf--caret-make-map (runtime)
  "Build transient keymap for Caret reading and selection mode on RUNTIME."
  (let* ((map (make-sparse-keymap))
         (scope-node (plist-get (etaf-runtime-caret-state runtime) :scope-node))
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
                        (if mark-active
                            (deactivate-mark)
                          (push-mark (point) t t))))
         (copy-fn (lambda () (interactive) (etaf--caret-copy-and-exit runtime)))
         (stop-fn (lambda () (interactive) (etaf--caret-stop runtime))))
    ;; Movement (arrows, Vim, Emacs standard)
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
    ;; Selection toggle
    (dolist (k (list (kbd "SPC") (kbd "v") (kbd "C-SPC") (kbd "C-@")))
      (define-key map k toggle-mark))
    ;; Copy and exit
    (dolist (k (list (kbd "w") (kbd "M-w") (kbd "y") (kbd "RET") [return]))
      (define-key map k copy-fn))
    ;; Cancel and exit
    (dolist (k (list [escape] (kbd "q")))
      (define-key map k stop-fn))
    (when (and (stringp etaf-key-caret-toggle)
               (not (string-empty-p etaf-key-caret-toggle)))
      (define-key map (kbd etaf-key-caret-toggle) stop-fn))
    map))

;;;###autoload
(defun etaf-caret-toggle (&optional runtime)
  "Toggle pure-keyboard caret reading and text-selection mode on RUNTIME.
When active, shows a visible block cursor so arrows, `h/j/k/l' or Emacs
movement keys navigate painted text, `SPC'/`v' toggles selection, `w'/`RET'
copies to the kill ring and exits, and `Esc'/`q' cancels cleanly.
Inside a `:focus-scope' (`local' or `modal') boundary, copying and top/bottom
jumps stay confined to that active window."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (if (etaf-runtime-caret-state runtime)
      (progn
        (etaf--caret-stop runtime)
        nil)
    (etaf--jump-stop runtime)
    (let ((buf (etaf-runtime-buffer runtime)))
      (with-current-buffer buf
        (let* ((focus (etaf-focused-host-ref runtime))
               (chain (etaf--keys-chain runtime))
               (top-ref (car (last chain)))
               (scope-node (and top-ref
                                (etaf--keys-boundary-p runtime top-ref)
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
          (setf (etaf-runtime-caret-state runtime) state)
          (unless noninteractive
            (let ((exit-fn
                   (etaf--transient-begin
                    (etaf--caret-make-map runtime)
                    (lambda ()
                      (and (etaf-runtime-mounted-p runtime)
                           (etaf-runtime-caret-state runtime)
                           t))
                    (lambda ()
                      (when (etaf-runtime-caret-state runtime)
                        (etaf--caret-stop runtime)))
                    nil
                    "选字模式：方向/hjkl 移动 · SPC/v 选区 · w/RET 复制 · Esc 退出")))
              (setf (etaf-runtime-caret-state runtime)
                    (plist-put (copy-sequence state) :exit-map exit-fn))))
          t)))))

;;;###autoload
(defun etaf-caret-active-p (&optional runtime)
  "Return non-nil while keyboard caret selection mode is active on RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (and (etaf-runtime-caret-state runtime) t))

(defun etaf--jump-cleanup (runtime)
  "Clean up active quick-jump and caret sessions when RUNTIME unmounts."
  (etaf--jump-stop runtime)
  (etaf--caret-stop runtime))

(provide 'etaf-jump)
;;; etaf-jump.el ends here
