;;; etaf-keys-core.el --- Keymap compiler, options and Host scope chain queries -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Static native keymap compiler (`etaf-define-keymap'), user customization
;; options, legacy `:keys' compile-once bridge (with cached keyboard and
;; pointer weak commands), and Host scope chain queries.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-error-boundary)
(require 'etaf-events)

(defvar etaf--current-event)

;;;; Extension hooks (installed by higher layers)

(defvar etaf-keys-base-binding-functions nil
  "Abnormal hook run with `(MAP MODAL-P)' when rebuilding `etaf-base-map'.")

(defvar etaf-keys-pane-provider-function nil
  "Optional function `(RUNTIME)' returning pane scope info plist, or nil.
Expected keys: `:panes', `:all-panes' and `:active-pane' (current pane plist
with `:id', `:label', `:ref' and optional `:keymap').")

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
  "Optional zero-argument function run by fallback `q' when unbound by app.")

(defvar etaf-keys-reserved-event-functions nil
  "Abnormal hook of zero-argument functions returning extra reserved vectors.")

(defvar etaf--keys-rebuild-base-maps-function nil
  "Internal late-bound callback rebuilding `etaf-base-map'.")

(defvar etaf--keys-sync-all-function nil
  "Internal late-bound callback refreshing all mounted Runtimes' keymaps.")

(defvar etaf--keys-options-epoch 0
  "Monotonic counter incremented whenever an `etaf-keys' option changes.")

;;;; User configuration

(defgroup etaf-keys nil
  "Keyboard navigation, base fallback bindings and input preferences for ETAF."
  :group 'applications)

(defun etaf--keys-set-option (symbol value)
  "Set custom option SYMBOL to VALUE and refresh mounted ETAF keymap stacks."
  (set-default symbol value)
  (cl-incf etaf--keys-options-epoch)
  (when (functionp etaf--keys-rebuild-base-maps-function)
    (funcall etaf--keys-rebuild-base-maps-function)))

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
Application keymaps sit above `etaf-base-map' and always win cleanly."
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
  "When non-nil, switch back to ASCII input on entering `navigation' state."
  :type 'boolean
  :group 'etaf-keys)

(defcustom etaf-key-help-open "?"
  "Fallback key sequence opening `etaf-help' in `etaf-base-map', or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-quick-jump "M-f"
  "Fallback key sequence activating on-demand `etaf-quick-jump' hints, or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-quick-jump-alphabet "asdfghjklqwertyuiop"
  "Home-row-first alphabet used for prefix-free `etaf-quick-jump' hint codes."
  :type 'string
  :group 'etaf-keys)

(defcustom etaf-key-caret-toggle "C-c v"
  "Fallback key sequence toggling `etaf-caret-toggle' copy mode, or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-palette-open ":"
  "Fallback key sequence opening `etaf-palette', or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(dolist (sym '(etaf-key-standard-actions
               etaf-key-app-overrides
               etaf-direction-scheme
               etaf-key-control-directions
               etaf-key-help-open
               etaf-key-quick-jump
               etaf-key-caret-toggle
               etaf-key-palette-open))
  (put sym 'custom-set #'etaf--keys-set-option))

(defvar etaf-palette-providers nil
  "Functions `(RUNTIME -> ((LABEL ANNOTATION FN) ...))' for `etaf-palette'.")

(defvar etaf-help-view-function
  (lambda (data close)
    (etaf-node 'etaf-key-help (list :data data :on-close close) nil))
  "Function of DATA and CLOSE returning the keyboard help View, or nil.")

(defvar etaf-key-navigation-enter-hook nil
  "Hook run with `(RUNTIME)' when an ETAF Runtime enters `navigation' state.")

;;;; Static keymap registry & `etaf-define-keymap'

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
  "Return non-printable interrupt events reserved against extension/input maps."
  (list [escape] [?\C-g]))

;;;###autoload
(defun etaf-keys-reserved-events ()
  "Return event vectors reserved against extension key layers and input maps."
  (let ((events (copy-sequence (etaf--keys-reserved-events))))
    (when (and (stringp etaf-key-help-open)
               (not (string-empty-p etaf-key-help-open)))
      (let ((hev (vconcat (kbd etaf-key-help-open))))
        (when (and (> (length hev) 0) (not (member hev events)))
          (push hev events))))
    (dolist (fn etaf-keys-reserved-event-functions)
      (when (functionp fn)
        (let ((extra (condition-case err
                         (funcall fn)
                       (error (etaf--warn-error 'keys-reserved err) nil))))
          (dolist (ev extra)
            (when (and (vectorp ev) (> (length ev) 0)
                       (not (member ev events)))
              (push ev events))))))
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
  "Return FN directly when a symbol or `commandp', else wrap interactively."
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
Leading keyword options `:parent', `:group' and `:doc' configure inheritance
and help display; remaining `(KEY COMMAND [LABEL])' forms bind commands."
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
            (list ":keymap must be a keymap, keymap symbol, list, or nil")))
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
                       (etaf--keys-override-matches-p
                        (car rule) raw-key base-ev fn))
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

;;;###autoload
(defun etaf-keys-resolve-binding-key (runtime entry)
  "Resolve effective key string or vector for key ENTRY in RUNTIME, or nil."
  (etaf--keys-resolve-entry-key runtime entry))

(defun etaf--keys-validate-entry-shape (entry)
  "Validate shape of one `:keys' ENTRY."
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
            (list (format ":keys entry must be (KEY COMMAND [LABEL [REF]]): %S"
                          entry)))))

(defun etaf--keys-validate (keys)
  "Validate legacy Host `:keys' list KEYS."
  (unless (proper-list-p keys)
    (signal 'etaf-renderer-error
            (list ":keys must be a list of (KEY COMMAND [LABEL])")))
  (let ((reserved (etaf--keys-reserved-events))
        seen seen-slots)
    (dolist (entry keys)
      (etaf--keys-validate-entry-shape entry)
      (let* ((raw-key (car entry))
             (eff-key (if (keywordp raw-key)
                          (progn
                            (when (memq raw-key seen-slots)
                              (signal 'etaf-renderer-error
                                      (list (format ":keys duplicate slot %S"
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
                      (list (format ":keys sequence %s binds a reserved key"
                                    (key-description events)))))
            (when (member events seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys binds duplicate key %s in same scope"
                                    (key-description events)))))
            (when (cl-some (lambda (other)
                             (or (etaf--keys-prefix-p other events)
                                 (etaf--keys-prefix-p events other)))
                           seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s conflicts with a prefix"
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

;;;###autoload
(defun etaf-keys-run (runtime ref command)
  "Execute COMMAND for Host REF in mounted RUNTIME inside an event batch."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-run runtime ref command))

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

(defun etaf--keys-compile-legacy-record (runtime ref keys source)
  "Compile legacy `:keys' KEYS on Host REF once; return `(MAP . POINTER-ALIST)'."
  (let* ((host-seg (etaf--runtime-host-seg runtime ref))
         (host (and host-seg (etaf--seg-data host-seg)))
         (cached (and host (etaf--host-legacy-keymap host)))
         (app (plist-get (etaf-runtime-ext-get runtime 'meta-snapshot) :app))
         (cache-key (list keys (or source "") app
                          etaf-key-standard-actions etaf-key-app-overrides)))
    (if (and (consp cached) (equal (car cached) cache-key))
        (cdr cached)
      (let ((map (make-sparse-keymap))
            pointer-alist doc-entries)
        (dolist (entry keys)
          (let* ((raw-key (car entry))
                 (fn (nth 1 entry))
                 (label (or (nth 2 entry)
                            (and (keywordp raw-key)
                                 (etaf--keys-standard-slot-label raw-key))))
                 (eff-key (etaf--keys-resolve-entry-key runtime entry))
                 (ev (and eff-key (etaf--keys-event eff-key)))
                 (ptr-p (and ev (etaf--keys-pointer-event-p ev)))
                 (wcmd (and ev (etaf--keys-weak-cmd runtime ref fn))))
            (cond
             ((and wcmd ptr-p)
              (push (cons ev wcmd) pointer-alist))
             (wcmd
              (define-key map ev wcmd)))
            (push (list :raw-key raw-key
                        :eff-key eff-key
                        :events (and wcmd (not ptr-p) ev)
                        :command fn
                        :bound-command (and (not ptr-p) wcmd)
                        :label label
                        :legacy-p t)
                  doc-entries)))
        (puthash map (list :group source :entries (nreverse doc-entries))
                 etaf--keymap-doc-table)
        (let ((pair (cons map (nreverse pointer-alist))))
          (when host
            (setf (etaf--host-legacy-keymap host) (cons cache-key pair)))
          pair)))))

(defun etaf--keys-compile-legacy-host (runtime ref keys source)
  "Compile legacy `:keys' list KEYS on Host REF once and return a keymap."
  (car (etaf--keys-compile-legacy-record runtime ref keys source)))

(defun etaf--keys-lookup-legacy-pointer (runtime ref keys source event)
  "Return cached pointer weak command for EVENT in Host REF's KEYS, or nil."
  (cdr (assoc event
              (cdr (etaf--keys-compile-legacy-record runtime ref keys source)))))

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
    (let ((ov-map nil)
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
                (unless ov-map (setq ov-map (make-sparse-keymap)))
                (when base-ev (define-key ov-map base-ev #'undefined))
                (when-let* ((new-k (cdr ov))
                            (new-ev (and (or (stringp new-k) (vectorp new-k))
                                         (etaf--keys-event new-k))))
                  (unless (member (vector (aref new-ev 0)) reserved)
                    (define-key ov-map new-ev
                                (or (plist-get entry :bound-command)
                                    (etaf--keys-ensure-interactive fn))))))))))
      ov-map)))

;;;; Host scope chain queries

(defconst etaf--keys-toggle-roles
  '("checkbox" "switch" "radio" "menuitemcheckbox" "menuitemradio")
  "ARIA roles whose focused control toggles on unbound `SPC'.")

(defun etaf--keys-props (runtime ref)
  "Return RUNTIME's committed semantic props of Host REF without copying."
  (let ((seg (etaf--runtime-host-seg runtime ref)))
    (and seg (etaf--host-props (etaf--seg-data seg)))))

(defun etaf--keys-boundary-p (runtime ref)
  "Return non-nil when REF bounds keyboard operation in RUNTIME."
  (let ((props (etaf--keys-props runtime ref)))
    (memq (plist-get props :focus-scope) '(local modal))))

;;;###autoload
(defun etaf-keys-boundary-p (runtime ref)
  "Return non-nil when Host REF is a `:focus-scope' boundary in RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-boundary-p runtime ref))

(defun etaf--keys-chain (runtime &optional from)
  "Return RUNTIME's active Host chain from FROM or focus/point outward."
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
                                    (etaf-runtime-host-ancestor-refs
                                     runtime focus-ref)))))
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

;;;###autoload
(defun etaf-keys-chain (runtime &optional from)
  "Return RUNTIME's active Host ref chain from FROM (or focus/point) outward."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-chain runtime from))

(defun etaf--keys-scope-root (runtime &optional from)
  "Return the keyboard navigation root node of RUNTIME."
  (let ((buffer (etaf-runtime-buffer runtime)))
    (when (and (buffer-live-p buffer) (ebox-buffer-mount buffer))
      (with-current-buffer buffer
        (let ((ref (car (last (etaf--keys-chain runtime from)))))
          (if (etaf--keys-boundary-p runtime ref)
              (etaf-runtime-host-node runtime ref)
            (ebox-focus-scope (current-buffer))))))))

;;;###autoload
(defun etaf-keys-scope-root (runtime &optional from)
  "Return the Ebox root node of RUNTIME's active keyboard scope from FROM."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-scope-root runtime from))

(defun etaf--keys-scope-stops (runtime)
  "Return RUNTIME's engine-ordered focus stops within its keyboard scope."
  (let ((root (etaf--keys-scope-root runtime)))
    (when root
      (cl-remove-if-not
       (lambda (node) (or (eq root node) (ebox-node-ancestor-p root node)))
       (ebox-focus-stops (etaf-runtime-buffer runtime))))))

;;;###autoload
(defun etaf-keys-scope-stops (runtime)
  "Return engine-ordered Ebox focus stop nodes inside RUNTIME's active scope."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-scope-stops runtime))

(defun etaf--keys-dismiss-ref (runtime chain)
  "Return the nearest enabled Host in CHAIN with an `:on-dismiss' handler."
  (cl-find-if (lambda (ref)
                (let ((props (etaf--keys-props runtime ref)))
                  (and (functionp (plist-get props :on-dismiss))
                       (not (plist-get props :disabled)))))
              chain))

;;;###autoload
(defun etaf-keys-dismiss-ref (runtime chain)
  "Return the nearest enabled Host ref in CHAIN with `:on-dismiss' in RUNTIME."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-dismiss-ref runtime chain))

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

(provide 'etaf-keys-core)
;;; etaf-keys-core.el ends here
