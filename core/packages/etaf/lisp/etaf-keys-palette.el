;;; etaf-keys-palette.el --- Keymap introspection, command palette and mnemonic action menu -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Single-source introspection and discovery over static native ETAF keymaps:
;;   - `etaf-keys-effective-bindings' : reflects the live composed keymap stack
;;                                      and `etaf--keymap-doc-table' metadata.
;;   - `etaf-keys-check-conflict'     : conflict check for extension bindings.
;;   - `etaf-palette'                 : `:' fuzzy command palette showing live
;;                                      keybindings, pane jumps and providers.
;;   - `etaf-action-menu'             : compact single-key mnemonic action menu
;;                                      replacing digit-only `1..9' strips.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-view)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-pane)

(declare-function etaf-quick-jump "etaf-jump" (&optional pane-only runtime))
(declare-function etaf-caret-toggle "etaf-jump" (&optional runtime))

(defun etaf--palette-event (key)
  "Return the event vector of KEY, a `kbd' string or a key vector."
  (vconcat (if (stringp key) (kbd key) key)))

(defun etaf--palette-pointer-event-p (events)
  "Return non-nil when event vector EVENTS starts with a pointer/wheel event."
  (and (> (length events) 0)
       (symbolp (aref events 0))
       (string-match-p "mouse\\|wheel\\|drag" (symbol-name (aref events 0)))
       t))

(defun etaf--palette-prefix-p (prefix sequence)
  "Return non-nil when PREFIX is a proper prefix of SEQUENCE."
  (and (< (length prefix) (length sequence))
       (equal prefix (substring sequence 0 (length prefix)))))

(defun etaf--palette-overlap-p (a b)
  "Return non-nil when key vectors A and B are equal or prefix-conflict."
  (or (equal a b)
      (etaf--palette-prefix-p a b)
      (etaf--palette-prefix-p b a)))

;;;; Live keymap reflection

(defun etaf--keys-docstring-label (command)
  "Return a concise human-readable label from COMMAND's docstring or name."
  (cond
   ((symbolp command)
    (let* ((doc (and (fboundp command)
                     (condition-case err
                         (documentation command t)
                       (error (etaf--warn-error 'keys-doc err)))))
           (first-line (and (stringp doc)
                            (string-trim (car (split-string doc "\n"))))))
      (if (and first-line (not (string-empty-p first-line)))
          first-line
        (symbol-name command))))
   (t nil)))

(defun etaf--keys-canonical-event (ev)
  "Normalize ESC-prefixed Meta key vector EV to match `(etaf--palette-event DESC)'."
  (if (not (and (vectorp ev) (> (length ev) 0)))
      ev
    (condition-case err
        (let* ((desc (key-description ev))
               (canon (and (stringp desc) (etaf--palette-event desc))))
          (if (and (vectorp canon) (equal (key-description canon) desc))
              canon
            ev))
      (error (etaf--warn-error 'keys-canonical-event err) ev))))

(defun etaf--keys-walk-keymap (map)
  "Return flat list of `(EVENTS . COMMAND)' bound directly in sparse MAP."
  (let ((seen (make-hash-table :test #'equal))
        acc)
    (cl-labels
        ((walk (m prefix visited)
           (when (and (keymapp m) (not (memq m visited)))
             (map-keymap
              (lambda (event binding)
                (unless (or (eq event t)
                            (and (symbolp event)
                                 (string-match-p "mouse\\|wheel\\|drag\\|menu\\|remap"
                                                 (symbol-name event))))
                  (let* ((unwrapped
                          (cond
                           ((eq (car-safe binding) 'menu-item) (nth 2 binding))
                           ((stringp (car-safe binding)) (cdr binding))
                           (t binding)))
                         (ev (vconcat prefix (vector event))))
                    (cond
                     ((keymapp unwrapped)
                      (walk unwrapped ev (cons m visited)))
                     ((and (or (commandp unwrapped) (functionp unwrapped))
                           (not (memq unwrapped '(ignore undefined self-insert-command))))
                      (let ((cev (etaf--keys-canonical-event ev)))
                        (unless (gethash cev seen)
                          (puthash cev t seen)
                          (push (cons cev unwrapped) acc))))))))
              m))))
      (walk map [] nil))
    (nreverse acc)))

(defun etaf--keys-framework-entries (boundary-p)
  "Return structured base navigation entries for `etaf-help' and introspection."
  (let ((rows
         (append
          (list (cons "Tab / S-Tab"
                      (if boundary-p "下一项 / 上一项" "切换区域 / 焦点项"))
                '("← ↑ ↓ →" . "移动焦点或滚动"))
          (when etaf-key-control-directions
            '(("C-n/p/b/f" . "方向移动（未占用时）")))
          (when (eq etaf-direction-scheme 'vim)
            '(("h j k l" . "Vim 方向移动")))
          (when (and (boundp 'etaf-key-quick-jump)
                     (stringp etaf-key-quick-jump)
                     (not (string-empty-p etaf-key-quick-jump)))
            (list (cons etaf-key-quick-jump "快速跳转标签")))
          (when (and (boundp 'etaf-key-caret-toggle)
                     (stringp etaf-key-caret-toggle)
                     (not (string-empty-p etaf-key-caret-toggle)))
            (list (cons etaf-key-caret-toggle "正文光标与选区模式")))
          '(("RET" . "激活当前项")
            ("Esc / C-g" . "关闭弹窗 / 取消"))
          (when (and (boundp 'etaf-key-help-open)
                     (stringp etaf-key-help-open)
                     (not (string-empty-p etaf-key-help-open)))
            (list (cons etaf-key-help-open "查看快捷键")))
          (unless boundary-p
            (list (cons (if (and (stringp etaf-key-palette-open)
                                 (not (string-empty-p etaf-key-palette-open)))
                            etaf-key-palette-open
                          "M-x etaf-palette")
                        "命令面板"))))))
    (mapcar (lambda (pair)
              (list :key (car pair)
                    :label (cdr pair)
                    :source "ETAF"
                    :kind 'framework))
            rows)))

(defun etaf--keys-reflect-record (runtime rec seen-events)
  "Reflect scope map record REC in RUNTIME, updating SEEN-EVENTS box `(LIST)'."
  (let* ((map (plist-get rec :map))
         (sym (plist-get rec :sym))
         (source (plist-get rec :source))
         (kind (plist-get rec :kind))
         (meta (etaf-keys-keymap-metadata map sym))
         (doc-entries (plist-get meta :entries))
         (live-pairs (etaf--keys-walk-keymap map))
         (cmd-labels (make-hash-table :test #'equal))
         (used-live (make-hash-table :test #'equal))
         (seen-descs (make-hash-table :test #'equal))
         out)
    (dolist (de doc-entries)
      (when-let* ((lbl (plist-get de :label)))
        (when-let* ((c (plist-get de :command)))
          (puthash c lbl cmd-labels))
        (when-let* ((bc (plist-get de :bound-command)))
          (puthash bc lbl cmd-labels))))
    ;; 1. Preserve declared authoring order from `etaf-define-keymap' / `:keys'.
    (dolist (de doc-entries)
      (let* ((raw-key (plist-get de :raw-key))
             (fn (plist-get de :command))
             (base-key (if (keywordp raw-key)
                           (cdr (assq raw-key etaf-key-standard-actions))
                         raw-key))
             (base-ev (and (or (stringp base-key) (vectorp base-key))
                           (etaf--keys-canonical-event
                            (etaf--palette-event base-key))))
             (eff-key (if (plist-member de :eff-key)
                          (plist-get de :eff-key)
                        (etaf-keys-resolve-binding-key runtime (list raw-key fn))))
             (ev (and eff-key
                      (etaf--keys-canonical-event (etaf--palette-event eff-key))))
             (live-hit (and ev (assoc ev live-pairs)))
             (remapped-p (and ev base-ev (not (equal ev base-ev))
                              (assoc base-ev live-pairs)))
             (active-p (or live-hit remapped-p))
             (actual-cmd (if live-hit (cdr live-hit) fn))
             (legacy-p (plist-get de :legacy-p))
             (declared-p (or (null live-hit)
                             (eq actual-cmd fn)
                             (eq actual-cmd (plist-get de :bound-command))))
             (label (if declared-p
                        (or (plist-get de :label)
                            (unless legacy-p
                              (etaf--keys-docstring-label actual-cmd)))
                      (or (gethash actual-cmd cmd-labels)
                          (etaf--keys-docstring-label actual-cmd)))))
        (when live-hit (puthash ev t used-live))
        (when (and base-ev (or (null eff-key) remapped-p))
          (puthash base-ev t used-live))
        (when (and ev active-p (not (etaf--palette-pointer-event-p ev)))
          (let ((kdesc (key-description ev)))
            (if (or (gethash kdesc seen-descs)
                    (cl-some (lambda (prev) (etaf--palette-overlap-p prev ev))
                             (car seen-events)))
                (when (and label (not (gethash kdesc seen-descs)))
                  (puthash kdesc t seen-descs)
                  (push (list :key kdesc
                              :events ev
                              :command actual-cmd
                              :label label
                              :source source
                              :kind kind
                              :shadowed-by "inner scope")
                        out))
              (puthash kdesc t seen-descs)
              (push ev (car seen-events))
              (when label
                (push (list :key kdesc
                            :events ev
                            :command actual-cmd
                            :label label
                            :source source
                            :kind kind)
                      out)))))))
     ;; 2. Include user bindings added directly via `(keymap-set MAP ...)'.
     (dolist (pair live-pairs)
       (let* ((ev (car pair))
              (cmd (cdr pair))
              (kdesc (key-description ev)))
         (unless (or (gethash ev used-live)
                     (gethash kdesc seen-descs)
                     (etaf--palette-pointer-event-p ev)
                     (cl-some (lambda (prev) (etaf--palette-overlap-p prev ev))
                              (car seen-events)))
           (puthash kdesc t seen-descs)
           (push ev (car seen-events))
           (when-let* ((label (or (gethash cmd cmd-labels)
                                  (etaf--keys-docstring-label cmd))))
             (push (list :key kdesc
                         :events ev
                         :command cmd
                         :label label
                         :source source
                         :kind kind)
                   out)))))
    (nreverse out)))

;;;###autoload
(defun etaf-keys-effective-bindings (&optional runtime)
  "Return the effective keyboard bindings for mounted RUNTIME as plists.
Reflects live native `keymap' scopes, user `keymap-set' bindings, extension
key layers and base navigation commands."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let* ((scope-info (etaf-keys-scope-info runtime))
         (boundary-p (plist-get scope-info :boundary-p))
         (seen-box (list nil))
         (app-entries nil)
         (ext-entries nil))
    (dolist (rec (plist-get scope-info :records))
      (setq app-entries
            (nconc app-entries (etaf--keys-reflect-record runtime rec seen-box))))
    (unless boundary-p
      (dolist (pair (etaf-runtime-key-layers runtime))
        (let* ((lkey (car pair))
               (layer (cdr pair))
               (source (or (plist-get layer :label) (symbol-name lkey))))
          (dolist (item (plist-get layer :entries))
            (let ((ev (nth 0 item))
                  (cmd (nth 1 item))
                  (lbl (nth 2 item)))
              (unless (cl-some (lambda (prev) (etaf--palette-overlap-p prev ev))
                               (car seen-box))
                (push ev (car seen-box))
                (when-let* ((shown (or lbl (etaf--keys-docstring-label cmd))))
                  (push (list :key (key-description ev)
                              :events ev
                              :command cmd
                              :label shown
                              :source source
                              :kind 'extension)
                        ext-entries))))))))
    (append app-entries
            (nreverse ext-entries)
            (etaf--keys-framework-entries boundary-p))))

;;;###autoload
(defun etaf-keys-check-conflict (key &optional runtime)
  "Check whether KEY conflicts with reserved interrupts or RUNTIME's active maps."
  (let* ((ev (etaf--palette-event key))
         (kdesc (key-description ev))
         (reserved (etaf-keys-reserved-events))
         (first-ev (and (> (length ev) 0) (vector (aref ev 0)))))
    (cond
     ((or (= (length ev) 0)
          (member ev reserved)
          (member first-ev reserved))
      (list :kind 'framework-reserved
            :key kdesc
            :owner 'etaf
            :reason (format "Reserved interrupt key %s" kdesc)))
     ((and runtime (etaf-runtime-mounted-p runtime))
      (cl-loop for entry in (etaf-keys-effective-bindings runtime)
               for eev = (plist-get entry :events)
               when (and eev
                         (not (plist-get entry :shadowed-by))
                         (memq (plist-get entry :kind) '(application pane))
                         (etaf--palette-overlap-p ev eev))
               return (list :kind 'app-key
                            :key kdesc
                            :owner (plist-get entry :source)
                            :reason (format "Conflicts with %s shortcut %s (%s)"
                                            (plist-get entry :source)
                                            (plist-get entry :key)
                                            (or (plist-get entry :label) "bound"))))))))

;;;; Command palette (`:')

(defun etaf--keys-control-label (runtime ref node)
  "Return readable palette label of control NODE registered as REF in RUNTIME."
  (let* ((props (and ref (etaf-runtime-host-props-for runtime ref)))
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

(defun etaf--keys-palette-candidates (runtime)
  "Collect `(LABEL ANNOTATION FUNCTION)' palette entries for RUNTIME."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (scope-info (etaf-keys-scope-info runtime))
         (chain (plist-get scope-info :chain))
         (boundary-p (plist-get scope-info :boundary-p))
         (seen-cmds (make-hash-table :test #'equal))
         candidates)
    ;; 1. Active commands reflected from the keymap stack (plus unbound doc entries).
    (dolist (entry (etaf-keys-effective-bindings runtime))
      (when (and (not (plist-get entry :shadowed-by))
                 (memq (plist-get entry :kind) '(application pane)))
        (let ((cmd (plist-get entry :command))
              (lbl (plist-get entry :label))
              (kstr (plist-get entry :key)))
          (when (and cmd lbl (not (gethash cmd seen-cmds)))
            (puthash cmd t seen-cmds)
            (push (list lbl kstr
                        (let ((fn cmd))
                          (lambda () (etaf-keys-run runtime (car chain) fn))))
                  candidates)))))
    (dolist (rec (plist-get scope-info :records))
      (let* ((meta (etaf-keys-keymap-metadata (plist-get rec :map)
                                              (plist-get rec :sym)))
             (ref (plist-get rec :ref)))
        (dolist (de (plist-get meta :entries))
          (let ((fn (plist-get de :command))
                (lbl (or (plist-get de :label)
                         (etaf--keys-docstring-label (plist-get de :command)))))
            (when (and fn lbl (not (gethash fn seen-cmds)))
              (puthash fn t seen-cmds)
              (push (list lbl "unbound"
                          (let ((c fn) (r ref))
                            (lambda () (etaf-keys-run runtime r c))))
                    candidates))))))
    ;; 2. Visible workspace panes.
    (dolist (pane (etaf--panes-in-scope runtime))
      (let ((pid (plist-get pane :id))
            (plabel (etaf--pane-label pane)))
        (push (list (format "Focus pane: %s" plabel)
                    "Tab"
                    (lambda () (etaf-pane-focus pid runtime)))
              candidates)))
    ;; 3. Built-in quick-jump hints & caret mode.
    (when (fboundp 'etaf-quick-jump)
      (push (list "Quick-jump hints"
                  (or (and (boundp 'etaf-key-quick-jump) etaf-key-quick-jump)
                      "M-x etaf-quick-jump")
                  (lambda () (etaf-quick-jump nil runtime)))
            candidates))
    (when (fboundp 'etaf-caret-toggle)
      (push (list "Caret text-selection mode"
                  (or (and (boundp 'etaf-key-caret-toggle) etaf-key-caret-toggle)
                      "M-x etaf-caret-toggle")
                  (lambda () (etaf-caret-toggle runtime)))
            candidates))
    ;; 4. Close current modal/layer when `:on-dismiss' is in scope.
    (when-let* ((dref (etaf-keys-dismiss-ref runtime chain)))
      (push (list "Close" "Esc / C-g"
                  (lambda () (etaf-dispatch-event runtime dref 'dismiss)))
            candidates))
    ;; 5. Focusable form controls in scope.
    (dolist (node (etaf-keys-scope-stops runtime))
      (let* ((ref (etaf-runtime-node-host-ref runtime node))
             (label (etaf--keys-control-label runtime ref node))
             (props (and ref (etaf-runtime-host-props-for runtime ref)))
             (role (plist-get props :role)))
        (when label
          (push (list label (if role (format "%s" role) "control")
                      (lambda ()
                        (ebox-focus node buffer)
                        (when (and (functionp (plist-get props :on-press))
                                   (not (plist-get props :disabled)))
                          (etaf-dispatch-event runtime ref 'press))))
                candidates))))
    ;; 6. Registered external providers (e.g. `etaf-ext').
    (unless boundary-p
      (dolist (provider etaf-palette-providers)
        (when (functionp provider)
          (dolist (extra (condition-case err
                             (funcall provider runtime)
                           (error (etaf--warn-error 'palette-provider err))))
            (when (and (proper-list-p extra) (= (length extra) 3))
              (push extra candidates))))))
    (nreverse candidates)))

;;;###autoload
(defun etaf-palette (&optional runtime)
  "Choose and run a command, pane jump, extension action or control by name."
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

;;;; Mnemonic transient action menu (`etaf-action-menu')

(defun etaf--action-menu-normalize (actions)
  "Normalize ACTIONS into plists `(:key STR :label STR :command FN :danger BOOL)'.
Accepts either `(KEY LABEL COMMAND [:danger BOOL])' mnemonic entries or legacy
`(LABEL COMMAND [:key KEY :danger BOOL])' `:item-actions' specs."
  (let ((idx 0)
        (used nil)
        out)
    (dolist (spec actions (nreverse out))
      (when (and (proper-list-p spec) (>= (length spec) 2))
        (cl-incf idx)
        (let* ((mnemonic-form-p (and (>= (length spec) 3)
                                     (stringp (nth 0 spec))
                                     (stringp (nth 1 spec))
                                     (functionp (nth 2 spec))))
               (raw-key (if mnemonic-form-p
                            (nth 0 spec)
                          (or (plist-get (nthcdr 2 spec) :key)
                              (number-to-string idx))))
               (label (if mnemonic-form-p (nth 1 spec) (nth 0 spec)))
               (cmd (if mnemonic-form-p (nth 2 spec) (nth 1 spec)))
               (rest (if mnemonic-form-p (nthcdr 3 spec) (nthcdr 2 spec)))
               (danger (and (plist-get rest :danger) t)))
          (when (and (stringp raw-key) (not (string-empty-p raw-key))
                     (stringp label) (functionp cmd)
                     (not (member raw-key used)))
            (push raw-key used)
            (push (list :key raw-key :label label :command cmd :danger danger)
                  out)))))))

(defun etaf--action-menu-view (runtime title items)
  "Render a compact bottom mnemonic action bar for ITEMS on RUNTIME."
  (let* ((fg (or (etaf-theme-value :ui-panel-fg)
                 (face-foreground 'default nil t) "#0F172A"))
         (bg (or (etaf-theme-value :ui-panel-bg)
                 (face-background 'default nil t) "#FFFFFF"))
         (muted (or (etaf-theme-value :ui-muted-fg) "#64748B"))
         (accent (or (etaf-theme-value :ui-accent) "#2563EB"))
         (danger (or (etaf-theme-value :ui-danger-fg) "#DC2626"))
         (border (or (etaf-theme-value :ui-panel-border) muted)))
    (etaf-view
      (flex :ref 'etaf-action-menu-bar
            :position 'absolute :layer 'root :z-index 1050
            :placement 'bottom :width 'stretch :height '(lh 2)
            :flex-direction 'row :align-items 'center
            :justify-content 'space-between
            :padding '((lh 0) (ch 2))
            :background-color bg :color fg
            :border-top (list '(px 1) 'solid border)
        (flex :flex-direction 'row :align-items 'center :column-gap '(ch 2)
          (text :font-weight 'bold :color fg
                (expr (or title "Actions")))
          (expr
           (mapcar
            (lambda (it)
              (let ((k (plist-get it :key))
                    (lbl (plist-get it :label))
                    (fn (plist-get it :command))
                    (dng (plist-get it :danger)))
                (etaf-view
                  (box :on-press (lambda ()
                                   (etaf-action-menu-close runtime)
                                   (etaf-keys-run runtime nil fn))
                    (text :color (if dng danger accent) :font-weight 'bold
                          (expr (format "[%s]" k)))
                    (text :color (if dng danger fg)
                          (expr (concat " " lbl)))))))
            items)))
        (box :on-press (lambda () (etaf-action-menu-close runtime))
          (text :color muted "[Esc] Cancel"))))))

;;;###autoload
(defun etaf-action-menu-close (&optional runtime)
  "Close any active `etaf-action-menu' on RUNTIME."
  (interactive)
  (setq runtime (or runtime (etaf-current-runtime)
                    (etaf-runtime-for-buffer (current-buffer))))
  (when (and runtime (etaf-runtime-ext-get runtime 'action-menu-state))
    (let* ((st (etaf-runtime-ext-get runtime 'action-menu-state))
           (saved-focus (plist-get st :focus))
           (saved-point (plist-get st :point)))
      (etaf-runtime-ext-rem runtime 'action-menu-state)
      (cl-incf (etaf-runtime-key-ext-rev runtime))
      (when-let* ((exit-fn (plist-get st :exit-fn)))
        (when (functionp exit-fn)
          (funcall exit-fn)))
      (when (etaf-runtime-mounted-p runtime)
        (etaf-runtime-clear-overlay runtime 'etaf-action-menu)
        (let ((buf (etaf-runtime-buffer runtime)))
          (when (buffer-live-p buf)
            (when-let* ((node (and saved-focus
                                   (etaf-runtime-host-node runtime saved-focus))))
              (ebox-focus node buf))
            (when (integerp saved-point)
              (with-current-buffer buf
                (goto-char (min (max saved-point (point-min)) (point-max)))))))
        (etaf-keys-sync runtime t))
      t)))

(defun etaf--action-menu-pointer-event (runtime ev click-p)
  "Handle pointer event EV on RUNTIME's action menu without premature close."
  (when (etaf-runtime-mounted-p runtime)
    (let* ((buf (etaf-runtime-buffer runtime))
           (posn (and (consp ev) (event-start ev)))
           (win (and (consp posn) (posn-window posn)))
           (pt (and (consp posn) (posn-point posn)))
           (node (and (window-live-p win) (eq (window-buffer win) buf)
                      (integerp pt) (ebox-node-at pt buf)))
           (ref (and node (etaf-runtime-node-host-ref runtime node)))
           (inside (and ref (or (eq ref 'etaf-action-menu-bar)
                                (memq 'etaf-action-menu-bar
                                      (etaf-runtime-host-ancestor-refs
                                       runtime ref))))))
      (cond
       ((not inside) (etaf-action-menu-close runtime))
       (click-p
        (when-let* ((target (etaf--activation-target runtime ref)))
          (etaf-dispatch-event runtime target 'press)))))))

;;;###autoload
(defun etaf-action-menu (title actions &optional runtime target-ref)
  "Open a compact single-key mnemonic action menu with TITLE and ACTIONS.
Each entry in ACTIONS is `(KEY LABEL COMMAND [:danger BOOL])'.  Pressing KEY
runs COMMAND and closes the bar; `Escape' and `C-g' cancel cleanly."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-action-menu-close runtime)
  (let ((items (etaf--action-menu-normalize
                (if (functionp actions) (funcall actions) actions))))
    (when items
      (let* ((buf (etaf-runtime-buffer runtime))
             (saved-focus (or (etaf-focused-host-ref runtime) target-ref))
             (saved-point (and (buffer-live-p buf)
                               (with-current-buffer buf (point))))
             (bindings
              (list
               (list [down-mouse-1]
                     (lambda (ev)
                       (interactive "e")
                       (etaf--action-menu-pointer-event runtime ev nil)))
               (list [mouse-1]
                     (lambda (ev)
                       (interactive "e")
                       (etaf--action-menu-pointer-event runtime ev t))))))
        (dolist (it items)
          (let ((k (plist-get it :key))
                (fn (plist-get it :command)))
            (push (list k (lambda ()
                            (interactive)
                            (etaf-action-menu-close runtime)
                            (etaf-keys-run runtime target-ref fn)))
                  bindings)))
        (etaf-runtime-set-overlay
         runtime 'etaf-action-menu
         (lambda () (etaf--action-menu-view runtime title items)))
        (let ((exit-fn
               (unless noninteractive
                 (etaf-transient-begin
                  (nreverse bindings)
                  :keep-pred (lambda ()
                               (and (etaf-runtime-mounted-p runtime)
                                    (etaf-runtime-ext-get runtime 'action-menu-state)
                                    t))
                  :on-exit (lambda ()
                             (when (etaf-runtime-ext-get runtime 'action-menu-state)
                               (etaf-action-menu-close runtime)))))))
          (etaf-runtime-ext-put
           runtime 'action-menu-state
           (list :target target-ref :items items :exit-fn exit-fn
                 :focus saved-focus :point saved-point))
          (cl-incf (etaf-runtime-key-ext-rev runtime))
          (etaf-keys-sync runtime t))
        items))))

;;;; Thin compatibility aliases for un-migrated `:item-actions' callers

;;;###autoload
(defun etaf-item-actions-open (host-ref &optional runtime)
  "Open `:item-actions' declared on HOST-REF via `etaf-action-menu'."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when-let* ((props (etaf-runtime-host-props-for runtime host-ref))
              (raw (and (not (plist-get props :disabled))
                        (plist-get props :item-actions))))
    (etaf-action-menu "Actions" raw runtime host-ref)))

;;;###autoload
(defun etaf-item-actions-open-current (&optional runtime)
  "Open `:item-actions' on the nearest focused Host declaring them."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when-let* ((ref (cl-find-if
                    (lambda (r)
                      (let ((p (etaf-runtime-host-props-for runtime r)))
                        (and (not (plist-get p :disabled))
                             (plist-get p :item-actions))))
                    (etaf-keys-chain runtime))))
    (etaf-item-actions-open ref runtime)))

;;;###autoload
(defun etaf-item-actions-close (&optional runtime restore-focus)
  "Close any active item action menu on RUNTIME.
Optional RESTORE-FOCUS is accepted for caller compatibility."
  (ignore restore-focus)
  (etaf-action-menu-close (etaf-runtime-require-mounted runtime)))

;;;###autoload
(defun etaf-item-actions-active-target (&optional runtime)
  "Return the target Host ref of an active action menu on RUNTIME, or nil."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (plist-get (etaf-runtime-ext-get runtime 'action-menu-state) :target))

;;;###autoload
(defun etaf-item-actions-trigger (key-or-digit &optional runtime)
  "Trigger entry KEY-OR-DIGIT in RUNTIME's active action menu."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when-let* ((st (etaf-runtime-ext-get runtime 'action-menu-state))
              (items (plist-get st :items))
              (kstr (if (integerp key-or-digit)
                        (number-to-string key-or-digit)
                      (format "%s" key-or-digit)))
              (hit (or (cl-find kstr items
                                :key (lambda (it) (plist-get it :key))
                                :test #'equal)
                       (and (integerp key-or-digit)
                            (> key-or-digit 0)
                            (nth (1- key-or-digit) items)))))
    (let ((ref (plist-get st :target))
          (fn (plist-get hit :command)))
      (etaf-action-menu-close runtime)
      (etaf-keys-run runtime ref fn)
      t)))

(defun etaf--action-menu-dismiss (runtime &optional query-only)
  "Query or dismiss active action menu on RUNTIME.
When QUERY-ONLY is non-nil, only report whether a menu is open."
  (when (etaf-runtime-ext-get runtime 'action-menu-state)
    (if query-only
        t
      (etaf-action-menu-close runtime)
      t)))

(defun etaf--action-menu-unmount (runtime)
  "Clean up active action menu when RUNTIME unmounts."
  (when (etaf-runtime-ext-get runtime 'action-menu-state)
    (etaf-action-menu-close runtime)))

(add-hook 'etaf-keys-dismiss-functions #'etaf--action-menu-dismiss)
(add-hook 'etaf-runtime-unmount-functions #'etaf--action-menu-unmount)

(provide 'etaf-keys-palette)
;;; etaf-keys-palette.el ends here
