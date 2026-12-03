;;; etaf-keys-palette.el --- Unified command palette, binding introspection and conflict checks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal submodule of `etaf-keys' providing:
;;   - `etaf-keys-effective-bindings' : single-source compiled binding table
;;   - `etaf-keys-check-conflict'     : unified conflict checker
;;   - `etaf-palette'                 : unified command palette spanning `:keys'
;;                                      (including fallback labels for unlabelled
;;                                      entries), visible regions, quick-jump,
;;                                      caret mode, controls and providers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-regions)
(require 'etaf-keys)
(require 'etaf-keys-cues)

(defvar etaf-palette-providers)
(defvar etaf-key-quick-jump)
(defvar etaf-key-caret-toggle)
(defvar etaf-key-region-select)
(declare-function etaf-quick-jump "etaf-jump" (&optional region-only runtime))
(declare-function etaf-caret-toggle "etaf-jump" (&optional runtime))

;;;; Introspection & conflict checks

;;;###autoload
(defun etaf-keys-effective-bindings (&optional runtime)
  "Return the compiled effective binding table for mounted RUNTIME.
Each element is a fresh plist containing `:key', `:label', `:source', `:kind'
(`application', `region', `region-direct', `number', `layer3', `extension' or
`framework'), and optional `:events', `:shadowed-by' and `:conflict-note'."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-sync runtime)
  (let* ((table (etaf-runtime-key-table runtime))
         (items (append (plist-get table :layer3-entries)
                        (plist-get table :app-entries)
                        (plist-get table :region-direct-entries)
                        (plist-get table :number-entries)
                        (plist-get table :ext-entries)
                        (plist-get table :framework-entries))))
    (mapcar #'copy-sequence items)))

;;;###autoload
(defun etaf-keys-check-conflict (key &optional runtime)
  "Check whether KEY conflicts with framework or RUNTIME bindings.
Return nil when conflict-free, or a plist `(:kind :key :owner :reason)'."
  (let* ((ev (etaf--keys-event key))
         (kdesc (key-description ev))
         (reserved (etaf--keys-reserved-events)))
    (cond
     ((or (= (length ev) 0)
          (member (vector (aref ev 0)) reserved))
      (list :kind 'framework-reserved
            :key kdesc
            :owner 'etaf
            :reason (format "框架保留键 %s，禁止覆盖" kdesc)))
     ((and runtime (etaf-runtime-mounted-p runtime))
      (etaf--keys-sync runtime)
      (let* ((table (etaf-runtime-key-table runtime))
             (entries (append (plist-get table :app-entries)
                              (plist-get table :region-direct-entries)))
             (hit nil))
        (dolist (entry entries)
          (when (and (not hit) (not (plist-get entry :shadowed-by)))
            (let ((eev (plist-get entry :events)))
              (when (and eev (etaf--keys-overlap-p ev eev))
                (setq hit (list :kind 'app-key
                                :key kdesc
                                :owner (plist-get entry :source)
                                :reason (format "与当前页面「%s」快捷键 %s（%s）冲突"
                                                (plist-get entry :source)
                                                (plist-get entry :key)
                                                (or (plist-get entry :label) "已占用"))))))))
        hit)))))

;;;; Unified command palette

(defun etaf--keys-control-label (runtime ref node)
  "Return the palette label of control NODE registered as REF in RUNTIME."
  (let* ((props (and ref (etaf--keys-props runtime ref)))
         (label (plist-get props :aria-label))
         (bounds (and (not label) (ebox-node-bounds node t)))
         (text (or (and label (format "%s" label))
                   (and bounds
                        (with-current-buffer (etaf-runtime-buffer runtime)
                          (buffer-substring-no-properties (car bounds) (cdr bounds)))))))
    (when text
      (setq text (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " text)))
      (unless (string-empty-p text)
        (truncate-string-to-width text 60 nil nil "…")))))

(defun etaf--keys-command-fallback-label (fn raw-key eff-key)
  "Derive a concise readable palette label for an unlabelled `:keys' entry.
Inspects RAW-KEY when it is a standard action slot keyword, FN's symbol name
or first docstring line, or falls back to EFF-KEY's key description."
  (cond
   ((keywordp raw-key)
    (etaf--keys-standard-slot-label raw-key))
   ((symbolp fn)
    (let* ((doc (documentation fn t))
           (first-line (and (stringp doc)
                            (string-trim (car (split-string doc "\n"))))))
      (if (and first-line (not (string-empty-p first-line)))
          (truncate-string-to-width first-line 48 nil nil "…")
        (symbol-name fn))))
   ((or (stringp eff-key) (vectorp eff-key))
    (format "按键 %s" (key-description (etaf--keys-event eff-key))))
   ((or (stringp raw-key) (vectorp raw-key))
    (format "按键 %s" (key-description (etaf--keys-event raw-key))))
   (t nil)))

(defun etaf--keys-palette-candidates (runtime)
  "Return palette entries (LABEL ANNOTATION FUNCTION) for RUNTIME.
Includes all reachable `:keys' (synthesizing readable labels when omitted and
keeping user-unbound entries accessible), visible regions in scope, built-in
quick-jump and caret helpers, Close when `:on-dismiss' is in scope, focusable
controls, and registered `etaf-palette-providers' outside modal/local walls."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (chain (etaf--keys-chain runtime))
         (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain)))))
         seen-events
         candidates)
    ;; 1. Reachable scoped `:keys' (honoring standard action slots & user overrides).
    (dolist (ref chain)
      (let ((props (etaf--keys-props runtime ref)))
        (unless (plist-get props :disabled)
          (dolist (entry (plist-get props :keys))
            (let* ((raw-key (car entry))
                   (fn (nth 1 entry))
                   (eff-key (etaf--keys-resolve-entry-key runtime entry))
                   (ev (and eff-key (etaf--keys-event eff-key)))
                   (label (or (nth 2 entry)
                              (etaf--keys-command-fallback-label fn raw-key eff-key))))
              (cond
               ((and ev (etaf--keys-pointer-event-p ev)) nil)
               ((and ev (member ev seen-events)) nil)
               (label
                (when ev (push ev seen-events))
                (push (list label
                            (if ev (key-description ev) "未绑定")
                            (lambda () (etaf--keys-run runtime ref fn)))
                      candidates))))))))
    ;; 2. Visible region jumps in active scope.
    (dolist (reg (etaf--regions-in-scope runtime))
      (let* ((target-reg reg)
             (rlabel (etaf--regions-label target-reg))
             (ch (etaf--regions-key-char (plist-get target-reg :key)))
             (direct (and ch (plist-get target-reg :direct)))
             (annot (cond
                     (direct (char-to-string ch))
                     ((and ch (stringp etaf-key-region-select)
                           (not (string-empty-p etaf-key-region-select)))
                      (format "%s %c" etaf-key-region-select ch))
                     (t "region"))))
        (push (list (format "切换区域：%s" rlabel)
                    annot
                    (lambda () (etaf--regions-focus runtime target-reg)))
              candidates)))
    ;; 3. Built-in quick-jump hints & keyboard caret reading/copy mode.
    (when (fboundp 'etaf-quick-jump)
      (push (list "快捷跳转标签"
                  (or (and (stringp etaf-key-quick-jump)
                           (not (string-empty-p etaf-key-quick-jump))
                           etaf-key-quick-jump)
                      "M-x etaf-quick-jump")
                  (lambda () (etaf-quick-jump nil runtime)))
            candidates))
    (when (fboundp 'etaf-caret-toggle)
      (push (list "选字复制模式"
                  (or (and (stringp etaf-key-caret-toggle)
                           (not (string-empty-p etaf-key-caret-toggle))
                           etaf-key-caret-toggle)
                      "M-x etaf-caret-toggle")
                  (lambda () (etaf-caret-toggle runtime)))
            candidates))
    ;; 4. Dismiss action when `:on-dismiss' is in scope.
    (when-let* ((ref (etaf--keys-dismiss-ref runtime chain)))
      (push (list "Close" "<escape>"
                  (lambda () (etaf-dispatch-event runtime ref 'dismiss)))
            candidates))
    ;; 5. Focusable interactive controls in scope.
    (dolist (node (etaf--keys-scope-stops runtime))
      (let* ((ref (etaf-runtime-node-host-ref runtime node))
             (label (etaf--keys-control-label runtime ref node))
             (props (and ref (etaf--keys-props runtime ref)))
             (role (plist-get props :role)))
        (when label
          (push (list label (if role (format "%s" role) "control")
                      (lambda ()
                        (ebox-focus node buffer)
                        (when (and (functionp (plist-get props :on-press))
                                   (not (plist-get props :disabled)))
                          (etaf-dispatch-event runtime ref 'press))))
                candidates))))
    ;; 6. External providers (such as `etaf-ext') outside modal/local walls.
    (unless boundary-p
      (dolist (provider etaf-palette-providers)
        (when (functionp provider)
          (dolist (extra (condition-case nil (funcall provider runtime) (error nil)))
            (when (and (proper-list-p extra) (= (length extra) 3))
              (push extra candidates))))))
    (nreverse candidates)))

;;;###autoload
(defun etaf-palette (&optional runtime)
  "Choose and run a command, region jump, extension action or control by name.
The candidates include reachable `:keys' (synthesizing fallback labels when
omitted), visible region jumps, built-in quick-jump and caret helpers, Close
when `:on-dismiss' is in scope, focusable controls, and registered
`etaf-palette-providers' outside modal/local boundaries."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (let* ((candidates (etaf--keys-palette-candidates runtime))
           (table (make-hash-table :test #'equal))
           names)
      (unless candidates (user-error "No ETAF command is reachable here"))
      (dolist (candidate candidates)
        (let* ((base (car candidate)) (name base) (count 1))
          (while (gethash name table)
            (setq count (1+ count) name (format "%s <%d>" base count)))
          (puthash name candidate table)
          (push name names)))
      (setq names (nreverse names))
      (let* ((completion-extra-properties
              (list :annotation-function
                    (lambda (name)
                      (when-let* ((candidate (gethash name table)))
                        (concat "  " (propertize (nth 1 candidate)
                                                 'face 'completions-annotations))))))
             (choice (completing-read
                      "Command: "
                      (lambda (string predicate action)
                        (if (eq action 'metadata)
                            '(metadata (display-sort-function . identity))
                          (complete-with-action action names string predicate)))
                      nil t)))
        (funcall (nth 2 (gethash choice table)))))))

(provide 'etaf-keys-palette)
;;; etaf-keys-palette.el ends here
