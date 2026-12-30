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
(require 'zettel-model-ops)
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
     ((etaf-value (plist-get model :marked-ids))
      (zettel-model-clear-marks model)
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

(defun zettel--focused-sidebar-entity ()
  "Return `(group . PATH)' or `(tag . #TAG)' when Ebox focus is on sidebar."
  (when-let* ((rt (zettel--runtime))
              ((etaf-runtime-mounted-p rt))
              (ref (etaf-focused-host-ref rt)))
    (let ((name (symbol-name ref)))
      (cond
       ((string-prefix-p "zettel-nav-grp-" name)
        (cons 'group (substring name (length "zettel-nav-grp-"))))
       ((string-prefix-p "zettel-nav-tag-" name)
        (cons 'tag (substring name (length "zettel-nav-tag-"))))
       (t nil)))))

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
  "Prompt for an existing or new folder group (or root) and move target cards."
  (let ((ids (zettel-model-target-ids model card-id)))
    (unless ids
      (user-error "No note selected"))
    (let* ((root-choice "/ (Ungrouped - root directory)")
           (summary (zettel-model-tag-tree model))
           (known (mapcar (lambda (r) (plist-get r :group))
                          (plist-get summary :groups)))
           (choices (cons root-choice known))
           (first-card (zettel-model-find model (car ids)))
           (cur-grp (and (= (length ids) 1) (plist-get first-card :group)))
           (subject (if (= (length ids) 1)
                        (format "\"%s\""
                                (zettel-views-clip
                                 (plist-get first-card :display-title) 28))
                      (format "%d selected notes" (length ids))))
           (prompt (format "Move %s to group%s: "
                           subject
                           (if cur-grp (format " (current: %s/)" cur-grp) "")))
           (pick (string-trim
                  (completing-read prompt choices nil nil nil nil
                                   (or cur-grp root-choice))))
           (target (if (or (string-empty-p pick)
                           (equal pick "/")
                           (equal pick root-choice))
                       nil
                     (string-trim-right pick "/+"))))
      (zettel-model-move-group model ids target))))

(defun zettel--resolve-group-arg (model &optional explicit-group prompt)
  "Resolve EXPLICIT-GROUP, focused sidebar group, active filter, or PROMPT."
  (or (and (stringp explicit-group)
           (zettel-normalize-group explicit-group))
      (let ((sb (zettel--focused-sidebar-entity)))
        (and (eq (car-safe sb) 'group) (cdr sb)))
      (zettel-group-scope-path (etaf-value (plist-get model :filter)))
      (let ((known (mapcar (lambda (r) (plist-get r :group))
                           (plist-get (zettel-model-tag-tree model) :groups))))
        (unless known
          (user-error "No folder groups exist yet"))
        (completing-read (or prompt "Folder group: ") known nil t))))

(defun zettel--prompt-rename-group (model &optional old-group)
  "Prompt for new folder name and rename OLD-GROUP in MODEL."
  (let* ((src (zettel--resolve-group-arg model old-group "Rename group: "))
         (dst (string-trim
               (read-string (format "Rename group %s/ to: " src) src))))
    (when (and (not (string-empty-p dst)) (not (equal dst src)))
      (let ((res (zettel-model-rename-group model src dst)))
        (zettel--sync-wall-focus model)
        res))))

(defun zettel--prompt-toggle-group-hidden (model &optional group)
  "Toggle whether folder GROUP is excluded from `All Notes' in MODEL."
  (let* ((target (zettel--resolve-group-arg
                  model group "Toggle visibility in All Notes for group: "))
         (res (zettel-model-toggle-group-hidden model target)))
    (zettel--sync-wall-focus model)
    res))

(defun zettel--prompt-delete-group (model &optional group)
  "Prompt to ungroup or trash non-empty folder GROUP, then delete its folder."
  (let* ((target (zettel--resolve-group-arg model group "Delete group: "))
         (cnt (cl-count-if
               (lambda (c)
                 (let ((g (plist-get c :group)))
                   (and (stringp g)
                        (or (equal g target)
                            (string-prefix-p (concat target "/") g)))))
               (etaf-value (plist-get model :cards)))))
    (if (= cnt 0)
        (progn
          (zettel-model-delete-group model target 'ungroup)
          (zettel--sync-wall-focus model))
      (let* ((opt-keep (format "Keep %d notes (move to root Ungrouped)" cnt))
             (opt-trash (format "Move %d notes to Trash and delete group" cnt))
             (pick (completing-read
                    (format "Delete group %s/ (%d notes): " target cnt)
                    (list opt-keep opt-trash) nil t nil nil opt-keep))
             (mode (if (equal pick opt-trash) 'trash 'ungroup)))
        (zettel-model-delete-group model target mode)
        (zettel--sync-wall-focus model)))))

(defun zettel--resolve-tag-arg (model &optional explicit-tag prompt)
  "Resolve EXPLICIT-TAG, focused sidebar `#tag', active filter, or PROMPT."
  (or (and (stringp explicit-tag) (zettel-normalize-tag explicit-tag))
      (let ((sb (zettel--focused-sidebar-entity)))
        (and (eq (car-safe sb) 'tag) (cdr sb)))
      (let ((sc (etaf-value (plist-get model :filter))))
        (and (stringp sc) (string-prefix-p "#" sc) sc))
      (let ((known (mapcar (lambda (r) (plist-get r :tag))
                           (plist-get (zettel-model-tag-tree model) :tags))))
        (unless known
          (user-error "No #tags exist yet"))
        (completing-read (or prompt "Select #tag: ") known nil t))))

(defun zettel--prompt-tag-card (model &optional card-id)
  "Edit `#tags' on single CARD-ID or batch add/remove `#tags' on marked cards."
  (let ((ids (zettel-model-target-ids model card-id)))
    (unless ids
      (user-error "No note selected"))
    (if (= (length ids) 1)
        (let* ((card (zettel-model-find model (car ids)))
               (cur-tags (plist-get card :tags))
               (init (string-join cur-tags " "))
               (minibuffer-local-completion-map
                minibuffer-local-completion-map)
               (raw (minibuffer-with-setup-hook
                        (lambda ()
                          (add-hook 'completion-at-point-functions
                                    (zettel--make-capf model) nil t))
                      (read-from-minibuffer
                       (format "#tags for \"%s\" (M-TAB completes): "
                               (zettel-views-clip
                                (plist-get card :display-title) 24))
                       (if (string-empty-p init) "" (concat init " ")))))
               (wanted (mapcar #'zettel-normalize-tag
                               (split-string raw "[, \t\n]+" t)))
               (to-add (seq-difference wanted cur-tags #'equal))
               (to-rm (seq-difference cur-tags wanted #'equal)))
          (zettel-model-modify-tags model ids to-add to-rm))
      (let* ((raw (minibuffer-with-setup-hook
                      (lambda ()
                        (add-hook 'completion-at-point-functions
                                  (zettel--make-capf model) nil t))
                    (read-from-minibuffer
                     (format "Batch #tags for %d notes (#add or -#remove): "
                             (length ids)))))
             (tokens (split-string raw "[, \t\n]+" t))
             (to-add nil)
             (to-rm nil))
        (dolist (tok tokens)
          (if (string-prefix-p "-" tok)
              (push (zettel-normalize-tag (substring tok 1)) to-rm)
            (push (zettel-normalize-tag (string-remove-prefix "+" tok))
                  to-add)))
        (zettel-model-modify-tags
         model ids (nreverse to-add) (nreverse to-rm))))))

(defun zettel--prompt-rename-tag (model &optional old-tag)
  "Prompt for new `#tag' name and rename OLD-TAG globally across MODEL."
  (let* ((src (zettel--resolve-tag-arg model old-tag "Rename #tag: "))
         (dst (string-trim
               (read-string (format "Rename %s across all notes to: " src)
                            src))))
    (when (and (not (string-empty-p dst)) (not (equal dst src)))
      (zettel-model-rename-tag model src dst))))

(defun zettel--prompt-delete-tag (model &optional tag)
  "Confirm and remove `#tag' TAG globally across notes in MODEL."
  (let* ((target (zettel--resolve-tag-arg model tag "Remove #tag: "))
         (row (seq-find (lambda (r) (equal (plist-get r :tag) target))
                        (plist-get (zettel-model-tag-tree model) :tags)))
         (cnt (or (plist-get row :count) 0)))
    (when (y-or-n-p
           (format "Remove %s from %d notes (notes themselves are kept)? "
                   target cnt))
      (zettel-model-delete-tag model target))))

(defun zettel--prompt-toggle-checkbox (model &optional card-id)
  "Toggle single checkbox directly, or prompt when CARD-ID holds 2+ items."
  (let* ((cid (or card-id (zettel-model-focused-id model)))
         (items (and cid (zettel-list-checkboxes (zettel-model-body model cid)))))
    (cond
     ((null cid) (user-error "No note selected"))
     ((null items) (user-error "Selected note has no `- [ ]' task items"))
     ((= (length items) 1)
      (zettel-model-toggle-checkbox model cid 0))
     (t
      (let* ((cands (mapcar (lambda (it)
                              (cons (format "%s %d. %s"
                                            (if (nth 1 it) "☑" "☐")
                                            (1+ (nth 0 it))
                                            (nth 2 it))
                                    (nth 0 it)))
                            items))
             (def (car (or (seq-find (lambda (c) (string-prefix-p "☐" (car c)))
                                     cands)
                           cands)))
             (pick (completing-read "Toggle task item: "
                                    (mapcar #'car cands) nil t nil nil def)))
        (zettel-model-toggle-checkbox
         model cid (cdr (assoc pick cands))))))))

(defun zettel--prompt-merge-cards (model)
  "Merge marked cards (when >= 2) or prompt for a partner card to merge."
  (let ((marked (seq-filter (lambda (id) (zettel-model-find model id))
                            (etaf-value (plist-get model :marked-ids)))))
    (if (>= (length marked) 2)
        (zettel-model-merge model marked)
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
        (unless choices (user-error "No other notes available to merge"))
        (let* ((pick (completing-read "Merge current note with: "
                                      (mapcar #'car choices) nil t))
               (other-id (cdr (assoc pick choices))))
          (when other-id
            (zettel-model-merge model (list cid other-id))))))))

(defun zettel--open-compiled-buffer (model)
  "Compile marked or visible cards into `*Zettel Manuscript*' buffer."
  (let ((md (zettel-model-compile-markdown model))
        (buf (get-buffer-create "*Zettel Manuscript*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (if (fboundp 'markdown-mode) (funcall 'markdown-mode) (text-mode))
        (insert md)
        (goto-char (point-min))))
    (etaf-set-value (plist-get model :status-msg)
                    "Compiled notes into *Zettel Manuscript*")
    (pop-to-buffer buf)))

(defun zettel--prompt-empty-trash (model)
  "Confirm and empty all archived notes in MODEL's Trash."
  (let ((cnt (plist-get (zettel-model-tag-tree model) :trash)))
    (if (= (or cnt 0) 0)
        (etaf-set-value (plist-get model :status-msg) "Trash is already empty")
      (when (yes-or-no-p
             (format "Permanently delete %d archived notes in Trash? " cnt))
        (zettel-model-empty-trash model)
        (zettel--sync-wall-focus model)))))

(provide 'zettel-actions)
;;; zettel-actions.el ends here
