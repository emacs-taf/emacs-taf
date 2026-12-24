;;; etaf-media-card.el --- Modern inline media player & frame Component -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reusable inline media player and gallery frame (`etaf-media-card') for ETAF
;; document and feed applications (`etaf-md', `etaf-org', `etaf-telega',
;; `etaf-rss').
;;
;; `etaf-media-card' is a thin dispatcher resolving media kind outside `:render'
;; and delegating to four focused internal sub-components:
;; - `etaf-media-card--image' (zero playback timers, zero audio/video refs)
;; - `etaf-media-card--animation' (inline GIF/WebP play/pause + viewer expand)
;; - `etaf-media-card--video' (poster + inline video transport via `etaf-media-transport')
;; - `etaf-media-card--audio' (inline audio card via `etaf-media-transport')

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-audio)
(require 'etaf-media-animation)
(require 'etaf-media-video)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)
(require 'etaf-media-transport)
(require 'etaf-media-card-parts)

(defun etaf-media-card--validate-props
    (kind max-columns max-rows alt caption poster source-size width height
          duration handle frame-padding on-press on-toggle-play
          on-open-viewer on-open-viewer-at on-open-external)
  "Validate public `etaf-media-card' properties."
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
  (dolist (pair (list (cons :on-press on-press)
                      (cons :on-toggle-play on-toggle-play)
                      (cons :on-open-viewer on-open-viewer)
                      (cons :on-open-viewer-at on-open-viewer-at)
                      (cons :on-open-external on-open-external)))
    (etaf-check-prop (car pair) (cdr pair)
                     (or (null (cdr pair)) (functionp (cdr pair)))
                     "a function or nil")))

(defun etaf-media-card--grid-layout
    (eff-kind eff-size max-columns max-rows width height compact bordered frame-padding)
  "Compute card layout plist for EFF-KIND and EFF-SIZE within MAX-COLUMNS."
  (let* ((raw-grid (etaf-media-card--fit-grid
                    eff-size max-columns max-rows width height eff-kind))
         (is-compact (or compact
                         (and (eq eff-kind 'image)
                              (or width height)
                              (<= (car raw-grid) 16))))
         (framed-p (and bordered (plist-get (etaf-display-capabilities) :graphic)
                        (not is-compact)
                        (memq eff-kind '(image animation video))))
         (metrics (etaf-media-card--frame-metrics))
         (gap (etaf-media-card--resolve-frame-padding frame-padding metrics))
         (chrome (if framed-p (etaf-media-card--frame-chrome-cols gap metrics) 0))
         (inset (when framed-p (etaf-media-card--frame-inset gap metrics)))
         (grid (if framed-p
                   (etaf-media-card--fit-grid
                    eff-size (max 4 (- max-columns chrome)) max-rows
                    width height eff-kind)
                 raw-grid)))
    (list :cols (car grid) :rows (cdr grid) :compact is-compact
          :metrics metrics :frame-gap gap :frame-chrome chrome :frame-inset inset)))

;;;; 1. Static Image Sub-Component (Zero Playback Overhead)

(etaf-define-component etaf-media-card--image
    (&key src cols rows eff-size max-columns frame-chrome frame-gap frame-inset
          is-compact bordered label display-caption open-viewer controls)
  "Focused static image card allocating zero playback timers or transport refs."
  :bindings
  ((hovered (etaf-ref nil :name "etaf-media-card-img-hovered"))
   (focused (etaf-ref nil :name "etaf-media-card-img-focused")))
  :render
  (let* ((dim-label (when (and (consp eff-size)
                               (numberp (car eff-size))
                               (numberp (cdr eff-size)))
                      (format "%d×%d" (car eff-size) (cdr eff-size))))
         (footer-width (list 'ch (min max-columns (max (+ cols frame-chrome) 36))))
         (fig (etaf-node 'image
                         (append
                          (list :src src :columns cols :rows rows :adapter 'auto
                                :help-echo (format "%s（点击或按 RET 放大查看）" label))
                          (when frame-inset (list :inset frame-inset)))
                         nil)))
    (etaf-node
     'column
     (append (list :width 'stretch
                   :cross-align (if is-compact 'start 'center)
                   :item-gap '(lh 0))
             (unless is-compact (etaf-media-card--hover-props hovered focused)))
     (append
      (list
       (etaf-media-card--wrap-frame
        fig bordered is-compact
        (when open-viewer
          (list :on-press open-viewer :role 'button :tab-index 0 :pointer 'hand
                :help-echo (format "%s（点击或按 RET 放大查看）" label)))
        nil nil nil frame-gap (and frame-inset t)))
      (unless (and is-compact (string-empty-p display-caption))
        (list
         (etaf-node 'etaf-media-card--image-footer
                    (list :hovered-ref (unless is-compact hovered)
                          :focused-ref (unless is-compact focused)
                          :width footer-width :is-compact is-compact
                          :caption display-caption :dim-label dim-label
                          :open-viewer open-viewer :controls controls)
                    nil)))))))

;;;; 2. Animated GIF / WebP Sub-Component

(etaf-define-component etaf-media-card--animation
    (&key src cols rows max-columns frame-chrome frame-gap frame-inset
          bordered autoplay loop playing handle label display-caption
          on-toggle-play open-viewer controls)
  "Focused inline GIF/WebP card with isolated play/pause and viewer handoff."
  :bindings
  ((hovered (etaf-ref nil :name "etaf-media-card-anim-hovered"))
   (focused (etaf-ref nil :name "etaf-media-card-anim-focused"))
   (default-handle (make-symbol "etaf-media-card-anim"))
   (anim-playing
    (etaf-ref
     (if (eq autoplay :default) (and etaf-media-autoplay-animations t) (and autoplay t))
     :name "etaf-media-card-anim-playing")))
  :render
  (let* ((own-handle (or handle default-handle))
         (controlled (not (eq playing :uncontrolled)))
         (init-playing (if (eq autoplay :default)
                           (and etaf-media-autoplay-animations t)
                         (and autoplay t)))
         (is-playing (if controlled
                         (and (etaf-media--reactive-value playing) t)
                       init-playing))
         (eff-loop (if (eq loop :default) t (and loop t)))
         (anim-comp (and (plist-get (etaf-display-capabilities) :graphic)
                         'etaf-animated-image))
         (anim-bg (etaf-media-card--resolve-hex
                   (etaf-media--style-token :ui-bg) nil))
         (footer-width (list 'ch (min max-columns (max (+ cols frame-chrome) 36))))
         (toggle-play
          (or on-toggle-play
              (lambda ()
                (etaf-media-transport--call own-handle #'etaf-animated-image-toggle)
                (etaf-update-value anim-playing #'not))))
         (card-keys (when (and anim-comp toggle-play)
                      (list (list "SPC" toggle-play "播放/暂停"))))
         (surface
          (if anim-comp
              (etaf-node anim-comp
                         (append
                          (list :src src :columns cols :rows rows
                                :autoplay is-playing :loop eff-loop
                                :handle own-handle)
                          (when anim-bg (list :background anim-bg))
                          (when frame-inset (list :inset frame-inset)))
                         nil)
            (etaf-node 'image
                       (append
                        (list :src src :columns cols :rows rows :adapter 'auto)
                        (when frame-inset (list :inset frame-inset)))
                       nil))))
    (etaf-node
     'column
     (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
             (etaf-media-card--hover-props hovered focused)
             (when card-keys (list :keys card-keys)))
     (list
      (etaf-media-card--wrap-frame
       surface bordered nil
       (append (when card-keys (list :keys card-keys))
               (when open-viewer
                 (list :on-press open-viewer :role 'button :tab-index 0
                       :pointer 'hand
                       :help-echo (format "%s（点击/RET 放大 · SPC 播停）" label))))
       nil nil nil frame-gap (and frame-inset t))
      (etaf-node 'etaf-media-card--anim-footer
                 (list :hovered-ref hovered :focused-ref focused
                       :playing-ref (unless controlled anim-playing)
                       :width footer-width :caption display-caption
                       :is-playing is-playing :anim-comp anim-comp
                       :toggle-play toggle-play :open-viewer open-viewer
                       :controls controls)
                 nil)))))

;;;; 3. Video Sub-Component

(defun etaf-media-card--video-playing-view
    (src cols rows eff-loop own-handle tr hovered focused bordered
         frame-gap frame-inset player-width label act controls)
  "Build inline playing `etaf-video' stage and 1-row cinema dock."
  (let* ((dock-bg (etaf-media-card--dock-color :bg))
         (card-keys (plist-get act :keys))
         (surface-press (plist-get act :surface-press))
         (stage-and-dock
          (etaf-node
           'column (list :width player-width :cross-align 'center :item-gap '(lh 0))
           (list
            (etaf-node
             'flex
             (append (list :width player-width :justify-content 'center
                           :background-color dock-bg)
                     (when card-keys (list :keys card-keys))
                     (when surface-press
                       (list :on-press surface-press :role 'button
                             :tab-index 0 :pointer 'hand
                             :help-echo (format "%s（点击/SPC 播停 · RET/f 弹窗放大）" label))))
             (list (etaf-node 'etaf-video
                              (list :src src :columns cols :rows rows
                                    :mode 'image :autoplay t :loop eff-loop
                                    :audio (etaf-media-transport-audio-ref tr)
                                    :speed (etaf-media-transport-speed-ref tr)
                                    :handle own-handle)
                              nil)))
            (etaf-node 'etaf-media-card--video-dock
                       (list :hovered-ref hovered :focused-ref focused
                             :paused-ref (etaf-media-transport-paused-ref tr)
                             :buffering-ref (etaf-media-transport-buffering-ref tr)
                             :audio-ref (etaf-media-transport-audio-ref tr)
                             :speed-ref (etaf-media-transport-speed-ref tr)
                             :progress-ref (etaf-media-transport-progress-ref tr)
                             :clock-ref (etaf-media-transport-clock-ref tr)
                             :width player-width
                             :toggle-play (plist-get act :toggle-play)
                             :seek-to-pct (plist-get act :seek-to-pct)
                             :toggle-mute (plist-get act :toggle-mute)
                             :cycle-speed (plist-get act :cycle-speed)
                             :open-viewer (plist-get act :open-at)
                             :controls controls)
                       nil)))))
    (etaf-node
     'column
     (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
             (etaf-media-card--hover-props hovered focused)
             (when card-keys (list :keys card-keys)))
     (list (etaf-media-card--wrap-frame
            stage-and-dock bordered nil nil dock-bg nil
            (when frame-inset '((lh 0) (px 0))) frame-gap)))))

(defun etaf-media-card--video-idle-view
    (src resolved-poster cols rows eff-duration remote can-inline
         hovered focused bordered frame-gap frame-inset
         player-width footer-width video-footer-width label
         act open-external controls)
  "Build resting video poster frame and 1-row idle caption footer."
  (let* ((dock-bg (etaf-media-card--dock-color :bg))
         (card-keys (plist-get act :keys))
         (surface-press (plist-get act :surface-press))
         (svg-poster (and can-inline
                          (etaf-media-card--poster-svg
                           resolved-poster cols rows eff-duration remote)))
         (poster-src (or svg-poster resolved-poster))
         (surface-node
          (if poster-src
              (etaf-node 'image
                         (append (list :src poster-src :columns cols :rows rows
                                       :adapter 'auto)
                                 (when frame-inset (list :inset frame-inset)))
                         nil)
            (etaf-media-card--video-fallback-surface
             player-width dock-bg label eff-duration can-inline remote src))))
    (etaf-node
     'column
     (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
             (etaf-media-card--hover-props hovered focused)
             (when card-keys (list :keys card-keys)))
     (list
      (etaf-media-card--wrap-frame
       surface-node bordered nil
       (append (when card-keys (list :keys card-keys))
               (when surface-press
                 (list :on-press surface-press :role 'button :tab-index 0
                       :pointer 'hand
                       :help-echo (if can-inline
                                      (format "%s（点击/SPC 页内播放 · RET/f 弹窗放大）" label)
                                    (format "%s（按 RET 外部播放）" label)))))
       (unless poster-src dock-bg) nil nil frame-gap
       (and poster-src frame-inset t))
      (etaf-node 'etaf-media-card--video-idle-footer
                 (list :hovered-ref hovered :focused-ref focused
                       :width (if poster-src footer-width video-footer-width)
                       :caption label :can-inline can-inline
                       :toggle-play (plist-get act :toggle-play)
                       :open-viewer (plist-get act :open-at)
                       :open-external open-external :controls controls)
                 nil)))))

(defun etaf-media-card--video-toggle-action
    (tr own-handle is-playing remote eff-duration on-toggle-play local-playing)
  "Toggle inline video playback on TR and OWN-HANDLE."
  (let ((pos-ref (etaf-media-transport-position-ref tr))
        (dur-ref (etaf-media-transport-duration-ref tr))
        (buf-ref (etaf-media-transport-buffering-ref tr))
        (paused-ref (etaf-media-transport-paused-ref tr)))
    (if is-playing
        (let ((st (etaf-media--safe-call #'etaf-video-state own-handle)))
          (if (and st (plist-get st :ended))
              (progn
                (etaf-media-transport--call own-handle #'etaf-video-seek 0.0)
                (etaf-media-transport--call own-handle #'etaf-video-toggle-playback)
                (etaf-set-value pos-ref 0.0)
                (etaf-set-value paused-ref nil))
            (if (etaf-media-transport--call own-handle #'etaf-video-toggle-playback)
                (etaf-update-value paused-ref #'not)
              (etaf-set-value paused-ref nil)
              (if on-toggle-play
                  (funcall on-toggle-play)
                (etaf-set-value local-playing nil)))))
      (etaf-media-audio--stop-active)
      (etaf-set-value paused-ref nil)
      (etaf-set-value buf-ref
                      (and remote
                           (plist-get (etaf-display-capabilities) :pixel-stream)
                           t))
      (etaf-set-value pos-ref 0.0)
      (when (and (numberp eff-duration) (> eff-duration 0))
        (etaf-set-value dur-ref (float eff-duration)))
      (if on-toggle-play
          (funcall on-toggle-play)
        (etaf-set-value local-playing t)))))

(defun etaf-media-card--video-actions
    (tr own-handle can-inline is-playing remote eff-duration
        on-toggle-play local-playing open-viewer on-open-viewer-at open-external)
  "Build action callback and keymap plist for `etaf-media-card--video'."
  (let* ((pos-ref (etaf-media-transport-position-ref tr))
         (aud-ref (etaf-media-transport-audio-ref tr))
         (spd-ref (etaf-media-transport-speed-ref tr))
         (open-at (cond
                   (on-open-viewer-at
                    (lambda ()
                      (funcall on-open-viewer-at
                               (when is-playing (or (etaf-value pos-ref) 0.0)))))
                   (open-viewer open-viewer)
                   (t nil)))
         (toggle-play
          (lambda ()
            (etaf-media-card--video-toggle-action
             tr own-handle is-playing remote eff-duration
             on-toggle-play local-playing)))
         (seek-to-pct
          (lambda (pct)
            (let ((tot (etaf-media-transport--effective-duration tr)))
              (when (> tot 0.0)
                (let ((target (* tot (/ (float pct) 100.0))))
                  (etaf-media-transport--call own-handle #'etaf-video-seek target)
                  (etaf-set-value pos-ref target))))))
         (seek-by
          (lambda (delta)
            (let* ((tot (etaf-media-transport--effective-duration tr))
                   (next (max 0.0 (+ (float (or (etaf-value pos-ref) 0.0)) delta)))
                   (clamped (if (> tot 0.0) (min tot next) next)))
              (etaf-media-transport--call own-handle #'etaf-video-seek clamped)
              (etaf-set-value pos-ref clamped))))
         (toggle-mute
          (lambda ()
            (let ((next (not (etaf-value aud-ref))))
              (etaf-set-value aud-ref next)
              (etaf-media-transport--call own-handle #'etaf-video-set-audio next))))
         (cycle-speed
          (lambda ()
            (let ((next (or (cadr (member (etaf-value spd-ref) etaf-media--speeds))
                            (car etaf-media--speeds))))
              (etaf-set-value spd-ref next)
              (etaf-media-transport--call own-handle #'etaf-video-set-speed next))))
         (keys
          (delq nil
                (append
                 (when can-inline (list (list "SPC" toggle-play "页内播放/暂停")))
                 (when (and can-inline open-at)
                   (list (list "RET" open-at "弹窗放大播放")
                         (list "f" open-at "弹窗放大播放")))
                 (when (and can-inline is-playing)
                   (list (list "m" toggle-mute "静音/取消静音")
                         (list "j" (lambda () (funcall seek-by -5)) "后退 5 秒")
                         (list "l" (lambda () (funcall seek-by 5)) "前进 5 秒")))))))
    (list :open-at open-at :toggle-play toggle-play :seek-to-pct seek-to-pct
          :toggle-mute toggle-mute :cycle-speed cycle-speed :keys keys
          :surface-press (cond (can-inline toggle-play)
                               (open-external open-external)
                               (t open-at)))))

(etaf-define-component etaf-media-card--video
    (&key src local-path remote eff-exists eff-playable eff-duration
          poster cols rows max-columns frame-chrome frame-gap frame-inset
          bordered autoplay loop muted playing handle label
          on-toggle-play open-viewer on-open-viewer-at open-external controls)
  "Focused inline video card owning async poster extraction and transport."
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (hovered (etaf-ref nil :name "etaf-media-card-vid-hovered"))
   (focused (etaf-ref nil :name "etaf-media-card-vid-focused"))
   (mounted-box (list t))
   (default-handle (make-symbol "etaf-media-card-vid"))
   (handle-prop (etaf-prop 'handle))
   (local-path-prop (etaf-prop 'local-path))
   (exists-prop (etaf-prop 'eff-exists))
   (poster-prop (etaf-prop 'poster))
   (playing-prop (etaf-prop 'playing))
   (duration-prop (etaf-prop 'eff-duration))
   (poster-path-ref (etaf-ref nil :name "etaf-media-card-poster-path"))
   (local-playing (etaf-ref (eq autoplay t) :name "etaf-media-card-vid-playing"))
   (tr (etaf-media-transport--create
        :buffer buffer :duration (or eff-duration 0.0)
        :audio (not muted) :buffering-clock-p t
        :duration-fn (lambda () (etaf-value duration-prop))
        :need-poll-fn
        (lambda (_t)
          (let ((p (etaf-value playing-prop)))
            (if (not (eq p :uncontrolled))
                (and (etaf-media--reactive-value p) t)
              (and (etaf-value local-playing) t))))
        :poll-fn (lambda (t0)
                   (etaf-media-transport--poll-video
                    t0 (or (etaf-value handle-prop) default-handle))))))
  :setup
  (progn
    (etaf-watch
     (lambda ()
       (list (etaf-value local-path-prop)
             (etaf-value exists-prop)
             (etaf-value poster-prop)))
     (lambda (cur _old)
       (etaf-media-card--sync-video-poster
        (nth 0 cur) (nth 1 cur) (nth 2 cur) poster-path-ref mounted-box buffer))
     :immediate t :flush 'pre :test #'equal)
    (etaf-on-mounted (lambda () (etaf-media-transport--sync-timer tr)))
    (etaf-on-updated (lambda () (etaf-media-transport--sync-timer tr)))
    (etaf-on-unmounted
     (lambda ()
       (setcar mounted-box nil)
       (etaf-media-transport--dispose tr))))
  :render
  (let* ((own-handle (or handle default-handle))
         (can-inline (and eff-playable t))
         (is-playing (if (not (eq playing :uncontrolled))
                         (and (etaf-media--reactive-value playing) t)
                       (and (etaf-value local-playing) t)))
         (eff-loop (and (not (eq loop :default)) loop t))
         (act (etaf-media-card--video-actions
               tr own-handle can-inline is-playing remote eff-duration
               on-toggle-play local-playing open-viewer on-open-viewer-at
               open-external))
         (footer-width (list 'ch (min max-columns (max (+ cols frame-chrome) 36))))
         (video-box-cols (min (max 4 (- max-columns frame-chrome)) (max cols 40)))
         (player-width (list 'ch video-box-cols))
         (video-footer-width (list 'ch (min max-columns
                                            (max (+ video-box-cols frame-chrome) 40)))))
    (if (and can-inline is-playing)
        (etaf-media-card--video-playing-view
         (or local-path src) cols rows eff-loop own-handle tr hovered focused
         bordered frame-gap frame-inset player-width label act controls)
      (etaf-media-card--video-idle-view
       src (etaf-value poster-path-ref) cols rows eff-duration remote can-inline
       hovered focused bordered frame-gap frame-inset
       player-width footer-width video-footer-width label
       act open-external controls))))

;;;; 4. Audio Sub-Component

(etaf-define-component etaf-media-card--audio
    (&key target-src eff-playable eff-duration max-columns card-metrics
          loop muted label open-viewer on-open-viewer-at open-external controls)
  "Focused inline audio card backed by `etaf-media-transport'."
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (hovered (etaf-ref nil :name "etaf-media-card-aud-hovered"))
   (focused (etaf-ref nil :name "etaf-media-card-aud-focused"))
   (src-prop (etaf-prop 'target-src))
   (duration-prop (etaf-prop 'eff-duration))
   (tr (etaf-media-transport--create
        :buffer buffer :duration (or eff-duration 0.0) :audio (not muted)
        :duration-fn (lambda () (etaf-value duration-prop))
        :need-poll-fn (lambda (t0)
                        (and (etaf-value (etaf-media-transport-playing-ref t0))
                             (etaf-media-transport-audio-player t0) t))
        :poll-fn #'etaf-media-transport--poll-audio)))
  :setup
  (progn
    (etaf-watch
     (lambda () (etaf-value src-prop))
     (lambda (cur _old)
       (when-let* ((plr (etaf-media-transport-audio-player tr)))
         (unless (equal cur (etaf-media-audio--player-src plr))
           (etaf-media-transport--audio-stop tr)
           (etaf-set-value (etaf-media-transport-position-ref tr) 0.0))))
     :flush 'pre :test #'equal)
    (etaf-on-unmounted (lambda () (etaf-media-transport--dispose tr))))
  :render
  (let* ((eff-loop (and (not (eq loop :default)) loop t))
         (pos-ref (etaf-media-transport-position-ref tr))
         (aud-ref (etaf-media-transport-audio-ref tr))
         (audio-pad (or etaf-media-card-audio-padding '((lh 0) (ch 0))))
         (audio-chrome (etaf-media-card--box-chrome-cols audio-pad card-metrics))
         (inner-cols (max 24 (min (max 24 (- max-columns audio-chrome)) 70)))
         (open-at (cond
                   (on-open-viewer-at
                    (lambda () (funcall on-open-viewer-at (or (etaf-value pos-ref) 0.0))))
                   (open-viewer open-viewer)
                   (t nil)))
         (audio-toggle
          (lambda ()
            (when (and (numberp eff-duration) (> eff-duration 0))
              (etaf-media-transport--set-if-changed
               (etaf-media-transport-duration-ref tr) (float eff-duration)))
            (etaf-media-transport--audio-toggle
             tr target-src :loop eff-loop :kill-on-pause t :reset-pos-on-end t)))
         (audio-seek-pct
          (lambda (pct)
            (let ((tot (etaf-media-transport--effective-duration tr)))
              (when (> tot 0.0)
                (etaf-media-transport--audio-seek tr (* tot (/ (float pct) 100.0)))))))
         (audio-toggle-mute
          (lambda ()
            (let ((next (not (etaf-value aud-ref))))
              (etaf-set-value aud-ref next)
              (when-let* ((plr (etaf-media-transport-audio-player tr)))
                (etaf-media-audio--set-mute plr (not next))))))
         (audio-keys
          (delq nil
                (list (when eff-playable (list "SPC" audio-toggle "播放/暂停音频"))
                      (when eff-playable (list "m" audio-toggle-mute "静音/取消静音"))
                      (when open-at (list "RET" open-at "弹窗打开音频播放器"))))))
    (etaf-node
     'column
     (append (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
             (etaf-media-card--hover-props hovered focused))
     (list
      (etaf-node 'etaf-media-card--audio-player
                 (list :hovered-ref hovered :focused-ref focused
                       :playing-ref (etaf-media-transport-playing-ref tr)
                       :audio-on-ref aud-ref
                       :progress-ref (etaf-media-transport-progress-ref tr)
                       :clock-ref (etaf-media-transport-clock-ref tr)
                       :inner-cols inner-cols :padding audio-pad
                       :label label :eff-playable eff-playable
                       :audio-keys audio-keys :audio-toggle audio-toggle
                       :audio-seek-pct audio-seek-pct
                       :audio-toggle-mute audio-toggle-mute
                       :open-viewer open-at :open-external open-external
                       :controls controls)
                 nil)))))

;;;; Public Dispatcher Component

(defun etaf-media-card--resolve-effective
    (src kind exists playable source-size duration alt caption probe)
  "Resolve media classification, existence, size and labels from PROBE."
  (let* ((eff-kind (cond
                    ((memq kind '(image animation video audio)) kind)
                    (probe (plist-get probe :kind))
                    (t (let ((ext (etaf-media--source-extension src)))
                         (cond
                          ((member ext etaf-media-video-extensions) 'video)
                          ((member ext etaf-media-audio-extensions) 'audio)
                          (t 'image))))))
         (remote (if (and probe (plist-member probe :remote))
                     (plist-get probe :remote)
                   (etaf-media--remote-url-p src)))
         (local-path (unless remote (etaf-media--local-path src)))
         (eff-exists (cond
                      ((not (eq exists :auto)) (and exists t))
                      ((consp src) t)
                      ((and probe (plist-member probe :exists))
                       (and (plist-get probe :exists) t))
                      (t (and local-path (file-readable-p local-path)
                              (not (file-directory-p local-path))))))
         (eff-playable
          (cond
           ((not (eq playable :auto)) (and playable t))
           ((eq eff-kind 'video) (and (or remote eff-exists)
                                      (etaf-media--video-playable-p) t))
           ((eq eff-kind 'animation) (and eff-exists t))
           ((eq eff-kind 'audio) (and (or remote eff-exists)
                                      (etaf-media-audio--available-p) t))
           (t nil)))
         (eff-size (or source-size
                       (when (and probe (plist-get probe :width)
                                  (plist-get probe :height))
                         (cons (plist-get probe :width)
                               (plist-get probe :height)))))
         (display-caption (or caption alt
                              (and (not remote) local-path
                                   (file-name-nondirectory local-path))
                              (and (stringp src) src) "")))
    (list :kind eff-kind :remote remote :local-path local-path
          :exists eff-exists :playable eff-playable :size eff-size
          :duration (or duration (and probe (plist-get probe :duration)))
          :label (etaf-media-card--label caption alt src)
          :display-caption display-caption)))

(defun etaf-media-card--dispatch
    (eff layout src poster max-columns bordered autoplay loop muted playing
         handle on-toggle-play open-viewer on-open-viewer-at open-external
         controls)
  "Dispatch resolved card EFF and LAYOUT props to the kind-specific sub-card."
  (let ((eff-kind (plist-get eff :kind))
        (remote (plist-get eff :remote))
        (local-path (plist-get eff :local-path))
        (eff-exists (plist-get eff :exists)))
    (cond
     ((and (eq eff-kind 'image) (or eff-exists (consp src)))
      (etaf-node
       'etaf-media-card--image
       (list :src (or local-path src) :eff-size (plist-get eff :size)
             :cols (plist-get layout :cols) :rows (plist-get layout :rows)
             :max-columns max-columns :bordered bordered
             :frame-chrome (plist-get layout :frame-chrome)
             :frame-gap (plist-get layout :frame-gap)
             :frame-inset (plist-get layout :frame-inset)
             :is-compact (plist-get layout :compact)
             :label (plist-get eff :label)
             :display-caption (plist-get eff :display-caption)
             :open-viewer open-viewer :controls controls)
       nil))
     ((and (eq eff-kind 'animation) eff-exists)
      (etaf-node
       'etaf-media-card--animation
       (list :src (or local-path src) :max-columns max-columns
             :cols (plist-get layout :cols) :rows (plist-get layout :rows)
             :frame-chrome (plist-get layout :frame-chrome)
             :frame-gap (plist-get layout :frame-gap)
             :frame-inset (plist-get layout :frame-inset)
             :bordered bordered :autoplay autoplay :loop loop
             :playing playing :handle handle :label (plist-get eff :label)
             :display-caption (plist-get eff :display-caption)
             :on-toggle-play on-toggle-play
             :open-viewer open-viewer :controls controls)
       nil))
     ((and (eq eff-kind 'video) (or eff-exists remote))
      (etaf-node
       'etaf-media-card--video
       (list :src src :local-path local-path :remote remote :poster poster
             :eff-exists eff-exists :eff-playable (plist-get eff :playable)
             :eff-duration (plist-get eff :duration) :max-columns max-columns
             :cols (plist-get layout :cols) :rows (plist-get layout :rows)
             :frame-chrome (plist-get layout :frame-chrome)
             :frame-gap (plist-get layout :frame-gap)
             :frame-inset (plist-get layout :frame-inset)
             :bordered bordered :autoplay autoplay :loop loop :muted muted
             :playing playing :handle handle :label (plist-get eff :label)
             :on-toggle-play on-toggle-play :open-viewer open-viewer
             :on-open-viewer-at on-open-viewer-at
             :open-external open-external :controls controls)
       nil))
     ((and (eq eff-kind 'audio) (or eff-exists remote))
      (etaf-node
       'etaf-media-card--audio
       (list :target-src (or local-path src) :max-columns max-columns
             :eff-playable (plist-get eff :playable)
             :eff-duration (plist-get eff :duration)
             :card-metrics (plist-get layout :metrics)
             :loop loop :muted muted :label (plist-get eff :label)
             :open-viewer open-viewer :on-open-viewer-at on-open-viewer-at
             :open-external open-external :controls controls)
       nil))
     (t
      (etaf-media-card--missing-view
       src eff-kind (plist-get eff :label) max-columns
       (plist-get layout :metrics) open-external controls)))))

(etaf-define-component etaf-media-card
    (&key src (kind 'auto) alt caption poster
          (max-columns etaf-media-card--default-max-columns)
          (max-rows etaf-media-card--default-max-rows)
          width height source-size duration (exists :auto) (playable :auto)
          (autoplay :default) (loop :default) muted (playing :uncontrolled)
          handle compact (bordered t) frame-padding on-press on-toggle-play
          on-open-viewer on-open-viewer-at on-open-external controls)
  "Render a modern inline media player or frame with zero-lag hover controls.
Resolves media kind outside `:render' and dispatches to focused `image',
`animation', `video', or `audio' sub-components so static images incur zero
playback timer or reactive transport overhead."
  :validate
  (etaf-media-card--validate-props
   kind max-columns max-rows alt caption poster source-size width height
   duration handle frame-padding on-press on-toggle-play
   on-open-viewer on-open-viewer-at on-open-external)
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (mounted-box (list t))
   (src-prop (etaf-prop 'src)) (kind-prop (etaf-prop 'kind))
   (exists-prop (etaf-prop 'exists)) (playable-prop (etaf-prop 'playable))
   (source-size-prop (etaf-prop 'source-size))
   (probe-ref (etaf-ref nil :name "etaf-media-card-probe")))
  :setup
  (progn
    (etaf-watch
     (lambda ()
       (list (etaf-value src-prop) (etaf-value kind-prop)
             (etaf-value exists-prop) (etaf-value playable-prop)
             (etaf-value source-size-prop)))
     (lambda (cur _old)
       (etaf-media-card--sync-probe
        (nth 0 cur) (nth 1 cur) (nth 2 cur) (nth 3 cur) (nth 4 cur)
        probe-ref mounted-box buffer))
     :immediate t :flush 'pre :test #'equal)
    (etaf-on-unmounted (lambda () (setcar mounted-box nil))))
  :render
  (let* ((eff (etaf-media-card--resolve-effective
               src kind exists playable source-size duration alt caption
               (etaf-value probe-ref)))
         (layout (etaf-media-card--grid-layout
                  (plist-get eff :kind) (plist-get eff :size) max-columns
                  max-rows width height compact bordered frame-padding)))
    (etaf-media-card--dispatch
     eff layout src poster max-columns bordered autoplay loop muted playing
     handle on-toggle-play (or on-open-viewer on-press on-open-external)
     on-open-viewer-at (or on-open-external on-press on-open-viewer) controls)))

(provide 'etaf-media-card)
;;; etaf-media-card.el ends here
