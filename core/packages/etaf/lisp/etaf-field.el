;;; etaf-field.el --- Headless native in-place text input -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Headless native in-place text input Component (`etaf-text-input') and its
;; programmatic session controls (`etaf-text-input-begin', `etaf-text-input-end',
;; `etaf-text-input-active-p').  A field is ordinary rendered text until
;; activated; activation opens a native editing session on its value text, so
;; typed keys, input methods, point, selection and undo behave as in an ordinary
;; buffer while the field keeps its padding, frame and wrapping.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))
(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-color)

(defvar etaf-field--unsupplied (make-symbol "unsupplied")
  "Distinguish omitted controlled props from explicitly supplied nil.")

(defun etaf-field--reactive-value (value)
  "Return VALUE, reading it when it is an ETAF reactive source."
  (if (or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-value value)
    value))

(defun etaf-field--controlled-input (component value-prop bind value on-change)
  "Resolve COMPONENT's BIND or explicit VALUE-PROP and ON-CHANGE."
  (cl-labels ((invalid (prop received expected)
                (etaf-check-prop prop received nil expected component)))
    (if bind
        (progn
          (unless (etaf-ref-p bind)
            (invalid :bind bind "a writable ETAF ref"))
          (unless (eq value etaf-field--unsupplied)
            (invalid value-prop value "omission when :bind is supplied"))
          (unless (eq on-change etaf-field--unsupplied)
            (invalid :on-change on-change "omission when :bind is supplied"))
          (cons bind (lambda (next) (setf (etaf-value bind) next))))
      (unless (or (eq on-change etaf-field--unsupplied)
                  (null on-change) (functionp on-change))
        (invalid :on-change on-change "a function or nil"))
      (cons (unless (eq value etaf-field--unsupplied) value)
            (unless (eq on-change etaf-field--unsupplied) on-change)))))

(defun etaf-field--row (label hide-label controls &optional ref row-props)
  "Return one field row holding LABEL and CONTROLS."
  (etaf-node
   'flex
   (append
    (list :class "etaf-field" :flex-direction 'row :align-items 'center
          :flex-wrap 'wrap :gap '((lh 0) (ch 1)))
    row-props
    (unless (plist-member row-props :width)
      (list :width 'stretch))
    (when ref (list :ref ref)))
   (append
    (unless hide-label
      (list (etaf-node 'box
                       (list :class "etaf-label muted etaf-field-label"
                             :color (etaf-theme-token :ui-muted-fg "#526174"))
                       (list (etaf-node 'text nil (list (or label "")))))))
    controls)))

(cl-defstruct (etaf-field--text-input (:constructor etaf-field--text-input-create))
  runtime ref text-ref props-fn session snapshot active focused)

(defvar etaf-field--text-inputs (make-hash-table :test #'eq)
  "Mounted text inputs keyed by Runtime, then by public Host reference.")
(defvar etaf-field--active-text-input nil
  "Text input currently editing, regardless of the current buffer.")
(defvar-local etaf-field--cursor nil
  "Cursor settings of the buffer before its field session, as (LOCAL . TYPE).")

(defun etaf-field--text-input-finish-active (runtime)
  "Leave the active text input when a press elsewhere in RUNTIME supersedes it."
  (let ((field etaf-field--active-text-input))
    (when (and field (eq runtime (etaf-field--text-input-runtime field)))
      (etaf-text-input-end 'blur))))

(defun etaf-field--text-input-blur (&optional window)
  "Leave the active text input when a switch left its buffer behind.
Runs from the session buffer's `post-command-hook' and window change hooks;
WINDOW defaults to the selected window."
  (when (and etaf-field--active-text-input
             (window-live-p (or window (selected-window))))
    (let ((selected (if window
                        (frame-selected-window (window-frame window))
                      (selected-window))))
      (when (and (window-live-p selected)
                 (not (eq (window-buffer selected) (current-buffer))))
        (etaf-text-input-end 'blur)))))

(defun etaf-field--text-input-table (runtime)
  "Return RUNTIME's text input table, creating it on first use."
  (or (gethash runtime etaf-field--text-inputs)
      (puthash runtime (make-hash-table :test #'equal) etaf-field--text-inputs)))

(defun etaf-field--text-input-find (runtime ref)
  "Return RUNTIME's mounted text input for REF, or nil."
  (and runtime
       (let ((table (gethash runtime etaf-field--text-inputs)))
         (and table (gethash ref table)))))

(defun etaf-field--text-input-props (field)
  "Return FIELD's committed public inputs."
  (funcall (etaf-field--text-input-props-fn field)))

(defun etaf-field--text-input-submit-on-return-p (props)
  "Return non-nil when a field with PROPS submits on Return."
  (let ((explicit (plist-get props :submit-on-return)))
    (if (eq explicit etaf-field--unsupplied)
        (= (or (plist-get props :rows) 1) 1)
      (and explicit t))))

(defun etaf-field--submit ()
  "Submit the active field."
  (etaf-text-input-end))

(defun etaf-field--cancel ()
  "Cancel the active field, restoring its value at activation."
  (etaf-text-input-end t))

(defun etaf-field--blur ()
  "Leave the active field keeping its text and its Host focus."
  (when-let* ((field etaf-field--active-text-input))
    (let ((runtime (etaf-field--text-input-runtime field))
          (ref (etaf-field--text-input-ref field)))
      (etaf-text-input-end 'blur)
      (when (and (etaf-runtime-mounted-p runtime)
                 (etaf-field--text-input-find runtime ref))
        (etaf-focus runtime ref)))))

(defun etaf-field--next ()
  "Leave the field and focus the next application control."
  (when-let* ((field etaf-field--active-text-input))
    (let ((runtime (etaf-field--text-input-runtime field)))
      (etaf-text-input-end 'blur)
      (etaf-focus-next runtime))))

(defun etaf-field--previous ()
  "Leave the field and focus the previous application control."
  (when-let* ((field etaf-field--active-text-input))
    (let ((runtime (etaf-field--text-input-runtime field)))
      (etaf-text-input-end 'blur)
      (etaf-focus-previous runtime))))

(defun etaf-field--leave (direction)
  "Leave the active field at a text boundary and continue in DIRECTION."
  (when-let* ((field etaf-field--active-text-input))
    (let ((runtime (etaf-field--text-input-runtime field))
          (ref (etaf-field--text-input-ref field)))
      (etaf-text-input-end 'blur)
      (when (and (etaf-runtime-mounted-p runtime)
                 (etaf-field--text-input-find runtime ref))
        (etaf-focus runtime ref)
        (etaf-direction direction runtime)))))

(defun etaf-field--move (direction)
  "Move the active field caret in DIRECTION, leaving at a visual boundary."
  (when-let* ((field etaf-field--active-text-input))
    (let ((runtime (etaf-field--text-input-runtime field)))
      (when (eq (etaf-input-move-direction direction runtime) 'boundary)
        (etaf-field--leave direction)))))

(defun etaf-field--make-command (name fn)
  "Return an uninterned interactive command symbol named NAME calling FN.
Uninterned symbols keep `this-command' identity without polluting `M-x'."
  (let ((sym (make-symbol name)))
    (fset sym (lambda () (interactive) (funcall fn)))
    sym))

(defconst etaf-field--left-cmd
  (etaf-field--make-command "etaf-field--left"
                            (lambda () (etaf-field--move 'left))))
(defconst etaf-field--right-cmd
  (etaf-field--make-command "etaf-field--right"
                            (lambda () (etaf-field--move 'right))))
(defconst etaf-field--up-cmd
  (etaf-field--make-command "etaf-field--up"
                            (lambda () (etaf-field--move 'up))))
(defconst etaf-field--down-cmd
  (etaf-field--make-command "etaf-field--down"
                            (lambda () (etaf-field--move 'down))))

(defun etaf-field--text-input-keys-valid-p (keys)
  "Return non-nil when KEYS is a valid `:keys' list of `(KEY FN [LABEL])'."
  (and (proper-list-p keys)
       (cl-every (lambda (entry)
                   (and (proper-list-p entry)
                        (<= 2 (length entry) 3)
                        (or (and (stringp (car entry))
                                 (not (string-empty-p (car entry))))
                            (and (vectorp (car entry))
                                 (> (length (car entry)) 0)))
                        (functionp (nth 1 entry))
                        (or (null (nth 2 entry)) (stringp (nth 2 entry)))))
                 keys)))

(defun etaf-field--text-input-keys-map (keys)
  "Compile a validated `:keys' list KEYS into a sparse Emacs keymap, or nil."
  (when keys
    (let ((map (make-sparse-keymap)))
      (dolist (entry keys map)
        (let* ((raw (car entry))
               (fn (nth 1 entry))
               (ev (if (stringp raw) (kbd raw) raw))
               (cmd (if (commandp fn) fn
                      (lambda () (interactive) (funcall fn)))))
          (define-key map ev cmd))))))

(defun etaf-field--text-input-keymap (props)
  "Return the session keymap of a field with PROPS."
  (let ((map (make-sparse-keymap))
        (submit (lambda () (interactive) (etaf-field--submit)))
        (cancel (lambda () (interactive) (etaf-field--cancel)))
        (submit-key (if (and (boundp 'etaf-key-edit-submit)
                             (stringp etaf-key-edit-submit)
                             (not (string-empty-p etaf-key-edit-submit)))
                        etaf-key-edit-submit
                      "C-c C-c"))
        (cancel-key (if (and (boundp 'etaf-key-edit-cancel)
                             (stringp etaf-key-edit-cancel)
                             (not (string-empty-p etaf-key-edit-cancel)))
                        etaf-key-edit-cancel
                      "C-c C-k")))
    (when (etaf-field--text-input-submit-on-return-p props)
      (define-key map (kbd "RET") submit)
      (define-key map (kbd "<return>") submit))
    (define-key map (kbd "<S-return>") #'newline)
    (define-key map (kbd "C-j") #'newline)
    (define-key map (kbd "C-<return>") submit)
    (define-key map (kbd submit-key) submit)
    (define-key map (kbd cancel-key) cancel)
    (define-key map (kbd "<escape>")
      (lambda () (interactive) (etaf-field--blur)))
    (define-key map (kbd "TAB")
      (lambda () (interactive) (etaf-field--next)))
    (define-key map (kbd "<backtab>")
      (lambda () (interactive) (etaf-field--previous)))
    (dolist (binding (list (cons "<left>" etaf-field--left-cmd)
                           (cons "<right>" etaf-field--right-cmd)
                           (cons "<up>" etaf-field--up-cmd)
                           (cons "<down>" etaf-field--down-cmd)))
      (define-key map (kbd (car binding)) (cdr binding)))
    (if-let* ((own (etaf-field--text-input-keys-map (plist-get props :keys))))
        (make-composed-keymap (list own) map)
      map)))

;;;###autoload
(defun etaf-text-input-begin (runtime ref)
  "Begin native editing of the mounted text input REF in RUNTIME.
Return the input or nil when REF is unknown, disabled, read-only or editing.
Activation normally calls this from the field's own event callback; call it
directly to focus a composer or open a grid cell for editing.  Another field
editing meanwhile is left first, keeping its text."
  (when-let* ((field (etaf-field--text-input-find runtime ref))
              (props (etaf-field--text-input-props field)))
    (unless (or (etaf-field--text-input-active field)
                (plist-get props :disabled) (plist-get props :read-only))
      (when etaf-field--active-text-input (etaf-text-input-end 'blur))
      (etaf-field--text-input-open field props))))

(defun etaf-field--text-input-open (field props)
  "Open PROPS' native session for FIELD and return the field."
  (let* ((runtime (etaf-field--text-input-runtime field))
         (buffer (etaf-runtime-buffer runtime))
         (functions (plist-get props :completion-functions))
         (session (etaf-input-begin
                   runtime (etaf-field--text-input-text-ref field)
                   :keymap (etaf-field--text-input-keymap props)
                   :on-change (lambda (text)
                                (when-let* ((callback (plist-get
                                                       (etaf-field--text-input-props field)
                                                       :change-handler)))
                                  (funcall callback text)))
                   :on-leave (lambda () (etaf-text-input-end 'blur))
                   :on-end (lambda ()
                             (when (eq etaf-field--active-text-input field)
                               (etaf-text-input-end 'blur)))
                   :local-variables
                   (append '((electric-indent-inhibit . t))
                           (and functions
                                (list (cons 'completion-at-point-functions functions)))))))
    (setf (etaf-field--text-input-session field) session
          (etaf-field--text-input-snapshot field) (or (plist-get props :value) "")
          (etaf-field--text-input-active field) t)
    (setq etaf-field--active-text-input field)
    (with-current-buffer buffer
      (unless etaf-field--cursor
        (setq etaf-field--cursor (cons (local-variable-p 'cursor-type) cursor-type)))
      (setq-local cursor-type '(bar . 2))
      (add-hook 'post-command-hook #'etaf-field--text-input-blur nil t)
      (add-hook 'window-selection-change-functions #'etaf-field--text-input-blur nil t)
      (add-hook 'window-buffer-change-functions #'etaf-field--text-input-blur nil t))
    (etaf-runtime-set-input-finisher runtime #'etaf-field--text-input-finish-active)
    (etaf-set-value (etaf-field--text-input-focused field) t)
    (when-let* ((callback (plist-get props :on-focus)))
      (funcall callback))
    field))

;;;###autoload
(defun etaf-text-input-end (&optional how)
  "Finish the active text input's session and return its text.
HOW nil submits: the field's `:on-submit' callback receives the text.  HOW
`blur' leaves the field keeping its text as the value, without callbacks.
Any other HOW cancels: the value captured at activation is restored through
the change callback and `:on-cancel' receives the abandoned text.  Return nil
when no field is active.  A dead buffer or a failing callback still releases
the session."
  (when-let* ((field etaf-field--active-text-input)
              (session (etaf-field--text-input-session field)))
    (let* ((runtime (etaf-field--text-input-runtime field))
           (buffer (etaf-runtime-buffer runtime))
           (props (etaf-field--text-input-props field))
           (text (or (etaf-input-text session)
                     (plist-get props :value)
                     "")))
      ;; Ownership clears first: nothing below may leave the field active even
      ;; when a callback or the renderer fails.
      (setf (etaf-field--text-input-session field) nil
            (etaf-field--text-input-active field) nil)
      (setq etaf-field--active-text-input nil)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (remove-hook 'post-command-hook #'etaf-field--text-input-blur t)
          (remove-hook 'window-selection-change-functions #'etaf-field--text-input-blur t)
          (remove-hook 'window-buffer-change-functions #'etaf-field--text-input-blur t)
          (when etaf-field--cursor
            (if (car etaf-field--cursor)
                (setq-local cursor-type (cdr etaf-field--cursor))
              (kill-local-variable 'cursor-type))
            (setq etaf-field--cursor nil))))
      (unwind-protect
          (progn
            (etaf-input-end session)
            (when (etaf-runtime-mounted-p runtime)
              (etaf-runtime-set-input-finisher runtime nil)
              (etaf-set-value (etaf-field--text-input-focused field) nil))
            (cond
             ((eq how 'unmount))
             ((eq how 'blur)
              (when-let* ((callback (plist-get props :on-blur)))
                (funcall callback text)))
             (how
              (when-let* ((callback (plist-get props :change-handler)))
                (funcall callback (etaf-field--text-input-snapshot field)))
              (when-let* ((callback (plist-get props :on-cancel)))
                (funcall callback text)))
             (t
              (when-let* ((callback (plist-get props :on-submit)))
                (funcall callback text)))))
        (when (etaf-runtime-mounted-p runtime)
          (etaf-runtime-flush runtime)))
      text)))

;;;###autoload
(defun etaf-text-input-active-p (&optional runtime)
  "Return the text input currently editing in RUNTIME, or nil.
RUNTIME defaults to the Runtime of the active field, so this query works from
any buffer."
  (when (and etaf-field--active-text-input
             (or (null runtime)
                 (eq runtime (etaf-field--text-input-runtime etaf-field--active-text-input))))
    etaf-field--active-text-input))

(etaf-define-component etaf-text-input
    (&key (value etaf-field--unsupplied) bind (on-change etaf-field--unsupplied)
          (label "Text") (placeholder "") (rows 1) (width 'stretch)
          (variant 'outlined) disabled read-only (submit-on-return etaf-field--unsupplied)
          on-submit on-cancel on-focus on-blur completion-functions keys hide-label ref)
  "Edit text directly inside the application's layout.
VALUE/ON-CHANGE or a writable BIND supplies the controlled string; ROWS sets
the minimum visible lines (1 is a single-line input, more is a text area) and
the field grows with longer values.  Activation starts a native editing
session on the field's value, so typed keys, input methods, point, selection,
undo and the kill ring behave as in an ordinary buffer while the frame,
padding and wrapping stay in place."
  :bindings ((runtime (etaf-current-runtime))
             (field-ref (etaf-local-ref 'field))
             (text-ref (etaf-local-ref 'field-text))
             (field (etaf-field--text-input-create
                     :runtime runtime :ref (or ref field-ref) :text-ref text-ref
                     :focused (etaf-ref nil))))
  :validate
  (progn
    (etaf-check-prop :rows rows (and (integerp rows) (> rows 0))
                     "a positive line count" 'etaf-text-input)
    (etaf-check-prop :label label (stringp label) "a string" 'etaf-text-input)
    (etaf-check-prop :placeholder placeholder (stringp placeholder) "a string"
                     'etaf-text-input)
    (etaf-check-prop :variant variant (memq variant '(outlined plain))
                     "`outlined' or `plain'" 'etaf-text-input)
    (etaf-check-prop :width width
                     (or (symbolp width) (consp width)) "an Ebox length" 'etaf-text-input)
    (dolist (callback (list on-submit on-cancel on-focus on-blur))
      (etaf-check-prop :callback callback (or (null callback) (functionp callback))
                       "a function or nil" 'etaf-text-input))
    (etaf-check-prop :completion-functions completion-functions
                     (and (proper-list-p completion-functions)
                          (cl-every #'functionp completion-functions))
                     "a list of completion functions" 'etaf-text-input)
    (let* ((valid (etaf-field--text-input-keys-valid-p keys))
           (compiled (and valid (etaf-field--text-input-keys-map keys)))
           (reserved (and compiled (etaf-keymap-reserved-events compiled))))
      (etaf-check-prop :keys keys
                       (and valid (null reserved))
                       (if reserved
                           (format "a :keys list without framework-reserved keys (found %s)"
                                   (mapconcat #'key-description reserved ", "))
                         "a list of (KEY COMMAND [LABEL]) or nil")
                       'etaf-text-input)))
  :setup
  (let ((sources (mapcar (lambda (name) (cons name (etaf-prop name)))
                         '(:value :bind :on-change :placeholder :rows :disabled
                           :read-only :submit-on-return :on-submit :on-cancel
                           :on-focus :on-blur :completion-functions :keys))))
    (setf (etaf-field--text-input-props-fn field)
          (lambda ()
            (let (props)
              (dolist (entry sources)
                (setq props (plist-put props (car entry) (etaf-value (cdr entry)))))
              (let* ((input (etaf-field--controlled-input
                             'etaf-text-input :value (plist-get props :bind)
                             (plist-get props :value) (plist-get props :on-change)))
                     (text (etaf-field--reactive-value (car input))))
                (etaf-check-prop :value text
                                 (or (null text) (stringp text))
                                 "a string or nil" 'etaf-text-input)
                (plist-put (plist-put props :value text) :change-handler (cdr input))))))
    (etaf-on-mounted
     (lambda ()
       (puthash (etaf-field--text-input-ref field) field
                (etaf-field--text-input-table (etaf-field--text-input-runtime field)))))
    (etaf-on-unmounted
     (lambda ()
       ;; Unmounting is not a submission: keep the user's text as the draft.
       (when (etaf-field--text-input-active field) (etaf-text-input-end 'unmount))
       (let* ((runtime (etaf-field--text-input-runtime field))
              (table (gethash runtime etaf-field--text-inputs)))
         (when table
           (remhash (etaf-field--text-input-ref field) table)
           (when (= (hash-table-count table) 0) (remhash runtime etaf-field--text-inputs)))))))
  :render
  (let* ((props (etaf-field--text-input-props field))
         (current (or (plist-get props :value) ""))
         (outlined (eq variant 'outlined))
         (focused (etaf-value (etaf-field--text-input-focused field)))
         (panel-bg (etaf-theme-token :ui-panel-bg "#FFFDF8"))
         (panel-border (etaf-theme-token :ui-panel-border "#687386"))
         (panel-fg (etaf-theme-token :ui-panel-fg "#252A2E"))
         (accent (etaf-theme-token :ui-accent "#2F6FE4"))
         (muted-fg (etaf-theme-token :ui-muted-fg "#526174")))
    (etaf-field--row
     label hide-label
     (list
      (etaf-node
       'box
       (list :ref (or ref field-ref) :role 'textbox :aria-label label
             :tab-index (unless disabled 0) :disabled disabled
             :width width :min-height (list 'lh rows)
             ;; A stretching field fills the rest of its row next to a label.
             ;; Its fixed basis decides line breaking, so the label never
             ;; jumps to another line as the value grows.
             :flex-grow (if (eq width 'stretch) 1 0) :min-width '(ch 0)
             :flex-basis (when (eq width 'stretch) '(ch 12))
             :padding (if outlined
                          (etaf-theme-token :ui-input-padding '((lh 0) (ch 1)))
                        '((lh 0) (ch 0)))
             :border-radius (when outlined (etaf-theme-token :ui-input-radius '(px 0)))
             :background-color (when outlined
                                 (etaf-theme-token :ui-input-bg panel-bg))
             ;; The frame is always present so focus only changes its colour.
             :border (when outlined
                       (etaf-style-border
                        (if focused accent
                          (etaf-theme-token :ui-input-border panel-border))))
             :color (when outlined panel-fg)
             :on-press (unless disabled
                         (if read-only
                             (lambda () nil)
                           (lambda ()
                             (etaf-text-input-begin runtime (or ref field-ref)))))
             :class "etaf-text-input")
       (cons (etaf-node 'text
                        (list :ref text-ref
                              :color (when outlined panel-fg))
                        (list current))
             ;; The placeholder follows the empty value, so the caret sits
             ;; before it and typing replaces it.
             (when (and (equal current "") (not (equal placeholder "")))
               (list (etaf-node 'text (list :color muted-fg)
                                (list placeholder)))))))
     nil
     ;; A field nested in another wrapping row must measure at its own width:
     ;; Ebox measures a stretching flex child at the whole row, which would
     ;; push a number input's steppers onto separate lines.  An explicit
     ;; field width sizes this row to its content instead.
     (when (consp width) (list :width 'max-content)))))

(eval-and-compile
  (defun etaf-field--sunken-bg (panel-bg)
    "Derive a recessed search surface color from PANEL-BG."
    (if (< (or (etaf-color-luminance panel-bg) 1.0) 0.5)
        (etaf-color-mix panel-bg "#000000" 0.34)
      (etaf-color-mix panel-bg "#1B1F24" 0.045)))

  (defun etaf-field--kbd-bg (panel-bg)
    "Derive a subtle keycap fill from PANEL-BG."
    (if (< (or (etaf-color-luminance panel-bg) 1.0) 0.5)
        (etaf-color-mix panel-bg "#FFFFFF" 0.06)
      (etaf-color-mix panel-bg "#1B1F24" 0.06)))

  (defun etaf-field--kbd-border (panel-bg)
    "Derive a subtle keycap border color from PANEL-BG."
    (if (< (or (etaf-color-luminance panel-bg) 1.0) 0.5)
        (etaf-color-mix panel-bg "#FFFFFF" 0.18)
      (etaf-color-mix panel-bg "#1B1F24" 0.16))))

(etaf-define-component etaf-field--search-box
    (&key (value etaf-field--unsupplied) bind (on-change etaf-field--unsupplied)
          (placeholder "搜索…") (width 'stretch) (icon t) shortcut
          on-focus on-blur on-submit on-cancel on-clear keys ref)
  "Render a three-row sunken search box over `etaf-text-input'."
  :bindings ((runtime (etaf-current-runtime))
             (field-ref (etaf-local-ref 'search))
             (focused (etaf-ref nil)))
  :validate
  (progn
    (etaf-check-prop :placeholder placeholder (stringp placeholder) "a string"
                     'etaf-field--search-box)
    (etaf-check-prop :shortcut shortcut (or (null shortcut) (stringp shortcut))
                     "a string or nil" 'etaf-field--search-box)
    (etaf-check-prop :on-clear on-clear
                     (or (null on-clear) (functionp on-clear))
                     "a function or nil" 'etaf-field--search-box))
  :render
  (let* ((input (etaf-field--controlled-input 'etaf-field--search-box :value
                                              bind value on-change))
         (text (or (etaf-field--reactive-value (car input)) ""))
         (change (cdr input))
         (target (or ref field-ref))
         (is-focused (etaf-value focused)))
    (etaf-node
     'flex
     (list :class (if is-focused
                      "etaf-search-field is-focused"
                    "etaf-search-field")
           :role 'search :tab-index -1 :width width
           :flex-grow (if (eq width 'stretch) 1 0)
           :flex-basis (when (eq width 'stretch) '(ch 0))
           :pointer 'text
           :on-press (lambda () (etaf-text-input-begin runtime target)))
     (delq
      nil
      (list
       (and icon
            (etaf-node 'box '(:class "etaf-search-field-icon")
                       (list (etaf-node 'text nil '("⌕")))))
       (etaf-node
        'box '(:class "etaf-search-field-input")
        (list (etaf-node
               'etaf-text-input
               (list :value text :on-change change :label placeholder
                     :hide-label t :placeholder placeholder :variant 'plain
                     :width 'stretch :keys keys :ref target
                     :on-focus (lambda ()
                                 (etaf-set-value focused t)
                                 (when on-focus (funcall on-focus)))
                     :on-blur (lambda (val)
                                (etaf-set-value focused nil)
                                (when on-blur (funcall on-blur val)))
                     :on-submit (lambda (val)
                                  (etaf-set-value focused nil)
                                  (when on-submit (funcall on-submit val)))
                     :on-cancel (lambda (val)
                                  (etaf-set-value focused nil)
                                  (when on-cancel (funcall on-cancel val))))
               nil)))
       (cond
        ((not (string-empty-p text))
         (etaf-node 'box
                    (list :class "etaf-search-field-clear"
                          :role 'button :tab-index 0 :aria-label "清空搜索"
                          :help-echo "Clear" :pointer 'hand
                          :on-press (lambda ()
                                      (when (etaf-text-input-active-p runtime)
                                        (etaf-text-input-end 'blur))
                                      (when change (funcall change ""))
                                      (when on-clear (funcall on-clear))
                                      (etaf-text-input-begin runtime target)))
                    (list (etaf-node 'text nil '("✕")))))
        ((and (stringp shortcut) (not (string-empty-p shortcut)))
         (etaf-node 'box '(:class "etaf-search-field-kbd")
                    (list (etaf-node 'text nil (list shortcut))))))))))
  :styles
  (("&" :flex-direction row :align-items center
        :min-width (ch 0) :flex-shrink 1
        :column-gap (ch 1) :padding-inline (ch 2) :padding-block (lh 1)
        :border-radius (px 6)
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token
                       :ui-input-border
                       (etaf-theme-token :ui-panel-border "#D5DBE3"))
        :background-color (etaf-theme-token
                           :ui-search-bg
                           (etaf-theme-token :ui-panel-bg "#FFFFFF"
                                             etaf-field--sunken-bg))
        :color (etaf-theme-token
                :ui-search-fg
                (etaf-theme-token :ui-panel-fg "#16202C")))
   ("&.is-focused"
    :border-color (etaf-theme-token :ui-accent "#2F6FE4"))
   (".etaf-search-field-icon, .etaf-search-field-clear"
    :flex-shrink 0
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-search-field-kbd"
    :flex-shrink 0 :padding ((lh 0) (ch 1)) :border-radius (px 4)
    :border-width (px 1) :border-style solid
    :background-color (etaf-theme-token :ui-panel-bg "#FFFFFF"
                                        etaf-field--kbd-bg)
    :border-color (etaf-theme-token :ui-panel-bg "#FFFFFF"
                                    etaf-field--kbd-border)
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-search-field-input"
    :flex-grow 1 :flex-shrink 1 :flex-basis (ch 0) :min-width (ch 0))))

(provide 'etaf-field)
;;; etaf-field.el ends here
