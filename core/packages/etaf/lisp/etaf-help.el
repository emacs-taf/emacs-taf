;;; -*- lexical-binding: t; -*-
;;; etaf-help.el --- In-buffer keyboard help and its presentation contract

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Snapshot the effective input scope before opening its modal help.  Core
;; owns the data and mounted lifetime; a catalog renderer can supply a View
;; without importing UI into ETAF or creating a second application Runtime.

;;; Code:
(require 'etaf-keys)

(defvar-local etaf--help-state nil
  "Open help's input scope and return location, or nil.")
(put 'etaf--help-state 'permanent-local t)

(defvar etaf-help-view-function nil
  "Function of DATA and CLOSE returning the keyboard help View, or nil.
DATA is the read-only snapshot documented by `etaf-help-data'.  CLOSE is a
zero-argument callback.  Return a root-layer modal View, not a buffer or
window.  The View inherits the opening Host's Context and is disposed with
its Runtime.  Nil uses the core fallback.  The optional etaf-ui package
installs its catalog renderer unless a custom renderer is already set.")

(defun etaf--help-copy (value)
  "Detach all mutable containers and property-free strings in snapshot VALUE."
  (cond ((stringp value) (substring-no-properties value))
        ((consp value) (cons (etaf--help-copy (car value))
                             (etaf--help-copy (cdr value))))
        ((vectorp value) (vconcat (mapcar #'etaf--help-copy value)))
        (t value)))

(defun etaf--help-command-label (command)
  "Return a readable description of COMMAND without invoking it."
  (let* ((raw (documentation command t))
         (doc (and (stringp raw) (string-trim raw))))
    (if (and doc (not (string-empty-p doc)))
        (car (split-string doc "\n"))
      (if (symbolp command) (symbol-name command) "未命名操作"))))

(defun etaf--help-map-entries (runtime seen)
  "Return effective `current-local-map' entries outside RUNTIME's compiled keys."
  (let ((reserved (etaf--keys-reserved-events))
        entries)
    (cl-labels
        ((walk
          (map prefix parents)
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
                        (keys (vconcat prefix (vector event))))
                   (cond
                    ((keymapp binding) (walk binding keys (cons map parents)))
                    ((and (commandp binding)
                          (not (member keys seen))
                          (not (member keys reserved))
                          (eq binding (key-binding keys t))
                          (not (memq binding '(ignore undefined self-insert-command))))
                     (push keys seen)
                     (push (list :key (key-description keys) :events keys
                                 :label (if (and (stringp label) (not (string-empty-p label)))
                                            label
                                          (etaf--help-command-label binding))
                                 :source (format "%s" major-mode))
                           entries))))))
             map))))
      (let ((local (current-local-map)))
        (when (and (keymapp local)
                   (not (memq local (list ebox-buffer-mode-map
                                          (etaf-runtime-keymap runtime)))))
          (walk local [] nil))))
    (nreverse entries)))

(defun etaf-help-data (&optional runtime)
  "Return a read-only keyboard snapshot for mounted RUNTIME.
Consumes the single compiled binding table produced by `etaf-keys' so help
always agrees with live key dispatch and `defcustom' configuration."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (if etaf--help-state
        (etaf--help-copy (plist-get etaf--help-state :data))
      (etaf--keys-sync runtime)
      (let* ((table (etaf-runtime-key-table runtime))
             (chain (plist-get table :chain))
             (boundary-p (plist-get table :boundary-p))
             (regions (etaf--regions-in-scope runtime))
             (current (etaf--regions-current runtime regions))
             (title (or (plist-get table :title)
                        (string-trim (buffer-name) "[ *]+" "[ *]+")))
             (scope (if current (etaf--regions-label current) title))
             (sel-prefix (and (stringp etaf-key-region-select)
                              (not (string-empty-p etaf-key-region-select))
                              etaf-key-region-select))
             groups seen notes controls)
        (dolist (entry (plist-get table :app-entries))
          (unless (plist-get entry :shadowed-by)
            (let* ((events (plist-get entry :events))
                   (source (or (plist-get entry :source) title))
                   (label (plist-get entry :label))
                   (conflict (plist-get entry :conflict-note))
                   (shown-label (if (and label conflict)
                                    (format "%s（%s）" label conflict)
                                  label))
                   (group (cl-find source groups
                                   :key (lambda (g) (plist-get g :source))
                                   :test #'equal)))
              (when events (push events seen))
              (when shown-label
                (unless group
                  (setq group (list :title (if (eq (plist-get entry :kind) 'application)
                                               "应用操作" "当前区域")
                                    :source source :kind 'application :entries nil))
                  (setq groups (append groups (list group))))
                (setf (plist-get group :entries)
                      (append (plist-get group :entries)
                              (list (list :key (plist-get entry :key)
                                          :events events
                                          :label shown-label
                                          :source source))))))))
        ;; Genuine buffer-local major mode bindings & extension layers stay
        ;; outside local/modal scope boundaries.
        (unless boundary-p
          (when-let* ((local (etaf--help-map-entries runtime seen)))
            (let ((group (cl-find title groups :key (lambda (g) (plist-get g :source))
                                  :test #'equal)))
              (if group
                  (setf (plist-get group :entries)
                        (append (plist-get group :entries) local))
                (setq groups (append groups
                                     (list (list :title "应用操作" :source title
                                                 :kind 'application :entries local)))))))
          (when-let* ((ext-entries (plist-get table :ext-entries)))
            (setq groups
                  (append groups
                          (list (list :title "扩展操作" :source "Extensions"
                                      :kind 'extension :entries ext-entries))))))
        (setq groups
              (append groups
                      (list (list :title "通用导航" :source "ETAF" :kind 'framework
                                  :entries (plist-get table :framework-entries)))))
        (when-let* ((l3-entries (plist-get table :layer3-entries)))
          (setq groups
                (cons (list :title "当前条目动作 (1~9)" :source scope :kind 'layer3
                            :entries
                            (mapcar (lambda (item)
                                      (list :key (plist-get item :key)
                                            :events (plist-get item :events)
                                            :label (plist-get item :label)
                                            :source scope))
                                    l3-entries))
                      groups)))
        (when (and regions (or sel-prefix
                               (plist-get table :region-direct-entries)))
          (let ((direct-list (plist-get table :region-direct-entries)))
            (setq groups
                  (append groups
                          (list
                           (list :title "区域入口" :source title :kind 'regions
                                 :entries
                                 (delq nil
                                       (mapcar
                                        (lambda (region)
                                          (when-let* ((ch (etaf--regions-key-char
                                                           (plist-get region :key))))
                                            (let* ((reg-id (plist-get region :id))
                                                   (d-entry (cl-find reg-id direct-list
                                                                     :key (lambda (e) (plist-get e :id))))
                                                   (shadowed (and d-entry (plist-get d-entry :shadowed-by)))
                                                   (note (and d-entry (plist-get d-entry :conflict-note)))
                                                   (direct-p (and etaf-key-region-direct
                                                                  (plist-get region :direct)
                                                                  (not shadowed)))
                                                   (key-str (cond
                                                             ((and direct-p sel-prefix)
                                                              (format "%c / %s %c" ch sel-prefix ch))
                                                             (direct-p (char-to-string ch))
                                                             (sel-prefix (format "%s %c" sel-prefix ch))))
                                                   (base-label (etaf--regions-label region)))
                                              (when key-str
                                                (append
                                                 (list :key key-str
                                                       :label (if note
                                                                  (format "%s（%s）" base-label note)
                                                                base-label)
                                                       :source title)
                                                 (when shadowed
                                                   (list :shadowed-by shadowed
                                                         :conflict-note note)))))))
                                        regions))))))))
        (when-let* ((num-entries (plist-get table :number-entries)))
          (setq groups
                (append groups
                        (list
                         (list :title "当前区 1~9 直达" :source scope :kind 'numbers
                               :entries
                               (mapcar (lambda (item)
                                         (list :key (plist-get item :key)
                                               :events (plist-get item :events)
                                               :label (plist-get item :label)
                                               :source scope))
                                       num-entries))))))
        (dolist (ref chain)
          (when-let* ((help (plist-get (etaf--keys-props runtime ref) :help)))
            (setq notes (append notes (if (stringp help) (list help) help)))))
        (dolist (node (etaf--keys-scope-stops runtime))
          (when-let* ((ref (etaf-runtime-node-host-ref runtime node))
                      (label (etaf--keys-control-label runtime ref node)))
            (push label controls)))
        (etaf--help-copy (list :title title :scope scope :groups groups :notes notes
                               :controls (delete-dups (nreverse controls))))))))

(defun etaf-help (&optional runtime)
  "Open read-only key help inside mounted RUNTIME's existing buffer.
The opening scope is captured before the modal takes focus.  Repeated calls
reuse it.  No frame, window, buffer or application Runtime is created.
`etaf-help-view-function' supplies the View; Escape closes it and restores
the effective opening focus and window position.  Before a new opening,
run the nearest enabled Host's :on-help-open callback in the current key
scope.  Its errors abort opening; closing never undoes its application
state changes.  Calls inside an event or batch wait until its pending work
is published before preparing help.  Return the app buffer."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-next-tick (lambda () (etaf--help-open runtime)))
  (etaf-runtime-buffer runtime))

(defun etaf--help-open (runtime)
  "Prepare and publish help for mounted RUNTIME after the caller's batch."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (unless etaf--help-state
      (when (fboundp 'etaf--keys-clear-cue-peek)
        (etaf--keys-clear-cue-peek runtime))
      (when-let* ((finish (etaf-runtime-input-finisher runtime)))
        (funcall finish runtime))
      (when-let* ((prepare
                   (cl-find-if
                    (lambda (ref)
                      (let ((props (etaf--keys-props runtime ref)))
                        (and (functionp (plist-get props :on-help-open))
                             (not (plist-get props :disabled)))))
                    (etaf--keys-chain runtime))))
        (etaf-dispatch-event runtime prepare 'help-open))
      (let* ((data (etaf-help-data runtime))
             (origin (car (etaf--keys-chain runtime)))
             (renderer (or etaf-help-view-function #'etaf--help-default-view))
             (window (get-buffer-window (current-buffer) t))
             (state (list :data data :focus (etaf-focused-host-ref runtime)
                          :point (point) :window window
                          :start (and window (window-start window)))))
        (setq etaf--help-state state)
        (condition-case err
            (progn
              ;; Root-layer geometry is relative to the canvas, not an
              ;; Emacs window's native scroll.  Present the modal from the
              ;; canvas top; its saved opener position is restored on close.
              (when window
                (set-window-start window (point-min) t)
                (set-window-point window (point-min)))
              (etaf--runtime-set-surface
               runtime
               (lambda ()
                 (funcall renderer data
                          (lambda () (etaf-help-close runtime))))
               origin)
              (etaf--keys-sync runtime t))
          ((error quit)
           (setq etaf--help-state nil)
           (etaf--keys-sync runtime t)
           (goto-char (min (point-max) (plist-get state :point)))
           (when (and (window-live-p window)
                      (eq (window-buffer window) (current-buffer)))
             (set-window-start window (min (point-max) (plist-get state :start)) t))
           (signal (car err) (cdr err))))))
    (current-buffer)))

(defun etaf-help-close (&optional runtime)
  "Close RUNTIME's key help, restoring its surviving focus and window start.
Return non-nil when help was open, otherwise nil.  Closing preserves input
and application state; native C-g is never repurposed as this command."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (when etaf--help-state
      (when-let* ((finish (etaf-runtime-input-finisher runtime)))
        (funcall finish runtime))
      (let ((state etaf--help-state))
        (etaf--runtime-set-surface runtime nil nil)
        (setq etaf--help-state nil)
        (etaf--keys-sync runtime t)
        ;; An Escape or pointer callback is still inside the outer event
        ;; batch.  Restore only after removing the modal has been published;
        ;; otherwise focus still meets the old modal and its flush resets the
        ;; window start we just restored.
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
  "Build the core-only modal fallback for read-only DATA and CLOSE.
The optional catalog replaces this renderer with its searchable key cards."
  (let* ((runtime (etaf-current-runtime))
         (measured (or (etaf-runtime-window-viewport runtime)
                       (etaf-runtime-viewport runtime)))
         ;; The dialog is drawn on the canvas, so its cell is the canvas's
         ;; face, not the frame's: a text scale or a canvas font leaves the
         ;; frame's character width apart from the cells the panel is painted
         ;; in, and the panel would then sit off the centre it measured.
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
         (lines (list (format "%s / %s" (plist-get data :title) (plist-get data :scope)))))
    (dolist (group (plist-get data :groups))
      (setq lines (append lines (list "" (concat (plist-get group :title) " · "
                                                  (plist-get group :source)))))
      (dolist (entry (plist-get group :entries))
        (setq lines (append lines (list (format "%s  %s" (plist-get entry :key)
                                                (plist-get entry :label)))))))
    (setq lines (append lines (plist-get data :notes) (plist-get data :controls)))
    (etaf-view
     (fragment
      (box :position 'absolute :layer 'root :left '(px 0) :top '(lh 0)
           :width '(% 100) :height '(% 100) :z-index 1001
           :backdrop-filter '(brightness 0.55) :role 'presentation :tab-index -1
           :on-press (lambda () (when (etaf-event-pointer-p) (funcall close))))
      (column :ref 'etaf-help-panel :position 'absolute :layer 'root :z-index 1001
              :left (list 'px (max 0 (/ (- (car viewport) (* width cell)) 2)))
              :top (list 'lh (max 0 (/ (- (cdr viewport) height) 2)))
              :width (list 'ch width) :height (list 'lh height)
              :role 'dialog :aria-label "快捷键" :focus-scope 'modal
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
          "Esc  关闭帮助"))))))

(provide 'etaf-help)
;;; etaf-help.el ends here
