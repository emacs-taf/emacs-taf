;;; etaf-portal.el --- Unified declarative Portal layer for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Engine-level declarative `<Portal>' projecting slot content into one of
;; three standard targets:
;; - `in-buffer': root-layer overlay via `etaf-runtime-set-overlay' (escapes
;;   ancestor `overflow: hidden' / scroll containers);
;; - `child-frame': graphical child-frame host registered via
;;   `etaf-portal-register-host' (installed by `etaf-posframe'), falling back
;;   cleanly to `in-buffer' on terminals, batch, or when no host is registered;
;; - `header-line': buffer-local `header-line-format' projection with automatic
;;   save/restore on close or unmount.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-reactive)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-presentation)
(require 'etaf-measure)

(defvar etaf-portal--hosts (make-hash-table :test #'eq)
  "Registry mapping Portal target symbols to host adapter functions.")

(defvar etaf-portal--autoloaded-targets nil
  "Built-in Portal targets whose default lazy host has already been loaded.")

(defvar etaf-portal--host-loader-function nil
  "Optional function `(TARGET)' planted by `etaf' to lazy-load Portal hosts.")

(defvar etaf-portal--key-counter 0
  "Monotonic counter for unnamed Portal overlay keys.")

;;;###autoload
(defun etaf-portal-register-host (target host-function)
  "Register HOST-FUNCTION as the Portal host adapter for symbol TARGET.
When HOST-FUNCTION is nil, remove any registered host for TARGET.
HOST-FUNCTION receives a spec plist (:key :parent-buffer :parent-window :title
:width-px :height-rows :max-height-rows :theme :appearance :view :on-close) and
returns a handle plist (:update FN :close FN :frame FRAME :runtime-fn FN) or
nil to fall back to `in-buffer'.  Return HOST-FUNCTION."
  (unless (and (symbolp target) target (not (keywordp target)))
    (signal 'wrong-type-argument (list 'symbolp target)))
  (when (and host-function (not (functionp host-function)))
    (signal 'wrong-type-argument (list 'functionp host-function)))
  (cl-pushnew target etaf-portal--autoloaded-targets)
  (if host-function
      (puthash target host-function etaf-portal--hosts)
    (remhash target etaf-portal--hosts))
  host-function)

;;;###autoload
(defun etaf-portal-host (target)
  "Return the registered Portal host function for symbol TARGET, or nil."
  (when (symbolp target)
    (or (gethash target etaf-portal--hosts)
        (when (and (functionp etaf-portal--host-loader-function)
                   (not (memq target etaf-portal--autoloaded-targets)))
          (push target etaf-portal--autoloaded-targets)
          (funcall etaf-portal--host-loader-function target)
          (gethash target etaf-portal--hosts)))))

(defun etaf-portal--resolve-bool (value)
  "Read boolean/reactive VALUE."
  (cond
   ((or (etaf-ref-p value) (etaf-computed-p value)) (etaf-value value))
   ((functionp value) (funcall value))
   (t value)))

(defun etaf-portal--extract-component-view (call)
  "Evaluate stateless Component CALL for `header-line' text extraction."
  (let ((spec (etaf--component-call-spec call)))
    (when (null (etaf--component-spec-setup spec))
      (condition-case err
          (let* ((raw (etaf--resolve-property-plist
                       (etaf--component-business-props call)))
                 (resolved (car (etaf--component-resolve-input spec raw nil)))
                 (names (etaf--component-spec-props spec))
                 (cells (make-vector (1+ (length names)) nil)))
            (aset cells 0 names)
            (cl-loop for key in (etaf--component-spec-prop-keys spec)
                     for idx from 1
                     do (aset cells idx
                              (etaf--ref-create :value (plist-get resolved key)
                                                :readonly t)))
            (funcall (etaf--component-spec-render spec)
                     cells (etaf--component-call-slots call)))
        (error (etaf--warn-error 'portal-text err))))))

(defun etaf-portal--extract-expr-value (expr)
  "Evaluate structural or interpolation EXPR for `header-line' text extraction."
  (condition-case err
      (pcase (etaf--expr-kind expr)
        ('branch
         (when-let* ((snap (etaf--expr-range-snapshot expr))
                     (item-fn (etaf--expr-range-item expr)))
           (funcall item-fn (funcall snap))))
        ('keyed-list
         (when-let* ((snap (etaf--expr-range-snapshot expr))
                     (item-fn (etaf--expr-range-item expr)))
           (mapcar (lambda (it) (funcall item-fn (etaf--ref-create :value it)))
                   (funcall snap))))
        (_
         (when-let* ((fn (etaf--expr-thunk expr)))
           (funcall fn))))
    (error (etaf--warn-error 'portal-text err))))

(defun etaf-portal--extract-text (nodes)
  "Extract plain inline text from View NODES for `header-line' projection."
  (let (parts)
    (cl-labels
        ((walk (node)
           (cond
            ((null node) nil)
            ((stringp node) (push node parts))
            ((etaf--expr-p node)
             (walk (etaf-portal--extract-expr-value node)))
            ((etaf--component-call-p node)
             (walk (etaf-portal--extract-component-view node)))
            ((etaf--slot-projection-p node)
             (let ((content (etaf--slot-projection-content node)))
               (walk (if (etaf--slot-content-p content)
                         (etaf--slot-content-children content)
                       (or content (etaf--slot-projection-fallback node))))))
            ((etaf--slot-content-p node)
             (walk (etaf--slot-content-children node)))
            ((etaf--view-node-p node)
             (dolist (kid (etaf--view-node-children node))
               (walk kid)))
            ((listp node)
             (dolist (kid node) (walk kid))))))
      (walk nodes))
    (mapconcat #'identity (nreverse parts) "")))

(defun etaf-portal--positioned-child-p (node)
  "Return non-nil when NODE (or slot projection) has `:position \\='absolute'."
  (cond
   ((etaf--slot-projection-p node)
    (let* ((content (etaf--slot-projection-content node))
           (kids (delq nil (copy-sequence
                            (if (etaf--slot-content-p content)
                                (etaf--slot-content-children content)
                              (and (listp content) content))))))
      (and kids (cl-every #'etaf-portal--positioned-child-p kids))))
   ((etaf--view-node-p node)
    (eq (plist-get (etaf--view-node-props node) :position) 'absolute))))

(defun etaf-portal--wrap-in-buffer (children z-index backdrop on-close &optional width height)
  "Wrap CHILDREN into a root-layer overlay View at Z-INDEX."
  (let* ((non-nil (delq nil (copy-sequence children)))
         (all-positioned (and non-nil
                              (cl-every #'etaf-portal--positioned-child-p non-nil)))
         (body (if all-positioned
                   (etaf-node 'fragment nil non-nil)
                 (etaf-node 'column
                            (append (list :position 'absolute :layer 'root
                                          :z-index z-index)
                                    (when width (list :width width))
                                    (when height (list :height height)))
                            children))))
    (if backdrop
        (etaf-node
         'fragment nil
         (list
          (etaf-node 'box
                     (append (list :position 'absolute :layer 'root
                                   :left '(px 0) :top '(lh 0)
                                   :width '(% 100) :height '(% 100)
                                   :z-index (max 1 (1- z-index))
                                   :backdrop-filter '(brightness 0.55)
                                   :role 'presentation)
                             (when (functionp on-close)
                               (list :on-dismiss on-close
                                     :on-press (lambda () (funcall on-close)))))
                     nil)
          body))
      body)))

(defun etaf-portal--child-frame-view (children-ref)
  "Return a zero-argument View builder reading portal slot CHILDREN-REF."
  (lambda ()
    (etaf-node 'column (list :width 'stretch) (etaf-value children-ref))))

(defun etaf-portal--length-to-px (length char-w)
  "Convert Ebox LENGTH `(px N)' or `(ch N)' to pixels using CHAR-W, or nil."
  (pcase length
    (`(px ,(and n (pred numberp))) (round n))
    (`(ch ,(and n (pred numberp))) (round (* n char-w)))
    ((pred integerp) length)))

(defun etaf-portal--length-to-rows (length)
  "Convert Ebox LENGTH `(lh N)' or integer N to rows, or nil."
  (pcase length
    (`(lh ,(and n (pred integerp))) n)
    ((pred integerp) length)))

(defun etaf-portal--teardown-state (pstate)
  "Tear down active overlay, child-frame, or header-line targets in PSTATE."
  (let ((owner-buffer (plist-get pstate :owner-buffer))
        (overlay-key (plist-get pstate :overlay-key)))
    (when (plist-get pstate :overlay-active)
      (plist-put pstate :overlay-active nil)
      (when-let* ((rt (and (buffer-live-p owner-buffer)
                           (etaf-runtime-for-buffer owner-buffer)))
                  ((etaf-runtime-mounted-p rt)))
        (condition-case err
            (etaf-runtime-set-overlay rt overlay-key nil)
          (error (etaf--warn-error 'portal-teardown err)))))
    (when-let* ((fh (plist-get pstate :frame-handle)))
      (let ((close-fn (plist-get fh :close)))
        (plist-put pstate :frame-handle nil)
        (when (functionp close-fn)
          (condition-case err
              (funcall close-fn)
            (error (etaf--warn-error 'portal-close err))))))
    (when (plist-get pstate :header-active)
      (plist-put pstate :header-active nil)
      (when-let* ((rt (and (buffer-live-p owner-buffer)
                           (etaf-runtime-for-buffer owner-buffer)))
                  ((etaf-runtime-mounted-p rt)))
        (condition-case err
            (etaf-runtime-clear-header-line rt overlay-key)
          (error (etaf--warn-error 'portal-header-clear err)))))))

(defun etaf-portal--mount-in-buffer-overlay (pstate spec)
  "Mount or update SPEC as an `in-buffer' root overlay for PSTATE."
  (let ((owner-buffer (plist-get pstate :owner-buffer))
        (overlay-key (plist-get pstate :overlay-key)))
    (when-let* ((rt (and (buffer-live-p owner-buffer)
                         (etaf-runtime-for-buffer owner-buffer)))
                ((etaf-runtime-mounted-p rt)))
      (etaf-runtime-set-overlay
       rt overlay-key
       (etaf-portal--wrap-in-buffer
        (plist-get spec :children)
        (plist-get spec :z-index)
        (plist-get spec :backdrop)
        (plist-get spec :on-close)
        (plist-get spec :width)
        (plist-get spec :height)))
      (plist-put pstate :overlay-active t))))

(defun etaf-portal--sync-state (pstate)
  "Synchronize mounted Portal PSTATE against its latest render spec."
  (when (plist-get pstate :mounted)
    (let* ((spec (car (plist-get pstate :spec-box)))
           (is-open (plist-get spec :open))
           (tgt (plist-get spec :target))
           (kids (plist-get spec :children))
           (owner-buffer (plist-get pstate :owner-buffer))
           (overlay-key (plist-get pstate :overlay-key)))
      (if (not is-open)
          (etaf-portal--teardown-state pstate)
        (pcase tgt
          ('header-line
           (when (or (plist-get pstate :overlay-active)
                     (plist-get pstate :frame-handle))
             (etaf-portal--teardown-state pstate))
           (when-let* ((rt (and (buffer-live-p owner-buffer)
                                (etaf-runtime-for-buffer owner-buffer)))
                       ((etaf-runtime-mounted-p rt)))
             (etaf-runtime-set-header-line
              rt overlay-key 50 (plist-get spec :header-value))
             (plist-put pstate :header-active t)))
          (_
           (let* ((win (and (not (eq tgt 'in-buffer))
                            (not noninteractive)
                            (buffer-live-p owner-buffer)
                            (get-buffer-window owner-buffer t)))
                  (host-fn (and (window-live-p win)
                                (display-graphic-p (window-frame win))
                                (etaf-portal-host tgt))))
             (if (and host-fn (window-live-p win))
                 (let ((children-ref (plist-get pstate :children-ref))
                       (theme-ref (plist-get pstate :theme-ref))
                       (app-ref (plist-get pstate :appearance-ref)))
                   (when (or (plist-get pstate :overlay-active)
                             (plist-get pstate :header-active))
                     (etaf-portal--teardown-state pstate))
                   (setf (etaf-value children-ref) kids)
                   (when (plist-get spec :theme)
                     (setf (etaf-value theme-ref) (plist-get spec :theme)))
                   (when (memq (plist-get spec :appearance) '(light dark))
                     (setf (etaf-value app-ref) (plist-get spec :appearance)))
                   (if-let* ((fh (plist-get pstate :frame-handle)))
                       (when-let* ((upd (plist-get fh :update)))
                         (condition-case err
                             (funcall upd spec)
                           (error (etaf--warn-error 'portal-update err))))
                     (let ((handle
                            (funcall host-fn
                                     (list :key (cons owner-buffer overlay-key)
                                           :parent-buffer owner-buffer
                                           :parent-window win
                                           :panel overlay-key
                                           :title (plist-get spec :title)
                                           :width-px (plist-get spec :width-px)
                                           :height-rows (plist-get spec :height-rows)
                                           :max-height-rows (plist-get spec :max-height-rows)
                                           :theme theme-ref
                                           :appearance app-ref
                                           :view (etaf-portal--child-frame-view children-ref)
                                           :on-close (plist-get spec :on-close)))))
                       (if handle
                           (plist-put pstate :frame-handle handle)
                         (etaf-portal--mount-in-buffer-overlay pstate spec)))))
               (when (or (plist-get pstate :frame-handle)
                         (plist-get pstate :header-active))
                 (etaf-portal--teardown-state pstate))
               (etaf-portal--mount-in-buffer-overlay pstate spec)))))))))

(etaf-define-component etaf-portal
    (&key (target 'in-buffer) (open t) name title width height max-height
          (z-index 1000) backdrop on-close header-format)
  "Project slot children into TARGET (`in-buffer', `child-frame', `header-line')."
  :validate
  (progn
    (etaf-check-prop :target target
                     (and (symbolp target) target (not (keywordp target))
                          (or (memq target '(in-buffer child-frame header-line))
                              (functionp (etaf-portal-host target))))
                     "in-buffer, child-frame, header-line, or a registered portal target")
    (etaf-check-prop :name name (or (null name) (and (symbolp name) (not (keywordp name))))
                     "nil or a non-keyword symbol")
    (etaf-check-prop :z-index z-index (integerp z-index) "an integer")
    (etaf-check-prop :on-close on-close (or (null on-close) (functionp on-close))
                     "nil or a function"))
  :bindings
  ((overlay-key (or (and (symbolp name) name)
                    (make-symbol (format "etaf-portal-%d"
                                         (cl-incf etaf-portal--key-counter)))))
   (owner-buffer (if-let* ((rt (etaf-current-runtime)))
                     (etaf-runtime-buffer rt)
                   (current-buffer)))
   (spec-box (list nil))
   (portal-children (etaf-ref nil :name 'etaf-portal-children))
   (portal-theme (etaf-ref nil :name 'etaf-portal-theme))
   (portal-appearance (etaf-ref 'light :name 'etaf-portal-appearance))
   (pstate (list :owner-buffer owner-buffer
                 :overlay-key overlay-key
                 :spec-box spec-box
                 :children-ref portal-children
                 :theme-ref portal-theme
                 :appearance-ref portal-appearance
                 :mounted nil
                 :overlay-active nil
                 :frame-handle nil
                 :header-active nil)))
  :setup
  (let ((sync-fn (lambda () (etaf-portal--sync-state pstate))))
    (etaf-on-mounted
     (lambda ()
       (plist-put pstate :mounted t)
       (etaf-next-tick sync-fn)))
    (etaf-on-updated
     (lambda ()
       (etaf-next-tick sync-fn)))
    (etaf-on-unmounted
     (lambda ()
       (plist-put pstate :mounted nil)
       (etaf-portal--teardown-state pstate))))
  :render
  (let* ((is-open (and (etaf-portal--resolve-bool open) t))
         (kids (when is-open (etaf-current-slot 'default)))
         (rt (or (etaf-current-runtime)
                 (and (buffer-live-p owner-buffer)
                      (etaf-runtime-for-buffer owner-buffer))))
         (metrics (when (and rt (etaf-runtime-mounted-p rt))
                    (etaf-display-metrics rt)))
         (char-w (max 1 (or (plist-get metrics :char-width) 8)))
         (theme-raw (etaf-inject 'theme nil))
         (theme-val (cond ((or (etaf-ref-p theme-raw) (etaf-computed-p theme-raw))
                           (etaf-value theme-raw))
                          (t theme-raw)))
         (app-mode (condition-case err
                       (etaf-appearance)
                     (error (etaf--warn-error 'portal-appearance err) 'light)))
         (header-val
          (when (and is-open (eq target 'header-line))
            (cond
             ((or (etaf-ref-p header-format) (etaf-computed-p header-format))
              (etaf-value header-format))
             ((functionp header-format) (funcall header-format))
             (header-format header-format)
             (t (etaf-portal--extract-text kids))))))
    (setcar spec-box
            (list :open is-open
                  :target target
                  :title title
                  :width width
                  :height height
                  :width-px (etaf-portal--length-to-px width char-w)
                  :height-rows (etaf-portal--length-to-rows height)
                  :max-height-rows (etaf-portal--length-to-rows max-height)
                  :z-index z-index
                  :backdrop backdrop
                  :on-close on-close
                  :header-value header-val
                  :theme (and (proper-list-p theme-val) theme-val)
                  :appearance app-mode
                  :children kids))
    nil))

(provide 'etaf-portal)
;;; etaf-portal.el ends here
