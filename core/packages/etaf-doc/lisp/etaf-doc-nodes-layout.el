;;; etaf-doc-nodes-layout.el --- Shared layout container views for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared layout and chrome container views used by both `etaf-md' and
;; `etaf-org': `box', `card', `columns', callouts (`note'..`danger'),
;; `details', alignment boxes, `window', `panel', `form', `log' and `statusbar'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-components)
(require 'etaf-doc-ctx)

(defconst etaf-doc-nodes--callout-titles
  '((note . "Note") (info . "Info") (tip . "Tip") (important . "Important")
    (warning . "Warning") (caution . "Caution") (danger . "Danger"))
  "Default callout titles keyed by node type.")

(defconst etaf-doc-nodes--callout-accents
  '((note . primary) (info . primary) (tip . success) (important . important)
    (warning . warning) (caution . danger) (danger . danger))
  "Default callout semantic accents keyed by node type.")

;;; ---------------------------------------------------------------------------
;;; Box & Card
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-box-view (ctx &optional opts)
  "Render a framed `box' container View in CTX with optional OPTS.
OPTS accepts `:pushed-view', `:empty', `:id', `:use-padding-spec', `:accent'."
  (let* ((declared-width (etaf-doc-ctx-attr ctx :width))
         (pad-attr (etaf-doc-ctx-attr ctx :padding))
         (pad (if (plist-get opts :use-padding-spec)
                  (or (etaf-doc-ctx-padding-spec pad-attr) '((lh 1) (ch 2)))
                (list '(lh 1) (or pad-attr '(ch 2)))))
         (pad-h (if (and (consp pad) (consp (cadr pad))) (cadr pad) '(ch 2)))
         (inner-ctx
          (etaf-doc-ctx-narrow
           ctx
           (lambda (available)
             (let* ((outer (if (consp declared-width)
                               (min available
                                    (max 1 (etaf-doc-ctx-length-columns
                                            declared-width available)))
                             available))
                    (pad-ch (* 2 (etaf-doc-ctx-length-columns pad-h outer))))
               (max 8 (- outer pad-ch 2))))))
         (surface (etaf-doc-ctx-surface ctx (etaf-doc-ctx-attr ctx :surface)))
         (accent (or (plist-get opts :accent) 'neutral))
         (align (etaf-doc-ctx-attr ctx :text-align))
         (norm-align (if (plist-get opts :use-padding-spec)
                         (pcase align ('center 'center) ('end 'right) (_ 'left))
                       align))
         (line (etaf-doc-ctx-hairline ctx))
         (body (or (plist-get opts :pushed-view) (etaf-doc-ctx-content inner-ctx)))
         (id (plist-get opts :id))
         (empty (plist-get opts :empty)))
    (etaf-node
     'box
     (append
      (list :width (or declared-width 'stretch)
            :text-align norm-align
            :padding pad)
      (when surface (list :background-color surface))
      (if (not (eq accent 'neutral))
          (list :border-top line :border-right line :border-bottom line
                :border-left (list '(px 3) 'solid (etaf-doc-ctx-accent ctx accent)))
        (list :border line))
      (when id (list :id id)))
     (cond
      (body (list body))
      (empty (list (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                              (list empty))))))))

(defun etaf-doc-nodes--card-fallback (ctx props children)
  "Render headless `card' View in CTX from PROPS and CHILDREN."
  (let* ((title (plist-get props :title))
         (icon (plist-get props :icon))
         (desc (plist-get props :description))
         (variant (or (plist-get props :variant) 'neutral))
         (accent-p (not (memq variant '(neutral default nil))))
         (accent-col (when accent-p (etaf-doc-ctx-accent ctx variant)))
         (width (or (plist-get props :width) 'stretch))
         (align (or (plist-get props :text-align) 'start))
         (on-press (plist-get props :on-press))
         (line (etaf-doc-ctx-hairline ctx))
         (glyph (and icon (etaf-doc-components-icon-text icon ctx)))
         (title-text (if (and glyph (not (string-empty-p glyph)) title)
                         (format "%s %s" glyph title)
                       (or title glyph)))
         (body-align (pcase align ('center 'center) ('end 'right) (_ 'left))))
    (etaf-node
     'column
     (append
      (list :width width :cross-align align :item-gap '(lh 1)
            :color (etaf-doc-ctx-ink ctx)
            :background-color (etaf-doc-ctx-surface ctx 'raised)
            :padding '((lh 1) (ch 2)))
      (if accent-col
          (list :border-top line :border-right line :border-bottom line
                :border-left (list '(px 3) 'solid accent-col))
        (list :border line))
      (when on-press (list :role 'link :tab-index 0 :pointer 'hand :on-press on-press)))
     (append
      (when title-text
        (list (etaf-node 'text
                         (list :color (or accent-col (etaf-doc-ctx-ink ctx))
                               :font-weight 'bold)
                         (list title-text))))
      (when desc
        (list (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) (list desc))))
      (when children
        (if (eq align 'start)
            children
          (list (etaf-node 'box (list :width 'stretch :text-align body-align)
                           children))))))))

(defun etaf-doc-node-card-view (ctx &optional opts)
  "Render a `card' container View in CTX with optional OPTS.
OPTS accepts `:href-arrow' (append arrow when clickable) and `:id'."
  (let* ((raw-title (etaf-doc-ctx-attr ctx :title))
         (href (etaf-doc-ctx-attr ctx :href))
         (title (if (and raw-title href (plist-get opts :href-arrow))
                    (concat raw-title " ↗")
                  raw-title))
         (title (if title (etaf-doc-ctx-stamp-attr ctx :title title) nil))
         (declared-width (etaf-doc-ctx-attr ctx :width))
         (inner-ctx (etaf-doc-ctx-narrow-by ctx 6 declared-width))
         (align (or (etaf-doc-ctx-attr ctx :text-align) 'start))
         (body (etaf-doc-ctx-content inner-ctx))
         (props (list :title title
                      :icon (etaf-doc-ctx-attr ctx :icon)
                      :description (etaf-doc-ctx-attr ctx :description)
                      :variant (or (etaf-doc-ctx-attr ctx :accent) 'neutral)
                      :width (or declared-width 'stretch)
                      :text-align (pcase align
                                    ('center 'center)
                                    ('end 'end)
                                    (_ 'start))
                      :on-press (when href
                                  (lambda () (etaf-doc-ctx-follow-link ctx href)))))
         (children (when body (list body)))
         (card (or (etaf-doc-ctx-component ctx 'card props children)
                   (etaf-doc-nodes--card-fallback ctx props children)))
         (id (plist-get opts :id)))
    (if id (etaf-node 'box (list :id id :width 'stretch) (list card)) card)))

;;; ---------------------------------------------------------------------------
;;; Responsive Columns
;;; ---------------------------------------------------------------------------

(defun etaf-doc-nodes--justify (word)
  "Convert document justification WORD to Ebox flex `:justify-content'."
  (pcase word
    ('between 'space-between)
    ('around 'space-around)
    (_ (or word 'start))))

(defun etaf-doc-nodes-parse-column-tracks (columns)
  "Return track width specs parsed from track string COLUMNS, or nil."
  (when (stringp columns)
    (delq nil
          (mapcar
           (lambda (token)
             (cond ((string-match "\\`\\([0-9.]+\\)fr\\'" token)
                    (list :flex-grow (max 0.1 (string-to-number (match-string 1 token)))))
                   ((string-match "\\`\\([0-9]+\\)\\(ch\\|%\\)\\'" token)
                    (list :width (list (intern (match-string 2 token))
                                       (string-to-number (match-string 1 token)))))))
           (split-string columns "[ \t]+" t)))))

(defun etaf-doc-nodes-column-widths (available tracks gap divider padding)
  "Return per-column integer cell widths for TRACKS inside AVAILABLE cells."
  (let* ((count (max 1 (length tracks)))
         (pad-ch (* 2 (etaf-doc-ctx-length-columns padding available)))
         (gap-ch (if (consp gap) (etaf-doc-ctx-length-columns gap available) 2))
         (gaps (* (max 0 (1- count)) gap-ch))
         (dividers (if divider (max 0 (1- count)) 0))
         (usable (max count (- available pad-ch gaps dividers)))
         (fixed-sum 0)
         (grow-sum 0.0)
         (resolved
          (mapcar (lambda (track)
                    (if (eq (car track) :width)
                        (let ((w (max 1 (etaf-doc-ctx-length-columns (cadr track) usable))))
                          (setq fixed-sum (+ fixed-sum w))
                          (cons 'fixed w))
                      (let ((g (max 0.01 (float (or (cadr track) 1)))))
                        (setq grow-sum (+ grow-sum g))
                        (cons 'flex g))))
                  tracks))
         (flex-pool (max 1 (- usable fixed-sum))))
    (mapcar (lambda (entry)
              (if (eq (car entry) 'fixed)
                  (cdr entry)
                (max 1 (floor (* flex-pool (/ (cdr entry) grow-sum))))))
            resolved)))

(defun etaf-doc-nodes--columns-fit-tracks (tracks width gap divider padding)
  "Return how many leading TRACKS fit inside WIDTH cells (at least 1)."
  (let* ((pad-ch (* 2 (etaf-doc-ctx-length-columns padding width)))
         (gap-ch (if (consp gap) (etaf-doc-ctx-length-columns gap width) 2))
         (div-ch (if divider 1 0))
         (usable (max 1 (- width pad-ch)))
         (used 0)
         (fit 0))
    (cl-loop for track in tracks
             for i from 0
             for w = (if (eq (car track) :width)
                         (max 1 (etaf-doc-ctx-length-columns (cadr track) usable))
                       20)
             for extra = (if (zerop i) 0 (+ gap-ch div-ch))
             while (or (zerop i) (<= (+ used extra w) usable))
             do (setq used (+ used extra w)
                      fit (1+ fit)))
    (max 1 fit)))

(defun etaf-doc-nodes--columns-row-view (ctx row parsed-tracks per count width
                                             gap divider padding justify
                                             align-items opts)
  "Render one row of columns in CTX."
  (let* ((row-tracks
          (if (and parsed-tracks (= per count))
              (seq-take parsed-tracks (length row))
            (mapcar (lambda (col)
                      (let ((g (or (etaf-doc-ctx-attr ctx :grow col) 1)))
                        (list :flex-grow (max 0.1 (float g)))))
                    row)))
         (explicit-grow-p
          (cl-some (lambda (col)
                     (let ((g (etaf-doc-ctx-attr ctx :grow col)))
                       (and g (/= (float g) 1.0))))
                   row))
         (shrink-for-justify
          (and (not (eq justify 'start))
               (not parsed-tracks)
               (not explicit-grow-p)))
         (col-widths (etaf-doc-nodes-column-widths
                      width row-tracks gap divider padding))
         (stretch-flex (plist-get opts :stretch-flex))
         (render-col (plist-get opts :render-col-fn))
         (div-node (etaf-node 'box
                              (list :width '(px 1) :flex-shrink 0
                                    :align-self 'stretch
                                    :border-left (etaf-doc-ctx-hairline ctx))
                              nil)))
    (etaf-node
     'flex
     (list :width 'stretch
           :gap (list '(lh 0) gap)
           :align-items align-items
           :justify-content (etaf-doc-nodes--justify justify))
     (cl-loop
      for col in row
      for first = t then nil
      for track in row-tracks
      for col-width in col-widths
      for child-ctx = (etaf-doc-ctx-narrow ctx col-width)
      for rendered = (if (functionp render-col)
                         (funcall render-col child-ctx col)
                       (etaf-doc-ctx-render child-ctx (etaf-doc-ctx-children ctx col)))
      append
      (append
       (when (and divider (not first)) (list div-node))
       (list
        (etaf-node
         (if (and stretch-flex (eq align-items 'stretch)) 'flex 'column)
         (append
          (if (and stretch-flex (eq align-items 'stretch))
              (list :align-items 'stretch)
            (list :item-gap '(lh 0)))
          (cond
           ((eq (car track) :width) (list :width (cadr track)))
           (shrink-for-justify
            (list :width 'max-content :max-width (list 'ch col-width)))
           (t (list :flex-basis '(ch 0) :flex-grow (cadr track)
                    :width 'stretch :min-width '(ch 0)))))
         (when rendered (list rendered)))))))))

(defun etaf-doc-node-columns-view (ctx &optional opts)
  "Render responsive multi-column layout View in CTX with optional OPTS."
  (let* ((cols (or (plist-get opts :cols) (etaf-doc-ctx-children ctx)))
         (col-count (length cols)))
    (if (and (zerop col-count) (plist-get opts :empty-text))
        (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                   (list (plist-get opts :empty-text)))
      (let* ((columns (etaf-doc-ctx-attr ctx :columns))
             (numeric (and (stringp columns)
                           (string-match-p "\\`[0-9]+\\'" (string-trim columns))))
             (parsed-tracks (and (stringp columns)
                                 (not numeric)
                                 (etaf-doc-nodes-parse-column-tracks columns)))
             (count (cond
                     (numeric (max 1 (min 6 (string-to-number (string-trim columns)))))
                     (parsed-tracks (max 1 (min 6 (length parsed-tracks))))
                     ((numberp columns) (max 1 (min 6 (round columns))))
                     (t (max 1 (min 3 (max 2 col-count))))))
             (gap (or (etaf-doc-ctx-attr ctx :gap) '(ch 2)))
             (divider (etaf-doc-ctx-attr ctx :divider))
             (padding (etaf-doc-ctx-attr ctx :padding))
             (width (etaf-doc-ctx-available-width ctx))
             (min-width (etaf-doc-ctx-attr ctx :min-width))
             (min-ch (max 1 (etaf-doc-ctx-length-columns min-width width)))
             (min-columns (if min-width (max 1 (floor (/ width min-ch))) count))
             (wrap (etaf-doc-ctx-attr ctx :wrap))
             (per (cond
                   ((and parsed-tracks wrap)
                    (min count (etaf-doc-nodes--columns-fit-tracks
                                parsed-tracks width gap divider padding)))
                   (parsed-tracks count)
                   (t (max 1 (min count min-columns)))))
             (justify (or (etaf-doc-ctx-attr ctx :justify-content) 'start))
             (align-items (or (etaf-doc-ctx-attr ctx :align-items) 'stretch))
             (rows (seq-partition cols per))
             (view
              (etaf-node
               'column
               (append
                (list :width 'stretch :item-gap '(lh 1)
                      :align-self (or (etaf-doc-ctx-attr ctx :align-self) 'start))
                (when padding (list :padding (list '(lh 0) padding))))
               (mapcar (lambda (row)
                         (etaf-doc-nodes--columns-row-view
                          ctx row parsed-tracks per count width
                          gap divider padding justify align-items opts))
                       rows)))
             (id (plist-get opts :id)))
        (if id (etaf-node 'box (list :id id :width 'stretch) (list view)) view)))))

;;; ---------------------------------------------------------------------------
;;; Callouts, Details & Alignment
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-callout-view (ctx &optional opts)
  "Render a semantic callout (`note'..`danger') View in CTX with OPTS.
OPTS accepts `:default-title', `:icon', `:accent', `:tone', `:explicit-bg',
`:default-open', `:border-width', `:padding', `:inset', `:id'."
  (let* ((type (etaf-doc-ctx-type ctx))
         (accent (or (plist-get opts :accent)
                     (alist-get type etaf-doc-nodes--callout-accents)
                     'neutral))
         (tone (or (plist-get opts :tone) accent))
         (raw-title (or (etaf-doc-ctx-attr ctx :title)
                        (plist-get opts :default-title)
                        (alist-get type etaf-doc-nodes--callout-titles)
                        "Note"))
         (title (etaf-doc-ctx-stamp-attr ctx :title raw-title))
         (icon (plist-get opts :icon))
         (collapsible (etaf-doc-ctx-attr ctx :collapsible))
         (default-open (if (plist-member opts :default-open)
                           (plist-get opts :default-open)
                         (etaf-doc-ctx-attr ctx :open)))
         (open (if collapsible
                   (etaf-doc-ctx-state ctx :open default-open)
                 t))
         (fg (etaf-doc-ctx-accent ctx tone))
         (explicit-bg (plist-get opts :explicit-bg))
         (bg (or explicit-bg
                 (etaf-doc-ctx-accent ctx tone t)
                 (etaf-doc-ctx-surface ctx 'quote)))
         (bar-w (or (plist-get opts :border-width)
                    (etaf-doc-ctx-attr ctx :border-left-width)
                    '(px 3)))
         (pad (or (plist-get opts :padding) '((lh 0) (ch 2))))
         (inset (or (plist-get opts :inset) 5))
         (label-text (if icon (format "%s %s" icon title) title))
         (toggle-text (if icon
                          (format "%s %s %s" (if open "▾" "▸") icon title)
                        (concat (if open "▾ " "▸ ") title)))
         (header (if collapsible
                     (etaf-doc-ctx-leaf-button
                      ctx toggle-text
                      (lambda () (etaf-doc-ctx-set-state ctx :open (not open)))
                      :color fg :bold t :hover-variant 'soft
                      :help (if open "收起提示块" "展开提示块"))
                   (etaf-node 'text (list :color fg :font-weight 'bold)
                              (list label-text))))
         (id (plist-get opts :id)))
    (etaf-node
     'column
     (append
      (list :width 'stretch :item-gap '(lh 0)
            :padding pad
            :background-color bg
            :border-left (list bar-w 'solid fg))
      (when id (list :id id)))
     (delq nil
           (list header
                 (when open
                   (etaf-doc-ctx-content (etaf-doc-ctx-narrow-by ctx inset))))))))

(defun etaf-doc-node-details-view (ctx &optional opts)
  "Render a single collapsible `details' View in CTX with OPTS.
OPTS accepts `:ref-prefix', `:has-body-fn', `:inset', `:id'."
  (let* ((raw-title (or (etaf-doc-ctx-attr ctx :title) "详情"))
         (title (etaf-doc-ctx-stamp-attr ctx :title raw-title))
         (open (etaf-doc-ctx-state ctx :open (etaf-doc-ctx-attr ctx :open)))
         (ident (or (etaf-doc-ctx-identity ctx) (sxhash raw-title)))
         (prefix (or (plist-get opts :ref-prefix) "etaf-doc-details"))
         (has-body (if-let* ((fn (plist-get opts :has-body-fn)))
                       (funcall fn)
                     (and (etaf-doc-ctx-children ctx) t)))
         (inset (or (plist-get opts :inset) 6))
         (inner-ctx (etaf-doc-ctx-narrow-by ctx inset))
         (props (list :items (list (list :key 0
                                         :ref (intern (format "%s-%s" prefix ident))
                                         :label title
                                         :content (if has-body
                                                      (lambda () (etaf-doc-ctx-content inner-ctx))
                                                    "")))
                      :open (when open '(0))
                      :multiple t
                      :on-toggle (lambda (opened)
                                   (etaf-doc-ctx-set-state ctx :open (and opened t)))))
         (acc (or (etaf-doc-ctx-component ctx 'accordion props)
                  (etaf-doc-components-accordion-fallback
                   props (etaf-doc-ctx-palette ctx) (etaf-doc-ctx-hover-p ctx))))
         (id (plist-get opts :id)))
    (if id (etaf-node 'box (list :id id :width 'stretch) (list acc)) acc)))

(defun etaf-doc-node-align-view (ctx align &optional opts)
  "Render block alignment View for ALIGN in CTX with optional OPTS."
  (let ((body (etaf-doc-ctx-content ctx)))
    (etaf-node 'box
               (list :width (or (plist-get opts :width) 'stretch)
                     :text-align align)
               (when body (list body)))))

;;; ---------------------------------------------------------------------------
;;; Chrome & Pane Furniture: window, panel, form, log, statusbar
;;; ---------------------------------------------------------------------------

(defun etaf-doc-nodes--window-chrome-fallback (ctx props)
  "Render headless `window-chrome' title bar in CTX from PROPS."
  (let ((title (or (plist-get props :title) ""))
        (line (etaf-doc-ctx-hairline ctx)))
    (etaf-node
     'flex
     (list :role 'heading :width 'stretch :height '(lh 1)
           :align-items 'center :padding '((lh 0) (ch 2))
           :background-color (etaf-doc-ctx-surface ctx 'raised)
           :border-bottom line)
     (list
      (etaf-node 'text (list :color (etaf-doc-ctx-faint ctx)) (list "● ● ●"))
      (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :text-align 'center)
                 (list (etaf-node 'text (list :color (etaf-doc-ctx-ink ctx)
                                              :font-weight 'bold)
                                  (list title))))
      (etaf-node 'box (list :width '(ch 5) :flex-shrink 0) nil)))))

(defun etaf-doc-node-window-view (ctx &optional opts)
  "Render a framed `window' chrome View in CTX with optional OPTS."
  (let* ((title (or (etaf-doc-ctx-attr ctx :title) (plist-get opts :default-title) ""))
         (height (etaf-doc-ctx-attr ctx :height))
         (padded (not (etaf-doc-ctx-attr ctx :no-padding)))
         (pad-h (if padded (or (plist-get opts :pad-h) 2) 0))
         (gap (plist-get opts :gap))
         (inner-ctx (etaf-doc-ctx-narrow-by ctx (etaf-doc-ctx-chrome-inset pad-h)))
         (body (etaf-doc-ctx-content inner-ctx))
         (chrome-props (list :title title :active t
                             :show-minimize t :show-maximize t :show-close t))
         (chrome (or (etaf-doc-ctx-component ctx 'window-chrome chrome-props)
                     (etaf-doc-nodes--window-chrome-fallback ctx chrome-props))))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0)
           :border (etaf-doc-ctx-hairline ctx)
           :overflow 'hidden)
     (list
      chrome
      (etaf-node 'box
                 (append (list :width 'stretch)
                         (when gap (list :margin-top gap))
                         (when padded (list :padding (list '(lh 1) (list 'ch pad-h))))
                         (when height (list :height height :overflow 'hidden)))
                 (when body (list body)))))))

(defun etaf-doc-nodes--edge-panel-fallback (ctx props children)
  "Render headless `edge-panel' View in CTX from PROPS and CHILDREN."
  (let* ((title (plist-get props :title))
         (status (plist-get props :status))
         (variant (plist-get props :variant))
         (focus (plist-get props :focus))
         (accent (plist-get props :accent))
         (border-col (cond (focus (etaf-doc-ctx-accent ctx 'primary))
                           (accent accent)
                           (t (etaf-doc-ctx-color ctx :border "#d1d9e0"))))
         (surface (unless (eq variant 'flat)
                    (or (plist-get props :background)
                        (etaf-doc-ctx-surface ctx 'raised))))
         (mtop (plist-get props :margin-top)))
    (etaf-node
     'box
     (append
      (list :width (or (plist-get props :width) 'stretch)
            :border (list '(px 1) 'solid border-col)
            :padding '((lh 0) (ch 1)))
      (when surface (list :background-color surface))
      (when mtop (list :margin-top mtop)))
     (delq
      nil
      (list
       (when (or title status)
         (etaf-node
          'flex (list :width 'stretch :align-items 'center)
          (list
           (etaf-node 'text
                      (list :color (or accent (etaf-doc-ctx-ink ctx))
                            :font-weight 'bold)
                      (list (or title "")))
           (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
           (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                      (list (or status ""))))))
       (etaf-node 'box (list :width 'stretch :padding '((lh 1) (ch 0)))
                  children))))))

(defun etaf-doc-node-panel-view (ctx &optional opts)
  "Render an `edge-panel' View in CTX with optional OPTS."
  (let* ((declared-width (etaf-doc-ctx-attr ctx :width))
         (inner-ctx (etaf-doc-ctx-narrow-by ctx 4 declared-width))
         (accent (etaf-doc-ctx-attr ctx :accent))
         (accent-color (unless (or (null accent) (eq accent 'neutral))
                         (etaf-doc-ctx-accent ctx accent)))
         (mtop (plist-get opts :margin-top))
         (body (etaf-doc-ctx-content inner-ctx))
         (props (append
                 (list :title (etaf-doc-ctx-attr ctx :title)
                       :status (etaf-doc-ctx-attr ctx :status)
                       :variant (etaf-doc-ctx-attr ctx :variant)
                       :focus (etaf-doc-ctx-attr ctx :focus)
                       :accent accent-color
                       :background (etaf-doc-ctx-surface ctx 'raised)
                       :width (or declared-width 'stretch))
                 (when mtop (list :margin-top mtop))))
         (children (when body (list body))))
    (or (etaf-doc-ctx-component ctx 'edge-panel props children)
        (etaf-doc-nodes--edge-panel-fallback ctx props children))))

(defun etaf-doc-nodes--underline-field-fallback (ctx props)
  "Render headless `underline-field' View in CTX from PROPS."
  (let* ((label (or (plist-get props :label) ""))
         (value (or (plist-get props :value) ""))
         (placeholder (or (plist-get props :placeholder) ""))
         (focus (plist-get props :focus))
         (width (or (plist-get props :width) 'stretch))
         (empty (string-empty-p value))
         (rule-col (if focus (etaf-doc-ctx-accent ctx 'primary)
                     (etaf-doc-ctx-color ctx :border "#d1d9e0"))))
    (etaf-node
     'column (list :width width :cross-align 'stretch :item-gap '(lh 0))
     (list
      (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) (list label))
      (etaf-node 'box
                 (list :width 'stretch
                       :border-bottom (list '(px 1) 'solid rule-col)
                       :padding '((lh 0) (ch 1)))
                 (list (etaf-node 'text
                                  (list :color (if empty
                                                   (etaf-doc-ctx-muted ctx)
                                                 (etaf-doc-ctx-ink ctx)))
                                  (list (if empty placeholder value)))))))))

(defun etaf-doc-node-form-view (ctx rows &optional opts)
  "Render underlined form ROWS `((LABEL . VALUE) ...)' in CTX."
  (let ((width (or (plist-get opts :width) (etaf-doc-ctx-attr ctx :width) 'stretch))
        (fallback (plist-get opts :fallback-body)))
    (etaf-node
     'column (list :width width :item-gap '(lh 1))
     (or (mapcar (lambda (row)
                   (let ((props (list :label (car row) :value (cdr row) :width width)))
                     (or (etaf-doc-ctx-component ctx 'underline-field props)
                         (etaf-doc-nodes--underline-field-fallback ctx props))))
                 rows)
         (when fallback (list fallback))))))

(defun etaf-doc-nodes--log-level-color (ctx level)
  "Return semantic accent color for log LEVEL string in CTX."
  (pcase (downcase (string-trim (or level "")))
    ((or "error" "err" "fatal" "crit" "danger") (etaf-doc-ctx-accent ctx 'danger))
    ((or "warn" "warning") (etaf-doc-ctx-accent ctx 'warning))
    ((or "ok" "done" "success") (etaf-doc-ctx-accent ctx 'success))
    ((or "info" "note") (etaf-doc-ctx-accent ctx 'primary))
    (_ (etaf-doc-ctx-muted ctx))))

(defun etaf-doc-nodes--log-fallback (ctx props)
  "Render headless structured `log' View in CTX from PROPS."
  (let ((rows (plist-get props :rows))
        (width (or (plist-get props :width) 'stretch))
        (mono (or (etaf-doc-ctx-mono ctx) "monospace"))
        (ink (etaf-doc-ctx-ink ctx))
        (muted (etaf-doc-ctx-muted ctx)))
    (etaf-node
     'column (list :width width :item-gap '(lh 0))
     (mapcar
      (lambda (row)
        (let ((time (or (plist-get row :time) ""))
              (level (or (plist-get row :level) ""))
              (msg (or (plist-get row :message) "")))
          (etaf-node
           'flex (list :width 'stretch :column-gap '(ch 1))
           (list
            (etaf-node 'text (list :font-family mono :color muted)
                       (list (format "%8s" time)))
            (etaf-node 'text (list :font-family mono
                                   :color (etaf-doc-nodes--log-level-color ctx level)
                                   :font-weight 'bold)
                       (list (format "%-5s" level)))
            (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'char)
                       (list (etaf-node 'text (list :font-family mono :color ink)
                                        (list msg))))))))
      rows))))

(defun etaf-doc-node-log-view (ctx rows &optional opts)
  "Render structured `log' ROWS in CTX with optional `:title'."
  (let* ((title (plist-get opts :title))
         (props (list :rows rows :width 'stretch))
         (log-view (or (etaf-doc-ctx-component ctx 'log props)
                       (etaf-doc-nodes--log-fallback ctx props))))
    (if title
        (etaf-node 'column (list :width 'stretch :item-gap '(lh 0))
                   (list (etaf-node 'box (list :width 'stretch :padding-bottom '(lh 1))
                                    (list (etaf-node 'text
                                                     (list :color (etaf-doc-ctx-muted ctx)
                                                           :font-weight 'bold)
                                                     (list title))))
                         log-view))
      log-view)))

(defun etaf-doc-nodes--statusbar-fallback (ctx props)
  "Render headless `status-bar' View in CTX from PROPS."
  (let* ((mode (plist-get props :mode))
         (keys (plist-get props :keys))
         (note (plist-get props :note))
         (width (or (plist-get props :width) 'stretch))
         (mono (or (etaf-doc-ctx-mono ctx) "monospace"))
         (surface (or (etaf-doc-ctx-surface ctx 'raised) "#f6f8fa"))
         (muted (etaf-doc-ctx-muted ctx))
         (accent (etaf-doc-ctx-accent ctx 'primary)))
    (etaf-node
     'flex (list :width width :align-items 'center
                 :background-color surface
                 :border-top (etaf-doc-ctx-hairline ctx)
                 :padding '((lh 0) (ch 1)))
     (append
      (when mode
        (list (etaf-node
               'box (list :background-color accent
                          :color (etaf-color-legible surface accent)
                          :padding-inline '(ch 1))
               (list (etaf-node 'text (list :font-family mono :font-weight 'bold)
                                (list (upcase mode)))))))
      (cl-loop for (k . lbl) in keys
               append
               (list (etaf-node 'text (list :font-family mono :color muted)
                                (list (format " %s " k)))
                     (etaf-node 'text (list :color muted)
                                (list (format "%s  " lbl)))))
      (list (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil))
      (when note
        (list (etaf-node 'text (list :color muted) (list note))))))))

(defun etaf-doc-node-statusbar-view (ctx keys &optional opts)
  "Render `status-bar' for KEYS `((KEY . LABEL) ...)' in CTX."
  (let ((props (list :mode (or (etaf-doc-ctx-attr ctx :mode)
                               (plist-get opts :default-mode))
                     :keys keys
                     :note (or (etaf-doc-ctx-attr ctx :note)
                               (plist-get opts :default-note))
                     :width 'stretch)))
    (or (etaf-doc-ctx-component ctx 'status-bar props)
        (etaf-doc-nodes--statusbar-fallback ctx props))))

(provide 'etaf-doc-nodes-layout)
;;; etaf-doc-nodes-layout.el ends here
