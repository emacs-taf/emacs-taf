;;; ekp-text-metrics.el --- Text measurement, Unicode, and display watch -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>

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

;; Shared Ring-0 text measurement, CJK/kinsoku punctuation predicates,
;; Unicode grapheme clustering, usable window width calculation, and
;; debounced display-change watching exported through `ekp'.

;;; Code:

(require 'cl-lib)

;;;; CJK, Kinsoku, and Grapheme Clustering

(defun ekp-text-metrics-cjk-char-p (char)
  "Return non-nil when CHAR is in canonical CJK or fullwidth ranges.
Covers Hangul Jamo, CJK radicals/symbols/kana/bopomofo/compatibility,
CJK unified ideographs (BMP and SIP/TIP extensions), Hangul syllables,
and halfwidth/fullwidth forms."
  (declare (pure t) (side-effect-free t))
  (and (integerp char)
       (>= char #x1100)
       (or (<= char #x11FF)
           (and (>= char #x2E80) (<= char #x33FF))
           (and (>= char #x3400) (<= char #x4DBF))
           (and (>= char #x4E00) (<= char #x9FFF))
           (and (>= char #xA960) (<= char #xA97F))
           (and (>= char #xAC00) (<= char #xD7FF))
           (and (>= char #xF900) (<= char #xFAFF))
           (and (>= char #xFE10) (<= char #xFE1F))
           (and (>= char #xFE30) (<= char #xFE6F))
           (and (>= char #xFF00) (<= char #xFFEF))
           (and (>= char #x20000) (<= char #x3FFFF)))))

(defsubst ekp--tm-cjk-char-p (char)
  "Internal inline alias for `ekp-text-metrics-cjk-char-p' on CHAR."
  (declare (pure t) (side-effect-free t))
  (ekp-text-metrics-cjk-char-p char))

(defun ekp-text-metrics-cjk-fullwidth-punct-p (char)
  "Return non-nil when CHAR is a full-width CJK punctuation character.
Requires a Unicode punctuation general category (or U+FF5E fullwidth
tilde), excluding U+3007 ideographic number zero, Suzhou numerals,
full-width alphanumerics, and U+3000 ideographic space."
  (declare (side-effect-free t))
  (and (characterp char)
       (or (and (>= char #x3001) (<= char #x303F))
           (and (>= char #xFE10) (<= char #xFE1F))
           (and (>= char #xFE30) (<= char #xFE6F))
           (and (>= char #xFF01) (<= char #xFF60)))
       (or (memq (get-char-code-property char 'general-category)
                 '(Pc Pd Ps Pe Pi Pf Po))
           (eq char #xFF5E))))

(defalias 'ekp--tm-cjk-fullwidth-punct-p #'ekp-text-metrics-cjk-fullwidth-punct-p)

(defconst ekp--tm-kinsoku-no-start-chars
  (concat "!%),.:;?]}¢°’”‰′″℃"
          "、。〉》」』】〕〗〙〛〜〞ゝゞ・ヽヾ"
          "！％），．：；？］｝～｡｣､･…‥ー—"
          "»›·")
  "Prohibited line-start kinsoku punctuation characters.")

(defconst ekp--tm-kinsoku-no-start-table
  (let ((table (make-char-table 'ekp-tm-kinsoku nil)))
    (dolist (ch (string-to-list ekp--tm-kinsoku-no-start-chars))
      (aset table ch t))
    (dolist (range '((#x3001 . #x303F)
                     (#xFE10 . #xFE1F)
                     (#xFE30 . #xFE6F)
                     (#xFF01 . #xFF60)))
      (let ((ch (car range))
            (limit (cdr range)))
        (while (<= ch limit)
          (when (and (ekp-text-metrics-cjk-fullwidth-punct-p ch)
                     (memq (get-char-code-property ch 'general-category)
                           '(Pe Pf Po Pd)))
            (aset table ch t))
          (setq ch (1+ ch)))))
    table)
  "O(1) lookup table for prohibited line-start kinsoku characters.")

(defconst ekp--tm-kinsoku-no-end-extra
  '(?$ ?£ ?¥ #xFF04 #xFFE1 #xFFE5)
  "Currency prefix symbols prohibited at line end.")

(defun ekp-text-metrics-kinsoku-no-start-p (char)
  "Return non-nil when CHAR must not begin a wrapped line."
  (declare (side-effect-free t))
  (and (characterp char)
       (aref ekp--tm-kinsoku-no-start-table char)))

(defalias 'ekp--tm-kinsoku-no-start-p #'ekp-text-metrics-kinsoku-no-start-p)

(defun ekp-text-metrics-kinsoku-no-end-p (char)
  "Return non-nil when CHAR must not end a wrapped line.
Matches Unicode opening/initial punctuation (`Ps'/`Pi') plus currency
prefixes such as `$', `£', and `¥'."
  (declare (side-effect-free t))
  (and (characterp char)
       (or (memq (get-char-code-property char 'general-category) '(Ps Pi))
           (memq char ekp--tm-kinsoku-no-end-extra))))

(defalias 'ekp--tm-kinsoku-no-end-p #'ekp-text-metrics-kinsoku-no-end-p)

(defun ekp-text-metrics-extension-char-p (char)
  "Return non-nil when CHAR extends the preceding grapheme cluster."
  (declare (side-effect-free t))
  (and (characterp char)
       (>= char #x300)
       (or (<= char #x36F)
           (and (>= char #x1AB0) (<= char #x1AFF))
           (and (>= char #x1DC0) (<= char #x1DFF))
           (and (>= char #x20D0) (<= char #x20FF))
           (and (>= char #xFE00) (<= char #xFE0F))
           (and (>= char #xFE20) (<= char #xFE2F))
           (and (>= char #x1F3FB) (<= char #x1F3FF))
           (and (>= char #xE0020) (<= char #xE007F))
           (and (>= char #xE0100) (<= char #xE01EF))
           (eq char #x200D)
           (memq (get-char-code-property char 'general-category)
                 '(Mn Mc)))))

(defsubst ekp--tm-extension-char-p (char)
  "Internal inline alias for `ekp-text-metrics-extension-char-p' on CHAR."
  (declare (side-effect-free t))
  (ekp-text-metrics-extension-char-p char))

(defun ekp-text-metrics-regional-indicator-p (char)
  "Return non-nil when CHAR is a Unicode regional indicator symbol."
  (declare (pure t) (side-effect-free t))
  (and (integerp char)
       (>= char #x1F1E6)
       (<= char #x1F1FF)))

(defsubst ekp--tm-regional-indicator-p (char)
  "Internal inline alias for `ekp-text-metrics-regional-indicator-p' on CHAR."
  (declare (pure t) (side-effect-free t))
  (ekp-text-metrics-regional-indicator-p char))

(defun ekp-text-metrics-cluster-end (string start end)
  "Return the exclusive end index of the grapheme cluster at START.
Scans STRING from START up to END."
  (declare (side-effect-free t))
  (if (>= start end)
      end
    (let ((next (1+ start)))
      (if (and (< (aref string start) 128)
               (or (>= next end) (< (aref string next) 128)))
          next
        (when (and (< next end)
                   (ekp-text-metrics-regional-indicator-p (aref string start))
                   (ekp-text-metrics-regional-indicator-p (aref string next)))
          (setq next (1+ next)))
        (while (and (< next end)
                    (let ((ch (aref string next)))
                      (or (ekp-text-metrics-extension-char-p ch)
                          (and (eq (aref string (1- next)) #x200D)
                               (not (memq (get-char-code-property
                                           ch 'general-category)
                                          '(Zs Zl Zp Cc)))))))
          (setq next (1+ next)))
        next))))

(defalias 'ekp--tm-cluster-end #'ekp-text-metrics-cluster-end)

(defun ekp-text-metrics-zero-width-attaching-p (char)
  "Return non-nil when zero-width CHAR attaches to the preceding glyph.
Combining marks (`Mn'/`Mc'/`Me'), ZWJ/ZWNJ, CGJ, word joiner, BOM, and
variation selectors return non-nil; zero-width space (U+200B) returns nil."
  (declare (side-effect-free t))
  (and (characterp char)
       (or (memq (get-char-code-property char 'general-category) '(Mn Mc Me))
           (memq char '(#x200C #x200D #x034F #x2060 #xFEFF))
           (and (>= char #xFE00) (<= char #xFE0F))
           (and (>= char #xE0100) (<= char #xE01EF)))))

(defalias 'ekp--tm-zero-width-attaching-p #'ekp-text-metrics-zero-width-attaching-p)

;;;; Pixel Measurement and Usable Window Width

(defconst ekp--tm-work-buffer-name " *ekp-text-metrics*"
  "Name of the single reusable hidden measurement buffer.")

(defvar ekp--tm-work-buffer
  (get-buffer-create ekp--tm-work-buffer-name t)
  "Single reusable hidden buffer used for fallback and size measurement.")

(defun ekp--tm-ensure-work-buffer ()
  "Return the live reusable hidden measurement buffer."
  (if (buffer-live-p ekp--tm-work-buffer)
      ekp--tm-work-buffer
    (setq ekp--tm-work-buffer
          (get-buffer-create ekp--tm-work-buffer-name t))))

(defconst ekp--tm-buffer-locals-list
  '(face-remapping-alist
    text-scale-mode-amount
    buffer-face-mode-face
    buffer-display-table
    overline-margin
    line-spacing
    tab-width
    default-text-properties
    char-property-alias-alist
    bidi-paragraph-direction)
  "Canonical buffer-local variables that affect measured text size.")

(defun ekp-text-metrics-buffer-locals ()
  "Return a fresh list of canonical display-metric buffer-local variables."
  (declare (side-effect-free t))
  (copy-sequence ekp--tm-buffer-locals-list))

(defconst ekp--tm-native-buffer-pixel-width
  (let ((max (cdr (func-arity 'string-pixel-width))))
    (or (eq max 'many) (>= max 2)))
  "Non-nil when `string-pixel-width' accepts a BUFFER argument (Emacs 31+).")

(defun ekp--tm-resolve-buffer (buffer)
  "Resolve BUFFER to a live buffer, defaulting to `current-buffer'."
  (let ((resolved
         (cond ((null buffer) (current-buffer))
               ((bufferp buffer) buffer)
               ((stringp buffer)
                (or (get-buffer buffer)
                    (error "No buffer named %s" buffer)))
               (t (signal 'wrong-type-argument (list 'bufferp buffer))))))
    (unless (buffer-live-p resolved)
      (error "Cannot measure text in killed buffer %S" resolved))
    resolved))

(defun ekp--tm-capture-locals (source)
  "Return an alist of active display-metric overrides in SOURCE."
  (let ((is-current (eq source (current-buffer)))
        overrides)
    (dolist (variable ekp--tm-buffer-locals-list)
      (cond
       ((local-variable-p variable source)
        (push (cons variable (buffer-local-value variable source)) overrides))
       ((and is-current
             (boundp variable)
             (or (not (default-boundp variable))
                 (not (equal (symbol-value variable)
                             (default-value variable)))))
        (push (cons variable (symbol-value variable)) overrides))))
    (nreverse overrides)))

(defun ekp--tm-measure-in-buffer (string source)
  "Return (WIDTH . HEIGHT) of STRING measured with SOURCE's display locals."
  (let ((locals (ekp--tm-capture-locals source)))
    (with-current-buffer (ekp--tm-ensure-work-buffer)
      (dolist (variable ekp--tm-buffer-locals-list)
        (when (local-variable-p variable)
          (kill-local-variable variable)))
      (pcase-dolist (`(,variable . ,value) locals)
        (set (make-local-variable variable) value))
      (setq-local display-line-numbers nil
                  line-prefix nil
                  wrap-prefix nil
                  truncate-lines t)
      (let ((inhibit-read-only t)
            deactivate-mark)
        (erase-buffer)
        (insert string)
        (when (> (point-max) (point-min))
          (add-text-properties (point-min) (point-max)
                               '(line-prefix "" wrap-prefix "")))
        (prog1 (buffer-text-pixel-size nil nil t)
          (erase-buffer))))))

(defun ekp--tm-native-fast-path-p (string source)
  "Return non-nil when Emacs 31 `string-pixel-width' matches SOURCE."
  (and ekp--tm-native-buffer-pixel-width
       (not (buffer-local-value 'buffer-display-table source))
       (or (not (string-search "\t" string))
           (not (local-variable-p 'tab-width source)))
       (or (not (eq source (current-buffer)))
           (local-variable-p 'face-remapping-alist source)
           (equal face-remapping-alist
                  (default-value 'face-remapping-alist)))))

(defun ekp-text-metrics-string-pixel-width (string &optional buffer)
  "Return the pixel width of STRING as rendered in BUFFER.
BUFFER defaults to the current buffer.  Uses Emacs 31's two-argument
`string-pixel-width' when supported, else synchronizes canonical
display-metric locals into a single reusable hidden work buffer."
  (unless (stringp string)
    (signal 'wrong-type-argument (list 'stringp string)))
  (let ((source (ekp--tm-resolve-buffer buffer)))
    (cond
     ((zerop (length string)) 0)
     ((ekp--tm-native-fast-path-p string source)
      (with-suppressed-warnings ((callargs string-pixel-width))
        ;; string-pixel-width-allow: arity-probed Emacs 31+ fast path
        (string-pixel-width string source)))
     (t
      (car (ekp--tm-measure-in-buffer string source))))))

(defalias 'ekp--tm-string-pixel-width #'ekp-text-metrics-string-pixel-width)

(defun ekp-text-metrics-string-pixel-size (string &optional buffer)
  "Return (WIDTH . HEIGHT) in pixels of STRING as rendered in BUFFER.
BUFFER defaults to the current buffer.  Measures in the shared hidden
work buffer carrying BUFFER's display-metric local variables."
  (unless (stringp string)
    (signal 'wrong-type-argument (list 'stringp string)))
  (let ((source (ekp--tm-resolve-buffer buffer)))
    (ekp--tm-measure-in-buffer string source)))

(defun ekp-text-metrics-window-usable-width (&optional window)
  "Return the usable inner pixel width of WINDOW, or nil if not live.
WINDOW defaults to the selected window.  Accounts for fringes, margins,
scroll bars, and the truncation/continuation glyph column reserved when
no right fringe is present."
  (let ((win (or window (selected-window))))
    (when (window-live-p win)
      (let* ((outer (window-pixel-width win))
             (body (window-body-width win t))
             (fringes (window-fringes win))
             (margins (window-margins win))
             (frame (window-frame win))
             (char-width (frame-char-width frame)) ; frame metric
             (decoration (+ (or (nth 0 fringes) 0)
                            (or (nth 1 fringes) 0)
                            (or (window-scroll-bar-width win) 0)
                            (* (+ (or (car margins) 0)
                                  (or (cdr margins) 0))
                               char-width)))
             (expected (max 0 (- outer decoration)))
             (tolerance (max 1 (* 2 char-width)))
             (width (if (<= (abs (- body expected)) tolerance)
                        body
                      expected)))
        (if (zerop (or (nth 1 fringes) 0))
            (max 0 (- width char-width
                      (if (display-graphic-p frame) 1 0)))
          width)))))

(defalias 'ekp--tm-window-usable-width #'ekp-text-metrics-window-usable-width)

;;;; Debounced Display-Change Watcher

(defconst ekp--tm-default-debounce 0.05
  "Default debounce delay in seconds for display-change watchers.")

(cl-defstruct (ekp--tm-watcher
               (:constructor ekp--tm-watcher-create))
  "One registered display-change watcher."
  callback debounce timer reasons)

(defvar ekp--tm-watchers (make-hash-table :test 'equal)
  "Registry mapping KEY to `ekp--tm-watcher'.")

(defvar ekp--tm-hooks-installed nil
  "Non-nil while global display hooks are installed.")

(defvar ekp--tm-theme-fallback-advices nil
  "List of theme functions carrying Emacs 29 fallback `:after' advice.")

(defun ekp--tm-fire-watcher (key)
  "Invoke the registered watcher for KEY with accumulated reasons."
  (when-let* ((entry (gethash key ekp--tm-watchers)))
    (let ((callback (ekp--tm-watcher-callback entry))
          (reasons (nreverse (ekp--tm-watcher-reasons entry))))
      (setf (ekp--tm-watcher-timer entry) nil
            (ekp--tm-watcher-reasons entry) nil)
      (when reasons
        (funcall callback reasons)))))

(defun ekp--tm-schedule-reason (reason)
  "Record REASON on every active watcher and reschedule its debounce timer."
  (maphash
   (lambda (key entry)
     (unless (memq reason (ekp--tm-watcher-reasons entry))
       (push reason (ekp--tm-watcher-reasons entry)))
     (when-let* ((timer (ekp--tm-watcher-timer entry)))
       (cancel-timer timer))
     (setf (ekp--tm-watcher-timer entry)
           (run-at-time (ekp--tm-watcher-debounce entry)
                        nil
                        #'ekp--tm-fire-watcher
                        key)))
   ekp--tm-watchers))

(defun ekp--tm-on-window-size (&rest _args)
  "Notify watchers of a window size or configuration change."
  (ekp--tm-schedule-reason 'window-size))

(defun ekp--tm-on-text-scale (&rest _args)
  "Notify watchers of a buffer text-scale change."
  (ekp--tm-schedule-reason 'text-scale))

(defun ekp--tm-on-theme-change (&rest _args)
  "Notify watchers of a theme enable or disable change."
  (ekp--tm-schedule-reason 'theme))

(defun ekp--tm-on-font-change (&rest _args)
  "Notify watchers of a frame font change."
  (ekp--tm-schedule-reason 'font))

(defun ekp--tm-install-theme-hooks ()
  "Install theme hooks, using `:after' advice when hooks are absent."
  (if (boundp 'enable-theme-functions)
      (add-hook 'enable-theme-functions #'ekp--tm-on-theme-change)
    (advice-add 'enable-theme :after #'ekp--tm-on-theme-change)
    (cl-pushnew 'enable-theme ekp--tm-theme-fallback-advices))
  (if (boundp 'disable-theme-functions)
      (add-hook 'disable-theme-functions #'ekp--tm-on-theme-change)
    (advice-add 'disable-theme :after #'ekp--tm-on-theme-change)
    (cl-pushnew 'disable-theme ekp--tm-theme-fallback-advices)))

(defun ekp--tm-uninstall-theme-hooks ()
  "Remove theme hooks and any Emacs 29 fallback advices."
  (when (boundp 'enable-theme-functions)
    (remove-hook 'enable-theme-functions #'ekp--tm-on-theme-change))
  (when (boundp 'disable-theme-functions)
    (remove-hook 'disable-theme-functions #'ekp--tm-on-theme-change))
  (dolist (fn ekp--tm-theme-fallback-advices)
    (advice-remove fn #'ekp--tm-on-theme-change))
  (setq ekp--tm-theme-fallback-advices nil))

(defun ekp--tm-install-hooks ()
  "Install global display-change hooks when not already installed."
  (unless ekp--tm-hooks-installed
    (when (boundp 'window-size-change-functions)
      (add-hook 'window-size-change-functions #'ekp--tm-on-window-size))
    (when (boundp 'window-configuration-change-hook)
      (add-hook 'window-configuration-change-hook #'ekp--tm-on-window-size))
    (add-hook 'text-scale-mode-hook #'ekp--tm-on-text-scale)
    (when (boundp 'after-setting-font-hook)
      (add-hook 'after-setting-font-hook #'ekp--tm-on-font-change))
    (ekp--tm-install-theme-hooks)
    (setq ekp--tm-hooks-installed t)))

(defun ekp--tm-uninstall-hooks ()
  "Remove all global display-change hooks and fallback advices."
  (when ekp--tm-hooks-installed
    (when (boundp 'window-size-change-functions)
      (remove-hook 'window-size-change-functions #'ekp--tm-on-window-size))
    (when (boundp 'window-configuration-change-hook)
      (remove-hook 'window-configuration-change-hook
                   #'ekp--tm-on-window-size))
    (remove-hook 'text-scale-mode-hook #'ekp--tm-on-text-scale)
    (when (boundp 'after-setting-font-hook)
      (remove-hook 'after-setting-font-hook #'ekp--tm-on-font-change))
    (ekp--tm-uninstall-theme-hooks)
    (setq ekp--tm-hooks-installed nil)))

(defun ekp-text-metrics-watch-display (key callback &optional debounce)
  "Register KEY to invoke CALLBACK after display-change events settle.
CALLBACK is called as (CALLBACK REASONS), where REASONS is a non-empty
list of trigger symbols from `(window-size text-scale theme font)'.
DEBOUNCE is the trailing delay in seconds (default 0.05).  Re-registering
an existing KEY cancels its pending timer and replaces its settings."
  (unless (functionp callback)
    (signal 'wrong-type-argument (list 'functionp callback)))
  (let ((delay (if (null debounce) ekp--tm-default-debounce debounce)))
    (unless (and (numberp delay) (>= delay 0))
      (signal 'wrong-type-argument (list 'natnump delay)))
    (when-let* ((existing (gethash key ekp--tm-watchers))
                (timer (ekp--tm-watcher-timer existing)))
      (cancel-timer timer))
    (puthash key
             (ekp--tm-watcher-create
              :callback callback
              :debounce delay
              :timer nil
              :reasons nil)
             ekp--tm-watchers)
    (ekp--tm-install-hooks)
    key))

(defalias 'ekp--tm-watch-display #'ekp-text-metrics-watch-display)

(defun ekp-text-metrics-unwatch-display (key)
  "Unregister display watcher KEY, cancelling any pending timer.
Removes all global hooks and fallback advices when no watchers remain.
Returns non-nil if KEY was registered, nil otherwise."
  (when-let* ((entry (gethash key ekp--tm-watchers)))
    (when-let* ((timer (ekp--tm-watcher-timer entry)))
      (cancel-timer timer)
      (setf (ekp--tm-watcher-timer entry) nil))
    (remhash key ekp--tm-watchers)
    (when (zerop (hash-table-count ekp--tm-watchers))
      (ekp--tm-uninstall-hooks))
    t))

(defalias 'ekp--tm-unwatch-display #'ekp-text-metrics-unwatch-display)

(provide 'ekp-text-metrics)
;;; ekp-text-metrics.el ends here
