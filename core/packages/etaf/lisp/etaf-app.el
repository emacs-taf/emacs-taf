;;; etaf-app.el --- Application buffers over mounted Runtimes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; An application is one named buffer showing one mounted View.  This module
;; owns what every such buffer otherwise repeats: the canvas display
;; settings, the default face that follows the application's theme, the
;; display, fitting application state to its window after each settled
;; change, and a single teardown however the buffer goes away.
;;
;; Window changes come from Ebox's viewport task, which already settles a
;; drag before it refits mounts; `etaf-app' fits in the same settle through
;; `ebox-display-window-change-functions', so an application needs no resize
;; hook, debounce timer or borrowed-line guard of its own.  Text scaling
;; refits through `ebox-display-change-functions'.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-keys)

(defvar-local etaf-app--record nil
  "Plist describing the application of this buffer, or nil.
Keys are :state, :fit, :close, :scope, :closing and :released.")

(defun etaf-app--live-record (buffer &optional closing)
  "Return BUFFER's application record while the application is open.
With CLOSING, also return it while its close function runs."
  (and (buffer-live-p buffer)
       (let ((record (buffer-local-value 'etaf-app--record buffer)))
         (and record
              (not (plist-get record :released))
              (or closing (not (plist-get record :closing)))
              record))))

(defun etaf-app--color (source)
  "Return the colour SOURCE designates, tracking reactive reads."
  (cond ((null source) nil)
        ((stringp source) source)
        ((or (etaf-ref-p source) (etaf-computed-p source)) (etaf-value source))
        ((functionp source) (funcall source))
        (t (signal 'wrong-type-argument
                   (list '(or string etaf-ref etaf-computed function) source)))))

(defun etaf-app--paint-canvas (buffer background foreground)
  "Remap BUFFER's default face to BACKGROUND and FOREGROUND sources."
  (let ((bg (etaf-app--color background))
        (fg (etaf-app--color foreground)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if (or bg fg)
            (face-remap-set-base 'default
                                 (append (and bg (list :background bg))
                                         (and fg (list :foreground fg))))
          (face-remap-reset-base 'default))))))

(defun etaf-app--prepare-canvas (cursor mode-line)
  "Give the current buffer the display settings of a mounted canvas.
CURSOR becomes `cursor-type' unless it is `inherit' (nil by default so the
application starts in cursorless navigation state until text is clicked or
edited).  MODE-LINE nil hides the mode line, t keeps it and another value
replaces it."
  (setq-local truncate-lines t)
  (setq-local auto-hscroll-mode nil)
  (setq-local scroll-margin 0)
  (setq-local hscroll-margin 0)
  ;; The View owns every column it paints; a sub-cell remainder at the
  ;; window edge must not surface as Emacs's truncation glyph.  The fringe
  ;; draws the same warning as an arrow, so it goes with the glyph: the edge
  ;; of a canvas is not a truncated file.
  (setq-local buffer-display-table
              (let ((table (copy-sequence (or standard-display-table
                                              (make-display-table)))))
                (set-display-table-slot table 'truncation ?\s)
                table))
  (setq-local fringe-indicator-alist
              (mapcar (lambda (indicator)
                        (if (eq (car indicator) 'truncation)
                            (cons 'truncation nil)
                          indicator))
                      fringe-indicator-alist))
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1))
  (cond ((null mode-line) (setq-local mode-line-format nil))
        ((eq mode-line t))
        (t (setq-local mode-line-format mode-line)))
  ;; The Runtime captures the cursor at mount and restores it after each
  ;; modality change, so the application's cursor must exist before mount.
  (unless (eq cursor 'inherit)
    (setq-local cursor-type cursor)))

(defun etaf-app--refit-canvas (buffer window)
  "Refit BUFFER's Runtime to WINDOW, now and after the next redisplay.
Hiding the mode line does not resize WINDOW, so the size Emacs reports until
the next redisplay still counts the mode line row; the second fit catches the
row the canvas would otherwise overshoot by."
  (when (buffer-live-p buffer)
    (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
      (etaf-refit runtime window))
    (run-at-time
     0 nil
     (lambda ()
       (when (and (buffer-live-p buffer)
                  (window-live-p window)
                  (eq (window-buffer window) buffer))
         (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
           (etaf-refit runtime window)))))))

(defun etaf-app--fit (buffer window)
  "Run BUFFER's application fit for WINDOW in one reactive batch."
  (when-let* ((record (etaf-app--live-record buffer))
              (on-fit (plist-get record :fit)))
    (when (window-live-p window)
      (with-current-buffer buffer
        (etaf-call-with-batch (lambda () (funcall on-fit window)))))))

(defun etaf-app--window-changed (buffer window)
  "Fit BUFFER's application after its display WINDOW settled."
  (etaf-app--fit buffer window))

(defun etaf-app--display-changed (buffer)
  "Fit BUFFER's application after its text scale settled."
  (when (etaf-app--live-record buffer)
    (etaf-app--fit buffer (get-buffer-window buffer t))))

(add-hook 'ebox-display-window-change-functions #'etaf-app--window-changed)
(add-hook 'ebox-display-change-functions #'etaf-app--display-changed)

(defun etaf-app--release (buffer)
  "Run BUFFER's application teardown once.
Return the condition the close function signaled, or nil."
  (when-let* ((record (etaf-app--live-record buffer)))
    (with-current-buffer buffer
      ;; Closing first, so the close function can read the state but a
      ;; nested kill or close does not run it again.
      (setq etaf-app--record (plist-put (copy-sequence record) :closing t))
      (let (failure)
        (when-let* ((on-close (plist-get record :close)))
          (condition-case error
              (funcall on-close)
            (error (setq failure error))))
        (setq etaf-app--record (plist-put etaf-app--record :released t))
        (when-let* ((scope (plist-get record :scope)))
          (etaf-scope-stop scope))
        failure))))

(defun etaf-app--buffer-killed ()
  "Release the application of the buffer being killed.
A close function error is reported, not signaled: signaling here would keep
the buffer alive."
  (when-let* ((failure (etaf-app--release (current-buffer))))
    (message "ETAF application %s: close failed: %s"
             (buffer-name) (error-message-string failure))))

(defun etaf-app--merge-meta (raw-options meta)
  "Merge META plist into RAW-OPTIONS `:meta', preserving explicit RAW-OPTIONS keys."
  (if (not meta)
      raw-options
    (let* ((copy (copy-sequence raw-options))
           (existing (plist-get copy :meta))
           (merged (if (and (listp existing) (cl-evenp (length existing)))
                       (let ((res (copy-sequence existing))
                             (tail meta))
                         (while tail
                           (let ((k (pop tail)) (v (pop tail)))
                             (unless (plist-member res k)
                               (setq res (plist-put res k v)))))
                         res)
                     (or existing meta))))
      (plist-put copy :meta merged))))

;;;###autoload
(cl-defun etaf-app-open (name view &key app state on-fit on-close background foreground
                              (cursor nil) mode-line (display t) mount-options meta
                              renderer)
  "Open VIEW as the application buffer NAME and return the buffer.
Optional APP names the application ID symbol (returned by `etaf-app-id' and
merged into `:meta' when omitted there).
An open application of the same NAME closes first, running its ON-CLOSE.
The buffer gets canvas display settings, then shows through DISPLAY: t
selects it in the selected window, a function receives the buffer, and nil
leaves it undisplayed.  ON-FIT, a function of the display window, runs in
the buffer before VIEW mounts and again in one reactive batch after each
settled change of that window or of the text scale.  ON-CLOSE, a function
of no arguments, runs once in the buffer when the buffer is killed or
`etaf-app-close' closes it, while VIEW is still mounted.

BACKGROUND and FOREGROUND, each a colour string, ref, computed or
zero-argument function, remap the default face; a reactive source repaints
when it changes.  CURSOR (nil by default; pass `inherit' to preserve the
buffer's existing cursor) sets `cursor-type' before mounting.
MODE-LINE nil (the default) hides the mode line, t keeps it, and another
value becomes `mode-line-format'.  STATE is returned by `etaf-app-state'.
MOUNT-OPTIONS, a plist or a function of the display window (nil when
undisplayed) that returns one, are passed to `etaf-mount'; a function runs
in the buffer after ON-FIT, so options such as a fixed viewport height can
come from the fitted state.  META, when non-nil, is a Runtime metadata plist
merged into `:meta' mount options (identifying `:app', `:kind', `:uri',
`:title' or reactive sources for observers).  RENDERER, when non-nil, selects
the rendering backend (`text', `auto', `gpu', or `gpu-mock') and is merged
into `:renderer' mount options unless MOUNT-OPTIONS already specifies one.
If mounting fails the application closes, the buffer is killed and the error
propagates."
  (unless (stringp name)
    (signal 'wrong-type-argument (list 'stringp name)))
  (let* ((app-id (or app (and (listp meta) (plist-get meta :app))))
         (meta (if (and app-id (not (and (listp meta) (plist-member meta :app))))
                   (append (list :app app-id) meta)
                 meta)))
    (when (and app-id (not (etaf-app--symbol-id-p app-id)))
      (signal 'wrong-type-argument (list 'symbolp app-id)))
    (when-let* ((existing (get-buffer name)))
      (when (etaf-app--live-record existing)
        (etaf-app-close existing)))
    (let ((buffer (get-buffer-create name))
          (opened nil))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (etaf-app--prepare-canvas cursor mode-line)
              (setq etaf-app--record (list :app app-id :state state :fit on-fit
                                           :close on-close))
            (add-hook 'kill-buffer-hook #'etaf-app--buffer-killed -50 t)
            (when (or background foreground)
              (let ((scope (etaf-effect-scope :detached t :name 'etaf-app)))
                (setq etaf-app--record (plist-put etaf-app--record :scope scope))
                (etaf-scope-run
                 scope
                 (lambda ()
                   (etaf-watch-effect
                    (lambda () (etaf-app--paint-canvas buffer background foreground))
                    :name 'etaf-app-canvas))))))
          (cond ((functionp display) (funcall display buffer))
                (display
                 ;; A user's `display-buffer' rules must not split the
                 ;; frame: the application owns the window it opens in.
                 (let ((display-buffer-overriding-action
                        '((display-buffer-same-window))))
                   (pop-to-buffer buffer))))
          (let ((window (get-buffer-window buffer t)))
            (when (and window on-fit)
              (with-current-buffer buffer (funcall on-fit window)))
            (let* ((raw-options (if (functionp mount-options)
                                    (with-current-buffer buffer
                                      (funcall mount-options window))
                                  mount-options))
                   (options (etaf-app--merge-meta raw-options meta))
                   (options (if (and renderer (not (plist-member options :renderer)))
                                (append (copy-sequence options) (list :renderer renderer))
                              options)))
              (etaf-mount buffer view options)
              ;; Hiding the mode line gives the window one more row, but its
              ;; cached geometry keeps the old body height until Emacs
              ;; redisplays it, so the Runtime mounted on the larger size.  A
              ;; canvas taller than its window scrolls as a whole, carrying
              ;; every pane along, so refit now and once more after that
              ;; redisplay.  A caller that pinned a viewport keeps it.
              (when (and window
                         (not (or (plist-member options :viewport-width)
                                  (plist-member options :viewport-height))))
                (with-current-buffer buffer
                  (etaf-app--refit-canvas buffer window)))))
          (setq opened t))
      (unless opened
        (when (buffer-live-p buffer)
          (etaf-app--release buffer)
          (kill-buffer buffer))))
    buffer)))

;;;###autoload
(defun etaf-app-close (&optional buffer-or-name)
  "Close the application in BUFFER-OR-NAME, the current buffer by default.
Run its close function, unmount its View and kill the buffer.  Return t.
A close function error propagates after the buffer is gone."
  (interactive)
  (let ((buffer (get-buffer (or buffer-or-name (current-buffer)))))
    (unless (etaf-app--live-record buffer)
      (user-error "Not an open ETAF application buffer"))
    (let ((failure (etaf-app--release buffer)))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (kill-buffer buffer)
      (when failure
        (signal (car failure) (cdr failure)))
      t)))

;;;###autoload
(defun etaf-app-state (&optional buffer-or-name)
  "Return the state of the open application in BUFFER-OR-NAME, or nil.
BUFFER-OR-NAME defaults to the current buffer.  The close function still
sees the state."
  (when-let* ((buffer (get-buffer (or buffer-or-name (current-buffer))))
              (record (etaf-app--live-record buffer t)))
    (plist-get record :state)))

;;;###autoload
(defun etaf-app-buffer (name)
  "Return the buffer of the open application NAME, or nil."
  (when-let* ((buffer (get-buffer name)))
    (and (etaf-app--live-record buffer) buffer)))

;;;###autoload
(defun etaf-app-id (&optional buffer-or-name)
  "Return the application ID symbol of BUFFER-OR-NAME, or nil."
  (when-let* ((buffer (get-buffer (or buffer-or-name (current-buffer)))))
    (or (when-let* ((record (etaf-app--live-record buffer t)))
          (plist-get record :app))
        (when-let* ((rt (etaf-runtime-for-buffer buffer))
                    (meta (etaf-runtime-meta rt)))
          (and (listp meta) (plist-get meta :app))))))

;;;; Application declarations and registry

(defvar etaf-app-register-functions nil
  "Abnormal hook run as `(FN ID MANIFEST)' when `etaf-app-register' runs.")

(defconst etaf-app--valid-hosts '(buffer desktop panel pip)
  "Supported host identifiers for `etaf-app-register'.")

(defconst etaf-app--valid-categories
  '(media reading productivity communication game system utility other)
  "Supported launcher categories for `etaf-app-register'.")

(defconst etaf-app--valid-spec-keys
  '(:title :feature :icon :category :description :hosts :open :session
    :window :panel :file-extensions :capabilities :doctor :theme)
  "Supported keyword keys in an `etaf-app-register' specification.")

(defvar etaf-app--registry (make-hash-table :test #'eq)
  "Registered ETAF application manifests keyed by application symbol.")

(defun etaf-app--symbol-id-p (value)
  "Return non-nil when VALUE is a non-nil, non-keyword, non-t symbol."
  (and (symbolp value) value (not (eq value t)) (not (keywordp value))))

(defun etaf-app--callable-ref-p (value)
  "Return non-nil when VALUE is a function or lazy function symbol."
  (or (functionp value) (etaf-app--symbol-id-p value)))

(defun etaf-app--keyword-plist-p (value)
  "Return non-nil when VALUE is a proper keyword plist."
  (and (listp value)
       (proper-list-p value)
       (zerop (% (length value) 2))
       (cl-loop for (k _v) on value by #'cddr always (keywordp k))))

(defun etaf-app--copy-tree (value)
  "Return a detached copy of VALUE while preserving function identity.
On Emacs 29 interpreted closures are cons cells, so raw `copy-tree'
would clone their lexical environments and break `eq' identity."
  (cond
   ((functionp value) value)
   ((consp value)
    (cons (etaf-app--copy-tree (car value))
          (etaf-app--copy-tree (cdr value))))
   (t value)))

(defun etaf-app--copy-entry (entry)
  "Return a detached copy of application manifest ENTRY."
  (when entry
    (let ((copy (copy-sequence entry)))
      (dolist (key '(:hosts :session :window :panel :file-extensions :capabilities :theme))
        (when-let* ((val (plist-get copy key)))
          (setq copy (plist-put copy key (etaf-app--copy-tree val)))))
      copy)))

(defun etaf-app--validate-session (id session)
  "Validate and normalize `:session' plist SESSION for application ID."
  (unless (etaf-app--keyword-plist-p session)
    (signal 'etaf-runtime-error
            (list (format "Application %s :session must be a keyword plist" id)
                  session)))
  (let ((create (plist-get session :create))
        (view (plist-get session :view))
        (close (plist-get session :close)))
    (unless (etaf-app--callable-ref-p create)
      (signal 'etaf-runtime-error
              (list (format "Application %s :session needs callable :create" id)
                    create)))
    (unless (etaf-app--callable-ref-p view)
      (signal 'etaf-runtime-error
              (list (format "Application %s :session needs callable :view" id)
                    view)))
    (when (and close (not (etaf-app--callable-ref-p close)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :session :close must be callable" id)
                    close)))
    (cl-loop for (k _v) on session by #'cddr
             unless (memq k '(:create :view :close :keep-alive :multiple-instances))
             do (signal 'etaf-runtime-error
                        (list (format "Unknown :session option %S for application %s" k id)
                              k))))
  (etaf-app--copy-tree session))

(defun etaf-app--normalize-spec (id spec)
  "Validate and normalize application ID and SPEC into a registry plist."
  (unless (etaf-app--symbol-id-p id)
    (signal 'etaf-runtime-error (list "Application ID must be a symbol" id)))
  (unless (etaf-app--keyword-plist-p spec)
    (signal 'etaf-runtime-error (list "Application spec must be a keyword plist" spec)))
  (cl-loop for (k _v) on spec by #'cddr
           unless (memq k etaf-app--valid-spec-keys)
           do (signal 'etaf-runtime-error
                      (list (format "Unknown application option %S for %s" k id) k)))
  (let* ((title (plist-get spec :title))
         (feature (if (plist-member spec :feature)
                      (plist-get spec :feature)
                    id))
         (icon (plist-get spec :icon))
         (category (or (plist-get spec :category) 'other))
         (description (plist-get spec :description))
         (open (plist-get spec :open))
         (doctor (plist-get spec :doctor))
         (session (when-let* ((raw (plist-get spec :session)))
                    (etaf-app--validate-session id raw)))
         (hosts (if (plist-member spec :hosts)
                    (plist-get spec :hosts)
                  (if session '(buffer desktop panel) '(buffer))))
         (window (plist-get spec :window))
         (panel (plist-get spec :panel))
         (exts (plist-get spec :file-extensions))
         (caps (plist-get spec :capabilities))
         (theme (plist-get spec :theme)))
    (unless (and (stringp title) (not (string-empty-p title)))
      (signal 'etaf-runtime-error
              (list (format "Application %s needs nonempty string :title" id) title)))
    (when (and feature (not (etaf-app--symbol-id-p feature)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :feature must be a symbol" id) feature)))
    (when (and icon (not (stringp icon)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :icon must be a string" id) icon)))
    (unless (memq category etaf-app--valid-categories)
      (signal 'etaf-runtime-error
              (list (format "Unsupported category %S for application %s" category id)
                    category)))
    (when (and description (not (stringp description)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :description must be a string" id)
                    description)))
    (when (and open (not (etaf-app--callable-ref-p open)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :open must be callable" id) open)))
    (when (and doctor (not (etaf-app--callable-ref-p doctor)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :doctor must be callable" id) doctor)))
    (unless (and (listp hosts) (proper-list-p hosts) hosts
                 (cl-every (lambda (h) (memq h etaf-app--valid-hosts)) hosts))
      (signal 'etaf-runtime-error
              (list (format "Application %s :hosts must be a nonempty subset of %S"
                            id etaf-app--valid-hosts)
                    hosts)))
    (when (and (or (memq 'desktop hosts) (memq 'panel hosts))
               (null session))
      (signal 'etaf-runtime-error
              (list (format "Application %s declares desktop/panel host without :session"
                            id)
                    hosts)))
    (when (and window (not (etaf-app--keyword-plist-p window)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :window must be a keyword plist" id) window)))
    (when (and panel (not (etaf-app--keyword-plist-p panel)))
      (signal 'etaf-runtime-error
              (list (format "Application %s :panel must be a keyword plist" id) panel)))
    (when (and exts (not (and (listp exts) (proper-list-p exts)
                              (cl-every (lambda (e) (and (stringp e) (not (string-empty-p e))))
                                        exts))))
      (signal 'etaf-runtime-error
              (list (format "Application %s :file-extensions must be strings" id) exts)))
    (when (and caps (not (and (listp caps) (proper-list-p caps)
                              (cl-every #'symbolp caps))))
      (signal 'etaf-runtime-error
              (list (format "Application %s :capabilities must be symbols" id) caps)))
    (when (and theme (not (or (etaf-app--symbol-id-p theme)
                              (etaf-app--keyword-plist-p theme))))
      (signal 'etaf-runtime-error
              (list (format "Application %s :theme must be a symbol or plist" id)
                    theme)))
    (list :id id
          :title (copy-sequence title)
          :feature feature
          :icon (and icon (copy-sequence icon))
          :category category
          :description (and description (copy-sequence description))
          :hosts (delete-dups (copy-sequence hosts))
          :open open
          :session session
          :window (and window (etaf-app--copy-tree window))
          :panel (and panel (etaf-app--copy-tree panel))
          :file-extensions (and exts (mapcar #'copy-sequence exts))
          :capabilities (and caps (copy-sequence caps))
          :doctor doctor
          :theme (and theme (etaf-app--copy-tree theme)))))

;;;###autoload
(defun etaf-app-register (id &rest spec)
  "Register or update ETAF application manifest ID from keyword plist SPEC.
Return a detached copy of the normalized manifest plist."
  (let ((entry (etaf-app--normalize-spec id spec)))
    (puthash id entry etaf-app--registry)
    (run-hook-with-args 'etaf-app-register-functions
                        id (etaf-app--copy-entry entry))
    (etaf-app--copy-entry entry)))

;;;###autoload
(defun etaf-app-unregister (id)
  "Remove registered ETAF application ID and return non-nil if it existed."
  (unless (etaf-app--symbol-id-p id)
    (signal 'etaf-runtime-error (list "Application ID must be a symbol" id)))
  (when (gethash id etaf-app--registry)
    (remhash id etaf-app--registry)
    t))

;;;###autoload
(defun etaf-app-get (id)
  "Return a detached manifest plist for registered application ID, or nil."
  (when-let* ((entry (gethash id etaf-app--registry)))
    (etaf-app--copy-entry entry)))

;;;###autoload
(defun etaf-app-list (&optional host category)
  "Return detached manifests of registered ETAF applications sorted by ID.
Optional HOST filters by `:hosts'; optional CATEGORY filters by `:category'."
  (when (and host (not (memq host etaf-app--valid-hosts)))
    (signal 'etaf-runtime-error (list "Unsupported application host" host)))
  (when (and category (not (memq category etaf-app--valid-categories)))
    (signal 'etaf-runtime-error (list "Unsupported application category" category)))
  (let (items)
    (maphash
     (lambda (_id entry)
       (when (and (or (null host) (memq host (plist-get entry :hosts)))
                  (or (null category) (eq category (plist-get entry :category))))
         (push (etaf-app--copy-entry entry) items)))
     etaf-app--registry)
    (sort items (lambda (a b)
                  (string< (symbol-name (plist-get a :id))
                           (symbol-name (plist-get b :id)))))))

(defun etaf-app--close-or-quit ()
  "Close the current ETAF application buffer, or quit the window."
  (if (etaf-app--live-record (current-buffer))
      (etaf-app-close (current-buffer))
    (quit-window)))

(setq etaf-keys-close-function #'etaf-app--close-or-quit)

(provide 'etaf-app)
;;; etaf-app.el ends here
