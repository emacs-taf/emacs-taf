;;; ebox-input.el --- Native shadow-buffer text input sessions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Edits a retained text node through a hidden shadow editing buffer so Emacs
;; editing commands, undo, kill ring, region selection, and input methods work
;; natively while layout and painting stay intact.  Reclaims cached shadow
;; buffers when a mount unmounts.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)
(require 'ebox-scroll)
(require 'ebox-drag)

(define-error 'ebox-input-error "Invalid Ebox input session" 'ebox-error)

(cl-defstruct (ebox--input-session (:constructor ebox--input-session-make)
                                   (:copier nil))
  "Native editing of one text node through a hidden editing buffer."
  mount node shadow keymap on-change on-leave on-end value preedit
  held turn command goal-x vertical-p overlays emulation done)

(defvar ebox--input-sessions nil
  "Active input sessions.")

(defvar ebox--input-shadow-cache (make-hash-table :test #'eq :weakness 'key)
  "Last `(MOUNT . SHADOW)' editing buffer of each text node.")

(defvar ebox--input-mount-shadows (make-hash-table :test #'eq :weakness 'key)
  "Cached shadow buffers tracked per mount for leak-free cleanup.")

(defcustom ebox-input-edit-commands
  '(newline open-line newline-and-indent electric-newline-and-maybe-indent
    completion-at-point indent-for-tab-command yank)
  "Commands that edit the session text when bound in a session keymap."
  :type '(repeat function)
  :group 'ebox)

(defconst ebox--input-passthrough-regexp
  (concat "\\`\\(?:mouse-\\|mwheel-\\|pixel-scroll-\\|scroll-\\|recenter\\|"
          "move-to-window-line\\|other-window\\|other-frame\\|delete-window\\|"
          "delete-other-windows\\|split-window\\|switch-to-buffer\\|"
          "kill-buffer\\|kill-current-buffer\\|save-buffer\\|save-some-buffers\\|"
          "save-buffers-kill\\|find-file\\|execute-extended-command\\|"
          "eval-expression\\|universal-argument\\|digit-argument\\|"
          "negative-argument\\|handle-\\|text-scale-\\|tab-\\|windmove-\\|"
          "winner-\\|toggle-frame\\|suspend-frame\\|describe-\\|help\\|"
          "ns-\\|menu-bar-\\|tmm-\\|ignore\\'\\|keyboard-escape-quit\\)")
  "Names of commands acting on windows, frames or Emacs rather than text.")

(defun ebox-input-active-p (&optional buffer-or-name)
  "Return the active input session of BUFFER-OR-NAME, or nil."
  (let* ((mount (ebox-buffer-mount buffer-or-name))
         (session (and mount (ebox-mount-session mount))))
    (and (ebox--input-session-p session) session)))

(defun ebox--input-current ()
  "Return the current buffer's live input session, or nil."
  (let* ((mount ebox--buffer-mount)
         (session (and mount (ebox-mount-session mount))))
    (and (ebox--input-session-p session) session)))

(defun ebox--input-check (session)
  "Signal unless SESSION is an input session."
  (unless (ebox--input-session-p session)
    (signal 'ebox-input-error (list "Expected an input session" session))))

(defun ebox--input-caret (session)
  "Return SESSION's caret as a value offset."
  (with-current-buffer (ebox--input-session-shadow session) (1- (point))))

(defun ebox--input-display (session)
  "Return SESSION's displayed text: its value with any preedit at the caret."
  (let ((value (ebox--input-session-value session))
        (preedit (ebox--input-session-preedit session)))
    (if (and preedit (> (length preedit) 0))
        (let ((caret (ebox--input-caret session)))
          (concat (substring value 0 caret) preedit (substring value caret)))
      value)))

(defun ebox--input-display-caret (session)
  "Return SESSION's caret as an offset in its displayed text."
  (+ (ebox--input-caret session) (length (ebox--input-session-preedit session))))

(defun ebox--input-value-offset (session offset)
  "Return the value offset of displayed OFFSET in SESSION."
  (let ((caret (ebox--input-caret session))
        (size (length (ebox--input-session-preedit session))))
    (cond ((<= offset caret) offset)
          ((>= offset (+ caret size)) (- offset size))
          (t caret))))

(defun ebox--input-show (session)
  "Display SESSION's text in its node; the caller settles the change."
  (let* ((node (ebox--input-session-node session))
         (display (ebox--input-display session))
         (preedit (ebox--input-session-preedit session))
         (caret (ebox--input-caret session))
         (cell (assq node ebox--editing))
         (new-span (and preedit (> (length preedit) 0)
                        (cons caret (+ caret (length preedit)))))
         (span-changed (and cell (not (equal new-span (cdr cell))))))
    (when span-changed
      (setcdr cell new-span))
    (let ((text-changed (not (equal display (ebox-node-text node)))))
      (when text-changed
        (setf (ebox-node-text node) display))
      (when (or text-changed span-changed)
        (ebox--mark node ebox--d-layout)))))

;;;; Painted rows and region overlays

(defun ebox--input-para (node)
  "Return (OWNER . PARA) for the paragraph that lays out text NODE, or nil."
  (let ((owner node) para)
    (while (and owner (not para))
      (let ((geo (ebox-node-layout owner)))
        (setq para (and geo (ebox--para-of geo node))))
      (unless para (setq owner (ebox-node-parent owner))))
    (and para (cons owner para))))

(defun ebox--input-rows (session)
  "Return SESSION's painted rows in the current (mounted) buffer."
  (let* ((mount (ebox--input-session-mount session))
         (found (ebox--input-para (ebox--input-session-node session))))
    (when found
      (let* ((owner (car found)) (para (cdr found))
             (geo (ebox-node-layout owner))
             (top (ebox--item-top-in-root para))
             (left (+ (car (ebox--root-xy owner)) (ebox-geo-ml geo) (ebox-geo-bl geo)
                      (ebox-geo-pl geo) (ebox-para-x para)))
             (total (ebox-mount-lines mount))
             rows)
        (save-excursion
          (dotimes (k (ebox-para-h para))
            (let ((line (+ top k)))
              (when (and (>= line 0) (< line total))
                (ebox--goto-line mount line)
                (let* ((bol (point)) (eol (line-end-position))
                       (first (text-property-not-all bol eol 'ebox-offset nil))
                       (last (and first
                                  (if (get-text-property (1- eol) 'ebox-offset)
                                      (1- eol)
                                    (1- (previous-single-property-change
                                         eol 'ebox-offset nil first))))))
                  (push (vector bol first (and first (get-text-property first 'ebox-offset))
                                last (and last (get-text-property last 'ebox-offset))
                                (ebox--pos-at-x bol left) k)
                        rows))))))
        (nreverse rows)))))

(defun ebox--input-empty-offset (row before)
  "Return the offset of empty ROW after the non-empty row BEFORE."
  (if before
      (+ (aref before 4) 1 (- (aref row 6) (aref before 6)))
    (aref row 6)))

(defun ebox--input-offset-at (session rows pos)
  "Return SESSION's displayed offset for buffer POS among ROWS."
  (let ((bol (save-excursion (goto-char pos) (line-beginning-position)))
        (size (length (ebox--input-display session)))
        before)
    (catch 'done
      (dolist (row rows)
        (when (= (aref row 0) bol)
          (throw 'done
                 (min size
                      (cond
                       ((null (aref row 1)) (ebox--input-empty-offset row before))
                       ((<= pos (aref row 1)) (aref row 2))
                       ((> pos (aref row 3)) (1+ (aref row 4)))
                       (t (or (get-text-property pos 'ebox-offset)
                              (let ((p pos))
                                (while (and (> p (aref row 1))
                                            (not (get-text-property (1- p) 'ebox-offset)))
                                  (setq p (1- p)))
                                (1+ (get-text-property (1- p) 'ebox-offset)))))))))
        (when (aref row 1) (setq before row)))
      (if (and rows (< bol (aref (car rows) 0))) 0 size))))

(defun ebox--input-position-of (rows offset)
  "Return the buffer position showing displayed OFFSET among ROWS."
  (let (before result (tail rows))
    (while (and tail (not result))
      (let ((row (car tail)) (next (cadr tail)))
        (if (aref row 1)
            (let ((first (aref row 2)) (last (aref row 4)))
              (cond
               ((and (<= first offset) (<= offset last))
                (setq result (or (text-property-any (aref row 1) (1+ (aref row 3))
                                                    'ebox-offset offset)
                                 (aref row 1))))
               ((and (= offset (1+ last))
                     (not (and next (aref next 1) (= (aref next 2) offset))))
                (setq result (1+ (aref row 3)))))
              (setq before row))
          (when (= offset (ebox--input-empty-offset row before))
            (setq result (aref row 5)))))
      (setq tail (cdr tail)))
    (or result
        (let ((row (car (last rows))))
          (and row (if (aref row 1) (1+ (aref row 3)) (aref row 5)))))))

(defun ebox--input-paint-region (session rows)
  "Highlight SESSION's active region over its painted value characters."
  (mapc #'delete-overlay (ebox--input-session-overlays session))
  (setf (ebox--input-session-overlays session) nil)
  (let ((region (with-current-buffer (ebox--input-session-shadow session)
                  (and mark-active (mark t) (/= (mark t) (point))
                       (cons (1- (min (mark t) (point))) (1- (max (mark t) (point)))))))
        overlays)
    (when region
      (dolist (row rows)
        (when (aref row 1)
          (let ((from (max (car region) (aref row 2)))
                (to (min (cdr region) (1+ (aref row 4)))))
            (when (< from to)
              (let* ((end (1+ (aref row 3)))
                     (start (text-property-any (aref row 1) end 'ebox-offset from))
                     (stop (text-property-any (aref row 1) end 'ebox-offset (1- to))))
                (when (and start stop)
                  (let ((overlay (make-overlay start (1+ stop) nil t nil)))
                    (overlay-put overlay 'face 'region)
                    (overlay-put overlay 'priority 100)
                    (push overlay overlays)))))))))
    (setf (ebox--input-session-overlays session) overlays)))

(defun ebox--input-place-point (session)
  "Put the mounted buffer's point on SESSION's caret and paint its region."
  (let ((buffer (ebox-mount-buffer (ebox--input-session-mount session))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let* ((rows (ebox--input-rows session))
               (pos (and rows (ebox--input-position-of
                               rows (ebox--input-display-caret session)))))
          (when pos
            (goto-char pos)
            (dolist (window (get-buffer-window-list buffer nil t))
              (set-window-point window pos)))
          (ebox--input-paint-region session rows))))))

(defun ebox--input-after-flush (buffer)
  "Keep BUFFER's point on its input session's caret or release on target loss."
  (let* ((mount (ebox-buffer-mount buffer))
         (session (and mount (ebox-mount-session mount))))
    (when (ebox--input-session-p session)
      (let ((node (ebox--input-session-node session)))
        (if (and (ebox--node-live-p node mount)
                 (ebox--node-visible-p node)
                 (ebox--node-enabled-p node))
            (when (ebox--input-session-held session)
              (ebox--input-place-point session))
          (ebox--input-release session))))))

(add-hook 'ebox-after-flush-functions #'ebox--input-after-flush)

;;;; Command routing and preedit special events

(defun ebox--input-passthrough-p (command)
  "Return non-nil when COMMAND acts outside the session text."
  (and (symbolp command)
       (string-match-p ebox--input-passthrough-regexp (symbol-name command))))

(defun ebox--input-text-binding (keys)
  "Return the current buffer's binding of KEYS as typed into a text buffer."
  (or (key-binding keys t)
      (let ((translated (lookup-key local-function-key-map keys)))
        (and (arrayp translated) (key-binding translated t)))))

(defvar ebox--input-run-cmd)
(defvar ebox--input-put-preedit-cmd)
(defvar ebox--input-clear-preedit-cmd)
(defvar ebox--input-next-row-cmd)
(defvar ebox--input-previous-row-cmd)
(defvar ebox--input-track-pointer-cmd)

(defun ebox--input-route-key (session)
  "Route current keyboard command event to SESSION or its shadow buffer."
  (let* ((keys (this-command-keys-vector))
         (keymap (ebox--input-session-keymap session))
         (own (and keymap (lookup-key keymap keys)))
         (own (and (commandp own) (not (numberp own)) own)))
    (if (and own (not (memq own ebox-input-edit-commands)))
        (setq this-command own)
      (let ((command (or own (with-current-buffer (ebox--input-session-shadow session)
                               (ebox--input-text-binding keys)))))
        (cond
         ((memq command '(ns-put-working-text ns-insert-working-text))
          (setf (ebox--input-session-turn session) t)
          (setq this-command ebox--input-put-preedit-cmd))
         ((memq command '(ns-unput-working-text ns-delete-working-text))
          (setf (ebox--input-session-turn session) t)
          (setq this-command ebox--input-clear-preedit-cmd))
         ((memq command '(next-line previous-line))
          (setf (ebox--input-session-turn session) t)
          (setq this-command (if (eq command 'next-line)
                                 ebox--input-next-row-cmd
                               ebox--input-previous-row-cmd)))
         ((and command (commandp command)
               (not (ebox--input-passthrough-p command)))
          (setf (ebox--input-session-turn session) t
                (ebox--input-session-command session) command)
          (setq this-command ebox--input-run-cmd)))))))

(defun ebox--input-pre-command ()
  "Route the coming keyboard or pointer command to the active input session."
  (when-let* ((session (ebox--input-current)))
    (setf (ebox--input-session-turn session) nil
          (ebox--input-session-command session) nil
          (ebox--input-session-vertical-p session) nil)
    (let ((event last-command-event))
      (when (and (consp event) (eq (event-basic-type event) 'mouse-1)
                 (memq 'down (event-modifiers event)))
        (let ((start (event-start event)))
          (when (and (eq (posn-window start) (selected-window))
                     (null (posn-area start)) (integerp (posn-point start))
                     (ebox--input-inside-p session (posn-point start)))
            (setq this-command ebox--input-track-pointer-cmd))))
      (when (or (integerp event) (and event (symbolp event)))
        (ebox--input-route-key session)))))

(defun ebox--input-run ()
  "Run the current input session's command in its editing buffer."
  (let* ((session (ebox--input-current))
         (command (and session (ebox--input-session-command session)))
         (keys (this-command-keys-vector))
         final)
    (when command
      (with-current-buffer (ebox--input-session-shadow session)
        (setq deactivate-mark nil)
        (let ((this-command command) (real-this-command command))
          (when (and (bound-and-true-p delete-selection-mode)
                     (fboundp 'delete-selection-pre-hook))
            (delete-selection-pre-hook))
          (call-interactively command nil keys)
          (setq final this-command))
        (when (and deactivate-mark mark-active) (deactivate-mark)))
      (setq this-command final))))

(defconst ebox--input-run-cmd
  (ebox--make-internal-command "ebox--input-run"
                               (lambda () (interactive) (ebox--input-run)))
  "Internal uninterned command for `ebox--input-run'.")

(defun ebox--input-put-preedit ()
  "Show the input method's working text at the session caret."
  (when-let* ((session (ebox--input-current)))
    (setf (ebox--input-session-preedit session)
          (and (boundp 'ns-working-text) (stringp ns-working-text)
               (substring-no-properties ns-working-text)))
    (ebox--mutation (ebox--input-show session))))

(defconst ebox--input-put-preedit-cmd
  (ebox--make-internal-command "ebox--input-put-preedit"
                               (lambda () (interactive) (ebox--input-put-preedit)))
  "Internal uninterned command for `ebox--input-put-preedit'.")

(defun ebox--input-clear-preedit ()
  "Remove the input method's working text from the session."
  (when-let* ((session (ebox--input-current)))
    (setf (ebox--input-session-preedit session) nil)
    (ebox--mutation (ebox--input-show session))))

(defconst ebox--input-clear-preedit-cmd
  (ebox--make-internal-command "ebox--input-clear-preedit"
                               (lambda () (interactive) (ebox--input-clear-preedit)))
  "Internal uninterned command for `ebox--input-clear-preedit'.")

(defvar ebox--input-special-saved nil
  "Input-method special-event bindings displaced while sessions are active.")

(defun ebox--input-special-session ()
  "Return the input session of the selected window's buffer, or nil."
  (with-current-buffer (window-buffer (selected-window))
    (ebox--input-current)))

(defun ebox--input-special-fallback (event)
  "Run EVENT's displaced special-event binding."
  (let ((command (cdr (assq event ebox--input-special-saved))))
    (when (commandp command) (call-interactively command))))

(defconst ebox--input-special-put-cmd
  (ebox--make-internal-command
   "ebox--input-special-put"
   (lambda () (interactive)
     (if (ebox--input-special-session)
         (with-current-buffer (window-buffer (selected-window))
           (ebox--input-put-preedit))
       (ebox--input-special-fallback 'ns-put-working-text))))
  "Internal uninterned command for `ns-put-working-text'.")

(defconst ebox--input-special-unput-cmd
  (ebox--make-internal-command
   "ebox--input-special-unput"
   (lambda () (interactive)
     (if (ebox--input-special-session)
         (with-current-buffer (window-buffer (selected-window))
           (ebox--input-clear-preedit))
       (ebox--input-special-fallback 'ns-unput-working-text))))
  "Internal uninterned command for `ns-unput-working-text'.")

(defconst ebox--input-special-events
  (list (cons 'ns-put-working-text ebox--input-special-put-cmd)
        (cons 'ns-unput-working-text ebox--input-special-unput-cmd))
  "Input-method working-text special events and their session handlers.")

(defun ebox--input-special-install ()
  "Route input-method special events through sessions while any is active."
  (unless ebox--input-special-saved
    (dolist (entry ebox--input-special-events)
      (push (cons (car entry) (lookup-key special-event-map (vector (car entry))))
            ebox--input-special-saved)
      (define-key special-event-map (vector (car entry)) (cdr entry)))))

(defun ebox--input-special-uninstall ()
  "Restore the input-method special-event bindings once no session remains."
  (when (and ebox--input-special-saved (null ebox--input-sessions))
    (dolist (entry ebox--input-special-saved)
      (when (eq (lookup-key special-event-map (vector (car entry)))
                (cdr (assq (car entry) ebox--input-special-events)))
        (define-key special-event-map (vector (car entry)) (cdr entry))))
    (setq ebox--input-special-saved nil)))

;;;; Row movement, paint info, and pointer selection

(defun ebox--input-move-row (delta &optional report-boundary)
  "Move the current session's caret DELTA painted rows, keeping its column."
  (when-let* ((session (ebox--input-current)))
    (let* ((rows (ebox--input-rows session))
           (caret (ebox--input-display-caret session))
           (pos (and rows (ebox--input-position-of rows caret)))
           (bol (and pos (save-excursion (goto-char pos) (line-beginning-position))))
           (index (and bol (cl-position bol rows :key (lambda (row) (aref row 0)))))
           (x (or (ebox--input-session-goal-x session)
                  (and bol (ebox--line-width (buffer-substring bol pos)))))
           (target (and index (+ index delta))))
      (setf (ebox--input-session-vertical-p session) t)
      (cond
       ((or (null target) (< target 0) (>= target (length rows)))
        (if report-boundary
            'boundary
          (let ((offset (cond ((null target) nil)
                              ((< target 0) 0)
                              (t (length (ebox--input-display session))))))
            (setf (ebox--input-session-goal-x session) x)
            (when offset
              (with-current-buffer (ebox--input-session-shadow session)
                (goto-char (1+ (ebox--input-value-offset session offset)))))
            'moved)))
       (t
        (let* ((row (nth target rows))
               (offset (ebox--input-offset-at
                        session rows (ebox--pos-at-x (aref row 0) x))))
          (setf (ebox--input-session-goal-x session) x)
          (when offset
            (with-current-buffer (ebox--input-session-shadow session)
              (deactivate-mark)
              (goto-char (1+ (ebox--input-value-offset session offset)))))
          'moved))))))

(defun ebox-input-move-direction (direction &optional buffer-or-name)
  "Move the active input session caret in DIRECTION in BUFFER-OR-NAME."
  (unless (memq direction '(left right up down))
    (signal 'ebox-input-error (list "Unknown input direction" direction)))
  (when-let* ((session (ebox-input-active-p buffer-or-name)))
    (let ((mount (ebox--input-session-mount session))
          (shadow (ebox--input-session-shadow session)))
      (with-current-buffer (ebox-mount-buffer mount)
        (let ((result
               (pcase direction
                 ('left
                  (setf (ebox--input-session-goal-x session) nil)
                  (with-current-buffer shadow
                    (if (<= (point) (point-min)) 'boundary
                      (deactivate-mark) (backward-char 1) 'moved)))
                 ('right
                  (setf (ebox--input-session-goal-x session) nil)
                  (with-current-buffer shadow
                    (if (>= (point) (point-max)) 'boundary
                      (deactivate-mark) (forward-char 1) 'moved)))
                 ('up (ebox--input-move-row -1 t))
                 ('down (ebox--input-move-row 1 t)))))
          (when (eq result 'moved) (ebox--input-place-point session))
          result)))))

(defconst ebox--input-next-row-cmd
  (ebox--make-internal-command "ebox--input-next-row"
                               (lambda () (interactive) (ebox--input-move-row 1)))
  "Internal uninterned command for moving to the next painted row.")

(defconst ebox--input-previous-row-cmd
  (ebox--make-internal-command "ebox--input-previous-row"
                               (lambda () (interactive) (ebox--input-move-row -1)))
  "Internal uninterned command for moving to the previous painted row.")

(defun ebox--input-paint-info (session para-nodes)
  "Return caret, preedit and region plist when SESSION edits a node in PARA-NODES."
  (when (and (ebox--input-session-p session)
             (not (ebox--input-session-done session))
             (ebox--input-session-held session)
             (memq (ebox--input-session-node session) para-nodes))
    (let* ((shadow (ebox--input-session-shadow session))
           (preedit (ebox--input-session-preedit session))
           (caret (ebox--input-caret session))
           (disp-caret (ebox--input-display-caret session))
           (preedit-span (and preedit (> (length preedit) 0)
                              (cons caret (+ caret (length preedit)))))
           (region (and (buffer-live-p shadow)
                        (with-current-buffer shadow
                          (when (use-region-p)
                            (let ((rb (1- (region-beginning)))
                                  (re (1- (region-end))))
                              (when (< rb re) (cons rb re))))))))
      (list :caret disp-caret :preedit preedit-span :region region))))

(setq ebox--input-paint-info-function #'ebox--input-paint-info)

(defun ebox--input-sync (session)
  "Publish SESSION's edited value and show its caret."
  (let ((value (with-current-buffer (ebox--input-session-shadow session)
                 (buffer-substring-no-properties (point-min) (point-max)))))
    (unless (equal value (ebox--input-session-value session))
      (setf (ebox--input-session-value session) value)
      (when-let* ((callback (ebox--input-session-on-change session)))
        (funcall callback value)))
    (unless (ebox--input-session-done session)
      (ebox--mutation
        (ebox--input-show session)
        (let* ((mount (ebox--input-session-mount session))
               (pt (and mount (ebox-mount-paint-target mount))))
          (when (and pt (eq (plist-get pt :mode) 'exclusive))
            (ebox--mark (ebox--input-session-node session) ebox--d-paint))))
      (ebox--input-place-point session))))

(defun ebox--input-inside-p (session pos)
  "Return non-nil when buffer POS lies inside SESSION's field."
  (let ((owner (ebox--keymap-owner (ebox--input-session-node session))))
    (if (and owner (eq owner (ebox--event-owner pos)))
        t
      (let* ((found (ebox--input-para (ebox--input-session-node session)))
             (geometry (and found (ebox-node-geometry (car found))))
             (rows (ebox--input-rows session))
             (bol (save-excursion (goto-char pos) (line-beginning-position))))
        (when (and geometry (cl-find bol rows :key (lambda (row) (aref row 0))))
          (let ((left (plist-get geometry :x)))
            (and (>= pos (ebox--pos-at-x bol left))
                 (< pos (ebox--pos-at-x bol (+ left (plist-get geometry :width)))))))))))

(defun ebox--input-select (session from to)
  "Put SESSION's caret at buffer position TO, selecting from FROM when different."
  (let* ((rows (ebox--input-rows session))
         (caret (ebox--input-value-offset
                 session (ebox--input-offset-at session rows to)))
         (anchor (and from (/= from to)
                      (ebox--input-value-offset
                       session (ebox--input-offset-at session rows from)))))
    (when mark-active (deactivate-mark))
    (with-current-buffer (ebox--input-session-shadow session)
      (if (and anchor (/= anchor caret))
          (push-mark (1+ anchor) t t)
        (deactivate-mark))
      (goto-char (1+ caret)))
    (setf (ebox--input-session-held session) t)
    (ebox--input-place-point session)))

(defun ebox--input-select-unit (session unit)
  "Select the word around SESSION's caret, or its whole value, for UNIT."
  (with-current-buffer (ebox--input-session-shadow session)
    (let ((bounds (if (eq unit 'word)
                      (bounds-of-thing-at-point 'word)
                    (cons (point-min) (point-max)))))
      (when (and bounds (< (car bounds) (cdr bounds)))
        (push-mark (car bounds) t t)
        (goto-char (cdr bounds)))))
  (ebox--input-place-point session))

(defun ebox--input-leave (session)
  "Release SESSION's caret hold and report that the pointer left its field."
  (setf (ebox--input-session-held session) nil)
  (mapc #'delete-overlay (ebox--input-session-overlays session))
  (setf (ebox--input-session-overlays session) nil)
  (when-let* ((callback (ebox--input-session-on-leave session)))
    (funcall callback)))

(defun ebox--input-track-pointer (event)
  "Place the input caret at primary press EVENT and select while dragging."
  (when-let* ((session (ebox--input-current)))
    (let* ((start (event-start event))
           (from (posn-point start))
           (window (posn-window start))
           (frame (and (window-live-p window) (window-frame window)))
           (count (cond ((memq 'triple (event-modifiers event)) 3)
                        ((memq 'double (event-modifiers event)) 2)
                        (t 1))))
      (ebox--input-select session from from)
      (let (next)
        (track-mouse
          (setq track-mouse 'dragging)
          (while (progn
                   (setq next (ebox--read-pointer-event nil frame))
                   (cond
                    ((mouse-movement-p next)
                     (let ((to (posn-point (event-end next))))
                       (when (and (= count 1) (integerp to) (ebox--input-inside-p session to))
                         (ebox--input-select session from to)))
                     t)
                    ((and (eq (car-safe next) 'switch-frame)
                          (eq (cadr next) frame)
                          (frame-live-p (cadr next)))
                     (handle-switch-frame next)
                     t)
                    ((memq (car-safe next) '(focus-in focus-out help-echo)) t)
                    (t nil)))))
        (unless (or (null next)
                    (and (consp next) (eq (event-basic-type next) 'mouse-1)
                         (not (memq 'down (event-modifiers next)))))
          (push next unread-command-events)))
      (pcase count
        (2 (ebox--input-select-unit session 'word))
        (3 (ebox--input-select-unit session 'all))))))

(defconst ebox--input-track-pointer-cmd
  (ebox--make-internal-command "ebox--input-track-pointer"
                               (lambda (event) (interactive "e")
                                 (ebox--input-track-pointer event)))
  "Internal uninterned command for `ebox--input-track-pointer'.")

(defun ebox--input-pointer (session event)
  "Place SESSION's caret and region from mouse EVENT, or leave the field."
  (let* ((end (event-end event))
         (window (posn-window end))
         (buffer (ebox-mount-buffer (ebox--input-session-mount session))))
    (when (and (windowp window) (eq (window-buffer window) buffer)
               (null (posn-area end)) (integerp (posn-point end)))
      (let* ((pos (posn-point end))
             (from (posn-point (event-start event)))
             (owner (ebox--keymap-owner (ebox--input-session-node session)))
             (control (ebox--event-owner pos)))
        (unless (and owner control (not (eq owner control))
                     (ebox-node-ancestor-p owner control))
          (if (not (ebox--input-inside-p session pos))
              (ebox--input-leave session)
            (ebox--input-select
             session (if (and (integerp from) (ebox--input-inside-p session from)) from pos)
             pos)))))))

(defun ebox--input-post-command ()
  "Show the effect of the last command on the current buffer's session."
  (when-let* ((session (ebox--input-current)))
    (let ((event (if (and (consp last-command-event)
                          (memq 'down (event-modifiers last-command-event))
                          (consp last-input-event))
                     last-input-event
                   last-command-event)))
      (cond
       ((ebox--input-session-turn session)
        (setf (ebox--input-session-held session) t)
        (ebox--input-sync session))
       ((eq this-command ebox--input-track-pointer-cmd))
       ((and (consp event)
             (memq (event-basic-type event) '(mouse-1 mouse-2 mouse-3))
             (cl-intersection '(click drag) (event-modifiers event)))
        (ebox--input-pointer session event))
       ((and (ebox--input-session-held session)
             (or (integerp event) (and event (symbolp event))))
        (ebox--input-place-point session))))
    (when (and (not (ebox--input-session-done session))
               (not (ebox--input-session-vertical-p session)))
      (setf (ebox--input-session-goal-x session) nil))
    (when (and (not (ebox--input-session-done session))
               (ebox--input-session-held session))
      (setq disable-point-adjustment t))))

;;;; Session lifecycle

(defun ebox--input-external-text (node string)
  "Handle STRING set on NODE while an input session edits it."
  (when-let* ((session (cl-find node ebox--input-sessions
                                :key #'ebox--input-session-node)))
    (unless (equal string (ebox--input-session-value session))
      (with-current-buffer (ebox--input-session-shadow session)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (substring-no-properties string)))
        (setq buffer-undo-list nil)
        (deactivate-mark))
      (setf (ebox--input-session-value session) (substring-no-properties string)
            (ebox--input-session-preedit session) nil)
      (ebox--input-show session))
    t))

(setq ebox--input-text-function #'ebox--input-external-text)

(defun ebox--input-untrack-shadow (mount buf)
  "Remove shadow buffer BUF from MOUNT's tracked shadow list."
  (when (and mount buf)
    (let ((rest (delq buf (gethash mount ebox--input-mount-shadows))))
      (if rest
          (puthash mount rest ebox--input-mount-shadows)
        (remhash mount ebox--input-mount-shadows)))))

(defun ebox--input-drop-shadow (node)
  "Kill and evict any cached shadow editing buffer owned by NODE."
  (when-let* ((entry (gethash node ebox--input-shadow-cache)))
    (remhash node ebox--input-shadow-cache)
    (ebox--input-untrack-shadow (car entry) (cdr entry))
    (when (buffer-live-p (cdr entry))
      (kill-buffer (cdr entry)))))

(setq ebox--node-forget-fn #'ebox--input-drop-shadow)

(defun ebox-input-begin (buffer-or-name node &rest options)
  "Begin native editing of text NODE in BUFFER-OR-NAME and return a session."
  (let ((mount (ebox-buffer-mount buffer-or-name))
        (keymap (plist-get options :keymap)))
    (unless mount (signal 'ebox-input-error (list "Expected a mounted Ebox buffer")))
    (when (ebox-mount-session mount)
      (signal 'ebox-input-error (list "Buffer already has an input session")))
    (unless (and (ebox-node-p node) (ebox-node-text-p node)
                 (ebox--node-live-p node mount))
      (signal 'ebox-input-error (list "Expected a mounted text node" node)))
    (when (and keymap (not (keymapp keymap)))
      (signal 'ebox-input-error (list "Expected a keymap" keymap)))
    (let* ((value (substring-no-properties (ebox-node-text node)))
           (cached-entry (gethash node ebox--input-shadow-cache))
           (cached (cdr cached-entry))
           (_ (when cached-entry
                (remhash node ebox--input-shadow-cache)
                (ebox--input-untrack-shadow (car cached-entry) cached)))
           (cached-p (and (buffer-live-p cached)
                          (with-current-buffer cached
                            (equal (buffer-substring-no-properties (point-min) (point-max))
                                   value))))
           (_ (when (and (buffer-live-p cached) (not cached-p))
                (kill-buffer cached)))
           (shadow (if cached-p cached (generate-new-buffer " *ebox-input*" t)))
           (host-owned (eq (ebox-mount-keyboard-owner mount) 'host))
           (session (ebox--input-session-make
                     :mount mount :node node :shadow shadow :keymap keymap
                     :on-change (plist-get options :on-change)
                     :on-leave (plist-get options :on-leave)
                     :on-end (plist-get options :on-end)
                     :value value :held t :turn t
                     :emulation (and (not host-owned) keymap (list (cons t keymap))))))
      (with-current-buffer shadow
        (unless cached-p
          (erase-buffer)
          (insert value)
          (setq buffer-undo-list nil))
        (when-let* ((caret (plist-get options :caret)))
          (goto-char (min (point-max) (max (point-min) (1+ (max 0 (truncate caret)))))))
        (dolist (binding (plist-get options :local-variables))
          (set (make-local-variable (car binding)) (cdr binding))))
      (with-current-buffer (ebox-mount-buffer mount)
        (setf (ebox-mount-session mount) session)
        (push session ebox--input-sessions)
        (ebox--input-special-install)
        (push (list node) ebox--editing)
        (when (ebox--input-session-emulation session)
          (setq-local emulation-mode-map-alists
                      (cons (ebox--input-session-emulation session)
                            emulation-mode-map-alists)))
        (add-hook 'pre-command-hook #'ebox--input-pre-command nil t)
        (add-hook 'post-command-hook #'ebox--input-post-command nil t)
        (when mark-active (deactivate-mark))
        (ebox--mutation
          (setf (ebox-node-text node) (copy-sequence value))
          (ebox--mark node ebox--d-layout))
        (ebox--input-place-point session))
      session)))

(defun ebox-input-text (session)
  "Return SESSION's current value, or nil once it ended."
  (ebox--input-check session)
  (unless (ebox--input-session-done session)
    (ebox--input-session-value session)))

(defun ebox-input-session-node (session)
  "Return the node SESSION edits."
  (ebox--input-check session)
  (ebox--input-session-node session))

(defun ebox--input-release (session)
  "Detach input SESSION from its buffers without repainting its node."
  (unless (ebox--input-session-done session)
    (setf (ebox--input-session-done session) t
          (ebox--input-session-held session) nil)
    (let* ((mount (ebox--input-session-mount session))
           (node (ebox--input-session-node session))
           (buffer (ebox-mount-buffer mount))
           (shadow (ebox--input-session-shadow session)))
      (setq ebox--input-sessions (delq session ebox--input-sessions)
            ebox--editing (assq-delete-all node ebox--editing))
      (ebox--input-special-uninstall)
      (when (eq (ebox-mount-session mount) session)
        (setf (ebox-mount-session mount) nil))
      (mapc #'delete-overlay (ebox--input-session-overlays session))
      (setf (ebox--input-session-overlays session) nil)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (remove-hook 'pre-command-hook #'ebox--input-pre-command t)
          (remove-hook 'post-command-hook #'ebox--input-post-command t)
          (when (ebox--input-session-emulation session)
            (let ((rest (delq (ebox--input-session-emulation session)
                              emulation-mode-map-alists)))
              (if (equal rest (default-value 'emulation-mode-map-alists))
                  (kill-local-variable 'emulation-mode-map-alists)
                (setq-local emulation-mode-map-alists rest))))))
      (if (and (buffer-live-p shadow)
               (eq (ebox-buffer-mount (ebox-mount-buffer mount)) mount)
               (ebox--node-live-p node mount))
          (progn
            (ebox--input-drop-shadow node)
            (puthash node (cons mount shadow) ebox--input-shadow-cache)
            (puthash mount (cons shadow (gethash mount ebox--input-mount-shadows))
                     ebox--input-mount-shadows))
        (when (buffer-live-p shadow) (kill-buffer shadow)))
      (when-let* ((on-end (ebox--input-session-on-end session)))
        (funcall on-end)))))

(defun ebox--input-cleanup-mount (mount)
  "Kill cached shadow editing buffers owned by MOUNT."
  (dolist (buf (gethash mount ebox--input-mount-shadows))
    (when (buffer-live-p buf)
      (kill-buffer buf)))
  (remhash mount ebox--input-mount-shadows)
  (let ((root (ebox-mount-root mount)) stale)
    (maphash (lambda (node entry)
               (let ((buf (cdr entry)))
                 (when (or (not (buffer-live-p buf))
                           (eq (car entry) mount)
                           (eq (ebox-node-root node) root))
                   (push (cons node buf) stale))))
             ebox--input-shadow-cache)
    (dolist (entry stale)
      (remhash (car entry) ebox--input-shadow-cache)
      (when (buffer-live-p (cdr entry))
        (kill-buffer (cdr entry))))))

(defun ebox-input-end (session)
  "End SESSION and return its value."
  (ebox--input-check session)
  (unless (ebox--input-session-done session)
    (let* ((value (ebox--input-session-value session))
           (mount (ebox--input-session-mount session))
           (node (ebox--input-session-node session)))
      (ebox--input-release session)
      (when (and (eq (ebox-buffer-mount (ebox-mount-buffer mount)) mount)
                 (ebox--node-live-p node mount))
        (ebox--mutation
          (setf (ebox-node-text node) (copy-sequence value))
          (ebox--mark node ebox--d-layout)))
      value)))

(provide 'ebox-input)

;;; ebox-input.el ends here
