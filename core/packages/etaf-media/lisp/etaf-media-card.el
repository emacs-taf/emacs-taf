;;; etaf-media-card.el --- Modern inline media player & frame Component -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reusable inline media player and gallery frame (`etaf-media-card') for ETAF
;; document and feed applications (`etaf-md', `etaf-org', `etaf-telega',
;; `etaf-rss').
;;
;; Handles `image', `animation' (GIF / animated WebP), `video' (local and
;; remote HTTP(S) streams), `audio' and missing/uncached placeholders with
;; mainstream modern player ergonomics and zero-lag hover isolation:
;;
;; - Hover and focus state live inside compact 1-row leaf dock Components so
;;   pointer entry/leave never re-renders the image, GIF or video canvas.
;; - First-frame local video posters are extracted asynchronously via
;;   `etaf-media-probe--video-poster' and cached on disk + memory so initial
;;   document open never stalls.
;; - Static `image' and `animation': clicking the surface or pressing RET opens
;;   the floating `etaf-media-viewer'; for `animation', SPC or the icon toggle
;;   pauses/resumes inline playback.
;; - `video': clicking the poster/video surface or pressing SPC plays or pauses
;;   inline with a real transport bar (scrubbable timeline, live clock, mute,
;;   speed and expand); clicking the expand icon or pressing RET / f pops out
;;   the floating `etaf-media-viewer' carrying the live playback timestamp.
;; - `audio': renders a modern square-bordered card player delegating playback
;;   to `etaf-media-audio--*' with scrubbable timeline, clock, mute and expand.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-media-probe)
(require 'etaf-media-audio)
(require 'etaf-media-animation)
(require 'etaf-media-video)
(require 'etaf-media-viewer)

(defcustom etaf-media-card-frame-padding 2
  "Default symmetrical pixel gap between a 1px media frame border and its media.
Applies uniformly to framed static images, animated GIF/WebP and video posters
inside `etaf-media-card'.  When the gap fits inside the canvas font descent
(`gap <= descent - 1', e.g. 0..2px on a 16px line), renders with zero extra
vertical rows via zero-raise image `:inset' so block spacing stays strictly
one line; larger values automatically use Ebox native `(px N)' padding.
Per-instance `:frame-padding' overrides this default."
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
  "Fit PIXELS into MAX-COLUMNS by MAX-ROWS honoring optional WIDTH/HEIGHT px.
Unknown-aspect videos default to a 16:9 widescreen cinema canvas."
  (let* ((max-c (max 4 (or max-columns etaf-media-card--default-max-columns)))
         (max-r (max 2 (or max-rows etaf-media-card--default-max-rows)))
         (eff-pixels (or pixels
                         (when (and (eq kind 'video) (null width) (null height))
                           (cons 1280 720)))))
    (etaf-media-fit-grid eff-pixels max-c max-r
                         :declared-width width
                         :declared-height height)))

(defun etaf-media-card--frame-metrics ()
  "Return (CHAR-WIDTH LINE-HEIGHT FONT-DESCENT) for the current canvas."
  (let* ((m (etaf-media--display-metrics))
         (raw-lh (and m (plist-get m :line-height)))
         (graphic-metrics (and (integerp raw-lh) (>= raw-lh 10)))
         (cell (etaf-canvas-cell))
         (cw (max 1 (if graphic-metrics (or (plist-get m :char-width) 8)
                      (car cell))))
         (lh (max 10 (if graphic-metrics raw-lh (max 10 (cdr cell)))))
         (asc (if graphic-metrics (or (plist-get m :ascent) 82) 82))
         (fa (floor (* lh asc) 100))
         (fd (max 1 (- lh fa))))
    (list cw lh fd)))

(defun etaf-media-card--resolve-frame-padding (frame-padding &optional _metrics)
  "Resolve non-negative pixel gap from FRAME-PADDING or the default option."
  (let ((raw (if (null frame-padding)
                 etaf-media-card-frame-padding
               frame-padding)))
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
      (when bg
        (list :background-color bg))
      box-attrs)
     (list inner-node))))

(defun etaf-media-card--resolve-hex (token fallback)
  "Resolve Theme TOKEN or color string to a hex color, else FALLBACK."
  (let ((val (if (etaf-theme-token-p token)
                 (let ((pal (etaf-media--current-theme-plist)))
                   (etaf-media--resolve-theme-token pal token))
               token)))
    (if (and (stringp val) (string-prefix-p "#" val)) val fallback)))

(defun etaf-media-card--icon-btn (icon help on-press &optional color hover-bg width)
  "Render one compact single-row SVG icon control button."
  (let* ((w (or width 3))
         (fg (or color (etaf-media--style-token :ui-muted-fg)))
         (icon-fg (etaf-media-card--resolve-hex fg "#9CA3AF"))
         (hbg (or hover-bg (etaf-media--style-token :ui-panel-hover-bg))))
    (etaf-node
     'box
     (list :width (list 'ch w) :height '(lh 1) :flex-shrink 0
           :text-align 'center :overflow 'hidden :wrap-mode 'none
           :color fg
           :hover-style (list :background-color hbg)
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label help :help-echo help
           :on-press on-press)
     (list (etaf-node 'etaf-ui-icon
                      (list :name icon :set 'svg :size 0.88 :min-width w
                            :color icon-fg)
                      nil)))))

(defun etaf-media-card--dock-btn (icon help on-press &optional width)
  "Render one dark-dock icon control with subtle hover highlight."
  (let ((w (or width 3))
        (fg (etaf-media-card--dock-color :control))
        (hbg (etaf-media-card--dock-color :hover)))
    (etaf-node
     'box
     (list :width (list 'ch w) :height '(lh 1) :flex-shrink 0
           :text-align 'center :overflow 'hidden :wrap-mode 'none
           :color fg
           :hover-style (list :background-color hbg)
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label help :help-echo help
           :on-press on-press)
     (list (etaf-node 'etaf-ui-icon
                      (list :name icon :set 'svg :size 0.88 :min-width w
                            :color fg)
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
           :color fg
           :hover-style (list :background-color hbg)
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label help :help-echo help
           :on-press on-press)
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
                (puthash key (cons mime data)
                         etaf-media-card--b64-cache))))))))

(defun etaf-media-card--poster-svg
    (poster-path cols rows duration remote)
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
                         (etaf-media-card--svg-escape dur-label)))))
                   (svg
                    (concat
                     (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>"
                             w h w h)
                     bg-layer
                     vignette
                     (format "<circle cx='%.1f' cy='%.1f' r='%.1f' fill='#0E1116' fill-opacity='0.72' stroke='rgba(255,255,255,0.36)' stroke-width='1.5'/>"
                             cx cy r)
                     (format "<polygon points='%.1f,%.1f %.1f,%.1f %.1f,%.1f' fill='#FFFFFF'/>"
                             tri-x1 tri-y1 tri-x2 cy tri-x1 tri-y2)
                     (or pill "")
                     "</svg>"))
                   (img (create-image svg 'svg t :scale 1)))
              (puthash key img etaf-media-card--poster-cache)))))))

(defun etaf-media-card--label (caption alt src)
  "Return human-readable label for a media card."
  (or (and (stringp caption) (not (string-empty-p caption)) caption)
      (and (stringp alt) (not (string-empty-p alt)) alt)
      (and (stringp src)
           (if (etaf-media--remote-url-p src)
               src
             (file-name-nondirectory src)))
      "媒体"))

;;;; Isolated hover/control leaf Components (zero parent/canvas re-render!)

(etaf-define-component etaf-media-card--image-footer
    (&key hovered-ref focused-ref width is-compact caption dim-label open-viewer)
  "Isolated 1-row image caption bar that reveals dimensions and expand on hover."
  :render
  (let* ((show (or (and hovered-ref (etaf-value hovered-ref))
                   (and focused-ref (etaf-value focused-ref))))
         (muted-fg (etaf-media--style-token :ui-muted-fg)))
    (etaf-node
     'flex
     (list :width (if is-compact 'max-content width)
           :height '(lh 1)
           :justify-content (if show 'space-between 'center)
           :align-items 'center
           :column-gap '(ch 1))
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
               'expand "放大查看 (RET)" open-viewer)))))))

(etaf-define-component etaf-media-card--anim-footer
    (&key hovered-ref focused-ref playing-ref width caption is-playing anim-comp
          toggle-play open-viewer)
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
           :align-items 'center
           :column-gap '(ch 1))
     (delq nil
           (list
            (etaf-node
             'flex
             (list :flex-grow (if show 1 0)
                   :flex-basis (if show '(ch 0) 'auto)
                   :min-width '(ch 0)
                   :height '(lh 1) :align-items 'center :column-gap '(ch 1)
                   :overflow 'hidden)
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
               toggle-play))
            (when (and show open-viewer)
              (etaf-media-card--icon-btn
               'expand "放大查看 (RET)" open-viewer)))))))

(etaf-define-component etaf-media-card--video-idle-footer
    (&key hovered-ref focused-ref width caption can-inline
          toggle-play open-viewer open-external)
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
               'play "页内播放 (SPC)" toggle-play))
            (when (and show can-inline open-viewer)
              (etaf-media-card--icon-btn
               'expand "弹窗放大播放 (RET / f)" open-viewer))
            (when (and show (not can-inline) open-external)
              (etaf-media-card--icon-btn
               'external-link "外部播放器打开 (RET)" open-external)))))))

(etaf-define-component etaf-media-card--video-dock
    (&key hovered-ref focused-ref paused-ref buffering-ref audio-ref speed-ref
          progress-ref clock-ref width
          toggle-play seek-to-pct toggle-mute cycle-speed open-viewer)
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
                 toggle-play 3)
                (etaf-node
                 'flex
                 (list :flex-grow 1 :flex-basis '(ch 0)
                       :min-width '(ch 6) :height '(lh 1))
                 (list (etaf-node
                        'etaf-range
                        (list :min 0 :max 100 :bar-height 32
                              :value progress-ref
                              :color accent-tok
                              :track-color dock-track
                              :label "视频进度"
                              :on-commit seek-to-pct)
                        nil)))
                (etaf-node 'box
                           (list :width '(ch 13) :height '(lh 1)
                                 :text-align 'center :flex-shrink 0
                                 :color dock-muted)
                           (list (etaf-view (text (expr (etaf-value clock-ref))))))
                (etaf-media-card--dock-btn
                 (if (and audio-ref (etaf-value audio-ref)) 'volume 'volume-mute)
                 "静音/声音 (m)"
                 toggle-mute 3)
                (etaf-media-card--dock-text-btn
                 (format "%gx" (if speed-ref (etaf-value speed-ref) 1))
                 "切换倍速"
                 cycle-speed 5)
                (when open-viewer
                  (etaf-media-card--dock-btn
                   'expand "弹窗放大播放 (RET / f)"
                   open-viewer 3)))))
      (etaf-node
       'flex
       (list :width width :height '(lh 1)
             :background-color dock-bg
             :padding '((lh 0) (ch 1))
             :align-items 'center)
       (list (etaf-node
              'etaf-range
              (list :min 0 :max 100 :bar-height 18
                    :value progress-ref
                    :color accent-tok
                    :track-color dock-track
                    :disabled t
                    :label "视频进度")
              nil))))))

(etaf-define-component etaf-media-card--audio-player
    (&key hovered-ref focused-ref playing-ref audio-on-ref progress-ref clock-ref
          inner-cols padding label eff-playable audio-keys
          audio-toggle audio-seek-pct audio-toggle-mute open-viewer open-external)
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
         (body
          (etaf-node
           'column
           (list :width (list 'ch cols)
                 :item-gap '(lh 0))
           (list
            ;; Row 1: music icon + bold track title + live clock + hover expand
            (etaf-node
             'flex
             (list :width 'stretch :height '(lh 1)
                   :align-items 'center :column-gap '(ch 1))
             (delq nil
                   (list
                    (etaf-node 'etaf-ui-icon
                               (list :name 'music :set 'svg :size 0.9 :min-width 2
                                     :color accent-hex)
                               nil)
                    (etaf-node 'box
                               (list :flex-grow 1 :flex-basis '(ch 0)
                                     :min-width '(ch 0) :height '(lh 1)
                                     :overflow 'hidden :wrap-mode 'none)
                               (list (etaf-node 'text (list :color ink-fg :font-weight 'bold)
                                                (list (or label "音频")))))
                    (etaf-node 'box
                               (list :width '(ch 13) :height '(lh 1)
                                     :text-align 'right :flex-shrink 0
                                     :color muted-fg)
                               (list (etaf-view (text (expr (etaf-value clock-ref))))))
                    (when (and show open-viewer)
                      (etaf-media-card--icon-btn
                       'expand "弹窗打开播放器 (RET)" open-viewer)))))
            ;; Row 2: play/pause + scrubbable progress bar + mute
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
                     accent-tok)
                    (etaf-node
                     'flex
                     (list :flex-grow 1 :flex-basis '(ch 0)
                           :min-width '(ch 8) :height '(lh 1))
                     (list (etaf-node
                            'etaf-range
                            (list :min 0 :max 100 :bar-height 32
                                  :value progress-ref
                                  :color accent-tok
                                  :track-color (etaf-media--style-token :ui-border)
                                  :disabled (not eff-playable)
                                  :label "音频进度"
                                  :on-commit audio-seek-pct)
                            nil)))
                    (when eff-playable
                      (etaf-media-card--icon-btn
                       (if a-on 'volume 'volume-mute)
                       "静音/声音 (m)"
                       audio-toggle-mute)))))))))
    (etaf-media-card--wrap-frame
     body t nil
     (when audio-keys (list :keys audio-keys))
     (etaf-media--style-token :ui-panel-bg) t
     (or padding etaf-media-card-audio-padding '((lh 0) (ch 0))))))

;;;; Public Component

(etaf-define-component etaf-media-card
    (&key src (kind 'auto) alt caption poster
          (max-columns etaf-media-card--default-max-columns)
          (max-rows etaf-media-card--default-max-rows)
          width height source-size duration
          (exists :auto) (playable :auto)
          (autoplay :default) (loop :default) muted
          (playing :uncontrolled) handle compact (bordered t) frame-padding
          on-press on-toggle-play on-open-viewer on-open-viewer-at
          on-open-external)
  "Render a modern inline media player or frame with zero-lag hover controls.
Supports `image', `animation' (GIF/WebP), `video' (local & remote HTTP(S)),
`audio' and missing placeholders.

Mainstream 1A interaction:
- `image' / `animation': click surface or RET opens the floating viewer;
  `animation' toggles inline playback via SPC or hover pause icon.
- `video': click surface or SPC plays/pauses inline with a scrubbable dock;
  expand icon or RET / f pops open the floating viewer carrying live seconds.
- `audio': inline card player backed by `etaf-media-audio' with scrubbing
  and mute."
  :validate
  (progn
    (etaf-check-prop :kind kind (memq kind '(auto image animation video audio))
                     "auto, image, animation, video or audio")
    (etaf-check-prop :max-columns max-columns
                     (and (integerp max-columns) (> max-columns 0))
                     "a positive integer")
    (etaf-check-prop :max-rows max-rows
                     (and (integerp max-rows) (> max-rows 0))
                     "a positive integer")
    (etaf-check-prop :alt alt (or (null alt) (stringp alt)) "a string or nil")
    (etaf-check-prop :caption caption (or (null caption) (stringp caption))
                     "a string or nil")
    (etaf-check-prop :poster poster (or (null poster) (stringp poster))
                     "a string or nil")
    (etaf-check-prop :source-size source-size
                     (or (null source-size)
                         (and (consp source-size)
                              (numberp (car source-size))
                              (numberp (cdr source-size))
                              (> (car source-size) 0)
                              (> (cdr source-size) 0)))
                     "nil or (WIDTH . HEIGHT)")
    (etaf-check-prop :width width
                     (or (null width) (and (numberp width) (> width 0)))
                     "nil or a positive number")
    (etaf-check-prop :height height
                     (or (null height) (and (numberp height) (> height 0)))
                     "nil or a positive number")
    (etaf-check-prop :duration duration
                     (or (null duration) (and (numberp duration) (>= duration 0)))
                     "nil or non-negative seconds")
    (etaf-check-prop :handle handle
                     (or (null handle) (symbolp handle))
                     "nil or a symbol")
    (etaf-check-prop :frame-padding frame-padding
                     (or (null frame-padding)
                         (and (integerp frame-padding) (>= frame-padding 0)))
                     "nil or a non-negative integer")
    (etaf-check-prop :on-press on-press
                     (or (null on-press) (functionp on-press))
                     "a function or nil")
    (etaf-check-prop :on-toggle-play on-toggle-play
                     (or (null on-toggle-play) (functionp on-toggle-play))
                     "a function or nil")
    (etaf-check-prop :on-open-viewer on-open-viewer
                     (or (null on-open-viewer) (functionp on-open-viewer))
                     "a function or nil")
    (etaf-check-prop :on-open-viewer-at on-open-viewer-at
                     (or (null on-open-viewer-at) (functionp on-open-viewer-at))
                     "a function or nil")
    (etaf-check-prop :on-open-external on-open-external
                     (or (null on-open-external) (functionp on-open-external))
                     "a function or nil"))
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (hovered (etaf-ref nil :name "etaf-media-card-hovered"))
   (focused (etaf-ref nil :name "etaf-media-card-focused"))
   (poster-rev (etaf-ref 0 :name "etaf-media-card-poster-rev"))
   (probe-rev (etaf-ref 0 :name "etaf-media-card-probe-rev"))
   (local-playing
    (etaf-ref
     (cond
      ((eq kind 'animation)
       (if (eq autoplay :default) (and etaf-media-autoplay-animations t) (and autoplay t)))
      ((and (eq kind 'video) (eq autoplay t)) t)
      (t nil))
     :name "etaf-media-card-playing"))
   (anim-playing
    (etaf-ref
     (if (eq autoplay :default) (and etaf-media-autoplay-animations t) (and autoplay t))
     :name "etaf-media-card-anim-playing"))
   (video-paused (etaf-ref nil :name "etaf-media-card-video-paused"))
   (vid-buffering (etaf-ref nil :name "etaf-media-card-vid-buffering"))
   (vid-pos (etaf-ref 0.0 :name "etaf-media-card-vid-pos"))
   (vid-dur (etaf-ref (or duration 0.0) :name "etaf-media-card-vid-dur"))
   (vid-audio (etaf-ref (not muted) :name "etaf-media-card-vid-audio"))
   (vid-speed (etaf-ref 1 :name "etaf-media-card-vid-speed"))
   (render-meta (list nil))
   (vid-progress
    (etaf-computed
     (lambda ()
       (let* ((snap (car render-meta))
              (tot (max (float (or (etaf-value vid-dur) 0.0))
                        (float (or (plist-get snap :duration) 0.0)))))
         (if (> tot 0)
             (min 100.0 (* 100.0 (/ (float (or (etaf-value vid-pos) 0)) tot)))
           0.0)))))
   (vid-clock
    (etaf-computed
     (lambda ()
       (let* ((snap (car render-meta))
              (pos (float (or (etaf-value vid-pos) 0.0)))
              (tot (max (float (or (etaf-value vid-dur) 0.0))
                        (float (or (plist-get snap :duration) 0.0)))))
         (if (and (etaf-value vid-buffering) (<= pos 0.05))
             "缓冲中…"
           (format "%s / %s"
                   (etaf-media--clock pos)
                   (etaf-media--clock tot)))))))
   (audio-playing (etaf-ref nil :name "etaf-media-card-audio-playing"))
   (audio-pos (etaf-ref 0.0 :name "etaf-media-card-audio-pos"))
   (audio-dur (etaf-ref (or duration 0.0) :name "etaf-media-card-audio-dur"))
   (audio-on (etaf-ref (not muted) :name "etaf-media-card-audio-on"))
   (audio-progress
    (etaf-computed
     (lambda ()
       (let* ((snap (car render-meta))
              (tot (max (float (or (etaf-value audio-dur) 0.0))
                        (float (or (plist-get snap :duration) 0.0)))))
         (if (> tot 0)
             (min 100.0 (* 100.0 (/ (float (or (etaf-value audio-pos) 0)) tot)))
           0.0)))))
   (audio-clock
    (etaf-computed
     (lambda ()
       (let* ((snap (car render-meta))
              (tot (max (float (or (etaf-value audio-dur) 0.0))
                        (float (or (plist-get snap :duration) 0.0)))))
         (format "%s / %s"
                 (etaf-media--clock (etaf-value audio-pos))
                 (etaf-media--clock tot))))))
   (audio-player-box (list nil))
   (poll-timer-box (list nil))
   (mounted-box (list t))
   (default-handle (make-symbol "etaf-media-card"))
   (stop-timer-box (list nil))
   (ensure-timer-box (list nil)))
  :setup
  (let* ((stop-timer
          (lambda ()
            (when (timerp (car poll-timer-box))
              (cancel-timer (car poll-timer-box)))
            (setcar poll-timer-box nil)))
         (ensure-timer
          (lambda ()
            (unless (timerp (car poll-timer-box))
              (setcar poll-timer-box
                      (run-at-time
                       0.25 0.25
                       (lambda ()
                         (let* ((snap (car render-meta))
                                (eff-kind (plist-get snap :kind))
                                (own-handle (plist-get snap :handle)))
                           (cond
                            ((or (not (car mounted-box)) (not (buffer-live-p buffer)))
                             (funcall stop-timer))
                            ((eq eff-kind 'video)
                             (when-let* ((st (etaf-media--safe-call #'etaf-video-state own-handle)))
                               (let* ((pos (float (or (plist-get st :position) 0)))
                                      (dur (plist-get st :duration))
                                      (buf (or (and (plist-get st :buffering) t)
                                               (and (plist-get st :playing)
                                                    (<= pos 0.05)
                                                    (zerop (or (plist-get st :presented) 0)))))
                                      (paused (or (not (plist-get st :playing))
                                                  (and (plist-get st :ended) t))))
                                 (unless (equal pos (etaf-value vid-pos))
                                   (etaf-set-value vid-pos pos))
                                 (when (and (numberp dur) (> dur 0)
                                            (not (equal (float dur) (etaf-value vid-dur))))
                                   (etaf-set-value vid-dur (float dur)))
                                 (unless (eq buf (and (etaf-value vid-buffering) t))
                                   (etaf-set-value vid-buffering buf))
                                 (unless (eq paused (and (etaf-value video-paused) t))
                                   (etaf-set-value video-paused paused)))))
                            ((eq eff-kind 'audio)
                             (when-let* ((plr (car audio-player-box))
                                         ((etaf-value audio-playing))
                                         (st (etaf-media-audio--poll plr)))
                               (let ((pos (float (or (plist-get st :position) 0.0)))
                                     (dur (float (or (plist-get st :duration) 0.0))))
                                 (unless (equal pos (etaf-value audio-pos))
                                   (etaf-set-value audio-pos pos))
                                 (when (and (> dur 0)
                                            (not (equal dur (etaf-value audio-dur))))
                                   (etaf-set-value audio-dur dur)))))))))))))
         (stop-audio
          (lambda ()
            (let ((plr (car audio-player-box)))
              (setcar audio-player-box nil)
              (when plr
                (etaf-media-audio--destroy plr)))
            (funcall stop-timer)
            (when (and (car mounted-box) (buffer-live-p buffer))
              (etaf-set-value audio-playing nil))))
         (sync-lifecycle
          (lambda ()
            (when-let* ((snap (car render-meta)))
              (let ((eff-kind (plist-get snap :kind))
                    (is-playing (plist-get snap :playing))
                    (cur-audio-src (plist-get snap :audio-src))
                    (plr (car audio-player-box)))
                (when (and plr
                           (or (not (eq eff-kind 'audio))
                               (not (equal cur-audio-src
                                           (etaf-media-audio--player-src plr)))))
                  (funcall stop-audio)
                  (when (and (car mounted-box) (buffer-live-p buffer))
                    (etaf-set-value audio-pos 0.0)))
                (when (eq eff-kind 'video)
                  (if is-playing
                      (funcall ensure-timer)
                    (funcall stop-timer))))))))
    (setcar stop-timer-box stop-timer)
    (setcar ensure-timer-box ensure-timer)
    (etaf-on-mounted sync-lifecycle)
    (etaf-on-updated sync-lifecycle)
    (etaf-on-unmounted
     (lambda ()
       (setcar mounted-box nil)
       (funcall stop-timer)
       (let ((plr (car audio-player-box)))
         (setcar audio-player-box nil)
         (when plr (etaf-media-audio--destroy plr))))))
  :render
  (let* ((_ (etaf-value probe-rev))
         (own-handle (or handle default-handle))
         (probe (if (and (memq kind '(image animation video audio))
                         (not (eq exists :auto))
                         (not (eq playable :auto))
                         (or source-size (memq kind '(audio))))
                    nil
                  (when (stringp src)
                    (etaf-media--probe-async
                     src (unless (eq kind 'auto) kind)
                     (lambda (_full)
                       (when (and (car mounted-box) (buffer-live-p buffer))
                         (etaf-update-value probe-rev #'1+)))))))
         (eff-kind (cond
                    ((memq kind '(image animation video audio)) kind)
                    (probe (plist-get probe :kind))
                    (t (let ((ext (etaf-media--source-extension src)))
                         (cond
                          ((member ext etaf-media-video-extensions) 'video)
                          ((member ext etaf-media-audio-extensions) 'audio)
                          (t 'image))))))
         (remote (if probe (plist-get probe :remote)
                   (etaf-media--remote-url-p src)))
         (local-path (unless remote (etaf-media--local-path src)))
         (eff-exists (cond
                      ((not (eq exists :auto)) (and exists t))
                      ((consp src) t)
                      (probe (and (plist-get probe :exists) t))
                      (t (and local-path (file-readable-p local-path)
                              (not (file-directory-p local-path))))))
         (eff-playable
          (cond
           ((not (eq playable :auto)) (and playable t))
           ((eq eff-kind 'video)
            (and (or remote eff-exists)
                 (etaf-media--video-playable-p) t))
           ((eq eff-kind 'animation)
            (and eff-exists t))
           ((eq eff-kind 'audio)
            (and (or remote eff-exists)
                 (etaf-media-audio--available-p) t))
           (t nil)))
         (eff-size (or source-size
                       (when (and probe (plist-get probe :width) (plist-get probe :height))
                         (cons (plist-get probe :width) (plist-get probe :height)))))
         (eff-duration (or duration (and probe (plist-get probe :duration))))
         (eff-loop (if (eq loop :default)
                       (eq eff-kind 'animation)
                     (and loop t)))
         (controlled (not (eq playing :uncontrolled)))
         (anim-init-playing
          (if (eq autoplay :default)
              (and etaf-media-autoplay-animations t)
            (and autoplay t)))
         (is-playing
          (cond
           ((eq eff-kind 'animation)
            (if controlled (and (etaf-media--reactive-value playing) t)
              anim-init-playing))
           ((eq eff-kind 'video)
            (if controlled (and (etaf-media--reactive-value playing) t)
              (and (etaf-value local-playing) t)))
           (t nil)))
         (raw-grid (etaf-media-card--fit-grid
                    eff-size max-columns max-rows width height eff-kind))
         (is-compact (or compact
                         (and (eq eff-kind 'image)
                              (or width height)
                              (<= (car raw-grid) 16))))
         (framed-p (and bordered (plist-get (etaf-display-capabilities) :graphic)
                        (not is-compact)
                        (memq eff-kind '(image animation video))))
         (card-metrics (etaf-media-card--frame-metrics))
         (frame-gap (etaf-media-card--resolve-frame-padding
                     frame-padding card-metrics))
         (frame-chrome (if framed-p
                           (etaf-media-card--frame-chrome-cols
                            frame-gap card-metrics)
                         0))
         (frame-inset (when framed-p
                        (etaf-media-card--frame-inset frame-gap card-metrics)))
         (grid (if framed-p
                   (etaf-media-card--fit-grid
                    eff-size
                    (max 4 (- max-columns frame-chrome))
                    max-rows
                    width height eff-kind)
                 raw-grid))
         (cols (car grid))
         (rows (cdr grid))
         (label (etaf-media-card--label caption alt src))
         (display-caption (or caption alt
                              (and (not remote) local-path
                                   (file-name-nondirectory local-path))
                              (and (stringp src) src)
                              ""))
         (open-viewer (or on-open-viewer on-press on-open-external))
         (open-external (or on-open-external on-press on-open-viewer))
         (open-viewer-with-pos
          (cond
           (on-open-viewer-at
            (lambda ()
              (let ((pos (cond
                          ((and (eq eff-kind 'video) is-playing)
                           (or (etaf-value vid-pos) 0.0))
                          ((eq eff-kind 'audio)
                           (or (etaf-value audio-pos) 0.0))
                          (t nil))))
                (funcall on-open-viewer-at pos))))
           (open-viewer open-viewer)
           (t nil)))
         (toggle-play
          (cond
           ((eq eff-kind 'video)
            (lambda ()
              (if is-playing
                  (let ((st (etaf-media--safe-call #'etaf-video-state own-handle)))
                    (if (and st (plist-get st :ended))
                        (progn
                          (etaf-media--safe-call #'etaf-video-seek own-handle 0.0)
                          (etaf-media--safe-call #'etaf-video-toggle-playback own-handle)
                          (etaf-set-value vid-pos 0.0)
                          (etaf-set-value video-paused nil))
                      (if (condition-case nil
                              (progn (etaf-video-toggle-playback own-handle) t)
                            (user-error nil))
                          (etaf-update-value video-paused #'not)
                        (etaf-set-value video-paused nil)
                        (if on-toggle-play
                            (funcall on-toggle-play)
                          (etaf-set-value local-playing nil)))))
                (etaf-media-audio--stop-active)
                (etaf-set-value video-paused nil)
                (etaf-set-value vid-buffering
                                (and remote (plist-get (etaf-display-capabilities) :pixel-stream) t))
                (etaf-set-value vid-pos 0.0)
                (when (and (numberp eff-duration) (> eff-duration 0))
                  (etaf-set-value vid-dur (float eff-duration)))
                (if on-toggle-play
                    (funcall on-toggle-play)
                  (etaf-set-value local-playing t)))))
           (on-toggle-play on-toggle-play)
           ((eq eff-kind 'animation)
            (lambda ()
              (etaf-media--safe-call #'etaf-animated-image-toggle own-handle)
              (etaf-update-value anim-playing #'not)))
           (t open-viewer)))
         (video-seek-to-pct
          (lambda (pct)
            (let ((tot (or (etaf-value vid-dur) eff-duration 0)))
              (when (> tot 0)
                (let ((target (* (float tot) (/ (float pct) 100.0))))
                  (etaf-media--safe-call #'etaf-video-seek own-handle target)
                  (etaf-set-value vid-pos target))))))
         (video-seek-by
          (lambda (delta)
            (let* ((tot (or (etaf-value vid-dur) eff-duration 0))
                   (next (max 0.0 (+ (float (or (etaf-value vid-pos) 0)) delta)))
                   (clamped (if (> tot 0) (min (float tot) next) next)))
              (etaf-media--safe-call #'etaf-video-seek own-handle clamped)
              (etaf-set-value vid-pos clamped))))
         (video-toggle-mute
          (lambda ()
            (let ((next (not (etaf-value vid-audio))))
              (etaf-set-value vid-audio next)
              (etaf-media--safe-call #'etaf-video-set-audio own-handle next))))
         (video-cycle-speed
          (lambda ()
            (let ((next (or (cadr (member (etaf-value vid-speed) etaf-media--speeds))
                            (car etaf-media--speeds))))
              (etaf-set-value vid-speed next)
              (etaf-media--safe-call #'etaf-video-set-speed own-handle next))))
         (audio-start-at
          (lambda (at)
            (when (and (numberp eff-duration) (> eff-duration 0))
              (etaf-set-value audio-dur (float eff-duration)))
            (let* ((target-src (or local-path src))
                   (muted-p (not (etaf-value audio-on)))
                   (dur (max (float (or (etaf-value audio-dur) 0.0))
                             (float (or eff-duration 0.0))))
                   (plr (car audio-player-box))
                   (on-audio-ended
                    (lambda (ended)
                      (when (eq ended (car audio-player-box))
                        (when (and (car mounted-box) (buffer-live-p buffer))
                          (etaf-set-value audio-playing nil)
                          (etaf-set-value audio-pos 0.0))
                        (when (functionp (car stop-timer-box))
                          (funcall (car stop-timer-box))))))
                   (on-audio-stopped
                    (lambda (stopped)
                      (when (eq stopped (car audio-player-box))
                        (setcar audio-player-box nil)
                        (when (functionp (car stop-timer-box))
                          (funcall (car stop-timer-box)))
                        (when (and (car mounted-box) (buffer-live-p buffer))
                          (etaf-set-value audio-playing nil))))))
              (if (and plr (equal target-src (etaf-media-audio--player-src plr)))
                  (progn
                    (etaf-media-audio--set-duration plr dur)
                    (etaf-media-audio--set-mute plr muted-p)
                    (etaf-media-audio--set-loop plr eff-loop)
                    (etaf-media-audio--seek plr (float at))
                    (etaf-media-audio--set-playing plr t))
                (when plr
                  (etaf-media-audio--destroy plr)
                  (setcar audio-player-box nil))
                (setq plr (etaf-media-audio--create
                           target-src
                           :start (float at) :speed 1
                           :volume 100 :muted muted-p
                           :loop eff-loop :duration dur
                           :playing t
                           :on-ended on-audio-ended
                           :on-stopped on-audio-stopped))
                (setcar audio-player-box plr))
              (when (car audio-player-box)
                (etaf-set-value audio-pos (float at))
                (etaf-set-value audio-playing t)
                (when (functionp (car ensure-timer-box))
                  (funcall (car ensure-timer-box)))))))
         (audio-toggle
          (lambda ()
            (if (etaf-value audio-playing)
                (when-let* ((plr (car audio-player-box)))
                  (etaf-media-audio--set-playing plr nil)
                  (when-let* ((st (etaf-media-audio--poll plr)))
                    (etaf-set-value audio-pos (float (or (plist-get st :position) 0.0))))
                  (when (functionp (car stop-timer-box))
                    (funcall (car stop-timer-box)))
                  (etaf-set-value audio-playing nil))
              (let* ((cur (float (or (etaf-value audio-pos) 0.0)))
                     (tot (max (float (or (etaf-value audio-dur) 0.0))
                               (float (or eff-duration 0.0))))
                     (start-at (if (and (> tot 0) (>= cur (- tot 0.25))) 0.0 cur)))
                (funcall audio-start-at start-at)))))
         (audio-seek-pct
          (lambda (pct)
            (let ((tot (max (float (or (etaf-value audio-dur) 0.0))
                            (float (or eff-duration 0.0)))))
              (when (> tot 0)
                (let ((target (* (float tot) (/ (float pct) 100.0))))
                  (etaf-set-value audio-pos target)
                  (when-let* ((plr (car audio-player-box)))
                    (etaf-media-audio--seek plr target)))))))
         (audio-toggle-mute
          (lambda ()
            (let ((next (not (etaf-value audio-on))))
              (etaf-set-value audio-on next)
              (when-let* ((plr (car audio-player-box)))
                (etaf-media-audio--set-mute plr (not next))))))
         (muted-fg (etaf-media--style-token :ui-muted-fg))
         (dock-bg (etaf-media-card--dock-color :bg))
         (hover-props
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
         (outer-cols (+ cols frame-chrome))
         (footer-width (list 'ch (min max-columns (max outer-cols 36))))
         (video-box-cols (min (max 4 (- max-columns frame-chrome))
                              (max cols 40)))
         (player-width (list 'ch video-box-cols))
         (video-footer-width (list 'ch (min max-columns
                                            (max (+ video-box-cols frame-chrome) 40)))))
    ;; Publish read-only render snapshot for lifecycle hooks (no side effects in render).
    (setcar render-meta
            (list :kind eff-kind
                  :playing is-playing
                  :audio-src (or local-path src)
                  :handle own-handle
                  :duration (and (numberp eff-duration) (> eff-duration 0)
                                 (float eff-duration))))
    (cond
     ;; 1. Static local image or Emacs image descriptor.
     ((and (eq eff-kind 'image) (or eff-exists (consp src)))
      (let* ((dim-label (when (and (consp eff-size)
                                   (numberp (car eff-size))
                                   (numberp (cdr eff-size)))
                          (format "%d×%d" (car eff-size) (cdr eff-size))))
             (fig (etaf-node 'image
                             (append
                              (list :src (or local-path src)
                                    :columns cols :rows rows
                                    :adapter 'auto
                                    :help-echo (format "%s（点击或按 RET 放大查看）" label))
                              (when frame-inset (list :inset frame-inset)))
                             nil)))
        (etaf-node
         'column
         (append
          (list :width 'stretch
                :cross-align (if is-compact 'start 'center)
                :item-gap '(lh 0))
          (unless is-compact hover-props))
         (append
          (list
           (etaf-media-card--wrap-frame
            fig bordered is-compact
            (when open-viewer
              (list :on-press open-viewer :role 'button
                    :tab-index 0 :pointer 'hand
                    :help-echo (format "%s（点击或按 RET 放大查看）" label)))
            nil nil nil frame-gap (and frame-inset t)))
          (unless (and is-compact (string-empty-p display-caption))
            (list
             (etaf-node 'etaf-media-card--image-footer
                        (list :hovered-ref (unless is-compact hovered)
                              :focused-ref (unless is-compact focused)
                              :width footer-width
                              :is-compact is-compact
                              :caption display-caption
                              :dim-label dim-label
                              :open-viewer open-viewer)
                        nil)))))))

     ;; 2. Animated image (GIF / animated WebP).
     ((and (eq eff-kind 'animation) eff-exists)
      (let* ((anim-comp (and (plist-get (etaf-display-capabilities) :graphic)
                             'etaf-animated-image))
             (anim-bg (etaf-media-card--resolve-hex
                       (etaf-media--style-token :ui-bg) nil))
             (surface
              (if anim-comp
                  (etaf-node anim-comp
                             (append
                              (list :src (or local-path src)
                                    :columns cols :rows rows
                                    :autoplay is-playing
                                    :loop eff-loop
                                    :handle own-handle)
                              (when anim-bg (list :background anim-bg))
                              (when frame-inset (list :inset frame-inset)))
                             nil)
                (etaf-node 'image
                           (append
                            (list :src (or local-path src)
                                  :columns cols :rows rows
                                  :adapter 'auto)
                            (when frame-inset (list :inset frame-inset)))
                           nil)))
             (card-keys (when (and anim-comp toggle-play)
                          (list (list "SPC" toggle-play "播放/暂停")))))
        (etaf-node
         'column
         (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                 hover-props
                 (when card-keys (list :keys card-keys)))
         (list
          (etaf-media-card--wrap-frame
           surface bordered nil
           (append
            (when card-keys (list :keys card-keys))
            (when open-viewer
              (list :on-press open-viewer :role 'button
                    :tab-index 0 :pointer 'hand
                    :help-echo (format "%s（点击/RET 放大 · SPC 播停）" label))))
           nil nil nil frame-gap (and frame-inset t))
          (etaf-node 'etaf-media-card--anim-footer
                     (list :hovered-ref hovered
                           :focused-ref focused
                           :playing-ref (unless controlled anim-playing)
                           :width footer-width
                           :caption display-caption
                           :is-playing is-playing
                           :anim-comp anim-comp
                           :toggle-play toggle-play
                           :open-viewer open-viewer)
                     nil)))))

     ;; 3. Video (local file or remote HTTP(S) stream).
     ((and (eq eff-kind 'video) (or eff-exists remote))
      (let* ((can-inline (and eff-playable t))
             (poster-path (and (stringp poster) (not (string-empty-p poster))
                               (let ((lp (etaf-media--local-path poster)))
                                 (and lp (file-readable-p lp) lp))))
             (surface-press (cond
                             ((and can-inline toggle-play) toggle-play)
                             (open-external open-external)
                             (t open-viewer-with-pos)))
             (card-keys
              (delq nil
                    (append
                     (when (and can-inline toggle-play)
                       (list (list "SPC" toggle-play "页内播放/暂停")))
                     (when (and can-inline open-viewer-with-pos)
                       (list (list "RET" open-viewer-with-pos "弹窗放大播放")
                             (list "f" open-viewer-with-pos "弹窗放大播放")))
                     (when (and can-inline is-playing)
                       (list (list "m" video-toggle-mute "静音/取消静音")
                             (list "j" (lambda () (funcall video-seek-by -5)) "后退 5 秒")
                             (list "l" (lambda () (funcall video-seek-by 5)) "前进 5 秒")))))))
        (cond
         ;; 3a. Inline playing via `etaf-video' with isolated 1-row dark dock.
         ((and can-inline is-playing)
          (let ((stage-and-dock
                 (etaf-node
                  'column
                  (list :width player-width :cross-align 'center :item-gap '(lh 0))
                  (list
                   (etaf-node
                    'flex
                    (append
                     (list :width player-width
                           :justify-content 'center
                           :background-color dock-bg)
                     (when card-keys (list :keys card-keys))
                     (when surface-press
                       (list :on-press surface-press :role 'button
                             :tab-index 0 :pointer 'hand
                             :help-echo (format "%s（点击/SPC 播停 · RET/f 弹窗放大）" label))))
                    (list
                     (etaf-node 'etaf-video
                                (list :src (or local-path src)
                                      :columns cols :rows rows
                                      :mode 'image
                                      :autoplay t
                                      :loop eff-loop
                                      :audio vid-audio
                                      :speed vid-speed
                                      :handle own-handle)
                                nil)))
                   (etaf-node 'etaf-media-card--video-dock
                              (list :hovered-ref hovered
                                    :focused-ref focused
                                    :paused-ref video-paused
                                    :buffering-ref vid-buffering
                                    :audio-ref vid-audio
                                    :speed-ref vid-speed
                                    :progress-ref vid-progress
                                    :clock-ref vid-clock
                                    :width player-width
                                    :toggle-play toggle-play
                                    :seek-to-pct video-seek-to-pct
                                    :toggle-mute video-toggle-mute
                                    :cycle-speed video-cycle-speed
                                    :open-viewer open-viewer-with-pos)
                              nil)))))
            (etaf-node
             'column
             (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                     hover-props
                     (when card-keys (list :keys card-keys)))
             (list
              (etaf-media-card--wrap-frame
               stage-and-dock bordered nil nil dock-bg nil
               (when frame-inset '((lh 0) (px 0))) frame-gap)))))

         ;; 3b. Resting video poster (custom poster, async first-frame JPEG, or cinema card).
         (t
          (let* ((_ (etaf-value poster-rev))
                 (resolved-poster
                  (or poster-path
                      (and eff-exists local-path
                           (etaf-media-probe--video-poster
                            local-path
                            (lambda (_out)
                              (when (and (car mounted-box) (buffer-live-p buffer))
                                (etaf-update-value poster-rev #'1+)))))))
                 (svg-poster (and can-inline
                                  (etaf-media-card--poster-svg
                                   resolved-poster cols rows eff-duration remote)))
                 (poster-src (or svg-poster resolved-poster))
                 (surface-node
                  (if poster-src
                      (etaf-node 'image
                                 (append
                                  (list :src poster-src
                                        :columns cols :rows rows
                                        :adapter 'auto)
                                  (when frame-inset (list :inset frame-inset)))
                                 nil)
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
                                          (t "点击或按 SPC 播放"))))))))))
            (etaf-node
             'column
             (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                     hover-props
                     (when card-keys (list :keys card-keys)))
             (list
              (etaf-media-card--wrap-frame
               surface-node bordered nil
               (append
                (when card-keys (list :keys card-keys))
                (when surface-press
                  (list :on-press surface-press
                        :role 'button :tab-index 0 :pointer 'hand
                        :help-echo (if can-inline
                                       (format "%s（点击/SPC 页内播放 · RET/f 弹窗放大）" label)
                                     (format "%s（按 RET 外部播放）" label)))))
               (unless poster-src dock-bg) nil nil frame-gap
               (and poster-src frame-inset t))
              (etaf-node 'etaf-media-card--video-idle-footer
                         (list :hovered-ref hovered
                               :focused-ref focused
                               :width (if poster-src footer-width video-footer-width)
                               :caption label
                               :can-inline can-inline
                               :toggle-play toggle-play
                               :open-viewer open-viewer-with-pos
                               :open-external open-external)
                         nil))))))))

     ;; 4. Audio (compact square-bordered inline card player with isolated reactive leaf).
     ((and (eq eff-kind 'audio) (or eff-exists remote))
      (let* ((audio-pad (or etaf-media-card-audio-padding '((lh 0) (ch 0))))
             (audio-chrome (etaf-media-card--box-chrome-cols audio-pad card-metrics))
             (audio-inner-cols (max 24 (min (max 24 (- max-columns audio-chrome)) 70)))
             (audio-keys
              (delq nil
                    (list
                     (when eff-playable (list "SPC" audio-toggle "播放/暂停音频"))
                     (when eff-playable (list "m" audio-toggle-mute "静音/取消静音"))
                     (when open-viewer-with-pos
                       (list "RET" open-viewer-with-pos "弹窗打开音频播放器"))))))
        (etaf-node
         'column
         (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                 hover-props)
         (list
          (etaf-node 'etaf-media-card--audio-player
                     (list :hovered-ref hovered
                           :focused-ref focused
                           :playing-ref audio-playing
                           :audio-on-ref audio-on
                           :progress-ref audio-progress
                           :clock-ref audio-clock
                           :inner-cols audio-inner-cols
                           :padding audio-pad
                           :label label
                           :eff-playable eff-playable
                           :audio-keys audio-keys
                           :audio-toggle audio-toggle
                           :audio-seek-pct audio-seek-pct
                           :audio-toggle-mute audio-toggle-mute
                           :open-viewer open-viewer-with-pos
                           :open-external open-external)
                     nil)))))

     ;; 5. Missing local file or uncached remote media placeholder.
     (t
      (let* ((short-src (when (stringp src)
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
                      (etaf-node 'etaf-ui-icon
                                 (list :name (pcase eff-kind
                                               ('video 'video)
                                               ('audio 'music)
                                               (_ 'image))
                                       :set 'svg :size 0.85 :min-width 2
                                       :color (etaf-media-card--resolve-hex muted-fg "#9CA3AF"))
                                 nil)
                      (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                            :min-width '(ch 0) :height '(lh 1)
                                            :overflow 'hidden :wrap-mode 'none)
                                 (list (etaf-node 'text (list :color muted-fg)
                                                  (list label))))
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
             (list :on-press open-external :role 'button
                   :tab-index 0 :pointer 'hand
                   :help-echo (format "%s（按 RET 打开）" (or src label))))
           (etaf-media--style-token :ui-panel-bg) t etaf-media-card--missing-padding))))))))

(provide 'etaf-media-card)
;;; etaf-media-card.el ends here
