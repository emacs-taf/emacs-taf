;;; etaf-md-media.el --- Image, video, table-cell media and lightbox views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Media rendering layer for `etaf-md': inline image chips, fitted pictures,
;; `etaf-media-card' poster/video cards, table-cell images and `etaf-media-viewer'
;; lightbox overlay views.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-doc)
(require 'etaf-md-cache)
(require 'etaf-md-theme)

(declare-function etaf-md--read "etaf-md-model" (session key))
(declare-function etaf-md--write "etaf-md-model" (session key value))
(declare-function etaf-md--page-widths "etaf-md-views" (session width))

(defcustom etaf-md-media-max-rows 34
  "Maximum character-row height for a standalone media card.
Large enough for high-resolution 16:9, 3:2 and 4:3 images and videos to fill
the full reading column width, while tall portrait frames still stay bounded."
  :type 'natnum
  :group 'etaf-md)

(defcustom etaf-md-table-image-max-rows 16
  "Maximum character-row height for an image rendered inside a table cell.
Keeps tall portrait images legible while preserving multi-row table density."
  :type 'natnum
  :group 'etaf-md)

(defun etaf-md--activate-media (env kind path fallback)
  "Activate media PATH of KIND in ENV, falling back to FALLBACK."
  (let ((handler (plist-get env :open-media)))
    (unless (and handler (funcall handler kind path))
      (funcall fallback))))

(defun etaf-md--media-kind (path &optional declared-kind)
  "Return `image', `animation', `video' or `audio' for PATH via `etaf-media'."
  (etaf-media-kind path declared-kind))

(defun etaf-md--remote-url-p (url)
  "Return non-nil when URL names a remote resource (not local or `file://')."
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
  "Return the grid URL would need as a plain picture, or nil."
  (let* ((remote (etaf-md--remote-url-p url))
         (path (if remote
                   (etaf-md-cache-image-path url)
                 (etaf-md--absolute-media url env))))
    (when (and path (file-exists-p path)
               (memq (etaf-md--media-kind path) '(image animation)))
      (etaf-md--media-grid-fit path max-columns max-rows))))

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
                                     (let ((lb (plist-get env :open-lightbox))
                                           (open-file (plist-get env :open-file)))
                                       (unless (and (functionp lb)
                                                    (funcall lb target alt kind))
                                         (if (and (not remote)
                                                  (functionp open-file))
                                             (funcall open-file target)
                                           (funcall (plist-get env :open-url) url))))))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (format " 🖼 %s " alt)))))

(defun etaf-md--media-picture (url env max-columns max-rows)
  "Return URL drawn as a plain picture for ENV inside MAX bounds."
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

(defun etaf-md--media-card-callbacks (env media-kind target path exists
                                          remote cached-remote url alt loop-opt video-key)
  "Build activation callback plist for `etaf-md--media-card'."
  (let* ((open-viewer-at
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
    (list :on-open-viewer (lambda () (funcall open-viewer-at nil))
          :on-open-viewer-at open-viewer-at
          :on-open-external open-external
          :on-toggle-play on-toggle-play)))

(defun etaf-md--media-card (url alt env &optional declared-kind declared-width declared-height media-opts)
  "Return an `etaf-media-card' View for URL with ALT in ENV."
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
         (cbs (etaf-md--media-card-callbacks
               env media-kind target path exists remote cached-remote
               url alt loop-opt video-key)))
    (etaf-node
     'etaf-media-card
     (append
      (list :src source :kind media-kind :alt alt
            :max-columns columns :max-rows etaf-md-media-max-rows
            :exists exists :playable playable
            :loop loop-opt :muted muted-opt :playing video-playing
            :on-open-viewer (plist-get cbs :on-open-viewer)
            :on-open-viewer-at (plist-get cbs :on-open-viewer-at)
            :on-open-external (plist-get cbs :on-open-external))
      (when size (list :source-size size))
      (when duration (list :duration duration))
      (when poster (list :poster poster))
      (when declared-width (list :width declared-width))
      (when declared-height (list :height declared-height))
      (when video-handle (list :handle video-handle))
      (when-let* ((tp (plist-get cbs :on-toggle-play)))
        (list :on-toggle-play tp)))
     nil)))

(defun etaf-md--caption-view (text env)
  "Return a caption View for TEXT in ENV."
  (etaf-node 'text
             (list :color (etaf-md--env-color env :muted))
             (list text)))

(defun etaf-md--table-image-view (node env)
  "Return the View of image NODE fitted inside its table cell in ENV."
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
                   (list :width 'stretch :cross-align cross
                         :margin '((lh 1) (ch 0)) :item-gap '(lh 0))
                   (list
                    (etaf-node 'image
                               (list :src path :columns (car grid) :rows (cdr grid)
                                     :adapter 'auto :on-press open
                                     :role (if href 'link 'button)
                                     :tab-index 0 :pointer 'hand
                                     :help-echo (if href
                                                    (format "%s → %s" label href)
                                                  (format "%s（按 RET 放大/打开）" label)))
                               nil)))))))

(defun etaf-md--render-media (kind node env)
  "Return the media View for NODE of KIND in ENV."
  (pcase kind
    ('inline-image (etaf-md--inline-image-view node env))
    ('table-image (etaf-md--table-image-view node env))
    (_ (etaf-md--media-card (plist-get node :url)
                            (plist-get node :alt)
                            env kind
                            (plist-get node :width)
                            (plist-get node :height)
                            node))))

(defun etaf-md--lightbox-open-player (session)
  "Return `:on-open-player' callback for video lightbox in SESSION."
  (lambda (media-src pos)
    (etaf-md--write session :lightbox nil)
    (let ((frame (selected-frame)))
      (while (and (frame-live-p frame) (frame-parent frame))
        (setq frame (frame-parent frame)))
      (when (and (frame-live-p frame) (not (eq frame (selected-frame))))
        (if (plist-get (etaf-display-capabilities frame) :graphic)
            (select-frame-set-input-focus frame)
          (select-frame frame))))
    (when (functionp etaf-media-open-video-function)
      (let ((target
             (if (and (numberp pos) (> pos 0.25) (stringp media-src))
                 (list (if (string-match-p "\\`https?://" (downcase media-src))
                           :url
                         :file)
                       media-src
                       :start (float pos))
               media-src)))
        (funcall etaf-media-open-video-function target)))))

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
          (list :open t :kind kind :src src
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
          (when (and (eq kind 'video)
                     (plist-get (etaf-display-capabilities) :pixel-stream)
                     (not noninteractive))
            (list :audio (not (plist-get current :muted))))
          (when (and (eq kind 'video) (functionp etaf-media-open-video-function))
            (list :on-open-player (etaf-md--lightbox-open-player session)))
          (when (or loop-p (eq kind 'animation)) (list :loop t)))
         nil)))))

(provide 'etaf-md-media)
;;; etaf-md-media.el ends here
