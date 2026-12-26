;;; tabella-model.el --- Headless reactive model and state machines for Tabella -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure reactive application model with zero Emacs buffer dependencies so the
;; full workspace lifecycle, Table/Board selection state machines, Peek modes,
;; filtering, sorting, calculations, materialization, and undo are headless
;; testable.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc)
(require 'tabella-theme)
(require 'tabella-frontmatter)
(require 'tabella-schema)
(require 'tabella-query)
(require 'tabella-store)

(defcustom tabella-default-workspace (expand-file-name "~/Tabella")
  "Default directory path for the Tabella workspace."
  :type 'directory
  :group 'tabella)

(defcustom tabella-sidebar-width 25
  "Default width in columns of the collapsible left sidebar on wide frames."
  :type 'integer
  :group 'tabella)

(defcustom tabella-peek-style 'side-peek
  "Default opening style for database records.
One of `side-peek', `center-peek', or `full-page'."
  :type '(choice (const :tag "Side Peek" side-peek) (const :tag "Center Peek" center-peek) (const :tag "Full Page" full-page))
  :group 'tabella)

(defcustom tabella-peek-width-ratio 0.44
  "Fraction of the main canvas allocated to Side Peek when open on wide frames."
  :type 'number
  :group 'tabella)

(defcustom tabella-split-preview-side 'left
  "Side where the Markdown source window opens for live split editing."
  :type '(choice (const left) (const right))
  :group 'tabella)

(defcustom tabella-confirm-archive nil
  "When non-nil, prompt before archiving pages or records."
  :type 'boolean
  :group 'tabella)

(defcustom tabella-seed-demo-on-empty t
  "When non-nil, seed a starter workspace when opening an empty directory."
  :type 'boolean
  :group 'tabella)

;;; ---------------------------------------------------------------------------
;;; Helpers
;;; ---------------------------------------------------------------------------

(defun tabella-model--peek-string (sym)
  "Convert peek style symbol SYM to persisted JSON string."
  (pcase sym ('center-peek "center_peek") ('full-page "full_page") (_ "side_peek")))

(defun tabella-model--peek-symbol (str)
  "Convert persisted JSON peek style STR to symbol."
  (pcase str ("center_peek" 'center-peek) ("full_page" 'full-page) (_ 'side-peek)))

(defun tabella-model--find-page (snap id)
  "Find page plist with ID inside snapshot SNAP."
  (seq-find (lambda (pg) (equal (plist-get pg :id) id)) (plist-get snap :pages)))

(defun tabella-model--find-base (snap id)
  "Find base alist with ID inside snapshot SNAP."
  (seq-find (lambda (b) (equal (alist-get 'id b) id)) (plist-get snap :bases)))

(defun tabella-model--find-record (snap id)
  "Find record plist with ID inside snapshot SNAP."
  (seq-find (lambda (r) (equal (plist-get r :id) id)) (plist-get snap :records)))

(defun tabella-model--active-view (base &optional view-id)
  "Resolve active view alist in BASE for optional VIEW-ID."
  (let* ((views (alist-get 'views base))
         (vid (or view-id (alist-get 'active_view_id base))))
    (or (seq-find (lambda (v) (equal (alist-get 'id v) vid)) views) (car views))))

(defun tabella-model--load-page-content (store snap page-id)
  "Preload Markdown body and parsed AST for PAGE-ID outside render."
  (when-let* ((pg (tabella-model--find-page snap page-id))
              (rel (plist-get pg :relpath))
              (body (tabella-store-read-page-body store rel)))
    (list :page pg :body body :doc (etaf-doc-markdown-parse (or body "")))))

(defun tabella-model--load-record-content (store snap record-id)
  "Preload record plist, optional materialized page, body, and parsed AST."
  (when-let* ((rec (tabella-model--find-record snap record-id)))
    (let* ((pid (plist-get rec :page-id))
           (pg (and pid (tabella-model--find-page snap pid)))
           (body (if pg (tabella-store-read-page-body store (plist-get pg :relpath)) "")))
      (list :record rec :page pg :body body :doc (etaf-doc-markdown-parse (or body ""))))))

;;; ---------------------------------------------------------------------------
;;; Responsive Layout Metrics
;;; ---------------------------------------------------------------------------

(defun tabella-model-layout (cols rows sidebar-cols sidebar-open peek-open peek-kind)
  "Compute responsive layout metrics plist from viewport COLS and ROWS."
  (let* ((tier (cond ((>= cols 126) 'wide)
                     ((>= cols 88) 'medium)
                     (t 'narrow)))
         (short-p (<= rows 25))
         (show-sidebar (and (eq tier 'wide) sidebar-open))
         (sb-cols (if show-sidebar (max 20 (min 34 sidebar-cols)) 0))
         (avail (max 40 (- cols sb-cols (if show-sidebar 1 0))))
         (side-peek-p (and peek-open (eq peek-kind 'side-peek)))
         (peek-full-p (and peek-open (eq tier 'narrow)))
         (peek-cols (cond ((not side-peek-p) 0)
                          (peek-full-p avail)
                          (t (max 34 (min (- avail 36)
                                          (round (* avail tabella-peek-width-ratio)))))))
         (main-cols (cond (peek-full-p 0)
                          (side-peek-p (max 34 (- avail peek-cols 1)))
                          (t avail))))
    (list :tier tier :cols cols :rows rows :short short-p
          :show-sidebar show-sidebar :sidebar-cols sb-cols
          :show-main (> main-cols 0) :main-cols main-cols
          :show-side-peek (and side-peek-p (> peek-cols 0))
          :peek-cols peek-cols
          :show-center-peek (and peek-open (eq peek-kind 'center-peek)
                                 (not peek-full-p)))))

;;; ---------------------------------------------------------------------------
;;; Pure Reactive Base Projection (Zero SQLite in `:render')
;;; ---------------------------------------------------------------------------

(defun tabella-model--compute-base-projection (snap bid vid search)
  "Project Base BID and view VID purely from in-memory snapshot SNAP."
  (let* ((base (and bid (tabella-model--find-base snap bid)))
         (view (and base (tabella-model--active-view base vid)))
         (trimmed (string-trim (or search ""))))
    (when (and base view)
      (let* ((raw-recs (seq-filter
                        (lambda (r)
                          (and (equal (plist-get r :base-id) bid)
                               (not (plist-get r :archived))))
                        (plist-get snap :records)))
             (filtered (tabella-query-filter-records
                        raw-recs base (alist-get 'filters view) trimmed))
             (sorted (tabella-query-sort-records
                      filtered base (alist-get 'sorts view)))
             (vtype (or (alist-get 'type view) "table"))
             (vis-fields (tabella-schema-visible-fields
                          base view
                          (if (equal vtype "board") "hide_when_empty" "always_shown")))
             (calcs-spec (alist-get 'calculations view))
             (calcs (mapcar
                     (lambda (pair)
                       (let* ((prop (car pair))
                              (key (alist-get 'key prop))
                              (ct (alist-get (intern key) calcs-spec)))
                         (cons key (tabella-query-calculate sorted prop ct))))
                     vis-fields))
             (groups (when (equal vtype "board")
                       (tabella-query-group-records
                        sorted base
                        (or (alist-get 'group_by view) "status")
                        (alist-get 'board_settings view)))))
        (list :base base :view view :view-type vtype
              :fields vis-fields :records sorted
              :total-count (length raw-recs)
              :calculations calcs :groups groups)))))

(defun tabella-model-base-projection (model &optional base-id view-id)
  "Return filtered, sorted, grouped, and calculated projection for Base.
With no explicit BASE-ID or VIEW-ID override, reads the memoized
`etaf-computed' `:base-projection' with zero recomputation on cursor moves."
  (if (and (null base-id) (null view-id) (plist-get model :base-projection))
      (etaf-value (plist-get model :base-projection))
    (let* ((snap (etaf-value (plist-get model :snapshot)))
           (target (etaf-value (plist-get model :target)))
           (bid (or base-id (and (eq (plist-get target :kind) 'base)
                                 (plist-get target :id))))
           (vid (or view-id (plist-get target :view-id)))
           (search (etaf-value (plist-get model :search))))
      (tabella-model--compute-base-projection snap bid vid search))))

;;; ---------------------------------------------------------------------------
;;; Model Creation & Refresh
;;; ---------------------------------------------------------------------------

(defun tabella-model-create (&optional directory seed-demo)
  "Create and initialize a headless Tabella model over DIRECTORY."
  (let* ((dir (or directory tabella-default-workspace))
         (seed (if (null seed-demo) tabella-seed-demo-on-empty seed-demo))
         (store (tabella-store-open dir seed))
         (snap (tabella-store-snapshot store))
         (ws (plist-get snap :workspace))
         (first-base (car (plist-get snap :bases)))
         (home-id (or (alist-get 'home_page_id ws)
                      (plist-get (car (plist-get snap :pages)) :id)))
         (init-target (cond
                       (first-base
                        (list :kind 'base
                              :id (alist-get 'id first-base)
                              :view-id (alist-get 'active_view_id first-base)))
                       (home-id (list :kind 'page :id home-id))
                       (t (list :kind 'empty :id nil))))
         (init-page-data (when (eq (plist-get init-target :kind) 'page)
                           (tabella-model--load-page-content
                            store snap (plist-get init-target :id))))
         (snap-ref (etaf-ref snap))
         (target-ref (etaf-ref init-target))
         (search-ref (etaf-ref ""))
         (base-proj-ref
          (etaf-computed
           (lambda ()
             (let ((tgt (etaf-value target-ref)))
               (when (eq (plist-get tgt :kind) 'base)
                 (tabella-model--compute-base-projection
                  (etaf-value snap-ref) (plist-get tgt :id)
                  (plist-get tgt :view-id) (etaf-value search-ref)))))
           :name 'tabella-base-projection)))
    (list :store store :snapshot snap-ref :base-projection base-proj-ref
          :theme-mode (etaf-ref 'auto) :width (etaf-ref 140)
          :width-px (etaf-ref 1120) :height (etaf-ref 42)
          :sidebar-open (etaf-ref t) :sidebar-width (etaf-ref tabella-sidebar-width)
          :sidebar-drawer (etaf-ref nil) :collapsed-pages (etaf-ref nil)
          :target target-ref :history-back (etaf-ref nil) :history-fwd (etaf-ref nil)
          :page-data (etaf-ref init-page-data) :peek (etaf-ref nil)
          :search search-ref :search-active (etaf-ref nil)
          :palette-open (etaf-ref nil) :palette-query (etaf-ref "")
          :palette-idx (etaf-ref 0) :palette-items (etaf-ref :unset)
          :block-menu-open (etaf-ref nil) :popover (etaf-ref nil)
          :table-sel (etaf-ref (list :mode 'area :row 0 :col 0 :editing nil))
          :board-sel (etaf-ref (list :mode 'card :col 0 :row 0 :show-hidden nil))
          :editing-title (etaf-ref nil) :inline-draft (etaf-ref nil)
          :reading-width (etaf-ref 78) :undo-stack (etaf-ref nil)
          :status-msg (etaf-ref nil) :revision (etaf-ref 0))))

(defun tabella-model-release (model)
  "Release underlying store held by MODEL."
  (when-let* ((store (plist-get model :store)))
    (tabella-store-close store)))

(defun tabella-model-refresh (model &optional force)
  "Re-sync disk truth into SQLite and refresh MODEL snapshot and bodies."
  (let* ((store (plist-get model :store))
         (_ (tabella-store-sync store force))
         (snap (tabella-store-snapshot store))
         (target (etaf-value (plist-get model :target)))
         (peek (etaf-value (plist-get model :peek)))
         (page-data (when (eq (plist-get target :kind) 'page)
                      (tabella-model--load-page-content
                       store snap (plist-get target :id))))
         (peek-updated
          (when peek
            (let ((rid (plist-get peek :record-id)))
              (when-let* ((rdata (tabella-model--load-record-content store snap rid)))
                (plist-put (copy-sequence peek) :data rdata))))))
    (etaf-batch
     (etaf-set-value (plist-get model :snapshot) snap)
     (etaf-set-value (plist-get model :page-data) page-data)
     (etaf-set-value (plist-get model :peek) peek-updated)
     (etaf-set-value (plist-get model :revision)
                     (1+ (etaf-value (plist-get model :revision)))))
    snap))

(defun tabella-model-push-undo (model entry)
  "Push undo ENTRY onto MODEL's bounded undo stack."
  (etaf-set-value (plist-get model :undo-stack)
                  (seq-take (cons entry (etaf-value (plist-get model :undo-stack))) 40)))

;;; ---------------------------------------------------------------------------
;;; Navigation & History
;;; ---------------------------------------------------------------------------

(defun tabella-model-navigate (model target &optional no-history)
  "Navigate MODEL to TARGET plist (`page', `base', or `trash').
When NO-HISTORY is non-nil, do not push the previous target onto history."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (prev (etaf-value (plist-get model :target)))
         (resolved
          (if (eq (plist-get target :kind) 'base)
              (let* ((base (tabella-model--find-base snap (plist-get target :id)))
                     (v (and base (tabella-model--active-view
                                   base (plist-get target :view-id)))))
                (list :kind 'base :id (plist-get target :id)
                      :view-id (and v (alist-get 'id v))))
            target))
         (pdata (when (eq (plist-get resolved :kind) 'page)
                  (tabella-model--load-page-content
                   store snap (plist-get resolved :id)))))
    (etaf-batch
     (unless (or no-history (equal prev resolved))
       (etaf-set-value (plist-get model :history-back)
                       (seq-take (cons prev (etaf-value (plist-get model :history-back))) 40))
       (etaf-set-value (plist-get model :history-fwd) nil))
     (etaf-set-value (plist-get model :target) resolved)
     (etaf-set-value (plist-get model :page-data) pdata)
     (dolist (k '(:peek :popover :sidebar-drawer :editing-title :inline-draft :search-active))
       (etaf-set-value (plist-get model k) nil))
     (etaf-set-value (plist-get model :search) "")
     (etaf-set-value (plist-get model :table-sel) (list :mode 'area :row 0 :col 0 :editing nil))
     (etaf-set-value (plist-get model :board-sel) (list :mode 'card :col 0 :row 0 :show-hidden nil)))))

(defun tabella-model-go-back (model)
  "Navigate backward in MODEL's history."
  (when-let* ((back (etaf-value (plist-get model :history-back))) (prev (car back)))
    (let ((cur (etaf-value (plist-get model :target))))
      (etaf-set-value (plist-get model :history-back) (cdr back))
      (etaf-set-value (plist-get model :history-fwd) (cons cur (etaf-value (plist-get model :history-fwd))))
      (tabella-model-navigate model prev t))))

(defun tabella-model-go-forward (model)
  "Navigate forward in MODEL's history."
  (when-let* ((fwd (etaf-value (plist-get model :history-fwd))) (nxt (car fwd)))
    (let ((cur (etaf-value (plist-get model :target))))
      (etaf-set-value (plist-get model :history-fwd) (cdr fwd))
      (etaf-set-value (plist-get model :history-back) (cons cur (etaf-value (plist-get model :history-back))))
      (tabella-model-navigate model nxt t))))

(defun tabella-model-switch-base-view (model view-id)
  "Switch active named view of current Base to VIEW-ID."
  (let ((target (etaf-value (plist-get model :target))))
    (when (eq (plist-get target :kind) 'base)
      (etaf-batch
       (etaf-set-value (plist-get model :target) (plist-put (copy-sequence target) :view-id view-id))
       (etaf-set-value (plist-get model :popover) nil)
       (etaf-set-value (plist-get model :table-sel) (list :mode 'area :row 0 :col 0 :editing nil))
       (etaf-set-value (plist-get model :board-sel) (list :mode 'card :col 0 :row 0 :show-hidden nil))))))

;;; ---------------------------------------------------------------------------
;;; Peek Three-State Drawer (Side Peek / Center Peek / Full Page)
;;; ---------------------------------------------------------------------------

(defun tabella-model-open-record (model record-id &optional style-override)
  "Open RECORD-ID in Side Peek, Center Peek, or Full Page."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (rec (tabella-model--find-record snap record-id)))
    (when rec
      (let* ((bid (plist-get rec :base-id))
             (base (tabella-model--find-base snap bid))
             (style (or style-override
                        (tabella-model--peek-symbol (alist-get 'open_pages_in base))
                        tabella-peek-style)))
        (if (eq style 'full-page)
            (progn
              (unless (plist-get rec :page-id)
                (tabella-store-materialize-record store record-id)
                (tabella-model-refresh model))
              (tabella-model-navigate model (list :kind 'page :id record-id)))
          (let ((rdata (tabella-model--load-record-content store snap record-id)))
            (etaf-batch
             (etaf-set-value (plist-get model :popover) nil)
             (etaf-set-value (plist-get model :peek)
                             (list :record-id record-id :base-id bid
                                   :style style :data rdata)))))))))

(defun tabella-model-close-peek (model)
  "Close active Side Peek or Center Peek drawer."
  (etaf-batch (etaf-set-value (plist-get model :popover) nil)
              (etaf-set-value (plist-get model :peek) nil)))

(defun tabella-model-cycle-peek-style (model)
  "Cycle active Peek between `side-peek', `center-peek', and `full-page'."
  (when-let* ((peek (etaf-value (plist-get model :peek))))
    (let ((next (pcase (plist-get peek :style)
                  ('side-peek 'center-peek) ('center-peek 'full-page) (_ 'side-peek))))
      (tabella-model-open-record model (plist-get peek :record-id) next))))

;;; ---------------------------------------------------------------------------
;;; Command Palette Workspace Search (invoked from event handlers, not render)
;;; ---------------------------------------------------------------------------

(defun tabella-model-search-workspace (model query &optional limit)
  "Search bases, pages, and records in MODEL using SQLite FTS5 for QUERY."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (trimmed (string-trim (or query "")))
         (cap (or limit 30))
         (bases (plist-get snap :bases)))
    (if (string-empty-p trimmed)
        (seq-take (tabella-query-search-workspace
                   (plist-get snap :pages) bases (plist-get snap :records) "")
                  cap)
      (let* ((hits (tabella-store-search (plist-get model :store) trimmed cap))
             (q (downcase trimmed))
             (items nil))
        (dolist (b bases)
          (unless (eq (alist-get 'archived b) t)
            (let ((title (or (alist-get 'title b) ""))
                  (desc (or (alist-get 'description b) "")))
              (when (string-match-p (regexp-quote q) (downcase (concat title " " desc)))
                (push (list :kind 'base :id (alist-get 'id b)
                            :label (format "▤ %s" title) :detail "Base · 数据表")
                      items)))))
        (dolist (pg (plist-get hits :pages))
          (unless (plist-get pg :archived)
            (push (list :kind 'page :id (plist-get pg :id)
                        :base-id (plist-get pg :base-id)
                        :label (format "◫ %s" (or (plist-get pg :title) ""))
                        :detail (or (plist-get pg :relpath) "Page"))
                  items)))
        (dolist (rec (plist-get hits :records))
          (unless (or (plist-get rec :archived) (plist-get rec :page-id))
            (push (list :kind 'record :id (plist-get rec :id)
                        :base-id (plist-get rec :base-id)
                        :label (format "· %s" (or (plist-get rec :title) ""))
                        :detail (format "Row · %s" (plist-get rec :base-id)))
                  items)))
        (let ((res (nreverse items)))
          (if (or res (not (string-match-p "[^[:ascii:]]" trimmed)))
              (seq-take res cap)
            (seq-take (tabella-query-search-workspace
                       (plist-get snap :pages) bases (plist-get snap :records) trimmed)
                      cap)))))))

;;; ---------------------------------------------------------------------------
;;; Domain Mutations (with Undo support)
;;; ---------------------------------------------------------------------------

(defun tabella-model-create-page (model title &optional parent-id body props)
  "Create a new page titled TITLE in MODEL and navigate to it."
  (let* ((store (plist-get model :store))
         (id (tabella-store-create-page store title parent-id body props)))
    (tabella-model-refresh model)
    (tabella-model-navigate model (list :kind 'page :id id))
    id))

(defun tabella-model-create-base (model title &optional description)
  "Create a new Base titled TITLE in MODEL and open it."
  (let* ((store (plist-get model :store))
         (id (tabella-store-create-base store title description)))
    (tabella-model-refresh model)
    (tabella-model-navigate model (list :kind 'base :id id))
    id))

(defun tabella-model--lookup-input-value (values prop)
  "Look up PROP (`key' or `name') in VALUES (alist or plist)."
  (let* ((k (alist-get 'key prop))
         (nm (alist-get 'name prop))
         (candidates (delq nil (list k nm))))
    (cond
     ((null values) nil)
     ((and (consp values) (consp (car values)))
      (cl-some (lambda ( pair)
                 (let* ((pk (car pair))
                        (pstr (cond ((stringp pk) pk)
                                    ((symbolp pk) (string-remove-prefix ":" (symbol-name pk)))
                                    (t nil))))
                   (when (and pstr (cl-some (lambda (c) (string-equal-ignore-case pstr c))
                                            candidates))
                     (cons t (cdr pair)))))
               values))
     ((listp values)
      (cl-loop for (pk pv) on values by #'cddr
               for pstr = (cond ((stringp pk) pk)
                                ((symbolp pk) (string-remove-prefix ":" (symbol-name pk)))
                                (t nil))
               when (and pstr (cl-some (lambda (c) (string-equal-ignore-case pstr c))
                                       candidates))
               return (cons t pv))))))

(defun tabella-model-create-record (model base-id title &optional values)
  "Create a record in BASE-ID with normalized VALUES; return its ID."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id))
         (defaults nil))
    (dolist (prop (tabella-schema-properties base))
      (let ((k (alist-get 'key prop)))
        (unless (equal k "title")
          (let* ((sym (intern k))
                 (provided (tabella-model--lookup-input-value values prop))
                 (val (if provided
                          (tabella-schema-normalize-value prop (cdr provided))
                        (tabella-schema-default-value prop))))
            (unless (null val)
              (push (cons sym val) defaults))))))
    (let ((id (tabella-store-create-record store base-id title (nreverse defaults))))
      (tabella-model-push-undo model (list :kind 'archive-record :id id))
      (tabella-model-refresh model)
      id)))

(defun tabella-model-update-record-field (model record-id key value)
  "Update property KEY of RECORD-ID to normalized VALUE with undo tracking."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (rec (tabella-model--find-record snap record-id))
         (base (and rec (tabella-model--find-base snap (plist-get rec :base-id))))
         (kraw (cond ((stringp key) key)
                     ((symbolp key) (string-remove-prefix ":" (symbol-name key)))
                     (t (format "%s" key))))
         (prop (and base (tabella-schema-find-property base kraw)))
         (kstr (or (and prop (alist-get 'key prop)) kraw)))
    (when rec
      (let* ((prev-val (if (equal kstr "title")
                           (plist-get rec :title)
                         (alist-get (intern kstr) (plist-get rec :values))))
             (norm (if prop (tabella-schema-normalize-value prop value) value)))
        (tabella-model-push-undo
         model (list :kind 'record-field :id record-id :key kstr :value prev-val))
        (if (equal kstr "title")
            (tabella-store-update-record store record-id :title norm)
          (tabella-store-update-record
           store record-id :values (list (cons (intern kstr) norm))))
        (tabella-model-refresh model)))))

(defun tabella-model-toggle-record-checkbox (model record-id key)
  "Toggle checkbox property KEY on RECORD-ID."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (rec (tabella-model--find-record snap record-id))
         (cur (and rec (alist-get (intern key) (plist-get rec :values)))))
    (when rec
      (tabella-model-update-record-field model record-id key (if (eq cur t) :false t)))))

(defun tabella-model-advance-record-status (model record-id &optional key)
  "Advance status property KEY (default `status') on RECORD-ID."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (rec (tabella-model--find-record snap record-id))
         (base (and rec (tabella-model--find-base snap (plist-get rec :base-id))))
         (k (or key "status"))
         (prop (and base (tabella-schema-find-property base k)))
         (cur (and rec (alist-get (intern k) (plist-get rec :values)))))
    (when prop
      (tabella-model-update-record-field
       model record-id k (tabella-schema-next-status prop cur)))))

(defun tabella-model-materialize-record (model record-id &optional initial-body)
  "Promote light RECORD-ID to an independent Markdown page."
  (let* ((store (plist-get model :store))
         (rel (tabella-store-materialize-record store record-id initial-body)))
    (tabella-model-refresh model)
    rel))

(defun tabella-model-archive-record (model record-id &optional restore)
  "Archive (or restore when RESTORE is non-nil) RECORD-ID."
  (let ((store (plist-get model :store)))
    (tabella-model-push-undo
     model (list :kind 'record-archived :id record-id :archived (if restore t :false)))
    (tabella-store-update-record store record-id :archived (if restore :false t))
    (when (and (not restore)
               (equal (plist-get (etaf-value (plist-get model :peek)) :record-id) record-id))
      (tabella-model-close-peek model))
    (tabella-model-refresh model)))

(defun tabella-model-archive-page (model page-id &optional restore)
  "Archive (or restore when RESTORE is non-nil) PAGE-ID."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (pg (tabella-model--find-page snap page-id)))
    (when pg
      (tabella-model-push-undo
       model (list :kind 'page-archived :id page-id :relpath (plist-get pg :relpath)
                   :archived (if restore t :false)))
      (tabella-store-update-page-meta
       store (plist-get pg :relpath)
       (list (cons "tabella.archived" (if restore :false t))))
      (tabella-model-refresh model))))

(defun tabella-model-toggle-pin (model)
  "Toggle pinned/favorite state for the active Page or Base."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (target (etaf-value (plist-get model :target)))
         (ws (copy-alist (plist-get snap :workspace)))
         (favs (copy-sequence (alist-get 'favorites ws)))
         (tid (plist-get target :id)))
    (when tid
      (setq favs (if (member tid favs) (delete tid favs) (append favs (list tid))))
      (setf (alist-get 'favorites ws) favs)
      (tabella-store-save-workspace store ws)
      (tabella-model-refresh model))))

(defun tabella-model-toggle-page-checkbox (model page-id checkbox-index)
  "Toggle CHECKBOX-INDEX in Markdown body of PAGE-ID and write back to disk."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (pg (tabella-model--find-page snap page-id)))
    (when pg
      (let* ((rel (plist-get pg :relpath))
             (body (tabella-store-read-page-body store rel))
             (next (tabella-fm-toggle-checkbox body checkbox-index)))
        (tabella-model-push-undo model (list :kind 'page-body :relpath rel :body body))
        (tabella-store-write-page-body store rel next)
        (tabella-model-refresh model)))))

(defun tabella-model-insert-page-block (model page-id kind &optional title)
  "Append Markdown block KIND to PAGE-ID (materializing light record if needed)."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (pg (tabella-model--find-page snap page-id)))
    (when (and (not pg) (tabella-model--find-record snap page-id))
      (tabella-store-materialize-record store page-id)
      (setq snap (tabella-model-refresh model)
            pg (tabella-model--find-page snap page-id)))
    (when pg
      (let* ((rel (plist-get pg :relpath))
             (body (tabella-store-read-page-body store rel))
             (next (tabella-fm-append-block body kind title)))
        (tabella-model-push-undo model (list :kind 'page-body :relpath rel :body body))
        (tabella-store-write-page-body store rel next)
        (etaf-set-value (plist-get model :block-menu-open) nil)
        (tabella-model-refresh model)))))

(defun tabella-model-update-view (model base-id view-id updater)
  "Update VIEW-ID inside BASE-ID by calling UPDATER on a copy of the view alist."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id)))
    (when base
      (let* ((cp (copy-alist base))
             (views (mapcar (lambda (v)
                              (if (equal (alist-get 'id v) view-id)
                                  (funcall updater (copy-alist v))
                                v))
                            (alist-get 'views cp))))
        (setf (alist-get 'views cp) views)
        (tabella-store-save-base store cp)
        (tabella-model-refresh model)))))

(defun tabella-model-cycle-column-calc (model base-id view-id key)
  "Cycle Table footer `Calculate' function for column KEY in VIEW-ID."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id))
         (prop (and base (tabella-schema-find-property base key))))
    (when prop
      (let ((allowed (tabella-query-allowed-calcs (alist-get 'type prop))))
        (tabella-model-update-view
         model base-id view-id
         (lambda (v)
           (let* ((calcs (copy-alist (alist-get 'calculations v)))
                  (sym (intern key))
                  (cur (or (alist-get sym calcs) "none"))
                  (idx (or (cl-position cur allowed :test #'equal) 0))
                  (nxt (nth (mod (1+ idx) (length allowed)) allowed)))
             (setf (alist-get sym calcs) nxt)
             (setf (alist-get 'calculations v) calcs)
             v)))))))

(defun tabella-model-add-property (model base-id name type)
  "Add a new property column NAME of TYPE to BASE-ID and show it in Table views."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id)))
    (when base
      (let* ((raw-key (replace-regexp-in-string
                       "[^a-z0-9_-]+" "_" (downcase (tabella-slugify name))))
             (key (if (tabella-schema-valid-key-p raw-key)
                      raw-key
                    (format "col_%x" (mod (random 65535) 65535))))
             (status-opts '(((id . "opt_todo") (name . "Todo") (group . "todo") (tone . "muted"))
                            ((id . "opt_done") (name . "Done") (group . "done") (tone . "ok"))))
             (new-prop `((id . ,(tabella-new-id "prop")) (key . ,key) (name . ,name) (type . ,type)
                         ,@(when (member type '("select" "multi_select")) '((options . nil)))
                         ,@(when (equal type "status") `((options . ,status-opts)))))
             (cp (copy-alist base)))
        (setf (alist-get 'properties cp) (append (alist-get 'properties cp) (list new-prop)))
        (tabella-store-save-base store cp)
        (tabella-model-refresh model)
        key))))

(defun tabella-model-convert-property-type (model base-id key new-type)
  "Convert column KEY in BASE-ID to NEW-TYPE, migrating record values losslessly."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id))
         (prop (and base (tabella-schema-find-property base key))))
    (when (and prop (not (equal key "title")))
      (let* ((old-type (alist-get 'type prop))
             (cp (copy-alist base))
             (new-props
              (mapcar (lambda (pr)
                        (if (equal (alist-get 'key pr) key)
                            (let ((pcp (copy-alist pr)))
                              (setf (alist-get 'type pcp) new-type)
                              pcp)
                          pr))
                      (alist-get 'properties cp))))
        (setf (alist-get 'properties cp) new-props)
        (tabella-store-save-base store cp)
        (let ((target-prop (tabella-schema-find-property cp key)))
          (dolist (rec (tabella-store-records-for-base store base-id t))
            (let* ((old-val (alist-get (intern key) (plist-get rec :values)))
                   (new-val (tabella-schema-convert-value
                             old-type new-type old-val target-prop)))
              (tabella-store-update-record
               store (plist-get rec :id)
               :values (list (cons (intern key) new-val))))))
        (tabella-model-refresh model)))))

(defun tabella-model-set-status (model msg)
  "Set transient status bar feedback MSG on MODEL."
  (etaf-set-value (plist-get model :status-msg) msg))

(defun tabella-model-backlinks (model page-id)
  "Return non-archived source page plists linking to PAGE-ID."
  (when page-id
    (let* ((snap (etaf-value (plist-get model :snapshot)))
           (pg (tabella-model--find-page snap page-id))
           (title (and pg (downcase (or (plist-get pg :title) ""))))
           (rel (and pg (plist-get pg :relpath)))
           (seen (make-hash-table :test #'equal))
           (out nil))
      (dolist (lnk (plist-get snap :links))
        (let* ((src-id (plist-get lnk :src-id))
               (dst-id (plist-get lnk :dst-page-id))
               (dst-tgt (downcase (or (plist-get lnk :dst-target) ""))))
          (when (and src-id
                     (not (equal src-id page-id))
                     (not (gethash src-id seen))
                     (or (equal dst-id page-id)
                         (equal dst-tgt (downcase page-id))
                         (and title (not (string-empty-p title)) (equal dst-tgt title))
                         (and rel (equal dst-tgt (downcase rel)))))
            (when-let* ((src-pg (tabella-model--find-page snap src-id))
                        ((not (plist-get src-pg :archived))))
              (puthash src-id t seen)
              (push src-pg out)))))
      (nreverse out))))

(defun tabella-model--board-columns (proj sel)
  "Return active ordered Board columns honoring `:show-hidden' in SEL."
  (let ((groups (plist-get proj :groups)))
    (if (plist-get sel :show-hidden)
        (append (plist-get groups :visible) (plist-get groups :hidden))
      (plist-get groups :visible))))

(defun tabella-model-move-board-card (model delta &optional record-id)
  "Move focused (or RECORD-ID) Board card horizontally by DELTA (-1 or +1)."
  (when-let* ((proj (tabella-model-base-projection model))
              ((equal (plist-get proj :view-type) "board"))
              (sel (etaf-value (plist-get model :board-sel)))
              (cols (tabella-model--board-columns proj sel)))
    (let* ((cidx (max 0 (min (max 0 (1- (length cols))) (or (plist-get sel :col) 0))))
           (ridx (or (plist-get sel :row) 0))
           (card nil))
      (if record-id
          (cl-loop for col in cols for ci from 0 do
                   (cl-loop for rec in (plist-get col :records) for ri from 0 do
                            (when (equal (plist-get rec :id) record-id)
                              (setq cidx ci ridx ri card rec))))
        (let* ((col (nth cidx cols))
               (cards (plist-get col :records)))
          (setq ridx (max 0 (min (max 0 (1- (length cards))) ridx))
                card (nth ridx cards))))
      (let ((dst-idx (+ cidx delta)))
        (when (and card (>= dst-idx 0) (< dst-idx (length cols)))
          (let* ((dst-col (nth dst-idx cols))
                 (view (plist-get proj :view))
                 (gkey (or (alist-get 'group_by view) "status"))
                 (new-val (unless (plist-get dst-col :ungrouped)
                            (plist-get dst-col :name))))
            (tabella-model-update-record-field model (plist-get card :id) gkey new-val)
            (etaf-set-value (plist-get model :board-sel)
                            (plist-put (plist-put (copy-sequence sel) :col dst-idx) :row 0))
            (tabella-model-set-status
             model (format "已移动至「%s」" (or new-val "未分组")))))))))

(defun tabella-model-select-cell (model row-idx col-idx)
  "Move Table focus directly to (ROW-IDX, COL-IDX) and sync Peek if open."
  (let* ((sel (copy-sequence (etaf-value (plist-get model :table-sel))))
         (next (plist-put (plist-put sel :row (max 0 row-idx)) :col (max 0 col-idx))))
    (etaf-set-value (plist-get model :table-sel) next)
    (when-let* ((peek (etaf-value (plist-get model :peek)))
                (proj (tabella-model-base-projection model))
                (rec (nth (max 0 row-idx) (plist-get proj :records)))
                ((not (equal (plist-get peek :record-id) (plist-get rec :id)))))
      (tabella-model-open-record model (plist-get rec :id) (plist-get peek :style)))))

(defun tabella-model-select-board-card (model col-idx row-idx)
  "Move Board focus directly to (COL-IDX, ROW-IDX)."
  (let* ((sel (copy-sequence (etaf-value (plist-get model :board-sel))))
         (next (plist-put (plist-put sel :col (max 0 col-idx)) :row (max 0 row-idx))))
    (etaf-set-value (plist-get model :board-sel) next)))

(defun tabella-model-toggle-hidden-groups (model)
  "Toggle showing hidden Board groups in current view."
  (when-let* ((proj (tabella-model-base-projection model))
              ((equal (plist-get proj :view-type) "board")))
    (let* ((sel (etaf-value (plist-get model :board-sel)))
           (cur (plist-get sel :show-hidden)))
      (etaf-set-value (plist-get model :board-sel)
                      (plist-put (copy-sequence sel) :show-hidden (not cur))))))

(defun tabella-model-undo (model)
  "Undo the most recent mutation in MODEL."
  (when-let* ((stack (etaf-value (plist-get model :undo-stack)))
              (entry (car stack)))
    (etaf-set-value (plist-get model :undo-stack) (cdr stack))
    (let ((store (plist-get model :store)))
      (pcase (plist-get entry :kind)
        ('record-field
         (let ((rid (plist-get entry :id))
               (k (plist-get entry :key))
               (v (plist-get entry :value)))
           (if (equal k "title")
               (tabella-store-update-record store rid :title (or v ""))
             (tabella-store-update-record store rid :values (list (cons (intern k) v))))))
        ('archive-record
         (tabella-store-update-record store (plist-get entry :id) :archived t))
        ('record-archived
         (tabella-store-update-record
          store (plist-get entry :id) :archived (plist-get entry :archived)))
        ('page-archived
         (tabella-store-update-page-meta
          store (plist-get entry :relpath)
          (list (cons "tabella.archived" (plist-get entry :archived)))))
        ('page-body
         (tabella-store-write-page-body
          store (plist-get entry :relpath) (plist-get entry :body))))
      (tabella-model-refresh model)
      t)))

;;; ---------------------------------------------------------------------------
;;; Table / Board Cursor Movement
;;; ---------------------------------------------------------------------------

(defun tabella-model--move-table-cursor (model proj dir)
  "Move cursor in Table PROJ of MODEL by DIR."
  (let* ((rows (plist-get proj :records))
         (cols (plist-get proj :fields))
         (sel (copy-sequence (etaf-value (plist-get model :table-sel))))
         (r (or (plist-get sel :row) 0))
         (c (or (plist-get sel :col) 0))
         (max-r (max 0 (1- (length rows))))
         (max-c (max 0 (1- (length cols)))))
    (pcase dir
      ('down (setq r (min max-r (1+ r)))) ('up (setq r (max 0 (1- r))))
      ('right (setq c (min max-c (1+ c)))) ('left (setq c (max 0 (1- c)))))
    (etaf-set-value (plist-get model :table-sel) (plist-put (plist-put sel :row r) :col c))
    (when-let* ((peek (etaf-value (plist-get model :peek)))
                (rec (nth r rows))
                ((not (equal (plist-get peek :record-id) (plist-get rec :id)))))
      (tabella-model-open-record model (plist-get rec :id) (plist-get peek :style)))))

(defun tabella-model--move-board-cursor (model proj dir)
  "Move cursor in Board PROJ of MODEL by DIR."
  (let* ((sel (copy-sequence (etaf-value (plist-get model :board-sel))))
         (cols (tabella-model--board-columns proj sel))
         (c (max 0 (min (max 0 (1- (length cols))) (or (plist-get sel :col) 0))))
         (r (or (plist-get sel :row) 0)))
    (pcase dir
      ('left (setq c (max 0 (1- c)) r 0))
      ('right (setq c (min (max 0 (1- (length cols))) (1+ c)) r 0))
      ('down
       (let ((cards (plist-get (nth c cols) :records)))
         (setq r (min (max 0 (1- (length cards))) (1+ r)))))
      ('up (setq r (max 0 (1- r)))))
    (setq sel (plist-put (plist-put sel :col c) :row r))
    (etaf-set-value (plist-get model :board-sel) sel)
    (when-let* ((peek (etaf-value (plist-get model :peek)))
                (cards (plist-get (nth c cols) :records))
                (rec (nth r cards))
                ((not (equal (plist-get peek :record-id) (plist-get rec :id)))))
      (tabella-model-open-record model (plist-get rec :id) (plist-get peek :style)))))

(defun tabella-model-move-cursor (model dir)
  "Move cursor in active Table or Board view by DIR (`up' `down' `left' `right')."
  (when-let* ((proj (tabella-model-base-projection model)))
    (pcase (plist-get proj :view-type)
      ("table" (tabella-model--move-table-cursor model proj dir))
      ("board" (tabella-model--move-board-cursor model proj dir)))))

(defun tabella-model-focused-record (model)
  "Return focused record plist in current Table or Board view, or nil."
  (when-let* ((proj (tabella-model-base-projection model)))
    (pcase (plist-get proj :view-type)
      ("table"
       (nth (or (plist-get (etaf-value (plist-get model :table-sel)) :row) 0)
            (plist-get proj :records)))
      ("board"
       (let* ((sel (etaf-value (plist-get model :board-sel)))
              (cols (tabella-model--board-columns proj sel))
              (c (max 0 (min (max 0 (1- (length cols))) (or (plist-get sel :col) 0))))
              (cards (plist-get (nth c cols) :records)))
         (nth (max 0 (min (max 0 (1- (length cards))) (or (plist-get sel :row) 0))) cards))))))

(provide 'tabella-model)
;;; tabella-model.el ends here
