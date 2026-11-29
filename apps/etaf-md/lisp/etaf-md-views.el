;;; etaf-md-views.el --- Views of the markdown previewer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Presentation layer of etaf-md.  The document body comes from the
;; shared `etaf-doc-markdown' renderer; this module keeps what is specific to
;; the previewer: the face-derived or named palette, the front-matter header,
;; the reading column, and the media layer that turns images, videos and HTML
;; media elements into poster cards backed by ETAF's image and video Hosts.
;;
;; The functions take a parsed document plus a rendering environment and
;; return ETAF views; they never read session state directly, so one code path
;; renders headless tests and a mounted buffer alike.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-cache)
(require 'etaf-md-theme)
(require 'etaf-md-env)

(declare-function etaf-md-locate "etaf-md-model" (session index))

(defconst etaf-md--alert-labels
  '((note . "笔记") (tip . "提示") (important . "重要")
    (warning . "警告") (caution . "小心"))
  "Chinese labels of the GitHub alert kinds, for ENV's `:alert-labels'.")

(defun etaf-md--env-color (env key)
  "Return ENV's color for semantic KEY.
ENV's face-derived `:palette', when present, wins over the named theme; an
unknown key in either source signals `etaf-md-error'."
  (if-let* ((palette (plist-get env :palette)))
      (or (cdr (assq key palette))
          (signal 'etaf-md-error
                  (list (format "Unknown markdown preview color: %S" key))))
    (etaf-md-color key (plist-get env :theme))))

(defconst etaf-md--meta-labels
  '(("author" . "作者") ("date" . "日期") ("version" . "版本")
    ("license" . "许可") ("status" . "状态"))
  "Front matter keys shown in the document header, with their labels.")

(defun etaf-md--meta-tags (meta)
  "Return the tag list of front matter META.
Both `[a, b]' and `a, b' spellings are accepted."
  (let ((raw (cdr (assoc "tags" meta))))
    (when (and raw (not (string-empty-p raw)))
      (let ((raw (replace-regexp-in-string "[][]" "" raw)))
        (delq nil
              (mapcar (lambda (item)
                        (let ((item (string-trim item)))
                          (unless (string-empty-p item) item)))
                      (split-string raw ",")))))))

(defun etaf-md--meta-node (document env)
  "Return the document header for DOCUMENT's front matter, or nil.
The header carries the title, tag chips and the labeled metadata line, so a
document with front matter opens on a page-like header instead of raw text."
  (let* ((meta (plist-get document :meta))
         (title (cdr (assoc "title" meta)))
         (tags (etaf-md--meta-tags meta))
         ;; A key the document leaves out must not leave its separator behind:
         ;; the header reads as one run of labels, not a row of floating dots.
         (labels (mapconcat
                  #'identity
                  (delq nil
                        (mapcar
                         (lambda (key)
                           (let ((value (cdr (assoc key meta))))
                             (when (and value (not (string-empty-p value)))
                               (format "%s %s"
                                       (cdr (assoc key etaf-md--meta-labels))
                                       value))))
                         '("author" "date" "version" "license" "status")))
                  "  ·  ")))
    (when title
      (etaf-node 'column
                 (list :width 'stretch :item-gap '(lh 1))
                 (append
                  (list
                   (etaf-node 'text
                              (list :font-weight 'bold
                                    ;; The page title is the document's first
                                    ;; level and reads above a body heading.
                                    :font-size 2.2
                                    :color (etaf-md--env-color env :heading))
                              (list title)))
                  (when tags
                    (list
                     (etaf-node 'flex
                                (list :width 'stretch :gap '((lh 0) (ch 1)))
                                (mapcar (lambda (tag)
                                          (etaf-node 'etaf-tag
                                                     (list :text tag :variant 'neutral)
                                                     nil))
                                        tags))))
                  (when (and labels (not (string-empty-p labels)))
                    (list (etaf-node 'text
                                     (list :color (etaf-md--env-color env :muted))
                                     (list labels)))))))))

;;; ---------------------------------------------------------------------------
;;; Inline rendering
;;; ---------------------------------------------------------------------------

(defun etaf-md--spacer (&optional lines)
  "Return an empty spacer Box LINES lines tall."
  (etaf-node 'box (list :height (list 'lh (or lines 1))) nil))

(defun etaf-md--divider (&optional label)
  "Return a horizontal divider View, optionally labeled."
  (etaf-node 'etaf-divider (list :orientation 'horizontal :label label) nil))

(defun etaf-md--activate-media (env kind path fallback)
  "Activate media PATH of KIND in ENV, falling back to FALLBACK.
Consults ENV's `:open-media' callback first; returning non-nil marks the
activation handled, while nil calls FALLBACK with no arguments."
  (let ((handler (plist-get env :open-media)))
    (unless (and handler (funcall handler kind path))
      (funcall fallback))))

(defun etaf-md--inline-image-view (node env)
  "Return the inline chip View of image NODE in ENV."
  (let* ((alt (or (plist-get node :alt) "图片"))
         (url (plist-get node :url))
         (remote (etaf-md--remote-url-p url))
         (target (if remote url (etaf-md--absolute-media url env)))
         (kind (etaf-md--media-kind target))
         (hover (when (if (plist-member env :link-hover) (plist-get env :link-hover) t)
                  (etaf-md--env-color env :accent-soft))))
    (etaf-node 'text
               (append
                (list :color (etaf-md--env-color env :accent)
                      :background-color (etaf-md--env-color env :panel2)
                      :role 'link :tab-index 0 :pointer 'hand
                      :help-echo (or url alt)
                      :on-press (lambda ()
                                  (etaf-md--activate-media
                                   env kind target
                                   (lambda ()
                                     (let ((lb (plist-get env :open-lightbox)))
                                       (unless (and (not remote)
                                                    (memq kind '(image animation))
                                                    (functionp lb)
                                                    (funcall lb target alt kind))
                                         (funcall (plist-get env :open-url) url)))))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (format " 🖼 %s " alt)))))

;;; ---------------------------------------------------------------------------
;;; Media blocks
;;; ---------------------------------------------------------------------------

(defun etaf-md--media-kind (path &optional declared-kind)
  "Return `image', `animation', `video' or `audio' for PATH via `etaf-media'."
  (etaf-media-kind path declared-kind))

(defun etaf-md--remote-url-p (url)
  "Return non-nil when URL names a remote resource (not local or `file://').
A scheme longer than one letter other than `file:' is remote (`http:',
`https:', `mailto:', `tel:'); a single letter is a Windows drive (`C:/notes')."
  (and (stringp url)
       (not (string-match-p "\\`file://" (downcase url)))
       (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]+:" url)))

(defun etaf-md--absolute-media (path env)
  "Return PATH resolved against ENV's base directory."
  (let ((path (if (string-match-p "\\`file://" path)
                  (substring path 7)
                path)))
    (expand-file-name path (or (plist-get env :dir) default-directory))))

(defun etaf-md--image-pixels (path)
  "Return PATH's pixel size as (WIDTH . HEIGHT) via `etaf-media-probe', or nil."
  (when (and (stringp path) (file-readable-p path))
    (let ((info (etaf-media-probe path)))
      (when (and (plist-get info :width) (plist-get info :height))
        (cons (plist-get info :width) (plist-get info :height))))))

(defcustom etaf-md-media-max-rows 34
  "Maximum character-row height for a standalone media card.
Large enough for high-resolution 16:9, 3:2 and 4:3 images and videos to fill
the full reading column width, while tall portrait frames still stay bounded."
  :type 'natnum
  :group 'etaf-md)

(defun etaf-md--media-grid-for-pixels (pixels max-columns &optional max-rows)
  "Return the (COLUMNS . ROWS) grid for PIXELS capped by MAX-COLUMNS.
MAX-ROWS defaults to `etaf-md-media-max-rows'."
  (let ((cell (etaf-md--cell-metrics)))
    (etaf-media-fit-grid pixels max-columns (or max-rows etaf-md-media-max-rows)
                         :cell-width (car cell)
                         :cell-height (cdr cell))))

(defun etaf-md--media-grid-fit (path max-columns max-rows)
  "Return the (COLUMNS . ROWS) grid for PATH fitted inside MAX-COLUMNS/MAX-ROWS."
  (let* ((pixels (etaf-md--image-pixels path))
         (cell (etaf-md--cell-metrics))
         (cell-width (float (car cell)))
         (cell-height (float (cdr cell))))
    (if (or (not (consp pixels))
            (not (numberp (car pixels)))
            (not (numberp (cdr pixels))))
        (cons (max 1 (min max-columns 40)) (max 1 (min max-rows 10)))
      (let* ((width (float (car pixels)))
             (height (float (cdr pixels)))
             (scale (min (/ (* max-columns cell-width) width)
                         (/ (* max-rows cell-height) height)
                         1.0))
             (columns (max 1 (min max-columns (floor (/ (* width scale) cell-width)))))
             (rows (max 1 (min max-rows (floor (/ (* height scale) cell-height))))))
        (cons columns rows)))))

(defun etaf-md--media-picture-size (url env max-columns max-rows)
  "Return the grid URL would need as a plain picture, or nil.
Only a local image/animation (or already-cached remote image) has a size."
  (let* ((remote (etaf-md--remote-url-p url))
         (path (if remote
                   (etaf-md-cache-image-path url)
                 (etaf-md--absolute-media url env))))
    (when (and path (file-exists-p path)
               (memq (etaf-md--media-kind path) '(image animation)))
      (etaf-md--media-grid-fit path max-columns max-rows))))

(defun etaf-md--media-picture (url env max-columns max-rows)
  "Return URL drawn as a plain picture for ENV inside MAX bounds.
No figure frame and no caption: the caller owns the card or the stage around
it.  An already-cached remote image draws from its local cache; an uncached
remote source becomes a placeholder that opens in the browser."
  (let* ((remote (etaf-md--remote-url-p url))
         (path (if remote
                   (etaf-md-cache-image-path url)
                 (etaf-md--absolute-media url env)))
         (exists (and path (file-exists-p path)))
         (kind (and path (etaf-md--media-kind path))))
    (cond
     ((and path exists (memq kind '(image animation)))
      (let ((grid (etaf-md--media-grid-fit path max-columns max-rows))
            (lb (and (not (plist-get env :no-lightbox))
                     (plist-get env :open-lightbox))))
        (etaf-node 'image
                   (append
                    (list :src path
                          :columns (car grid)
                          :rows (cdr grid)
                          :adapter 'auto)
                    (when (functionp lb)
                      (list :role 'button :tab-index 0 :pointer 'hand
                            :help-echo (format "%s（点击或按 RET 放大查看）"
                                               (file-name-nondirectory path))
                            :on-press (lambda ()
                                        (etaf-md--activate-media
                                         env kind path
                                         (lambda ()
                                           (funcall lb path nil kind)))))))
                   nil)))
     ((and (not remote) path (not exists))
      (etaf-node 'text
                 (list :color (etaf-md--env-color env :muted))
                 (list (format "（找不到 %s）" (file-name-nondirectory path)))))
     (t
      (etaf-node 'text
                 (list :color (etaf-md--env-color env :accent)
                       :role 'link :tab-index 0
                       :help-echo url
                       :on-press (lambda ()
                                   (etaf-md--activate-media
                                    env (etaf-md--media-kind url) url
                                    (lambda ()
                                      (funcall (plist-get env :open-url) url)))))
                 (list (format "🔗 %s" url)))))))

(defun etaf-md--media-card (url alt env &optional declared-kind declared-width declared-height media-opts)
  "Return an `etaf-media-card' View for URL with ALT in ENV.
Probes URL through `etaf-media-probe' to distinguish static images, animated
GIF/WebP, local videos and remote HTTP(S) streams.  DECLARED-KIND (`video'
from `<video>') preserves video classification without a video extension;
DECLARED-WIDTH/HEIGHT pass declared pixel bounds; MEDIA-OPTS forwards `:poster',
`:autoplay', `:loop' and `:muted'."
  (let* ((remote (etaf-md--remote-url-p url))
         (hint-kind (if (memq declared-kind '(video audio))
                        declared-kind
                      (etaf-media-kind url)))
         (cached-remote (and remote (not (memq hint-kind '(video audio)))
                             (etaf-md-cache-image-path url)))
         (path (cond (cached-remote cached-remote)
                     ((not remote) (etaf-md--absolute-media url env))))
         (source (or path url))
         (probe (etaf-media-probe source
                                  :kind (when (memq declared-kind '(video audio))
                                          declared-kind)))
         (media-kind (or (plist-get probe :kind) hint-kind 'image))
         (exists (and (plist-get probe :exists) t))
         (playable (and (plist-get probe :playable) t))
         (size (when (and (plist-get probe :width) (plist-get probe :height))
                 (cons (plist-get probe :width) (plist-get probe :height))))
         (duration (plist-get probe :duration))
         (target (if remote url (or path url)))
         (poster-raw (plist-get media-opts :poster))
         (poster (when (and (stringp poster-raw) (not (string-empty-p poster-raw)))
                   (if (etaf-md--remote-url-p poster-raw)
                       (etaf-md-cache-image-path poster-raw)
                     (etaf-md--absolute-media poster-raw env))))
         (loop-opt (if (plist-member media-opts :loop)
                       (and (plist-get media-opts :loop) t)
                     :default))
         (muted-opt (and (plist-get media-opts :muted) t))
         (columns (max 12
                       (or (plist-get env :width)
                           (when-let* ((session (plist-get env :session)))
                             (car (etaf-md--page-widths
                                   session (etaf-md--read session :width))))
                           92)))
         (video-card (when (eq media-kind 'video)
                       (when-let* ((fn (plist-get env :video-card)))
                         (funcall fn source))))
         (video-key (car video-card))
         (video-handle (cdr video-card))
         (video-playing (if (and (eq media-kind 'video)
                                 video-key
                                 (functionp (plist-get env :video-active-p)))
                            (and playable
                                 (funcall (plist-get env :video-active-p) video-key)
                                 t)
                          :uncontrolled))
         (open-viewer-at
          (lambda (&optional start-pos)
            (etaf-md--activate-media
             env media-kind target
             (lambda ()
               (let ((lb (plist-get env :open-lightbox))
                     (lb-src (cond (cached-remote cached-remote)
                                   ((not remote) path)
                                   ((memq media-kind '(video audio)) url))))
                 (unless (and lb-src (functionp lb)
                              (funcall lb lb-src alt media-kind
                                       (if (eq loop-opt :default)
                                           (eq media-kind 'animation)
                                         loop-opt)
                                       start-pos))
                   (if (and (not remote) path exists)
                       (funcall (plist-get env :open-file) path)
                     (funcall (plist-get env :open-url) url))))))))
         (open-viewer (lambda () (funcall open-viewer-at nil)))
         (open-external
          (lambda ()
            (etaf-md--activate-media
             env media-kind target
             (lambda ()
               (if (and (not remote) path exists)
                   (funcall (plist-get env :open-file) path)
                 (funcall (plist-get env :open-url) url))))))
         (on-toggle-play
          (when (and (eq media-kind 'video) video-key)
            (lambda ()
              (etaf-md--activate-media
               env 'video target
               (lambda ()
                 (let ((fn (or (plist-get env :toggle-video)
                               (plist-get env :activate-video))))
                   (when (functionp fn) (funcall fn video-key)))))))))
    (etaf-node
     'etaf-media-card
     (append
      (list :src source
            :kind media-kind
            :alt alt
            :max-columns columns
            :max-rows etaf-md-media-max-rows
            :exists exists
            :playable playable
            :loop loop-opt
            :muted muted-opt
            :playing video-playing
            :on-open-viewer open-viewer
            :on-open-viewer-at open-viewer-at
            :on-open-external open-external)
      (when size (list :source-size size))
      (when duration (list :duration duration))
      (when poster (list :poster poster))
      (when declared-width (list :width declared-width))
      (when declared-height (list :height declared-height))
      (when video-handle (list :handle video-handle))
      (when on-toggle-play (list :on-toggle-play on-toggle-play)))
     nil)))

(defun etaf-md--caption-view (text env)
  "Return a caption View for TEXT in ENV."
  (etaf-node 'text
             (list :color (etaf-md--env-color env :muted))
             (list text)))

;;; ---------------------------------------------------------------------------
;;; Block rendering
;;; ---------------------------------------------------------------------------

(declare-function etaf-md--base-env "etaf-md-model" (session))
(declare-function etaf-md--env "etaf-md-model" (session))
(declare-function etaf-md--block-marker "etaf-md-model" (block))
(declare-function etaf-md--block-empty-p "etaf-md-model" (block &optional text))
(declare-function etaf-md--card-env "etaf-md-model" (session env scope))
(declare-function etaf-md--read "etaf-md-model" (session key))
(declare-function etaf-md--write "etaf-md-model" (session key value))
(declare-function etaf-video-player-open "etaf-video-player" (&optional source))
(declare-function etaf-md-outline "etaf-md-model" (session))
(declare-function etaf-md-locate "etaf-md-model" (session index))
(declare-function etaf-md--open-url "etaf-md-model" (session url))

(defun etaf-md--inlines-text (inlines)
  "Return INLINES as the plain text they spell.
This walks one list of inline nodes; `etaf-md--inline-text' in the model walks
whatever shape it is handed.  They answer different questions, and sharing one
name meant whichever file loaded last decided how a heading's own block was
read: the list walker found no text in a block and the page painted the
heading's marker alone."
  (mapconcat
   (lambda (inline)
     (cond ((eq (plist-get inline :type) 'footnote-ref)
            (format "[%s]" (or (plist-get inline :number)
                               (plist-get inline :label)
                               "")))
           ((plist-get inline :text))
           (t (or (etaf-md--inlines-text (plist-get inline :children))
                  ""))))
   inlines ""))

(defun etaf-md--block-text (block)
  "Return BLOCK's plain text."
  (or (plist-get block :text)
      (etaf-md--inlines-text (plist-get block :children))
      ""))

(defun etaf-md--item-text (item)
  "Return list ITEM's own line as plain text.
An item's first paragraph is its line; a nested list is carried by the item's
children instead of its text.  The inline runs spell the text without markup,
while the block's own :text keeps the source' backticks and asterisks."
  (let ((paragraph
         (seq-find (lambda (child) (eq (plist-get child :type) 'paragraph))
                   (plist-get item :children))))
    (if paragraph
        (or (etaf-md--inlines-text (plist-get paragraph :children))
            (etaf-md--block-text paragraph))
      "")))

(defun etaf-md--list-item-nodes (items depth)
  "Return ITEMS as child nodes at DEPTH.
The flat item list the parser hands back becomes one node per item, so a
container that lays its body out one line at a time reads the line and its
nesting instead of guessing from the source."
  (cl-loop
   for item in items
   collect
   (etaf-md-node-create
    :type 'list-item
    :attrs (list :text (etaf-md--item-text item) :depth depth)
    :block item
    :children
    (cl-loop
     for child in (plist-get item :children)
     when (eq (plist-get child :type) 'list)
     append (etaf-md--list-item-nodes (plist-get child :items) (1+ depth))))))

(defun etaf-md--table-row-nodes (rows aligns header)
  "Return table ROWS as child nodes, the HEADER row marked.
ALIGNS gives each cell of a row its alignment."
  (cl-loop
   for row in rows
   for index from 0
   collect
   (etaf-md-node-create
    :type 'table-row
    :attrs (list :header (and header (zerop index)))
    :children
    (cl-loop
     for cells in row
     for align in aligns
     collect (etaf-md-node-create
              :type 'cell
              :attrs (list :text (etaf-md--inlines-text cells)
                           :align align)
              :block (list :type 'paragraph :children cells
                           :text (etaf-md--inlines-text cells)))))))

(defun etaf-md--node-for-block (block)
  "Return BLOCK as a node, or nil for a block that paints no content.
A container node's type is the name the document wrote, so its definition is
found exactly as `etaf-md-define-node' registered it.  A list block and a
table block carry their items and rows as child nodes, which is the structure
a collection container reads; the block itself still paints through the shared
renderer when nothing overrides it."
  (pcase (plist-get block :type)
    ('container
     (etaf-md-node-create
      :type (intern (plist-get block :name))
      :attrs (plist-get block :attrs)
      :children (delq nil (mapcar #'etaf-md--node-for-block
                                  (plist-get block :children)))
      :source (plist-get block :source)
      :block block))
    ('list
     (etaf-md-node-create
      :type 'list
      :block block
      :children (etaf-md--list-item-nodes (plist-get block :items) 0)))
    ('table
     (etaf-md-node-create
      :type 'table-block
      :block block
      :children (etaf-md--table-row-nodes
                 (cons (plist-get block :header) (plist-get block :rows))
                 (plist-get block :aligns) t)))
    ('code-block
     (etaf-md-node-create
      :type 'code-block
      :attrs (list :language (plist-get block :lang))
      :block block))
    (_ (etaf-md-node-create :type (plist-get block :type) :block block))))

(defun etaf-md--block-needs-width-p (block)
  "Return non-nil when BLOCK's own VDOM depends on available column width.
Plain prose blocks (`paragraph', `heading', `list', `blockquote', `code-block')
without nested tables, figures or standalone media let Ebox reflow them from
the outer reading measure without rebuilding their VDOM on resize."
  (when (listp block)
    (let ((type (plist-get block :type)))
      (cond
       ((eq type 'table) t)
       ((eq type 'html-block) t)
       ((eq type 'paragraph)
        (cl-some (lambda (child)
                   (let ((ctype (plist-get child :type)))
                     (or (eq ctype 'image)
                         (eq ctype 'html)
                         (and (eq ctype 'link)
                              (cl-some (lambda (sub)
                                         (memq (plist-get sub :type) '(image html)))
                                       (plist-get child :children))))))
                 (plist-get block :children)))
       ((etaf-md--figure-block-p block) t)
       ((eq type 'blockquote)
        (cl-some #'etaf-md--block-needs-width-p (plist-get block :children)))
       ((eq type 'list)
        (cl-some (lambda (item)
                   (cl-some #'etaf-md--block-needs-width-p
                            (plist-get item :children)))
                 (plist-get block :items)))
       (t nil)))))

(defun etaf-md--container-view (session env block &optional slot)
  "Return the view BLOCK's definition gives it, under SESSION and ENV.
SLOT is the stable block slot symbol so container state survives edits above
the container.  Leaves `:width' nil so `etaf-md-available-width' resolves
lazily and containers that never query width skip resize re-renders."
  (let* ((node (etaf-md--node-for-block block))
         (paint-env (etaf-md-env-create
                     :session session
                     :node node
                     :width nil
                     :palette (plist-get env :palette)
                     :theme (plist-get env :theme)
                     :block block
                     :slot slot
                     :root-begin (plist-get block :begin))))
    (etaf-md--paint node paint-env)))

(defun etaf-md--heading-ref (id)
  "Return the host ref symbol naming the heading box with anchor ID."
  (when (and (stringp id) (not (string-empty-p id)))
    (intern (format "etaf-md-heading-%s" id))))

(defun etaf-md--wrap-heading (block view)
  "Attach a host ref to VIEW when BLOCK is a heading with an anchor id."
  (let ((ref (and view
                  (eq (plist-get block :type) 'heading)
                  (etaf-md--heading-ref (plist-get block :id)))))
    (if ref
        (etaf-node 'box (list :ref ref :width 'stretch) (list view))
      view)))

(defun etaf-md--wrap-block-width (block view session env)
  "Center wide BLOCK (table or figure) at SESSION's prose or wide figure budget.
Prose blocks already live inside a shared measured run wrapper owned by
`etaf-md--view-document', so returning VIEW directly avoids subscribing every
prose block Component to `:width'."
  (when view
    (let ((type (plist-get block :type)))
      (cond
       ((eq type 'table)
        (etaf-node 'column
                   (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                   (list view)))
       ((etaf-md--figure-block-p block)
        (let* ((width (etaf-md--read session :width))
               (locked (plist-get env :width-locked))
               (figure (or (plist-get env :figure-width) width))
               (cell-width (or (plist-get (ignore-errors (etaf-display-metrics)) :char-width)
                               (frame-char-width)))
               (cap (if locked width (max width figure))))
          (etaf-node 'column
                     (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                     (list (etaf-md--measured-view cap cell-width view)))))
       (t view)))))

(etaf-define-component etaf-md-block (&key session slot cell)
  "Render one published markdown block of SESSION owned by stable SLOT.
CELL is a per-block reactive `etaf-ref' holding the block's current AST.
Width-independent prose blocks read `etaf-md--base-env' so window resizes and
reading-measure adjustments never rebuild their VDOM subtrees."
  :render
  (let* ((block (etaf-value cell))
         (need-w (etaf-md--block-needs-width-p block))
         (raw-env (if need-w
                      (etaf-md--env session)
                    (etaf-md--base-env session)))
         (env (etaf-md--card-env session raw-env slot))
         (rendered
          (cond
           ((null block) nil)
           ((eq (plist-get block :type) 'container)
            (etaf-md--container-view session env block slot))
           ((etaf-md--block-empty-p block)
            (etaf-node 'text
                       (list :color (etaf-md--env-color env :muted)
                             :font-family (face-attribute 'fixed-pitch :family nil t))
                       (list (etaf-md--block-marker block))))
           ((eq (plist-get block :type) 'table)
            (let* ((table-max (if (plist-get env :width-locked)
                                  (plist-get env :width)
                                (or (plist-get env :figure-width)
                                    (plist-get env :width))))
                   (table-env (if table-max
                                  (plist-put (copy-sequence env) :table-max-width table-max)
                                env)))
              (etaf-doc-markdown-view-block block table-env)))
           (t (etaf-md--wrap-heading
               block (etaf-doc-markdown-view-block block env))))))
    (etaf-md--wrap-block-width block rendered session env)))

(defconst etaf-md--measure-gutter 2
  "Character cells kept blank on each side of the reading measure.
A window narrower than the measure fills the column, so centering alone
leaves no margin there and text would start on the window edge.  The gutter
is padding, so it survives that case, and it also keeps a table's right
border off the window's last column, where the renderer would extend its
paint into the sub-cell remainder.")

(defun etaf-md--raw-viewport-columns (session)
  "Return SESSION's current canvas/window width in columns, or nil."
  (let* ((buffer (plist-get session :buffer))
         (window (and (buffer-live-p buffer) (get-buffer-window buffer t)))
         (canvas-cols (ignore-errors
                        (let* ((rt (or (etaf-current-runtime)
                                       (and (buffer-live-p buffer)
                                            (etaf-runtime-for-buffer buffer))))
                               (cols (and rt (etaf-runtime-mounted-p rt)
                                          (etaf-canvas-columns rt))))
                          (and (integerp cols) (> cols 0) cols)))))
    (or canvas-cols
        (and (window-live-p window) (window-body-width window))
        (etaf-md--read session :viewport-width))))

(defun etaf-md--page-widths (session width)
  "Return (MEASURE . FIGURE) columns for SESSION's page, capped at WIDTH.
MEASURE is the reading column: the session's cap, or the window when narrower.
FIGURE is the whole width the page may give a drawing or wide table, minus the
side gutters."
  (let* ((raw-cols (etaf-md--raw-viewport-columns session))
         (gutter etaf-md--measure-gutter)
         (available (if (and (integerp raw-cols) (> raw-cols 0))
                        (max 24 (- raw-cols (* 2 gutter)))
                      width)))
    (cons (min width available) available)))

(defun etaf-md--figure-block-p (block)
  "Return non-nil when BLOCK is drawn as its own picture."
  (pcase (plist-get block :type)
    ('code-block (equal (plist-get block :lang) "mermaid"))
    ('math (and (plist-get block :display) t))))

(defun etaf-md--block-view (session slot ref cell block trailing widths)
  "Return the keyed outer box + Component call for BLOCK under stable SLOT.
REF names the box that holds the block for scrolling and reverse-jump lookup.
TRAILING is the number of blank lines directly following BLOCK in the source,
rendered as `:margin-bottom' so blank lines never spawn separate Components.
WIDTHS is (MEASURE . FIGURE).  Placing `:key' directly on the outer box lets
ETAF match unchanged siblings in place when blocks are inserted or removed."
  (ignore block widths)
  (etaf-node 'box
             (append (list :key slot :ref ref :width 'stretch)
                     (when (and (integerp trailing) (> trailing 0))
                       (list :margin-bottom (list 'lh trailing))))
             (list (etaf-node 'etaf-md-block
                              (list :key slot :session session
                                    :slot slot :cell cell)
                              nil))))

(defun etaf-md--view-blocks (views)
  "Return keyed block VIEWS stacked inside one column."
  (etaf-node 'column
             (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
             views))

;;; ---------------------------------------------------------------------------
;;; Media rendering
;;; ---------------------------------------------------------------------------

(defcustom etaf-md-table-image-max-rows 16
  "Maximum character-row height for an image rendered inside a table cell.
Keeps tall portrait images legible while preserving multi-row table density."
  :type 'natnum
  :group 'etaf-md)

(defun etaf-md--table-image-view (node env)
  "Return the View of image NODE fitted inside its table cell in ENV.
Local images and cached remote images draw via the ETAF image Host without a
redundant figure border or caption; missing files and uncached remote URLs
fall back to the clickable inline image chip until available."
  (let* ((url (plist-get node :url))
         (alt (plist-get node :alt))
         (href (plist-get node :link))
         (remote (etaf-md--remote-url-p url))
         (cached-remote (and remote (etaf-md-cache-image-path url)))
         (path (cond (cached-remote cached-remote)
                     ((and (stringp url) (not remote))
                      (etaf-md--absolute-media url env))))
         (kind (and path (etaf-md--media-kind path)))
         (exists (and path (file-exists-p path)
                      (memq kind '(image animation)))))
    (if (not exists)
        (etaf-md--inline-image-view node env)
      (let* ((cell-width (max 4 (or (plist-get env :table-cell-width)
                                    (plist-get env :width)
                                    24)))
             (natural (etaf-md--image-pixels path))
             (cell (etaf-md--cell-metrics))
             (grid (if (or natural (plist-get node :width) (plist-get node :height))
                       (etaf-media-fit-grid
                        natural cell-width etaf-md-table-image-max-rows
                        :cell-width (car cell)
                        :cell-height (cdr cell)
                        :declared-width (plist-get node :width)
                        :declared-height (plist-get node :height))
                     (cons (min cell-width 20) 8)))
             (cross (pcase (plist-get env :table-cell-align)
                      ('center 'center)
                      ('right 'end)
                      (_ 'start)))
             (label (if (and (stringp alt) (not (string-empty-p alt)))
                        alt
                      (or (file-name-nondirectory path) url "图片")))
             (open
              (if href
                  (lambda () (funcall (plist-get env :open-url) href))
                (lambda ()
                  (etaf-md--activate-media
                   env kind path
                   (lambda ()
                     (let ((lb (plist-get env :open-lightbox)))
                       (unless (and (functionp lb)
                                    (funcall lb path alt kind))
                         (if (and (not remote) path)
                             (funcall (plist-get env :open-file) path)
                           (funcall (plist-get env :open-url) url))))))))))
        (etaf-node 'column
                   (list :width 'stretch
                         :cross-align cross
                         :margin '((lh 1) (ch 0))
                         :item-gap '(lh 0))
                   (list
                    (etaf-node 'image
                               (list :src path
                                     :columns (car grid)
                                     :rows (cdr grid)
                                     :adapter 'auto
                                     :on-press open
                                     :role (if href 'link 'button)
                                     :tab-index 0
                                     :pointer 'hand
                                     :help-echo (if href
                                                    (format "%s → %s" label href)
                                                  (format "%s（按 RET 放大/打开）" label)))
                               nil)))))))

(defun etaf-md--render-media (kind node env)
  "Return the media View for NODE of KIND in ENV.
Inline images render as a compact chip; table images render fitted inside
their table cell without redundant borders; block images, animations, videos
and HTML media elements render through `etaf-media-card'."
  (pcase kind
    ('inline-image (etaf-md--inline-image-view node env))
    ('table-image (etaf-md--table-image-view node env))
    (_ (etaf-md--media-card (plist-get node :url)
                            (plist-get node :alt)
                            env kind
                            (plist-get node :width)
                            (plist-get node :height)
                            node))))

;;; ---------------------------------------------------------------------------
;;; Document
;;; ---------------------------------------------------------------------------

(defun etaf-md--measured-view (width cell-width view &optional key)
  "Return VIEW laid out in a reading column capped at WIDTH cells.
CELL-WIDTH is the canvas cell those columns resolve against.  Stretching inside
`:max-width' keeps prose centered at WIDTH in wide windows and wraps cleanly
inside the page gutters when the window narrows, without clipping."
  (etaf-node 'box
             (append (when key (list :key key))
                     (list :width 'stretch
                           :max-width (list 'px (* width cell-width))))
             (list view)))

(defun etaf-md--memoized-hero (session meta env)
  "Return memoized front-matter header box for META and ENV, or nil."
  (let ((cached (plist-get session :hero-cache)))
    (if (and cached (equal (car cached) meta) (eq (cadr cached) env))
        (cddr cached)
      (let* ((hero (and meta (etaf-md--meta-node (list :meta meta) env)))
             (node (when hero
                     (etaf-node 'box (list :key 'etaf-md-hero :width 'stretch)
                                (list hero)))))
        (plist-put session :hero-cache (cons meta (cons env node)))
        node))))

(defun etaf-md--memoized-footnotes (session footnotes env)
  "Return memoized footnotes column for FOOTNOTES and ENV, or nil."
  (let* ((fn-env
          (if (and footnotes
                   (cl-some (lambda (fn)
                              (cl-some #'etaf-md--block-needs-width-p
                                       (plist-get fn :children)))
                            footnotes))
              (etaf-md--env session)
            env))
         (cached (plist-get session :footnotes-cache)))
    (if (and cached (equal (car cached) footnotes) (eq (cadr cached) fn-env))
        (cddr cached)
      (let ((node (when footnotes
                    (etaf-node 'column
                               (list :width 'stretch :cross-align 'center
                                     :item-gap '(lh 0))
                               (append
                                (list (etaf-md--spacer)
                                      (etaf-md--divider "脚注")
                                      (etaf-md--spacer))
                                (etaf-doc-markdown-view-blocks
                                 footnotes (etaf-md--card-env
                                            session fn-env 'footnotes)))))))
        (plist-put session :footnotes-cache (cons footnotes (cons fn-env node)))
        node))))

(defun etaf-md--link-preview-card (session preview env)
  "Return the floating `etaf-dialog' peek view for active PREVIEW in SESSION."
  (let* ((title (or (plist-get preview :title) "预览"))
         (kind (plist-get preview :kind))
         (body (or (plist-get preview :body) ""))
         (open-fn (plist-get preview :on-open))
         (muted (etaf-md--env-color env :muted))
         (close-fn (lambda () (etaf-md--write session :link-preview nil))))
    (etaf-node
     'etaf-dialog
     (list :open t
           :title (if kind (format "%s · %s" title kind) title)
           :width '(ch 60)
           :compact t
           :close-label "关闭"
           :on-close close-fn
           :keys (list (list "K" close-fn "关闭链接预览")))
     (delq nil
           (list
            (etaf-node 'box (list :width 'stretch :max-height '(lh 8)
                                  :overflow 'scroll :wrap-mode 'word)
                       (list (etaf-node 'text (list :color muted) (list body))))
            (when (functionp open-fn)
              (etaf-node 'flex (list :width 'stretch :padding-top '(lh 1))
                         (list
                          (etaf-node 'etaf-button
                                     (list :label "打开目标 →"
                                           :variant 'primary
                                           :on-press
                                           (lambda ()
                                             (etaf-md--write session :link-preview nil)
                                             (funcall open-fn)))
                                     nil)))))))))

(defun etaf-md--lightbox-view (session lightbox)
  "Return `etaf-media-viewer' overlay View for active LIGHTBOX in SESSION."
  (let* ((items (plist-get lightbox :items))
         (count (length items))
         (idx (min (max 0 (or (plist-get lightbox :index) 0)) (max 0 (1- count))))
         (current (nth idx items)))
    (when current
      (let* ((src (plist-get current :src))
             (kind (or (plist-get current :kind) (etaf-media-kind src) 'image))
             (caption (plist-get current :caption))
             (size (or (plist-get current :source-size)
                       (and (file-readable-p src) (etaf-md--image-pixels src))))
             (loop-p (plist-get current :loop)))
        (etaf-node
         'etaf-media-viewer
         (append
          (list :open t
                :kind kind
                :src src
                :title (or caption
                           (if (etaf-doc-cache-http-url-p src)
                               src
                             (file-name-nondirectory src)))
                :subtitle (when (> count 1) (format "%d / %d" (1+ idx) count))
                :caption caption
                :on-close (lambda () (etaf-md--write session :lightbox nil))
                :on-previous (when (> count 1)
                               (lambda ()
                                 (etaf-md--write
                                  session :lightbox
                                  (list :items items :index (mod (1- idx) count)))))
                :on-next (when (> count 1)
                           (lambda ()
                             (etaf-md--write
                              session :lightbox
                              (list :items items :index (mod (1+ idx) count))))))
           (when size (list :source-size size))
           (when-let* ((dur (plist-get current :duration)))
             (list :duration dur))
           (when-let* ((sp (plist-get lightbox :start-position)))
             (list :start-position sp))
          (when (and (eq kind 'video) (display-graphic-p) (not noninteractive))
            (list :audio (not (plist-get current :muted))))
          (when (and (eq kind 'video) (locate-library "etaf-video-player"))
            (list :on-open-player
                  (lambda (media-src pos)
                    (etaf-md--write session :lightbox nil)
                    (let ((frame (selected-frame)))
                      (while (and (frame-live-p frame) (frame-parent frame))
                        (setq frame (frame-parent frame)))
                      (when (and (frame-live-p frame) (not (eq frame (selected-frame))))
                        (if (display-graphic-p)
                            (select-frame-set-input-focus frame)
                          (select-frame frame))))
                    (require 'etaf-video-player nil t)
                    (when (fboundp 'etaf-video-player-open)
                      (let ((target
                             (if (and (numberp pos) (> pos 0.25) (stringp media-src))
                                 (list (if (string-match-p "\\`https?://" (downcase media-src))
                                           :url
                                         :file)
                                       media-src
                                       :start (float pos))
                               media-src)))
                        (etaf-video-player-open target))))))
          (when (or loop-p (eq kind 'animation)) (list :loop t)))
         nil)))))

(etaf-define-component etaf-md--overlay-layer (&key session env)
  "Isolated overlay host subscribing to `:link-preview' and `:lightbox'.
Keeps opening, closing and gallery navigation in `etaf-media-viewer' from
re-rendering the enclosing Markdown document."
  :render
  (let* ((preview (etaf-md--read session :link-preview))
         (lightbox (etaf-md--read session :lightbox))
         (children (delq nil
                         (list (when preview
                                 (etaf-md--link-preview-card session preview env))
                               (when lightbox
                                 (etaf-md--lightbox-view session lightbox))))))
    (when children
      (etaf-node 'fragment nil children))))

(defun etaf-md--measured-column (width cell-width views &optional key)
  "Return a centered column of VIEWS capped at WIDTH cells.
CELL-WIDTH is the canvas cell those columns resolve against.  Combining the
`:max-width' measure with the stacked column eliminates redundant wrapper boxes
across every prose run."
  (etaf-node 'column
             (append (when key (list :key key))
                     (list :width 'stretch
                           :max-width (list 'px (* width cell-width))
                           :cross-align 'center
                           :item-gap '(lh 0)))
             views))

(defun etaf-md--group-body-views (items block-views width cell-width)
  "Group consecutive prose blocks under shared measured columns.
Wide blocks (tables and display figures) stay directly in the centered body
column so they can break out across wide viewports while prose blocks share
coarse `:max-width' columns that update without waking prose Components."
  (if (null items)
      (when block-views
        (list (etaf-md--measured-column width cell-width block-views
                                        'etaf-md-run-default)))
    (let ((out nil)
          (run nil)
          (run-key nil))
      (cl-labels
          ((flush-run ()
             (when run
               (push (etaf-md--measured-column
                      width cell-width (nreverse run)
                      (format "etaf-md-run-%s" run-key))
                     out)
               (setq run nil run-key nil))))
        (dolist (item items)
          (pcase-let ((`(,slot ,wide-p ,view) item))
            (if wide-p
                (progn
                  (flush-run)
                  (push view out))
              (unless run-key (setq run-key slot))
              (push view run))))
        (flush-run))
      (nreverse out))))

(defun etaf-md--view-document (session structure env)
  "Return the reading View of SESSION's page STRUCTURE rendered in ENV.
STRUCTURE is a plist with `:meta', `:leading', `:items', `:views' and
`:footnotes'.  Every top-level block carries a stable `:key' on its outer box,
and hero, leading blank spacer and footnotes are keyed and memoized so
unrelated block edits never create spurious damage outside the edited block."
  (let* ((width (etaf-md--read session :width))
         (background (plist-get env :background))
         (meta (plist-get structure :meta))
         (leading (or (plist-get structure :leading) 0))
         (items (plist-get structure :items))
         (block-views (plist-get structure :views))
         (footnotes (plist-get structure :footnotes))
         (cell-width (or (plist-get (ignore-errors (etaf-display-metrics)) :char-width)
                         (frame-char-width)))
         (hero-box (etaf-md--memoized-hero session meta env))
         (leading-box
          (cond
           ((and (null block-views) (null hero-box))
            (etaf-node 'box
                       (list :key 'etaf-md-leading-blanks :width 'stretch
                             :height (list 'lh (max 1 leading)))
                       (list (etaf-node 'text nil (list " ")))))
           ((> leading 0)
            (etaf-node 'box
                       (list :key 'etaf-md-leading-blanks :width 'stretch
                             :height (list 'lh leading))
                       nil))))
         (chrome-views (append (when hero-box (list hero-box))
                               (when leading-box (list leading-box))))
         (fn-view (etaf-md--memoized-footnotes session footnotes env))
         (body-children (etaf-md--group-body-views items block-views width cell-width))
         (page-children
          (append
           (when chrome-views
             (list (etaf-md--measured-column width cell-width chrome-views
                                             'etaf-md-chrome)))
           (list (etaf-node 'column
                            (list :key 'etaf-md-body
                                  :width 'stretch
                                  :cross-align 'center
                                  :item-gap '(lh 0))
                            body-children))
           (when fn-view
             (list (etaf-md--measured-view width cell-width
                                           fn-view
                                           'etaf-md-footnotes)))))
         (overlay-layer
          (etaf-node 'etaf-md--overlay-layer
                     (list :key 'etaf-md-overlays
                           :session session
                           :env env)
                     nil))
         (reading-column
          (etaf-node 'column
                     (list :width 'stretch
                           :cross-align 'center
                           :padding (list (list 'lh 1)
                                          (list 'ch etaf-md--measure-gutter))
                           :item-gap '(lh 0)
                           :color (etaf-md--env-color env :ink))
                     page-children))
         (help-text "上下方向键按行滚动；TAB 切换链接与控件，RET 激活；T 开关目录侧窗，S 开关遮罩，K 预览光标处链接，? 查看快捷键；改键请定制 etaf-md-keys。"))
    (etaf-node 'column
               (append (list :width '(vw 100) :cross-align 'center
                             :aria-label "Markdown 预览"
                             :help help-text)
                       (when (plist-get session :standalone)
                         (list :on-direction
                               (lambda (direction)
                                 (pcase direction
                                   ('down
                                    (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                                      (etaf-scroll-viewport rt 1))
                                    'handled)
                                   ('up
                                    (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                                      (etaf-scroll-viewport rt -1))
                                    'handled)
                                   (_ 'release)))))
                       (when background
                         (list :background-color background)))
               (list reading-column overlay-layer))))

(provide 'etaf-md-views)
;;; etaf-md-views.el ends here
