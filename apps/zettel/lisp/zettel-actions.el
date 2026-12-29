;;; zettel-actions.el --- Runtime helpers, CAPF, source sync, and action builders -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Buffer/window lifecycle helpers (zero silent error swallowers), `#tag' and
;; `[[card]]' CAPF completion, native `.md' buffer editing with live
;; `after-save-hook' sync, and decomposed UI action builders for `zettel'.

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
(require 'zettel-views-cards)
(require 'zettel-views-peek)
(require 'zettel-views)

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

(defun zettel--find-live-model (&optional model)
  "Return MODEL or active `*Zettel*' buffer model, or nil when closed."
  (or model
      (and (listp zettel--buffer-model)
           (plist-get zettel--buffer-model :store)
           zettel--buffer-model)
      (let ((state (etaf-app-state)))
        (and (listp state) (plist-get state :store) state))
      (when-let* ((buf (get-buffer zettel-buffer-name))
                  ((buffer-live-p buf)))
        (with-current-buffer buf
          (or (and (listp zettel--buffer-model)
                   (plist-get zettel--buffer-model :store)
                   zettel--buffer-model)
              (let ((state (etaf-app-state)))
                (and (listp state) (plist-get state :store) state)))))))

(defun zettel--current (&optional model)
  "Return MODEL or active `*Zettel*' buffer model; signal `user-error' if none."
  (or (zettel--find-live-model model)
      (user-error "Zettel is not open; run M-x zettel first")))

(defun zettel--runtime (&optional buffer)
  "Return mounted ETAF runtime for BUFFER (default current or `*Zettel*')."
  (let ((buf (or buffer
                 (and (etaf-runtime-for-buffer (current-buffer))
                      (current-buffer))
                 (get-buffer zettel-buffer-name))))
    (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf))))

(defun zettel--prepare-buffer (buffer)
  "Quiet interfering text minor modes and hide cursor on BUFFER."
  (with-current-buffer buffer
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
           (mounted-p (and rt (etaf-runtime-mounted-p rt)))
           (metrics (when mounted-p (etaf-display-metrics rt)))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (/ (window-body-width window t)
                             (max 1 (window-body-width window))))))
           (lh (max 1 (or (plist-get metrics :line-height)
                          (/ (window-body-height window t)
                             (max 1 (window-body-height window))))))
           (vp (when mounted-p (etaf-runtime-window-viewport rt)))
           (w-px (or (car-safe vp) (window-body-width window t)))
           (h-px (window-body-height window t))
           (cols (max 40 (/ w-px cw)))
           (rows (max 12 (min (window-body-height window) (floor h-px lh)))))
      (etaf-batch
       (etaf-set-value (plist-get model :width) cols)
       (etaf-set-value (plist-get model :width-px) w-px)
       (etaf-set-value (plist-get model :height) rows)))))

(defun zettel--capf-link-cands (model)
  "Return completion candidates for `[[wiki-link]]' targets in MODEL."
  (let ((cards (seq-remove (lambda (c) (plist-get c :archived))
                           (etaf-value (plist-get model :cards)))))
    (seq-uniq
     (mapcar (lambda (c)
               (let ((t1 (plist-get c :title)))
                 (concat (if (and t1 (not (string-empty-p t1)))
                             t1
                           (plist-get c :id))
                         "]]")))
             cards))))

(defun zettel--make-capf (model)
  "Return a CAPF function completing `#tags' and `[[cards]]' from MODEL."
  (lambda ()
    (let ((pt (point))
          (bol (line-beginning-position)))
      (cond
       ((save-excursion
          (re-search-backward "\\[\\[\\([^]\n|]*\\)\\=" bol t))
        (list (match-beginning 1) pt
              (zettel--capf-link-cands model) :exclusive 'no))
       ((save-excursion
          (re-search-backward "\\(?:^\\|[ \t(（「[]\\)\\(#[^# \t\n]*\\)\\=" bol t))
        (let* ((beg (match-beginning 1))
               (summary (zettel-model-tag-tree model))
               (cands (mapcar (lambda (row) (plist-get row :tag))
                              (plist-get summary :tags))))
          (list beg pt cands :exclusive 'no)))))))

(defun zettel--end-input ()
  "Blur any active `etaf-text-input' session without triggering `:on-submit'."
  (when-let* ((rt (zettel--runtime)))
    (when (and (etaf-runtime-mounted-p rt)
               (fboundp 'etaf-text-input-active-p)
               (etaf-text-input-active-p rt))
      (etaf-text-input-end 'blur))))

(defun zettel--focus-field (ref-sym)
  "Flush mounted runtime synchronously and begin editing on REF-SYM."
  (when-let* ((rt (zettel--runtime)))
    (when (etaf-runtime-mounted-p rt)
      (etaf-runtime-flush rt)
      (unless (etaf-text-input-begin rt ref-sym)
        (run-at-time
         0 nil
         (lambda ()
           (when (etaf-runtime-mounted-p rt)
             (etaf-runtime-flush rt)
             (etaf-text-input-begin rt ref-sym))))))))

(defun zettel--focus-ref-async (ref-sym)
  "Flush mounted runtime synchronously and focus REF-SYM when live."
  (when-let* ((rt (zettel--runtime)))
    (when (etaf-runtime-mounted-p rt)
      (etaf-runtime-flush rt)
      (if (etaf-host-ref-live-p rt ref-sym)
          (etaf-focus rt ref-sym)
        (run-at-time
         0 nil
         (lambda ()
           (when (etaf-runtime-mounted-p rt)
             (etaf-runtime-flush rt)
             (when (etaf-host-ref-live-p rt ref-sym)
               (etaf-focus rt ref-sym)))))))))

(defun zettel--try-focus-wall-ref (rt target-ref)
  "Focus TARGET-REF in RT if eligible; return non-nil when focused."
  (when (and (etaf-runtime-mounted-p rt)
             (etaf-host-ref-live-p rt target-ref))
    (condition-case nil
        (progn (etaf-focus rt target-ref) t)
      (etaf-event-error nil))))

(defun zettel--sync-wall-focus (model)
  "Synchronize Ebox scroll and focus with MODEL's `:selected-id' on the Wall."
  (when (and (eq (etaf-value (plist-get model :view)) 'wall)
             (null (etaf-value (plist-get model :overlay))))
    (when-let* ((sel-id (etaf-value (plist-get model :selected-id)))
                (rt (zettel--runtime)))
      (when (etaf-runtime-mounted-p rt)
        (let ((card-ref (intern (concat "zettel-wall-" sel-id))))
          (etaf-runtime-flush rt)
          (when (etaf-host-ref-live-p rt card-ref)
            (etaf-scroll-into-view rt card-ref)
            (etaf-runtime-flush rt))
          (unless (or (zettel--try-focus-wall-ref rt card-ref)
                      (zettel--try-focus-wall-ref rt 'zettel-wall-vlist))
            (run-at-time
             0 nil
             (lambda ()
               (when (and (etaf-runtime-mounted-p rt)
                          (eq (etaf-value (plist-get model :view)) 'wall)
                          (null (etaf-value (plist-get model :overlay))))
                 (etaf-runtime-flush rt)
                 (or (zettel--try-focus-wall-ref rt card-ref)
                     (zettel--try-focus-wall-ref rt 'zettel-wall-vlist)))))))))))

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
      (when-let* ((model (zettel--find-live-model)))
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
         (next (pcase cur ('auto 'dark) ('dark 'light) (_ 'auto))))
    (etaf-batch
     (etaf-set-value (plist-get model :theme-mode) next)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Theme: %s" next)))))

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
      (etaf-batch
       (etaf-set-value (plist-get model :detail-ctx) nil)
       (etaf-set-value (plist-get model :view) 'wall))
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
    (let ((name (symbol-name ref)))
      (or (string-prefix-p "zettel-nav-" name)
          (string-prefix-p "zettel-twisty-" name)
          (memq ref '(zettel-btn-hide-sidebar
                      zettel-btn-new-group
                      zettel-btn-empty-group))))))

(defun zettel--handle-direction (model direction)
  "Root `:on-direction' handler routing arrows and `C-n/p/f/b' smoothly."
  (cond
   ((or (etaf-value (plist-get model :overlay))
        (eq (etaf-value (plist-get model :view)) 'detail)
        (eq (etaf-value (plist-get model :view)) 'new))
    'release)
   ((zettel--focused-in-sidebar-p)
    (if (eq direction 'right)
        (progn (zettel--sync-wall-focus model) 'handled)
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

(defun zettel--toggle-ref-member (ref item)
  "Toggle string ITEM inside list-valued reactive REF."
  (when (and ref (stringp item))
    (let ((cur (etaf-value ref)))
      (etaf-set-value ref
                      (if (member item cur)
                          (remove item cur)
                        (cons item cur))))))

(defun zettel--prompt-create-group (model)
  "Prompt for a folder group path, create it on disk, and focus its scope."
  (let* ((raw (string-trim
               (read-string "New group folder (e.g. work or emacs/etaf): "))))
    (unless (string-empty-p raw)
      (let ((norm (zettel-model-create-group model raw t)))
        (zettel--sync-wall-focus model)
        norm))))

(defun zettel--prompt-move-group (model &optional card-id)
  "Prompt for an existing or new folder group (or root) and move CARD-ID."
  (let* ((cid (or card-id (zettel-model-focused-id model)))
         (card (and cid (zettel-model-find model cid))))
    (unless card
      (user-error "No note selected"))
    (let* ((root-choice "/ (Ungrouped — root directory)")
           (summary (zettel-model-tag-tree model))
           (known (mapcar (lambda (r) (plist-get r :group))
                          (plist-get summary :groups)))
           (choices (cons root-choice known))
           (cur-grp (plist-get card :group))
           (prompt (format "Move \"%s\" to group%s: "
                           (zettel-views-clip (plist-get card :display-title) 28)
                           (if cur-grp (format " (current: %s/)" cur-grp) "")))
           (pick (string-trim
                  (completing-read prompt choices nil nil nil nil
                                   (or cur-grp root-choice))))
           (target (if (or (string-empty-p pick)
                           (equal pick "/")
                           (equal pick root-choice))
                       nil
                     (string-trim-right pick "/+"))))
      (zettel-model-move-group model cid target))))

;;; ---------------------------------------------------------------------------
;;; Decomposed UI Callback Builders
;;; ---------------------------------------------------------------------------

(defun zettel--append-missing-draft-tag (text draft-tag)
  "Append DRAFT-TAG to TEXT when neither exact nor child `#tag' is present."
  (if (not (and (stringp draft-tag) (string-prefix-p "#" draft-tag)))
      text
    (let* ((existing (zettel-extract-tags text))
           (pfx (concat draft-tag "/"))
           (covered (seq-some (lambda (tg)
                                (or (equal tg draft-tag)
                                    (string-prefix-p pfx tg)))
                              existing)))
      (if covered text (concat text "\n\n" draft-tag)))))

(defun zettel--submit-new-note (model &optional txt)
  "Commit borderless `New Note' draft TXT into MODEL and sync live workspace."
  (zettel--end-input)
  (let* ((raw (or txt (etaf-value (plist-get model :draft))))
         (trimmed (string-trim (or raw ""))))
    (if (string-empty-p trimmed)
        (etaf-set-value (plist-get model :status-msg)
                        "Write note text first (or press Esc to cancel)")
      (let* ((src (etaf-value (plist-get model :draft-source)))
             (dgrp (etaf-value (plist-get model :draft-group)))
             (dtag (etaf-value (plist-get model :draft-tag)))
             (final-text (zettel--append-missing-draft-tag trimmed dtag)))
        (zettel-model-add model final-text :source src :group dgrp)
        (etaf-set-value (plist-get model :draft-source) nil)
        (when-let* (((plist-get model :panel-p))
                    (live-model (zettel--find-live-model)))
          (unless (eq live-model model)
            (zettel-model-refresh live-model)))
        (if (plist-get model :panel-p)
            (when (fboundp 'etaf-posframe-app-quit)
              (funcall 'etaf-posframe-app-quit 'zettel))
          (zettel--sync-wall-focus model))))))

(defun zettel--build-nav-actions (model)
  "Build workspace navigation, filter, search, and chrome callbacks for MODEL."
  (list
   :on-direction (lambda (dir) (zettel--handle-direction model dir))
   :on-dismiss (lambda () (zettel--dismiss-layer model))
   :on-theme (lambda () (zettel--end-input) (zettel--cycle-theme model))
   :on-cycle-placement (lambda () (zettel--end-input) (zettel--cycle-placement model))
   :on-cycle-group-by
   (lambda ()
     (zettel--end-input)
     (zettel-model-cycle-group-by model)
     (zettel--sync-wall-focus model))
   :on-toggle-section
   (lambda (skey)
     (zettel--end-input)
     (zettel-model-toggle-section model skey))
   :on-toggle-group-node
   (lambda (gkey)
     (zettel--end-input)
     (zettel--toggle-ref-member (plist-get model :collapsed-groups) gkey))
   :on-toggle-tag-node
   (lambda (tkey)
     (zettel--end-input)
     (zettel--toggle-ref-member (plist-get model :collapsed-tags) tkey))
   :on-create-group
   (lambda ()
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-create-group model))))
   :on-help
   (lambda ()
     (zettel--end-input)
     (when-let* ((rt (zettel--runtime))
                 ((etaf-runtime-mounted-p rt)))
       (etaf-help rt)))
   :on-toggle-sidebar
   (lambda ()
     (zettel--end-input)
     (if (< (etaf-value (plist-get model :width)) 96)
         (etaf-set-value (plist-get model :overlay)
                         (if (eq (etaf-value (plist-get model :overlay)) 'tags)
                             nil 'tags))
       (etaf-set-value (plist-get model :sidebar-open)
                       (not (etaf-value (plist-get model :sidebar-open))))
       (zettel--sync-wall-focus model)))
   :on-go-wall
   (lambda ()
     (zettel--end-input)
     (etaf-batch
      (etaf-set-value (plist-get model :editing-id) nil)
      (etaf-set-value (plist-get model :overlay) nil)
      (etaf-set-value (plist-get model :detail-ctx) nil)
      (etaf-set-value (plist-get model :view) 'wall))
     (zettel--sync-wall-focus model))
   :on-open-tags
   (lambda ()
     (zettel--end-input)
     (let ((closing (eq (etaf-value (plist-get model :overlay)) 'tags)))
       (etaf-set-value (plist-get model :overlay) (if closing nil 'tags))
       (when closing (zettel--sync-wall-focus model))))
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
      (etaf-set-value (plist-get model :detail-ctx) nil)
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
      (etaf-set-value (plist-get model :detail-ctx) nil)
      (etaf-set-value (plist-get model :view) 'wall)
      (zettel-model-ensure-selection model))
     (zettel--sync-wall-focus model))))

(defun zettel--build-card-actions (model)
  "Build card open, composer, edit, link, pin, and archive callbacks for MODEL."
  (list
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
   (lambda (cid) (zettel--end-input) (zettel-model-restore model cid))
   :on-step-back
   (lambda (&optional target-id)
     (zettel--end-input)
     (if (zettel-model-step-back model target-id)
         (zettel--focus-ref-async 'zettel-btn-edit)
       (zettel--sync-wall-focus model)))
   :on-open-new
   (lambda ()
     (zettel--end-input)
     (zettel-model-begin-new model)
     (zettel--focus-field 'zettel-new-input))
   :on-open-new-in
   (lambda (grp tg)
     (zettel--end-input)
     (zettel-model-begin-new model nil grp tg)
     (zettel--focus-field 'zettel-new-input))
   :on-move-group
   (lambda (&optional cid)
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-move-group model cid))))
   :on-submit-new (lambda (&optional txt) (zettel--submit-new-note model txt))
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
     (zettel-model-update-body
      model cid (or txt (etaf-value (plist-get model :editing-draft))))
     (zettel--focus-ref-async 'zettel-btn-edit))
   :on-cancel-edit
   (lambda (&optional _txt)
     (zettel--end-input)
     (etaf-batch
      (etaf-set-value (plist-get model :editing-id) nil)
      (etaf-set-value (plist-get model :editing-draft) ""))
     (zettel--focus-ref-async 'zettel-btn-edit))
   :on-edit-file (lambda (cid) (zettel--end-input) (zettel--open-native-buffer model cid))
   :on-insert-link (lambda () (zettel--end-input) (zettel--insert-link-for model))
   :on-link-two (lambda (from-id to-id) (zettel--end-input) (zettel-model-link-two model from-id to-id))
   :on-toggle-pin (lambda (cid) (zettel--end-input) (zettel-model-toggle-pin model cid))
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
   :on-jump-source (lambda (src) (zettel--end-input) (zettel--jump-to-source src))))

(defun zettel--build-actions (model)
  "Build UI callback plist binding MODEL mutations to views."
  (append (list :capf (zettel--make-capf model))
          (zettel--build-nav-actions model)
          (zettel--build-card-actions model)))

(provide 'zettel-actions)
;;; zettel-actions.el ends here
