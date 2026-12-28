;;; etaf-devtools-model.el --- Reactive session state for etaf-devtools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Owns the reactive state of one `etaf-devtools' session: attached target
;; Runtime, active tab, tree mode/search/expansion, selected Component/Host
;; snapshots, live ref editing draft, flush history ring, performance recorder
;; flag and diagnostics log.  Views read refs and never perform side effects.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-devtools-core)
(require 'etaf-devtools-overlay)
(require 'etaf-devtools-target)

(cl-defstruct (etaf-devtools-session
               (:constructor etaf-devtools--session-make))
  "Reactive state container for one `etaf-devtools' instance."
  target-ref
  targets-ref
  pinned-ref
  dock-ref
  tab-ref
  narrow-detail-ref
  tree-mode-ref
  search-ref
  expanded-ref
  tree-ref
  selected-kind-ref
  selected-id-ref
  host-snap-ref
  comp-snap-ref
  style-only-specified-ref
  edit-binding-ref
  edit-draft-ref
  edit-error-ref
  highlight-ref
  picker-active-ref
  recording-ref
  flush-history-ref
  perf-ops-ref
  focus-snap-ref
  logs-ref
  viewport-preset-ref
  status-msg-ref
  listener
  refresh-timer
  window-hook
  on-inspect
  on-toggle-dock
  host-buffer
  dirty-p
  flat-rows-cache
  perf-cleared-ids
  alive-p)

(defun etaf-devtools--session-inspect (session &optional target)
  "Invoke SESSION's registered inspect callback on TARGET when available."
  (when-let* ((fn (etaf-devtools-session-on-inspect session)))
    (funcall fn target)))

(defun etaf-devtools--session-toggle-dock (session)
  "Invoke SESSION's registered dock-toggle callback when available."
  (when-let* ((fn (etaf-devtools-session-on-toggle-dock session)))
    (funcall fn)))

(defun etaf-devtools--node-uid (kind id)
  "Return stable composite key `(KIND . ID)' for tree expansion/selection."
  (cons kind id))

(defun etaf-devtools--log-push (session level message)
  "Append a formatted log row to SESSION's diagnostics log."
  (let* ((now (format-time-string "%H:%M:%S"))
         (entry (list :time now :level level :message message))
         (cur (etaf-value (etaf-devtools-session-logs-ref session)))
         (next (cons entry (if (>= (length cur) 120)
                               (cl-subseq cur 0 119)
                             cur))))
    (etaf-set-value (etaf-devtools-session-logs-ref session) next)))

(defun etaf-devtools--expand-walk (nodes d limit table)
  "Populate TABLE with node UIDs from NODES while depth D is below LIMIT."
  (when (< d limit)
    (dolist (node nodes)
      (when (plist-get node :children)
        (puthash (etaf-devtools--node-uid
                  (plist-get node :kind)
                  (plist-get node :id))
                 t table)
        (etaf-devtools--expand-walk
         (plist-get node :children) (1+ d) limit table)))))

(defun etaf-devtools--expand-default (tree depth)
  "Build hash-table of initially expanded node UIDs up to DEPTH."
  (let ((table (make-hash-table :test #'equal)))
    (etaf-devtools--expand-walk tree 0 depth table)
    table))

(defun etaf-devtools--first-host-id (tree)
  "Return first Host `:id' in TREE in document order, or nil."
  (cl-loop for node in tree
           for hit = (if (eq (plist-get node :kind) 'host)
                         (plist-get node :id)
                       (etaf-devtools--first-host-id
                        (plist-get node :children)))
           when hit return hit))

(defun etaf-devtools--first-node (tree mode)
  "Return first selectable `(KIND . ID)' in TREE for MODE.
Prefers the first Component so Styles and State both populate immediately."
  (or (cl-loop for node in tree
               for kind = (plist-get node :kind)
               for hit = (if (eq kind 'component)
                             (cons kind (plist-get node :id))
                           (etaf-devtools--first-node
                            (plist-get node :children) 'components))
               when hit return hit)
      (when (eq mode 'full)
        (when-let* ((hid (etaf-devtools--first-host-id tree)))
          (cons 'host hid)))))

(defun etaf-devtools--find-in-tree (tree kind id)
  "Find node plist matching KIND and ID inside TREE."
  (cl-loop for node in tree
           for hit = (if (and (eq (plist-get node :kind) kind)
                              (eql (plist-get node :id) id))
                         node
                       (etaf-devtools--find-in-tree
                        (plist-get node :children) kind id))
           when hit return hit))

(defun etaf-devtools--ancestors-walk (nodes path target-kind target-id)
  "Walk NODES carrying PATH to locate TARGET-KIND and TARGET-ID."
  (cl-loop for node in nodes
           for uid = (etaf-devtools--node-uid
                      (plist-get node :kind)
                      (plist-get node :id))
           for hit = (if (and (eq (plist-get node :kind) target-kind)
                              (eql (plist-get node :id) target-id))
                         (nreverse path)
                       (etaf-devtools--ancestors-walk
                        (plist-get node :children) (cons uid path)
                        target-kind target-id))
           when hit return hit))

(defun etaf-devtools--ancestors-of (tree target-kind target-id)
  "Return list of ancestor UIDs from root down to TARGET-KIND/TARGET-ID."
  (etaf-devtools--ancestors-walk tree nil target-kind target-id))

(defun etaf-devtools--session-visible-p (session)
  "Return non-nil when SESSION's host buffer is visible in a live window."
  (let* ((hbuf (etaf-devtools-session-host-buffer session))
         (win (and (buffer-live-p hbuf) (get-buffer-window hbuf t))))
    (and (window-live-p win)
         (let ((fr (window-frame win)))
           (and (frame-live-p fr) (frame-visible-p fr) t)))))

(defun etaf-devtools--target-default-bg (rt)
  "Return effective default background hex colour of mounted RT's buffer."
  (let ((buf (and rt (etaf-runtime-buffer rt))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let* ((win (get-buffer-window buf t))
               (fr (if (window-live-p win) (window-frame win) (selected-frame)))
               (remap (alist-get 'default face-remapping-alist))
               (remap-bg nil))
          (when remap
            (dolist (spec (if (and (listp remap) (keywordp (car remap)))
                              (list remap)
                            remap))
              (when (and (null remap-bg) (listp spec) (keywordp (car spec)))
                (setq remap-bg
                      (etaf-devtools--valid-color
                       (plist-get spec :background))))))
          (or remap-bg
              (etaf-devtools--face-color 'default :background fr)))))))

(defun etaf-devtools--resolve-effective-bg (rt tree host-id host-snap)
  "Resolve opaque background hex for HOST-ID walking ancestors in TREE."
  (or (etaf-devtools--valid-color
       (plist-get (plist-get (plist-get host-snap :style) :values)
                  :background-color))
      (when (and rt (etaf-runtime-mounted-p rt) tree (integerp host-id))
        (cl-loop for uid in (nreverse
                             (copy-sequence
                              (etaf-devtools--ancestors-of tree 'host host-id)))
                 when (eq (car uid) 'host)
                 for anc = (etaf-runtime-inspect-host rt (cdr uid))
                 for bg = (etaf-devtools--valid-color
                           (plist-get (plist-get (plist-get anc :style) :values)
                                      :background-color))
                 when bg return bg))
      (etaf-devtools--target-default-bg rt)))

(defun etaf-devtools--refresh-selection-snaps (session &optional highlight)
  "Recompute Host and Component inspection snapshots for SESSION's selection."
  (let ((rt (etaf-value (etaf-devtools-session-target-ref session)))
        (tree (etaf-value (etaf-devtools-session-tree-ref session)))
        (kind (etaf-value (etaf-devtools-session-selected-kind-ref session)))
        (id (etaf-value (etaf-devtools-session-selected-id-ref session))))
    (if (not (and rt (etaf-runtime-mounted-p rt) (integerp id)))
        (progn
          (etaf-set-value (etaf-devtools-session-host-snap-ref session) nil)
          (etaf-set-value (etaf-devtools-session-comp-snap-ref session) nil)
          (when highlight (etaf-devtools--overlay-clear-selection session)))
      (let ((host-snap nil)
            (comp-snap nil)
            (hl-host-id nil))
        (pcase kind
          ('host
           (setq host-snap (etaf-runtime-inspect-host rt id)
                 hl-host-id id)
           (let ((cid (plist-get host-snap :owner-component-id)))
             (when (integerp cid)
               (setq comp-snap (etaf-runtime-inspect-component rt cid)))))
          ('component
           (setq comp-snap (etaf-runtime-inspect-component rt id))
           (let ((root-id (car (plist-get comp-snap :root-host-ids))))
             (when (integerp root-id)
               (setq host-snap (etaf-runtime-inspect-host rt root-id)
                     hl-host-id root-id)))))
        (when host-snap
          (let ((eff-bg (etaf-devtools--resolve-effective-bg
                         rt tree hl-host-id host-snap)))
            (setq host-snap (plist-put (copy-sequence host-snap)
                                       :effective-bg eff-bg))))
        (etaf-set-value (etaf-devtools-session-host-snap-ref session) host-snap)
        (etaf-set-value (etaf-devtools-session-comp-snap-ref session) comp-snap)
        (when highlight
          (if hl-host-id
              (etaf-devtools--overlay-highlight-host rt hl-host-id nil session)
            (etaf-devtools--overlay-clear-selection session)))))))

(defun etaf-devtools--refresh-focus (session)
  "Refresh focus, regions and key-scope diagnostics snapshot for SESSION."
  (let ((rt (etaf-value (etaf-devtools-session-target-ref session))))
    (etaf-set-value
     (etaf-devtools-session-focus-snap-ref session)
     (when (and rt (etaf-runtime-mounted-p rt))
       (etaf-runtime-inspect-focus rt)))))

(defun etaf-devtools--refresh-perf (session)
  "Refresh `etaf-performance-records' snapshot for SESSION."
  (let* ((rt (etaf-value (etaf-devtools-session-target-ref session)))
         (buf (and rt (etaf-runtime-buffer rt)))
         (bname (and (buffer-live-p buf) (buffer-name buf)))
         (cleared (etaf-devtools-session-perf-cleared-ids session))
         (all (etaf-performance-records))
         (by-buf (if (and bname all)
                     (cl-remove-if-not
                      (lambda (op)
                        (equal (etaf-performance-operation-buffer-name op)
                               bname))
                      all)
                   all))
         (filtered (if (and (hash-table-p cleared)
                            (> (hash-table-count cleared) 0))
                       (cl-remove-if
                        (lambda (op)
                          (gethash (etaf-performance-operation-id op) cleared))
                        by-buf)
                     by-buf)))
    (etaf-set-value (etaf-devtools-session-perf-ops-ref session)
                    (cl-subseq filtered 0 (min 50 (length filtered))))))

(defun etaf-devtools--session-clear-perf (session)
  "Clear Flush history and hide current performance ops for SESSION only."
  (let* ((rt (etaf-value (etaf-devtools-session-target-ref session)))
         (buf (and rt (etaf-runtime-buffer rt)))
         (bname (and (buffer-live-p buf) (buffer-name buf)))
         (cleared (or (etaf-devtools-session-perf-cleared-ids session)
                      (let ((ht (make-hash-table :test #'eql)))
                        (setf (etaf-devtools-session-perf-cleared-ids session) ht)
                        ht))))
    (dolist (op (etaf-performance-records))
      (when (or (null bname)
                (equal (etaf-performance-operation-buffer-name op) bname))
        (puthash (etaf-performance-operation-id op) t cleared)))
    (etaf-batch
     (etaf-set-value (etaf-devtools-session-flush-history-ref session) nil)
     (etaf-set-value (etaf-devtools-session-perf-ops-ref session) nil))))

(defun etaf-devtools--stop-recording-on (rt)
  "Stop `etaf-performance' recorder on RT when RT is a mounted Runtime."
  (when (and (recordp rt) (eq (type-of rt) 'etaf-runtime)
             (etaf-runtime-mounted-p rt))
    (etaf-performance-stop rt)))

(defun etaf-devtools--revert-simulated-viewport (session &optional runtime)
  "Revert any simulated QA viewport preset on RUNTIME (or SESSION's target)."
  (let ((rt (or runtime (etaf-value (etaf-devtools-session-target-ref session))))
        (preset (etaf-value (etaf-devtools-session-viewport-preset-ref session))))
    (when (and (not (eq preset 'auto))
               (recordp rt) (eq (type-of rt) 'etaf-runtime)
               (etaf-runtime-mounted-p rt))
      (condition-case err
          (etaf-runtime-refit rt nil nil)
        (etaf-runtime-error
         (display-warning
          'etaf-devtools
          (format "Failed to revert viewport: %s" (error-message-string err))
          :warning))))))

(defun etaf-devtools--clear-session-target (session)
  "Clear inspected tree and snapshots when SESSION has no active target."
  (etaf-set-value (etaf-devtools-session-tree-ref session) nil)
  (etaf-set-value (etaf-devtools-session-host-snap-ref session) nil)
  (etaf-set-value (etaf-devtools-session-comp-snap-ref session) nil)
  (etaf-set-value (etaf-devtools-session-focus-snap-ref session) nil)
  (etaf-set-value (etaf-devtools-session-highlight-ref session) nil)
  (etaf-devtools--overlay-clear-selection session))

(defun etaf-devtools--populate-session-target (session rt highlight)
  "Populate SESSION tree, selection, focus, and perf snapshots from live RT."
  (let* ((tree (etaf-runtime-inspect-tree rt))
         (exp (etaf-value (etaf-devtools-session-expanded-ref session))))
    (when (or (not (hash-table-p exp)) (= (hash-table-count exp) 0))
      (setq exp (etaf-devtools--expand-default tree 3))
      (etaf-set-value (etaf-devtools-session-expanded-ref session) exp))
    (etaf-set-value (etaf-devtools-session-tree-ref session) tree)
    (etaf-set-value (etaf-devtools-session-highlight-ref session)
                    (etaf-devtools--highlight-enabled-p rt))
    (let ((sk (etaf-value (etaf-devtools-session-selected-kind-ref session)))
          (sid (etaf-value (etaf-devtools-session-selected-id-ref session))))
      (unless (and sk sid (etaf-devtools--find-in-tree tree sk sid))
        (when-let* ((first (etaf-devtools--first-node
                            tree (etaf-value
                                  (etaf-devtools-session-tree-mode-ref
                                   session)))))
          (etaf-set-value
           (etaf-devtools-session-selected-kind-ref session) (car first))
          (etaf-set-value
           (etaf-devtools-session-selected-id-ref session) (cdr first)))))
    (etaf-devtools--refresh-selection-snaps session highlight)
    (when (eq (etaf-value (etaf-devtools-session-tab-ref session)) 'keys)
      (etaf-devtools--refresh-focus session))
    (when (eq (etaf-value (etaf-devtools-session-tab-ref session)) 'perf)
      (etaf-devtools--refresh-perf session))))

(defun etaf-devtools--refresh-target (session &optional highlight)
  "Refresh tree, selection snapshots and active tab diagnostics for SESSION."
  (when (etaf-devtools-session-alive-p session)
    (setf (etaf-devtools-session-dirty-p session) nil)
    (let* ((candidates (etaf-devtools--candidate-runtimes))
           (cur (etaf-value (etaf-devtools-session-target-ref session)))
           (live (and cur (etaf-runtime-mounted-p cur)
                      (memq cur candidates) cur))
           (rt (or live (car candidates))))
      (unless (eq rt cur)
        (when (etaf-value (etaf-devtools-session-recording-ref session))
          (etaf-devtools--stop-recording-on cur))
        (etaf-devtools--revert-simulated-viewport session cur))
      (etaf-batch
       (etaf-set-value (etaf-devtools-session-targets-ref session) candidates)
       (unless (eq rt cur)
         (etaf-set-value (etaf-devtools-session-target-ref session) rt)
         (etaf-set-value (etaf-devtools-session-selected-kind-ref session) nil)
         (etaf-set-value (etaf-devtools-session-selected-id-ref session) nil)
         (etaf-set-value (etaf-devtools-session-edit-binding-ref session) nil)
         (etaf-set-value (etaf-devtools-session-edit-error-ref session) nil)
         (etaf-set-value (etaf-devtools-session-viewport-preset-ref session) 'auto)
         (etaf-set-value (etaf-devtools-session-recording-ref session) nil))
       (if (not (and rt (etaf-runtime-mounted-p rt)))
           (etaf-devtools--clear-session-target session)
         (etaf-devtools--populate-session-target session rt highlight))))))

(defun etaf-devtools--schedule-refresh (session)
  "Debounced refresh of SESSION after target commits or flushes."
  (when (etaf-devtools-session-alive-p session)
    (when (timerp (etaf-devtools-session-refresh-timer session))
      (cancel-timer (etaf-devtools-session-refresh-timer session)))
    (setf (etaf-devtools-session-refresh-timer session)
          (run-with-timer
           0.05 nil
           (lambda ()
             (when (etaf-devtools-session-alive-p session)
               (setf (etaf-devtools-session-refresh-timer session) nil)
               (if (etaf-devtools--session-visible-p session)
                   (etaf-devtools--refresh-target session t)
                 (setf (etaf-devtools-session-dirty-p session) t))))))))

(defun etaf-devtools--session-select-node
    (session kind id &optional expand-ancestors enter-detail)
  "Select node KIND/ID in SESSION, expanding ancestors and updating overlays."
  (let ((tree (etaf-value (etaf-devtools-session-tree-ref session))))
    (when (and expand-ancestors tree)
      (let* ((old (etaf-value (etaf-devtools-session-expanded-ref session)))
             (next (if (hash-table-p old) (copy-hash-table old)
                     (make-hash-table :test #'equal))))
        (dolist (uid (etaf-devtools--ancestors-of tree kind id))
          (puthash uid t next))
        (etaf-set-value (etaf-devtools-session-expanded-ref session) next))))
  (etaf-batch
   (etaf-set-value (etaf-devtools-session-selected-kind-ref session) kind)
   (etaf-set-value (etaf-devtools-session-selected-id-ref session) id)
   (etaf-set-value (etaf-devtools-session-edit-binding-ref session) nil)
   (etaf-set-value (etaf-devtools-session-edit-error-ref session) nil)
   (when enter-detail
     (etaf-set-value (etaf-devtools-session-narrow-detail-ref session) t))
   (etaf-devtools--refresh-selection-snaps session t)))

(defun etaf-devtools--session-toggle-expand (session kind id)
  "Toggle expanded state of node KIND/ID in SESSION."
  (let* ((uid (etaf-devtools--node-uid kind id))
         (old (etaf-value (etaf-devtools-session-expanded-ref session)))
         (next (if (hash-table-p old) (copy-hash-table old)
                 (make-hash-table :test #'equal))))
    (if (gethash uid next)
        (remhash uid next)
      (puthash uid t next))
    (etaf-set-value (etaf-devtools-session-expanded-ref session) next)))

(defun etaf-devtools--session-set-target (session runtime &optional pin)
  "Attach SESSION to RUNTIME and refresh snapshots."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (not (etaf-devtools--own-runtime-p runtime)))
    (let ((old-rt (etaf-value (etaf-devtools-session-target-ref session))))
      (unless (eq old-rt runtime)
        (etaf-devtools--session-stop-recording session)
        (etaf-devtools--revert-simulated-viewport session old-rt)))
    (etaf-batch
     (etaf-set-value (etaf-devtools-session-target-ref session) runtime)
     (when pin (etaf-set-value (etaf-devtools-session-pinned-ref session) t))
     (etaf-set-value (etaf-devtools-session-expanded-ref session)
                     (make-hash-table :test #'equal))
     (etaf-set-value (etaf-devtools-session-selected-kind-ref session) nil)
     (etaf-set-value (etaf-devtools-session-selected-id-ref session) nil)
     (etaf-set-value (etaf-devtools-session-viewport-preset-ref session) 'auto))
    (etaf-devtools--log-push
     session 'info
     (format "附着目标 %s" (etaf-devtools--runtime-label runtime)))
    (etaf-devtools--refresh-target session t)))

(defun etaf-devtools--session-start-recording (session)
  "Attach `etaf-performance' recorder to SESSION's target Runtime."
  (let ((rt (etaf-value (etaf-devtools-session-target-ref session))))
    (if (not (and rt (etaf-runtime-mounted-p rt)))
        (etaf-set-value (etaf-devtools-session-status-msg-ref session)
                        "没有可录制的目标 Runtime")
      (condition-case err
          (progn
            (etaf-performance-start rt)
            (etaf-set-value (etaf-devtools-session-recording-ref session) t)
            (etaf-set-value (etaf-devtools-session-status-msg-ref session)
                            "正在录制性能阶段...")
            (etaf-devtools--log-push
             session 'info "开启 etaf-performance 深度录制"))
        (error
         (let ((msg (format "无法录制: %s" (error-message-string err))))
           (etaf-set-value (etaf-devtools-session-status-msg-ref session) msg)
           (etaf-devtools--log-push session 'warn msg)))))))

(defun etaf-devtools--session-stop-recording (session)
  "Detach `etaf-performance' recorder from SESSION's target Runtime."
  (when (etaf-value (etaf-devtools-session-recording-ref session))
    (let ((rt (etaf-value (etaf-devtools-session-target-ref session))))
      (when (and (recordp rt) (eq (type-of rt) 'etaf-runtime)
                 (etaf-runtime-mounted-p rt))
        (etaf-performance-stop rt))
      (etaf-set-value (etaf-devtools-session-recording-ref session) nil)
      (etaf-devtools--refresh-perf session)
      (etaf-set-value (etaf-devtools-session-status-msg-ref session)
                      "已停止录制")
      (etaf-devtools--log-push session 'info "停止性能录制"))))

(defun etaf-devtools--session-toggle-recording (session)
  "Toggle `etaf-performance' recording on SESSION's target Runtime."
  (if (etaf-value (etaf-devtools-session-recording-ref session))
      (etaf-devtools--session-stop-recording session)
    (etaf-devtools--session-start-recording session)))

(defun etaf-devtools--session-begin-edit-binding
    (session binding-name current-preview)
  "Start in-place editing of writable ref BINDING-NAME in SESSION."
  (etaf-batch
   (etaf-set-value (etaf-devtools-session-edit-binding-ref session)
                   binding-name)
   (etaf-set-value (etaf-devtools-session-edit-draft-ref session)
                   (or current-preview ""))
   (etaf-set-value (etaf-devtools-session-edit-error-ref session) nil)))

(defun etaf-devtools--session-cancel-edit-binding (session)
  "Cancel active binding edit in SESSION."
  (etaf-batch
   (etaf-set-value (etaf-devtools-session-edit-binding-ref session) nil)
   (etaf-set-value (etaf-devtools-session-edit-error-ref session) nil)))

(defun etaf-devtools--session-commit-edit-binding
    (session &optional explicit-value has-explicit)
  "Commit edited binding value to target Component instance in SESSION."
  (let ((rt (etaf-value (etaf-devtools-session-target-ref session)))
        (comp (etaf-value (etaf-devtools-session-comp-snap-ref session)))
        (bname (etaf-value (etaf-devtools-session-edit-binding-ref session))))
    (when (and rt (etaf-runtime-mounted-p rt) comp bname)
      (condition-case err
          (let ((val (if has-explicit
                         explicit-value
                       (etaf-devtools--parse-lisp-input
                        (etaf-value
                         (etaf-devtools-session-edit-draft-ref session))))))
            (etaf-runtime-set-component-binding
             rt (plist-get comp :id) bname val)
            (etaf-batch
             (etaf-set-value
              (etaf-devtools-session-edit-binding-ref session) nil)
             (etaf-set-value
              (etaf-devtools-session-edit-error-ref session) nil)
             (etaf-set-value
              (etaf-devtools-session-status-msg-ref session)
              (format "已更新 %s = %s"
                      bname (etaf-devtools--safe-print val 40))))
            (etaf-devtools--log-push
             session 'info
             (format "修改 %s.%s = %s"
                     (plist-get comp :name) bname
                     (etaf-devtools--safe-print val 48)))
            (etaf-devtools--refresh-target session t))
        (error
         (etaf-set-value (etaf-devtools-session-edit-error-ref session)
                         (error-message-string err)))))))

(defun etaf-devtools--session-toggle-bool-binding (session bname cur-val)
  "Directly toggle boolean `etaf-ref' BNAME in SESSION's selected Component."
  (let ((rt (etaf-value (etaf-devtools-session-target-ref session)))
        (comp (etaf-value (etaf-devtools-session-comp-snap-ref session))))
    (when (and rt (etaf-runtime-mounted-p rt) comp)
      (condition-case err
          (progn
            (etaf-runtime-set-component-binding
             rt (plist-get comp :id) bname (not cur-val))
            (etaf-set-value (etaf-devtools-session-status-msg-ref session)
                            (format "已切换 %s = %S" bname (not cur-val)))
            (etaf-devtools--refresh-target session t))
        (error
         (etaf-set-value (etaf-devtools-session-edit-error-ref session)
                         (error-message-string err)))))))

(defun etaf-devtools--session-apply-viewport (session preset)
  "Apply simulated viewport PRESET to SESSION's target Runtime."
  (let ((rt (etaf-value (etaf-devtools-session-target-ref session))))
    (when (and rt (etaf-runtime-mounted-p rt))
      (condition-case err
          (progn
            (pcase preset
              ('wide (etaf-runtime-refit rt 1280 42))
              ('ordinary (etaf-runtime-refit rt 960 34))
              ('compact (etaf-runtime-refit rt 640 28))
              ('short (etaf-runtime-refit rt 960 20))
              (_ (etaf-runtime-refit rt nil nil)))
            (etaf-set-value
             (etaf-devtools-session-viewport-preset-ref session) preset)
            (etaf-set-value (etaf-devtools-session-status-msg-ref session)
                            (format "目标视口已切至 %s" preset))
            (etaf-devtools--log-push
             session 'info (format "视口预设 → %s" preset))
            (etaf-devtools--refresh-target session t))
        (error
         (etaf-set-value
          (etaf-devtools-session-status-msg-ref session)
          (format "视口切换失败: %s" (error-message-string err))))))))

(defun etaf-devtools--record-flush (session runtime summary-or-report is-commit)
  "Append or merge flush/commit metrics into SESSION's ring buffer."
  (let* ((report (if is-commit
                     (plist-get summary-or-report :update-report)
                   summary-or-report))
         (rev (or (and is-commit (plist-get summary-or-report :rev))
                  (and (etaf-runtime-mounted-p runtime)
                       (etaf-runtime-revision runtime))
                  0))
         (fnum (plist-get report :flush))
         (new-c (if is-commit
                    (or (plist-get summary-or-report :new-instances) 0)
                  0))
         (upd-c (if is-commit
                    (or (plist-get summary-or-report :updated-instances) 0)
                  0))
         (ret-c (if is-commit
                    (or (plist-get summary-or-report :retired-instances) 0)
                  0))
         (cur (etaf-value (etaf-devtools-session-flush-history-ref session)))
         (head (car cur))
         (same-flush (and head fnum (eql fnum (plist-get head :flush-num))))
         (entry (list :time (format-time-string "%H:%M:%S")
                      :rev rev
                      :flush-num fnum
                      :kind (if (or is-commit
                                    (and same-flush
                                         (eq (plist-get head :kind) 'commit)))
                                'commit 'flush)
                      :strategy (or (plist-get report :strategy)
                                    (and same-flush (plist-get head :strategy))
                                    'lines)
                      :edits (or (plist-get report :edits)
                                 (and same-flush (plist-get head :edits)) 0)
                      :lines (or (plist-get report :lines)
                                 (and same-flush (plist-get head :lines)) 0)
                      :new (if is-commit new-c
                             (if same-flush (or (plist-get head :new) 0) 0))
                      :updated (if is-commit upd-c
                                 (if same-flush
                                     (or (plist-get head :updated) 0)
                                   0))
                      :retired (if is-commit ret-c
                                 (if same-flush
                                     (or (plist-get head :retired) 0)
                                   0))))
         (cap (max 10 etaf-devtools-max-flush-history))
         (tail (if same-flush (cdr cur) cur))
         (next (cons entry (if (>= (length tail) cap)
                               (cl-subseq tail 0 (1- cap))
                             tail))))
    (etaf-set-value (etaf-devtools-session-flush-history-ref session) next)
    (when (and (not same-flush) (eq (plist-get entry :strategy) 'full))
      (etaf-devtools--log-push
       session 'warn
       (format "rev #%d 触发全量重绘 (%d 行)" rev (plist-get entry :lines))))))

(defun etaf-devtools--maybe-schedule-refresh (session)
  "Schedule debounced refresh if SESSION is visible, else mark dirty."
  (if (etaf-devtools--session-visible-p session)
      (etaf-devtools--schedule-refresh session)
    (setf (etaf-devtools-session-dirty-p session) t)))

(defun etaf-devtools--handle-runtime-event (session event runtime data)
  "Handle observed target RUNTIME EVENT with DATA for SESSION."
  (when (etaf-devtools-session-alive-p session)
    (let ((cur (etaf-value (etaf-devtools-session-target-ref session))))
      (pcase event
        ('mount
         (etaf-devtools--log-push
          session 'info
          (format "挂载 %s" (etaf-devtools--runtime-label runtime)))
         (etaf-devtools--maybe-schedule-refresh session))
        ('unmount
         (etaf-devtools--log-push
          session 'info
          (format "卸载 %s" (etaf-devtools--runtime-label runtime)))
         (when (eq runtime cur)
           (etaf-devtools--overlay-clear-selection session)
           (etaf-set-value (etaf-devtools-session-recording-ref session) nil))
         (etaf-devtools--maybe-schedule-refresh session))
        ('commit
         (when (eq runtime cur)
           (etaf-devtools--record-flush session runtime data t)
           (when (etaf-value (etaf-devtools-session-recording-ref session))
             (etaf-devtools--refresh-perf session))
           (etaf-devtools--maybe-schedule-refresh session)))
        ('flush
         (when (eq runtime cur)
           (let ((head (car (etaf-value
                             (etaf-devtools-session-flush-history-ref
                              session)))))
             (when (and data
                        (not (equal (plist-get data :flush)
                                    (and head (plist-get head :flush-num)))))
               (etaf-devtools--record-flush session runtime data nil)))
           (etaf-devtools--maybe-schedule-refresh session)))))))

(defun etaf-devtools--handle-window-change (session)
  "Auto-follow selected ETAF buffer and flush deferred snapshots when visible."
  (when (etaf-devtools-session-alive-p session)
    (when (and (etaf-devtools-session-dirty-p session)
               (etaf-devtools--session-visible-p session))
      (etaf-devtools--refresh-target session t))
    (when (and (not (etaf-value (etaf-devtools-session-pinned-ref session)))
               (not (etaf-value
                     (etaf-devtools-session-picker-active-ref session))))
      (let ((rt (etaf-runtime-for-buffer (current-buffer))))
        (when (and rt
                   (etaf-runtime-mounted-p rt)
                   (not (etaf-devtools--own-runtime-p rt))
                   (not (eq rt (etaf-value
                                (etaf-devtools-session-target-ref session)))))
          (etaf-devtools--session-set-target session rt))))))

(defun etaf-devtools--session-create (&optional initial-target dock)
  "Create and wire a live `etaf-devtools-session' for INITIAL-TARGET."
  (let* ((candidates (etaf-devtools--candidate-runtimes))
         (target (or (and initial-target
                          (etaf-runtime-mounted-p initial-target)
                          (not (etaf-devtools--own-runtime-p initial-target))
                          initial-target)
                     (car candidates)))
         (hl-init (and target (etaf-devtools--highlight-enabled-p target)))
         (session
          (etaf-devtools--session-make
           :target-ref (etaf-ref target :name 'dt-target)
           :targets-ref (etaf-ref candidates :name 'dt-targets)
           :pinned-ref (etaf-ref nil :name 'dt-pinned)
           :dock-ref (etaf-ref (or dock etaf-devtools-default-dock)
                               :name 'dt-dock)
           :tab-ref (etaf-ref 'tree :name 'dt-tab)
           :narrow-detail-ref (etaf-ref nil :name 'dt-narrow-detail)
           :tree-mode-ref (etaf-ref 'full :name 'dt-tree-mode)
           :search-ref (etaf-ref "" :name 'dt-search)
           :expanded-ref (etaf-ref (make-hash-table :test #'equal)
                                   :name 'dt-expanded)
           :tree-ref (etaf-ref nil :name 'dt-tree)
           :selected-kind-ref (etaf-ref nil :name 'dt-sel-kind)
           :selected-id-ref (etaf-ref nil :name 'dt-sel-id)
           :host-snap-ref (etaf-ref nil :name 'dt-host-snap)
           :comp-snap-ref (etaf-ref nil :name 'dt-comp-snap)
           :style-only-specified-ref (etaf-ref t :name 'dt-style-spec)
           :edit-binding-ref (etaf-ref nil :name 'dt-edit-binding)
           :edit-draft-ref (etaf-ref "" :name 'dt-edit-draft)
           :edit-error-ref (etaf-ref nil :name 'dt-edit-err)
           :highlight-ref (etaf-ref hl-init :name 'dt-hl)
           :picker-active-ref (etaf-ref nil :name 'dt-picker)
           :recording-ref (etaf-ref nil :name 'dt-rec)
           :flush-history-ref (etaf-ref nil :name 'dt-flushes)
           :perf-ops-ref (etaf-ref nil :name 'dt-perf-ops)
           :focus-snap-ref (etaf-ref nil :name 'dt-focus-snap)
           :logs-ref (etaf-ref nil :name 'dt-logs)
           :viewport-preset-ref (etaf-ref 'auto :name 'dt-vp)
           :status-msg-ref (etaf-ref "" :name 'dt-status)
           :perf-cleared-ids (make-hash-table :test #'eql)
           :alive-p t))
         (listener (lambda (event runtime data)
                     (etaf-devtools--handle-runtime-event
                      session event runtime data)))
         (whook (lambda (&rest _)
                  (etaf-devtools--handle-window-change session))))
    (setf (etaf-devtools-session-listener session) listener
          (etaf-devtools-session-window-hook session) whook)
    (etaf-devtools--add-listener listener)
    (add-hook 'window-buffer-change-functions whook)
    (add-hook 'window-selection-change-functions whook)
    (when target
      (etaf-devtools--log-push
       session 'info
       (format "已连接 %s" (etaf-devtools--runtime-label target))))
    (etaf-devtools--refresh-target session nil)
    session))

(defun etaf-devtools--session-dispose (session)
  "Cleanly release all listeners, timers, recordings and overlays of SESSION."
  (when (and session (etaf-devtools-session-alive-p session))
    (setf (etaf-devtools-session-alive-p session) nil)
    (etaf-devtools--session-stop-recording session)
    (etaf-devtools--revert-simulated-viewport session)
    (when (timerp (etaf-devtools-session-refresh-timer session))
      (cancel-timer (etaf-devtools-session-refresh-timer session)))
    (setf (etaf-devtools-session-refresh-timer session) nil)
    (when-let* ((listener (etaf-devtools-session-listener session)))
      (etaf-devtools--remove-listener listener)
      (setf (etaf-devtools-session-listener session) nil))
    (when-let* ((whook (etaf-devtools-session-window-hook session)))
      (remove-hook 'window-buffer-change-functions whook)
      (remove-hook 'window-selection-change-functions whook)
      (setf (etaf-devtools-session-window-hook session) nil))
    (setf (etaf-devtools-session-flat-rows-cache session) nil)
    (etaf-devtools--overlay-clear-selection session)))

(provide 'etaf-devtools-model)
;;; etaf-devtools-model.el ends here
