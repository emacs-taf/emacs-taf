;;; etaf-keys-cues.el --- Progressive 1-9 reuse, Layer 3 actions and dynamic key cues -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal submodule of `etaf-keys' owning viewport-relative `1..9' target
;; collection, Layer 3 inline `:item-actions' sessions, and the reactive
;; dynamic visual key-cue snapshot/flash lifecycle (`etaf-key-cues-snapshot',
;; `etaf-key-cues-ref', `etaf-key-cues-flash', `etaf-item-actions-*').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-regions)
(require 'etaf-keys)

(defvar etaf-key-cue-mode)
(defvar etaf-key-cue-flash-duration)
(defvar etaf-key-cue-flash-hold)
(defvar etaf-key-region-direct)
(defvar etaf-key-number-reuse)
(defvar etaf--render-phase-p)
(defvar etaf--draining)
(declare-function etaf--keys-control-label "etaf-keys-palette" (runtime ref node))

;;;; Layer 3 item actions & viewport-relative 1-9 reuse

(defun etaf--keys-normalize-item-actions (runtime ref)
  "Return normalized Layer 3 actions for REF in RUNTIME, up to 9 entries.
Each entry is `(:digit N :label LABEL :command FN :key KEY-STR :danger BOOL)'."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (when-let* ((props (etaf--keys-props runtime ref))
                (raw (and (not (plist-get props :disabled))
                          (plist-get props :item-actions))))
      (let ((specs (if (functionp raw) (funcall raw) raw))
            (idx 0)
            out)
        (dolist (spec specs)
          (when (and (< idx 9) (proper-list-p spec) (>= (length spec) 2))
            (let* ((label (car spec))
                   (cmd (nth 1 spec))
                   (rest (nthcdr 2 spec))
                   (key (plist-get rest :key))
                   (danger (and (plist-get rest :danger) t)))
              (when (and (stringp label) (functionp cmd))
                (cl-incf idx)
                (push (list :digit idx
                            :label label
                            :command cmd
                            :key (and (stringp key) (not (string-empty-p key)) key)
                            :danger danger)
                      out)))))
        (nreverse out)))))

(defun etaf--keys-active-layer3-target (runtime)
  "Return RUNTIME's active Layer 3 target ref if still live and in scope."
  (let ((target (and runtime (etaf-runtime-item-action-target runtime))))
    (when target
      (let* ((scope (etaf--keys-scope-root runtime))
             (node (etaf-runtime-host-node runtime target))
             (actions (and node (etaf--keys-normalize-item-actions runtime target)))
             (in-scope (and node (or (null scope)
                                     (eq node scope)
                                     (ebox-node-ancestor-p scope node)))))
        (if (and actions in-scope)
            target
          (setf (etaf-runtime-item-action-target runtime) nil
                (etaf-runtime-item-action-return runtime) nil)
          nil)))))

(defun etaf--keys-node-visible-in-viewport-p (runtime ref node)
  "Return NODE's geometry plist when REF/NODE is visible in its viewport(s)."
  (let ((props (etaf--keys-props runtime ref)))
    (unless (plist-get props :disabled)
      (when-let* ((spans (ebox-node-row-spans node))
                  (geo (ebox-node-geometry node)))
        (let* ((first-beg (cadr (car spans)))
               (nh (plist-get geo :height))
               (nw (plist-get geo :width))
               (ok (and (> nh 0) (> nw 0) (integerp first-beg))))
          (when ok
            (let* ((buf (etaf-runtime-buffer runtime))
                   (win (and (buffer-live-p buf) (get-buffer-window buf t))))
              (when (and (window-live-p win)
                         (< (window-start win) (window-end win)))
                (unless (and (>= first-beg (window-start win))
                             (< first-beg (window-end win)))
                  (setq ok nil)))))
          (when ok geo))))))

(defun etaf--keys-collect-number-targets (runtime chain boundary-p)
  "Collect up to 9 viewport-visible numbered targets for RUNTIME's active scope.
Each element is `(:digit N :ref REF :label STR :mode MODE :geo GEO)'."
  (when (and etaf-key-number-reuse
             (> (hash-table-count (etaf-runtime-number-hosts runtime)) 0)
             (eq (etaf-runtime-key-state runtime) 'navigation)
             (null (etaf--keys-active-layer3-target runtime)))
    (let* ((regions (etaf--regions-in-scope runtime))
           (current-reg (etaf--regions-current runtime regions))
           (reg-mode (and current-reg (plist-get current-reg :number-mode)))
           (scope-ref (cond
                       ((and current-reg reg-mode)
                        (plist-get current-reg :ref))
                       (boundary-p
                        (car (last chain)))))
           (mode (cond
                  ((and current-reg reg-mode) reg-mode)
                  (boundary-p 'activate)))
           (items nil)
           (doc-idx 0))
      (when (and scope-ref mode)
        (dolist (entry (etaf-runtime-host-props-entries runtime))
          (cl-incf doc-idx)
          (let* ((href (car entry))
                 (hprops (cdr entry))
                 (nspec (plist-get hprops :number-item)))
            (when (and nspec
                       (not (plist-get hprops :disabled))
                       (etaf--regions-contains-p runtime scope-ref href)
                       (or (not boundary-p)
                           (equal (etaf--regions-ancestor-boundary runtime href)
                                  (car (last chain))))
                       (or (null current-reg)
                           (eq (etaf--regions-containing runtime regions href)
                               current-reg)))
              (when-let* ((node (etaf-runtime-host-node runtime href))
                          (geo (etaf--keys-node-visible-in-viewport-p runtime href node)))
                (let ((label (or (and (listp nspec) (plist-get nspec :label))
                                 (plist-get hprops :aria-label)
                                 (etaf--keys-control-label runtime href node)
                                 (format "%s" href))))
                  (push (list :ref href
                              :label label
                              :mode mode
                              :geo geo
                              :doc doc-idx)
                        items))))))
        (setq items
              (sort items
                    (lambda (a b)
                      (let* ((ga (plist-get a :geo))
                             (gb (plist-get b :geo))
                             (ya (plist-get ga :y))
                             (yb (plist-get gb :y))
                             (xa (plist-get ga :x))
                             (xb (plist-get gb :x)))
                        (cond
                         ((/= ya yb) (< ya yb))
                         ((/= xa xb) (< xa xb))
                         (t (< (plist-get a :doc) (plist-get b :doc))))))))
        (let ((n 0)
              (numbered nil))
          (dolist (it items)
            (when (< n 9)
              (cl-incf n)
              (push (list :digit n
                          :ref (plist-get it :ref)
                          :label (plist-get it :label)
                          :mode (plist-get it :mode)
                          :geo (plist-get it :geo))
                    numbered)))
          (nreverse numbered))))))

(defun etaf--keys-run-region-direct (runtime region-id)
  "Jump directly to REGION-ID in RUNTIME's active scope, pulsing visual cues."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((regions (etaf--regions-in-scope runtime))
           (current (etaf--regions-current runtime regions))
           (target (cl-find region-id regions
                            :key (lambda (r) (plist-get r :id)))))
      (cond
       ((and current (eq (plist-get current :id) region-id))
        (etaf-item-actions-close runtime nil)
        (etaf--keys-trigger-cue-flash runtime 'region-pulse))
       (target
        (unless (etaf--regions-focus runtime target)
          (signal 'etaf-event-error
                  (list (format "ETAF region %S has no focusable entry" region-id)))))
       (t (etaf-region-focus region-id runtime))))))

(defun etaf--keys-run-number-item (runtime ref mode)
  "Execute viewport-relative number selection on REF in RUNTIME using MODE."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (let* ((props (etaf--keys-props runtime ref))
           (nspec (plist-get props :number-item))
           (custom-action (and (listp nspec) (plist-get nspec :action))))
      (unless (plist-get props :disabled)
        (when (etaf-host-ref-position runtime ref)
          (condition-case nil
              (etaf-focus runtime ref)
            (error nil)))
        (pcase mode
          ('focus nil)
          ('select-actions
           (if (etaf--keys-normalize-item-actions runtime ref)
               (etaf-item-actions-open ref runtime)
             (cond
              ((functionp custom-action) (etaf--keys-run runtime ref custom-action))
              ((functionp (plist-get props :on-press))
               (etaf-dispatch-event runtime ref 'press))
              (t (etaf-activate runtime)))))
          (_
           (cond
            ((functionp custom-action) (etaf--keys-run runtime ref custom-action))
            ((functionp (plist-get props :on-press))
             (etaf-dispatch-event runtime ref 'press))
            (t (etaf-activate runtime)))))))))

(defun etaf--keys-run-layer3-action (runtime ref digit)
  "Run Layer 3 action DIGIT declared on REF in RUNTIME and close Layer 3."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (when-let* ((actions (etaf--keys-normalize-item-actions runtime ref))
                (action (cl-find digit actions
                                 :key (lambda (a) (plist-get a :digit))
                                 :test #'eql))
                (cmd (plist-get action :command)))
      (etaf-item-actions-close runtime nil)
      (etaf--keys-run runtime ref cmd))))

;;;; Dynamic cue snapshot & flash lifecycle

(defun etaf--keys-cancel-flash-timer (runtime)
  "Cancel any pending cue-flash timer owned by RUNTIME."
  (when-let* ((timer (and runtime (etaf-runtime-cue-flash-timer runtime))))
    (when (timerp timer)
      (cancel-timer timer))
    (setf (etaf-runtime-cue-flash-timer runtime) nil)))

(defun etaf--keys-cues-flashing-p (runtime)
  "Return non-nil while RUNTIME's transition cue flash is active."
  (let ((until (and runtime (etaf-runtime-cue-flash-until runtime))))
    (and (numberp until) (< (float-time) until))))

(defun etaf--keys-build-cues-snapshot (runtime table)
  "Build read-only dynamic visual key-cue snapshot for RUNTIME from TABLE."
  (let* ((state (etaf-runtime-key-state runtime))
         (nav-p (eq state 'navigation))
         (flashing-p (and nav-p (etaf--keys-cues-flashing-p runtime)))
         (visible-p (and nav-p
                         (pcase etaf-key-cue-mode
                           ('off nil)
                           ('flash flashing-p)
                           (_ t))))
         (boundary-p (and table (plist-get table :boundary-p)))
         (regions (and nav-p (etaf--regions-in-scope runtime)))
         (current (and regions (etaf--regions-current runtime regions)))
         (active-reg-id (and current (plist-get current :id)))
         (layer3-ref (and nav-p (etaf--keys-active-layer3-target runtime)))
         (layer3-actions (and layer3-ref
                              (mapcar (lambda (a)
                                        (list :digit (plist-get a :digit)
                                              :label (plist-get a :label)
                                              :key (plist-get a :key)
                                              :danger (plist-get a :danger)))
                                      (etaf--keys-normalize-item-actions runtime layer3-ref))))
         (region-cues
          (mapcar (lambda (reg)
                    (let ((ch (etaf--regions-key-char (plist-get reg :key))))
                      (list :id (plist-get reg :id)
                            :ref (plist-get reg :ref)
                            :key (and ch (char-to-string ch))
                            :label (etaf--regions-label reg)
                            :active-p (eq (plist-get reg :id) active-reg-id)
                            :direct-p (and etaf-key-region-direct
                                           (plist-get reg :direct) t))))
                  regions))
         (number-cues
          (mapcar (lambda (item)
                    (list :digit (plist-get item :digit)
                          :ref (plist-get item :ref)
                          :label (plist-get item :label)
                          :mode (plist-get item :mode)))
                  (plist-get table :number-entries)))
         (control-cues nil))
    (when (and nav-p table)
      (dolist (entry (plist-get table :app-entries))
        (when (and (not (plist-get entry :shadowed-by))
                   (plist-get entry :target))
          (push (list :key (plist-get entry :key)
                      :ref (plist-get entry :target)
                      :label (plist-get entry :label))
                control-cues)))
      (when (> (hash-table-count (etaf-runtime-cue-hosts runtime)) 0)
        (let ((active-ref (and current (plist-get current :ref))))
          (etaf--walk-hosts
           runtime
           (lambda (seg)
             (let* ((host (etaf--seg-data seg))
                    (href (etaf--host-ref host))
                    (hprops (etaf--host-props host))
                    (cue (plist-get hprops :key-cue)))
               (when (and (stringp cue) (not (string-empty-p cue))
                          (not (plist-get hprops :disabled))
                          (or (null active-ref)
                              (etaf--regions-contains-p runtime active-ref href))
                          (not (cl-find href control-cues
                                        :key (lambda (c) (plist-get c :ref))
                                        :test #'equal)))
                 (push (list :key cue :ref href
                             :label (plist-get hprops :aria-label))
                       control-cues))))))))
    (list :mode etaf-key-cue-mode
          :visible-p visible-p
          :flashing-p flashing-p
          :selecting-region-p (and nav-p (etaf-runtime-cue-selecting-region-p runtime) t)
          :key-state state
          :active-region active-reg-id
          :modal-p (and boundary-p t)
          :layer3-target layer3-ref
          :layer3-actions layer3-actions
          :regions region-cues
          :numbers number-cues
          :controls (nreverse control-cues))))

(defun etaf--keys-publish-cues (runtime)
  "Publish RUNTIME's latest dynamic key-cue snapshot into its reactive ref.
Does nothing when no component has subscribed via `etaf-key-cues-ref', avoiding
spurious timers or reactive writes for static views."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (etaf-runtime-cue-ref-watched runtime))
    (when-let* ((ref (etaf-runtime-cue-ref runtime)))
      (let* ((table (etaf-runtime-key-table runtime))
             (snapshot (etaf--keys-build-cues-snapshot runtime table)))
        (unless (equal snapshot (etaf-ref-value ref))
          (if (or etaf--render-phase-p etaf--draining)
              (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
                (puthash 'rt runtime box)
                (run-at-time 0 nil
                             (lambda ()
                               (when-let* ((rt (gethash 'rt box)))
                                 (when (etaf-runtime-mounted-p rt)
                                   (etaf--keys-publish-cues rt))))))
            (setf (etaf-value ref) snapshot)))))))

(defun etaf--keys-clear-cue-flash (runtime)
  "Cancel any active visual cue highlight pulse on RUNTIME and republish."
  (when runtime
    (etaf--keys-cancel-flash-timer runtime)
    (when (or (etaf-runtime-cue-flash-until runtime)
              (etaf-runtime-cue-selecting-region-p runtime))
      (setf (etaf-runtime-cue-flash-until runtime) nil
            (etaf-runtime-cue-selecting-region-p runtime) nil)
      (cl-incf (etaf-runtime-cue-rev runtime))
      (when (etaf-runtime-mounted-p runtime)
        (etaf--keys-publish-cues runtime)))))

(defun etaf--keys-trigger-cue-flash (runtime &optional reason)
  "Start or renew the transition highlight pulse on RUNTIME."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (not (eq etaf-key-cue-mode 'off)))
    (let* ((hold-select (eq reason 'region-select))
           (duration (if hold-select
                         30.0
                       (max 0.05
                            (float (if (eq etaf-key-cue-mode 'flash)
                                       etaf-key-cue-flash-hold
                                     etaf-key-cue-flash-duration))))))
      (etaf--keys-cancel-flash-timer runtime)
      (setf (etaf-runtime-cue-flash-until runtime) (+ (float-time) duration)
            (etaf-runtime-cue-selecting-region-p runtime) (and hold-select t))
      (cl-incf (etaf-runtime-cue-rev runtime))
      (when (and (not hold-select) (etaf-runtime-cue-ref-watched runtime))
        (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
          (puthash 'rt runtime box)
          (setf (etaf-runtime-cue-flash-timer runtime)
                (run-at-time
                 duration nil
                 (lambda ()
                   (when-let* ((rt (gethash 'rt box)))
                     (setf (etaf-runtime-cue-flash-timer rt) nil
                           (etaf-runtime-cue-flash-until rt) nil
                           (etaf-runtime-cue-selecting-region-p rt) nil)
                     (when (etaf-runtime-mounted-p rt)
                       (cl-incf (etaf-runtime-cue-rev rt))
                       (etaf--keys-publish-cues rt))))))))
      (etaf--keys-publish-cues runtime))))

;;;; Public dynamic cue & Layer 3 APIs

;;;###autoload
(defun etaf-key-cues-snapshot (&optional runtime)
  "Return the read-only dynamic visual key-cue snapshot for mounted RUNTIME.
Contains `:mode', `:visible-p', `:flashing-p', `:key-state', `:active-region',
`:modal-p', `:layer3-target', `:layer3-actions', `:regions', `:numbers', and
`:controls'."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-sync runtime)
  (etaf--keys-build-cues-snapshot runtime (etaf-runtime-key-table runtime)))

;;;###autoload
(defun etaf-key-cues-ref (&optional runtime)
  "Return the reactive `etaf-ref' holding RUNTIME's live key-cue snapshot.
Components read `(etaf-value (etaf-key-cues-ref))' to re-render key-cue slots
only when region focus, viewport 1-9 bindings, Layer 3 or flash state change."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let ((ref (etaf-runtime-cue-ref runtime)))
    (unless (etaf-runtime-cue-ref-watched runtime)
      (setf (etaf-runtime-cue-ref-watched runtime) t)
      (when (and ref (null (etaf-ref-value ref)))
        (let ((snap (etaf--keys-build-cues-snapshot
                     runtime (etaf-runtime-key-table runtime))))
          (setf (etaf-ref-value ref) snap)))
      (when (and (eq etaf-key-cue-mode 'flash) (not noninteractive))
        (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
          (puthash 'rt runtime box)
          (run-at-time 0 nil
                       (lambda ()
                         (when-let* ((rt (gethash 'rt box)))
                           (when (and (etaf-runtime-mounted-p rt)
                                      (eq etaf-key-cue-mode 'flash))
                             (etaf--keys-trigger-cue-flash rt 'initial-mount))))))))
    ref))

;;;###autoload
(defun etaf-key-cues-flash (&optional runtime)
  "Briefly highlight dynamic key cues on mounted RUNTIME.
In `flash' cue mode this reveals hidden cues for `etaf-key-cue-flash-hold'
seconds; in `contextual' mode it pulses active cues for
`etaf-key-cue-flash-duration' seconds."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-trigger-cue-flash runtime 'manual)
  nil)

;;;###autoload
(defun etaf-item-actions-open (host-ref &optional runtime)
  "Open Layer 3 item actions declared via `:item-actions' on HOST-REF in RUNTIME.
Rebinds `1'..`9' (and optional action keys) to HOST-REF's actions until an
action runs, focus leaves HOST-REF, or Escape dismisses the strip."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (etaf--keys-normalize-item-actions runtime host-ref)
    (signal 'etaf-event-error
            (list (format "Host %S declares no usable :item-actions" host-ref))))
  (setf (etaf-runtime-item-action-return runtime) (etaf-focused-host-ref runtime)
        (etaf-runtime-item-action-target runtime) host-ref
        (etaf-runtime-key-cache-sig runtime) nil)
  (cl-incf (etaf-runtime-cue-rev runtime))
  (etaf--keys-sync runtime t)
  (etaf--keys-trigger-cue-flash runtime 'layer3-open)
  host-ref)

;;;###autoload
(defun etaf-item-actions-close (&optional runtime restore-focus)
  "Close any active Layer 3 item-actions strip on mounted RUNTIME.
When RESTORE-FOCUS is non-nil, restore focus to the target or previous stop."
  (when (or runtime (etaf-current-runtime)
            (etaf-runtime-for-buffer (current-buffer)))
    (setq runtime (etaf-runtime-require-mounted runtime))
    (let ((target (etaf-runtime-item-action-target runtime))
          (ret (etaf-runtime-item-action-return runtime)))
      (when target
        (setf (etaf-runtime-item-action-target runtime) nil
              (etaf-runtime-item-action-return runtime) nil
              (etaf-runtime-key-cache-sig runtime) nil)
        (cl-incf (etaf-runtime-cue-rev runtime))
        (when restore-focus
          (let ((dest (or (and (etaf--regions-usable-p runtime target nil) target)
                          (and (etaf--regions-usable-p runtime ret nil) ret))))
            (when dest
              (condition-case nil (etaf-focus runtime dest) (error nil)))))
        (etaf--keys-sync runtime t)
        t))))

;;;###autoload
(defun etaf-item-actions-active-target (&optional runtime)
  "Return the Host ref owning the open Layer 3 action strip in RUNTIME, or nil."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-active-layer3-target runtime))

;;;###autoload
(defun etaf-item-actions-trigger (digit &optional runtime)
  "Execute action DIGIT (1..9) of RUNTIME's open Layer 3 action strip."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when-let* ((target (etaf--keys-active-layer3-target runtime)))
    (etaf--keys-run-layer3-action runtime target digit)
    t))

(provide 'etaf-keys-cues)
;;; etaf-keys-cues.el ends here
