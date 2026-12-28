;;; etaf-runtime.el --- Fine-grained retained ETAF Runtime -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; A mounted View becomes one retained segment tree whose Host segments own
;; Ebox nodes directly.  Records and transactions live in `etaf-txn', Ebox
;; bridging and Host queries in `etaf-host-bridge', segment reconciliation in
;; `etaf-reconcile', and presentation/overlay layers in `etaf-presentation'.
;; This module owns root mounting, commit lifecycle, runtime lookup, sticky
;; Hosts, observation and viewport refit.

;;; Code:

(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))
(require 'cl-lib) (require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-context)
(require 'etaf-observer)
(require 'etaf-behavior)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-txn)
(require 'etaf-host-bridge)
(require 'etaf-reconcile)
(require 'etaf-presentation)
(require 'etaf-error-boundary)

;;;; Renderer registration port

(defvar etaf--renderers (make-hash-table :test #'eq)
  "Registered renderer drivers keyed by symbol name.")

(defvar etaf--renderer-autoloaded nil
  "Built-in renderer names whose lazy provider has already been loaded.")

(defvar etaf--renderer-loader-function nil
  "Optional function `(NAME)' planted by `etaf' to lazy-load built-in renderers.")

;;;###autoload
(defun etaf-register-renderer (name driver)
  "Register or unregister renderer DRIVER plist under symbol NAME."
  (unless (and (symbolp name) name (not (eq name t)) (not (keywordp name)))
    (signal 'wrong-type-argument (list 'symbolp name)))
  (when (and driver
             (not (and (proper-list-p driver) (zerop (% (length driver) 2)))))
    (signal 'wrong-type-argument (list 'plistp driver)))
  (if driver
      (puthash name (copy-sequence driver) etaf--renderers)
    (remhash name etaf--renderers))
  driver)

;;;###autoload
(defun etaf-renderer (name)
  "Return the registered renderer driver plist for symbol NAME, or nil."
  (when (symbolp name)
    (or (gethash name etaf--renderers)
        (when (and (functionp etaf--renderer-loader-function)
                   (not (memq name etaf--renderer-autoloaded)))
          (push name etaf--renderer-autoloaded)
          (funcall etaf--renderer-loader-function name)
          (gethash name etaf--renderers)))))

(defun etaf--resolve-renderer-driver (renderer buffer)
  "Resolve mount RENDERER option for BUFFER to an available driver plist, or nil."
  (pcase renderer
    ((or 'nil 'text) nil)
    ('auto
     (let ((gpu (etaf-renderer 'gpu)))
       (or (and gpu
                (let ((avail (plist-get gpu :available-p)))
                  (or (null avail) (funcall avail buffer)))
                gpu)
           (catch 'found
             (maphash
              (lambda (_k drv)
                (when (plist-get drv :auto-p)
                  (let ((avail (plist-get drv :available-p)))
                    (when (or (null avail) (funcall avail buffer))
                      (throw 'found drv)))))
              etaf--renderers)
             nil))))
    (_
     (when-let* ((drv (etaf-renderer renderer)))
       (let ((avail (plist-get drv :available-p)))
         (when (or (null avail) (funcall avail buffer))
           drv))))))

;;;; Root

(defun etaf--root-ctx (runtime)
  "Return a root evaluation context for RUNTIME, which may be nil."
  (etaf--ictx-make :runtime runtime :root-p nil
                   :context (etaf--context-create :owner-id 0)))

(defun etaf--unmount-driver (driver runtime buffer)
  "Invoke optional `:unmount' callback on renderer DRIVER safely."
  (when-let* ((fn (and driver (plist-get driver :unmount))) ((functionp fn)))
    (condition-case err (funcall fn runtime buffer)
      (error (etaf--warn-error 'renderer-unmount err)))))

(defun etaf--restore-local-var (var saved)
  "Restore buffer-local VAR from SAVED `(HAD-LOCAL . VALUE)' cons."
  (when saved
    (if (car saved) (set (make-local-variable var) (cdr saved))
      (kill-local-variable var))))

(defun etaf--root-sync (runtime)
  "Mount RUNTIME's top-level nodes when they changed."
  (when (etaf-runtime-root-dirty runtime)
    (setf (etaf-runtime-root-dirty runtime) nil)
    (let* ((nodes (etaf--kids-nodes (etaf-runtime-root runtime)))
           (overlays (etaf-runtime-overlay-entries runtime))
           (has-floating (not (null overlays)))
           (desired
            (if (and nodes (null (cdr nodes))
                     (not has-floating))
                (car nodes)
              (let ((wrapper (or (etaf-runtime-wrapper runtime)
                                 (setf (etaf-runtime-wrapper runtime)
                                       (ebox-node-create 'column nil)))))
                ;; A modal or named overlay needs a viewport canvas even when
                ;; the application is a single text Host or an intrinsically
                ;; short column.  Keep its original nodes and geometry; only
                ;; this outer canvas grows.  Node-owned scroll offsets survive
                ;; mounting.
                (ebox-node-set-props
                 wrapper
                 (when has-floating
                   (list :width 'stretch
                         :height (if (cdr (etaf-runtime-viewport runtime))
                                     '(vh 100)
                                   '(lh 32)))))
                ;; Include retained overlay nodes in the replacement itself.
                ;; Detaching and reattaching them would discard Ebox's mounted
                ;; projection while the outer canvas identity stays unchanged.
                (ebox-node-replace-children
                 wrapper (append nodes
                                 (cl-loop for (_k . oseg) in overlays
                                          append (etaf--kids-nodes oseg))))
                wrapper)))
           (buffer (etaf-runtime-buffer runtime)))
      ;; Managed named overlays share the mounted tree, not another buffer or
      ;; Ebox mount.  Move them with a replaced root.
      (dolist (entry overlays)
        (setf (etaf--seg-node (cdr entry)) desired))
      (unless (eq desired (etaf-runtime-mounted-root runtime))
        (when (and (ebox-node-parent desired)
                   (eq (ebox-node-parent desired) (etaf-runtime-wrapper runtime)))
          (ebox-node-remove desired))
        (when (buffer-live-p buffer)
          (let* ((viewport (etaf-runtime-ext-get runtime 'fixed-viewport))
                 (prev-driver (etaf-runtime-ext-get runtime 'active-renderer))
                 (driver (etaf--resolve-renderer-driver
                          (etaf-runtime-ext-get runtime 'renderer) buffer))
                 (init-fn (and driver (plist-get driver :init)))
                 (pt (and (functionp init-fn) (funcall init-fn runtime buffer))))
            (when (and prev-driver (or (null pt) (not (eq prev-driver driver))))
              (etaf--unmount-driver prev-driver runtime buffer))
            (etaf-runtime-ext-put runtime 'active-renderer (and pt driver))
            ;; Root replacement preserves this Runtime's observation lifetime
            ;; and live renderer surface (avoiding native surface recreation
            ;; when opening or closing modals/overlays).  ETAF owns all
            ;; keyboard dispatch for its buffers; Ebox keeps pointer/wheel maps.
            (when pt
              (etaf-runtime-ext-put runtime 'preserving-surface t))
            (unwind-protect
                (ebox-mount buffer desired :width (car viewport) :height (cdr viewport)
                            :keyboard-owner 'host
                            :paint-target pt
                            :observer (and (etaf-runtime-observer runtime)
                                           #'etaf--runtime-forward-ebox-report))
              (when pt
                (etaf-runtime-ext-rem runtime 'preserving-surface)))))
        (setf (etaf-runtime-mounted-root runtime) desired
              (etaf-runtime-changed runtime) t)))))

;;;; Commit and lifecycle

(defun etaf--run-hooks (runtime hooks &optional inst)
  "Run lifecycle HOOKS in RUNTIME, collecting failures in the drain."
  (let* ((ctx (and inst (etaf--instance-ctx inst)))
         (scope (and inst (or (etaf--instance-scope inst) (and ctx (etaf--ictx-scope ctx)))))
         (live-scope (and scope (etaf-effect-scope-active-p scope) scope)))
    (dolist (hook (reverse hooks))
      (condition-case err
          (if ctx
              (let ((etaf--active-scope (or live-scope etaf--active-scope)))
                (etaf--with-ctx ctx 'lifecycle (funcall hook)))
            (etaf--with-runtime-frame runtime (funcall hook)))
        ((error quit)
         (unless (and inst (etaf--boundary-handle-hook-error inst err))
           (push err etaf--drain-errors)))))))

(defun etaf--runtime-commit-initial (runtime)
  "Synchronously commit RUNTIME's initial mount inside an active batch or drain."
  (setq etaf--dirty-runtimes (delq runtime etaf--dirty-runtimes))
  (setf (etaf-runtime-dirty runtime) nil)
  (let (etaf--drain-errors)
    (etaf--runtime-commit runtime)
    (when etaf--drain-errors
      (let ((first (car (last etaf--drain-errors)))) (signal (car first) (cdr first))))))

(defun etaf--runtime-commit (runtime)
  "Bring RUNTIME's buffer up to date and run its lifecycle hooks."
  (etaf--root-sync runtime)
  (etaf-runtime-ext-rem runtime 'modal-cache)
  (let ((did-commit nil) (app-changed (etaf-runtime-app-changed runtime)))
    (setf (etaf-runtime-app-changed runtime) nil)
    (when (etaf-runtime-changed runtime)
      (setf (etaf-runtime-changed runtime) nil)
      (ebox-flush)
      (when-let* ((drv (etaf-runtime-ext-get runtime 'active-renderer))
                  (commit-fn (plist-get drv :commit)) ((functionp commit-fn)))
        (funcall commit-fn runtime))
      (cl-incf (etaf-runtime-rev runtime))
      (etaf--sticky-refresh runtime)
      (when etaf--keys-sync-function (funcall etaf--keys-sync-function runtime))
      (setq did-commit t))
    (unless did-commit
      ;; Semantic-only Host updates refresh the O(1) composed keymap without repainting.
      (when etaf--keys-sync-function (funcall etaf--keys-sync-function runtime)))
    (let ((mounted (etaf-runtime-new-instances runtime))
          (updated (etaf-runtime-updated-instances runtime))
          (retired (etaf-runtime-retired-instances runtime)))
      (when (and (not did-commit) (or mounted updated)) (ebox-flush))
      (etaf-runtime-ext-put runtime 'commit-counts
                            (list :new (length mounted) :updated (length updated)
                                  :retired (length retired)))
      (setf (etaf-runtime-new-instances runtime) nil (etaf-runtime-updated-instances runtime) nil
            (etaf-runtime-retired-instances runtime) nil)
      (dolist (inst updated)
        (setf (etaf--instance-updated-p inst) nil)
        (cl-incf (etaf--instance-render-count inst)))
      (dolist (inst (reverse mounted))
        (unless (etaf--instance-dead inst)
          (setf (etaf--instance-mounted-p inst) t)
          (etaf--run-hooks runtime (etaf--instance-mounted-hooks inst) inst)))
      (dolist (inst (reverse updated))
        (unless (or (etaf--instance-dead inst) (memq inst mounted))
          (etaf--run-hooks runtime (etaf--instance-updated-hooks inst) inst)))
      (dolist (inst (reverse retired))
        (etaf--run-hooks runtime (etaf--instance-unmounted-hooks inst) inst)))
    (when (and did-commit app-changed (> (etaf-runtime-rev runtime) 1)
               (etaf-runtime-mounted-p runtime))
      (etaf--run-runtime-hooks 'etaf-runtime-after-commit-functions runtime))))

(defvar etaf--in-viewport-prepare nil
  "Non-nil while draining viewport-prepare updates before `ebox-refit' settles.")

(defun etaf--drain-commit ()
  "Commit every dirty Runtime; return non-nil when one was committed.
When a pre or render effect failed, first roll back the transaction so
only work committed before it remains."
  (let ((txn etaf--txn))
    (prog1
        (unless (and txn (null etaf--dirty-runtimes) (not etaf--drain-failed)
                     (etaf--txn-pristine-p txn))
          (etaf--drain-commit-1 txn))
      (when etaf--in-viewport-prepare (ebox-flush)))))

(defun etaf--txn-pristine-p (txn)
  "Return non-nil when TXN recorded nothing since it began."
  (not (or (car (etaf--txn-ran txn)) (etaf--txn-undo txn) (etaf--txn-cells txn)
           (etaf--txn-created txn) (etaf--txn-stopped txn) (etaf--txn-installs txn)
           (etaf--txn-instances txn) (etaf--txn-deferred txn))))

(defun etaf--drain-commit-1 (txn)
  "Finish TXN, commit every dirty Runtime and begin the next transaction."
  (setq etaf--txn nil etaf--run-log nil)
  (unwind-protect
      (progn
        (when txn
          (if etaf--drain-failed
              (progn (setq etaf--drain-failed nil) (etaf--txn-rollback txn))
            (etaf--txn-commit txn)))
        (when etaf--dirty-runtimes
          (let ((runtimes (nreverse etaf--dirty-runtimes)))
            (setq etaf--dirty-runtimes nil)
            (dolist (rt runtimes) (setf (etaf-runtime-dirty rt) nil))
            (dolist (rt runtimes)
              (when (etaf-runtime-mounted-p rt)
                (condition-case err (etaf--runtime-commit rt)
                  (error (push err etaf--drain-errors)))))
            t)))
    (setq etaf--txn (etaf--txn-begin) etaf--run-log (etaf--txn-ran etaf--txn))))

(defun etaf--drain-around (loop)
  "Run the drain LOOP in one Ebox batch and one transaction per commit."
  (when (and etaf--parked-effects
             (or etaf--retry-parked (aref etaf--queues 0) (aref etaf--queues 1)))
    (etaf--requeue-parked))
  (let* ((etaf--txn (etaf--txn-begin)) (etaf--run-log (etaf--txn-ran etaf--txn))
         (etaf--retry-parked nil))
    (ebox-call-with-batch
     (lambda ()
       (let (completed)
         (unwind-protect (progn (funcall loop) (setq completed t))
           (when (and (not completed) etaf--txn
                      (or etaf--drain-failed (not (etaf--txn-pristine-p etaf--txn))))
             (let ((txn etaf--txn))
               (setq etaf--txn nil etaf--run-log nil etaf--drain-failed nil)
               (etaf--txn-rollback txn)))))))))

(setq etaf--drain-commit-function #'etaf--drain-commit
      etaf--drain-around-function #'etaf--drain-around)

;;;; Mounting

(defun etaf--validate-mount-options (options)
  "Return valid mount OPTIONS."
  (unless (proper-list-p options)
    (signal 'etaf-runtime-error (list "Mount options must be a plist" options)))
  (cl-loop for (key value) on options by #'cddr
           do (pcase key
                (:viewport-width
                 (unless (or (null value) (and (numberp value) (> value 0)))
                   (signal 'etaf-runtime-error (list "Invalid :viewport-width" value))))
                (:viewport-height
                 (unless (or (null value) (and (numberp value) (> value 0)))
                   (signal 'etaf-runtime-error (list "Invalid :viewport-height" value))))
                (:observer
                 (unless (or (null value) (functionp value))
                   (signal 'etaf-runtime-error (list "Invalid :observer" value))))
                (:text-selection
                 (unless (memq value '(nil t))
                   (signal 'etaf-runtime-error (list "Invalid :text-selection" value))))
                (:meta
                 (unless (or (null value)
                             (and (proper-list-p value) (zerop (% (length value) 2))))
                   (signal 'etaf-runtime-error (list "Invalid :meta" value))))
                (:renderer
                 (unless (or (memq value '(nil text auto gpu gpu-mock))
                             (and (symbolp value) (etaf-renderer value)))
                   (signal 'etaf-runtime-error (list "Invalid :renderer" value))))
                (_ (signal 'etaf-runtime-error (list "Unknown mount option" key)))))
  options)

(defun etaf--runtime-forward-ebox-report (_buffer report)
  "Forward Ebox flush REPORT into the active observed operation."
  (etaf-observer-emit (append (list :provider 'ebox :stage 'flush)
                             (cl-loop for (key value) on report by #'cddr
                                      unless (memq key '(:provider :stage))
                                      append (list key value)))))

(defun etaf--runtime-buffer-killed ()
  "Unmount the Runtime of the buffer being killed."
  (when-let* ((runtime (gethash (current-buffer) etaf--runtimes)))
    (condition-case err (etaf--runtime-unmount-now runtime)
      (error (etaf--warn-error 'kill-buffer-unmount err)))))

;;;###autoload
(defun etaf-runtime-mount (buffer-or-name view &optional options)
  "Mount VIEW into BUFFER-OR-NAME and return the live buffer.
VIEW is a View or a zero-argument function returning one.  OPTIONS may
provide `:viewport-width' in pixels, `:viewport-height' in lines, `:observer'
(a one-argument report sink installed before the first render),
`:text-selection' (t to enable native Emacs mark and pointer text selection),
`:meta' (a Runtime metadata plist of static values, refs, computeds or
zero-argument functions observed via `etaf-runtime-meta-change-functions'),
and `:renderer' (`text' or nil by default, `auto', `gpu', or `gpu-mock' to
select the optional `etaf-gpu' paint-target backend)."
  (etaf--assert-not-rendering 'mount-runtime)
  (setq options (etaf--validate-mount-options options))
  (let* ((etaf--txn nil)
         (etaf--run-log nil)
         (buffer (get-buffer-create buffer-or-name))
         (old (gethash buffer etaf--runtimes)))
    (when old (etaf--runtime-unmount-now old))
    (let* ((runtime (etaf--runtime-make
                     :buffer buffer :mounted-p t
                     :mount-id (cl-incf etaf--mount-counter)
                     :observer (plist-get options :observer)))
           (root (etaf--seg-make :kind 'root :src view
                                 :ctx (etaf--root-ctx runtime))))
      (etaf-runtime-ext-put runtime 'fixed-viewport
                            (cons (plist-get options :viewport-width)
                                  (plist-get options :viewport-height)))
      (when-let* ((rend (plist-get options :renderer)))
        (etaf-runtime-ext-put runtime 'renderer rend))
      (setf (etaf-runtime-root runtime) root)
      (puthash buffer runtime etaf--runtimes)
      (with-current-buffer buffer
        (add-hook 'kill-buffer-hook #'etaf--runtime-buffer-killed nil t)
        ;; Capture the buffer's native cursor so optional input-modality hiding
        ;; (`etaf-cursor-follows-input-modality', nil by default) and unmount
        ;; always restore the caller's exact cursor state.
        (unless etaf--mount-cursor
          (setq etaf--mount-cursor (cons (local-variable-p 'cursor-type) cursor-type)))
        (when (plist-member options :text-selection)
          (unless etaf--mount-text-selection
            (setq etaf--mount-text-selection
                  (cons (local-variable-p 'ebox-allow-text-selection)
                        ebox-allow-text-selection)))
          (setq-local ebox-allow-text-selection (and (plist-get options :text-selection) t)))
        (add-hook 'pre-command-hook #'etaf--cursor-input-modality nil t)
        ;; The canvas is a rendering, not a document: text typed into it would
        ;; be overwritten by the next paint and could never reach the source.
        ;; Ebox writes through `inhibit-read-only', so painting still works.
        (unless etaf--mount-read-only
          (setq etaf--mount-read-only
                (cons (local-variable-p 'buffer-read-only) buffer-read-only)))
        (setq buffer-read-only t))
      (condition-case err
          (progn
            (when etaf--keys-install-function
              (funcall etaf--keys-install-function runtime))
            (etaf--runtime-run-operation
             runtime 'mount "mount"
             (lambda ()
               (etaf-call-with-batch
                (lambda ()
                  ;; Initialise in the buffer the View is mounted into: a
                  ;; component's `:setup' runs here, and it asks this buffer what
                  ;; window it is drawn in.  Running it in whatever buffer the
                  ;; caller happened to have current gave every mount the wrong
                  ;; answer — a player embedded in a panel recorded `*scratch*'.
                  (with-current-buffer buffer
                    (etaf--root-init root)
                    (setf (etaf--seg-live root) t)
                    (etaf--root-dirty runtime))))
               (when (= (etaf-runtime-rev runtime) 0)
                 (etaf--runtime-commit-initial runtime))))
            (when (etaf-runtime-observer runtime)
              (ebox-buffer-set-observer buffer #'etaf--runtime-forward-ebox-report))
            (when (plist-member options :meta)
              (etaf--runtime-install-meta runtime (plist-get options :meta) t)
              (when etaf--keys-sync-function
                (funcall etaf--keys-sync-function runtime t))))
        ((error quit)
         (etaf--runtime-unmount-now runtime)
         (signal (car err) (cdr err))))
      (etaf--run-runtime-hooks 'etaf-runtime-mount-functions runtime)
      buffer)))

;;;###autoload
(defun etaf-mount (buffer-or-name view &optional options)
  "Mount VIEW into BUFFER-OR-NAME with OPTIONS and return its buffer.
See `etaf-runtime-mount'."
  (etaf-runtime-mount buffer-or-name view options))

(defun etaf--runtime-unmount-now (runtime)
  "Dispose RUNTIME's segments and release its buffer, idempotently."
  (when (etaf-runtime-mounted-p runtime)
    (etaf--run-runtime-hooks 'etaf-runtime-unmount-functions runtime)
    (setf (etaf-runtime-mounted-p runtime) nil)
    (let ((buffer (etaf-runtime-buffer runtime))
          (root (etaf-runtime-root runtime))
          (driver (etaf-runtime-ext-get runtime 'active-renderer))
          (etaf--txn nil)
          (etaf--run-log nil))
      (etaf--with-render-phase nil
        (when (eq (gethash buffer etaf--runtimes) runtime) (remhash buffer etaf--runtimes))
        (when-let* ((overlays (etaf-runtime-overlay-entries runtime)))
          (setf (etaf-runtime-overlay-entries runtime) nil)
          (dolist (entry overlays) (etaf--dispose (cdr entry) nil)))
        (when-let* ((mscope (etaf-runtime-ext-get runtime 'meta-scope)))
          (etaf-runtime-ext-rem runtime 'meta-scope) (etaf-scope-stop mscope))
        (etaf--stop-theme-watchers runtime)
        (etaf-runtime-ext-rem runtime 'meta-snapshot)
        (etaf-runtime-ext-rem runtime 'key-layers)
        (when root (etaf--dispose root nil))
        (setq etaf--dirty-runtimes (delq runtime etaf--dirty-runtimes))
        (setf (etaf-runtime-dirty runtime) nil)
        (dolist (inst (reverse (etaf-runtime-retired-instances runtime)))
          (let ((ctx (etaf--instance-ctx inst)))
            (dolist (hook (reverse (etaf--instance-unmounted-hooks inst)))
              (condition-case err
                  (if ctx (etaf--with-ctx ctx 'lifecycle (funcall hook))
                    (etaf--with-runtime-frame runtime (funcall hook)))
                ((error quit)
                 (etaf--warn-error 'unmount-hook err)
                 (push err (etaf-runtime-errors runtime)))))))
        (setf (etaf-runtime-retired-instances runtime) nil
              (etaf-runtime-new-instances runtime) nil
              (etaf-runtime-updated-instances runtime) nil)
        (clrhash (etaf-runtime-hosts runtime))
        (clrhash (etaf-runtime-nodes runtime))
        (when-let* ((hids (etaf-runtime-host-ids runtime))) (clrhash hids))
        (when-let* ((pres (etaf-runtime-ext-get runtime 'presentations))) (clrhash pres))
        (etaf-runtime-ext-rem runtime 'sticky)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (etaf--sticky-clear runtime)
            (etaf--header-line-reset runtime)
            (remove-hook 'kill-buffer-hook #'etaf--runtime-buffer-killed t)
            (remove-hook 'pre-command-hook #'etaf--cursor-input-modality t)
            (setq etaf--cursor-hidden nil)
            (etaf--restore-local-var 'cursor-type etaf--mount-cursor)
            (etaf--restore-local-var 'ebox-allow-text-selection etaf--mount-text-selection)
            (etaf--restore-local-var 'buffer-read-only etaf--mount-read-only)
            (setq etaf--mount-cursor nil etaf--mount-text-selection nil etaf--mount-read-only nil)
            (when etaf--keys-uninstall-function (funcall etaf--keys-uninstall-function runtime))
            (when (etaf-runtime-observer runtime) (ebox-buffer-set-observer buffer nil))
            (when (ebox-buffer-mount buffer) (ebox-unmount-buffer buffer))))
        (etaf--unmount-driver driver runtime buffer)
        (setf (etaf-runtime-host-ids runtime) nil (etaf-runtime-key-hosts runtime) nil
              (etaf-runtime-key-state runtime) nil (etaf-runtime-key-cache-sig runtime) nil
              (etaf-runtime-key-ext-rev runtime) 0 (etaf-runtime-key-sync-guard runtime) nil
              (etaf-runtime-keymap runtime) nil (etaf-runtime-active-renderer runtime) nil
              (etaf-runtime-viewport-ref runtime) nil (etaf-runtime-display-ref runtime) nil)
        (clrhash (etaf-runtime-extensions runtime)))))
  runtime)

;;;###autoload
(defun etaf-runtime-unmount (&optional runtime)
  "Unmount RUNTIME, defaulting to the active or current-buffer Runtime."
  (etaf--assert-not-rendering 'unmount-runtime)
  (etaf--runtime-unmount-now (etaf-runtime-require-mounted runtime)))

;;;###autoload
(defun etaf-unmount (&optional runtime)
  "Unmount RUNTIME, defaulting to the active or current-buffer Runtime."
  (etaf-runtime-unmount runtime))

;;;###autoload
(defun etaf-render (view)
  "Render VIEW without a Runtime and return a detached Ebox root node.
Stateless Components are supported; stateful Components need `etaf-mount'."
  (let ((root (etaf--seg-make :kind 'root :src view :ctx (etaf--root-ctx nil))))
    (etaf--with-render-phase t
      (etaf--root-init root)
      (let ((nodes (etaf--kids-nodes root)))
        (if (and nodes (null (cdr nodes)))
            (car nodes)
          (ebox-node-create 'column nil nodes))))))

;;;; Runtime lookup

;;;###autoload
(defun etaf-runtime-flush (&optional runtime)
  "Settle mounted RUNTIME's pending work and return its revision."
  (let ((runtime (etaf-runtime-require-mounted runtime)))
    (unless (or etaf--draining (> etaf--batch-depth 0) etaf--render-phase-p)
      (let ((etaf--retry-parked t))
        (etaf--drain)))
    (when-let* ((drv (etaf-runtime-ext-get runtime 'active-renderer))
                (flush-fn (plist-get drv :flush)))
      (when (functionp flush-fn) (funcall flush-fn runtime)))
    (etaf-runtime-rev runtime)))

;;;###autoload
(defun etaf-runtime-update-report (&optional runtime)
  "Return the last buffer update report of mounted RUNTIME, or nil.
The plist is the engine's flush report for the last commit: its strategy,
the edited range count, the line count, the ranges and the flush counter.
RUNTIME defaults to the Runtime of the current buffer; a non-mounted
Runtime signals `etaf-runtime-error'."
  (let ((runtime (etaf-runtime-require-mounted runtime)))
    (ebox-buffer-update-report (etaf-runtime-buffer runtime))))

;;;; Priority Header-Line Arbiter

(defun etaf--header-line-apply (runtime)
  "Apply the top-priority header-line entry of RUNTIME, or restore original."
  (let ((buf (etaf-runtime-buffer runtime))
        (stack (etaf-runtime-ext-get runtime 'header-line-stack)))
    (when (and (buffer-live-p buf) stack)
      (with-current-buffer buf
        (if-let* ((entries (plist-get stack :entries)))
            (progn
              (setq-local header-line-format (nth 2 (car entries)))
              (if (eq (caar entries) 'sticky)
                  (etaf--sticky-windows)
                (dolist (win (get-buffer-window-list buf nil t))
                  (when (eq (window-parameter win 'header-line-format) 'none)
                    (set-window-parameter win 'header-line-format nil))))
              (force-mode-line-update))
          (etaf--header-line-reset runtime))))))

(defun etaf--header-line-reset (runtime)
  "Restore RUNTIME's buffer to its pre-arbiter `header-line-format' state."
  (when-let* ((stack (etaf-runtime-ext-get runtime 'header-line-stack)))
    (etaf-runtime-ext-rem runtime 'header-line-stack)
    (when-let* ((buf (etaf-runtime-buffer runtime)) ((buffer-live-p buf)))
      (with-current-buffer buf
        (etaf--restore-local-var 'header-line-format
                                 (cons (plist-get stack :saved-local-p)
                                       (plist-get stack :saved-value)))
        (force-mode-line-update)))))

;;;###autoload
(defun etaf-runtime-set-header-line (runtime owner priority format)
  "Claim RUNTIME's `header-line-format' for symbol OWNER at integer PRIORITY.
Higher PRIORITY wins (conventions: `sticky' = 10, `portal' = 50, `pip' = 90).
FORMAT is any Emacs `header-line-format' value.  When OWNER releases its claim
via `etaf-runtime-clear-header-line', the next-highest claim takes over, or the
original buffer `header-line-format' is restored when empty.  Return FORMAT."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (symbolp owner) owner)
    (signal 'etaf-runtime-error (list "Header-line owner must be a non-nil symbol" owner)))
  (unless (integerp priority)
    (signal 'etaf-runtime-error (list "Header-line priority must be an integer" priority)))
  (let* ((buf (etaf-runtime-buffer runtime))
         (stack (or (etaf-runtime-ext-get runtime 'header-line-stack)
                    (let ((init (with-current-buffer buf
                                  (list :saved-local-p (local-variable-p 'header-line-format)
                                        :saved-value header-line-format
                                        :entries nil))))
                      (etaf-runtime-ext-put runtime 'header-line-stack init)
                      init)))
         (others (cl-remove owner (plist-get stack :entries) :key #'car :test #'eq))
         (merged (sort (cons (list owner priority format) others)
                       (lambda (a b) (> (nth 1 a) (nth 1 b))))))
    (plist-put stack :entries merged)
    (etaf--header-line-apply runtime)
    format))

;;;###autoload
(defun etaf-runtime-clear-header-line (runtime owner)
  "Release symbol OWNER's header-line claim on RUNTIME and restore lower layers.
Return non-nil when OWNER had an active claim."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (symbolp owner) owner)
    (signal 'etaf-runtime-error (list "Header-line owner must be a non-nil symbol" owner)))
  (when-let* ((stack (etaf-runtime-ext-get runtime 'header-line-stack))
              (entries (plist-get stack :entries)))
    (let ((remaining (cl-remove owner entries :key #'car :test #'eq)))
      (unless (= (length remaining) (length entries))
        (plist-put stack :entries remaining)
        (etaf--header-line-apply runtime)
        t))))

;;;; Sticky Host
;;
;; A `:sticky top' Host mirrors its first row into a displaying window's header
;; line once the window scrolls completely past the Host's rows, without ever
;; calling `set-window-start'.  Because the mirror shows only once
;; `window-start' reaches the line after the Host, the original row and the
;; mirror never appear simultaneously.  Header clicks run the mirrored cell's
;; primary binding at its buffer position.

(defvar-local etaf--sticky-span nil
  "(START . NEXT) of the sticky Host's lines, or nil.")

(defvar-local etaf--sticky-string nil
  "Header line string mirroring the sticky Host's first row.")
(put 'etaf--sticky-string 'risky-local-variable t)

(defvar-local etaf--sticky-remap nil
  "Face remapping cookie of the sticky header line, or nil.")

(defconst etaf--sticky-header-format
  '(:eval (and etaf--sticky-span
               (>= (window-start) (cdr etaf--sticky-span))
               'etaf--sticky-string))
  "Zero-allocation header line construct showing the sticky mirror once off-screen.")

(defun etaf--sticky-span-of (runtime)
  "Return (START . NEXT) of RUNTIME's sticky Host lines, or nil."
  (when-let* ((ref (etaf-runtime-ext-get runtime 'sticky))
              (seg (gethash ref (etaf-runtime-hosts runtime)))
              ((plist-get (etaf--host-props (etaf--seg-data seg)) :sticky))
              (node (etaf--seg-node seg))
              (bounds (ebox-node-bounds node t)))
    (save-excursion
      (goto-char (car bounds))
      (let ((start (line-beginning-position)))
        (goto-char (cdr bounds))
        (forward-line 1)
        (cons start (point))))))

(defun etaf--sticky-click (buffer position map)
  "Return a header keymap running MAP's primary binding at POSITION in BUFFER."
  (let ((header (make-sparse-keymap)))
    (define-key header [header-line down-mouse-1] #'ignore)
    (define-key header [header-line mouse-1]
                (lambda ()
                  (interactive)
                  (when (buffer-live-p buffer)
                    (with-current-buffer buffer
                      (when-let* ((command (lookup-key map [mouse-1]))
                                  ((commandp command)))
                        (save-excursion
                          (goto-char position)
                          (funcall command)))))))
    header))

(defun etaf--sticky-header (span)
  "Return the header string mirroring the first row of SPAN."
  (let* ((start (car span))
         (end (save-excursion (goto-char start) (line-end-position)))
         (text (buffer-substring start end))
         (position 0))
    (while (< position (length text))
      (let ((next (next-single-property-change position 'keymap text (length text)))
            (map (get-text-property position 'keymap text)))
        (when (and (keymapp map) (lookup-key map [mouse-1]))
          (put-text-property position next 'keymap
                             (etaf--sticky-click (current-buffer)
                                                 (+ start position) map)
                             text))
        (setq position next)))
    text))

(defun etaf--sticky-owns-header-p (buffer)
  "Return non-nil when `sticky' is currently the active header-line owner."
  (when-let* ((rt (etaf-runtime-for-buffer buffer))
              (stack (etaf-runtime-ext-get rt 'header-line-stack))
              (entries (plist-get stack :entries)))
    (eq (caar entries) 'sticky)))

(defun etaf--sticky-window-update (window &optional start)
  "Show or hide WINDOW's sticky header line without moving `window-start'."
  (when (window-live-p window)
    (let ((buf (window-buffer window)))
      (with-current-buffer buf
        (when (etaf--sticky-owns-header-p buf)
          (let* ((span etaf--sticky-span)
                 (pos (or start (window-start window)))
                 (shown (and span (>= pos (cdr span))))
                 (hidden (eq (window-parameter window 'header-line-format) 'none)))
            (unless (eq (not shown) hidden)
              (set-window-parameter window 'header-line-format (unless shown 'none))
              (force-mode-line-update))))))))

(defun etaf--sticky-scroll (window start)
  "Update WINDOW's sticky header visibility after scrolling to START."
  (etaf--sticky-window-update window start))

(defun etaf--sticky-windows ()
  "Update every window showing the current buffer."
  (dolist (window (get-buffer-window-list nil nil t))
    (etaf--sticky-window-update window)))

(defun etaf--sticky-clear (&optional runtime)
  "Remove sticky header state, face remap and hooks from the current buffer."
  (when (or etaf--sticky-remap etaf--sticky-span etaf--sticky-string)
    (when etaf--sticky-remap
      (face-remap-remove-relative etaf--sticky-remap)
      (setq etaf--sticky-remap nil))
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (etaf-runtime-clear-header-line runtime 'sticky))
    (remove-hook 'window-scroll-functions #'etaf--sticky-scroll t)
    (remove-hook 'window-configuration-change-hook #'etaf--sticky-windows t)
    (setq etaf--sticky-span nil
          etaf--sticky-string nil)
    (dolist (window (get-buffer-window-list nil nil t))
      (when (eq (window-parameter window 'header-line-format) 'none)
        (set-window-parameter window 'header-line-format nil)))))

(defun etaf--sticky-refresh (runtime)
  "Mirror RUNTIME's sticky Host into its buffer's header line."
  (let ((buffer (etaf-runtime-buffer runtime)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((span (etaf--sticky-span-of runtime)))
          (cond
           (span
            (unless etaf--sticky-remap
              (setq etaf--sticky-remap
                    (face-remap-add-relative
                     'header-line '(:inherit default :box nil :underline nil
                                    :overline nil :inverse-video nil)))
              (add-hook 'window-scroll-functions #'etaf--sticky-scroll nil t)
              (add-hook 'window-configuration-change-hook
                        #'etaf--sticky-windows nil t))
            (setq etaf--sticky-span span
                  etaf--sticky-string (etaf--sticky-header span))
            (etaf-runtime-set-header-line runtime 'sticky 10 etaf--sticky-header-format)
            (etaf--sticky-windows))
           (t
            (etaf-runtime-ext-rem runtime 'sticky)
            (etaf--sticky-clear runtime))))))))

;;;; Observation and operations

;;;###autoload
(defun etaf-runtime-set-observer (runtime observer)
  "Set mounted RUNTIME's report OBSERVER, a function or nil; return it."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (or (null observer) (functionp observer))
    (signal 'wrong-type-argument (list 'functionp observer)))
  (unless (eq observer (etaf-runtime-observer runtime))
    (when (and etaf--observer-context
               (eql (etaf-runtime-mount-id runtime)
                    (etaf--observer-context-runtime-id etaf--observer-context)))
      (error "ETAF observer cannot change during an active operation"))
    (ebox-buffer-set-observer (etaf-runtime-buffer runtime)
                              (and observer #'etaf--runtime-forward-ebox-report))
    (setf (etaf-runtime-observer runtime) observer))
  observer)

;;;###autoload
(defun etaf-runtime-compare-and-set-observer (runtime expected replacement)
  "Replace RUNTIME's observer EXPECTED with REPLACEMENT; return non-nil on success."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (dolist (observer (list expected replacement))
    (unless (or (null observer) (functionp observer))
      (signal 'wrong-type-argument (list 'functionp observer))))
  (when (eq expected (etaf-runtime-observer runtime))
    (etaf-runtime-set-observer runtime replacement)
    t))

(defun etaf--runtime-run-operation (runtime kind label function)
  "Call FUNCTION as RUNTIME operation KIND and LABEL, reporting when observed."
  (let ((observer (etaf-runtime-observer runtime))
        (current etaf--observer-context))
    (if (or (null observer)
            (and current (eql (etaf-runtime-mount-id runtime)
                              (etaf--observer-context-runtime-id current))))
        (funcall function)
      (let* ((operation-id (let ((n (1+ (or (etaf-runtime-ext-get runtime 'next-operation-id) 0))))
                             (etaf-runtime-ext-put runtime 'next-operation-id n)
                             n))
             (revision (etaf-runtime-rev runtime))
             (started (float-time))
             (gc-count gcs-done)
             (gc-time gc-elapsed)
             (status 'error)
             (context (etaf--observer-context-create
                       :sink observer :operation-id operation-id
                       :runtime-id (etaf-runtime-mount-id runtime)
                       :buffer-name (buffer-name (etaf-runtime-buffer runtime))
                       :diagnostic (lambda (diagnostic)
                                     (let ((c (plist-get diagnostic :condition)))
                                       (etaf--warn-error
                                        'observer
                                        (if (and (consp c) (symbolp (car c))
                                                 (get (car c) 'error-conditions))
                                            c
                                          (list 'error (format "%s: %S"
                                                               (plist-get diagnostic :kind) c)))))
                                     (push diagnostic (etaf-runtime-errors runtime))))))
        (unwind-protect
            (etaf--observer-call-with-context
             context
             (lambda ()
               (condition-case err
                   (prog1 (funcall function) (setq status 'success))
                 (quit (setq status 'quit) (signal (car err) (cdr err))))))
          (etaf--observer-call-with-context
           context
           (lambda ()
             (etaf-observer-emit
              (list :provider 'etaf :stage 'runtime-operation
                    :kind kind :label (copy-sequence label) :status status
                    :revision-before revision
                    :revision-after (etaf-runtime-rev runtime)
                    :duration-ms (max 0.0 (* 1000.0 (- (float-time) started)))
                    :gc-count (- gcs-done gc-count)
                    :gc-duration-ms (max 0.0 (* 1000.0 (- gc-elapsed gc-time))))))))))))

;;;###autoload
(defun etaf-runtime-call-operation (runtime kind label function)
  "Call FUNCTION as one observed RUNTIME operation KIND with string LABEL.
Nested calls for one Runtime join the active operation.  Return FUNCTION's
result and re-signal its error."
  (unless (and (etaf-runtime-p runtime) (etaf-runtime-mounted-p runtime))
    (signal 'etaf-runtime-error (list "ETAF runtime is not mounted")))
  (unless (and (symbolp kind) kind)
    (signal 'wrong-type-argument (list 'symbolp kind)))
  (unless (stringp label)
    (signal 'wrong-type-argument (list 'stringp label)))
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (etaf--runtime-run-operation runtime kind label function))

;;;###autoload
(defun etaf-runtime-event-begin (runtime)
  "Enter one logical event batch for mounted RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-runtime-ext-put runtime 'event-depth
                        (1+ (or (etaf-runtime-ext-get runtime 'event-depth) 0)))
  runtime)

;;;###autoload
(defun etaf-runtime-event-end (runtime)
  "Leave RUNTIME's logical event batch."
  (when (etaf-runtime-p runtime)
    (etaf-runtime-ext-put runtime 'event-depth
                          (max 0 (1- (or (etaf-runtime-ext-get runtime 'event-depth) 0)))))
  runtime)

;;;###autoload
(defun etaf-runtime-set-input-finisher (runtime finisher)
  "Set mounted RUNTIME's native input session FINISHER, a function or nil.
FINISHER receives RUNTIME and runs before a press on another Host."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (or (null finisher) (functionp finisher))
    (signal 'wrong-type-argument (list 'functionp finisher)))
  (setf (etaf-runtime-input-finisher runtime) finisher))

;;;; Viewport

;;;###autoload
(defun etaf-runtime-viewport (&optional runtime)
  "Return mounted RUNTIME's viewport as (WIDTH . HEIGHT) in pixels and lines.
A reactive reader, such as a render or computed, depends on the viewport and
reruns after it changes."
  (let* ((runtime (etaf-runtime-require-mounted runtime))
         (buffer (etaf-runtime-buffer runtime))
         ;; The first render runs before its tree is mounted, so it reads
         ;; the viewport the mount is about to take.
         (viewport (or (ebox-mount-viewport buffer)
                       (let ((fixed (etaf-runtime-ext-get runtime 'fixed-viewport)))
                         (ebox-viewport-measure buffer (car fixed) (cdr fixed)))))
         (cell (or (etaf-runtime-viewport-ref runtime)
                   (setf (etaf-runtime-viewport-ref runtime)
                         (etaf--ref-create :value viewport :test #'equal
                                           :name "viewport")))))
    (etaf-value cell)
    viewport))

;;;###autoload
(defun etaf-runtime-window-viewport (&optional runtime)
  "Return RUNTIME's display-window viewport as (WIDTH . HEIGHT).
WIDTH is the width the window offers to a mounted tree: pixels on a
graphical frame, character cells on a text terminal.  HEIGHT is its body
height in lines.  RUNTIME defaults to the Runtime in the current buffer.
Nil when no window displays RUNTIME's buffer; read
`etaf-runtime-viewport' for the canvas size instead.  A non-mounted
Runtime signals `etaf-runtime-error'."
  (let* ((runtime (etaf-runtime-require-mounted runtime))
         (window (get-buffer-window (etaf-runtime-buffer runtime) t)))
    (when (window-live-p window)
      (cons (ebox-viewport-window-width window)
            (window-body-height window)))))

(defun etaf--runtime-viewport-changed (buffer)
  "Publish BUFFER's new viewport to readers of its Runtime's viewport."
  (when-let* ((runtime (etaf-runtime-for-buffer buffer))
              (cell (etaf-runtime-viewport-ref runtime)))
    (let ((etaf--in-viewport-prepare t))
      (etaf-set-value cell (ebox-mount-viewport buffer)))))

(add-hook 'ebox-viewport-prepare-functions #'etaf--runtime-viewport-changed)

;;;###autoload
(defun etaf-image-kitty-available-p (&optional frame)
  "Return a capability plist when FRAME supports Kitty terminal graphics.
FRAME defaults to the selected frame.  Return nil in batch sessions, on
graphical frames, or when FRAME's terminal does not support Kitty Unicode
placeholder graphics.  When non-nil, the plist contains `:cell-width',
`:cell-height' (pixel dimensions of one terminal cell) and `:local'."
  (ebox-image-kitty-available-p frame))

;;;###autoload
(defun etaf-image-kitty-stream-create (columns rows &optional frame)
  "Create a Kitty virtual placement stream for COLUMNS by ROWS cells on FRAME.
Return an opaque stream handle or nil when Kitty terminal graphics are
unavailable on FRAME."
  (ebox-image-kitty-stream-create columns rows frame))

;;;###autoload
(defun etaf-image-kitty-stream-grid (stream)
  "Return an owned Unicode placeholder grid string for Kitty STREAM."
  (ebox-image-kitty-stream-grid stream))

;;;###autoload
(defun etaf-image-kitty-stream-present (stream bytes width height &optional format)
  "Present one frame of BYTES (WIDTH by HEIGHT, optional FORMAT) into STREAM.
FORMAT is `rgb24', `rgba32', `png', or file-backed `rgb24-file',
`rgba32-file', or `png-file'."
  (ebox-image-kitty-stream-present stream bytes width height format))

;;;###autoload
(defun etaf-image-kitty-stream-destroy (stream)
  "Destroy Kitty STREAM and release its image resources on its terminal."
  (ebox-image-kitty-stream-destroy stream))

;;;###autoload
(defun etaf-display-capabilities (&optional frame-or-runtime)
  "Return unified display capability facts for FRAME-OR-RUNTIME as a fresh plist."
  (let* ((runtime (cond
                   ((etaf-runtime-p frame-or-runtime)
                    (etaf-runtime-require-mounted frame-or-runtime))
                   ((framep frame-or-runtime) nil)
                   (t (let ((rt (or (etaf-current-runtime)
                                    (etaf-runtime-for-buffer (current-buffer)))))
                        (and rt (etaf-runtime-mounted-p rt) rt)))))
         (buffer (and runtime (etaf-runtime-buffer runtime)))
         (win (and buffer (buffer-live-p buffer)
                   (or (let ((sel (selected-window)))
                         (and (window-live-p sel) (eq (window-buffer sel) buffer) sel))
                       (get-buffer-window buffer t))))
         (frame (cond
                 ((framep frame-or-runtime) frame-or-runtime)
                 ((and win (window-live-p win)) (window-frame win))
                 (t (selected-frame))))
         (metrics (when runtime (etaf-display-metrics runtime)))
         (graphic (and (frame-live-p frame) (display-graphic-p frame) t))
         (gpu (and graphic
                   (let ((orig-buf (and buffer (buffer-live-p buffer) buffer))
                         (drv (gethash 'gpu etaf--renderers)))
                     (cond
                      ((and drv (functionp (plist-get drv :available-p)))
                       (funcall (plist-get drv :available-p) orig-buf))
                      (t
                       (and (or (featurep 'egfx) (require 'egfx nil t))
                            (fboundp 'egfx-available-p)
                            (egfx-available-p 'gpu frame)))))
                   t))
         (kitty (and (not graphic)
                     (frame-live-p frame)
                     (ebox-image-kitty-available-p frame)))
         (tier (cond (gpu 'gpu)
                     (graphic 'graphic)
                     (kitty 'kitty)
                     (t 'tty)))
         (cell-w (cond
                  (graphic
                   (max 1 (or (and metrics (plist-get metrics :char-width))
                              (frame-char-width frame)
                              8)))
                  (kitty
                   (max 1 (or (plist-get kitty :cell-width) 9)))
                  (t 8)))
         (cell-h (cond
                  (graphic
                   (max 1 (or (and metrics (plist-get metrics :line-height))
                              (frame-char-height frame)
                              16)))
                  (kitty
                   (max 1 (or (plist-get kitty :cell-height) 18)))
                  (t 16)))
         (ascent (if graphic
                     (or (and metrics (plist-get metrics :ascent)) 82)
                   100))
         (density (cond
                   (graphic
                    (if (fboundp 'frame-scale-factor)
                        (max 1 (round (or (frame-scale-factor frame) 1)))
                      1))
                   (kitty
                    ;; Terminals reporting logical points (e.g. iTerm2 CSI 14t)
                    ;; report ~8x18; double device pixels for crisp HiDPI art.
                    (if (< cell-w 12) 2 1))
                   (t 1))))
    (list :tier tier
          :graphic graphic
          :gpu (and gpu t)
          :kitty (and kitty t)
          :pixels (and (or graphic kitty) t)
          :pixel-stream (and (or gpu
                                 (and graphic (image-type-available-p 'png))
                                 kitty)
                             t)
          :svg (and graphic (image-type-available-p 'svg) t)
          :child-frame (and graphic t)
          :cell-width cell-w
          :cell-height cell-h
          :ascent ascent
          :density density
          :local (if kitty (and (plist-get kitty :local) t) t))))

(defun etaf-display-metrics (&optional runtime)
  "Return RUNTIME's effective default-face metrics as a fresh plist.
The keys :char-width and :line-height are positive pixel sizes and :ascent
is an image ascent percentage.  RUNTIME defaults to the current Component
or buffer Runtime; an unmounted Runtime signals `etaf-runtime-error'.
A reactive read reruns after settled buffer text scaling, even with a fixed
viewport.  Image producers can repartition rows without remounting state."
  (let* ((runtime (etaf-runtime-require-mounted runtime))
         (metrics (ebox-display-metrics (etaf-runtime-buffer runtime)))
         (cell (or (etaf-runtime-display-ref runtime)
                   (setf (etaf-runtime-display-ref runtime)
                         (etaf--ref-create :value metrics :test #'equal
                                           :name "display-metrics")))))
    (etaf-value cell)
    (copy-sequence metrics)))

(defun etaf--runtime-display-changed (buffer)
  "Publish BUFFER's settled display metrics and viewport in one batch."
  (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
    (etaf-batch
      (when-let* ((cell (etaf-runtime-display-ref runtime)))
        (etaf-set-value cell (ebox-display-metrics buffer)))
      (etaf--runtime-viewport-changed buffer))))

(add-hook 'ebox-display-change-functions #'etaf--runtime-display-changed)

;;;###autoload
(defun etaf-runtime-refit (runtime viewport-width &optional viewport-height)
  "Fix RUNTIME's viewport to VIEWPORT-WIDTH pixels and VIEWPORT-HEIGHT lines.
A nil dimension follows the displaying window.  Return non-nil when the
layout changed.  A native input session does not delay the refit; it applies
immediately like any other refit."
  (let ((runtime (etaf-runtime-require-mounted runtime)))
    (when (and viewport-width
               (not (and (numberp viewport-width) (> viewport-width 0))))
      (signal 'wrong-type-argument (list 'numberp viewport-width)))
    (when (and viewport-height
               (not (and (numberp viewport-height) (> viewport-height 0))))
      (signal 'wrong-type-argument (list 'numberp viewport-height)))
    (etaf--assert-not-rendering 'runtime-refit)
    (etaf-runtime-ext-put runtime 'fixed-viewport (cons viewport-width viewport-height))
    (etaf--runtime-relayout runtime viewport-width viewport-height)))

(defun etaf--runtime-relayout (runtime width height)
  "Relayout RUNTIME for viewport WIDTH and HEIGHT as an observed operation.
Nil WIDTH and HEIGHT follow the displaying window.  Return non-nil when the
layout changed, which advances the revision."
  (etaf--runtime-run-operation
   runtime 'refit "refit"
   (lambda ()
     (when (ebox-mount-set-viewport (etaf-runtime-buffer runtime) width height)
       (cl-incf (etaf-runtime-rev runtime))
       (when (etaf-runtime-ext-get runtime 'sticky)
         (etaf--sticky-refresh runtime))
       t))))

;;;###autoload
(defun etaf-refit (&optional runtime window)
  "Relayout RUNTIME for WINDOW's current size; return the viewport or nil.
RUNTIME defaults to the current buffer's Runtime and WINDOW to a window
showing it.  Mounted Runtimes follow window resizes automatically."
  (let* ((runtime (or runtime (etaf-runtime-for-buffer (current-buffer))))
         (buffer (and (etaf-runtime-p runtime) (etaf-runtime-buffer runtime)))
         (window (or window (and (buffer-live-p buffer) (get-buffer-window buffer t)))))
    (when (and (etaf-runtime-p runtime) (etaf-runtime-mounted-p runtime)
               (window-live-p window))
      (etaf-runtime-ext-put runtime 'fixed-viewport (cons nil nil))
      (etaf--runtime-relayout runtime nil nil)
      (ebox-mount-viewport buffer))))

;;;###autoload
(defun etaf-transient-space-borrowed-p (window committed-rows)
  "Return non-nil when transient UI borrows lines from WINDOW.
COMMITTED-ROWS is the body height WINDOW's caller last laid out for.  The
minibuffer and the echo area keep one body line at rest; while one of them
is taller (an active completion session, a wrapped prompt or message) its
extra lines are borrowed from the display windows.  While they are and
WINDOW is shorter than COMMITTED-ROWS, a caller that laid out for
COMMITTED-ROWS keeps that layout instead of recomputing one for the
borrowed height.  Growth, a nil commitment and a shorter window with no
transient UI are real geometry, so they return nil and the caller follows
the window."
  (and (window-live-p window)
       (integerp committed-rows)
       (< (window-body-height window) committed-rows)
       (let* ((frame (window-frame window))
              (minibuffer (and (frame-live-p frame) (minibuffer-window frame))))
         (and (window-live-p minibuffer)
              (> (window-body-height minibuffer) 1)))))

(provide 'etaf-runtime)
;;; etaf-runtime.el ends here
