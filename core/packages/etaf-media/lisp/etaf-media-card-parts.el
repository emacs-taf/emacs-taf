;;; etaf-media-card-parts.el --- Sub-components and frame helpers for etaf-media-card -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Frame border/padding metrics, SVG video poster compositing, icon/dock
;; buttons, isolated leaf footer/dock/audio sub-components, and missing-media
;; placeholder builder for `etaf-media-card'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)

(defcustom etaf-media-card-frame-padding 2
  "Default symmetrical pixel gap between a 1px media frame border and its media.
Applies uniformly to framed static images, animated GIF/WebP and video posters
inside `etaf-media-card'.  Per-instance `:frame-padding' overrides this default."
  :type 'natnum
  :group 'etaf)

(defcustom etaf-media-card-audio-padding '((px 8) (ch 2))
  "Default Ebox `:padding' spec for inline audio cards in `etaf-media-card'.
Inner card column width is derived automatically from its horizontal padding."
  :type 'sexp
  :group 'etaf)

(defconst etaf-media-card--default-max-columns 88
  "Default horizontal cell cap for `etaf-media-card'.")

(defconst etaf-media-card--default-max-rows 34
  "Default vertical cell cap for `etaf-media-card'.")

(defconst etaf-media-card--border-px 1
  "Native Ebox 1px hairline border width for framed media cards.")

(defconst etaf-media-card--missing-padding '((lh 0) (ch 1))
  "Ebox `:padding' spec for missing or uncached media placeholder cards.")

(defconst etaf-media-card--dock-colors
  '(:bg "#12161E" :fg "#F1F5F9" :muted "#94A3B8" :control "#CBD5E1"
    :hover "#232B3A" :track "#2B3445")
  "Dark player dock palette shared across embedded video players.")

(defconst etaf-media-card--raster-mimes
  '(("png" . "image/png")
    ("jpg" . "image/jpeg")
    ("jpeg" . "image/jpeg")
    ("webp" . "image/webp")
    ("gif" . "image/gif"))
  "Raster image MIME types eligible for SVG poster compositing.")

(defvar etaf-media-card--b64-cache (make-hash-table :test #'equal)
  "Bounded cache mapping (PATH . MTIME) to (MIME . BASE64-DATA).")

(defvar etaf-media-card--poster-cache (make-hash-table :test #'equal)
  "Bounded cache of composited SVG video poster image descriptors.")

(defun etaf-media-card--dock-color (key)
  "Return embedded video dock palette color for KEY."
  (plist-get etaf-media-card--dock-colors key))

(defun etaf-media-card--fit-grid (pixels max-columns max-rows width height &optional kind)
  "Fit PIXELS into MAX-COLUMNS by MAX-ROWS honoring optional WIDTH/HEIGHT px."
  (let* ((max-c (max 4 (or max-columns etaf-media-card--default-max-columns)))
         (max-r (max 2 (or max-rows etaf-media-card--default-max-rows)))
         (eff-pixels (or pixels
                         (when (and (eq kind 'video) (null width) (null height))
                           (cons 1280 720)))))
    (etaf-media-fit-grid eff-pixels max-c max-r
                         :declared-width width :declared-height height)))

(defun etaf-media-card--frame-metrics ()
  "Return (CHAR-WIDTH LINE-HEIGHT FONT-DESCENT) for the current canvas."
  (let* ((m (etaf-media--display-metrics))
         (raw-lh (and m (plist-get m :line-height)))
         (graphic-metrics (and (integerp raw-lh) (>= raw-lh 10)))
         (cell (etaf-canvas-cell))
         (cw (max 1 (if graphic-metrics (or (plist-get m :char-width) 8) (car cell))))
         (lh (max 10 (if graphic-metrics raw-lh (max 10 (cdr cell)))))
         (asc (if graphic-metrics (or (plist-get m :ascent) 82) 82))
         (fa (floor (* lh asc) 100))
         (fd (max 1 (- lh fa))))
    (list cw lh fd)))

(defun etaf-media-card--resolve-frame-padding (frame-padding &optional _metrics)
  "Resolve non-negative pixel gap from FRAME-PADDING or the default option."
  (let ((raw (if (null frame-padding) etaf-media-card-frame-padding frame-padding)))
    (if (and (integerp raw) (>= raw 0)) raw 0)))

(defun etaf-media-card--zero-row-inset-p (gap-px &optional metrics)
  "Return non-nil when GAP-PX fits inside font descent with zero extra rows."
  (let* ((fd (nth 2 (or metrics (etaf-media-card--frame-metrics))))
         (max-gap (max 0 (- fd etaf-media-card--border-px))))
    (<= (max 0 gap-px) max-gap)))

(defun etaf-media-card--frame-inset (gap-px &optional metrics)
  "Return (TOP . BOTTOM) zero-raise image inset when GAP-PX fits, else nil."
  (when (etaf-media-card--zero-row-inset-p gap-px metrics)
    (let ((in (+ etaf-media-card--border-px (max 0 gap-px))))
      (cons in in))))

(defun etaf-media-card--frame-chrome-cols (gap-px &optional metrics)
  "Return horizontal columns consumed by a 1px frame plus GAP-PX padding."
  (let* ((cw (car (or metrics (etaf-media-card--frame-metrics))))
         (total-px (* 2 (+ etaf-media-card--border-px (max 0 gap-px)))))
    (max 1 (ceiling (/ (float total-px) cw)))))

(defun etaf-media-card--padding-h-cols (padding &optional metrics)
  "Return single-side horizontal cell width of Ebox PADDING spec."
  (let* ((cw (car (or metrics (etaf-media-card--frame-metrics))))
         (spec (cond
                ((and (consp padding) (consp (car padding)))
                 (or (nth 1 padding) (car padding)))
                ((consp padding) padding)
                (t nil))))
    (pcase spec
      (`(ch ,n) (if (numberp n) (max 0 (ceiling n)) 0))
      (`(px ,n) (if (numberp n) (max 0 (ceiling (/ (float n) cw))) 0))
      (_ 0))))

(defun etaf-media-card--box-chrome-cols (padding &optional metrics)
  "Return total horizontal cell chrome (2 * horizontal PADDING + 2 border cols)."
  (+ (* 2 (etaf-media-card--padding-h-cols padding metrics)) 2))

(defun etaf-media-card--wrap-frame
    (inner-node bordered compact &optional box-attrs bg tty-border padding frame-gap inset-mode)
  "Wrap INNER-NODE in a crisp 1px straight 90-degree native Ebox border."
  (let* ((border-tok (etaf-media--style-token :ui-border))
         (border-val (etaf-media--style-border border-tok))
         (gap-px (if (and (integerp frame-gap) (>= frame-gap 0))
                     frame-gap
                   (etaf-media-card--resolve-frame-padding frame-gap)))
         (draw-border (and bordered (not compact)
                           (or (plist-get (etaf-display-capabilities) :graphic) tty-border))))
    (etaf-node
     'box
     (append
      (when draw-border
        (list :border border-val
              :padding (or padding
                           (cond
                            (inset-mode (list '(lh 0) (list 'px gap-px)))
                            ((> gap-px 0) (list (list 'px gap-px) (list 'px gap-px)))
                            (t '((lh 0) (px 0)))))))
      (when bg (list :background-color bg))
      box-attrs)
     (list inner-node))))

(defun etaf-media-card--resolve-hex (token fallback)
  "Resolve Theme TOKEN or color string to a hex color, else FALLBACK."
  (let ((val (if (etaf-theme-token-p token)
                 (let ((pal (etaf-media--current-theme-plist)))
                   (etaf-media--resolve-theme-token pal token))
               token)))
    (if (and (stringp val) (string-prefix-p "#" val)) val fallback)))

(defun etaf-media-card--hover-props (hovered focused)
  "Build `:on-hover' and focus event props updating HOVERED and FOCUSED refs."
  (list :on-hover (lambda (h)
                    (let ((val (and h t)))
                      (unless (eq val (and (etaf-value hovered) t))
                        (etaf-set-value hovered val))))
        :on-focus-enter (lambda ()
                          (unless (etaf-value focused)
                            (etaf-set-value focused t)))
        :on-focus-leave (lambda ()
                          (when (etaf-value focused)
                            (etaf-set-value focused nil)))))

(defun etaf-media-card--sync-probe
    (src kind exists playable source-size probe-ref mounted-box buffer)
  "Probe media metadata and kind outside `:render' into PROBE-REF."
  (let* ((explicit-kind (memq kind '(image animation video audio)))
         (skip-probe (and explicit-kind
                          (not (eq exists :auto))
                          (not (eq playable :auto))
                          (or source-size (eq kind 'audio))))
         (kind-only (and (not explicit-kind)
                         (not (eq exists :auto))
                         (not (eq playable :auto))
                         source-size))
         (res (cond
               ((or skip-probe (not (stringp src))) nil)
               (kind-only (list :kind (etaf-media-kind src)))
               (t (etaf-media--probe-async
                   src (unless (eq kind 'auto) kind)
                   (lambda (full)
                     (when (and (car mounted-box) (buffer-live-p buffer))
                       (etaf-set-value probe-ref full))))))))
    (unless (equal res (etaf-value probe-ref))
      (etaf-set-value probe-ref res))))

(defun etaf-media-card--sync-video-poster
    (local-path eff-exists poster poster-path-ref mounted-box buffer)
  "Resolve explicit `:poster' or extract async first-frame poster for video."
  (let* ((explicit-poster
          (and (stringp poster) (not (string-empty-p poster))
               (let ((lp (etaf-media--local-path poster)))
                 (and lp (file-readable-p lp) lp))))
         (p-path
          (or explicit-poster
              (when (and eff-exists local-path)
                (etaf-media-probe--video-poster
                 local-path
                 (lambda (out)
                   (when (and (car mounted-box) (buffer-live-p buffer))
                     (etaf-set-value poster-path-ref out))))))))
    (unless (equal p-path (etaf-value poster-path-ref))
      (etaf-set-value poster-path-ref p-path))))

(defun etaf-media-card--icon-btn (icon help on-press &optional color hover-bg width controls)
  "Render one compact single-row icon control button."
  (let* ((w (or width 3))
         (fg (or color (etaf-media--style-token :ui-muted-fg)))
         (icon-fg (etaf-media-card--resolve-hex fg "#9CA3AF"))
         (hbg (or hover-bg (etaf-media--style-token :ui-panel-hover-bg))))
    (etaf-node
     'box
     (list :width (list 'ch w) :height '(lh 1) :flex-shrink 0
           :text-align 'center :overflow 'hidden :wrap-mode 'none
           :color fg :hover-style (list :background-color hbg)
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label help :help-echo help :on-press on-press)
     (list (etaf-node 'etaf-media--icon
                      (list :name icon :set 'svg :size 0.88 :min-width w
                            :color icon-fg :controls controls)
                      nil)))))

(defun etaf-media-card--dock-btn (icon help on-press &optional width controls)
  "Render one dark-dock icon control with subtle hover highlight."
  (let ((w (or width 3))
        (fg (etaf-media-card--dock-color :control))
        (hbg (etaf-media-card--dock-color :hover)))
    (etaf-node
     'box
     (list :width (list 'ch w) :height '(lh 1) :flex-shrink 0
           :text-align 'center :overflow 'hidden :wrap-mode 'none
           :color fg :hover-style (list :background-color hbg)
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label help :help-echo help :on-press on-press)
     (list (etaf-node 'etaf-media--icon
                      (list :name icon :set 'svg :size 0.88 :min-width w
                            :color fg :controls controls)
                      nil)))))

(defun etaf-media-card--dock-text-btn (label help on-press &optional width)
  "Render one compact dark-dock text control such as speed `1x'."
  (let ((w (or width 5))
        (fg (etaf-media-card--dock-color :control))
        (hbg (etaf-media-card--dock-color :hover)))
    (etaf-node
     'box
     (list :width (list 'ch w) :height '(lh 1) :flex-shrink 0
           :text-align 'center :overflow 'hidden :wrap-mode 'none
           :color fg :hover-style (list :background-color hbg)
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label help :help-echo help :on-press on-press)
     (list (etaf-node 'text nil (list label))))))

(defun etaf-media-card--svg-escape (text)
  "Escape TEXT for safe embedding inside SVG XML text nodes."
  (let ((s (or text "")))
    (setq s (replace-regexp-in-string "&" "&amp;" s t t))
    (setq s (replace-regexp-in-string "<" "&lt;" s t t))
    (setq s (replace-regexp-in-string ">" "&gt;" s t t))
    s))

(defun etaf-media-card--raster-b64 (path)
  "Return cached (MIME . BASE64) for raster image PATH, or nil."
  (when (and (stringp path) (file-readable-p path) (not (file-directory-p path)))
    (when-let* ((ext (etaf-media--source-extension path))
                (mime (cdr (assoc ext etaf-media-card--raster-mimes)))
                (attrs (file-attributes path))
                (size (file-attribute-size attrs))
                ((and (integerp size) (> size 0) (<= size (* 1536 1024)))))
      (let* ((mtime (file-attribute-modification-time attrs))
             (key (cons path mtime))
             (cached (gethash key etaf-media-card--b64-cache)))
        (or cached
            (progn
              (when (>= (hash-table-count etaf-media-card--b64-cache) 64)
                (clrhash etaf-media-card--b64-cache))
              (let ((data (with-temp-buffer
                            (set-buffer-multibyte nil)
                            (insert-file-contents-literally path)
                            (base64-encode-region (point-min) (point-max) t)
                            (buffer-string))))
                (puthash key (cons mime data) etaf-media-card--b64-cache))))))))

(defun etaf-media-card--poster-svg-markup (w h b64 dur-label)
  "Build SVG XML string of W by H pixels with optional B64 backdrop and DUR-LABEL."
  (let* ((cx (/ w 2.0))
         (cy (/ h 2.0))
         (r (max 18.0 (min 28.0 (* (min w h) 0.15))))
         (tri-x1 (- cx (* r 0.28)))
         (tri-x2 (+ cx (* r 0.44)))
         (tri-y1 (- cy (* r 0.40)))
         (tri-y2 (+ cy (* r 0.40)))
         (bg-layer
          (if b64
              (format "<image x='0' y='0' width='%d' height='%d' preserveAspectRatio='xMidYMid slice' href='data:%s;base64,%s'/>"
                      w h (car b64) (cdr b64))
            (concat
             "<defs><radialGradient id='g' cx='50%' cy='42%' r='68%'>"
             "<stop offset='0%' stop-color='#222C40'/>"
             "<stop offset='100%' stop-color='#0E121B'/>"
             "</radialGradient></defs>"
             (format "<rect width='%d' height='%d' fill='url(#g)'/>" w h))))
         (vignette
          (concat
           "<defs><linearGradient id='v' x1='0' y1='0' x2='0' y2='1'>"
           "<stop offset='60%' stop-color='#0A0D12' stop-opacity='0'/>"
           "<stop offset='100%' stop-color='#0A0D12' stop-opacity='0.52'/>"
           "</linearGradient></defs>"
           (format "<rect width='%d' height='%d' fill='url(#v)'/>" w h)))
         (pill
          (when dur-label
            (let* ((pw (max 44 (+ 16 (* (length dur-label) 7))))
                   (ph 20)
                   (px (- w pw 10))
                   (py (- h ph 10)))
              (format
               "<rect x='%d' y='%d' width='%d' height='%d' rx='5' fill='#0B0E14' fill-opacity='0.78'/><text x='%d' y='%d' text-anchor='middle' dominant-baseline='central' font-family='ui-monospace,Menlo,monospace' font-size='11' font-weight='600' fill='#F1F5F9'>%s</text>"
               px py pw ph (+ px (/ pw 2)) (+ py (/ ph 2) 1)
               (etaf-media-card--svg-escape dur-label))))))
    (concat
     (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>"
             w h w h)
     bg-layer vignette
     (format "<circle cx='%.1f' cy='%.1f' r='%.1f' fill='#0E1116' fill-opacity='0.72' stroke='rgba(255,255,255,0.36)' stroke-width='1.5'/>"
             cx cy r)
     (format "<polygon points='%.1f,%.1f %.1f,%.1f %.1f,%.1f' fill='#FFFFFF'/>"
             tri-x1 tri-y1 tri-x2 cy tri-x1 tri-y2)
     (or pill "")
     "</svg>")))

(defun etaf-media-card--poster-svg (poster-path cols rows duration remote)
  "Return an immutable cached SVG image descriptor for a video poster."
  (when (plist-get (etaf-display-capabilities) :svg)
    (let* ((cell (etaf-canvas-cell))
           (w (max 96 (* (max 1 cols) (max 1 (car cell)))))
           (h (max 54 (* (max 1 rows) (max 1 (cdr cell)))))
           (b64 (and poster-path (etaf-media-card--raster-b64 poster-path)))
           (mtime (and poster-path b64
                       (file-attribute-modification-time (file-attributes poster-path))))
           (dur-label (cond
                       ((and (numberp duration) (> duration 0))
                        (etaf-media--clock duration))
                       (remote "STREAM")
                       (t nil)))
           (key (list poster-path mtime w h dur-label (and remote t)))
           (cached (gethash key etaf-media-card--poster-cache)))
      (or cached
          (when (or b64 (not poster-path))
            (when (>= (hash-table-count etaf-media-card--poster-cache) 64)
              (clrhash etaf-media-card--poster-cache))
            (puthash key
                     (create-image (etaf-media-card--poster-svg-markup w h b64 dur-label)
                                   'svg t :scale 1)
                     etaf-media-card--poster-cache))))))

(defun etaf-media-card--label (caption alt src)
  "Return human-readable label for a media card."
  (or (and (stringp caption) (not (string-empty-p caption)) caption)
      (and (stringp alt) (not (string-empty-p alt)) alt)
      (and (stringp src)
           (if (etaf-media--remote-url-p src) src (file-name-nondirectory src)))
      "媒体"))

(defun etaf-media-card--missing-view
    (src eff-kind label max-columns card-metrics open-external &optional controls)
  "Render missing or uncached placeholder card node."
  (let* ((muted-fg (etaf-media--style-token :ui-muted-fg))
         (short-src (when (stringp src)
                      (if (etaf-media--remote-url-p src)
                          src
                        (file-name-nondirectory src))))
         (miss-chrome (etaf-media-card--box-chrome-cols
                       etaf-media-card--missing-padding card-metrics))
         (miss-inner-cols (max 20 (min (max 20 (- max-columns miss-chrome)) 70)))
         (miss-row
          (etaf-node
           'flex
           (list :width (list 'ch miss-inner-cols) :height '(lh 1)
                 :align-items 'center :column-gap '(ch 1))
           (delq nil
                 (list
                  (etaf-node 'etaf-media--icon
                             (list :name (pcase eff-kind
                                           ('video 'video)
                                           ('audio 'music)
                                           (_ 'image))
                                   :set 'svg :size 0.85 :min-width 2
                                   :color (etaf-media-card--resolve-hex muted-fg "#9CA3AF")
                                   :controls controls)
                             nil)
                  (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                        :min-width '(ch 0) :height '(lh 1)
                                        :overflow 'hidden :wrap-mode 'none)
                             (list (etaf-node 'text (list :color muted-fg) (list label))))
                  (when (and short-src (not (equal short-src label)))
                    (etaf-node 'box (list :flex-shrink 0 :height '(lh 1))
                               (list (etaf-node 'text (list :color muted-fg)
                                                (list (format "缺失 · %s" short-src)))))))))))
    (etaf-node
     'column
     (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
     (list
      (etaf-media-card--wrap-frame
       miss-row t nil
       (when open-external
         (list :on-press open-external :role 'button :tab-index 0 :pointer 'hand
               :help-echo (format "%s（按 RET 打开）" (or src label))))
       (etaf-media--style-token :ui-panel-bg) t etaf-media-card--missing-padding)))))

;;;; Isolated hover/control leaf Components

(etaf-define-component etaf-media-card--image-footer
    (&key hovered-ref focused-ref width is-compact caption dim-label open-viewer controls)
  "Isolated 1-row image caption bar that reveals dimensions and expand on hover."
  :render
  (let* ((show (or (and hovered-ref (etaf-value hovered-ref))
                   (and focused-ref (etaf-value focused-ref))))
         (muted-fg (etaf-media--style-token :ui-muted-fg)))
    (etaf-node
     'flex
     (list :width (if is-compact 'max-content width) :height '(lh 1)
           :justify-content (if show 'space-between 'center)
           :align-items 'center :column-gap '(ch 1))
     (delq nil
           (list
            (etaf-node 'box
                       (list :flex-grow (if show 1 0)
                             :flex-basis (if show '(ch 0) 'auto)
                             :min-width '(ch 0) :height '(lh 1)
                             :overflow 'hidden :wrap-mode 'none)
                       (list (etaf-node 'text (list :color muted-fg)
                                        (list (or caption "")))))
            (when (and show dim-label)
              (etaf-node 'box (list :flex-shrink 0 :height '(lh 1))
                         (list (etaf-node 'text (list :color muted-fg)
                                          (list dim-label)))))
            (when (and show open-viewer)
              (etaf-media-card--icon-btn
               'expand "放大查看 (RET)" open-viewer nil nil nil controls)))))))

(etaf-define-component etaf-media-card--anim-footer
    (&key hovered-ref focused-ref playing-ref width caption is-playing anim-comp
          toggle-play open-viewer controls)
  "Isolated 1-row GIF footer revealing play/pause and expand icons on hover."
  :render
  (let* ((cur-playing (if playing-ref (and (etaf-value playing-ref) t)
                        (and is-playing t)))
         (show (or (and hovered-ref (etaf-value hovered-ref))
                   (and focused-ref (etaf-value focused-ref))
                   (not cur-playing)))
         (muted-fg (etaf-media--style-token :ui-muted-fg))
         (accent-tok (etaf-media--style-token :ui-accent)))
    (etaf-node
     'flex
     (list :width width :height '(lh 1)
           :justify-content (if show 'space-between 'center)
           :align-items 'center :column-gap '(ch 1))
     (delq nil
           (list
            (etaf-node
             'flex
             (list :flex-grow (if show 1 0)
                   :flex-basis (if show '(ch 0) 'auto)
                   :min-width '(ch 0) :height '(lh 1)
                   :align-items 'center :column-gap '(ch 1) :overflow 'hidden)
             (list
              (etaf-node 'box
                         (list :flex-shrink 0 :height '(lh 1)
                               :padding '((lh 0) (ch 1))
                               :background-color (etaf-media--style-token :ui-panel-bg)
                               :color (if cur-playing accent-tok muted-fg))
                         (list (etaf-node 'text (list :font-weight 'bold)
                                          (list (if cur-playing "GIF" "GIF ⏸")))))
              (etaf-node 'box
                         (list :flex-grow (if show 1 0)
                               :flex-basis (if show '(ch 0) 'auto)
                               :min-width '(ch 0) :height '(lh 1)
                               :overflow 'hidden :wrap-mode 'none)
                         (list (etaf-node 'text (list :color muted-fg)
                                          (list (or caption "")))))))
            (when (and show anim-comp toggle-play)
              (etaf-media-card--icon-btn
               (if cur-playing 'pause 'play)
               (if cur-playing "暂停动图 (SPC)" "播放动图 (SPC)")
               toggle-play nil nil nil controls))
            (when (and show open-viewer)
              (etaf-media-card--icon-btn
               'expand "放大查看 (RET)" open-viewer nil nil nil controls)))))))

(etaf-define-component etaf-media-card--video-idle-footer
    (&key hovered-ref focused-ref width caption can-inline
          toggle-play open-viewer open-external controls)
  "Isolated 1-row resting video caption bar (no duplicate play or duration)."
  :render
  (let* ((show (or (and hovered-ref (etaf-value hovered-ref))
                   (and focused-ref (etaf-value focused-ref))))
         (muted-fg (etaf-media--style-token :ui-muted-fg)))
    (etaf-node
     'flex
     (list :width width :height '(lh 1)
           :justify-content (if show 'space-between 'center)
           :align-items 'center :column-gap '(ch 1))
     (delq nil
           (list
            (etaf-node 'box
                       (list :flex-grow (if show 1 0)
                             :flex-basis (if show '(ch 0) 'auto)
                             :min-width '(ch 0) :height '(lh 1)
                             :overflow 'hidden :wrap-mode 'none)
                       (list (etaf-node 'text (list :color muted-fg)
                                        (list (or caption "")))))
            (when (and show can-inline toggle-play)
              (etaf-media-card--icon-btn
               'play "页内播放 (SPC)" toggle-play nil nil nil controls))
            (when (and show can-inline open-viewer)
              (etaf-media-card--icon-btn
               'expand "弹窗放大播放 (RET / f)" open-viewer nil nil nil controls))
            (when (and show (not can-inline) open-external)
              (etaf-media-card--icon-btn
               'external-link "外部播放器打开 (RET)" open-external nil nil nil controls)))))))

(etaf-define-component etaf-media-card--video-dock
    (&key hovered-ref focused-ref paused-ref buffering-ref audio-ref speed-ref
          progress-ref clock-ref width
          toggle-play seek-to-pct toggle-mute cycle-speed open-viewer controls)
  "Isolated 1-row dark cinema control dock for an inline playing video."
  :render
  (let* ((is-paused (and paused-ref (etaf-value paused-ref) t))
         (is-buf (and buffering-ref (etaf-value buffering-ref) t))
         (show (or is-paused is-buf
                   (and hovered-ref (etaf-value hovered-ref))
                   (and focused-ref (etaf-value focused-ref))))
         (dock-bg (etaf-media-card--dock-color :bg))
         (dock-fg (etaf-media-card--dock-color :fg))
         (dock-muted (etaf-media-card--dock-color :muted))
         (dock-track (etaf-media-card--dock-color :track))
         (accent-tok (etaf-media--style-token :ui-accent)))
    (if show
        (etaf-node
         'flex
         (list :width width :height '(lh 1)
               :background-color dock-bg :color dock-fg
               :padding '((lh 0) (ch 1))
               :align-items 'center :column-gap '(ch 1))
         (delq nil
               (list
                (etaf-media-card--dock-btn
                 (if is-paused 'play 'pause)
                 (if is-paused "继续播放 (SPC)" "暂停 (SPC)")
                 toggle-play 3 controls)
                (etaf-node
                 'flex
                 (list :flex-grow 1 :flex-basis '(ch 0)
                       :min-width '(ch 6) :height '(lh 1))
                 (list (etaf-node 'etaf-media--scrubber
                                  (list :min 0 :max 100 :bar-height 32
                                        :value progress-ref :color accent-tok
                                        :track-color dock-track :label "视频进度"
                                        :controls controls
                                        :on-commit seek-to-pct)
                                  nil)))
                (etaf-node 'box
                           (list :width '(ch 13) :height '(lh 1)
                                 :text-align 'center :flex-shrink 0 :color dock-muted)
                           (list (etaf-view (text (expr (etaf-value clock-ref))))))
                (etaf-media-card--dock-btn
                 (if (and audio-ref (etaf-value audio-ref)) 'volume 'volume-mute)
                 "静音/声音 (m)" toggle-mute 3 controls)
                (etaf-media-card--dock-text-btn
                 (format "%gx" (if speed-ref (etaf-value speed-ref) 1))
                 "切换倍速" cycle-speed 5)
                (when open-viewer
                  (etaf-media-card--dock-btn
                   'expand "弹窗放大播放 (RET / f)" open-viewer 3 controls)))))
      (etaf-node
       'flex
       (list :width width :height '(lh 1) :background-color dock-bg
             :padding '((lh 0) (ch 1)) :align-items 'center)
       (list (etaf-node 'etaf-media--scrubber
                        (list :min 0 :max 100 :bar-height 18
                              :value progress-ref :color accent-tok
                              :track-color dock-track :disabled t
                              :controls controls :label "视频进度")
                        nil))))))

(etaf-define-component etaf-media-card--audio-player
    (&key hovered-ref focused-ref playing-ref audio-on-ref progress-ref clock-ref
          inner-cols padding label eff-playable audio-keys
          audio-toggle audio-seek-pct audio-toggle-mute open-viewer open-external
          controls)
  "Compact square-bordered inline audio card with live playback controls."
  :render
  (let* ((show (or (and hovered-ref (etaf-value hovered-ref))
                   (and focused-ref (etaf-value focused-ref))))
         (a-playing (and playing-ref (etaf-value playing-ref) t))
         (a-on (if audio-on-ref (etaf-value audio-on-ref) t))
         (muted-fg (etaf-media--style-token :ui-muted-fg))
         (ink-fg (etaf-media--style-token :ui-fg))
         (accent-tok (etaf-media--style-token :ui-accent))
         (accent-hex (etaf-media-card--resolve-hex accent-tok "#3B82F6"))
         (cols (max 24 (or inner-cols 68)))
         (row1
          (etaf-node
           'flex
           (list :width 'stretch :height '(lh 1)
                 :align-items 'center :column-gap '(ch 1))
           (delq nil
                 (list
                  (etaf-node 'etaf-media--icon
                             (list :name 'music :set 'svg :size 0.9 :min-width 2
                                   :color accent-hex :controls controls)
                             nil)
                  (etaf-node 'box
                             (list :flex-grow 1 :flex-basis '(ch 0)
                                   :min-width '(ch 0) :height '(lh 1)
                                   :overflow 'hidden :wrap-mode 'none)
                             (list (etaf-node 'text (list :color ink-fg :font-weight 'bold)
                                              (list (or label "音频")))))
                  (etaf-node 'box
                             (list :width '(ch 13) :height '(lh 1)
                                   :text-align 'right :flex-shrink 0 :color muted-fg)
                             (list (etaf-view (text (expr (etaf-value clock-ref))))))
                  (when (and show open-viewer)
                    (etaf-media-card--icon-btn
                     'expand "弹窗打开播放器 (RET)" open-viewer nil nil nil controls))))))
         (row2
          (etaf-node
           'flex
           (list :width 'stretch :height '(lh 1)
                 :align-items 'center :column-gap '(ch 1))
           (delq nil
                 (list
                  (etaf-media-card--icon-btn
                   (if a-playing 'pause 'play)
                   (if a-playing "暂停音频 (SPC)" "播放音频 (SPC)")
                   (if eff-playable audio-toggle (or open-viewer open-external))
                   accent-tok nil nil controls)
                  (etaf-node
                   'flex
                   (list :flex-grow 1 :flex-basis '(ch 0)
                         :min-width '(ch 8) :height '(lh 1))
                   (list (etaf-node 'etaf-media--scrubber
                                    (list :min 0 :max 100 :bar-height 32
                                          :value progress-ref :color accent-tok
                                          :track-color (etaf-media--style-token :ui-border)
                                          :disabled (not eff-playable)
                                          :controls controls :label "音频进度"
                                          :on-commit audio-seek-pct)
                                    nil)))
                  (when eff-playable
                    (etaf-media-card--icon-btn
                     (if a-on 'volume 'volume-mute)
                     "静音/声音 (m)" audio-toggle-mute nil nil nil controls))))))
         (body (etaf-node 'column (list :width (list 'ch cols) :item-gap '(lh 0))
                          (list row1 row2))))
    (etaf-media-card--wrap-frame
     body t nil (when audio-keys (list :keys audio-keys))
     (etaf-media--style-token :ui-panel-bg) t
     (or padding etaf-media-card-audio-padding '((lh 0) (ch 0))))))

(defun etaf-media-card--video-fallback-surface
    (player-width dock-bg label eff-duration can-inline remote src)
  "Render the idle video placeholder surface when no poster image is available."
  (let ((dur-str (when (and (numberp eff-duration) (> eff-duration 0))
                   (etaf-media--clock eff-duration))))
    (etaf-node
     'flex
     (list :width player-width :height '(lh 5)
           :flex-direction 'column
           :justify-content 'center :align-items 'center
           :background-color dock-bg
           :color (etaf-media-card--dock-color :fg)
           :row-gap '(lh 0))
     (list
      (etaf-node 'text (list :color (etaf-media-card--dock-color :fg)
                             :font-weight 'bold)
                 (list (if dur-str
                           (format "▶  %s  ·  %s" label dur-str)
                         (format "▶  %s" label))))
      (etaf-node 'text (list :color (etaf-media-card--dock-color :muted))
                 (list (cond
                        ((not can-inline) "按 RET 外部打开")
                        (remote (or src ""))
                        (t "点击或按 SPC 播放"))))))))

(provide 'etaf-media-card-parts)
;;; etaf-media-card-parts.el ends here
