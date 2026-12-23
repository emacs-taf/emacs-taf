;;; etaf-media-viewer-theme.el --- Viewer theme, sizing and audio stage helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Palette resolution, Theme token helpers, window restoration, zoom/grid
;; geometry, transport control button, and Now Playing audio stage card for
;; `etaf-media-viewer' and `etaf-media-card'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-video)

(declare-function image-size "image.c" (spec &optional pixels frame))

(defvar etaf-media-use-posframe t
  "When non-nil, present `etaf-media-viewer' in a centered child-frame portal.
Applies on graphical displays when a `child-frame' Portal host is registered
via `etaf-portal-register-host' (such as by `etaf-posframe'); text terminals
and headless sessions fall back automatically to an in-buffer overlay.")

(defcustom etaf-media-viewer-theme 'auto
  "Color mode for `etaf-media-viewer' and `etaf-media-open'.
`auto' follows the host application's active ETAF Theme (or Emacs default face
when opened standalone).  `dark' always uses the dark theater palette; `light'
always uses the light gallery palette.  Pressing `t' inside an open viewer
toggles between light and darkroom contrast for the current session."
  :type '(choice (const :tag "Follow active theme" auto)
                 (const :tag "Dark theater" dark)
                 (const :tag "Light gallery" light))
  :group 'etaf)

(defvar etaf-media-open-video-function nil
  "Optional function `(SOURCE)' opening a video in an external ETAF player.
SOURCE is a local path, URL, or source plist (carrying optional `:start'
seconds).  Player applications such as `etaf-video-player' register their
entry point here so `etaf-media-viewer' and document viewers can hand off
playback without depending upward on an application package.")

(defvar etaf-media--portal-counter 0
  "Counter generating unique keys for `etaf-media-viewer' child-frame portals.")

(defconst etaf-media--style-defaults
  '(:ui-fg "#252A2E"
    :ui-bg "#FFFDF8"
    :ui-border "#687386"
    :ui-muted-fg "#526174"
    :ui-panel-bg "#FFFDF8"
    :ui-panel-fg "#252A2E"
    :ui-panel-border "#687386"
    :ui-panel-hover-bg "#EFECE5"
    :ui-accent "#2F6FE4")
  "Fallback colors for semantic ETAF UI Theme tokens used by media views.")

(defun etaf-media--reactive-value (value)
  "Return VALUE, reading it when it is an ETAF ref or computed."
  (if (or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-value value)
    value))

(defun etaf-media--style-token (key)
  "Return a deferred ETAF Theme token for KEY with a catalog fallback."
  (etaf-theme-token key (plist-get etaf-media--style-defaults key)))

(defun etaf-media--style-border (value &optional width)
  "Return a canonical 1px solid Ebox border spec for Theme VALUE."
  (let ((px (or width 1)))
    (cond
     ((etaf-theme-token-p value)
      (etaf-theme-token (nth 1 value) (nth 2 value)
                        (lambda (color) (etaf-media--style-border color px))))
     ((and (stringp value)
           (string-match-p "\\`#[[:xdigit:]]+\\'" value))
      (list (list 'px px) 'solid value))
     (t value))))

(defun etaf-media--color-hex (color)
  "Return COLOR as `#RRGGBB', or nil when Emacs cannot resolve it."
  (when (stringp color)
    (cond
     ((string-match "\\`#[0-9a-fA-F]\\{6\\}\\'" color) (upcase color))
     (t (when-let* ((channels (condition-case _err
                                  (color-name-to-rgb color)
                                (error nil))))
          (when (cl-every #'numberp channels)
            (apply #'format "#%02X%02X%02X"
                   (mapcar (lambda (channel)
                             (let ((scaled (if (> channel 1.0)
                                               (/ channel 65535.0)
                                             channel)))
                               (max 0 (min 255 (round (* scaled 255))))))
                           channels))))))))

(defun etaf-media--color-luminance (color)
  "Return the WCAG relative luminance of COLOR, or nil."
  (when-let* ((hex (etaf-media--color-hex color)))
    (let ((r (string-to-number (substring hex 1 3) 16))
          (g (string-to-number (substring hex 3 5) 16))
          (b (string-to-number (substring hex 5 7) 16))
          (lin (lambda (v)
                 (let ((s (/ v 255.0)))
                   (if (<= s 0.04045)
                       (/ s 12.92)
                     (expt (/ (+ s 0.055) 1.055) 2.4))))))
      (+ (* 0.2126 (funcall lin r))
         (* 0.7152 (funcall lin g))
         (* 0.0722 (funcall lin b))))))

(defun etaf-media--current-theme-plist ()
  "Return the currently injected Theme plist, or nil when absent."
  (let ((raw (etaf-media--reactive-value (etaf-inject 'theme))))
    (when (and (proper-list-p raw) (zerop (% (length raw) 2)))
      raw)))

(defun etaf-media--resolve-theme-token (palette value)
  "Resolve deferred Theme token VALUE against PALETTE, or return VALUE."
  (if (etaf-theme-token-p value)
      (let* ((key (nth 1 value))
             (default (nth 2 value))
             (transform (nth 3 value))
             (raw (if (plist-member palette key) (plist-get palette key) default))
             (resolved (etaf-media--resolve-theme-token palette raw)))
        (if transform (funcall transform resolved) resolved))
    value))

(defun etaf-media--window-visible-top-line (buffer)
  "Return the 0-based buffer line shown at the top of BUFFER's window."
  (let ((win (and (buffer-live-p buffer)
                  (or (and (eq (window-buffer (selected-window)) buffer)
                           (selected-window))
                      (get-buffer-window buffer t)))))
    (if (and (window-live-p win) (> (window-start win) (point-min)))
        (with-current-buffer buffer
          (max 0 (1- (line-number-at-pos (window-start win)))))
      0)))

(defun etaf-media--display-metrics ()
  "Return active runtime display metrics plist, or nil when not mounted."
  (when-let* ((rt (or (etaf-current-runtime)
                      (etaf-runtime-for-buffer (current-buffer))))
              ((etaf-runtime-mounted-p rt)))
    (etaf-display-metrics rt)))

(defun etaf-media--safe-call (fn &rest args)
  "Invoke control FN with ARGS, returning nil on `user-error'."
  (when (functionp fn)
    (condition-case _err
        (apply fn args)
      (user-error nil))))

(defun etaf-media--child-frame-host ()
  "Return the registered `child-frame' Portal host when eligible, or nil."
  (when (and etaf-media-use-posframe
             (not noninteractive)
             (plist-get (etaf-display-capabilities) :child-frame))
    (etaf-portal-host 'child-frame)))

(defun etaf-media--restore-window-state (buffer win saved-point saved-win-start)
  "Restore SAVED-POINT and SAVED-WIN-START in BUFFER and WIN safely."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((lo (point-min))
             (hi (point-max))
             (pt (and (integer-or-marker-p saved-point)
                      (max lo (min hi (if (markerp saved-point)
                                          (marker-position saved-point)
                                        saved-point)))))
             (ws (and (integer-or-marker-p saved-win-start)
                      (max lo (min hi (if (markerp saved-win-start)
                                          (marker-position saved-win-start)
                                        saved-win-start)))))
             (target-win (or (and (window-live-p win)
                                  (eq (window-buffer win) buffer)
                                  win)
                             (get-buffer-window buffer t))))
        (when pt (goto-char pt))
        (when (window-live-p target-win)
          (when ws (set-window-start target-win ws t))
          (when pt (set-window-point target-win pt)))))))

(defconst etaf-media--dark-colors
  '(:scrim "#0E1116" :card "#161B22" :fg "#E8ECF1" :muted "#8E99A8" :control "#C9D1DB"
    :track "#2A313B" :border "#2A3242" :hover "#1D2430" :appearance dark)
  "Dark theater palette for `etaf-media-viewer' darkroom mode.")

(defconst etaf-media--light-colors
  '(:scrim "#F6F7F9" :card "#FFFFFF" :fg "#1C2128" :muted "#57606A" :control "#32383F"
    :track "#E4E8EE" :border "#C8D1DC" :hover "#E7ECF2" :appearance light)
  "Light gallery palette for `etaf-media-viewer' light mode.")

(defconst etaf-media--speeds '(1 1.25 1.5 2 0.5)
  "Playback rates cycled by the speed control.")

(defconst etaf-media--zoom-steps '(0.5 0.75 1.0 1.25 1.5 2.0 3.0)
  "Image zoom levels stepped by `-' and `+'.")

(defconst etaf-media--gutter 6
  "Columns reserved on each side of the stage for navigation arrows.")

(defun etaf-media--resolve-token-hex (theme key)
  "Resolve semantic token KEY against THEME plist to #RRGGBB, or nil."
  (when (and theme (plist-member theme key))
    (etaf-media--color-hex
     (etaf-media--resolve-theme-token theme (etaf-media--style-token key)))))

(defun etaf-media--resolve-palette (&optional host-theme override)
  "Resolve viewer color palette from HOST-THEME and optional OVERRIDE mode."
  (let ((mode (or override etaf-media-viewer-theme 'auto)))
    (pcase mode
      ('dark etaf-media--dark-colors)
      ('light etaf-media--light-colors)
      (_
       (let* ((th (or host-theme (etaf-media--current-theme-plist)))
              (bg (or (etaf-media--resolve-token-hex th :ui-bg)
                      (etaf-media--resolve-token-hex th :ui-panel-bg)
                      (etaf-media--color-hex (face-background 'default nil t))))
              (fg (or (etaf-media--resolve-token-hex th :ui-fg)
                      (etaf-media--resolve-token-hex th :ui-panel-fg)
                      (etaf-media--color-hex (face-foreground 'default nil t)))))
         (if (and bg fg)
             (let* ((lum (or (etaf-media--color-luminance bg) 0.0))
                    (dark-p (< lum 0.5))
                    (panel-bg (or (etaf-media--resolve-token-hex th :ui-panel-bg) bg))
                    (scrim (if dark-p
                               (etaf-ui-color-mix bg "#000000" 0.14)
                             (if (equal panel-bg bg)
                                 (etaf-ui-color-mix bg fg 0.025)
                               panel-bg)))
                    (card (if dark-p
                              (etaf-ui-color-mix scrim fg 0.055)
                            (etaf-ui-color-mix scrim "#FFFFFF" 0.72)))
                    (muted (or (etaf-media--resolve-token-hex th :ui-muted-fg)
                               (etaf-ui-color-mix fg scrim 0.38)))
                    (control (etaf-ui-color-mix fg scrim 0.14))
                    (track (etaf-ui-color-mix scrim fg (if dark-p 0.12 0.09)))
                    (border (or (etaf-media--resolve-token-hex th :ui-border)
                                (etaf-media--resolve-token-hex th :ui-panel-border)
                                (etaf-ui-color-mix scrim fg 0.22)))
                    (hover (etaf-ui-color-mix scrim fg (if dark-p 0.10 0.07))))
               (list :scrim scrim :card card :fg fg :muted muted :control control
                     :track track :border border :hover hover
                     :appearance (if dark-p 'dark 'light)))
           (if (eq (frame-parameter nil 'background-mode) 'light)
               etaf-media--light-colors
             etaf-media--dark-colors)))))))

(defun etaf-media--theme-plist (palette &optional accent)
  "Build an ETAF UI theme plist from viewer PALETTE and ACCENT."
  (let ((scrim (plist-get palette :scrim))
        (fg (plist-get palette :fg))
        (muted (plist-get palette :muted))
        (border (plist-get palette :border)))
    (list :ui-bg scrim :ui-panel-bg scrim :ui-panel-fg fg :ui-fg fg
          :ui-muted-fg muted :ui-panel-border border :ui-border border
          :ui-accent (or accent "#3B82F6"))))

(defun etaf-media--audio-stage-art (ctx art-cols art-rows)
  "Build album cover or vector badge box for audio stage CTX."
  (let ((cover (plist-get ctx :cover))
        (card-bg (plist-get ctx :card-bg))
        (border-col (plist-get ctx :border-col))
        (cover-inset-p (plist-get ctx :cover-inset-p))
        (art-bg (plist-get ctx :art-bg))
        (accent (plist-get ctx :accent))
        (codec (plist-get ctx :codec))
        (muted (plist-get ctx :muted)))
    (if cover
        (etaf-node 'box
                   (list :width 'max-content :flex-shrink 0
                         :background-color card-bg
                         :border (list '(px 1) 'solid border-col)
                         :padding (if cover-inset-p '((lh 0) (px 2)) '((px 2) (px 2))))
                   (list (etaf-node 'image
                                    (append (list :src cover :columns art-cols :rows art-rows)
                                            (when cover-inset-p (list :inset '(3 . 3))))
                                    nil)))
      (etaf-node 'flex
                 (list :flex-direction 'column :justify-content 'center
                       :align-items 'center :row-gap '(lh 1)
                       :width (list 'ch (+ art-cols 2))
                       :height (list 'lh art-rows)
                       :flex-shrink 0 :background-color art-bg
                       :border (list '(px 1) 'solid border-col))
                 (delq nil
                       (list (etaf-node 'etaf-ui-icon
                                        (list :name 'music :set 'svg
                                              :size (if (>= art-rows 8) 2.2 1.6)
                                              :lines (if (>= art-rows 8) 2 1)
                                              :min-width 6 :color accent)
                                        nil)
                             (when codec
                               (etaf-node 'text (list :color muted :font-weight 'bold)
                                          (list codec)))))))))

(defun etaf-media--audio-status-node (ctx)
  "Build playing/paused status text node for audio stage CTX."
  (let ((playing-p (plist-get ctx :playing-p)))
    (etaf-node 'text
               (list :color (if playing-p (plist-get ctx :accent) (plist-get ctx :muted))
                     :font-weight 'bold)
               (list (if playing-p "● 正在播放" "○ 已暂停")))))

(defun etaf-media--audio-stage-wide (ctx stage-cols stage-rows cw lh)
  "Render horizontal wide audio Now Playing card from CTX."
  (let* ((card-cols (min 104 (max 62 (min (- stage-cols 6) (round (* stage-cols 0.70))))))
         (inner-cols (max 44 (- card-cols 10)))
         (base-rows (min 13 (max 8 (- stage-rows 8))))
         (raw-cols (round (/ (* base-rows (float lh)) (max 1.0 (float cw)))))
         (max-cols (max 16 (- inner-cols 44)))
         (art-cols (max 16 (min 32 raw-cols max-cols)))
         (art-rows (max 7 (min base-rows
                               (round (/ (* art-cols (float cw)) (max 1.0 (float lh)))))))
         (info-cols (max 28 (- inner-cols art-cols 6)))
         (artist (plist-get ctx :artist))
         (album (plist-get ctx :album))
         (specs-str (plist-get ctx :specs-str))
         (footer-str (plist-get ctx :footer-str))
         (muted (plist-get ctx :muted))
         (info-children
          (delq nil
                (list
                 (etaf-node 'flex
                            (list :width 'stretch :align-items 'center
                                  :column-gap '(ch 2) :flex-wrap 'wrap)
                            (delq nil
                                  (list (etaf-media--audio-status-node ctx)
                                        (when specs-str
                                          (etaf-node 'text (list :color muted)
                                                     (list specs-str))))))
                 (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                            (list (etaf-node 'text (list :color (plist-get ctx :fg)
                                                         :font-weight 'bold)
                                             (list (plist-get ctx :raw-title)))))
                 (when (or artist album)
                   (etaf-node
                    'box (list :width 'stretch :wrap-mode 'word)
                    (delq nil
                          (list (when artist
                                  (etaf-node 'text (list :color (plist-get ctx :ctrl))
                                             (list artist)))
                                (when (and artist album)
                                  (etaf-node 'text (list :color muted) (list "  ·  ")))
                                (when album
                                  (etaf-node 'text (list :color muted) (list album)))))))
                 (when footer-str
                   (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                              (list (etaf-node 'text (list :color muted)
                                               (list footer-str)))))))))
    (etaf-node
     'box
     (list :ref (plist-get ctx :stage-ref) :tab-index -1
           :width (list 'ch card-cols)
           :background-color (plist-get ctx :card-bg)
           :border (list '(px 1) 'solid (plist-get ctx :border-col))
           :padding '((lh 2) (ch 4))
           :on-press (plist-get ctx :toggle) :pointer 'hand
           :help-echo "播放/暂停 (Space)")
     (list
      (etaf-node
       'flex (list :width 'stretch :align-items 'center :column-gap '(ch 4))
       (list (etaf-media--audio-stage-art ctx art-cols art-rows)
             (etaf-node 'flex
                        (list :flex-direction 'column :justify-content 'center
                              :row-gap '(lh 1) :width (list 'ch info-cols) :min-width '(ch 0))
                        info-children)))))))

(defun etaf-media--audio-stage-compact (ctx stage-cols stage-rows cw lh)
  "Render centered vertical compact audio Now Playing card from CTX."
  (let* ((card-cols (max 28 (min 56 (- stage-cols 4))))
         (show-art (and (>= stage-rows 14) (>= card-cols 36)))
         (art-rows 6)
         (art-cols (max 10 (min 16 (round (/ (* art-rows (float lh))
                                             (max 1.0 (float cw)))))))
         (artist (plist-get ctx :artist))
         (album (plist-get ctx :album))
         (specs-str (plist-get ctx :specs-str))
         (footer-str (plist-get ctx :footer-str))
         (muted (plist-get ctx :muted))
         (body-items
          (delq nil
                (list
                 (if show-art
                     (etaf-media--audio-stage-art ctx art-cols art-rows)
                   (etaf-node 'etaf-ui-icon
                              (list :name 'music :set 'svg :size 1.6
                                    :min-width 4 :color (plist-get ctx :accent))
                              nil))
                 (etaf-node 'box (list :width 'stretch :text-align 'center :wrap-mode 'word)
                            (list (etaf-node 'text (list :color (plist-get ctx :fg)
                                                         :font-weight 'bold)
                                             (list (plist-get ctx :raw-title)))))
                 (when (or artist album)
                   (etaf-node 'box (list :width 'stretch :text-align 'center :wrap-mode 'word)
                              (list (etaf-node 'text (list :color (plist-get ctx :ctrl))
                                               (list (mapconcat #'identity
                                                                (delq nil (list artist album))
                                                                "  ·  "))))))
                 (etaf-node 'flex
                            (list :justify-content 'center :align-items 'center
                                  :column-gap '(ch 2) :flex-wrap 'wrap)
                            (delq nil (list (etaf-media--audio-status-node ctx)
                                            (when specs-str
                                              (etaf-node 'text (list :color muted)
                                                         (list specs-str))))))
                 (when footer-str
                   (etaf-node 'box (list :width 'stretch :text-align 'center :wrap-mode 'word)
                              (list (etaf-node 'text (list :color muted)
                                               (list footer-str)))))))))
    (etaf-node
     'box
     (list :ref (plist-get ctx :stage-ref) :tab-index -1
           :width (list 'ch card-cols)
           :background-color (plist-get ctx :card-bg)
           :border (list '(px 1) 'solid (plist-get ctx :border-col))
           :padding '((lh 1) (ch 3))
           :on-press (plist-get ctx :toggle) :pointer 'hand
           :help-echo "播放/暂停 (Space)")
     (list (etaf-node 'flex
                      (list :flex-direction 'column :justify-content 'center
                            :align-items 'center :width 'stretch :row-gap '(lh 1))
                      body-items)))))

(defun etaf-media--audio-stage
    (stage-ref src title caption palette accent playing-p stage-px stage-rows cw lh toggle
               &optional on-meta-ready)
  "Render a balanced, padded editorial Now Playing card for audio SRC."
  (let* ((meta (etaf-media-probe--audio-metadata src on-meta-ready))
         (stage-cols (max 24 (floor (/ (float stage-px) (max 1 cw)))))
         (wide-p (and (>= stage-cols 64) (>= stage-rows 12)))
         (dark-p (eq (plist-get palette :appearance) 'dark))
         (card-bg (or (plist-get palette :card) (plist-get palette :track)))
         (specs (mapconcat #'identity
                           (delq nil (list (plist-get meta :codec)
                                           (plist-get meta :bitrate)
                                           (plist-get meta :sample-rate)
                                           (plist-get meta :channels)))
                           " · "))
         (file-meta (mapconcat #'identity
                               (delq nil (list (plist-get meta :size)
                                               (plist-get meta :folder)))
                               "  ·  "))
         (descent (or (plist-get (etaf-media--display-metrics) :descent) 3))
         (ctx (list :stage-ref stage-ref :toggle toggle :playing-p playing-p
                    :accent accent :card-bg card-bg
                    :border-col (plist-get palette :border)
                    :fg (plist-get palette :fg)
                    :ctrl (plist-get palette :control)
                    :muted (plist-get palette :muted)
                    :art-bg (etaf-ui-color-mix card-bg accent (if dark-p 0.14 0.08))
                    :raw-title (or (plist-get meta :title)
                                   (and (stringp title) (not (string-empty-p title))
                                        (file-name-sans-extension title))
                                   (and (stringp src) (not (string-empty-p src))
                                        (file-name-sans-extension (file-name-nondirectory src)))
                                   "音频")
                    :artist (plist-get meta :artist)
                    :album (plist-get meta :album)
                    :codec (plist-get meta :codec)
                    :specs-str (unless (string-empty-p specs) specs)
                    :footer-str (cond
                                 ((and (stringp caption) (not (string-empty-p caption))) caption)
                                 ((not (string-empty-p file-meta)) file-meta)
                                 (t nil))
                    :cover (and (plist-get (etaf-display-capabilities) :pixels)
                                (plist-get meta :cover))
                    :cover-inset-p (>= descent 3))))
    (if wide-p
        (etaf-media--audio-stage-wide ctx stage-cols stage-rows cw lh)
      (etaf-media--audio-stage-compact ctx stage-cols stage-rows cw lh))))

(defun etaf-media--src-http-p (src)
  "Return non-nil when SRC names an HTTP(S) URL (string or plist `:url')."
  (let ((target (cond ((stringp src) src)
                      ((consp src) (plist-get src :url)))))
    (and (stringp target)
         (string-match-p "\\`https?://" (downcase target)))))

(defun etaf-media--with-start (src start-position)
  "Attach positive START-POSITION seconds to video source SRC."
  (if (and (numberp start-position) (> start-position 0.25))
      (cond
       ((consp src) (plist-put (copy-sequence src) :start (float start-position)))
       ((etaf-media--src-http-p src) (list :url src :start (float start-position)))
       ((stringp src) (list :file src :start (float start-position)))
       (t src))
    src))

(defun etaf-media--natural-size (kind src size)
  "Return the pixel (WIDTH . HEIGHT) of SRC of KIND, preferring SIZE."
  (or (and (consp size) (numberp (car size)) (numberp (cdr size))
           (> (car size) 0) (> (cdr size) 0) size)
      (pcase kind
        ((or 'image 'animation)
         (or (when-let* (((stringp src))
                         (info (etaf-media-probe src :kind kind))
                         ((numberp (plist-get info :width)))
                         ((numberp (plist-get info :height))))
               (cons (plist-get info :width) (plist-get info :height)))
             (when (and (display-images-p) (fboundp 'image-size)
                        (or (not (stringp src)) (file-readable-p src)))
               (condition-case _err
                   (when-let* ((spec (if (stringp src) (create-image src) src)))
                     (image-size spec t))
                 (file-error nil)))))
        ('video
         (unless (etaf-media--src-http-p src)
           (when-let* ((info (etaf-media--safe-call #'etaf-video-source-info src)))
             (when (and (numberp (plist-get info :width))
                        (numberp (plist-get info :height)))
               (cons (plist-get info :width) (plist-get info :height)))))))
      '(16 . 9)))

(defun etaf-media--viewer-grid (natural width-px rows upscale &optional zoom)
  "Fit NATURAL pixel size into WIDTH-PX by ROWS lines as (COLUMNS . ROWS)."
  (let* ((cell (etaf-canvas-cell))
         (cw (max 1 (car cell)))
         (lh (max 1 (cdr cell)))
         (width (float (max 1 (car natural))))
         (height (float (max 1 (cdr natural)))))
    (if (and (numberp zoom) (> zoom 0))
        (cons (max 2 (round (/ (* width zoom) cw)))
              (max 1 (round (/ (* height zoom) lh))))
      (let* ((scale (min (/ width-px width) (/ (* rows lh) height)))
             (scale (if upscale scale (min scale 1.0))))
        (cons (max 2 (min (max 2 (floor width-px cw)) (round (/ (* width scale) cw))))
              (max 1 (min rows (round (/ (* height scale) lh)))))))))

(defun etaf-media--step-zoom (current delta natural stage-px stage-rows)
  "Step CURRENT zoom (`fit' or float) by DELTA (+1 or -1) for NATURAL size."
  (let* ((cell (etaf-canvas-cell))
         (lh (max 1 (cdr cell)))
         (fit-scale (min 1.0
                         (/ (float stage-px) (float (max 1 (car natural))))
                         (/ (float (* stage-rows lh)) (float (max 1 (cdr natural))))))
         (base (if (numberp current) (float current) fit-scale)))
    (if (> delta 0)
        (or (cl-find-if (lambda (s) (> s (+ base 0.05))) etaf-media--zoom-steps)
            (car (last etaf-media--zoom-steps)))
      (or (cl-find-if (lambda (s) (< s (- base 0.05)))
                      (reverse etaf-media--zoom-steps))
          (car etaf-media--zoom-steps)))))

(etaf-define-component etaf-media--control
    (&key icon label help on-press (width 4) ref palette)
  "Render one fixed-width transport control: an icon or a short LABEL."
  :render
  (let* ((pal (or palette (etaf-media--resolve-palette)))
         (ctrl (plist-get pal :control))
         (fg (plist-get pal :fg))
         (hover (plist-get pal :hover)))
    (etaf-node
     'box
     (list :width (list 'ch width) :height '(lh 1) :text-align 'center
           :flex-shrink 0 :color ctrl :role 'button
           :aria-label help :help-echo help :tab-index -1 :ref ref
           :hover-style (list :color fg :background-color hover)
           :on-press on-press)
     (list (if icon
               (etaf-node 'etaf-ui-icon
                          (list :name icon :set 'svg :size 0.9 :min-width width
                                :color ctrl)
                          nil)
             (etaf-node 'text nil (list label)))))))

(provide 'etaf-media-viewer-theme)
;;; etaf-media-viewer-theme.el ends here
