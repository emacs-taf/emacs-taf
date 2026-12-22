;;; zettel-app.el --- Application shell, interactive commands, CAPF and posframe panel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the Emacs buffer lifecycle (`etaf-app-open' with `:mode-line t'),
;; conflict-free `auto-modal-mode' / `C-g' buffer preparation, window viewport
;; syncing, `#tag' and `[[card]]' CAPF completion, native Markdown buffer
;; editing (`o') with `after-save-hook' live sync, and cross-buffer quick
;; capture (`zettel-capture' and floating panel sessions).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-store)
(require 'zettel-layout)
(require 'zettel-model)
(require 'zettel-keys)
(require 'zettel-views-cards)
(require 'zettel-views)

(declare-function etaf-help "etaf" (&optional runtime))

(defcustom zettel-buffer-name "*Zettel*"
  "Buffer name of the mounted `zettel' workspace."
  :type 'string
  :group 'zettel)

(defvar-local zettel--buffer-model nil
  "Buffer-local `zettel' session model bound on any mounted workspace buffer.")

(defvar-local zettel--linked-app-buffer nil
  "When set in a native Markdown card buffer, points to its `*Zettel*' buffer.")

(defvar zettel--pending-source-context nil
  "Source `file:line' string captured before opening a floating panel.")

(defun zettel--detect-buffer-source ()
  "Capture `file:line' from current buffer when invoked outside `*Zettel*'."
  (when (and (not (equal (buffer-name) zettel-buffer-name))
             buffer-file-name)
    (format "%s:%d"
            (abbreviate-file-name buffer-file-name)
            (line-number-at-pos))))

(defun zettel--current (&optional model)
  "Return MODEL or active `*Zettel*' buffer model; signal `user-error' if none."
  (or model
      (and (listp zettel--buffer-model)
           (plist-get zettel--buffer-model :store)
           zettel--buffer-model)
      (let ((state (ignore-errors (etaf-app-state))))
        (and (listp state) (plist-get state :store) state))
      (when-let* ((buf (get-buffer zettel-buffer-name))
                  ((buffer-live-p buf)))
        (with-current-buffer buf
          (or (and (listp zettel--buffer-model)
                   (plist-get zettel--buffer-model :store)
                   zettel--buffer-model)
              (let ((state (ignore-errors (etaf-app-state))))
                (and (listp state) (plist-get state :store) state)))))
      (user-error "Zettel is not open; run M-x zettel first")))

(defun zettel--runtime (&optional buffer)
  "Return mounted ETAF runtime for BUFFER (default current or `*Zettel*')."
  (let ((buf (or buffer
                 (and (ignore-errors (etaf-runtime-for-buffer (current-buffer)))
                      (current-buffer))
                 (get-buffer zettel-buffer-name))))
    (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf))))

(defun zettel--keyboard-quit ()
  "Dismiss any active Zettel modal, editor or filter on `C-g'; else quit."
  (if (region-active-p)
      (deactivate-mark)
    (let ((model (ignore-errors (etaf-app-state))))
      (unless (and (listp model)
                   (plist-get model :store)
                   (zettel--dismiss-layer model))
        (keyboard-quit)))))

(defun zettel--prepare-buffer (buffer)
  "Quiet interfering text minor modes, hide cursor, and bind `C-g' on BUFFER."
  (with-current-buffer buffer
    ;; Disable `auto-modal-mode' FIRST because its teardown resets `cursor-type'!
    (dolist (mode '(auto-modal-mode
                    auto-modal-control-mode
                    hungry-delete-mode
                    electric-pair-local-mode
                    bujo-bullet-mode
                    gkroam-mode))
      (when (and (boundp mode) (symbol-value mode) (fboundp mode))
        (funcall mode -1)))
    (setq-local cursor-type nil
                electric-indent-inhibit t)
    (let ((table (if buffer-display-table
                     (copy-sequence buffer-display-table)
                   (if standard-display-table
                       (copy-sequence standard-display-table)
                     (make-display-table)))))
      (set-display-table-slot table 'truncation ?\s)
      (setq-local buffer-display-table table))
    (when-let* ((win (get-buffer-window buffer t)))
      (set-window-fringes win 0 1 nil t))))

(defun zettel--sync-window (model window)
  "Sync MODEL viewport cols, rows and pixel width from live Emacs WINDOW."
  (when (window-live-p window)
    (let* ((rt (zettel--runtime (window-buffer window)))
           (metrics (or (and rt (ignore-errors (etaf-display-metrics rt)))
                        (ignore-errors (etaf-display-metrics))))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (/ (window-body-width window t)
                             (max 1 (window-body-width window))))))
           (lh (max 1 (or (plist-get metrics :line-height)
                          (/ (window-body-height window t)
                             (max 1 (window-body-height window))))))
           (vp (and rt (ignore-errors (etaf-runtime-window-viewport rt))))
           (w-px (or (car-safe vp) (window-body-width window t)))
           (h-px (window-body-height window t))
           (cols (max 40 (/ w-px cw)))
           (rows (max 12 (min (window-body-height window) (floor h-px lh)))))
      (etaf-batch
       (etaf-set-value (plist-get model :width) cols)
       (etaf-set-value (plist-get model :width-px) w-px)
       (etaf-set-value (plist-get model :height) rows)))))

(defun zettel--make-capf (model)
  "Return a CAPF function completing `#tags' and `[[cards]]' from MODEL."
  (lambda ()
    (let ((pt (point))
          (bol (line-beginning-position)))
      (cond
       ((save-excursion
          (re-search-backward "\\[\\[\\([^]\n|]*\\)\\=" bol t))
        (let* ((beg (match-beginning 1))
               (end pt)
               (cards (seq-remove (lambda (c) (plist-get c :archived))
                                  (etaf-value (plist-get model :cards))))
               (cands (seq-uniq
                       (mapcar (lambda (c)
                                 (let ((t1 (plist-get c :title)))
                                   (if (and t1 (not (string-empty-p t1)))
                                       (concat t1 "]]")
                                     (concat (plist-get c :id) "]]"))))
                               cards))))
          (list beg end cands :exclusive 'no)))
       ((save-excursion
          (re-search-backward "\\(?:^\\|[ \t(（「[]\\)\\(#[^# \t\n]*\\)\\=" bol t))
        (let* ((beg (match-beginning 1))
               (end pt)
               (summary (zettel-model-tag-tree model))
               (cands (mapcar (lambda (row) (plist-get row :tag))
                              (plist-get summary :tags))))
          (list beg end cands :exclusive 'no)))))))

(defun zettel--end-input ()
  "Blur any active `etaf-text-input' session without triggering `:on-submit'."
  (when-let* ((rt (zettel--runtime)))
    (when (and (etaf-runtime-mounted-p rt)
               (fboundp 'etaf-text-input-active-p)
               (etaf-text-input-active-p rt))
      (etaf-text-input-end 'blur))))

(defun zettel--focus-field (ref-sym)
  "Flush mounted runtime synchronously and begin editing on REF-SYM in 1 frame."
  (when-let* ((rt (zettel--runtime)))
    (when (etaf-runtime-mounted-p rt)
      (condition-case nil
          (progn
            (etaf-runtime-flush rt)
            (etaf-text-input-begin rt ref-sym))
        (error
         (run-at-time
          0 nil
          (lambda ()
            (when (etaf-runtime-mounted-p rt)
              (etaf-runtime-flush rt)
              (ignore-errors (etaf-text-input-begin rt ref-sym))))))))))

(defun zettel--focus-ref-async (ref-sym)
  "Flush mounted runtime synchronously and focus REF-SYM in 1 frame."
  (when-let* ((rt (zettel--runtime)))
    (when (etaf-runtime-mounted-p rt)
      (condition-case nil
          (progn
            (etaf-runtime-flush rt)
            (when (etaf-host-ref-bounds rt ref-sym)
              (etaf-focus rt ref-sym)))
        (error
         (run-at-time
          0 nil
          (lambda ()
            (when (etaf-runtime-mounted-p rt)
              (etaf-runtime-flush rt)
              (when (etaf-host-ref-bounds rt ref-sym)
                (ignore-errors (etaf-focus rt ref-sym)))))))))))

(defun zettel--sync-wall-focus (model)
  "Synchronize Ebox scroll and focus with MODEL's `:selected-id' on the Wall."
  (when (and (eq (etaf-value (plist-get model :view)) 'wall)
             (null (etaf-value (plist-get model :overlay))))
    (when-let* ((sel-id (etaf-value (plist-get model :selected-id)))
                (rt (zettel--runtime)))
      (when (etaf-runtime-mounted-p rt)
        (let ((card-ref (intern (concat "zettel-wall-" sel-id))))
          (etaf-runtime-flush rt)
          (ignore-errors (etaf-scroll-into-view rt card-ref))
          (etaf-runtime-flush rt)
          (when (etaf-host-ref-bounds rt card-ref)
            (ignore-errors (etaf-focus rt card-ref))))))))

(defun zettel--layout (model)
  "Compute current responsive layout plist for MODEL."
  (zettel-compute-layout
   (etaf-value (plist-get model :width))
   (etaf-value (plist-get model :height))
   (etaf-value (plist-get model :width-px))
   (plist-get model :panel-p)
   (etaf-value (plist-get model :sidebar-open))
   (etaf-value (plist-get model :placement))))

(defun zettel--grid-cols (model)
  "Compute active Card Wall column count for MODEL."
  (plist-get (zettel--layout model) :grid-cols))

(defun zettel--move-wall (model dx dy)
  "Move Card Wall selection in MODEL by `(DX, DY)' and sync Ebox focus."
  (when-let* ((next-id (zettel-model-move-grid model dx dy (zettel--grid-cols model))))
    (zettel--sync-wall-focus model)
    next-id))

(defun zettel--on-source-saved ()
  "Buffer-local `after-save-hook' syncing saved `.md' edits back into `*Zettel*'."
  (when (and zettel--linked-app-buffer
             (buffer-live-p zettel--linked-app-buffer))
    (with-current-buffer zettel--linked-app-buffer
      (when-let* ((model (ignore-errors (etaf-app-state)))
                  ((plist-get model :store)))
        (zettel-model-refresh model)
        (etaf-set-value (plist-get model :status-msg)
                        "Synced changes from Markdown buffer")))))

(defun zettel--jump-to-source (source)
  "Open `file:line' or URL SOURCE referenced by a card."
  (cond
   ((or (null source) (string-empty-p source)) nil)
   ((string-match "\\`https?://" source)
    (browse-url source))
   ((string-match "\\`\\(.+\\):\\([0-9]+\\)\\'" source)
    (let ((file (expand-file-name (match-string 1 source)))
          (line (string-to-number (match-string 2 source))))
      (if (file-readable-p file)
          (progn
            (find-file-other-window file)
            (goto-char (point-min))
            (forward-line (1- (max 1 line))))
        (message "Source: %s" source))))
   (t (message "Source: %s" source))))

(defun zettel--cycle-placement (model)
  "Cycle MODEL's `:placement' across `right', `bottom', `top', `left', `center'."
  (let* ((cur (etaf-value (plist-get model :placement)))
         (next (pcase cur
                 ('right  'bottom)
                 ('bottom 'top)
                 ('top    'left)
                 ('left   'center)
                 (_       'right))))
    (setq zettel-sheet-placement next)
    (etaf-batch
     (etaf-set-value (plist-get model :placement) next)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Sheet placement: %s" next)))
    next))

(defun zettel--cycle-theme (model)
  "Cycle MODEL's `:theme-mode' across `auto' -> `dark' -> `light'."
  (let* ((cur (etaf-value (plist-get model :theme-mode)))
         (next (pcase cur
                 ('auto 'dark)
                 ('dark 'light)
                 (_ 'auto))))
    (etaf-batch
     (etaf-set-value (plist-get model :theme-mode) next)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Theme: %s"
                             (pcase next
                               ('dark "dark")
                               ('light "light")
                               (_ "auto")))))))

(defun zettel--dismiss-layer (model)
  "Dismiss topmost layer: overlay -> edit -> peek -> new -> search -> filter."
  (let ((had-input (when-let* ((rt (zettel--runtime)))
                     (and (etaf-runtime-mounted-p rt)
                          (fboundp 'etaf-text-input-active-p)
                          (etaf-text-input-active-p rt)))))
    (zettel--end-input)
    (cond
     ((etaf-value (plist-get model :overlay))
      (etaf-set-value (plist-get model :overlay) nil)
      (zettel--sync-wall-focus model)
      t)
     ((etaf-value (plist-get model :editing-id))
      (etaf-batch
       (etaf-set-value (plist-get model :editing-id) nil)
       (etaf-set-value (plist-get model :editing-draft) ""))
      (zettel--focus-ref-async 'zettel-btn-edit)
      t)
     ((eq (etaf-value (plist-get model :view)) 'detail)
      (etaf-set-value (plist-get model :view) 'wall)
      (zettel--sync-wall-focus model)
      t)
     ((and (not (plist-get model :panel-p))
           (eq (etaf-value (plist-get model :view)) 'new))
      (zettel-model-cancel-new model)
      (zettel--sync-wall-focus model)
      t)
     (had-input
      (zettel--sync-wall-focus model)
      t)
     ((not (string-empty-p (or (etaf-value (plist-get model :search)) "")))
      (etaf-batch
       (etaf-set-value (plist-get model :search) "")
       (zettel-model-ensure-selection model))
      (zettel--sync-wall-focus model)
      t)
     ((not (memq (etaf-value (plist-get model :filter)) '(nil all)))
      (etaf-batch
       (etaf-set-value (plist-get model :filter) 'all)
       (zettel-model-ensure-selection model))
      (zettel--sync-wall-focus model)
      t)
     (t nil))))

(defun zettel--focused-in-sidebar-p ()
  "Return non-nil when current Ebox focus sits on a left-sidebar item."
  (when-let* ((rt (zettel--runtime))
              ((etaf-runtime-mounted-p rt))
              (ref (etaf-focused-host-ref rt)))
    (or (string-prefix-p "zettel-nav-" (symbol-name ref))
        (eq ref 'zettel-btn-hide-sidebar))))

(defun zettel--handle-direction (model direction)
  "Root `:on-direction' handler routing arrows and `C-n/p/f/b' smoothly."
  (cond
   ((or (etaf-value (plist-get model :overlay))
        (eq (etaf-value (plist-get model :view)) 'detail)
        (eq (etaf-value (plist-get model :view)) 'new))
    'release)
   ((zettel--focused-in-sidebar-p)
    (if (eq direction 'right)
        (progn
          (zettel--sync-wall-focus model)
          'handled)
      'release))
   (t
    (pcase direction
      ('left  (zettel--move-wall model -1 0) 'handled)
      ('right (zettel--move-wall model 1 0)  'handled)
      ('down  (zettel--move-wall model 0 1)  'handled)
      ('up    (zettel--move-wall model 0 -1) 'handled)
      (_ 'release)))))

(defun zettel--open-native-buffer (model &optional card-id)
  "Open CARD-ID's `.md' file in a native Emacs buffer linked to `*Zettel*'."
  (let* ((cid (or card-id (zettel-model-focused-id model)))
         (card (and cid (zettel-model-find model cid))))
    (unless card
      (user-error "No note selected"))
    (let* ((root (plist-get (plist-get model :store) :root))
           (abs (expand-file-name (plist-get card :relpath) root))
           (app-buf (get-buffer zettel-buffer-name))
           (buf (find-file-other-window abs)))
      (with-current-buffer buf
        (setq-local zettel--linked-app-buffer app-buf)
        (add-hook 'after-save-hook #'zettel--on-source-saved nil t))
      buf)))

(defun zettel--insert-link-for (model)
  "Prompt for a target card and append a `[[wiki-link]]' to the focused card."
  (let* ((cid (zettel-model-focused-id model))
         (others (seq-filter
                  (lambda (c)
                    (and (not (plist-get c :archived))
                         (not (equal (plist-get c :id) cid))))
                  (etaf-value (plist-get model :cards))))
         (choices (mapcar (lambda (c)
                            (cons (format "%s (%s)"
                                          (plist-get c :display-title)
                                          (plist-get c :id))
                                  (plist-get c :id)))
                          others)))
    (unless cid (user-error "No note selected"))
    (unless choices (user-error "No other notes available to link"))
    (let* ((pick (completing-read "Link to note: " (mapcar #'car choices) nil t))
           (to-id (cdr (assoc pick choices))))
      (when to-id
        (zettel-model-link-two model cid to-id)))))

(defun zettel--build-actions (model)
  "Build UI callback plist binding MODEL mutations to views."
  (let ((capf (zettel--make-capf model)))
    (list
     :capf capf
     :on-direction
     (lambda (dir) (zettel--handle-direction model dir))
     :on-dismiss
     (lambda () (zettel--dismiss-layer model))
     :on-theme
     (lambda ()
       (zettel--end-input)
       (zettel--cycle-theme model))
     :on-cycle-placement
     (lambda ()
       (zettel--end-input)
       (zettel--cycle-placement model))
     :on-help
     (lambda ()
       (zettel--end-input)
       (when-let* ((rt (zettel--runtime)))
         (etaf-help rt)))
     :on-toggle-sidebar
     (lambda ()
       (zettel--end-input)
       (let ((cols (etaf-value (plist-get model :width))))
         (if (< cols 96)
             (etaf-set-value (plist-get model :overlay)
                             (if (eq (etaf-value (plist-get model :overlay)) 'tags)
                                 nil
                               'tags))
           (let ((next (not (etaf-value (plist-get model :sidebar-open)))))
             (etaf-set-value (plist-get model :sidebar-open) next)
             (zettel--sync-wall-focus model)))))
     :on-go-wall
     (lambda ()
       (zettel--end-input)
       (etaf-batch
        (etaf-set-value (plist-get model :editing-id) nil)
        (etaf-set-value (plist-get model :overlay) nil)
        (etaf-set-value (plist-get model :view) 'wall))
       (zettel--sync-wall-focus model))
     :on-open-tags
     (lambda ()
       (zettel--end-input)
       (let ((closing (eq (etaf-value (plist-get model :overlay)) 'tags)))
         (etaf-set-value (plist-get model :overlay) (if closing nil 'tags))
         (when closing
           (zettel--sync-wall-focus model))))
     :on-close-tags
     (lambda ()
       (zettel--end-input)
       (etaf-set-value (plist-get model :overlay) nil)
       (zettel--sync-wall-focus model))
     :on-pick-filter
     (lambda (next-scope)
       (zettel--end-input)
       (etaf-batch
        (etaf-set-value (plist-get model :filter) next-scope)
        (etaf-set-value (plist-get model :editing-id) nil)
        (etaf-set-value (plist-get model :view) 'wall)
        (etaf-set-value (plist-get model :overlay) nil)
        (zettel-model-ensure-selection model))
       (zettel--sync-wall-focus model))
     :on-clear-filter
     (lambda ()
       (zettel--end-input)
       (etaf-batch
        (etaf-set-value (plist-get model :filter) 'all)
        (zettel-model-ensure-selection model))
       (zettel--sync-wall-focus model))
     :on-clear-search
     (lambda ()
       (zettel--end-input)
       (etaf-batch
        (etaf-set-value (plist-get model :search) "")
        (zettel-model-ensure-selection model))
       (zettel--sync-wall-focus model))
     :on-search-submit
     (lambda (&optional _txt)
       (zettel--end-input)
       (etaf-batch
        (etaf-set-value (plist-get model :view) 'wall)
        (zettel-model-ensure-selection model))
       (zettel--sync-wall-focus model))
     :on-select-card
     (lambda (cid)
       (zettel--end-input)
       (etaf-set-value (plist-get model :selected-id) cid))
     :on-open-card
     (lambda (cid)
       (zettel--end-input)
       (zettel-model-open-card model cid)
       (zettel--focus-ref-async 'zettel-btn-edit))
     :on-adjacent-card
     (lambda (delta)
       (zettel--end-input)
       (zettel-model-step-adjacent model delta)
       (zettel--focus-ref-async 'zettel-btn-edit))
     :on-restore-card
     (lambda (cid)
       (zettel--end-input)
       (zettel-model-restore model cid))
     :on-step-back
     (lambda (&optional target-id)
       (zettel--end-input)
       (let ((res (zettel-model-step-back model target-id)))
         (if res
             (zettel--focus-ref-async 'zettel-btn-edit)
           (zettel--sync-wall-focus model))))
     :on-open-new
     (lambda ()
       (zettel--end-input)
       (zettel-model-begin-new model)
       (zettel--focus-field 'zettel-new-input))
     :on-submit-new
     (lambda (&optional txt)
       (zettel--end-input)
       (let* ((raw (or txt (etaf-value (plist-get model :draft))))
              (trimmed (string-trim (or raw ""))))
         (if (string-empty-p trimmed)
             (etaf-set-value (plist-get model :status-msg)
                             "Write note text first (or press Esc to cancel)")
           (let ((src (etaf-value (plist-get model :draft-source))))
             (zettel-model-add model trimmed :source src)
             (etaf-set-value (plist-get model :draft-source) nil)
             (when-let* (((plist-get model :panel-p))
                         (live (get-buffer zettel-buffer-name))
                         ((buffer-live-p live))
                         (live-model (with-current-buffer live
                                       (ignore-errors (etaf-app-state)))))
               (unless (eq live-model model)
                 (zettel-model-refresh live-model)))
             (if (plist-get model :panel-p)
                 (when (fboundp 'etaf-posframe-app-quit)
                   (funcall 'etaf-posframe-app-quit 'zettel))
               (zettel--sync-wall-focus model))))))
     :on-cancel-new
     (lambda (&optional _txt)
       (zettel--end-input)
       (if (plist-get model :panel-p)
           (when (fboundp 'etaf-posframe-app-quit)
             (funcall 'etaf-posframe-app-quit 'zettel))
         (zettel-model-cancel-new model)
         (zettel--sync-wall-focus model)))
     :on-begin-edit
     (lambda (cid)
       (zettel--end-input)
       (unless (eq (etaf-value (plist-get model :view)) 'detail)
         (zettel-model-open-card model cid))
       (etaf-batch
        (etaf-set-value (plist-get model :editing-id) cid)
        (etaf-set-value (plist-get model :editing-draft)
                        (zettel-model-editable-text model cid)))
       (zettel--focus-field 'zettel-edit-input))
     :on-save-edit
     (lambda (cid &optional txt)
       (zettel--end-input)
       (let ((final (or txt (etaf-value (plist-get model :editing-draft)))))
         (zettel-model-update-body model cid final)
         (zettel--focus-ref-async 'zettel-btn-edit)))
     :on-cancel-edit
     (lambda (&optional _txt)
       (zettel--end-input)
       (etaf-batch
        (etaf-set-value (plist-get model :editing-id) nil)
        (etaf-set-value (plist-get model :editing-draft) ""))
       (zettel--focus-ref-async 'zettel-btn-edit))
     :on-edit-file
     (lambda (cid)
       (zettel--end-input)
       (zettel--open-native-buffer model cid))
     :on-insert-link
     (lambda ()
       (zettel--end-input)
       (zettel--insert-link-for model))
     :on-link-two
     (lambda (from-id to-id)
       (zettel--end-input)
       (zettel-model-link-two model from-id to-id))
     :on-toggle-pin
     (lambda (cid)
       (zettel--end-input)
       (zettel-model-toggle-pin model cid))
     :on-archive
     (lambda (cid)
       (zettel--end-input)
       (zettel-model-archive model cid)
       (zettel--sync-wall-focus model))
     :on-follow-link
     (lambda (target)
       (zettel--end-input)
       (zettel-model-follow-link model target)
       (zettel--focus-ref-async 'zettel-btn-edit))
     :on-jump-source
     (lambda (src)
       (zettel--end-input)
       (zettel--jump-to-source src)))))

(defun zettel-view (model)
  "Return mountable ETAF root View for `zettel' session MODEL."
  (zettel-ensure-keymaps)
  (zettel-views-root model (zettel--build-actions model)))

;;; ---------------------------------------------------------------------------
;;; Public Interactive Commands
;;; ---------------------------------------------------------------------------

(defun zettel-panel-create ()
  "Create a floating `etaf-posframe' quick-capture session for `zettel'."
  (let ((src (or zettel--pending-source-context
                 (zettel--detect-buffer-source))))
    (setq zettel--pending-source-context nil)
    (zettel-create :panel t :source-context src :width 60 :height 15)))

;;;###autoload
(defun zettel (&optional directory)
  "Open the `zettel' workspace at DIRECTORY (alias of `zettel-open')."
  (interactive)
  (zettel-open directory))

;;;###autoload
(defun zettel-open (&optional directory mount-options)
  "Mount or switch to the `zettel' workspace over DIRECTORY and return buffer."
  (interactive)
  (let* ((target-root (file-name-as-directory
                       (expand-file-name (or directory zettel-default-directory))))
         (existing (etaf-app-buffer zettel-buffer-name))
         (reuse-model
          (and existing (null mount-options)
               (with-current-buffer existing
                 (let ((st (ignore-errors (etaf-app-state))))
                   (and (listp st)
                        (equal (plist-get (plist-get st :store) :root) target-root)
                        st))))))
    (if reuse-model
        (progn
          (zettel-model-refresh reuse-model)
          (zettel--prepare-buffer existing)
          (pop-to-buffer-same-window existing)
          existing)
      (let* ((model (zettel-create :directory target-root))
             (view (zettel-view model)))
        (when (consp mount-options)
          (when-let* ((vw (plist-get mount-options :viewport-width)))
            (etaf-set-value (plist-get model :width-px) vw)
            (etaf-set-value (plist-get model :width)
                            (max 40 (if (>= vw 320) (/ vw 8) vw))))
          (when-let* ((vh (plist-get mount-options :viewport-height)))
            (etaf-set-value (plist-get model :height)
                            (max 12 (if (> vh 120) (/ vh 16) vh)))))
        (let ((buffer
               (etaf-app-open
                zettel-buffer-name
                view
                :state model
                :mode-line t
                :cursor nil
                :mount-options mount-options
                :on-fit (lambda (win)
                          (when (and win (not (consp mount-options)))
                            (zettel--sync-window model win)))
                :on-close (lambda () (zettel-destroy model)))))
          (zettel--prepare-buffer buffer)
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (when (not (consp mount-options))
                (when-let* ((win (or (get-buffer-window buffer t)
                                     (selected-window))))
                  (zettel--sync-window model win)))
              (zettel--sync-wall-focus model)))
          buffer)))))

;;;###autoload
(defun zettel-close ()
  "Close the `*Zettel*' workspace buffer."
  (interactive)
  (if (etaf-app-buffer zettel-buffer-name)
      (etaf-app-close zettel-buffer-name)
    (if-let* ((buf (get-buffer zettel-buffer-name)))
        (kill-buffer buf)
      (user-error "Zettel is not open"))))

;;;###autoload
(defun zettel-sync (&optional directory)
  "Incrementally sync disk `.md' cards at DIRECTORY into the SQLite index."
  (interactive)
  (let ((live (ignore-errors (zettel--current))))
    (if (and live (or (null directory)
                      (equal (file-name-as-directory
                              (expand-file-name directory))
                             (plist-get (plist-get live :store) :root))))
        (progn
          (zettel--end-input)
          (let ((cnt (length (zettel-model-refresh live))))
            (etaf-set-value (plist-get live :status-msg)
                            "Synced Markdown files from disk")
            cnt))
      (let ((store (zettel-store-open directory :no-seed)))
        (unwind-protect
            (length (zettel-store-sync store))
          (zettel-store-close store))))))

;;;###autoload
(defun zettel-capture (text &optional source)
  "Quickly capture Markdown card TEXT (with optional SOURCE `file:line').
Works from any Emacs buffer as well as inside `*Zettel*'."
  (interactive
   (list (read-string "Quick note (#tags and [[links]] supported): ")
         (zettel--detect-buffer-source)))
  (let ((trimmed (string-trim (or text ""))))
    (unless (string-empty-p trimmed)
      (let* ((live (ignore-errors (zettel--current)))
             (id (if live
                     (zettel-model-add live trimmed :source source)
                   (let ((m (zettel-create :seed nil)))
                     (unwind-protect
                         (zettel-model-add m trimmed :source source)
                       (zettel-destroy m))))))
        (when (called-interactively-p 'interactive)
          (message "Saved note: %s" id))
        id))))

;;;###autoload
(defun zettel-doctor (&optional directory)
  "Return capability facts about `zettel' workspace DIRECTORY as a plist."
  (interactive)
  (let* ((root (file-name-as-directory
                (expand-file-name (or directory zettel-default-directory))))
         (db-file (expand-file-name ".zettel/index.sqlite3" root))
         (sqlite-ok (and (fboundp 'sqlite-available-p) (sqlite-available-p) t)))
    (list :required
          (list (list "sqlite" sqlite-ok
                      (if sqlite-ok
                          "Built-in Emacs SQLite support active."
                        "Rebuild Emacs 29+ with --with-sqlite3.")))
          :optional nil
          :directory root
          :exists (file-directory-p root)
          :writable (file-writable-p
                     (if (file-exists-p root)
                         root
                       (file-name-directory (directory-file-name root))))
          :sqlite sqlite-ok
          :db-file db-file
          :cards (length (or (zettel--disk-card-files root) nil)))))

(defun zettel-view-wall ()
  "Close any open Note Sheet or modal and return to the Card Wall."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-batch
     (etaf-set-value (plist-get m :editing-id) nil)
     (etaf-set-value (plist-get m :overlay) nil)
     (etaf-set-value (plist-get m :view) 'wall))
    (zettel--sync-wall-focus m)))

(defun zettel-prev-col ()
  "Move cursor one card left (or previous card inside Center Peek)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (zettel-model-step-adjacent m -1)
      (zettel--move-wall m -1 0))))

(defun zettel-next-col ()
  "Move cursor one card right (or next card inside Center Peek)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (zettel-model-step-adjacent m 1)
      (zettel--move-wall m 1 0))))

(defun zettel-next-row ()
  "Move cursor one card row down on the Card Wall (or step down in Sheet)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (when-let* ((rt (zettel--runtime)))
          (etaf-direction 'down rt))
      (zettel--move-wall m 0 1))))

(defun zettel-prev-row ()
  "Move cursor one card row up on the Card Wall (or step up in Sheet)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (when-let* ((rt (zettel--runtime)))
          (etaf-direction 'up rt))
      (zettel--move-wall m 0 -1))))

(defun zettel-activate ()
  "Open selected card in Note Sheet (or restore when viewing Trash)."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :filter)) 'trash)
        (zettel-model-restore m)
      (zettel-model-open-card m)
      (zettel--focus-ref-async 'zettel-btn-edit))))

(defun zettel-back ()
  "Step back along the link trail in Note Sheet, or return to the Wall."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (res (zettel-model-step-back m)))
    (if res
        (zettel--focus-ref-async 'zettel-btn-edit)
      (zettel--sync-wall-focus m))))

(defun zettel-new ()
  "Open the borderless paper `New Note' sheet."
  (interactive)
  (let* ((m (zettel--current))
         (actions (zettel--build-actions m)))
    (funcall (plist-get actions :on-open-new))))

(defun zettel-edit ()
  "Open selected card in Note Sheet and begin borderless Markdown editing."
  (interactive)
  (let* ((m (zettel--current))
         (cid (zettel-model-focused-id m))
         (actions (zettel--build-actions m)))
    (when cid
      (funcall (plist-get actions :on-begin-edit) cid))))

(defun zettel-edit-source ()
  "Open the selected card's underlying `.md' file in a native Emacs buffer."
  (interactive)
  (zettel--open-native-buffer (zettel--current)))

(defun zettel-toggle-sidebar ()
  "Show or hide the collapsible left label and `#tag' sidebar."
  (interactive)
  (let* ((m (zettel--current))
         (actions (zettel--build-actions m)))
    (funcall (plist-get actions :on-toggle-sidebar))))

(defun zettel-cycle-placement ()
  "Cycle sheet placement across `right', `bottom', `top', `left' and `center'."
  (interactive)
  (zettel--end-input)
  (zettel--cycle-placement (zettel--current)))

(defun zettel-filter ()
  "Toggle the Filter Notes modal dialog."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-set-value (plist-get m :overlay)
                    (if (eq (etaf-value (plist-get m :overlay)) 'tags)
                        nil
                      'tags))))

(defun zettel-toggle-pin ()
  "Pin or unpin the selected card."
  (interactive)
  (zettel-model-toggle-pin (zettel--current)))

(defun zettel-insert-link ()
  "Prompt for a target card and append a `[[wiki-link]]' to the selected card."
  (interactive)
  (zettel--insert-link-for (zettel--current)))

(defun zettel-archive ()
  "Move selected card to Trash, or delete permanently inside Trash."
  (interactive)
  (let ((m (zettel--current)))
    (zettel-model-archive m)
    (zettel--sync-wall-focus m)))

(defun zettel-restore ()
  "Restore selected card from Trash."
  (interactive)
  (zettel-model-restore (zettel--current)))

(defun zettel-undo ()
  "Undo the last card mutation."
  (interactive)
  (zettel-model-undo (zettel--current)))

(defun zettel-copy-wiki-link ()
  "Copy `[[Note Title]]' wiki-link for the focused card to `kill-ring'."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (cid (zettel-model-focused-id m))
         (card (and cid (zettel-model-find m cid))))
    (unless card
      (user-error "No note selected"))
    (let* ((title (string-trim (or (plist-get card :title) "")))
           (target (if (string-empty-p title) cid title))
           (link (format "[[%s]]" target)))
      (kill-new link)
      (etaf-set-value (plist-get m :status-msg)
                      (format "Copied %s" link))
      link)))

(defun zettel-actions ()
  "Open mnemonic single-key action menu (`etaf-action-menu') for selected note."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (rt (zettel--runtime))
         (cid (zettel-model-focused-id m))
         (card (and cid (zettel-model-find m cid))))
    (unless (and rt card)
      (user-error "No note selected"))
    (let ((archived (plist-get card :archived))
          (pinned (plist-get card :pinned))
          (title (zettel-views-clip (plist-get card :display-title) 28)))
      (etaf-action-menu
       (format "Note: %s" title)
       (if archived
           (list (list "R" "Restore from Trash" #'zettel-restore)
                 (list "d" "Delete permanently" #'zettel-archive :danger t))
         (list (list "e" "Edit inline" #'zettel-edit)
               (list "p" (if pinned "Unpin note" "Pin note") #'zettel-toggle-pin)
               (list "w" "Copy [[wiki-link]]" #'zettel-copy-wiki-link)
               (list "L" "Link to another note" #'zettel-insert-link)
               (list "o" "Open .md in Emacs" #'zettel-edit-source)
               (list "d" "Move to Trash" #'zettel-archive :danger t)))
       rt))))

(defun zettel--set-scope (scope label)
  "Switch active `*Zettel*' filter to SCOPE and announce LABEL."
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-batch
     (etaf-set-value (plist-get m :filter) scope)
     (etaf-set-value (plist-get m :editing-id) nil)
     (etaf-set-value (plist-get m :view) 'wall)
     (etaf-set-value (plist-get m :overlay) nil)
     (zettel-model-ensure-selection m)
     (etaf-set-value (plist-get m :status-msg) (format "Filter: %s" label)))
    (zettel--sync-wall-focus m)))

(defun zettel-filter-all ()
  "Show All Notes on the Card Wall (`1')."
  (interactive)
  (zettel--set-scope 'all "All Notes"))

(defun zettel-filter-pinned ()
  "Show Pinned notes on the Card Wall (`2')."
  (interactive)
  (zettel--set-scope 'pinned "Pinned"))

(defun zettel-filter-untagged ()
  "Show Untagged notes on the Card Wall (`3')."
  (interactive)
  (zettel--set-scope 'untagged "Untagged"))

(defun zettel-filter-trash ()
  "Show archived notes in Trash (`4')."
  (interactive)
  (zettel--set-scope 'trash "Trash"))

(defun zettel-cycle-theme ()
  "Cycle workspace theme across `auto', `dark', and `light' (`T')."
  (interactive)
  (zettel--end-input)
  (zettel--cycle-theme (zettel--current)))

(defun zettel-search ()
  "Return to the Card Wall and focus the instant search input (`/' )."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-batch
     (etaf-set-value (plist-get m :overlay) nil)
     (etaf-set-value (plist-get m :view) 'wall))
    (zettel--focus-field 'zettel-search)))

(defun zettel-quit ()
  "Dismiss the active Zettel layer or close the workspace (`q')."
  (interactive)
  (let ((m (zettel--current)))
    (unless (zettel--dismiss-layer m)
      (if (plist-get m :panel-p)
          (when (fboundp 'etaf-posframe-app-quit)
            (funcall 'etaf-posframe-app-quit 'zettel))
        (zettel-close)))))

(provide 'zettel-app)
;;; zettel-app.el ends here
