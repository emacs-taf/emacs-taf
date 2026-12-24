;;; etaf-editor.el --- Native editing behavior for embedded UI -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared editing behavior for application-owned native text areas.  The mode
;; preserves the major mode's editing, keymap, selection, undo and completion.
;; It owns only the empty hint and edit observation, never windows, layout,
;; application drafts, transport acknowledgements or rendered Ebox surfaces.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))
(require 'cl-lib)

(defvar etaf-editor-mode)
(defvar-local etaf-editor--hint nil
  "Owned empty-text overlay.")
(defvar-local etaf-editor--placeholder ""
  "Empty editor hint, excluded from the buffer value.")
(defvar-local etaf-editor--placeholder-face 'shadow
  "Face used for the empty editor hint.")
(defvar-local etaf-editor--on-change nil
  "Function observing accepted native text edits.")
(defvar-local etaf-editor--replacing nil
  "Non-nil while coalescing this mode's replacement notification.")
(defvar-local etaf-editor--notifying nil
  "Non-nil while the mode's change observer runs.")

(defun etaf-editor--require (buffer)
  "Require live BUFFER with the shared editor behavior enabled."
  (unless (and (buffer-live-p buffer)
               (buffer-local-value 'etaf-editor-mode buffer))
    (user-error "Expected a live buffer with etaf-editor-mode enabled"))
  buffer)

(defun etaf-editor--refresh-hint ()
  "Refresh the hint without adding it to text, selection or undo."
  (when (overlayp etaf-editor--hint)
    (save-restriction
      (widen)
      (move-overlay etaf-editor--hint (point-min) (point-min))
      (overlay-put etaf-editor--hint 'after-string
                   (when (= (point-min) (point-max))
                     (propertize etaf-editor--placeholder
                                 'face etaf-editor--placeholder-face
                                 'cursor t))))))

(defun etaf-editor--changed (&rest _change)
  "Observe accepted text without scheduling layout or rendering."
  (unless etaf-editor--replacing
    (etaf-editor--refresh-hint)
    (when (and etaf-editor--on-change (not etaf-editor--notifying))
      (let ((etaf-editor--notifying t))
        (funcall etaf-editor--on-change (current-buffer))))))

(defun etaf-editor--cleanup ()
  "Release the mode's overlay and hooks, not the caller's text or buffer."
  (when (overlayp etaf-editor--hint) (delete-overlay etaf-editor--hint))
  (setq etaf-editor--hint nil etaf-editor--on-change nil)
  (remove-hook 'after-change-functions #'etaf-editor--changed t)
  (remove-hook 'change-major-mode-hook #'etaf-editor--cleanup t)
  (remove-hook 'kill-buffer-hook #'etaf-editor--cleanup t))

;;;###autoload
(define-minor-mode etaf-editor-mode
  "Enable shared native editing behavior in the current editable UI buffer.
The application or component owns this buffer and its display.  Enabling
preserves text, major mode, key bindings, undo, point, mark, completion and
modified state.  No minibuffer, window, frame, process or timer is opened.
Disabling removes the hint and observer without discarding text.  Configure
this behavior with `etaf-editor-configure'."
  :lighter nil
  (if etaf-editor-mode
      (progn
        (unless (overlayp etaf-editor--hint)
          (setq etaf-editor--hint (make-overlay (point-min) (point-min))))
        (add-hook 'after-change-functions #'etaf-editor--changed nil t)
        (add-hook 'change-major-mode-hook #'etaf-editor--cleanup nil t)
        (add-hook 'kill-buffer-hook #'etaf-editor--cleanup nil t)
        (etaf-editor--refresh-hint))
    (etaf-editor--cleanup)))

;;;###autoload
(cl-defun etaf-editor-configure
    (&key (placeholder nil placeholder-p) (placeholder-face nil face-p)
          (on-change nil callback-p))
  "Configure shared editing behavior in the current buffer.
Enable `etaf-editor-mode' first.  Supplied PLACEHOLDER is a string copied
without properties.  PLACEHOLDER-FACE is a face specification (default shadow).
ON-CHANGE is nil or a function receiving the edited buffer after accepted
text changes.  Omitted fields retain their values; explicit nil removes the
observer.  Configuration never changes the text or calls ON-CHANGE.

Callbacks receive no eager text copy: read `etaf-editor-value' if needed.
An observer error propagates after the edit and does not erase the draft.
Do not edit the same buffer inside its observer.  Native typing is not an
ETAF render; application callbacks choose how to synchronize their state."
  (etaf-editor--require (current-buffer))
  (unless (and (or (not placeholder-p) (stringp placeholder))
               (or (not callback-p) (null on-change) (functionp on-change))
               (or (not face-p) (null placeholder-face)
                   (facep placeholder-face) (proper-list-p placeholder-face)))
    (user-error "Invalid editor placeholder, face or change observer"))
  (when placeholder-p
    (setq etaf-editor--placeholder (substring-no-properties placeholder)))
  (when face-p (setq etaf-editor--placeholder-face placeholder-face))
  (when callback-p (setq etaf-editor--on-change on-change))
  (etaf-editor--refresh-hint))

;;;###autoload
(defun etaf-editor-value (&optional buffer)
  "Return the widened, property-free text of native editor BUFFER.
BUFFER defaults to the current buffer; it must have `etaf-editor-mode'
enabled.  The caller owns the returned string.  This query never changes
point, mark, narrowing, modified state or undo."
  (with-current-buffer (etaf-editor--require (or buffer (current-buffer)))
    (save-restriction
      (widen)
      (buffer-substring-no-properties (point-min) (point-max)))))

;;;###autoload
(defun etaf-editor-replace (buffer text &optional expected-tick)
  "Replace editor BUFFER's value with property-free TEXT.
Return t on acceptance, including identical text.  If EXPECTED-TICK is
non-nil and differs from BUFFER's `buffer-chars-modified-tick', return nil
without changing anything.  Edit-then-undo also makes an earlier tick stale.
The caller decides whether an asynchronous result permits replacement.

Equal text preserves all edit state without notification.  A changed value
is one undoable replacement, retaining native markers where possible.  Other
native change hooks still run; this mode notifies ON-CHANGE once after the
replacement.  A callback error propagates but does not undo accepted text.
Explicit replacement may update a read-only buffer.  Invalid inputs, stale
buffers or replacement during ON-CHANGE signal `user-error'."
  (unless (and (stringp text) (or (null expected-tick) (integerp expected-tick)))
    (user-error "Expected string text and an optional integer modification tick"))
  (with-current-buffer (etaf-editor--require buffer)
    (when etaf-editor--notifying
      (user-error "Cannot replace editor text from its change observer"))
    (save-restriction
      (widen)
      (when (or (null expected-tick) (= expected-tick (buffer-chars-modified-tick)))
        (let ((value (substring-no-properties text)))
          (unless (equal value (buffer-substring-no-properties (point-min) (point-max)))
            (undo-boundary)
            (let ((inhibit-read-only t) (etaf-editor--replacing t))
              (atomic-change-group
                (replace-region-contents (point-min) (point-max) (lambda () value))))
            (undo-boundary)
            (etaf-editor--changed)))
        t))))

(provide 'etaf-editor)
;;; etaf-editor.el ends here
