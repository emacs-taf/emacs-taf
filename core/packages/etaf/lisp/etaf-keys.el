;;; etaf-keys.el --- O(1) static native keymap stack composition and sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ETAF owns a single buffer-local keyboard emulation slot (`etaf--keys-alist')
;; operating as a lightweight 5-state machine (`navigation', `caret', `editing',
;; `passthrough', `transient').  `etaf--keys-sync' applies a zero-allocation
;; O(1) scalar guard on `post-command-hook' and composes static native keymaps
;; via `make-composed-keymap' only when scope inputs change.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys-core)
(require 'etaf-keys-workspace)

(defvar etaf--runtimes)

(defvar-local etaf--keys-runtime nil
  "Buffer-local mounted Runtime owning this buffer's keyboard slot.")

;;;; O(1) Scope Stack Composition

(defun etaf--keys-compile-layers-map (runtime)
  "Compile RUNTIME's registered extension key layers into a sparse keymap."
  (let ((map (make-sparse-keymap))
        (bound nil))
    (dolist (pair (etaf-runtime-ext-get runtime 'key-layers))
      (dolist (entry (plist-get (cdr pair) :entries))
        (let ((ev (car entry))
              (cmd (nth 1 entry)))
          (unless (cl-some (lambda (other) (etaf--keys-overlap-p ev other))
                           bound)
            (push ev bound)
            (define-key map ev (etaf--keys-weak-cmd runtime nil cmd))))))
    map))

(defun etaf--keys-pointer-lookup (runtime ev)
  "Resolve pointer/wheel event vector EV under `last-input-event' in RUNTIME."
  (when (and (etaf-runtime-mounted-p runtime)
             (eq (or (etaf-runtime-key-state runtime) 'navigation)
                 'navigation))
    (let* ((event last-input-event)
           (pos (and (consp event) (consp (cdr event)) (event-start event)))
           (pt (and pos (posn-point pos)))
           (buf (etaf-runtime-buffer runtime))
           (node (and (integer-or-marker-p pt) (ebox-node-at pt buf)))
           (pref (and node (etaf-runtime-node-host-ref runtime node)))
           (chain (etaf--keys-chain runtime pref)))
      (catch 'hit
        (dolist (r chain)
          (let ((props (etaf--keys-props runtime r)))
            (unless (plist-get props :disabled)
              (when-let* ((lkeys (plist-get props :keys))
                          (wcmd (etaf--keys-lookup-legacy-pointer
                                 runtime r lkeys
                                 (or (etaf--keys-source-name runtime r) "")
                                 ev)))
                (throw 'hit wcmd)))))
        nil))))

(defun etaf--keys-collect-pointer-map (runtime)
  "Return a dynamic pointer/wheel keymap if any Host in RUNTIME declares one."
  (let ((table (etaf-runtime-key-hosts runtime))
        events)
    (when (and table (> (hash-table-count table) 0))
      (maphash
       (lambda (_ref seg)
         (dolist (binding (plist-get (etaf--host-props (etaf--seg-data seg))
                                     :keys))
           (when-let* ((eff (etaf--keys-resolve-entry-key runtime binding)))
             (let ((ev (etaf--keys-event eff)))
               (when (and (etaf--keys-pointer-event-p ev)
                          (not (member ev events)))
                 (push ev events))))))
       table))
    (when events
      (let ((pmap (make-sparse-keymap)))
        (dolist (ev (nreverse events))
          (define-key pmap ev
                      (list 'menu-item "" nil
                            :filter
                            (let ((e ev))
                              (lambda (_b)
                                (etaf--keys-pointer-lookup runtime e))))))
        pmap))))

(defun etaf--keys-subhost-lookup (runtime ev)
  "Resolve keyboard event vector EV along RUNTIME's live Host chain."
  (when (and (etaf-runtime-mounted-p runtime)
             (eq (or (etaf-runtime-key-state runtime) 'navigation)
                 'navigation))
    (let* ((live-chain (etaf--keys-chain runtime))
           (return-p (member ev '([13] [return])))
           (pressed (and return-p
                         (etaf--keys-activation-ref runtime live-chain)))
           (p-pos (and pressed
                       (cl-position pressed live-chain :test #'equal)))
           (pane-info (and (functionp etaf-keys-pane-provider-function)
                           (funcall etaf-keys-pane-provider-function runtime)))
           (active-pane (plist-get pane-info :active-pane))
           (pane-ref (and active-pane (plist-get active-pane :ref)))
           (pane-map (when-let* ((pspec (and active-pane
                                             (plist-get active-pane :keymap)))
                                 (resolved (car (etaf--resolve-keymap-prop pspec))))
                       (car resolved))))
      (catch 'hit
        (let ((idx 0))
          (dolist (r live-chain)
            (when (and p-pos (<= p-pos idx))
              (throw 'hit #'etaf-activate))
            (when (and pane-map (equal r pane-ref))
              (let ((phit (lookup-key pane-map ev t)))
                (when (and phit (not (numberp phit)))
                  (throw 'hit phit))))
            (let ((props (etaf--keys-props runtime r)))
              (unless (plist-get props :disabled)
                (dolist (pair (etaf--resolve-keymap-prop
                               (plist-get props :keymap)))
                  (let ((hit (lookup-key (car pair) ev t)))
                    (when (and hit (not (numberp hit)))
                      (throw 'hit hit))))
                (when-let* ((lkeys (plist-get props :keys)))
                  (let* ((src (or (etaf--keys-source-name runtime r) ""))
                         (lmap (etaf--keys-compile-legacy-host
                                runtime r lkeys src))
                         (hit (lookup-key lmap ev t)))
                    (when (and hit (not (numberp hit)))
                      (throw 'hit hit))))))
            (setq idx (1+ idx))))
        (when pane-map
          (let ((phit (lookup-key pane-map ev t)))
            (when (and phit (not (numberp phit)))
              (throw 'hit phit))))
        (cond
         (return-p #'etaf-activate)
         ((equal ev [32])
          (if (etaf--keys-toggle-activation-ref runtime live-chain)
              #'etaf-activate
            (unless (etaf--keys-lower-buffer-binding [32])
              etaf--cmd-space)))
         (t nil))))))

(defun etaf--keys-collect-subhost-map (runtime root-ref)
  "Return a point-aware `:filter' keymap when non-root Hosts bind keys."
  (let ((table (etaf-runtime-key-hosts runtime))
        events)
    (when (and table (> (hash-table-count table) 0))
      (maphash
       (lambda (ref seg)
         (unless (equal ref root-ref)
           (let ((props (etaf--host-props (etaf--seg-data seg))))
             (dolist (pair (etaf--resolve-keymap-prop (plist-get props :keymap)))
               (map-keymap
                (lambda (ev b)
                  (let ((vec (vector ev)))
                    (when (and b (not (eq ev t))
                               (not (etaf--keys-pointer-event-p vec))
                               (not (member vec events)))
                      (push vec events))))
                (car pair)))
             (dolist (binding (plist-get props :keys))
               (when-let* ((eff (etaf--keys-resolve-entry-key runtime binding)))
                 (let ((ev (etaf--keys-event eff)))
                   (when (and (not (etaf--keys-pointer-event-p ev))
                              (not (member ev events)))
                     (push ev events))))))))
       table))
    (when events
      (let ((smap (make-sparse-keymap)))
        (dolist (ev (nreverse events))
          (define-key smap ev
                      (list 'menu-item "" nil
                            :filter
                            (let ((e ev))
                              (lambda (_b)
                                (etaf--keys-subhost-lookup runtime e))))))
        smap))))

(defun etaf--keys-collect-scope-maps (runtime chain boundary-p)
  "Collect `(MAP :source STR :kind SYM :sym SYM :ref REF)' in RUNTIME's scope."
  (let* ((buf (etaf-runtime-buffer runtime))
         (default-title (string-trim (buffer-name buf) "[ *]+" "[ *]+"))
         (top-ref (car (last chain)))
         (pane-info (and (functionp etaf-keys-pane-provider-function)
                         (funcall etaf-keys-pane-provider-function runtime)))
         (active-pane (plist-get pane-info :active-pane))
         (seen-maps nil)
         (records nil))
    (cl-labels
        ((push-map (map sym source kind ref)
           (when (and (keymapp map) (not (memq map seen-maps)))
             (push map seen-maps)
             (push (list :map map :sym sym :source source :kind kind :ref ref)
                   records))))
      (when-let* ((pmap-spec (and active-pane (plist-get active-pane :keymap)))
                  (resolved (car (etaf--resolve-keymap-prop pmap-spec)))
                  (pmap (car resolved)))
        (let ((plabel (let ((lbl (plist-get active-pane :label)))
                        (if (and (stringp lbl) (not (string-empty-p lbl)))
                            lbl
                          (symbol-name (plist-get active-pane :id))))))
          (push-map pmap (and (symbolp pmap-spec) pmap-spec)
                    plabel 'pane (plist-get active-pane :ref))))
      (dolist (ref chain)
        (let ((props (etaf--keys-props runtime ref)))
          (unless (plist-get props :disabled)
            (let ((src (or (etaf--keys-source-name runtime ref) default-title))
                  (kind (if (equal ref top-ref) 'application 'pane)))
              (dolist (pair (etaf--resolve-keymap-prop
                             (plist-get props :keymap)))
                (let* ((meta (or (and (cdr pair)
                                      (gethash (cdr pair)
                                               etaf--keymap-doc-table))
                                 (gethash (car pair) etaf--keymap-doc-table)))
                       (grp (or (plist-get meta :group) src)))
                  (push-map (car pair) (cdr pair) grp kind ref)))
              (when-let* ((lkeys (plist-get props :keys)))
                (push-map (etaf--keys-compile-legacy-host runtime ref lkeys src)
                          nil src kind ref)))))))
    (list :title (or (and top-ref (etaf--keys-source-name runtime top-ref))
                     default-title)
          :chain chain
          :boundary-p boundary-p
          :active-pane (and active-pane (plist-get active-pane :id))
          :records (nreverse records))))

(defun etaf--keys-override-cleared-item (event &optional boundary-p)
  "Return fallback binding for static EVENT cleared by `etaf-key-app-overrides'."
  (if boundary-p
      (or (let ((hit (and (boundp 'etaf--modal-base-map)
                          (keymapp etaf--modal-base-map)
                          (lookup-key etaf--modal-base-map event t))))
            (and hit (not (numberp hit)) hit))
          #'ignore)
    (list 'menu-item "" nil
          :filter
          (lambda (_binding)
            (or (etaf--keys-lower-buffer-binding event)
                (let ((hit (and (boundp 'etaf-base-map)
                                (keymapp etaf-base-map)
                                (lookup-key etaf-base-map event t))))
                  (and hit (not (numberp hit)) hit))
                #'undefined)))))

(defun etaf--keys-override-overlay-map (runtime maps &optional boundary-p)
  "Build a thin override map if `etaf-key-app-overrides' remaps static MAPS."
  (when (and etaf-key-app-overrides maps)
    (let ((ov-map nil)
          (cleared nil)
          (remapped nil)
          (reserved (etaf--keys-reserved-events)))
      (dolist (pair maps)
        (when-let* ((meta (or (and (cdr pair)
                                   (gethash (cdr pair) etaf--keymap-doc-table))
                              (gethash (car pair) etaf--keymap-doc-table))))
          (dolist (entry (plist-get meta :entries))
            (let* ((raw-key (plist-get entry :raw-key))
                   (fn (plist-get entry :command))
                   (base-key (if (keywordp raw-key)
                                 (cdr (assq raw-key etaf-key-standard-actions))
                               raw-key))
                   (base-ev (and (or (stringp base-key) (vectorp base-key))
                                 (etaf--keys-event base-key)))
                   (ov (etaf--keys-find-override runtime raw-key base-ev fn)))
              (when ov
                (when (and base-ev (not (member base-ev cleared)))
                  (push base-ev cleared))
                (when-let* ((new-k (cdr ov))
                            (new-ev (and (or (stringp new-k) (vectorp new-k))
                                         (etaf--keys-event new-k))))
                  (unless (member (vector (aref new-ev 0)) reserved)
                    (push (cons new-ev
                                (or (plist-get entry :bound-command)
                                    (etaf--keys-ensure-interactive fn)))
                          remapped))))))))
      (when (or cleared remapped)
        (setq ov-map (make-sparse-keymap))
        (dolist (ev (nreverse cleared))
          (define-key ov-map ev
                      (etaf--keys-override-cleared-item ev boundary-p)))
        (dolist (cell (nreverse remapped))
          (define-key ov-map (car cell) (cdr cell))))
      ov-map)))

(defun etaf--keys-compose-navigation (runtime scope-info)
  "Compose RUNTIME's active navigation keymap in O(1) from SCOPE-INFO."
  (let* ((chain (plist-get scope-info :chain))
         (boundary-p (plist-get scope-info :boundary-p))
         (records (plist-get scope-info :records))
         (raw-maps (mapcar (lambda (r)
                             (cons (plist-get r :map) (plist-get r :sym)))
                           records))
         (ov-map (etaf--keys-override-overlay-map
                  runtime raw-maps boundary-p))
         (pressed-ref (etaf--keys-activation-ref runtime chain))
         (dismiss-ref (etaf--keys-dismiss-ref runtime chain))
         (rt-dismiss (and (not boundary-p)
                          (etaf-runtime-ext-get runtime 'dismiss-handler)))
         (ext-dismiss-p (and (cl-some (lambda (fn)
                                        (and (functionp fn)
                                             (funcall fn runtime t)))
                                      etaf-keys-dismiss-functions)
                             t))
         (sub-map (and (not boundary-p)
                       (etaf--keys-collect-subhost-map
                        runtime (car (last chain)))))
         (guard-map nil)
         (stack nil))
    (when (or (and pressed-ref chain (not (equal pressed-ref (car (last chain)))))
              dismiss-ref ext-dismiss-p (functionp rt-dismiss))
      (setq guard-map (make-sparse-keymap))
      (when (or dismiss-ref ext-dismiss-p (functionp rt-dismiss))
        (define-key guard-map [escape] etaf--cmd-dismiss))
      (when (and pressed-ref chain
                 (let ((p-pos (cl-position pressed-ref chain :test #'equal))
                       (first-ref (plist-get (car records) :ref)))
                   (and p-pos first-ref
                        (< p-pos (or (cl-position first-ref chain :test #'equal)
                                     most-positive-fixnum)))))
        (define-key guard-map [13] #'etaf-activate)
        (define-key guard-map [return] #'etaf-activate)))
    (when guard-map (push guard-map stack))
    (when ov-map (push ov-map stack))
    (when sub-map (push sub-map stack))
    (dolist (rec records)
      (push (plist-get rec :map) stack))
    (dolist (fn etaf-keys-modal-guard-functions)
      (when (functionp fn)
        (let ((res (funcall fn runtime boundary-p)))
          (cond
           ((keymapp res) (push res stack))
           ((proper-list-p res)
            (dolist (m res)
              (when (keymapp m) (push m stack))))))))
    (unless boundary-p
      (when (etaf-runtime-ext-get runtime 'key-layers)
        (push (etaf--keys-compile-layers-map runtime) stack)))
    (when-let* ((pmap (etaf--keys-collect-pointer-map runtime)))
      (push pmap stack))
    (setq stack (nreverse stack))
    (let ((base (if boundary-p etaf--modal-base-map etaf-base-map)))
      (if stack
          (make-composed-keymap stack base)
        base))))

(defun etaf--keys-guard-match-p (guard live-p pt tick rev focus scope state
                                       ext-rev help-p)
  "Return non-nil when pre-allocated scalar vector GUARD matches live inputs."
  (and (vectorp guard)
       (eq  (aref guard 0) live-p)
       (eql (aref guard 1) pt)
       (eql (aref guard 2) tick)
       (eql (aref guard 3) rev)
       (eq  (aref guard 4) focus)
       (eq  (aref guard 5) scope)
       (eq  (aref guard 6) state)
       (eql (aref guard 7) ext-rev)
       (eql (aref guard 8) etaf--keys-options-epoch)
       (eq  (aref guard 9) etaf-direction-scheme)
       (eq  (aref guard 10) etaf-key-control-directions)
       (eq  (aref guard 11) etaf-key-standard-actions)
       (eq  (aref guard 12) etaf-key-app-overrides)
       (eq  (aref guard 13) help-p)))

(defun etaf--keys-guard-store (runtime live-p pt tick rev focus scope state
                                       ext-rev help-p)
  "Update RUNTIME's pre-allocated 14-slot scalar guard vector in place."
  (let ((g (or (etaf-runtime-key-sync-guard runtime)
               (setf (etaf-runtime-key-sync-guard runtime)
                     (make-vector 14 nil)))))
    (aset g 0 live-p)
    (aset g 1 pt)
    (aset g 2 tick)
    (aset g 3 rev)
    (aset g 4 focus)
    (aset g 5 scope)
    (aset g 6 state)
    (aset g 7 ext-rev)
    (aset g 8 etaf--keys-options-epoch)
    (aset g 9 etaf-direction-scheme)
    (aset g 10 etaf-key-control-directions)
    (aset g 11 etaf-key-standard-actions)
    (aset g 12 etaf-key-app-overrides)
    (aset g 13 help-p)))

(defun etaf--keys-sync (runtime &optional force)
  "Synchronize RUNTIME's `etaf--keys-alist' slot in O(1) when scope changes."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buffer (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buffer)
        (let* ((live (ebox-buffer-mount buffer))
               (live-p (and live t))
               (pt (if (eq (current-buffer) buffer)
                       (point)
                     (with-current-buffer buffer (point))))
               (tick (buffer-chars-modified-tick buffer))
               (rev (etaf-runtime-rev runtime))
               (focus (and live (ebox-focused-node buffer)))
               (scope (and live (ebox-focus-scope buffer)))
               (state (or (etaf-runtime-key-state runtime) 'navigation))
               (ext-rev (or (etaf-runtime-key-ext-rev runtime) 0))
               (help-p (and (functionp etaf-keys-help-active-function)
                            (funcall etaf-keys-help-active-function runtime)
                            t)))
          (unless (and (not force)
                       (etaf-runtime-key-cache-sig runtime)
                       (etaf--keys-guard-match-p
                        (etaf-runtime-key-sync-guard runtime)
                        live-p pt tick rev focus scope state ext-rev help-p))
            (etaf--keys-guard-store
             runtime live-p pt tick rev focus scope state ext-rev help-p)
            (let* ((session-map (etaf-runtime-ext-get runtime 'key-session-map))
                   (chain (and live (eq state 'navigation)
                               (etaf--keys-chain runtime)))
                   (boundary-p (and chain
                                    (etaf--keys-boundary-p
                                     runtime (car (last chain)))))
                   (scope-info (and live (eq state 'navigation)
                                    (etaf--keys-collect-scope-maps
                                     runtime chain boundary-p)))
                   (maps-id (mapcar (lambda (r) (plist-get r :map))
                                    (plist-get scope-info :records)))
                   (ext-dismiss-p (and (cl-some (lambda (fn)
                                                  (and (functionp fn)
                                                       (funcall fn runtime t)))
                                                etaf-keys-dismiss-functions)
                                       t))
                   (khosts (etaf-runtime-key-hosts runtime))
                   (sig (list (and live t) state session-map boundary-p
                              (plist-get scope-info :active-pane)
                              maps-id
                              (and chain
                                   (etaf--keys-activation-ref runtime chain))
                              (and chain (etaf--keys-dismiss-ref runtime chain))
                              ext-dismiss-p
                              (and (etaf-runtime-ext-get
                                    runtime 'dismiss-handler)
                                   t)
                              (and khosts (> (hash-table-count khosts) 1))
                              help-p ext-rev
                              etaf-direction-scheme
                              etaf-key-control-directions
                              etaf-key-standard-actions
                              etaf-key-app-overrides)))
              (when (or force
                        (not (equal sig (etaf-runtime-key-cache-sig runtime))))
                (setf (etaf-runtime-key-cache-sig runtime) sig)
                (let ((active-map
                       (pcase state
                         ('editing session-map)
                         ('caret session-map)
                         ('passthrough
                          (let ((layers (etaf--keys-compile-layers-map runtime)))
                            (if session-map
                                (make-composed-keymap (list session-map) layers)
                              layers)))
                         (_
                          (etaf-runtime-ext-put runtime 'key-table scope-info)
                          (and scope-info
                               (etaf--keys-compose-navigation
                                runtime scope-info))))))
                  (setf (etaf-runtime-keymap runtime) active-map)
                  (with-current-buffer buffer
                    (setq etaf--keys-alist
                          (when active-map
                            (list (cons t active-map))))))))))))))

;;;###autoload
(defun etaf-keys-sync (runtime &optional force)
  "Synchronize mounted RUNTIME's composed keymap stack.
When FORCE is non-nil, bypass the scope cache signature."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-sync runtime force))

;;;###autoload
(defun etaf-keys-scope-info (runtime)
  "Return RUNTIME's active composed keymap scope info plist."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-sync runtime)
  (or (etaf-runtime-ext-get runtime 'key-table)
      (let* ((ch (etaf--keys-chain runtime))
             (bp (and ch (etaf--keys-boundary-p runtime (car (last ch))))))
        (etaf--keys-collect-scope-maps runtime ch bp))))

;;;###autoload
(defun etaf-runtime-key-layers (runtime)
  "Return registered extension key layers alist on RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-runtime-ext-get runtime 'key-layers))

;;;###autoload
(defun etaf-runtime-active-keymap (runtime)
  "Return RUNTIME's currently composed active keymap, or nil."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-runtime-keymap runtime))

(defun etaf--keys-sync-all ()
  "Refresh composed keymap stacks across all mounted Runtimes."
  (when (boundp 'etaf--runtimes)
    (maphash (lambda (_ runtime)
               (when (etaf-runtime-mounted-p runtime)
                 (etaf--keys-sync runtime t)))
             etaf--runtimes)))

;;;###autoload
(defun etaf-keys-rebuild-base-maps ()
  "Rebuild `etaf-base-map' and refresh keymap stacks across mounted Runtimes."
  (etaf--keys-rebuild-base-maps)
  (etaf--keys-sync-all))

(defun etaf--keys-set-state (runtime state &optional session-map)
  "Transition RUNTIME's single keyboard slot to STATE with SESSION-MAP."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((prev (or (etaf-runtime-key-state runtime) 'navigation)))
      (setf (etaf-runtime-key-state runtime) state)
      (etaf-runtime-ext-put runtime 'key-session-map session-map)
      (setf (etaf-runtime-key-cache-sig runtime) nil
            (etaf-runtime-key-sync-guard runtime) nil)
      (etaf--keys-sync runtime t)
      (when (and (eq state 'navigation) (not (eq prev 'navigation)))
        (etaf--keys-ensure-ascii-input runtime)))))

(defun etaf--keys-post-command ()
  "Synchronize the current buffer's keymap only when point or state drifted."
  (when-let* ((runtime etaf--keys-runtime))
    (when (etaf-runtime-mounted-p runtime)
      (let* ((buffer (etaf-runtime-buffer runtime))
             (live (and (buffer-live-p buffer) (ebox-buffer-mount buffer)))
             (live-p (and live t))
             (tick (buffer-chars-modified-tick buffer))
             (focus (and live (ebox-focused-node buffer)))
             (scope (and live (ebox-focus-scope buffer)))
             (state (or (etaf-runtime-key-state runtime) 'navigation))
             (ext-rev (or (etaf-runtime-key-ext-rev runtime) 0))
             (help-p (and (functionp etaf-keys-help-active-function)
                          (funcall etaf-keys-help-active-function runtime)
                          t)))
        (unless (and (etaf-runtime-key-cache-sig runtime)
                     (etaf--keys-guard-match-p
                      (etaf-runtime-key-sync-guard runtime)
                      live-p (point) tick (etaf-runtime-rev runtime)
                      focus scope state ext-rev help-p))
          (etaf--keys-sync runtime))))))

;;;; Lifecycle & focus hooks (zero flush/scroll/timer hooks)

(defun etaf--keys-pointer-text-action (runtime _event kind pos pane)
  "Route canvas pointer KIND (`text', `non-text', `control') for RUNTIME."
  (when (and (etaf-runtime-mounted-p runtime)
             (not etaf-cursor-follows-input-modality))
    (let ((mode (or (etaf-runtime-ext-get runtime 'text-selection-option) 'auto))
          (state (or (etaf-runtime-key-state runtime) 'navigation)))
      (cond
       ((eq mode 'disabled) nil)
       ((eq mode 'always)
        (when (eq kind 'text)
          (setq-local ebox-cursor-locked-pane pane)))
       ((eq kind 'text)
        (when (memq state '(navigation caret))
          (etaf-caret-enter runtime pane pos)))
       ((memq kind '(non-text control))
        (when (etaf-runtime-ext-get runtime 'caret-state)
          (etaf-caret-exit runtime)))))))

(defun etaf--keys-install (runtime)
  "Install RUNTIME's single keyboard emulation slot and minimal hooks."
  (with-current-buffer (etaf-runtime-buffer runtime)
    (setq-local etaf--keys-runtime runtime)
    (let ((sel-mode (if etaf--mount-text-selection
                        (if ebox-allow-text-selection 'always 'disabled)
                      'auto)))
      (etaf-runtime-ext-put runtime 'text-selection-option sel-mode)
      (unless (eq sel-mode 'disabled)
        (setq-local ebox-pointer-text-action-function
                    (lambda (ev kind pos pane)
                      (etaf--keys-pointer-text-action runtime ev kind pos pane)))))
    (add-hook 'ebox-focus-change-functions #'etaf--keys-focus-change nil t)
    (add-hook 'pre-command-hook #'etaf--keys-pre-command nil t)
    (add-hook 'post-command-hook #'etaf--keys-post-command nil t)
    (setq etaf--keys-alist nil)
    (setq-local emulation-mode-map-alists
                (cons 'etaf--keys-alist
                      (remq 'etaf--keys-alist emulation-mode-map-alists))))
  (etaf--keys-sync runtime t))

(defun etaf--keys-uninstall (runtime)
  "Remove RUNTIME's keyboard slot and hooks from its buffer."
  (setf (etaf-runtime-keymap runtime) nil
        (etaf-runtime-key-cache-sig runtime) nil
        (etaf-runtime-key-sync-guard runtime) nil)
  (etaf-runtime-ext-rem runtime 'key-table)
  (let ((buffer (etaf-runtime-buffer runtime)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (kill-local-variable 'etaf--keys-runtime)
        (kill-local-variable 'ebox-pointer-text-action-function)
        (kill-local-variable 'ebox-cursor-locked-pane)
        (remove-hook 'ebox-focus-change-functions #'etaf--keys-focus-change t)
        (remove-hook 'pre-command-hook #'etaf--keys-pre-command t)
        (remove-hook 'post-command-hook #'etaf--keys-post-command t)
        (kill-local-variable 'etaf--keys-alist)
        (when (local-variable-p 'emulation-mode-map-alists)
          (let ((cleaned (remq 'etaf--keys-alist emulation-mode-map-alists)))
            (if (equal cleaned (remq 'etaf--keys-alist
                                     (default-value 'emulation-mode-map-alists)))
                (kill-local-variable 'emulation-mode-map-alists)
              (setq-local emulation-mode-map-alists cleaned))))))))

(defun etaf--keys-focus-change (previous node)
  "Dispatch `:on-focus-leave'/`:on-focus-enter', notify pane hooks and sync."
  (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (let* ((old (and previous (etaf-runtime-node-host-ref runtime previous)))
           (ref (and node (etaf-runtime-node-host-ref runtime node)))
           (left (and old
                      (cons old (etaf-runtime-host-ancestor-refs runtime old))))
           (entered (and ref
                         (cons ref
                               (etaf-runtime-host-ancestor-refs runtime ref))))
           (nodes (etaf-runtime-nodes runtime))
           (old-seg (and previous (gethash previous nodes)))
           (new-seg (and node (gethash node nodes)))
           (old-id (and old-seg (eq (etaf--seg-kind old-seg) 'host)
                        (etaf--host-id (etaf--seg-data old-seg))))
           (new-id (and new-seg (eq (etaf--seg-kind new-seg) 'host)
                        (etaf--host-id (etaf--seg-data new-seg)))))
      (when ref
        (run-hook-with-args 'etaf-keys-pane-focus-hook runtime ref))
      (etaf-batch
        (dolist (phase (list (list 'focus-leave :on-focus-leave left entered)
                             (list 'focus-enter :on-focus-enter entered left)))
          (dolist (each (nth 2 phase))
            (when (and (etaf-runtime-mounted-p runtime)
                       (eq node
                           (ebox-focused-node (etaf-runtime-buffer runtime)))
                       (not (member each (nth 3 phase))))
              (let ((props (etaf--keys-props runtime each)))
                (when (and (functionp (plist-get props (nth 1 phase)))
                           (not (plist-get props :disabled)))
                  (etaf-dispatch-event runtime each (car phase))))))))
      (when (etaf-runtime-mounted-p runtime)
        (etaf--keys-sync runtime)
        (unless (eql old-id new-id)
          (when (and etaf-key-focus-echo (not noninteractive) entered
                     (not (current-message)))
            (when-let* ((help (cl-some
                               (lambda (r)
                                 (let ((h (plist-get
                                           (etaf--keys-props runtime r)
                                           :help-echo)))
                                   (and (stringp h) (not (string-empty-p h)) h)))
                               entered)))
              (let ((message-log-max nil))
                (message "%s" help))))
          (etaf--run-runtime-hooks 'etaf-runtime-focus-change-functions
                                   runtime old-id new-id))))))

;;;; Extension key layers & Runtime dismiss handler

(defun etaf--keys-validate-layer-entries (entries reserved)
  "Validate extension key layer ENTRIES against RESERVED first-event vectors."
  (let (validated)
    (dolist (item entries (nreverse validated))
      (unless (and (proper-list-p item) (<= 2 (length item) 3))
        (signal 'etaf-runtime-error (list "Invalid key layer entry" item)))
      (let* ((raw-key (nth 0 item))
             (cmd (nth 1 item))
             (desc (nth 2 item)))
        (unless (or (stringp raw-key) (vectorp raw-key))
          (signal 'etaf-runtime-error
                  (list "Invalid key layer sequence" raw-key)))
        (unless (or (functionp cmd) (commandp cmd))
          (signal 'etaf-runtime-error (list "Invalid key layer command" cmd)))
        (when (and desc (not (stringp desc)))
          (signal 'etaf-runtime-error (list "Invalid key layer label" desc)))
        (let* ((event (etaf--keys-event raw-key))
               (first-ev (and (> (length event) 0) (vector (aref event 0)))))
          (when (or (= (length event) 0) (member first-ev reserved))
            (signal 'etaf-runtime-error
                    (list "Extension key layer cannot bind reserved key"
                          (key-description event))))
          (push (list event cmd desc) validated))))))

;;;###autoload
(defun etaf-runtime-set-key-layer (runtime key entries &optional label priority)
  "Register or replace extension key layer KEY on mounted RUNTIME."
  (etaf--assert-not-rendering 'set-key-layer)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (symbolp key) key)
    (signal 'etaf-runtime-error
            (list "Key layer key must be a non-nil symbol" key)))
  (unless (proper-list-p entries)
    (signal 'etaf-runtime-error
            (list "Key layer entries must be a list" entries)))
  (when (and label (not (stringp label)))
    (signal 'etaf-runtime-error
            (list "Key layer label must be a string or nil" label)))
  (let* ((prio (or priority 50))
         (reserved (mapcar (lambda (ev) (vector (aref ev 0)))
                           (etaf-keys-reserved-events))))
    (unless (integerp prio)
      (signal 'etaf-runtime-error
              (list "Key layer priority must be an integer" prio)))
    (if (null entries)
        (progn
          (etaf-runtime-ext-put
           runtime 'key-layers
           (assq-delete-all key (etaf-runtime-ext-get runtime 'key-layers)))
          (cl-incf (etaf-runtime-key-ext-rev runtime))
          (etaf--keys-sync runtime)
          nil)
      (let* ((validated (etaf--keys-validate-layer-entries entries reserved))
             (others (assq-delete-all
                      key (etaf-runtime-ext-get runtime 'key-layers)))
             (claimed (cl-loop for (_k . l) in others
                               append (mapcar #'car (plist-get l :entries))))
             normalized active)
        (dolist (item validated)
          (let ((event (nth 0 item))
                (cmd (nth 1 item))
                (desc (nth 2 item)))
            (unless (cl-some (lambda (other) (etaf--keys-overlap-p other event))
                             claimed)
              (push event claimed)
              (push (list event cmd desc) normalized)
              (push (key-description event) active))))
        (let* ((entry (cons key (list :priority prio :label label
                                      :entries (nreverse normalized))))
               (merged (sort (cons entry others)
                             (lambda (a b)
                               (< (plist-get (cdr a) :priority)
                                  (plist-get (cdr b) :priority))))))
          (etaf-runtime-ext-put runtime 'key-layers merged)
          (cl-incf (etaf-runtime-key-ext-rev runtime))
          (etaf--keys-sync runtime))
        (nreverse active)))))

;;;###autoload
(defun etaf-runtime-set-dismiss-handler (runtime handler)
  "Set RUNTIME's fallback `Escape' / `C-g' dismiss HANDLER (or nil)."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (or (null handler) (functionp handler))
    (signal 'etaf-runtime-error
            (list "Dismiss handler must be a function or nil" handler)))
  (etaf-runtime-ext-put runtime 'dismiss-handler handler)
  (cl-incf (etaf-runtime-key-ext-rev runtime))
  (etaf--keys-sync runtime))

;;;###autoload
(defun etaf-runtime-clear-key-layer (runtime &optional key)
  "Remove extension key layer KEY (or all when nil) from mounted RUNTIME."
  (etaf--assert-not-rendering 'clear-key-layer)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when (and key (not (symbolp key)))
    (signal 'etaf-runtime-error
            (list "Key layer key must be a symbol or nil" key)))
  (let ((layers (etaf-runtime-ext-get runtime 'key-layers)))
    (if (null key)
        (let ((n (length layers)))
          (etaf-runtime-ext-rem runtime 'key-layers)
          (when (> n 0)
            (cl-incf (etaf-runtime-key-ext-rev runtime))
            (etaf--keys-sync runtime))
          n)
      (if (assq key layers)
          (progn
            (etaf-runtime-ext-put runtime 'key-layers
                                  (assq-delete-all key layers))
            (cl-incf (etaf-runtime-key-ext-rev runtime))
            (etaf--keys-sync runtime)
            1)
        0))))

(setq etaf--keys-rebuild-base-maps-function #'etaf-keys-rebuild-base-maps
      etaf-behavior--move-bindings-function #'etaf--keys-move-bindings
      etaf-behavior--resize-bindings-function #'etaf--keys-resize-bindings
      etaf--keys-install-function #'etaf--keys-install
      etaf--keys-uninstall-function #'etaf--keys-uninstall
      etaf--keys-sync-function #'etaf--keys-sync
      etaf--keys-set-state-function #'etaf--keys-set-state)

(provide 'etaf-keys)
;;; etaf-keys.el ends here
