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
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-audio)
(require 'etaf-media-animation)
(require 'etaf-media-video)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)
(require 'etaf-media-viewer)
(require 'etaf-media-browser)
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
          on-open-external controls)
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
  (etaf-media-card--validate-props
   kind max-columns max-rows alt caption poster source-size width height
   duration handle frame-padding on-press on-toggle-play
   on-open-viewer on-open-viewer-at on-open-external)
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (hovered (etaf-ref nil :name "etaf-media-card-hovered"))
   (focused (etaf-ref nil :name "etaf-media-card-focused"))
   (src-prop (etaf-prop 'src))
   (kind-prop (etaf-prop 'kind))
   (exists-prop (etaf-prop 'exists))
   (playable-prop (etaf-prop 'playable))
   (source-size-prop (etaf-prop 'source-size))
   (poster-prop (etaf-prop 'poster))
   (probe-ref (etaf-ref nil :name "etaf-media-card-probe"))
   (poster-path-ref (etaf-ref nil :name "etaf-media-card-poster-path"))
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
    (etaf-watch
     (lambda ()
       (list (etaf-value src-prop) (etaf-value kind-prop)
             (etaf-value exists-prop) (etaf-value playable-prop)
             (etaf-value source-size-prop) (etaf-value poster-prop)))
     (lambda (cur _old)
       (etaf-media-card--sync-probe
        (nth 0 cur) (nth 1 cur) (nth 2 cur) (nth 3 cur) (nth 4 cur) (nth 5 cur)
        probe-ref poster-path-ref mounted-box buffer))
     :immediate t :flush 'pre :test #'equal)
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
  (let* ((own-handle (or handle default-handle))
         (probe (etaf-value probe-ref))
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
                              :open-viewer open-viewer
                              :controls controls)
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
                           :open-viewer open-viewer
                           :controls controls)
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
                                    :open-viewer open-viewer-with-pos
                                    :controls controls)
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
          (let* ((resolved-poster (or poster-path (etaf-value poster-path-ref)))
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
                    (etaf-media-card--video-fallback-surface
                     player-width dock-bg label eff-duration
                     can-inline remote src))))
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
                               :open-external open-external
                               :controls controls)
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
                           :open-external open-external
                           :controls controls)
                     nil)))))

     ;; 5. Missing local file or uncached remote media placeholder.
     (t
      (etaf-media-card--missing-view
       src eff-kind label max-columns card-metrics open-external controls)))))

(provide 'etaf-media-card)
;;; etaf-media-card.el ends here
