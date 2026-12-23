;;; etaf-keys.el --- Static native keymap stack, scope isolation and transient maps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ETAF owns a single buffer-local keyboard emulation slot (`etaf--keys-alist')
;; operating as a lightweight 4-state machine:
;;   - `navigation'  : O(1) `make-composed-keymap' over static native Emacs
;;                     keymaps (`[Modal] > [Active Pane] > [App Root] >
;;                     [Extensions] > [etaf-base-map]').
;;   - `editing'     : yields the slot to the active native input session map.
;;   - `passthrough' : composes raw terminal keys over extension key layers.
;;   - `transient'   : one-shot overlays via `etaf-transient-begin'.
;;
;; Applications declare named interactive commands on static keymaps via
;; `etaf-define-keymap' and attach them with `:keymap' on the root Host,
;; `:pane' containers, or modal surfaces.  DOM commits perform zero keymap
;; recompilation and zero viewport scanning; `C-h k', `M-x', `keymap-set',
;; Evil and Meow work natively.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-error-boundary)
(require 'etaf-events)

(defvar etaf--current-event)
(defvar etaf--runtimes)

;;;; Extension hooks (installed by higher layers such as `etaf-shell')

(defvar etaf-keys-base-binding-functions nil
  "Abnormal hook run with `(MAP MODAL-P)' when rebuilding `etaf-base-map'.
Higher layers such as `etaf-shell' register fallback workspace bindings here.")

(defvar etaf-keys-pane-provider-function nil
  "Optional function `(RUNTIME)' returning pane scope info plist, or nil.
Expected keys: `:panes' (visible panes in scope), `:all-panes' (all panes in
RUNTIME) and `:active-pane' (current pane plist with `:id', `:label', `:ref'
and optional `:keymap').")

(defvar etaf-keys-pane-focus-hook nil
  "Hook run with `(RUNTIME REF)' when keyboard focus moves to Host REF.")

(defvar etaf-keys-pane-cycle-function nil
  "Optional function `(RUNTIME DELTA)' cycling workspace panes on Tab/S-Tab.
DELTA is `1' (forward) or `-1' (backward).  Return non-nil when handled.")

(defvar etaf-keys-modal-guard-functions nil
  "Abnormal hook run with `(RUNTIME BOUNDARY-P)' returning guard keymap(s).
Each function returns nil, a keymap, or a list of keymaps inserted below the
active scope's own keymaps during navigation composition.")

(defvar etaf-keys-dismiss-functions nil
  "Abnormal hook run with `(RUNTIME &optional QUERY-ONLY)' for layer dismissal.
When QUERY-ONLY is non-nil, return non-nil if an extension layer is currently
dismissable.  Otherwise dismiss the layer and return non-nil if handled.")

(defvar etaf-keys-help-active-function nil
  "Optional function `(RUNTIME)' returning non-nil while key help is open.")

(defvar etaf-keys-close-function nil
  "Optional zero-argument function run by fallback `q' when unbound by the app.")

(defvar etaf-keys-reserved-event-functions nil
  "Abnormal hook of zero-argument functions returning extra reserved event vectors
that extension key layers cannot bind.")

;;;; User configuration

(defgroup etaf-keys nil
  "Keyboard navigation, base fallback bindings and input preferences for ETAF."
  :group 'applications)

(defun etaf--keys-set-option (symbol value)
  "Set custom option SYMBOL to VALUE and refresh mounted ETAF keymap stacks."
  (set-default symbol value)
  (when (and (fboundp 'etaf-keys-rebuild-base-maps) (not (autoloadp (symbol-function 'etaf-keys-rebuild-base-maps))))
    (etaf-keys-rebuild-base-maps)))

(defcustom etaf-key-standard-actions
  '((:refresh . "g")
    (:theme   . "T")
    (:search  . "/")
    (:close   . "q")
    (:palette . ":")
    (:actions . "."))
  "Default key sequences for semantic action slots in `etaf-define-keymap'."
  :type '(alist :key-type symbol
                :value-type (choice (const :tag "Unbound" nil) string))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-app-overrides nil
  "Optional user key remapping rules `((SCOPE . ((MATCH . NEW-KEY) ...)) ...)'.
Standard Emacs `(keymap-set APP-MAP KEY COMMAND)' is preferred for static
keymaps; this option additionally remaps semantic slots and legacy `:keys'."
  :type '(alist :key-type (choice (const :tag "All apps" t) symbol)
                :value-type
                (alist :key-type (choice symbol string)
                       :value-type (choice (const :tag "Unbound" nil) string)))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-direction-scheme 'arrows
  "Base fallback direction scheme in `etaf-base-map': `arrows' or `vim'.
Application keymaps sit above `etaf-base-map' and always win cleanly without
conflict errors."
  :type '(choice (const :tag "Arrows" arrows)
                 (const :tag "Vim (h/j/k/l fallback)" vim))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-control-directions t
  "When non-nil, unbound `C-n', `C-p', `C-b' and `C-f' run `etaf-direction'."
  :type 'boolean
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-edit-submit "C-c C-c"
  "Default submission key sequence in ETAF in-place text inputs."
  :type 'string
  :group 'etaf-keys)

(defcustom etaf-key-edit-cancel "C-c C-k"
  "Default cancel-and-restore key sequence in ETAF in-place text inputs."
  :type 'string
  :group 'etaf-keys)

(defcustom etaf-key-focus-echo t
  "When non-nil, show a focused Host's `:help-echo' quietly in the echo area."
  :type 'boolean
  :group 'etaf-keys)

(defcustom etaf-key-auto-ascii-on-navigation t
  "When non-nil, switch back to ASCII input when returning to `navigation' state."
  :type 'boolean
  :group 'etaf-keys)

(defvar etaf-key-navigation-enter-hook nil
  "Hook run with `(RUNTIME)' when an ETAF Runtime enters `navigation' state.")

;;;; Static keymap registry & `etaf-define-keymap'

(defvar-local etaf--keys-alist nil
  "Single emulation keymap slot owning the Runtime buffer's keyboard state.")
(put 'etaf--keys-alist 'permanent-local t)

(add-to-list 'emulation-mode-map-alists 'etaf--keys-alist)

(defvar etaf--keymap-doc-table (make-hash-table :test #'eq :weakness 'key)
  "Weak metadata table mapping keymaps (and symbols) to `(:group :entries)'.")

(defun etaf--keys-event (key)
  "Return the event vector of KEY, a `kbd' string or a key vector."
  (vconcat (if (stringp key) (kbd key) key)))

(defun etaf--keys-pointer-event-p (events)
  "Return non-nil when event vector EVENTS starts with a pointer/wheel event."
  (and (> (length events) 0)
       (symbolp (aref events 0))
       (string-match-p "mouse\\|wheel\\|drag" (symbol-name (aref events 0)))
       t))

(defun etaf--keys-prefix-p (prefix sequence)
  "Return non-nil when PREFIX is a proper prefix of SEQUENCE."
  (and (< (length prefix) (length sequence))
       (equal prefix (substring sequence 0 (length prefix)))))

(defun etaf--keys-overlap-p (a b)
  "Return non-nil when key vectors A and B are equal or prefix-conflict."
  (or (equal a b)
      (etaf--keys-prefix-p a b)
      (etaf--keys-prefix-p b a)))

(defun etaf--keys-reserved-events ()
  "Return non-printable interrupt events reserved against extension/input maps.
Ordinary letters, digits, punctuation, Tab and arrows are never reserved."
  (list [escape] [?\C-g]))

;;;###autoload
(defun etaf-keys-reserved-events ()
  "Return event vectors reserved against extension key layers and input maps."
  (let ((events (copy-sequence (etaf--keys-reserved-events))))
    (dolist (fn etaf-keys-reserved-event-functions)
      (when (functionp fn)
        (dolist (ev (ignore-errors (funcall fn)))
          (when (and (vectorp ev) (> (length ev) 0))
            (push ev events)))))
    events))

;;;###autoload
(defun etaf-keys-keymap-metadata (map &optional sym)
  "Return recorded help metadata plist `(:name :group :entries)' for MAP or SYM."
  (or (and sym (gethash sym etaf--keymap-doc-table))
      (and map (gethash map etaf--keymap-doc-table))))

;;;###autoload
(defun etaf-keymap-reserved-events (keymap)
  "Return field/panel-reserved navigation events bound at top level of KEYMAP."
  (when (keymapp keymap)
    (let ((reserved (append (etaf--keys-reserved-events)
                            (list (vconcat (kbd "TAB"))
                                  (vconcat (kbd "<tab>"))
                                  (vconcat (kbd "S-TAB"))
                                  (vconcat (kbd "<backtab>"))
                                  [up] [down] [left] [right])))
          conflicts)
      (map-keymap
       (lambda (event _binding)
         (let ((seq (vector event)))
           (when (member seq reserved)
             (push seq conflicts))))
       keymap)
      (nreverse conflicts))))

(defun etaf--keys-standard-slot-label (slot)
  "Return default readable label for standard semantic action SLOT."
  (pcase slot
    (:refresh "Refresh")
    (:theme   "Toggle theme")
    (:search  "Search")
    (:close   "Close")
    (:palette "Command palette")
    (:actions "Item actions")
    (_ (and (keywordp slot) (substring (symbol-name slot) 1)))))

(defun etaf--keys-ensure-interactive (fn)
  "Return FN directly when a symbol or `commandp', else wrap once interactively."
  (if (or (symbolp fn) (commandp fn))
      fn
    (lambda ()
      (interactive)
      (funcall fn))))

(defun etaf-keymap-define-entries (map name group parent entries)
  "Populate sparse keymap MAP in place with ENTRIES and record help metadata.
NAME is MAP's variable symbol (or nil), GROUP is a human section string,
PARENT is an optional parent keymap, and ENTRIES is a list of
`(KEY COMMAND [LABEL])' specs."
  (unless (keymapp map)
    (signal 'wrong-type-argument (list 'keymapp map)))
  (setcdr map nil)
  (let (doc-entries)
    (dolist (entry entries)
      (let* ((raw-key (nth 0 entry))
             (fn (nth 1 entry))
             (label (or (nth 2 entry)
                        (and (keywordp raw-key)
                             (etaf--keys-standard-slot-label raw-key))))
             (key-spec (if (keywordp raw-key)
                           (cdr (assq raw-key etaf-key-standard-actions))
                         raw-key)))
        (when fn
          (let ((cmd (etaf--keys-ensure-interactive fn)))
            (when (and (or (stringp key-spec) (vectorp key-spec))
                       (> (length (etaf--keys-event key-spec)) 0))
              (define-key map (etaf--keys-event key-spec) cmd))
            (push (list :raw-key raw-key
                        :command fn
                        :bound-command cmd
                        :label label)
                  doc-entries)))))
    (when (keymapp parent)
      (set-keymap-parent map parent))
    (let ((meta (list :name name :group group :entries (nreverse doc-entries))))
      (puthash map meta etaf--keymap-doc-table)
      (when (and name (symbolp name))
        (puthash name meta etaf--keymap-doc-table))))
  map)

;;;###autoload
(defmacro etaf-define-keymap (name &rest body)
  "Define static native Emacs keymap NAME with single-source help metadata.
Leading keyword options:
  `:parent'  Optional parent keymap form.
  `:group'   Human-readable group title shown in `etaf-help' (`?').
  `:doc'     Variable docstring for NAME.
Remaining forms are `(KEY COMMAND [LABEL])' triples where KEY is a `kbd'
string, event vector, or standard slot keyword (`:refresh', `:theme',
`:search', `:close', `:palette', `:actions'), and COMMAND is a named
interactive command symbol (recommended) or zero-argument function."
  (declare (indent 1))
  (let ((parent nil)
        (group nil)
        (doc nil)
        (rest body))
    (when (stringp (car rest))
      (setq doc (pop rest)))
    (while (keywordp (car rest))
      (let ((k (pop rest))
            (v (pop rest)))
        (pcase k
          (:parent (setq parent v))
          (:group (setq group v))
          (:doc (setq doc v))
          (_ (error "Unknown `etaf-define-keymap' keyword: %S" k)))))
    (let ((entry-forms
           (mapcar (lambda (spec)
                     (unless (and (listp spec) (<= 2 (length spec) 3))
                       (error "Invalid `etaf-define-keymap' entry: %S" spec))
                     `(list ,(nth 0 spec) ,(nth 1 spec) ,(nth 2 spec)))
                   rest)))
      `(progn
         (defvar ,name (make-sparse-keymap)
           ,(or doc (format "Static ETAF keymap `%s'." name)))
         (etaf-keymap-define-entries
          ,name ',name ,group ,parent (list ,@entry-forms))))))

(defun etaf--keymap-single-p (value)
  "Return non-nil when VALUE is a keymap or a symbol naming one."
  (or (keymapp value)
      (and (symbolp value) value
           (or (not (boundp value))
               (null (symbol-value value))
               (keymapp (symbol-value value))))))

(defun etaf--keymap-prop-validate (value)
  "Validate Host `:keymap' property VALUE."
  (unless (or (null value)
              (etaf--keymap-single-p value)
              (and (proper-list-p value)
                   (not (keymapp value))
                   (cl-every #'etaf--keymap-single-p value)))
    (signal 'etaf-renderer-error
            (list ":keymap must be a keymap, keymap symbol, list of them, or nil")))
  value)

(defun etaf--resolve-keymap-prop (value)
  "Resolve Host `:keymap' property VALUE into a list of `(MAP . SYM-OR-NIL)'."
  (cond
   ((null value) nil)
   ((keymapp value) (list (cons value nil)))
   ((symbolp value)
    (when (and (boundp value) (keymapp (symbol-value value)))
      (list (cons (symbol-value value) value))))
   ((proper-list-p value)
    (let (out)
      (dolist (item value (nreverse out))
        (cond
         ((keymapp item) (push (cons item nil) out))
         ((and (symbolp item) item (boundp item) (keymapp (symbol-value item)))
          (push (cons (symbol-value item) item) out))))))))

;;;; Base commands (`etaf-base-map' & modal core)

(defconst etaf--keys-printing-events
  (mapcar #'vector (number-sequence ?\s ?~))
  "Single ASCII printing events.")

(defconst etaf--keys-direction-events
  '(([left] . left) ([right] . right) ([up] . up) ([down] . down))
  "Physical arrow events mapped to direction symbols.")

(defconst etaf--keys-control-direction-events
  '(([?\C-b] . left) ([?\C-f] . right) ([?\C-p] . up) ([?\C-n] . down))
  "Emacs control direction events mapped to direction symbols.")

(defconst etaf--keys-vim-direction-events
  '(([?h] . left) ([?j] . down) ([?k] . up) ([?l] . right))
  "Vim direction events mapped to direction symbols.")

(defconst etaf--keys-step-events
  '(([left] . (-1 . 0)) ([right] . (1 . 0)) ([up] . (0 . -1)) ([down] . (0 . 1))
    ([?\C-b] . (-1 . 0)) ([?\C-f] . (1 . 0)) ([?\C-p] . (0 . -1)) ([?\C-n] . (0 . 1)))
  "Events stepping a focused separator or slider with `(DX . DY)' cells.")

(defconst etaf--keys-toggle-roles
  '("checkbox" "switch" "radio" "menuitemcheckbox" "menuitemradio")
  "ARIA roles whose focused control toggles on unbound `SPC'.")

(defconst etaf--keys-page-down-events
  (list (vconcat (kbd "C-v")) (vconcat (kbd "<next>")) (vconcat (kbd "<kp-next>"))
        (vconcat (kbd "M-n")))
  "Default page-down events.")

(defconst etaf--keys-page-up-events
  (list (vconcat (kbd "M-v")) (vconcat (kbd "<prior>")) (vconcat (kbd "<kp-prior>"))
        (vconcat (kbd "M-p")) (vconcat (kbd "S-SPC"))
        (vconcat (kbd "<backspace>")) (vconcat (kbd "DEL")))
  "Default page-up events.")

(defun etaf--keys-props (runtime ref)
  "Return RUNTIME's committed semantic props of Host REF without copying."
  (let ((seg (etaf--runtime-host-seg runtime ref)))
    (and seg (etaf--host-props (etaf--seg-data seg)))))

(defun etaf--keys-boundary-p (runtime ref)
  "Return non-nil when REF bounds keyboard operation in RUNTIME."
  (let ((props (etaf--keys-props runtime ref)))
    (memq (plist-get props :focus-scope) '(local modal))))

(defun etaf--keys-chain (runtime &optional from)
  "Return RUNTIME's active Host chain from FROM or focus/point outward.
Stops at the nearest `:focus-scope' (`local' or `modal') boundary."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (mount (and (buffer-live-p buffer) (ebox-buffer-mount buffer)))
         (scope (and mount (ebox-focus-scope buffer)))
         (focus (and mount (ebox-focused-node buffer)))
         (focus-ref (and focus (etaf-runtime-node-host-ref runtime focus)))
         (local (and focus-ref
                     (cl-some (lambda (ref)
                                (eq (plist-get (etaf--keys-props runtime ref)
                                               :focus-scope)
                                    'local))
                              (cons focus-ref
                                    (etaf-runtime-host-ancestor-refs runtime focus-ref)))))
         (here (and mount (null from) (not local)
                    (with-current-buffer buffer (ebox-node-at (point) buffer))))
         (node (or (and from (etaf-runtime-host-node runtime from))
                   (if (and focus (or local (null here) (eq here focus)
                                      (ebox-node-ancestor-p focus here)))
                       focus
                     (or here focus))
                   scope))
         (node (if (and node scope
                        (or (eq node scope) (ebox-node-ancestor-p scope node)))
                   node
                 scope))
         (ref (and node (etaf-runtime-node-host-ref runtime node)))
         chain)
    (when ref
      (catch 'done
        (dolist (each (cons ref (etaf-runtime-host-ancestor-refs runtime ref)))
          (push each chain)
          (when (etaf--keys-boundary-p runtime each)
            (throw 'done nil)))))
    (nreverse chain)))

(defun etaf--keys-scope-root (runtime &optional from)
  "Return the keyboard navigation root node of RUNTIME."
  (let ((buffer (etaf-runtime-buffer runtime)))
    (when (and (buffer-live-p buffer) (ebox-buffer-mount buffer))
      (with-current-buffer buffer
        (let ((ref (car (last (etaf--keys-chain runtime from)))))
          (if (etaf--keys-boundary-p runtime ref)
              (etaf-runtime-host-node runtime ref)
            (ebox-focus-scope (current-buffer))))))))

(defun etaf--keys-scope-stops (runtime)
  "Return RUNTIME's engine-ordered focus stops within its keyboard scope."
  (let ((root (etaf--keys-scope-root runtime)))
    (when root
      (cl-remove-if-not
       (lambda (node) (or (eq root node) (ebox-node-ancestor-p root node)))
       (ebox-focus-stops (etaf-runtime-buffer runtime))))))

(defun etaf--keys-dismiss-ref (runtime chain)
  "Return the nearest enabled Host in CHAIN with an `:on-dismiss' handler."
  (cl-find-if (lambda (ref)
                (let ((props (etaf--keys-props runtime ref)))
                  (and (functionp (plist-get props :on-dismiss))
                       (not (plist-get props :disabled)))))
              chain))

(defun etaf--keys-activation-ref (runtime chain)
  "Return the nearest Host in CHAIN that `etaf-activate' would press."
  (catch 'found
    (dolist (ref chain)
      (let ((props (etaf--keys-props runtime ref)))
        (cond
         ((plist-get props :disabled) (throw 'found nil))
         ((etaf--event-handler runtime ref 'press) (throw 'found ref))
         ((etaf--interaction-boundary-p props) (throw 'found nil)))))
    nil))

(defun etaf--keys-toggle-activation-ref (runtime chain)
  "Return the nearest toggle-role control in CHAIN that unbound `SPC' toggles."
  (when-let* ((ref (etaf--keys-activation-ref runtime chain))
              (props (etaf--keys-props runtime ref))
              (role (plist-get props :role)))
    (let ((name (if (symbolp role) (symbol-name role) (format "%s" role))))
      (when (member name etaf--keys-toggle-roles)
        ref))))

(defun etaf--keys-base-cmd (name fn)
  "Create an uninterned interactive command symbol NAME calling FN (no `M-x' leak)."
  (let ((sym (make-symbol (symbol-name name))))
    (fset sym (lambda () (interactive) (funcall fn)))
    sym))

(defun etaf--keys-app-quit-or-close ()
  "Close the current ETAF application buffer, or quit the window."
  (if (functionp etaf-keys-close-function)
      (funcall etaf-keys-close-function)
    (quit-window)))

(defun etaf--keys-interactive-runtime (&optional runtime)
  "Return mounted RUNTIME or signal `user-error' when invoked interactively."
  (let ((rt (or runtime (etaf-current-runtime)
                (etaf-runtime-for-buffer (current-buffer)))))
    (if (and (etaf-runtime-p rt) (etaf-runtime-mounted-p rt))
        rt
      (if runtime
          (etaf-runtime-require-mounted runtime)
        (user-error "The ETAF Runtime is no longer mounted")))))

(defun etaf--keys-dismiss-dwim (&optional from-quit-p)
  "Pop one active modal, transient or dismissable layer on current Runtime.
When FROM-QUIT-P is non-nil (`C-g') and no layer is open, run `keyboard-quit'."
  (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (if (not (and runtime (etaf-runtime-mounted-p runtime)))
        (if from-quit-p
            (keyboard-quit)
          (user-error "The ETAF Runtime is no longer mounted"))
      (let* ((chain (etaf--keys-chain runtime))
             (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain)))))
             (dismiss-ref (etaf--keys-dismiss-ref runtime chain))
             (rt-dismiss (and (not boundary-p)
                              (etaf-runtime-ext-get runtime 'dismiss-handler))))
        (cond
         ((cl-some (lambda (fn)
                     (and (functionp fn) (funcall fn runtime nil)))
                   etaf-keys-dismiss-functions)
          t)
         (dismiss-ref
          (etaf-dispatch-event runtime dismiss-ref 'dismiss))
         ((functionp rt-dismiss)
          (etaf--keys-run runtime nil rt-dismiss))
         (from-quit-p
          (keyboard-quit))
         (t nil))))))

(defun etaf--keys-has-dismissable-layer-p (runtime)
  "Return non-nil when RUNTIME currently has an active dismissable layer."
  (let* ((chain (etaf--keys-chain runtime))
         (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain))))))
    (and (or (cl-some (lambda (fn)
                        (and (functionp fn) (funcall fn runtime t)))
                      etaf-keys-dismiss-functions)
             (and (functionp etaf-keys-help-active-function)
                  (funcall etaf-keys-help-active-function runtime))
             (etaf--keys-dismiss-ref runtime chain)
             (and (not boundary-p)
                  (functionp (etaf-runtime-ext-get runtime 'dismiss-handler))))
         t)))

(defun etaf--keys-tab-forward (&optional runtime)
  "Cycle workspace `:pane' containers on `Tab', or step form/focus stops."
  (setq runtime (etaf--keys-interactive-runtime runtime))
  (let* ((chain (etaf--keys-chain runtime))
         (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain))))))
    (unless (and (not boundary-p)
                 (functionp etaf-keys-pane-cycle-function)
                 (funcall etaf-keys-pane-cycle-function runtime 1))
      (etaf-focus-next runtime))))

(defun etaf--keys-tab-backward (&optional runtime)
  "Cycle workspace `:pane' containers backward on `S-Tab', or step focus stops."
  (setq runtime (etaf--keys-interactive-runtime runtime))
  (let* ((chain (etaf--keys-chain runtime))
         (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain))))))
    (unless (and (not boundary-p)
                 (functionp etaf-keys-pane-cycle-function)
                 (funcall etaf-keys-pane-cycle-function runtime -1))
      (etaf-focus-previous runtime))))

(defun etaf--keys-focus-first-stop ()
  "Focus the first stop in the current keyboard scope."
  (let ((rt (etaf--keys-interactive-runtime)))
    (ebox-focus-edge nil (etaf-runtime-buffer rt) (etaf--keys-scope-root rt))))

(defun etaf--keys-focus-last-stop ()
  "Focus the last stop in the current keyboard scope."
  (let ((rt (etaf--keys-interactive-runtime)))
    (ebox-focus-edge t (etaf-runtime-buffer rt) (etaf--keys-scope-root rt))))

(defun etaf--keys-space-dwim ()
  "Toggle a focused checkbox/switch/radio on `SPC', else scroll one page down."
  (let* ((rt (etaf--keys-interactive-runtime))
         (chain (etaf--keys-chain rt)))
    (if (etaf--keys-toggle-activation-ref rt chain)
        (etaf-activate rt)
      (ebox-scroll-page-down))))

(defun etaf--keys-search-focus ()
  "Focus and activate the search input in the current ETAF Runtime, if any."
  (let* ((rt (etaf--keys-interactive-runtime))
         (pane-info (and (functionp etaf-keys-pane-provider-function)
                         (funcall etaf-keys-pane-provider-function rt)))
         (panes (plist-get pane-info :panes))
         (spane (cl-find 'search panes :key (lambda (p) (plist-get p :id))))
         (target
          (or (and spane (plist-get spane :enter))
              (catch 'hit
                (dolist (entry (etaf-runtime-host-props-entries rt))
                  (let* ((ref (car entry))
                         (props (cdr entry))
                         (role (plist-get props :role)))
                    (when (and (not (plist-get props :disabled))
                               (or (eq role 'searchbox)
                                   (equal role "searchbox")))
                      (throw 'hit ref))))
                nil))))
    (unless (and target (etaf-runtime-host-node rt target))
      (user-error "No search input in this view"))
    (etaf-focus rt target)
    (when (etaf--event-handler rt target 'press)
      (etaf-dispatch-event rt target 'press))))

(defun etaf--keys-lower-buffer-binding (event)
  "Return non-nil when a non-global buffer map below ETAF binds EVENT."
  (let* ((emulation-mode-map-alists
          (cdr (memq 'etaf--keys-alist emulation-mode-map-alists)))
         (global (current-global-map)))
    (cl-some (lambda (m)
               (unless (eq m global)
                 (let ((hit (lookup-key m event t)))
                   (and hit (not (numberp hit))))))
             (current-active-maps nil nil))))

(defconst etaf--keys-boundary-guard-map
  (let ((map (make-sparse-keymap)))
    (dolist (event etaf--keys-printing-events)
      (define-key map event #'ignore))
    map)
  "Immutable parent map isolating unbound printing keys inside modal boundaries.")

(defun etaf--keys-make-fallback-item (event default-cmd)
  "Return a `menu-item' running DEFAULT-CMD unless a lower buffer map binds EVENT."
  (list 'menu-item "" nil
        :filter (lambda (_binding)
                  (unless (etaf--keys-lower-buffer-binding event)
                    default-cmd))))

(defconst etaf--keys-canvas-fallback-map
  (let ((map (make-sparse-keymap)))
    (dolist (event etaf--keys-printing-events)
      (let ((cmd (cond ((equal event [?n]) #'ebox-scroll-down)
                       ((equal event [?p]) #'ebox-scroll-up)
                       (t #'undefined))))
        (define-key map event (etaf--keys-make-fallback-item event cmd))))
    map)
  "Canvas fallback map with lowest-priority `n'/`p' scroll defaults.")

(defvar etaf-base-map (make-sparse-keymap)
  "Lowest-priority base keymap inherited by ETAF workspace buffers.
Reserves zero letters or digits against application keymaps: any key bound in
an application or pane keymap naturally overrides `etaf-base-map'.")

(defvar etaf--modal-base-map (make-sparse-keymap)
  "Base fallback keymap inside `:focus-scope' (`modal' or `local') boundaries.")

(defconst etaf--cmd-dismiss (etaf--keys-base-cmd 'etaf-dismiss #'etaf--keys-dismiss-dwim))
(defconst etaf--cmd-app-close (etaf--keys-base-cmd 'etaf-close #'etaf--keys-app-quit-or-close))

(defun etaf--keys-pre-command ()
  "Intercept `keyboard-quit' (`C-g') to pop one dismissable ETAF layer first."
  (when (eq this-command 'keyboard-quit)
    (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
      (when (and (etaf-runtime-mounted-p runtime)
                 (etaf--keys-has-dismissable-layer-p runtime))
        (setq this-command etaf--cmd-dismiss)))))
(defconst etaf--cmd-search (etaf--keys-base-cmd 'etaf-search #'etaf--keys-search-focus))
(defconst etaf--cmd-tab-fwd (etaf--keys-base-cmd 'etaf-tab-forward #'etaf--keys-tab-forward))
(defconst etaf--cmd-tab-bwd (etaf--keys-base-cmd 'etaf-tab-backward #'etaf--keys-tab-backward))
(defconst etaf--cmd-dir-up (etaf--keys-base-cmd 'etaf-direction-up (lambda () (etaf-direction 'up (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-dir-down (etaf--keys-base-cmd 'etaf-direction-down (lambda () (etaf-direction 'down (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-dir-left (etaf--keys-base-cmd 'etaf-direction-left (lambda () (etaf-direction 'left (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-dir-right (etaf--keys-base-cmd 'etaf-direction-right (lambda () (etaf-direction 'right (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-edge-first (etaf--keys-base-cmd 'etaf-focus-first #'etaf--keys-focus-first-stop))
(defconst etaf--cmd-edge-last (etaf--keys-base-cmd 'etaf-focus-last #'etaf--keys-focus-last-stop))
(defconst etaf--cmd-space (etaf--keys-base-cmd 'etaf-space #'etaf--keys-space-dwim))

;;;###autoload
(defun etaf-keys-bind-fallback (map key command)
  "Bind KEY in MAP to COMMAND only when no lower buffer map claims KEY."
  (let ((ev (etaf--keys-event key)))
    (when (> (length ev) 0)
      (define-key map ev (etaf--keys-make-fallback-item ev command)))))

(defun etaf--keys-bind-navigation-primitives (map modal-p)
  "Populate shared navigation primitives on MAP (MODAL-P restricts workspace keys)."
  (when modal-p
    (define-key map [escape] etaf--cmd-dismiss))
  (unless modal-p
    (define-key map (kbd "q") (etaf--keys-make-fallback-item [?q] etaf--cmd-app-close))
    (define-key map (kbd "/") (etaf--keys-make-fallback-item [?/] etaf--cmd-search)))
  (dolist (fn etaf-keys-base-binding-functions)
    (when (functionp fn)
      (funcall fn map modal-p)))
  (dolist (ev (list (vconcat (kbd "TAB")) (vconcat (kbd "<tab>"))))
    (define-key map ev (if modal-p #'etaf-focus-next etaf--cmd-tab-fwd)))
  (dolist (ev (list (vconcat (kbd "S-TAB")) (vconcat (kbd "<backtab>"))))
    (define-key map ev (if modal-p #'etaf-focus-previous etaf--cmd-tab-bwd)))
  (define-key map [up] etaf--cmd-dir-up)
  (define-key map [down] etaf--cmd-dir-down)
  (define-key map [left] etaf--cmd-dir-left)
  (define-key map [right] etaf--cmd-dir-right)
  (when etaf-key-control-directions
    (define-key map [?\C-p] etaf--cmd-dir-up)
    (define-key map [?\C-n] etaf--cmd-dir-down)
    (define-key map [?\C-b] etaf--cmd-dir-left)
    (define-key map [?\C-f] etaf--cmd-dir-right))
  (when (eq etaf-direction-scheme 'vim)
    (define-key map [?k] etaf--cmd-dir-up)
    (define-key map [?j] etaf--cmd-dir-down)
    (define-key map [?h] etaf--cmd-dir-left)
    (define-key map [?l] etaf--cmd-dir-right))
  (define-key map [home] etaf--cmd-edge-first)
  (define-key map [?\M-<] etaf--cmd-edge-first)
  (define-key map [end] etaf--cmd-edge-last)
  (define-key map [?\M->] etaf--cmd-edge-last)
  (define-key map [13] #'etaf-activate)
  (define-key map [return] #'etaf-activate)
  (define-key map [32] (if modal-p
                           (lambda ()
                             (interactive)
                             (let* ((rt (etaf--keys-interactive-runtime))
                                    (ch (etaf--keys-chain rt)))
                               (when (etaf--keys-toggle-activation-ref rt ch)
                                 (etaf-activate rt))))
                         (etaf--keys-make-fallback-item [32] etaf--cmd-space)))
  (unless modal-p
    (dolist (ev etaf--keys-page-down-events)
      (define-key map ev (etaf--keys-make-fallback-item ev #'ebox-scroll-page-down)))
    (dolist (ev etaf--keys-page-up-events)
      (define-key map ev (etaf--keys-make-fallback-item ev #'ebox-scroll-page-up)))))

(defun etaf--keys-rebuild-base-maps ()
  "Rebuild `etaf-base-map' and `etaf--modal-base-map' from user options and hooks."
  (setcdr etaf-base-map nil)
  (etaf--keys-bind-navigation-primitives etaf-base-map nil)
  (set-keymap-parent etaf-base-map etaf--keys-canvas-fallback-map)
  (setcdr etaf--modal-base-map nil)
  (etaf--keys-bind-navigation-primitives etaf--modal-base-map t)
  (set-keymap-parent etaf--modal-base-map etaf--keys-boundary-guard-map))

;;;###autoload
(defun etaf-keys-rebuild-base-maps ()
  "Rebuild `etaf-base-map' and refresh keymap stacks across mounted Runtimes."
  (etaf--keys-rebuild-base-maps)
  (when (fboundp 'etaf--keys-sync-all)
    (etaf--keys-sync-all)))

(etaf--keys-rebuild-base-maps)

;;;; Legacy `:keys' compile-once compatibility bridge & overrides

(defun etaf--keys-override-matches-p (match raw-key base-ev fn)
  "Return non-nil when override MATCH targets `(RAW-KEY BASE-EV FN)'."
  (cond
   ((keywordp match) (eq raw-key match))
   ((symbolp match) (and (symbolp fn) (eq fn match)))
   ((or (stringp match) (vectorp match))
    (and base-ev (equal (etaf--keys-event match) base-ev)))
   (t nil)))

(defun etaf--keys-find-override (runtime raw-key base-ev fn)
  "Look up a user override `(t . NEW-KEY)' for entry in RUNTIME, or nil."
  (when etaf-key-app-overrides
    (let* ((meta (and runtime (etaf-runtime-ext-get runtime 'meta-snapshot)))
           (app (plist-get meta :app))
           (scopes (delq nil (list (and app (assq app etaf-key-app-overrides))
                                   (assq t etaf-key-app-overrides))))
           result)
      (catch 'hit
        (dolist (scope scopes)
          (dolist (rule (cdr scope))
            (when (and (consp rule)
                       (etaf--keys-override-matches-p (car rule) raw-key base-ev fn))
              (setq result (cons t (cdr rule)))
              (throw 'hit nil)))))
      result)))

(defun etaf--keys-resolve-entry-key (runtime entry)
  "Resolve effective key string/vector for `:keys' ENTRY in RUNTIME, or nil."
  (let* ((raw-key (car entry))
         (fn (nth 1 entry))
         (base-key (if (keywordp raw-key)
                       (cdr (assq raw-key etaf-key-standard-actions))
                     raw-key))
         (base-ev (and (or (stringp base-key) (vectorp base-key))
                       (let ((ev (etaf--keys-event base-key)))
                         (and (> (length ev) 0) ev))))
         (override (etaf--keys-find-override runtime raw-key base-ev fn))
         (reserved (etaf--keys-reserved-events)))
    (if override
        (let ((new-key (cdr override)))
          (when (or (stringp new-key) (vectorp new-key))
            (let ((ev (etaf--keys-event new-key)))
              (if (and (> (length ev) 0)
                       (not (member (vector (aref ev 0)) reserved)))
                  new-key
                base-key))))
      (when (and base-ev (not (member (vector (aref base-ev 0)) reserved)))
        base-key))))

(defun etaf--keys-validate (keys)
  "Validate legacy Host `:keys' list KEYS."
  (unless (proper-list-p keys)
    (signal 'etaf-renderer-error
            (list ":keys must be a list of (KEY COMMAND [LABEL])")))
  (let ((reserved (etaf--keys-reserved-events))
        seen
        seen-slots)
    (dolist (entry keys)
      (unless (and (proper-list-p entry) (<= 2 (length entry) 4)
                   (or (stringp (car entry))
                       (vectorp (car entry))
                       (keywordp (car entry)))
                   (functionp (nth 1 entry))
                   (or (null (nth 2 entry)) (stringp (nth 2 entry)))
                   (or (< (length entry) 4)
                       (null (nth 3 entry))
                       (symbolp (nth 3 entry))
                       (stringp (nth 3 entry))))
        (signal 'etaf-renderer-error
                (list (format ":keys entry must be (KEY COMMAND [LABEL [TARGET-REF]]): %S" entry))))
      (let* ((raw-key (car entry))
             (eff-key (if (keywordp raw-key)
                          (progn
                            (when (memq raw-key seen-slots)
                              (signal 'etaf-renderer-error
                                      (list (format ":keys binds duplicate action slot %S"
                                                    raw-key))))
                            (push raw-key seen-slots)
                            (cdr (assq raw-key etaf-key-standard-actions)))
                        raw-key)))
        (when (or (not (keywordp raw-key)) eff-key)
          (let ((events (etaf--keys-event eff-key)))
            (when (= (length events) 0)
              (signal 'etaf-renderer-error
                      (list (format ":keys entry binds no key: %S" entry))))
            (when (member (vector (aref events 0)) reserved)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s binds a reserved interrupt key"
                                    (key-description events)))))
            (when (member events seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys binds duplicate key %s in the same scope"
                                    (key-description events)))))
            (when (cl-some (lambda (other)
                             (or (etaf--keys-prefix-p other events)
                                 (etaf--keys-prefix-p events other)))
                           seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s conflicts with a prefix binding"
                                    (key-description events)))))
            (push events seen))))))
  keys)

(defun etaf--keys-run (runtime ref command)
  "Execute COMMAND for Host REF in RUNTIME inside an event batch boundary."
  (unless (etaf-runtime-mounted-p runtime)
    (user-error "The ETAF Runtime is no longer mounted"))
  (when (symbolp command) (setq this-command command))
  (let ((etaf--current-frame (etaf--frame-set-runtime runtime))
        (etaf--current-event (list :runtime runtime :host-ref ref
                                   :kind 'key :payload nil)))
    (etaf-runtime-event-begin runtime)
    (unwind-protect
        (let ((boundary (etaf--boundary-for-host runtime ref)))
          (if boundary
              (condition-case err
                  (if (commandp command)
                      (call-interactively command)
                    (funcall command))
                (error
                 (etaf-call-with-batch
                  (lambda () (etaf--boundary-trip boundary err 'event)))
                 nil))
            (if (commandp command)
                (call-interactively command)
              (funcall command))))
      (etaf-runtime-event-end runtime))))

(defun etaf--keys-weak-cmd (runtime ref fn)
  "Return a named command symbol invoking FN for REF without retaining RUNTIME."
  (let ((refs (make-hash-table :test #'eq :weakness 'value :size 3))
        (sym (make-symbol (if (symbolp fn) (symbol-name fn) "etaf-key-command"))))
    (puthash 'runtime runtime refs)
    (puthash 'ref ref refs)
    (puthash 'fn fn refs)
    (fset sym
          (lambda ()
            (interactive)
            (let ((rt (gethash 'runtime refs))
                  (r (gethash 'ref refs))
                  (f (gethash 'fn refs)))
              (unless (and rt (etaf-runtime-mounted-p rt) f)
                (user-error "The ETAF key binding is no longer available"))
              (etaf--keys-run rt r f))))
    sym))

(defun etaf--keys-compile-legacy-host (runtime ref keys source)
  "Compile legacy `:keys' list KEYS on Host REF once and return a keymap."
  (let* ((host-seg (etaf--runtime-host-seg runtime ref))
         (host (and host-seg (etaf--seg-data host-seg)))
         (cached (and host (etaf--host-legacy-keymap host)))
         (app (plist-get (etaf-runtime-ext-get runtime 'meta-snapshot) :app))
         (cache-key (list keys source app etaf-key-standard-actions etaf-key-app-overrides)))
    (if (and (consp cached) (equal (car cached) cache-key))
        (cdr cached)
      (let ((map (make-sparse-keymap))
            doc-entries)
        (dolist (entry keys)
          (let* ((raw-key (car entry))
                 (fn (nth 1 entry))
                 (label (or (nth 2 entry)
                            (and (keywordp raw-key)
                                 (etaf--keys-standard-slot-label raw-key))))
                 (eff-key (etaf--keys-resolve-entry-key runtime entry))
                 (ev (and eff-key (etaf--keys-event eff-key)))
                 (wcmd (and ev (not (etaf--keys-pointer-event-p ev))
                            (etaf--keys-weak-cmd runtime ref fn))))
            (when wcmd
              (define-key map ev wcmd))
            (push (list :raw-key raw-key
                        :eff-key eff-key
                        :events (and wcmd ev)
                        :command fn
                        :bound-command wcmd
                        :label label
                        :legacy-p t)
                  doc-entries)))
        (puthash map (list :group source :entries (nreverse doc-entries))
                 etaf--keymap-doc-table)
        (when host
          (setf (etaf--host-legacy-keymap host) (cons cache-key map)))
        map))))

(defun etaf--keys-source-name (runtime ref)
  "Return human-readable source name for Host REF in RUNTIME."
  (or (when-let* ((props (etaf--keys-props runtime ref)))
        (or (plist-get (plist-get props :pane) :label)
            (plist-get (plist-get props :region) :label)
            (let ((lbl (plist-get props :aria-label)))
              (and lbl (not (string-empty-p (format "%s" lbl)))
                   (format "%s" lbl)))))
      (and (symbolp ref) (symbol-name ref))))

(defun etaf--keys-override-overlay-map (runtime maps)
  "Build a thin override map if `etaf-key-app-overrides' remaps static MAPS."
  (when (and etaf-key-app-overrides maps)
    (let ((ov-map nil))
      (dolist (pair maps)
        (when-let* ((meta (or (and (cdr pair) (gethash (cdr pair) etaf--keymap-doc-table))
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
                (unless ov-map (setq ov-map (make-sparse-keymap)))
                (when base-ev (define-key ov-map base-ev #'undefined))
                (when-let* ((new-k (cdr ov))
                            (new-ev (and (or (stringp new-k) (vectorp new-k))
                                         (etaf--keys-event new-k))))
                  (unless (member (vector (aref new-ev 0)) (etaf--keys-reserved-events))
                    (define-key ov-map new-ev
                                (or (plist-get entry :bound-command)
                                    (etaf--keys-ensure-interactive fn))))))))))
      ov-map)))

;;;; O(1) Scope Stack Composition

(defun etaf--keys-compile-layers-map (runtime)
  "Compile RUNTIME's registered extension key layers into a sparse keymap."
  (let ((map (make-sparse-keymap))
        (bound nil))
    (dolist (pair (etaf-runtime-ext-get runtime 'key-layers))
      (dolist (entry (plist-get (cdr pair) :entries))
        (let ((ev (car entry))
              (cmd (nth 1 entry)))
          (unless (cl-some (lambda (other) (etaf--keys-overlap-p ev other)) bound)
            (push ev bound)
            (define-key map ev (etaf--keys-weak-cmd runtime nil cmd))))))
    map))

(defun etaf--keys-collect-pointer-map (runtime)
  "Return a dynamic pointer/wheel keymap if any Host in RUNTIME declares one."
  (let ((table (etaf-runtime-ext-get runtime 'key-hosts))
        events)
    (when (and table (> (hash-table-count table) 0))
      (maphash
       (lambda (_ref seg)
         (dolist (binding (plist-get (etaf--host-props (etaf--seg-data seg)) :keys))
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
                                (when (and (etaf-runtime-mounted-p runtime)
                                           (eq (or (etaf-runtime-ext-get runtime 'key-state)
                                                   'navigation)
                                               'navigation))
                                  (let* ((event last-input-event)
                                         (pos (and (consp event) (consp (cdr event))
                                                   (event-start event)))
                                         (pt (and pos (posn-point pos)))
                                         (buf (etaf-runtime-buffer runtime))
                                         (node (and (integer-or-marker-p pt)
                                                    (ebox-node-at pt buf)))
                                         (pref (and node (etaf-runtime-node-host-ref runtime node)))
                                         (chain (etaf--keys-chain runtime pref)))
                                    (catch 'hit
                                      (dolist (r chain)
                                        (let ((props (etaf--keys-props runtime r)))
                                          (unless (plist-get props :disabled)
                                            (dolist (b (plist-get props :keys))
                                              (when-let* ((ek (etaf--keys-resolve-entry-key runtime b)))
                                                (when (equal (etaf--keys-event ek) e)
                                                  (throw 'hit
                                                         (etaf--keys-weak-cmd
                                                          runtime r (nth 1 b)))))))))
                                      nil))))))))
        pmap))))

(defun etaf--keys-collect-subhost-map (runtime root-ref)
  "Return a point-aware `:filter' keymap when non-root Hosts bind keyboard keys."
  (let ((table (etaf-runtime-ext-get runtime 'key-hosts))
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
          (define-key
           smap ev
           (list 'menu-item "" nil
                 :filter
                 (let ((e ev))
                   (lambda (_b)
                     (when (and (etaf-runtime-mounted-p runtime)
                                (eq (or (etaf-runtime-ext-get runtime 'key-state)
                                        'navigation)
                                    'navigation))
                       (let* ((live-chain (etaf--keys-chain runtime))
                              (return-p (member e '([13] [return])))
                              (pressed (and return-p
                                            (etaf--keys-activation-ref runtime live-chain)))
                              (p-pos (and pressed
                                          (cl-position pressed live-chain :test #'equal))))
                         (catch 'hit
                           (let ((idx 0))
                             (dolist (r live-chain)
                               (when (and p-pos (<= p-pos idx))
                                 (throw 'hit #'etaf-activate))
                               (let ((props (etaf--keys-props runtime r)))
                                 (unless (plist-get props :disabled)
                                   (dolist (pair (etaf--resolve-keymap-prop
                                                  (plist-get props :keymap)))
                                     (let ((hit (lookup-key (car pair) e t)))
                                       (when (and hit (not (numberp hit)) (not (keymapp hit)))
                                         (throw 'hit hit))))
                                   (when-let* ((lkeys (plist-get props :keys)))
                                     (let* ((lmap (etaf--keys-compile-legacy-host
                                                   runtime r lkeys
                                                   (or (etaf--keys-source-name runtime r) "")))
                                            (hit (lookup-key lmap e t)))
                                       (when (and hit (not (numberp hit)) (not (keymapp hit)))
                                         (throw 'hit hit))))))
                               (setq idx (1+ idx))))
                           (cond
                            (return-p #'etaf-activate)
                            ((equal e [32])
                             (if (etaf--keys-toggle-activation-ref runtime live-chain)
                                 #'etaf-activate
                               (unless (etaf--keys-lower-buffer-binding [32])
                                 etaf--cmd-space)))
                            (t nil))))))))))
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
      ;; 1. Active Pane `:keymap' (innermost scope above root app keymap).
      (when-let* ((pmap-spec (and active-pane (plist-get active-pane :keymap)))
                  (resolved (car (etaf--resolve-keymap-prop pmap-spec)))
                  (pmap (car resolved)))
        (let ((plabel (let ((lbl (plist-get active-pane :label)))
                        (if (and (stringp lbl) (not (string-empty-p lbl)))
                            lbl
                          (symbol-name (plist-get active-pane :id))))))
          (push-map pmap (and (symbolp pmap-spec) pmap-spec)
                    plabel
                    'pane (plist-get active-pane :ref))))
      ;; 2. Host chain `:keymap' and cached legacy `:keys' (nearest first).
      (dolist (ref chain)
        (let ((props (etaf--keys-props runtime ref)))
          (unless (plist-get props :disabled)
            (let ((src (or (etaf--keys-source-name runtime ref) default-title))
                  (kind (if (equal ref top-ref) 'application 'pane)))
              (dolist (pair (etaf--resolve-keymap-prop (plist-get props :keymap)))
                (let* ((meta (or (and (cdr pair)
                                      (gethash (cdr pair) etaf--keymap-doc-table))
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

(defun etaf--keys-compose-navigation (runtime scope-info)
  "Compose RUNTIME's active navigation keymap in O(1) from SCOPE-INFO."
  (let* ((chain (plist-get scope-info :chain))
         (boundary-p (plist-get scope-info :boundary-p))
         (records (plist-get scope-info :records))
         (raw-maps (mapcar (lambda (r) (cons (plist-get r :map) (plist-get r :sym)))
                           records))
         (ov-map (etaf--keys-override-overlay-map runtime raw-maps))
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
                       (etaf--keys-collect-subhost-map runtime (car (last chain)))))
         (guard-map nil)
         (stack nil))
    ;; Ensure nearer `:on-press' wins `RET' over an enclosing root map, and
    ;; bind `<escape>' only when a dismissable layer is actually active.
    (when (or (and pressed-ref chain (not (equal pressed-ref (car (last chain)))))
              dismiss-ref
              ext-dismiss-p
              (functionp rt-dismiss))
      (setq guard-map (make-sparse-keymap))
      (when (or dismiss-ref ext-dismiss-p (functionp rt-dismiss))
        (define-key guard-map [escape] etaf--cmd-dismiss))
      (when (and pressed-ref chain
                 (let ((p-pos (cl-position pressed-ref chain :test #'equal))
                       (first-map-ref (plist-get (car records) :ref)))
                   (and p-pos first-map-ref
                        (< p-pos (or (cl-position first-map-ref chain :test #'equal)
                                     most-positive-fixnum)))))
        (define-key guard-map [13] #'etaf-activate)
        (define-key guard-map [return] #'etaf-activate)))
    (when guard-map (push guard-map stack))
    (when ov-map (push ov-map stack))
    (when sub-map (push sub-map stack))
    (dolist (rec records)
      (push (plist-get rec :map) stack))
    ;; Extension modal guard maps (e.g. masking app keys while key help is open)
    ;; sit BELOW the modal's own `:keys' records so modal controls stay active.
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

(defun etaf--keys-sync (runtime &optional force)
  "Synchronize RUNTIME's `etaf--keys-alist' slot in O(1) when scope changes."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buffer (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buffer)
        (let* ((live (ebox-buffer-mount buffer))
               (state (or (etaf-runtime-ext-get runtime 'key-state) 'navigation))
               (session-map (etaf-runtime-ext-get runtime 'key-session-map))
               (chain (and live (eq state 'navigation) (etaf--keys-chain runtime)))
               (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain)))))
               (scope-info (and live (eq state 'navigation)
                                (etaf--keys-collect-scope-maps runtime chain boundary-p)))
               (maps-id (mapcar (lambda (r) (plist-get r :map))
                                (plist-get scope-info :records)))
               (help-p (and (functionp etaf-keys-help-active-function)
                            (funcall etaf-keys-help-active-function runtime)
                            t))
               (ext-dismiss-p (and (cl-some (lambda (fn)
                                              (and (functionp fn)
                                                   (funcall fn runtime t)))
                                            etaf-keys-dismiss-functions)
                                   t))
               (khosts (etaf-runtime-ext-get runtime 'key-hosts))
               (sig (list (and live t)
                          state
                          session-map
                          boundary-p
                          (plist-get scope-info :active-pane)
                          maps-id
                          (and chain (etaf--keys-activation-ref runtime chain))
                          (and chain (etaf--keys-dismiss-ref runtime chain))
                          ext-dismiss-p
                          (and (etaf-runtime-ext-get runtime 'dismiss-handler) t)
                          (and khosts (> (hash-table-count khosts) 1))
                          help-p
                          (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0)
                          etaf-direction-scheme
                          etaf-key-control-directions
                          etaf-key-standard-actions
                          etaf-key-app-overrides)))
          (when (or force (not (equal sig (etaf-runtime-ext-get runtime 'key-cache-sig))))
            (etaf-runtime-ext-put runtime 'key-cache-sig sig)
            (let ((active-map
                   (pcase state
                     ('editing session-map)
                     ('passthrough
                      (let ((layers (etaf--keys-compile-layers-map runtime)))
                        (if session-map
                            (make-composed-keymap (list session-map) layers)
                          layers)))
                     (_
                      (etaf-runtime-ext-put runtime 'key-table scope-info)
                      (and scope-info
                           (etaf--keys-compose-navigation runtime scope-info))))))
              (etaf-runtime-ext-put runtime 'keymap active-map)
              (with-current-buffer buffer
                (setq etaf--keys-alist
                      (when active-map (list (cons t active-map))))))))))))

;;;###autoload
(defun etaf-keys-sync (runtime &optional force)
  "Synchronize mounted RUNTIME's composed keymap stack.
When FORCE is non-nil, bypass the scope cache signature."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-sync runtime force))

;;;###autoload
(defun etaf-keys-chain (runtime &optional from)
  "Return RUNTIME's active Host ref chain from FROM (or focus/point) outward."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-chain runtime from))

;;;###autoload
(defun etaf-keys-boundary-p (runtime ref)
  "Return non-nil when Host REF is a `:focus-scope' boundary in RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-boundary-p runtime ref))

;;;###autoload
(defun etaf-keys-scope-root (runtime &optional from)
  "Return the Ebox root node of RUNTIME's active keyboard scope from FROM."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-scope-root runtime from))

;;;###autoload
(defun etaf-keys-scope-stops (runtime)
  "Return engine-ordered Ebox focus stop nodes inside RUNTIME's active scope."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-scope-stops runtime))

;;;###autoload
(defun etaf-keys-dismiss-ref (runtime chain)
  "Return the nearest enabled Host ref in CHAIN with `:on-dismiss' in RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-dismiss-ref runtime chain))

;;;###autoload
(defun etaf-keys-run (runtime ref command)
  "Execute COMMAND for Host REF in mounted RUNTIME inside an event batch."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-run runtime ref command))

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
(defun etaf-keys-resolve-binding-key (runtime entry)
  "Resolve effective key string or vector for key ENTRY in RUNTIME, or nil."
  (etaf--keys-resolve-entry-key runtime entry))

;;;###autoload
(defun etaf-runtime-key-layers (runtime)
  "Return registered extension key layers alist on RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-runtime-ext-get runtime 'key-layers))

;;;###autoload
(defun etaf-runtime-active-keymap (runtime)
  "Return RUNTIME's currently composed active keymap, or nil."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf-runtime-ext-get runtime 'keymap))

(defun etaf--keys-sync-all ()
  "Refresh composed keymap stacks across all mounted Runtimes."
  (when (boundp 'etaf--runtimes)
    (maphash (lambda (_ runtime)
               (when (etaf-runtime-mounted-p runtime)
                 (etaf--keys-sync runtime t)))
             etaf--runtimes)))

(defun etaf--keys-ensure-ascii-input (runtime)
  "Switch back to ASCII input when RUNTIME returns to `navigation' state."
  (when (and runtime
             (etaf-runtime-mounted-p runtime)
             (eq (or (etaf-runtime-ext-get runtime 'key-state) 'navigation)
                 'navigation))
    (when etaf-key-auto-ascii-on-navigation
      (let ((buf (etaf-runtime-buffer runtime)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when current-input-method
              (condition-case nil (deactivate-input-method) (error nil))))
          (when (and (not noninteractive)
                     (eq (window-buffer (selected-window)) buf)
                     (not (minibufferp (current-buffer)))
                     (not (frame-parent (selected-frame))))
            (cond
             ((fboundp 'sis-set-english)
              (condition-case nil (funcall 'sis-set-english) (error nil)))
             ((fboundp 'mac-select-input-source)
              (condition-case nil
                  (funcall 'mac-select-input-source "com.apple.keylayout.ABC")
                (error nil))))))))
    (run-hook-with-args 'etaf-key-navigation-enter-hook runtime)))

(defun etaf--keys-set-state (runtime state &optional session-map)
  "Transition RUNTIME's single keyboard slot to STATE with optional SESSION-MAP."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((prev (or (etaf-runtime-ext-get runtime 'key-state) 'navigation)))
      (etaf-runtime-ext-put runtime 'key-state state)
      (etaf-runtime-ext-put runtime 'key-session-map session-map)
      (etaf-runtime-ext-rem runtime 'key-cache-sig)
      (etaf--keys-sync runtime t)
      (when (and (eq state 'navigation) (not (eq prev 'navigation)))
        (etaf--keys-ensure-ascii-input runtime)))))

(defun etaf--keys-post-command ()
  "Keep the current Runtime buffer's keymap scope synchronized after commands."
  (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (when (etaf-runtime-mounted-p runtime)
      (etaf--keys-sync runtime))))

;;;; Lifecycle & focus hooks (zero flush/scroll/timer hooks)

(defun etaf--keys-install (runtime)
  "Install RUNTIME's single keyboard emulation slot and minimal hooks."
  (with-current-buffer (etaf-runtime-buffer runtime)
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
  (etaf-runtime-ext-rem runtime 'keymap)
  (etaf-runtime-ext-rem runtime 'key-table)
  (etaf-runtime-ext-rem runtime 'key-cache-sig)
  (let ((buffer (etaf-runtime-buffer runtime)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (remove-hook 'ebox-focus-change-functions #'etaf--keys-focus-change t)
        (remove-hook 'pre-command-hook #'etaf--keys-pre-command t)
        (remove-hook 'post-command-hook #'etaf--keys-post-command t)
        (kill-local-variable 'etaf--keys-alist)))))

(defun etaf--keys-focus-change (previous node)
  "Dispatch `:on-focus-leave'/`:on-focus-enter', notify pane hooks and sync keys."
  (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (let* ((old (and previous (etaf-runtime-node-host-ref runtime previous)))
           (ref (and node (etaf-runtime-node-host-ref runtime node)))
           (left (and old (cons old (etaf-runtime-host-ancestor-refs runtime old))))
           (entered (and ref (cons ref (etaf-runtime-host-ancestor-refs runtime ref))))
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
                       (eq node (ebox-focused-node (etaf-runtime-buffer runtime)))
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
                                 (let ((h (plist-get (etaf--keys-props runtime r) :help-echo)))
                                   (and (stringp h) (not (string-empty-p h)) h)))
                               entered)))
              (let ((message-log-max nil))
                (message "%s" help))))
          (etaf--run-runtime-hooks 'etaf-runtime-focus-change-functions
                                   runtime old-id new-id))))))

;;;; Transient keymaps (`Escape' & `C-g' clean cancel)

(defun etaf--transient-begin (bindings keep-pred on-exit on-cancel prompt)
  "Internal implementation of `etaf-transient-begin'."
  (let ((map (make-sparse-keymap))
        (exited nil)
        (raw-exit nil)
        (has-escape nil))
    (cl-labels
        ((finish ()
           (unless exited
             (setq exited t)
             (when (functionp raw-exit)
               (let ((fn raw-exit))
                 (setq raw-exit nil)
                 (funcall fn)))
             (when (functionp on-exit)
               (funcall on-exit))))
         (cancel ()
           (interactive)
           (finish)
           (when (functionp on-cancel)
             (funcall on-cancel))))
      (cond
       ((keymapp bindings)
        (map-keymap
         (lambda (ev binding)
           (when (or (equal ev ?\C-g) (equal (vector ev) [?\C-g]))
             (signal 'etaf-runtime-error
                     (list "Transient keymap cannot override C-g")))
           (when (or (eq ev 'escape) (equal (vector ev) [escape]))
             (setq has-escape t))
           (define-key map (vector ev) binding))
         bindings))
       ((proper-list-p bindings)
        (dolist (entry bindings)
          (let* ((raw-key (car entry))
                 (cmd (if (consp (cdr entry)) (cadr entry) (cdr entry)))
                 (ev (etaf--keys-event raw-key)))
            (when (and (> (length ev) 0)
                       (equal (vector (aref ev 0)) [?\C-g]))
              (signal 'etaf-runtime-error
                      (list "Transient keymap cannot override C-g")))
            (when (equal ev [escape])
              (setq has-escape t))
            (define-key map ev cmd))))
       (t
        (signal 'etaf-runtime-error
                (list "Transient bindings must be a keymap or list" bindings))))
      (unless has-escape
        (define-key map [escape] #'cancel))
      (define-key map [?\C-g] #'cancel)
      (when (stringp prompt)
        (message "%s" prompt))
      (setq raw-exit
            (set-transient-map
             map
             (when keep-pred
               (lambda () (and (not exited) (funcall keep-pred))))
             #'finish))
      #'finish)))

;;;###autoload
(cl-defun etaf-transient-begin (bindings &key keep-pred on-exit on-cancel prompt)
  "Install a transient keymap with unified `Escape' and `C-g' cancellation.
BINDINGS is a sparse keymap or list of `(KEY COMMAND)' pairs.  Signals
`etaf-runtime-error' if BINDINGS attempts to override `C-g'.  Both `Escape'
and `C-g' cancel cleanly via ON-CANCEL; ON-EXIT runs once when finished."
  (etaf--transient-begin bindings keep-pred on-exit on-cancel prompt))

;;;; Extension key layers & Runtime dismiss handler

;;;###autoload
(defun etaf-runtime-set-key-layer (runtime key entries &optional label priority)
  "Register or replace extension key layer KEY on mounted RUNTIME."
  (etaf--assert-not-rendering 'set-key-layer)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (symbolp key) key)
    (signal 'etaf-runtime-error (list "Key layer key must be a non-nil symbol" key)))
  (unless (proper-list-p entries)
    (signal 'etaf-runtime-error (list "Key layer entries must be a list" entries)))
  (when (and label (not (stringp label)))
    (signal 'etaf-runtime-error (list "Key layer label must be a string or nil" label)))
  (let* ((prio (or priority 50))
         (reserved (mapcar (lambda (ev) (vector (aref ev 0)))
                           (etaf-keys-reserved-events))))
    (unless (integerp prio)
      (signal 'etaf-runtime-error (list "Key layer priority must be an integer" prio)))
    (if (null entries)
        (progn
          (etaf-runtime-ext-put runtime 'key-layers
                                (assq-delete-all key (etaf-runtime-ext-get runtime 'key-layers)))
          (etaf-runtime-ext-put runtime 'key-ext-rev
                                (1+ (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0)))
          (etaf--keys-sync runtime)
          nil)
      (let ((validated nil)
            (normalized nil)
            (active nil))
        (dolist (item entries)
          (unless (and (proper-list-p item) (<= 2 (length item) 3))
            (signal 'etaf-runtime-error (list "Invalid key layer entry" item)))
          (let* ((raw-key (nth 0 item))
                 (cmd (nth 1 item))
                 (desc (nth 2 item)))
            (unless (or (stringp raw-key) (vectorp raw-key))
              (signal 'etaf-runtime-error (list "Invalid key layer sequence" raw-key)))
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
              (push (list event cmd desc) validated))))
        (let* ((others (assq-delete-all key (etaf-runtime-ext-get runtime 'key-layers)))
               (claimed (cl-loop for (_k . l) in others
                                 append (mapcar #'car (plist-get l :entries)))))
          (dolist (item (nreverse validated))
            (let ((event (nth 0 item))
                  (cmd (nth 1 item))
                  (desc (nth 2 item)))
              (unless (cl-some (lambda (other) (etaf--keys-overlap-p other event))
                               claimed)
                (push event claimed)
                (push (list event cmd desc) normalized)
                (push (key-description event) active))))
          (let* ((entry (cons key (list :priority prio
                                        :label label
                                        :entries (nreverse normalized))))
                 (merged (sort (cons entry others)
                               (lambda (a b)
                                 (< (plist-get (cdr a) :priority)
                                    (plist-get (cdr b) :priority))))))
            (etaf-runtime-ext-put runtime 'key-layers merged)
            (etaf-runtime-ext-put runtime 'key-ext-rev
                                  (1+ (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0)))
            (etaf--keys-sync runtime)))
        (nreverse active)))))

;;;###autoload
(defun etaf-runtime-set-dismiss-handler (runtime handler)
  "Set RUNTIME's fallback `Escape' / `C-g' dismiss HANDLER (or nil)."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (or (null handler) (functionp handler))
    (signal 'etaf-runtime-error
            (list "Dismiss handler must be a function or nil" handler)))
  (etaf-runtime-ext-put runtime 'dismiss-handler handler)
  (etaf-runtime-ext-put runtime 'key-ext-rev
                        (1+ (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0)))
  (etaf--keys-sync runtime))

;;;###autoload
(defun etaf-runtime-clear-key-layer (runtime &optional key)
  "Remove extension key layer KEY (or all when nil) from mounted RUNTIME."
  (etaf--assert-not-rendering 'clear-key-layer)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when (and key (not (symbolp key)))
    (signal 'etaf-runtime-error (list "Key layer key must be a symbol or nil" key)))
  (let ((layers (etaf-runtime-ext-get runtime 'key-layers)))
    (if (null key)
        (let ((n (length layers)))
          (etaf-runtime-ext-rem runtime 'key-layers)
          (when (> n 0)
            (etaf-runtime-ext-put runtime 'key-ext-rev
                                  (1+ (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0)))
            (etaf--keys-sync runtime))
          n)
      (if (assq key layers)
          (progn
            (etaf-runtime-ext-put runtime 'key-layers
                                  (assq-delete-all key layers))
            (etaf-runtime-ext-put runtime 'key-ext-rev
                                  (1+ (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0)))
            (etaf--keys-sync runtime)
            1)
        0))))

;;;; Keyboard drag, slider step & directional movement

;;;###autoload
(defun etaf-drag-step (runtime host-ref columns rows)
  "Drag HOST-REF in mounted RUNTIME by COLUMNS and ROWS from the keyboard."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (numberp columns) (numberp rows))
    (signal 'etaf-event-error (list "Drag step COLUMNS and ROWS must be numbers")))
  (let* ((buffer (etaf-runtime-buffer runtime))
         (node (or (etaf-runtime-host-node runtime host-ref)
                   (signal 'etaf-event-error
                           (list "No committed Host reference" host-ref))))
         (window (or (get-buffer-window buffer) (selected-window)))
         (metrics (etaf-display-metrics runtime))
         (delta (cons (* columns (plist-get metrics :char-width))
                      (* rows (plist-get metrics :line-height))))
         (base (list :event last-input-event :node node :window window
                     :buffer buffer :start (cons 0 0) :reason nil :keyboard t)))
    (etaf-dispatch-event runtime host-ref 'drag
                         (append (list :phase 'start :position (cons 0 0)
                                       :delta (cons 0 0))
                                 base)
                         t)
    (etaf-dispatch-event runtime host-ref 'drag
                         (append (list :phase 'end :position delta :delta delta)
                                 base)
                         t)
    host-ref))

(defun etaf--keys-current-step (columns rows)
  "Drag the Host whose key callback is running by COLUMNS and ROWS."
  (let ((runtime (plist-get etaf--current-event :runtime))
        (ref (plist-get etaf--current-event :host-ref)))
    (unless (and runtime ref)
      (signal 'etaf-event-error (list "Keyboard drag requires a Host key event")))
    (etaf-drag-step runtime ref columns rows)))

(defun etaf--keys-move-bindings (axis)
  "Return bindings moving a draggable Host along AXIS with `M-arrows'."
  (let (keys)
    (when (memq axis '(nil x both))
      (push (list "M-<left>" (lambda () (etaf--keys-current-step -1 0)) "Move left") keys)
      (push (list "M-<right>" (lambda () (etaf--keys-current-step 1 0)) "Move right") keys))
    (when (memq axis '(nil y both))
      (push (list "M-<up>" (lambda () (etaf--keys-current-step 0 -1)) "Move up") keys)
      (push (list "M-<down>" (lambda () (etaf--keys-current-step 0 1)) "Move down") keys))
    (nreverse keys)))

(defun etaf--keys-resize-bindings (edges)
  "Return bindings resizing a Host with EDGES via `M-S-arrows'."
  (let ((dx (cond ((memq 'right edges) 1) ((memq 'left edges) -1)))
        (dy (cond ((memq 'bottom edges) 1) ((memq 'top edges) -1)))
        keys)
    (when dx
      (push (list "M-S-<right>" (lambda () (etaf--keys-current-step dx 0)) "Wider") keys)
      (push (list "M-S-<left>" (lambda () (etaf--keys-current-step (- dx) 0)) "Narrower") keys))
    (when dy
      (push (list "M-S-<down>" (lambda () (etaf--keys-current-step 0 dy)) "Taller") keys)
      (push (list "M-S-<up>" (lambda () (etaf--keys-current-step 0 (- dy))) "Shorter") keys))
    (nreverse keys)))

(defun etaf--keys-step-ref (runtime event)
  "Return focused separator or slider Host ref that EVENT steps, or nil."
  (when-let* ((step (cdr (assoc event etaf--keys-step-events)))
              (node (ebox-focused-node (etaf-runtime-buffer runtime)))
              (ref (etaf-runtime-node-host-ref runtime node))
              (props (etaf--keys-props runtime ref)))
    (let ((role (format "%s" (plist-get props :role)))
          (orientation (format "%s" (plist-get props :aria-orientation))))
      (and (member role '("separator" "slider"))
           (functionp (plist-get props :on-drag))
           (not (plist-get props :disabled))
           (cond ((equal orientation "vertical") (/= (car step) 0))
                 ((equal orientation "horizontal") (/= (cdr step) 0))
                 (t t))
           ref))))

(defun etaf--direction-handler (runtime ref direction)
  "Run the nearest enabled `:on-direction' handler from REF in RUNTIME."
  (cl-loop for candidate in (etaf--keys-chain runtime ref)
           for props = (etaf--keys-props runtime candidate)
           for handler = (plist-get props :on-direction)
           when (and (functionp handler) (not (plist-get props :disabled)))
           return (let ((result (funcall handler direction)))
                    (unless (memq result '(handled hold release))
                      (signal 'etaf-event-error
                              (list (format ":on-direction returned %S; expected handled, hold or release"
                                            result))))
                    result)))

;;;###autoload
(defun etaf-direction (direction &optional runtime)
  "Move DIRECTION (`up', `down', `left' or `right') in mounted RUNTIME."
  (interactive
   (list (intern (completing-read "Direction: " '("up" "down" "left" "right")
                                  nil t nil nil "down"))))
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (memq direction '(up down left right))
    (signal 'etaf-event-error (list (format "Unknown direction %S" direction))))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (let* ((ref (car (etaf--keys-chain runtime (etaf-focused-host-ref runtime))))
           (event (car (rassoc direction etaf--keys-direction-events)))
           (step (and event (cdr (assoc event etaf--keys-step-events)))))
      (cond
       ((memq (etaf--direction-handler runtime ref direction) '(handled hold))
        (etaf-focused-host-ref runtime))
       ((and ref step (eq (etaf--keys-step-ref runtime event) ref))
        (etaf-drag-step runtime ref (car step) (cdr step))
        ref)
       (t
        (let ((buffer (etaf-runtime-buffer runtime))
              (root (etaf--keys-scope-root runtime ref)))
          (if-let* ((node (ebox-focus-direction direction buffer root)))
              (etaf-runtime-node-host-ref runtime node)
            (pcase direction
              ('down (ebox-scroll-down 1))
              ('up (ebox-scroll-up 1)))
            nil)))))))

(setq etaf-behavior--move-bindings-function #'etaf--keys-move-bindings etaf-behavior--resize-bindings-function #'etaf--keys-resize-bindings
      etaf--keymap-prop-validate-function #'etaf--keymap-prop-validate etaf--keys-validate-function #'etaf--keys-validate
      etaf--keys-install-function #'etaf--keys-install etaf--keys-uninstall-function #'etaf--keys-uninstall
      etaf--keys-sync-function #'etaf--keys-sync etaf--keys-scope-root-function #'etaf--keys-scope-root etaf--keys-set-state-function #'etaf--keys-set-state)

(provide 'etaf-keys)
;;; etaf-keys.el ends here
