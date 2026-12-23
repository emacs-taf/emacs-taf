;;; -*- lexical-binding: t; -*-
;;; etaf-help.el --- Single-source keymap help snapshot and modal presentation

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reflects the active static native `keymap' stack of a mounted Runtime into a
;; defensive read-only help snapshot (`etaf-help-data') and presents it in-buffer
;; without opening extra Emacs windows or buffers.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-view)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-inspect)
(require 'etaf-pane)
(require 'etaf-keys-palette)

(defun etaf--help-set-option (symbol value)
  "Set custom option SYMBOL to VALUE and refresh ETAF base keymaps."
  (set-default symbol value)
  (when (fboundp 'etaf-keys-rebuild-base-maps)
    (etaf-keys-rebuild-base-maps)))

(defcustom etaf-key-help-open "?"
  "Fallback key sequence opening `etaf-help' in `etaf-base-map', or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--help-set-option
  :group 'etaf-keys)

(defvar-local etaf--help-state nil
  "Open help's input scope and return location, or nil.")
(put 'etaf--help-state 'permanent-local t)

(defvar etaf-help-view-function nil
  "Function of DATA and CLOSE returning the keyboard help View, or nil.
`etaf-shell-key-help' installs its searchable catalog renderer when loaded.")

(defun etaf--help-copy (value)
  "Detach all mutable containers and property-free strings in snapshot VALUE."
  (cond ((stringp value) (substring-no-properties value))
        ((consp value) (cons (etaf--help-copy (car value))
                             (etaf--help-copy (cdr value))))
        ((vectorp value) (vconcat (mapcar #'etaf--help-copy value)))
        (t value)))

(defun etaf--help-command-label (command)
  "Return a readable description of COMMAND without invoking it."
  (or (etaf--keys-docstring-label command) "Action"))

(defun etaf--help-map-entries (runtime seen &optional seen-keys)
  "Return effective `current-local-map' entries outside RUNTIME's keymap stack."
  (let ((reserved (etaf-keys-reserved-events))
        entries)
    (cl-labels
        ((walk (map prefix parents)
           (unless (memq map parents)
             (map-keymap
              (lambda (event binding)
                (unless (or (eq event t)
                            (and (symbolp event)
                                 (string-match-p "mouse\\|wheel\\|drag\\|menu\\|remap"
                                                 (symbol-name event))))
                  (let* ((label (cond ((eq (car-safe binding) 'menu-item) (nth 1 binding))
                                      ((stringp (car-safe binding)) (car binding))))
                         (binding (cond ((eq (car-safe binding) 'menu-item) (nth 2 binding))
                                        ((stringp (car-safe binding)) (cdr binding))
                                        (t binding)))
                         (keys (vconcat prefix (vector event)))
                         (kdesc (key-description keys)))
                    (cond
                     ((keymapp binding) (walk binding keys (cons map parents)))
                     ((and (commandp binding)
                           (not (member keys seen))
                           (not (member kdesc seen-keys))
                           (not (member keys reserved))
                           (eq binding (key-binding keys t))
                           (not (memq binding '(ignore undefined self-insert-command))))
                      (push keys seen)
                      (push kdesc seen-keys)
                      (push (list :key kdesc
                                  :events keys
                                  :label (if (and (stringp label)
                                                  (not (string-empty-p label)))
                                             label
                                           (etaf--help-command-label binding))
                                  :source (format "%s" major-mode))
                            entries))))))
              map))))
      (let ((local (current-local-map)))
        (when (and (keymapp local)
                   (not (memq local (list ebox-buffer-mode-map
                                          (etaf-runtime-active-keymap runtime)))))
          (walk local [] nil))))
    (nreverse entries)))

;;;###autoload
(defun etaf-help-data (&optional runtime)
  "Return a read-only keyboard snapshot reflected from RUNTIME's live keymaps."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (if etaf--help-state
        (etaf--help-copy (plist-get etaf--help-state :data))
      (let* ((scope-info (etaf-keys-scope-info runtime))
             (chain (plist-get scope-info :chain))
             (boundary-p (plist-get scope-info :boundary-p))
             (panes (etaf--panes-in-scope runtime))
             (current-pane (etaf--pane-current runtime panes))
             (title (or (plist-get scope-info :title)
                        (string-trim (buffer-name) "[ *]+" "[ *]+")))
             (scope (if current-pane (etaf--pane-label current-pane) title))
             (effective (etaf-keys-effective-bindings runtime))
             groups seen seen-keys notes controls)
        (dolist (entry effective)
          (unless (plist-get entry :shadowed-by)
            (let* ((kind (plist-get entry :kind))
                   (events (plist-get entry :events))
                   (kstr (plist-get entry :key))
                   (source (or (plist-get entry :source) title))
                   (label (plist-get entry :label))
                   (group-title (pcase kind
                                  ('pane "当前区域")
                                  ('extension "扩展操作")
                                  ('framework "通用导航")
                                  (_ "应用操作")))
                   (norm-kind (if (eq kind 'pane) 'application kind))
                   (group-source (if (eq norm-kind 'extension)
                                     "Extensions"
                                   source))
                   (group (cl-find (cons norm-kind group-source) groups
                                   :key (lambda (g)
                                          (cons (plist-get g :kind)
                                                (plist-get g :source)))
                                   :test #'equal)))
              (when events (push events seen))
              (when (and kstr (not (eq norm-kind 'framework)))
                (push kstr seen-keys))
              (when (and label
                         (not (and group
                                   kstr
                                   (cl-find kstr (plist-get group :entries)
                                            :key (lambda (e) (plist-get e :key))
                                            :test #'equal))))
                (unless group
                  (setq group (list :title group-title
                                    :source group-source
                                    :kind norm-kind
                                    :entries nil))
                  (setq groups (append groups (list group))))
                (setf (plist-get group :entries)
                      (append (plist-get group :entries)
                              (list (list :key kstr
                                          :events events
                                          :label label
                                          :source source))))))))
        (unless boundary-p
          (when-let* ((local (etaf--help-map-entries runtime seen seen-keys)))
            (let ((group (cl-find (cons 'application title) groups
                                  :key (lambda (g)
                                         (cons (plist-get g :kind)
                                               (plist-get g :source)))
                                  :test #'equal)))
              (if group
                  (setf (plist-get group :entries)
                        (append (plist-get group :entries) local))
                (setq groups (cons (list :title "应用操作"
                                         :source title
                                         :kind 'application
                                         :entries local)
                                   groups))))))
        (dolist (ref chain)
          (when-let* ((help (plist-get (etaf-runtime-host-props-for runtime ref) :help)))
            (setq notes (append notes (if (stringp help) (list help) help)))))
        (dolist (node (etaf-keys-scope-stops runtime))
          (when-let* ((ref (etaf-runtime-node-host-ref runtime node))
                      (label (etaf--keys-control-label runtime ref node)))
            (push label controls)))
        (etaf--help-copy
         (list :title title
               :scope scope
               :groups groups
               :notes notes
               :controls (delete-dups (nreverse controls))))))))

;;;###autoload
(defun etaf-help (&optional runtime)
  "Open read-only key help inside mounted RUNTIME's existing buffer."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-next-tick (lambda () (etaf--help-open runtime)))
  (etaf-runtime-buffer runtime))

(defun etaf--help-open (runtime)
  "Prepare and publish help for mounted RUNTIME after the caller's batch."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (unless etaf--help-state
      (when-let* ((finish (etaf-runtime-input-finisher runtime)))
        (funcall finish runtime))
      (when-let* ((prepare
                   (cl-find-if
                    (lambda (ref)
                      (let ((props (etaf-runtime-host-props-for runtime ref)))
                        (and (functionp (plist-get props :on-help-open))
                             (not (plist-get props :disabled)))))
                    (etaf-keys-chain runtime))))
        (etaf-dispatch-event runtime prepare 'help-open))
      (let* ((data (etaf-help-data runtime))
             (origin (car (etaf-keys-chain runtime)))
             (renderer (or etaf-help-view-function #'etaf--help-default-view))
             (window (get-buffer-window (current-buffer) t))
             (state (list :data data :focus (etaf-focused-host-ref runtime)
                          :point (point) :window window
                          :start (and window (window-start window)))))
        (setq etaf--help-state state)
        (condition-case err
            (progn
              (when window
                (set-window-start window (point-min) t)
                (set-window-point window (point-min)))
              (etaf-runtime-set-overlay
               runtime 'etaf-surface
               (lambda ()
                 (funcall renderer data
                          (lambda () (etaf-help-close runtime))))
               origin)
              (etaf-keys-sync runtime t))
          ((error quit)
           (setq etaf--help-state nil)
           (etaf-keys-sync runtime t)
           (goto-char (min (point-max) (plist-get state :point)))
           (when (and (window-live-p window)
                      (eq (window-buffer window) (current-buffer)))
             (set-window-start window (min (point-max) (plist-get state :start)) t))
           (signal (car err) (cdr err))))))
    (current-buffer)))

;;;###autoload
(defun etaf-help-close (&optional runtime)
  "Close RUNTIME's key help, restoring surviving focus and window start."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (when etaf--help-state
      (when-let* ((finish (etaf-runtime-input-finisher runtime)))
        (funcall finish runtime))
      (let ((state etaf--help-state))
        (etaf-runtime-set-overlay runtime 'etaf-surface nil)
        (setq etaf--help-state nil)
        (etaf-keys-sync runtime t)
        (etaf-next-tick
         (lambda ()
           (when (etaf-runtime-mounted-p runtime)
             (with-current-buffer (etaf-runtime-buffer runtime)
               (unless etaf--help-state
                 (let ((focus (plist-get state :focus))
                       (window (plist-get state :window)))
                   (if (and focus (etaf-host-ref-position runtime focus))
                       (etaf-focus runtime focus)
                     (goto-char (min (point-max) (plist-get state :point))))
                   (when (and (window-live-p window)
                              (eq (window-buffer window) (current-buffer)))
                     (set-window-start
                      window (min (point-max) (plist-get state :start)) t))))))))
        t))))

(defun etaf--help-default-view (data close)
  "Build core-only modal fallback for read-only DATA and CLOSE."
  (let* ((runtime (etaf-current-runtime))
         (measured (or (etaf-runtime-window-viewport runtime)
                       (etaf-runtime-viewport runtime)))
         (metrics (ignore-errors (etaf-display-metrics runtime)))
         (cell (or (plist-get metrics :char-width) (frame-char-width)))
         (viewport (cons (or (car measured) (* 80 cell))
                         (or (cdr measured) 32)))
         (width (max 1 (min 88 (- (/ (car viewport) (max 1 cell)) 4))))
         (height (max 6 (min 28 (- (cdr viewport) 4))))
         (fg (or (etaf-theme-value :ui-panel-fg)
                 (face-foreground 'default nil t)))
         (bg (or (etaf-theme-value :ui-panel-bg)
                 (face-background 'default nil t)))
         (lines (list (format "%s / %s"
                              (plist-get data :title) (plist-get data :scope)))))
    (dolist (group (plist-get data :groups))
      (setq lines (append lines (list "" (concat (plist-get group :title) " · "
                                                 (plist-get group :source)))))
      (dolist (entry (plist-get group :entries))
        (setq lines (append lines (list (format "%s  %s"
                                                (plist-get entry :key)
                                                (plist-get entry :label)))))))
    (setq lines (append lines (plist-get data :notes) (plist-get data :controls)))
    (etaf-view
     (fragment
      (box :position 'absolute :layer 'root :left '(px 0) :top '(lh 0)
           :width '(% 100) :height '(% 100) :z-index 1001
           :backdrop-filter '(brightness 0.86) :role 'presentation :tab-index -1
           :on-press (lambda () (when (etaf-event-pointer-p) (funcall close))))
      (column :ref 'etaf-help-panel :position 'absolute :layer 'root :z-index 1001
              :left (list 'px (max 0 (/ (- (car viewport) (* width cell)) 2)))
              :top (list 'lh (max 0 (/ (- (cdr viewport) height) 2)))
              :width (list 'ch width) :height (list 'lh height)
              :role 'dialog :aria-label "Keyboard Help" :focus-scope 'modal
              :on-dismiss close :color fg :background-color bg
              :border (list '(px 1) 'solid fg) :padding '((lh 1) (ch 2))
        (text :font-weight 'bold "快捷键 · 只读")
        (column :ref 'etaf-help-content :tab-index 0
                :height (list 'lh (max 1 (- height 5))) :overflow 'scroll
                :on-direction (lambda (direction)
                                (when (memq direction '(up down))
                                  (etaf-scroll-by runtime 'etaf-help-content
                                                  (if (eq direction 'up) -1 1)))
                                'handled)
          (expr (mapcar (lambda (line) (etaf-view (text (expr line)))) lines)))
        (box :role 'button :tab-index 0 :aria-label "关闭帮助" :on-press close
          "Esc / C-g  关闭帮助"))))))

(defun etaf--help-bind-base (map _modal-p)
  "Bind `etaf-key-help-open' on base keymap MAP."
  (when (and (stringp etaf-key-help-open)
             (not (string-empty-p etaf-key-help-open)))
    (define-key map (vconcat (kbd etaf-key-help-open)) #'etaf-help)))

(defun etaf--help-active-p (runtime)
  "Return non-nil when key help is open on RUNTIME."
  (let ((buf (and runtime (etaf-runtime-buffer runtime))))
    (and (buffer-live-p buf)
         (buffer-local-value 'etaf--help-state buf)
         t)))

(defun etaf--help-modal-guard (runtime boundary-p)
  "Mask underlying app keys while help is open inside BOUNDARY-P."
  (let ((buf (and boundary-p runtime (etaf-runtime-buffer runtime))))
    (when (and (buffer-live-p buf)
               (buffer-local-value 'etaf--help-state buf))
      (let ((help-guard (make-sparse-keymap))
            (hdata (plist-get (buffer-local-value 'etaf--help-state buf) :data)))
        (dolist (group (plist-get hdata :groups))
          (dolist (entry (plist-get group :entries))
            (when-let* ((ev (plist-get entry :events)))
              (let ((hit (lookup-key help-guard ev t)))
                (unless (and hit (not (numberp hit)))
                  (define-key help-guard ev #'ignore))))))
        help-guard))))

(defun etaf--help-reserved-events ()
  "Reserve `etaf-key-help-open' against extension key layers."
  (when (and (stringp etaf-key-help-open)
             (not (string-empty-p etaf-key-help-open)))
    (let ((ev (vconcat (kbd etaf-key-help-open))))
      (when (> (length ev) 0)
        (list ev)))))

(defun etaf--help-unmount (runtime)
  "Clear buffer-local help state when RUNTIME unmounts."
  (let ((buf (and runtime (etaf-runtime-buffer runtime))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (kill-local-variable 'etaf--help-state)))))

(add-hook 'etaf-keys-base-binding-functions #'etaf--help-bind-base)
(setq etaf-keys-help-active-function #'etaf--help-active-p)
(add-hook 'etaf-keys-modal-guard-functions #'etaf--help-modal-guard)
(add-hook 'etaf-keys-reserved-event-functions #'etaf--help-reserved-events)
(setq etaf-inspect-help-data-function #'etaf-help-data)
(add-hook 'etaf-runtime-unmount-functions #'etaf--help-unmount)

(provide 'etaf-help)
;;; etaf-help.el ends here
