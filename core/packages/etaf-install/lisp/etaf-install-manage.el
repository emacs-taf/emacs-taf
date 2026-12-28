;;; etaf-install-manage.el --- Interactive manager UI for ETAF packages -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The `*ETAF Packages*' tabulated-list interface for `etaf-install'.

;;; Code:

(require 'cl-lib)
(require 'package)
(require 'subr-x)
(require 'tabulated-list)
(require 'etaf-install-catalog)
(require 'etaf-install-native)
(require 'etaf-install-doctor)
(require 'etaf-install-ops)

;;; The ETAF Packages buffer

(defvar etaf-install--manage-width-override nil
  "Internal test override for `*ETAF Packages*' viewport width in columns.")

(defvar-local etaf-install--manage-cache nil
  "Cached status plists for the ETAF Packages buffer.")

(defvar-local etaf-install--manage-summary-cache nil
  "Cached mode-line summary counts plist for `*ETAF Packages*'.")

(defvar-local etaf-install--manage-layout nil
  "Current responsive column layout plist for `*ETAF Packages*'.")

(defvar-local etaf-install--manage-last-width nil
  "Last viewport column width applied to `*ETAF Packages*'.")

(defvar-local etaf-install--manage-last-status nil
  "Pending status headline set by a manage action for `post-command-hook'.")

(defvar-local etaf-install--manage-suppress-hints nil
  "Non-nil after quitting `*ETAF Packages*' so `post-command-hook' stays silent.")

(defconst etaf-install--group-short-labels
  '((application . "App") (game . "Game") (framework . "Core"))
  "Compact group labels used in narrow `*ETAF Packages*' viewports.")

(defun etaf-install--manage-update-summary-cache (statuses)
  "Update cached mode-line summary counts from STATUSES."
  (setq etaf-install--manage-summary-cache
        (list :total (length statuses)
              :updates (cl-count-if (lambda (s) (plist-get s :update)) statuses)
              :installer (or (etaf-install--version-string
                              (etaf-install--installed-version 'etaf-install))
                             "dev"))))

(defun etaf-install--manage-statuses ()
  "Return cached target status plists for this buffer."
  (or etaf-install--manage-cache
      (let ((statuses (etaf-install-status)))
        (setq etaf-install--manage-cache statuses)
        (etaf-install--manage-update-summary-cache statuses)
        statuses)))

(defun etaf-install--manage-invalidate ()
  "Drop cached target status and refresh responsive column widths."
  (setq etaf-install--manage-cache nil
        etaf-install--manage-last-width nil))

(defun etaf-install--manage-on-doctor-recheck (&rest _)
  "Refresh `*ETAF Packages*' when a doctor recheck completes."
  (when-let* ((mgr (get-buffer "*ETAF Packages*"))
              ((buffer-live-p mgr)))
    (with-current-buffer mgr
      (when (derived-mode-p 'etaf-install--manage-mode)
        (etaf-install--manage-invalidate)
        (tabulated-list-revert)))))

(add-hook 'etaf-install--doctor-recheck-functions
          #'etaf-install--manage-on-doctor-recheck)

(defun etaf-install--manage-window-width (&optional window)
  "Return effective column width for `*ETAF Packages*' in WINDOW."
  (cond
   ((integerp etaf-install--manage-width-override)
    (max 50 etaf-install--manage-width-override))
   (noninteractive 180)
   (t
    (let ((win (or (and (window-live-p window) window)
                   (get-buffer-window (current-buffer))
                   (selected-window))))
      (max 50 (if (window-live-p win) (window-body-width win) (frame-width)))))))

(defun etaf-install--manage-with-tooltip (text tooltip)
  "Return a copy of TEXT with `help-echo' set to TOOLTIP, preserving faces."
  (if (and (stringp tooltip) (not (string-empty-p tooltip)))
      (let ((copy (copy-sequence text)))
        (add-text-properties 0 (length copy) (list 'help-echo tooltip) copy)
        copy)
    text))

(defun etaf-install--manage-fit-list (items sep max-width &optional prefix overflow-sep)
  "Join propertized ITEMS with SEP to fit inside MAX-WIDTH display columns.
Optional PREFIX is prepended before the first item.  When ITEMS do not all
fit, append OVERFLOW-SEP (defaults to SEP) plus `+N' in `shadow' face so the
result never exceeds MAX-WIDTH."
  (let* ((pfx (or prefix ""))
         (ov-sep (or overflow-sep sep))
         (full (concat pfx (mapconcat #'identity items sep))))
    (if (<= (string-width full) max-width)
        full
      (let* ((total (length items))
             (fitted nil))
        (if (= total 1)
            ;; Never turn a single item (such as `✗ telega-server') into `+1';
            ;; truncate the item itself cleanly while preserving its face.
            (let* ((item (car items))
                   (face (get-text-property 0 'face item))
                   (room (max 1 (- max-width (string-width pfx))))
                   (cut (truncate-string-to-width item room nil nil "…")))
              (concat pfx (if face (propertize cut 'face face) cut)))
          (cl-loop for count downfrom (1- total) to 1
                   until fitted
                   do (let* ((head (mapconcat #'identity (cl-subseq items 0 count) sep))
                             (tail (propertize (format "%s+%d" ov-sep (- total count))
                                               'face 'shadow))
                             (cand (concat pfx head tail)))
                        (when (<= (string-width cand) max-width)
                          (setq fitted cand))))
          (or fitted
              (let ((fallback (concat pfx (propertize (format "+%d" total) 'face 'shadow))))
                (if (<= (string-width fallback) max-width)
                    fallback
                  (truncate-string-to-width fallback (max 1 max-width) nil nil "…")))))))))

(defun etaf-install--manage-status-text (status mode)
  "Return plain status text for STATUS under density MODE."
  (pcase mode
    ('narrow
     (cond ((plist-get status :update) "↑")
           ((plist-get status :installed-p) "●")
           (t "○")))
    ('compact
     (cond ((plist-get status :update) "● Update")
           ((plist-get status :installed-p) "● Installed")
           (t "○ Available")))
    (_
     (cond ((plist-get status :update) "● Update")
           ((plist-get status :installed-p) "● Installed")
           (t "● Not installed")))))

(defun etaf-install--manage-group-text (status mode)
  "Return plain group text for STATUS under density MODE."
  (let ((group (plist-get status :group)))
    (if (eq mode 'wide)
        (or (cdr (assq group etaf-install--group-labels))
            (capitalize (symbol-name group)))
      (or (cdr (assq group etaf-install--group-short-labels))
          (capitalize (symbol-name group))))))

(defun etaf-install--manage-version-text (version &optional update)
  "Return plain version display text for VERSION and UPDATE flag."
  (let ((ver (or version "—")))
    (if update (concat ver " ↑") ver)))

(defun etaf-install--cli-tool-name (tool)
  "Return short display name for manual CLI TOOL."
  (or (plist-get (cdr (assq tool etaf-install--cli-catalog)) :name)
      (symbol-name tool)))

(defun etaf-install--manage-cli-natural-width (status)
  "Return natural display width needed for STATUS's System CLI cell."
  (let ((cli (plist-get status :system-cli)))
    (if (null cli)
        1
      (let ((req (plist-get cli :required))
            (opt (plist-get cli :optional)))
        (cond
         (req
          (string-width
           (mapconcat (lambda (item)
                        (format "✓ %s" (etaf-install--cli-tool-name (car item))))
                      req " · ")))
         (opt
          (let* ((names (mapcar (lambda (item)
                                  (etaf-install--cli-tool-name (car item)))
                                opt))
                 (sample (if (> (length names) 3)
                             (format "opt: %s, %s, +%d"
                                     (car names) (cadr names) (- (length names) 2))
                           (concat "opt: " (mapconcat #'identity names ", ")))))
            (string-width sample)))
         (t 1))))))

(defun etaf-install--manage-compute-layout (statuses total-width)
  "Compute a content-driven responsive column layout for STATUSES in TOTAL-WIDTH."
  (let* ((mode (cond ((>= total-width 120) 'wide)
                     ((>= total-width 92) 'compact)
                     (t 'narrow)))
         (updated-style (cond ((>= total-width 138) 'datetime)
                              ((>= total-width 112) 'date)
                              (t nil)))
         (show-updated (not (null updated-style)))
         (updated-with-time (eq updated-style 'datetime))
         (gutter (if (eq mode 'narrow) 0 1))
         (h-status (if (eq mode 'narrow) "St" "Status"))
         (h-target "Target")
         (h-group (if (eq mode 'wide) "Group" "Grp"))
         (h-inst (if (eq mode 'wide) "Installed" "Inst"))
         (h-avail (if (eq mode 'wide) "Available" "Avail"))
         (h-updated "Updated")
         (h-run (if (eq mode 'narrow) "Run" "Runtime"))
         (h-cli (if (eq mode 'narrow) "CLI" "System CLI"))
         (h-deps (if (eq mode 'narrow) "Deps" "Depends on"))
         (max-w (lambda (fn floor)
                  (cl-reduce #'max statuses :key fn :initial-value floor)))
         (status-c (funcall max-w
                            (lambda (s)
                              (string-width (etaf-install--manage-status-text s mode)))
                            (string-width h-status)))
         (group-c (funcall max-w
                           (lambda (s)
                             (string-width (etaf-install--manage-group-text s mode)))
                           (string-width h-group)))
         (inst-c (funcall max-w
                          (lambda (s)
                            (string-width (etaf-install--manage-version-text
                                           (plist-get s :installed)
                                           (plist-get s :update))))
                          (string-width h-inst)))
         (avail-c (funcall max-w
                           (lambda (s)
                             (string-width (etaf-install--manage-version-text
                                            (plist-get s :available)
                                            (plist-get s :update))))
                           (string-width h-avail)))
         (updated-c (when show-updated
                      (funcall max-w
                               (lambda (s)
                                 (string-width (etaf-install--format-updated
                                                (plist-get s :updated)
                                                updated-with-time)))
                               (string-width h-updated))))
         (run-nat (funcall max-w
                           (lambda (s) (string-width (or (plist-get s :runtime) "—")))
                           (string-width h-run)))
         (target-nat (funcall max-w
                              (lambda (s)
                                (string-width (format "%s — %s"
                                                      (plist-get s :package)
                                                      (plist-get s :label))))
                              (string-width h-target)))
         (cli-nat (min 28 (funcall max-w
                                   #'etaf-install--manage-cli-natural-width
                                   (string-width h-cli))))
         (deps-nat (funcall max-w
                            (lambda (s)
                              (let ((deps (plist-get s :dependencies)))
                                (if deps
                                    (string-width (mapconcat #'symbol-name deps " · "))
                                  1)))
                            (string-width h-deps)))
         (headers (if show-updated
                      (list h-status h-target h-group h-inst h-avail h-updated h-run h-cli h-deps)
                    (list h-status h-target h-group h-inst h-avail h-run h-cli h-deps)))
         ;; Tabulated-list adds 1 left padding + (N - 1) inter-column spaces + 1 right safety cell.
         (budget (max 56 (- total-width (+ 1 (length headers)))))
         (status-w (+ status-c gutter))
         (group-w (+ group-c gutter))
         (inst-w (+ inst-c gutter))
         (avail-w (+ avail-c gutter))
         (updated-w (if show-updated (+ updated-c gutter) 0))
         (fixed (+ status-w group-w inst-w avail-w updated-w))
         (flex (max 34 (- budget fixed)))
         (run-want (+ run-nat gutter))
         (target-want (+ target-nat gutter))
         (cli-want (+ cli-nat gutter))
         (deps-want deps-nat)
         ;; Step 1: allocate clean floor widths to the 4 flexible columns.
         (run-w (min run-want (pcase mode ('narrow 7) ('compact 12) (_ 18))))
         (target-w (min target-want (pcase mode ('narrow 18) ('compact 24) (_ 28))))
         (cli-w (min cli-want (pcase mode ('narrow 11) ('compact 15) (_ 18))))
         (deps-w (min deps-want (pcase mode ('narrow 10) ('compact 14) (_ 18))))
         (used (+ run-w target-w cli-w deps-w)))
    ;; If floor widths exceed flex budget on an extreme narrow window, trim cleanly.
    (when (> used flex)
      (let ((over (- used flex)))
        (let ((d (min over (max 0 (- deps-w 6)))))
          (setq deps-w (- deps-w d) over (- over d)))
        (let ((d (min over (max 0 (- cli-w 7)))))
          (setq cli-w (- cli-w d) over (- over d)))
        (let ((d (min over (max 0 (- target-w 12)))))
          (setq target-w (- target-w d) over (- over d)))
        (let ((d (min over (max 0 (- run-w 5)))))
          (setq run-w (- run-w d) over (- over d)))))
    ;; Step 2: distribute surplus by value — Runtime exact fit, then System CLI
    ;; (capped in narrow/compact modes so Target and Depends on stay balanced),
    ;; then split remaining room smoothly between Target and Depends on.
    (let ((extra (max 0 (- flex (+ run-w target-w cli-w deps-w))))
          (cli-cap (pcase mode ('narrow 16) ('compact 20) (_ cli-want))))
      (when (> extra 0)
        (let ((add (min extra (max 0 (- run-want run-w)))))
          (setq run-w (+ run-w add) extra (- extra add))))
      (when (> extra 0)
        (let ((add (min extra (max 0 (- (min cli-want cli-cap) cli-w)))))
          (setq cli-w (+ cli-w add) extra (- extra add))))
      (when (> extra 0)
        (let* ((t-need (max 0 (- target-want target-w)))
               (t-share (min t-need (ceiling (* extra 0.6))))
               (d-rem (- extra t-share))
               (d-need (max 0 (- deps-want deps-w)))
               (d-add (min d-rem d-need))
               (leftover (- d-rem d-add))
               (t-extra (min (max 0 (- t-need t-share)) leftover)))
          (setq target-w (+ target-w t-share t-extra)
                deps-w (+ deps-w d-add (max 0 (- leftover t-extra)))))))
    (list :mode mode
          :show-updated show-updated
          :updated-style updated-style
          :width total-width
          :gutter gutter
          :headers headers
          :widths (if show-updated
                      (list status-w target-w group-w inst-w avail-w updated-w run-w cli-w deps-w)
                    (list status-w target-w group-w inst-w avail-w run-w cli-w deps-w))
          :target-max (max 8 (- target-w gutter))
          :runtime-max (max 5 (- run-w gutter))
          :cli-max (max 6 (- cli-w gutter))
          :deps-max (max 6 deps-w))))

(defun etaf-install--manage-apply-layout (&optional width)
  "Recompute and apply `tabulated-list-format' for WIDTH in `*ETAF Packages*'."
  (let* ((total-width (or width (etaf-install--manage-window-width)))
         (statuses (etaf-install--manage-statuses))
         (layout (etaf-install--manage-compute-layout statuses total-width))
         (headers (plist-get layout :headers))
         (widths (plist-get layout :widths)))
    (setq etaf-install--manage-layout layout
          etaf-install--manage-last-width total-width
          tabulated-list-format
          (apply #'vector
                 (cl-mapcar (lambda (title w) (list title w t)) headers widths)))
    (tabulated-list-init-header)
    layout))

(defun etaf-install--manage-refit-window (win)
  "Refit the `*ETAF Packages*' buffer displayed in WIN when its width changed."
  (when (window-live-p win)
    (with-current-buffer (window-buffer win)
      (when (derived-mode-p 'etaf-install--manage-mode)
        (let ((width (etaf-install--manage-window-width win)))
          (unless (eql width etaf-install--manage-last-width)
            (etaf-install--manage-apply-layout width)
            (tabulated-list-print t)))))))

(defun etaf-install--manage-on-resize (&optional frame-or-window)
  "Refit `*ETAF Packages*' columns when a frame or window width changes."
  (cond
   ((windowp frame-or-window)
    (etaf-install--manage-refit-window frame-or-window))
   ((framep frame-or-window)
    (dolist (win (window-list frame-or-window 'no-minibuf))
      (etaf-install--manage-refit-window win)))
   (t
    (dolist (win (window-list nil 'no-minibuf))
      (etaf-install--manage-refit-window win)))))

(defun etaf-install--manage-on-kill ()
  "Remove global resize hook when the last `*ETAF Packages*' buffer is killed."
  (let ((dying (current-buffer)))
    (unless (cl-some (lambda (buf)
                       (and (not (eq buf dying))
                            (buffer-live-p buf)
                            (with-current-buffer buf
                              (derived-mode-p 'etaf-install--manage-mode))))
                     (buffer-list))
      (remove-hook 'window-size-change-functions
                   #'etaf-install--manage-on-resize))))

(defun etaf-install--manage-status-cell (status layout)
  "Return the status cell for STATUS under LAYOUT."
  (let* ((mode (plist-get layout :mode))
         (text (etaf-install--manage-status-text status mode))
         (face (cond ((plist-get status :update) 'font-lock-keyword-face)
                     ((plist-get status :installed-p) 'success)
                     (t 'shadow)))
         (tip (cond
               ((plist-get status :update)
                (format "Update available: %s -> %s (press u to update)"
                        (plist-get status :installed)
                        (plist-get status :available)))
               ((plist-get status :installed-p)
                (format "Installed (%s)" (plist-get status :installed)))
               (t "Not installed (press i to install)"))))
    (etaf-install--manage-with-tooltip (propertize text 'face face) tip)))

(defun etaf-install--manage-target-cell (status layout)
  "Return the target cell for STATUS fitted to LAYOUT with a full tooltip."
  (let* ((pkg (symbol-name (plist-get status :package)))
         (label (or (plist-get status :label) ""))
         (group (etaf-install--manage-group-text status 'wide))
         (max-w (plist-get layout :target-max))
         (tip (format "%s — %s (%s)" pkg label group))
         (bold-pkg (propertize pkg 'face 'bold))
         (full (concat bold-pkg " — " (propertize label 'face 'shadow)))
         (text
          (cond
           ((<= (string-width full) max-w) full)
           ((>= (- max-w (string-width pkg) 3) 4)
            (let ((rem (- max-w (string-width pkg) 3)))
              (concat bold-pkg " — "
                      (propertize (truncate-string-to-width label rem nil nil "…")
                                  'face 'shadow))))
           ((<= (string-width pkg) max-w) bold-pkg)
           (t (propertize (truncate-string-to-width pkg max-w nil nil "…")
                          'face 'bold)))))
    (etaf-install--manage-with-tooltip text tip)))

(defun etaf-install--manage-group-cell (status layout)
  "Return the group cell for STATUS under LAYOUT."
  (let* ((mode (plist-get layout :mode))
         (group (plist-get status :group))
         (text (etaf-install--manage-group-text status mode))
         (full (etaf-install--manage-group-text status 'wide))
         (desc (cdr (assq group etaf-install--group-descriptions)))
         (tip (if desc
                  (format "Group: %s — %s" full desc)
                (format "Group: %s" full))))
    (etaf-install--manage-with-tooltip text tip)))

(defun etaf-install--manage-version-cell (version &optional update tooltip)
  "Return a version cell for VERSION, highlighting UPDATE and optional TOOLTIP."
  (let* ((version (or version "—"))
         (text (if update
                   (concat (propertize version 'face 'font-lock-keyword-face) " ↑")
                 (propertize version 'face 'shadow))))
    (etaf-install--manage-with-tooltip text tooltip)))

(defun etaf-install--manage-updated-cell (status layout)
  "Return the Updated cell for STATUS under LAYOUT with full tooltip."
  (let* ((stamp (plist-get status :updated))
         (with-time (eq (plist-get layout :updated-style) 'datetime))
         (text (etaf-install--format-updated stamp with-time))
         (tip (or (etaf-install--format-updated-tooltip stamp)
                  "Press `g' to refresh archive metadata.")))
    (etaf-install--manage-with-tooltip (propertize text 'face 'shadow) tip)))

(defun etaf-install--manage-available-tooltip (status)
  "Return tooltip string for the Available column of STATUS."
  (let* ((avail (plist-get status :available))
         (updated-tip (etaf-install--format-updated-tooltip
                       (plist-get status :updated)))
         (parts nil))
    (when avail
      (push (format "Available: %s" avail) parts))
    (when updated-tip
      (push updated-tip parts))
    (when parts
      (mapconcat #'identity (nreverse parts) "\n"))))

(defun etaf-install--manage-runtime-cell (status layout)
  "Return the runtime cell for STATUS fitted to LAYOUT with full tooltip."
  (let* ((runtime (or (plist-get status :runtime) "—"))
         (remedy (plist-get status :remedy))
         (max-w (plist-get layout :runtime-max))
         (face (cond ((or (equal runtime "Ready")
                          (string-prefix-p "Ready" runtime)) 'success)
                     ((equal runtime "—") 'shadow)
                     (t 'warning)))
         (shown (if (<= (string-width runtime) max-w)
                    runtime
                  (truncate-string-to-width runtime max-w nil nil "…")))
         (tip (if remedy
                  (format "%s\n%s\nPress ? for full capability report." runtime remedy)
                (unless (equal runtime "—")
                  (format "%s (press ? for capability report)" runtime)))))
    (etaf-install--manage-with-tooltip (propertize shown 'face face) tip)))

(defun etaf-install--manage-cli-tooltip (cli)
  "Return hover tooltip text describing manual System CLI summary CLI."
  (let* ((req (plist-get cli :required))
         (opt (plist-get cli :optional))
         (cmd (plist-get cli :install-command))
         (parts nil))
    (when req
      (push (concat "Required: "
                    (mapconcat (lambda (item)
                                 (format "%s %s"
                                         (if (cdr item) "✓" "✗")
                                         (etaf-install--cli-tool-name (car item))))
                               req ", "))
            parts))
    (when opt
      (push (concat "Optional: "
                    (mapconcat (lambda (item)
                                 (format "%s %s"
                                         (if (cdr item) "✓" "✗")
                                         (etaf-install--cli-tool-name (car item))))
                               opt ", "))
            parts))
    (when cmd
      (push (concat "Install: " cmd) parts))
    (push "Press ? for details and copyable commands." parts)
    (mapconcat #'identity (nreverse parts) "\n")))

(defun etaf-install--manage-cli-cell (status layout)
  "Return the System CLI cell for STATUS fitted to LAYOUT.
Shows only external OS CLI tools the user must install manually (excluding
auto-downloaded native modules, bundled package backends and managed engines)."
  (let ((cli (plist-get status :system-cli)))
    (if (null cli)
        (propertize "—" 'face 'shadow)
      (let* ((req (plist-get cli :required))
             (opt (plist-get cli :optional))
             (max-w (plist-get layout :cli-max))
             (tip (etaf-install--manage-cli-tooltip cli))
             (text
              (cond
               (req
                (let* ((render-item
                        (lambda (item)
                          (let ((ok (cdr item))
                                (name (etaf-install--cli-tool-name (car item))))
                            (propertize (format "%s %s" (if ok "✓" "✗") name)
                                        'face (if ok 'success 'warning)))))
                       (sep (propertize " · " 'face 'shadow))
                       (natural (mapconcat render-item req sep)))
                  (if (<= (string-width natural) max-w)
                      natural
                    ;; When compacting, prioritize missing (`✗') tools first so
                    ;; missing prerequisites never hide behind `+N'.
                    (let* ((ordered (append (cl-remove-if #'cdr req)
                                            (cl-remove-if-not #'cdr req)))
                           (pills (mapcar render-item ordered)))
                      (etaf-install--manage-fit-list pills sep max-w nil " · ")))))
               (opt
                (let* ((names (mapcar (lambda (item)
                                        (propertize (etaf-install--cli-tool-name (car item))
                                                    'face 'shadow))
                                      opt))
                       (pfx (propertize "opt: " 'face 'shadow))
                       (sep (propertize ", " 'face 'shadow)))
                  (etaf-install--manage-fit-list names sep max-w pfx ", ")))
               (t (propertize "—" 'face 'shadow)))))
        (etaf-install--manage-with-tooltip text tip)))))

(defun etaf-install--manage-dependency-cell (status layout)
  "Return the dependency cell for STATUS fitted to LAYOUT with `+N' overflow."
  (let ((dependencies (plist-get status :dependencies)))
    (if (null dependencies)
        (propertize "—" 'face 'shadow)
      (let* ((names (mapcar #'symbol-name dependencies))
             (max-w (plist-get layout :deps-max))
             (tip (format "Depends on (%d): %s"
                          (length names)
                          (mapconcat #'identity names " · ")))
             (items (mapcar (lambda (n) (propertize n 'face 'shadow)) names))
             (sep (propertize " · " 'face 'shadow))
             (text (etaf-install--manage-fit-list items sep max-w nil " · ")))
        (etaf-install--manage-with-tooltip text tip)))))

(defun etaf-install--manage-entries ()
  "Return tabulated-list entries for ETAF targets."
  (let* ((layout (or etaf-install--manage-layout
                     (etaf-install--manage-apply-layout)))
         (show-updated (plist-get layout :show-updated)))
    (mapcar
     (lambda (status)
       (let ((c-status (etaf-install--manage-status-cell status layout))
             (c-target (etaf-install--manage-target-cell status layout))
             (c-group (etaf-install--manage-group-cell status layout))
             (c-inst (etaf-install--manage-version-cell (plist-get status :installed)
                                                        (plist-get status :update)))
             (c-avail (etaf-install--manage-version-cell
                       (plist-get status :available)
                       (plist-get status :update)
                       (etaf-install--manage-available-tooltip status)))
             (c-run (etaf-install--manage-runtime-cell status layout))
             (c-cli (etaf-install--manage-cli-cell status layout))
             (c-deps (etaf-install--manage-dependency-cell status layout)))
         (list (plist-get status :package)
               (if show-updated
                   (vector c-status c-target c-group c-inst c-avail
                           (etaf-install--manage-updated-cell status layout)
                           c-run c-cli c-deps)
                 (vector c-status c-target c-group c-inst c-avail c-run c-cli c-deps)))))
     (etaf-install--manage-statuses))))

(defconst etaf-install--manage-keys
  '(("i" . "install")
    ("n" . "native")
    ("u" . "update")
    ("U" . "update all")
    ("d" . "remove")
    ("RET" . "open")
    ("?" . "doctor")
    ("g" . "refresh")
    ("l" . "packages")
    ("q" . "quit"))
  "Key-to-action hint pairs shown in the echo area for `*ETAF Packages*'.")

(defvar etaf-install--manage-refresh-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1]
      (lambda ()
        "Refresh the ETAF and installed targets' standard archives."
        (interactive)
        (etaf-install--manage-refresh-archives)))
    map)
  "Mouse map for the mode line's refresh button.")

(defun etaf-install--manage-summaries ()
  "Return the cached mode-line summary in every length, longest first."
  (let ((summary etaf-install--manage-summary-cache))
    (if (null summary)
        (list " ETAF Packages")
      (let* ((total (plist-get summary :total))
             (updates (plist-get summary :updates))
             (installer (plist-get summary :installer))
             (change (if (> updates 0)
                         (propertize (format " · %d updates available" updates)
                                     'face 'font-lock-keyword-face)
                       " · no updates"))
             (restart (when etaf-install--restart-needed
                        (propertize " · restart required" 'face 'warning))))
        (list (concat (format " ETAF Packages · %d targets · installer %s" total installer)
                      change restart)
              (concat (format " %d targets · installer %s" total installer) change restart)
              (concat (format " %d targets · installer %s" total installer) restart)
              (format " %d targets" total))))))

(defun etaf-install--manage-mode-line ()
  "Return the mode line for the ETAF Packages buffer.
The mode line shows only the summary and the refresh button; key hints are
displayed in the echo area."
  (let* ((button (propertize " Refresh " 'face 'mode-line-highlight
                             'mouse-face 'highlight
                             'keymap etaf-install--manage-refresh-map
                             'help-echo "Refresh package archives (g)"))
         (summaries (etaf-install--manage-summaries))
         (btn-w (string-width button))
         (win-w (window-width))
         (room (- win-w btn-w 1))
         (summary (or (cl-find-if (lambda (text) (<= (string-width text) room))
                                  summaries)
                      (car (last summaries))))
         (padding (max 1 (- win-w (string-width summary) btn-w))))
    (concat (propertize summary 'face 'mode-line-buffer-id)
            (make-string padding ?\s)
            button)))

(defun etaf-install--manage-format-key-hints (&optional width)
  "Return the formatted keybinding hint string for the echo area.
When WIDTH is positive, wrap between items so no hint breaks across lines."
  (let* ((sep "   ")
         (sep-width (string-width sep))
         (limit (or width (if noninteractive 120 (max 20 (- (frame-width) 2)))))
         (lines nil)
         (line "")
         (line-width 0))
    (dolist (entry etaf-install--manage-keys)
      (let* ((item (concat (propertize (car entry) 'face 'bold)
                           " "
                           (cdr entry)))
             (item-width (string-width item)))
        (cond
         ((= line-width 0)
          (setq line item
                line-width item-width))
         ((<= (+ line-width sep-width item-width) limit)
          (setq line (concat line sep item)
                line-width (+ line-width sep-width item-width)))
         (t
          (push line lines)
          (setq line item
                line-width item-width)))))
    (when (> line-width 0)
      (push line lines))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun etaf-install--manage-echo (&optional headline)
  "Display the manage key hints in the echo area.
When HEADLINE is non-nil, show it above the key hints."
  (let ((hints (etaf-install--manage-format-key-hints))
        (message-log-max nil))
    (if (and headline (not (string-empty-p headline)))
        (message "%s\n%s" headline hints)
      (message "%s" hints))))

(defun etaf-install--manage-show-current (&optional headline)
  "Show the manage key hints in the echo area.
When HEADLINE is non-nil, display it above the key hints."
  (etaf-install--manage-echo headline))

(defun etaf-install--manage-post-command ()
  "Refresh the echo-area key hints after a command."
  (let ((pending etaf-install--manage-last-status)
        (suppress etaf-install--manage-suppress-hints))
    (setq etaf-install--manage-last-status nil
          etaf-install--manage-suppress-hints nil)
    (unless (or suppress (active-minibuffer-window))
      (let ((msg (or pending (current-message))))
        (cond
         ((and pending (not (string-empty-p pending)))
          (etaf-install--manage-echo (car (split-string pending "\n"))))
         ((and this-command msg (not (eq this-command 'etaf-install-manage)))
          nil)
         (t
          (etaf-install--manage-show-current)))))))

(defun etaf-install--manage-current-target ()
  "Return the target at point or signal a user error."
  (or (tabulated-list-get-id)
      (user-error "No ETAF target on this line")))

(defun etaf-install--manage-on-revert ()
  "Invalidate cached status and refit columns before reverting `*ETAF Packages*'."
  (etaf-install--manage-invalidate)
  (etaf-install--manage-apply-layout))

(defun etaf-install--manage-reprint (&optional headline)
  "Invalidate the cache, refit columns and reprint the manage buffer.
When HEADLINE is non-nil, display it above the key hints in the echo area."
  (etaf-install--manage-invalidate)
  (etaf-install--manage-apply-layout)
  (tabulated-list-revert)
  (setq etaf-install--manage-last-status headline)
  (etaf-install--manage-show-current headline))

(defun etaf-install--manage-install ()
  "Install the target at point."
  (let ((package (etaf-install--manage-current-target)))
    (etaf-install package t)
    (etaf-install--manage-reprint (current-message))))

(defun etaf-install--manage-update ()
  "Update the target at point."
  (let* ((package (etaf-install--manage-current-target))
         (report (etaf-install-update package)))
    (etaf-install--manage-reprint
     (etaf-install--format-update-summary report))))

(defun etaf-install--manage-update-all ()
  "Update every installed target and the installer."
  (when (y-or-n-p "Update all installed ETAF targets and the installer? ")
    (let ((report (etaf-install-update)))
      (etaf-install--manage-reprint
       (etaf-install--format-update-summary report)))))

(defun etaf-install--manage-remove ()
  "Remove the target at point."
  (let ((package (etaf-install--manage-current-target)))
    (etaf-install-remove package)
    (etaf-install--manage-reprint (current-message))))

(defun etaf-install--manage-open ()
  "Open the installed target at point."
  (let* ((package (etaf-install--manage-current-target))
         (target (etaf-install--target package))
         (open (nth 3 target)))
    (unless (package-installed-p package)
      (user-error "%s is not installed" package))
    (unless open
      (user-error "%s has no open command" package))
    (let* ((facts (etaf-install-doctor package))
           (missing (cl-remove-if #'cadr (plist-get facts :required))))
      (if missing
          (progn
            (etaf-install--display-doctor package facts)
            (message "ETAF: %s requires %s — see *ETAF Installation*."
                     package (mapconcat #'car missing ", ")))
        (etaf-install--invoke-open package open)))))

(defun etaf-install--manage-install-native (&optional force)
  "Install prebuilt native module(s) for the target at point."
  (let ((package (etaf-install--manage-current-target)))
    (unless (package-installed-p package)
      (user-error "Install %s first (press `i')" package))
    (etaf-install--native-run
     package force (lambda (msg _report) (etaf-install--manage-reprint msg)))))

(defun etaf-install--manage-doctor ()
  "Show the doctor report for the target at point."
  (etaf-install--display-doctor (etaf-install--manage-current-target)))

(defun etaf-install--manage-refresh-archives ()
  "Refresh the ETAF and installed targets' standard archives."
  (unless package--initialized (package-initialize))
  (etaf-install--refresh-archives
   (cons 'etaf-install (etaf-install--installed-targets)))
  (let ((status-message "ETAF: package archives refreshed"))
    (message "%s" status-message)
    (etaf-install--manage-reprint status-message)))

(defun etaf-install--manage-list-packages ()
  "Open the standard package menu beside the ETAF list.
`list-packages' otherwise claims this window and hides the manager until it is
reopened."
  (let ((display-buffer-overriding-action '((display-buffer-pop-up-window))))
    (list-packages)))

(defun etaf-install--manage-quit ()
  "Quit the ETAF Packages window."
  (setq etaf-install--manage-suppress-hints t)
  (quit-window))

(defvar etaf-install--manage-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "i") (lambda () "Install the target at point." (interactive) (etaf-install--manage-install)))
    (define-key map (kbd "n") (lambda (&optional force) "Install prebuilt native module(s) for the target at point." (interactive "P") (etaf-install--manage-install-native force)))
    (define-key map (kbd "u") (lambda () "Update the target at point." (interactive) (etaf-install--manage-update)))
    (define-key map (kbd "U") (lambda () "Update every installed target and the installer." (interactive) (etaf-install--manage-update-all)))
    (define-key map (kbd "d") (lambda () "Remove the target at point." (interactive) (etaf-install--manage-remove)))
    (define-key map (kbd "RET") (lambda () "Open the installed target at point." (interactive) (etaf-install--manage-open)))
    (define-key map (kbd "?") (lambda () "Show the doctor report for the target at point." (interactive) (etaf-install--manage-doctor)))
    (define-key map (kbd "g") (lambda () "Refresh the ETAF and installed targets' standard archives." (interactive) (etaf-install--manage-refresh-archives)))
    (define-key map (kbd "l") (lambda () "Open the standard package menu beside the ETAF list." (interactive) (etaf-install--manage-list-packages)))
    (define-key map (kbd "q") (lambda () "Quit the ETAF Packages window." (interactive) (etaf-install--manage-quit)))
    map)
  "Key map for `etaf-install--manage-mode'.")

(define-derived-mode etaf-install--manage-mode tabulated-list-mode "ETAF Packages"
  "Major mode for the ETAF Packages buffer."
  :interactive nil
  (setq tabulated-list-format
        [("Status" 16 t) ("Target" 54 t) ("Group" 12 t)
         ("Installed" 10 t) ("Available" 10 t) ("Updated" 17 t)
         ("Runtime" 8 t) ("System CLI" 27 t) ("Depends on" 44 t)])
  (setq tabulated-list-entries #'etaf-install--manage-entries)
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key nil)
  (add-hook 'tabulated-list-revert-hook #'etaf-install--manage-on-revert nil t)
  (add-hook 'window-size-change-functions #'etaf-install--manage-on-resize)
  (add-hook 'kill-buffer-hook #'etaf-install--manage-on-kill nil t)
  (add-hook 'post-command-hook #'etaf-install--manage-post-command nil t)
  (setq-local mode-line-format '(:eval (etaf-install--manage-mode-line)))
  (hl-line-mode 1)
  (tabulated-list-init-header))

(defun etaf-install--manage-maybe-sync-manifest (buffer)
  "Asynchronously populate `manifest.json' for `*ETAF Packages*' BUFFER if stale.
Never blocks UI open; silently repaints BUFFER in place preserving point once
metadata arrives."
  (when (etaf-install--manifest-needs-sync-p)
    (etaf-install--sync-manifest-async
     (etaf-install--archive-base)
     (lambda (parsed)
       (when (and (hash-table-p parsed) (buffer-live-p buffer))
         (with-current-buffer buffer
           (when (derived-mode-p 'etaf-install--manage-mode)
             (etaf-install--manage-invalidate)
             (etaf-install--manage-apply-layout)
             (tabulated-list-print t)
             (force-mode-line-update))))))))

(defun etaf-install-manage ()
  "Show and manage installed and available ETAF targets.
The buffer is the whole interface: a native tabulated list of every target with
its status, versions, update time, runtime, manual System CLI tools and Lisp
dependencies, plus the archive's community packages.  Column widths adapt to
visible content and window width, keeping full details available on hover
tooltips.  The echo area shows the key hints.
`i' installs, `n' installs native modules, `u' updates, `U' updates all, `d'
removes, RET opens, `?' reports capabilities, `g' refreshes the archives, `l'
shows the standard package menu and `q' quits.  Removal deletes package files
only; application data, logins and caches stay."
  (interactive)
  (unless package--initialized (package-initialize))
  (etaf-install--archive)
  (etaf-install--register-installed-archives)
  (let ((buffer (get-buffer-create "*ETAF Packages*")))
    ;; Display the manager without destroying the user's other windows, then
    ;; measure the real displayed window width for the responsive table layout.
    (pop-to-buffer-same-window buffer)
    (with-current-buffer buffer
      (etaf-install--manage-mode)
      (etaf-install--manage-invalidate)
      (etaf-install--manage-apply-layout)
      (tabulated-list-print t)
      (unless (tabulated-list-get-id)
        (goto-char (point-min))))
    (unless noninteractive
      (etaf-install--manage-maybe-sync-manifest buffer))
    (etaf-install--manage-show-current)
    buffer))

(provide 'etaf-install-manage)
;;; etaf-install-manage.el ends here
